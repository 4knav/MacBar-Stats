# MacBar Stats 1.3

MacBar Stats is a menu bar monitor for macOS. Only Ping needs an internet connection. The included app runs on Apple silicon with macOS 14 or later. This update keeps the original status item, preferences, and controls and uses lightweight AppKit rows and Core Animation for the live panel.

[Download MacBar Stats 1.3 for Apple silicon](https://github.com/4knav/MacBar-Stats/raw/refs/heads/downloads/MacBar-Stats-1.3-macOS-arm64.zip)

## Install and use

1. Quit any running copy of MacBar Stats. Copy the new **MacBar Stats.app** to **Applications**, then open it. The waveform icon appears in the menu bar.
2. Hover for a preview. Click the status icon to pin the panel, and click it again or press Escape to close it.
3. Click a metric with a chevron for details. The process menu switches the five ranked rows between CPU and memory. Hover over a process name to see its PID.
4. Open **Settings** to select the menu bar reading, refresh interval, available statistics, temperature units, and appearance, or enable launch at login. **Open Activity Monitor** opens Apple’s utility.

Choose 0.1, 0.3, 0.5, 0.8, 1, 2, or 5 seconds for the panel refresh. CPU, GPU, memory, and network throughput follow the selected interval. At faster speeds, process rankings update about every two seconds, the graphs draw about once per second, and Ping keeps its two-second interval. Faster refresh settings use more CPU.

Icon-only and a two-second panel refresh are the defaults for new preferences. Previous choices carry forward. The app is ad-hoc signed for local use.

## Build from source

Open **MacBar Stats.xcodeproj**, select the shared **MacBar Stats** scheme and **My Mac**, then choose **Product → Run**. The multi-resolution icon is at `MacBarStats/AppIcon.icns`.

```sh
xcodebuild -project "MacBar Stats.xcodeproj" -scheme "MacBar Stats" \
  -configuration Release -destination "generic/platform=macOS" \
  -derivedDataPath build ARCHS=arm64 build
```

The build appears at `build/Build/Products/Release/MacBar Stats.app`.

## How readings are calculated

| Section | What MacBar Stats reads |
| --- | --- |
| CPU | Overall use is busy time divided by total CPU time from Mach host counters. Each process uses the change in its Mach CPU ticks divided by the elapsed Mach ticks for that PID. One fully busy core is 100%, so a multithreaded process can exceed 100%. Processes are matched by PID and start time. |
| Processes | Every process macOS permits the app to inspect is eligible, including background helpers. Memory ranking uses each process’s physical footprint. Applications and their helpers have separate rows. |
| GPU | The IOKit accelerator reports device, renderer, and tiler activity and the detected core count. The driver controls its measurement window. Missing driver properties appear as unavailable. |
| Memory | Installed RAM minus free and reclaimable cached memory gives the used estimate. Speculative pages are counted once. Detail rows show cached, wired, compressed, and swap memory, plus the macOS memory-pressure level. |
| Storage | Utilization uses the startup volume’s capacity and current free space. Physical drive capacity is listed separately. Read and write rates come from internal I/O counters. |
| Battery | IOPowerSources reports charge, power source, and remaining discharge time. Smart-battery telemetry supplies cycles and power. System Information’s maximum-capacity and condition fields are cached for 30 minutes. A raw capacity ratio is explicitly marked as an estimate if that source is unavailable. |
| Network | Differences in 64-bit interface counters show rates for active Ethernet and Wi-Fi links. Ping measures ICMP round-trip latency to 1.1.1.1 every two seconds while Network is visible in the popover. Probing pauses with the popover closed or during sleep. New links establish a baseline. VPN traffic is counted on its underlying network link. |
| Displays and thermals | Core Graphics lists online displays and reports the current mode’s resolution and fixed refresh rate. An adaptive display that only reports its maximum shows “Up to.” Foundation reports thermal pressure, and IOKit supplies CPU limits where available. |

System metrics use one sampling timer and one serial worker queue. Graphs keep 48 samples. The app releases the hidden panel and cached process icons after eight seconds closed. A numeric menu bar indicator polls at least five seconds apart while the panel is closed. Icon-only mode stops sampling while closed. System Information runs only when battery information is needed and the cached result has expired.

See [Verification](Testing.md) for the measurements, cross-checks, and remaining limitations.
