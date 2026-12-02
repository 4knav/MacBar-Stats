#include "NativeMetrics.h"

#include <arpa/inet.h>
#include <errno.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <net/if_dl.h>
#include <net/if_types.h>
#include <net/route.h>
#include <netinet/ip_icmp.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

int MBListProcessIDs(pid_t *buffer, int capacity) {
    return proc_listallpids(buffer, capacity * (int)sizeof(pid_t));
}

int MBProcessName(pid_t pid, char *buffer, uint32_t capacity) {
    return proc_name(pid, buffer, capacity);
}

int MBProcessPath(pid_t pid, char *buffer, uint32_t capacity) {
    return proc_pidpath(pid, buffer, capacity);
}

bool MBReadProcess(pid_t pid, MBProcessCounters *result) {
    struct rusage_info_v0 usage = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V0, (rusage_info_t *)&usage) != 0) {
        return false;
    }
    // XNU reports per-process CPU time in Mach absolute-time ticks.
    // Use the same clock for elapsed time so the timebase cancels in the ratio.
    result->sampledAt = mach_absolute_time();
    result->cpuTicks = usage.ri_user_time + usage.ri_system_time;
    result->footprintBytes = usage.ri_phys_footprint;
    result->startTime = usage.ri_proc_start_abstime;
    return true;
}

int MBReadNetwork(MBInterfaceCounters *results, int capacity) {
    int mib[] = {CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0};
    size_t length = 0;
    if (sysctl(mib, 6, NULL, &length, NULL, 0) != 0 || length == 0) {
        return -1;
    }

    char *buffer = malloc(length);
    if (!buffer) {
        return -1;
    }
    if (sysctl(mib, 6, buffer, &length, NULL, 0) != 0) {
        free(buffer);
        return -1;
    }

    int count = 0;
    const char *end = buffer + length;
    for (const char *cursor = buffer; end - cursor >= 4 && count < capacity;) {
        uint16_t messageLength;
        memcpy(&messageLength, cursor, sizeof(messageLength));
        if (messageLength < 4 || messageLength > end - cursor) {
            break;
        }
        const char *message = cursor;
        cursor += messageLength;
        if (message[3] != RTM_IFINFO2 ||
            messageLength < sizeof(struct if_msghdr2) + sizeof(struct sockaddr_dl)) {
            continue;
        }

        struct if_msghdr2 header;
        memcpy(&header, message, sizeof(header));
        const struct sockaddr_dl *address =
            (const struct sockaddr_dl *)(message + sizeof(header));
        if (!(header.ifm_flags & IFF_UP) || !(header.ifm_flags & IFF_RUNNING) ||
            !(header.ifm_addrs & RTA_IFP) || header.ifm_data.ifi_type != IFT_ETHER ||
            address->sdl_family != AF_LINK || address->sdl_nlen == 0 ||
            address->sdl_nlen >= IFNAMSIZ ||
            sizeof(header) + offsetof(struct sockaddr_dl, sdl_data) +
                address->sdl_nlen > messageLength) {
            continue;
        }
        if (address->sdl_nlen >= 2 && memcmp(address->sdl_data, "en", 2) == 0) {
            MBInterfaceCounters *result = &results[count++];
            result->index = header.ifm_index;
            memcpy(result->name, address->sdl_data, address->sdl_nlen);
            result->name[address->sdl_nlen] = '\0';
            result->received = header.ifm_data.ifi_ibytes;
            result->sent = header.ifm_data.ifi_obytes;
        }
    }
    free(buffer);
    return count;
}

const char *MBInterfaceName(const MBInterfaceCounters *result) {
    return result->name;
}

static uint16_t echoChecksum(const uint8_t *packet, size_t size) {
    uint32_t sum = 0;
    for (size_t i = 0; i + 1 < size; i += 2) {
        sum += (uint16_t)(packet[i] << 8 | packet[i + 1]);
    }
    if (size % 2 != 0) {
        sum += (uint16_t)(packet[size - 1] << 8);
    }
    while (sum >> 16) {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    return (uint16_t)~sum;
}

double MBMeasurePing(void) {
    enum { echoHeaderSize = 8, nonceSize = 8 };
    const struct sockaddr_in target = {
        .sin_len = sizeof(target),
        .sin_family = AF_INET,
        .sin_addr = { .s_addr = htonl(0x01010101) }
    };
    // Darwin supports echo requests on this datagram socket without elevated privileges.
    const int descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP);
    if (descriptor < 0) {
        return -1;
    }

    uint8_t request[echoHeaderSize + 56] = { ICMP_ECHO };
    arc4random_buf(request + 4, 4 + nonceSize);
    const uint16_t checksum = echoChecksum(request, sizeof(request));
    request[2] = checksum >> 8;
    request[3] = checksum & 0xff;

    double milliseconds = -1;
    const uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    const uint64_t deadline = start + 1200 * NSEC_PER_MSEC;
    if (sendto(descriptor, request, sizeof(request), MSG_DONTWAIT,
               (const struct sockaddr *)&target, sizeof(target)) == sizeof(request)) {
        struct pollfd waiting = { .fd = descriptor, .events = POLLIN };
        for (;;) {
            const uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            if (now >= deadline) {
                break;
            }
            const int remaining = (int)((deadline - now + NSEC_PER_MSEC - 1) / NSEC_PER_MSEC);
            const int ready = poll(&waiting, 1, remaining);
            if (ready < 0 && errno == EINTR) {
                continue;
            }
            if (ready <= 0 || !(waiting.revents & POLLIN)) {
                break;
            }

            uint8_t reply[512];
            struct sockaddr_in source = {0};
            socklen_t sourceSize = sizeof(source);
            const ssize_t length = recvfrom(descriptor, reply, sizeof(reply), MSG_DONTWAIT,
                                            (struct sockaddr *)&source, &sourceSize);
            const uint64_t received = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            if (length < 0) {
                if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    continue;
                }
                break;
            }
            if (received > deadline || length < echoHeaderSize + nonceSize ||
                source.sin_family != AF_INET || source.sin_addr.s_addr != target.sin_addr.s_addr) {
                continue;
            }
            // IPv4 echo replies on Darwin include an IP header, possibly with options.
            const size_t offset = (reply[0] >> 4) == 4 ? (reply[0] & 0x0f) * 4 : 0;
            if ((offset != 0 && offset < 20) || (size_t)length < offset + echoHeaderSize + nonceSize) {
                continue;
            }
            const uint8_t *echo = reply + offset;
            if (echo[0] == ICMP_ECHOREPLY && echo[1] == 0 &&
                memcmp(echo + 4, request + 4, 4 + nonceSize) == 0) {
                milliseconds = (double)(received - start) / NSEC_PER_MSEC;
                break;
            }
        }
    }
    close(descriptor);
    return milliseconds;
}
