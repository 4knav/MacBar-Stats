#ifndef NativeMetrics_h
#define NativeMetrics_h

#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>
#include <net/if.h>

typedef struct {
    uint64_t cpuTicks;
    uint64_t sampledAt;
    uint64_t footprintBytes;
    uint64_t startTime;
} MBProcessCounters;

// Returns the number of PIDs filled, or zero on failure.
int MBListProcessIDs(pid_t *buffer, int capacity);
bool MBReadProcess(pid_t pid, MBProcessCounters *result);
int MBProcessName(pid_t pid, char *buffer, uint32_t capacity);
int MBProcessPath(pid_t pid, char *buffer, uint32_t capacity);

typedef struct {
    unsigned int index;
    char name[IFNAMSIZ];
    uint64_t received;
    uint64_t sent;
} MBInterfaceCounters;

// Returns the number of records filled, or -1 if the kernel query failed.
int MBReadNetwork(MBInterfaceCounters *results, int capacity);
const char *MBInterfaceName(const MBInterfaceCounters *result);
// Returns an ICMP round-trip time in milliseconds, or -1 on failure.
// Run on a background queue. A probe waits at most 1200 ms for its reply.
double MBMeasurePing(void);
#endif
