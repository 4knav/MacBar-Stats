# MacBar Stats verification

## 1.3 Refresh and resource use

Built arm64 Release with Xcode 26.6 on an Apple Silicon Mac. The before-and-after comparison used instrumented release builds, the same settings, and sequential runs. CPU percentages are shares of one core. Memory is the peak sampled physical footprint.

| Mode | 1.2 CPU | 1.3 CPU | 1.2 memory | 1.3 memory |
| --- | ---: | ---: | ---: | ---: |
| Panel open, 2-second refresh | 0.757% | 0.511% | 31.5 MB | 30.9 MB |
| Panel open, 0.5-second refresh | 1.829% | 1.256% | 31.7 MB | 31.7 MB |
| Closed after opening, icon-only | 0.013% | 0.009% | 31.5 MB | 31.0 MB |

The open windows were about 14 seconds each. The closed window was about 10 seconds and started after the delayed panel release. Early runs that received fewer samples than expected were repeated using a non-interactive test panel. Measurements can vary with workload.

| Selected interval | Median observed interval | Samples in the test window |
| --- | ---: | ---: |
| 0.1 s | 0.100 s | 81 |
| 0.3 s | 0.299 s | 27 |
| 0.5 s | 0.500 s | 16 |
| 0.8 s | 0.800 s | 10 |

In the matched 0.5-second comparison, process-ranking updates went from 29 to 8 while both builds delivered 29 accepted samples. All four faster speeds kept valid CPU readings after warm-up. The test opened Settings, exercised repeated panel open and close, verified timed panel release, and obtained an 18 ms Ping result after reopening. The 0.8-second setting was also read back after a separate launch.

## 1.2 Ping

The app sent 17 successful ICMP echo probes to 1.1.1.1 during the open-panel check. Consecutive samples were 2.006 seconds apart on average. The app averaged 23.60 ms (14.34–31.48 ms), while Terminal's `ping -n -c 16 -i 2 -W 1200 1.1.1.1` averaged 22.36 ms (13.80–34.87 ms) during the same run. The two tools used separate packets.

In an instrumented release build, a 30-second window averaged 0.939% of one CPU core with the popover open and 0.015% closed in icon-only mode. Peak sampled physical footprint was 28.0 MB open and 27.1 MB closed.

The test covered no probes while closed, immediate sampling on reopen, pausing when Network is hidden, and the Unavailable display state with a simulated failure. The production release was built, launched, and inspected for row placement and live values.

## 1.1 baseline

The update was built and launched on an Apple M5 MacBook Air with 10 CPU cores, 10 GPU cores, 16 GB of RAM, and a 1 TB internal SSD. The test machine ran macOS 26.4 and Xcode 26.6. The active displays reported 60 Hz built-in and 144 Hz external.

## CPU discrepancy

On this Mac, a half-second busy loop produced about 11.995 million raw Mach CPU ticks and 499.817 million CPU nanoseconds. The M5 timebase was 125/3. Version 1.0 divided the raw ticks by elapsed nanoseconds, which could undercount per-process CPU by roughly 42×. Version 1.1 uses Mach ticks for both sides of the ratio.

With Roblox and Chrome open, corrected one-second MacBar samples often put Roblox around 48–52%. Apple’s command-line sampler also reported Roblox in that range during later one-second samples. A second comparison ran both samplers at two seconds against the same Roblox PID. Across ten overlapping, independently phased samples, MacBar averaged **29.42%** for Roblox versus **29.51%** in macOS `top`. Whole-system CPU averaged **10.90%** versus **11.61%**, respectively. Background helpers appeared in the ranked rows, and live CPU measurements included processes above 100%.

Activity Monitor’s live summary was inspected at its two-second setting. It showed 16 GB physical RAM and zero swap. The Mac locked before the final matched-window comparison could be repeated in its graphical process list, so the exact process comparison above uses Apple’s command-line sampler.

## Resource use

The instrumented optimized release sampled process CPU time and physical footprint for about 30 seconds per mode. It used the default two-second refresh when open. Footprint is the highest sample recorded during each window.

| Mode | Average CPU, in one-core units | Peak sampled physical footprint |
| --- | ---: | ---: |
| Closed, icon-only | 0.015% | 31.0 MB |
| Open, two-second refresh | 0.767% | 26.7 MB |

An earlier one-second build observed ~2.00% open CPU and 34.0 MB peak footprint during the Roblox workload. Faster polling can cost more CPU. Roblox frame rate was outside the measurements.

## Coverage

The native panel’s seven detail controls were opened in the desktop session, including battery, GPU engines, memory pressure, storage rates, and the two displays. Both process-ranking choices, the Settings button, the Activity Monitor shortcut, and Quit were exercised through the native control actions in an instrumented build. Both ranked lists contained five rows in descending order. Seven preference fields survived a full exit and relaunch of a separate test bundle. The lock interrupted the final graphical settings walkthrough. Launch at login registered successfully for an isolated test bundle and was restored to off. A controller test repeated preview, pin, and close 25 times and checked that one sampler ran only when needed. Simulated sleep and wake verified that pending sampling was cleared and the appropriate idle policy resumed.

The battery reading matched System Information at 96% maximum capacity and 68 cycles. The 10-core GPU and sampled device activity matched the IOKit accelerator fields. The startup volume’s capacity and free space matched the filesystem report. Network rates came from live Darwin interface counters. CPU and GPU temperatures and per-cluster CPU utilization remain unavailable through the sources used on this M5. A variable-refresh monitor may expose only a maximum. Some protected processes can appear in Activity Monitor while their counters are unavailable to MacBar Stats.

Physical pointer entry, full-screen Spaces, actual system sleep and wake, and a physical monitor reconnect require further hands-on testing.

## References

- [Apple XNU process and processor accounting](https://github.com/apple-oss-distributions/xnu/blob/main/doc/observability/recount.md)
- [Apple Activity Monitor memory categories](https://support.apple.com/guide/activity-monitor/view-memory-usage-actmntr1004/mac)
- [Apple Activity Monitor sampling intervals](https://support.apple.com/guide/activity-monitor/change-how-often-information-is-updated-actmntr2224/mac)
