import Darwin
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt

struct SampleRequest {
    let visible: Bool
    let preferences: Preferences

    func needs(_ statistic: Statistic) -> Bool {
        if visible && preferences.shows(statistic) { return true }
        switch preferences.indicator {
        case .cpu: return statistic == .cpu
        case .gpu: return statistic == .gpu
        case .memory: return statistic == .memory
        case .temperature, .icon: return false
        }
    }
}

private struct ByteCounters {
    let inbound: UInt64
    let outbound: UInt64
}

/// All state in this type belongs to the monitor's serial sampling queue.
final class SystemSampler: @unchecked Sendable {
    private let host = mach_host_self()
    private let physicalMemory = ProcessInfo.processInfo.physicalMemory
    private lazy var cpuCores = Int(sysctlValue("hw.physicalcpu", default: Int32(0))).nonzero
        ?? ProcessInfo.processInfo.processorCount
    private lazy var clusters = readClusters()
    private var previousCPU: host_cpu_load_info_data_t?
    private var lastCPUUsage: Double?
    private var memoryDetails: (time: Double, swap: UInt64?, pressure: String?)?
    private var processSample: (time: Double, cpu: [ProcessReading], memory: [ProcessReading], ready: Bool)?
    private var interfaces = [MBInterfaceCounters](repeating: MBInterfaceCounters(), count: 64)
    private var previousNetwork: (time: Double, values: [String: ByteCounters])?
    private var previousDisk: (time: Double, values: [UInt64: ByteCounters])?
    private var pids = [pid_t](repeating: 0, count: 512)
    private var previousProcesses: [pid_t: MBProcessCounters] = [:]
    private var currentProcesses: [pid_t: MBProcessCounters] = [:]
    private var lastHealthCheck: Double?
    private var batteryHealth: (maximum: Int?, condition: String?, cycles: Int?)?
    private var storageCapacity: (time: Double, total: UInt64, free: UInt64)?
    private var physicalStorage: (time: Double, size: UInt64)?
    private var gpuService: io_service_t = 0
    private var gpuCores: Int?
    private var lastBattery: (time: Double, value: BatteryReading?)?
    private var lastThermalLimits: (time: Double, speed: Int?, scheduler: Int?, cpus: Int?)?
    private var lastDiskSample: (time: Double, throughput: Throughput?)?

    deinit {
        mach_port_deallocate(mach_task_self_, host)
        if gpuService != 0 { IOObjectRelease(gpuService) }
    }

    func resetDeltas() {
        resetPanelDeltas()
        lastHealthCheck = nil
        lastBattery = nil
        memoryDetails = nil
        lastThermalLimits = nil
        storageCapacity = nil
        physicalStorage = nil
    }

    func resetPanelDeltas() {
        previousCPU = nil
        lastCPUUsage = nil
        previousNetwork = nil
        previousDisk = nil
        lastDiskSample = nil
        processSample = nil
        previousProcesses.removeAll(keepingCapacity: true)
        currentProcesses.removeAll(keepingCapacity: true)
    }

    func read(_ request: SampleRequest) -> Snapshot {
        let now = ProcessInfo.processInfo.systemUptime
        var sample = Snapshot()
        if request.needs(.cpu) {
            sample.cpu = readCPU()
        } else {
            previousCPU = nil
            lastCPUUsage = nil
        }
        if request.needs(.gpu) { sample.gpu = readGPU() }
        if request.needs(.memory) { sample.memory = readMemory(now) }
        if request.needs(.storage) {
            sample.storage = readStorage(now)
        } else {
            previousDisk = nil
            lastDiskSample = nil
        }
        if request.needs(.temperature) { sample.thermal = readThermal(now) }
        if request.needs(.network) { sample.network = readNetwork() } else { previousNetwork = nil }
        if request.needs(.processes) {
            if processSample.map({ now - $0.time >= 1.95 }) ?? true {
                let (cpu, memory, ready) = readProcesses()
                processSample = (now, cpu, memory, ready)
            }
            if let processSample {
                sample.cpuProcesses = processSample.cpu
                sample.memoryProcesses = processSample.memory
                sample.processSampleReady = processSample.ready
            }
        } else if processSample != nil {
            processSample = nil
            previousProcesses.removeAll(keepingCapacity: true)
            currentProcesses.removeAll(keepingCapacity: true)
        }
        if request.needs(.battery) {
            if lastBattery.map({ now - $0.time >= 3.5 }) ?? true {
                lastBattery = (now, readBattery(now))
            }
            sample.battery = lastBattery?.value
        }
        return sample
    }

    private func readCPU() -> CPUReading {
        var ticks = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size /
            MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &ticks) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            if let previousCPU {
                // Mach's 32-bit counters wrap during a long uptime.
                let current = ticks.cpu_ticks
                let previous = previousCPU.cpu_ticks
                let busy = UInt64(current.0 &- previous.0) + UInt64(current.1 &- previous.1)
                    + UInt64(current.3 &- previous.3)
                let total = busy + UInt64(current.2 &- previous.2)
                // A fast poll can receive the same cached ticks from macOS.
                if total > 0 { lastCPUUsage = Double(busy) / Double(total) }
            }
            previousCPU = ticks
        } else {
            previousCPU = nil
            lastCPUUsage = nil
        }
        return CPUReading(usage: lastCPUUsage, cores: cpuCores, clusters: clusters)
    }

    private func readClusters() -> [(String, Int)] {
        let count = Int(sysctlValue("hw.nperflevels", default: Int32(0)))
        guard (2...8).contains(count) else { return [] }
        return (0..<count).compactMap { level in
            let prefix = "hw.perflevel\(level)"
            let cores = Int(sysctlValue("\(prefix).physicalcpu", default: Int32(0)))
            guard cores > 0, let name = sysctlString("\(prefix).name") else { return nil }
            return (name, cores)
        }
    }

    private func readGPU() -> GPUReading? {
        if gpuService == 0 {
            gpuService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
            gpuCores = positive(property(gpuService, "gpu-core-count"))
        }
        guard gpuService != 0 else { return nil }
        let statistics = property(gpuService, "PerformanceStatistics") as? [String: Any]
        let cores = gpuCores
        func fraction(_ key: String) -> Double? {
            (statistics?[key] as? NSNumber)?.doubleValue.flatMapIfFinite(in: 0...100)
                .map { $0 / 100 }
        }
        let usage = fraction("Device Utilization %")
        if statistics == nil && positive(property(gpuService, "gpu-core-count")) == nil {
            IOObjectRelease(gpuService)
            gpuService = 0
            gpuCores = nil
        }
        return GPUReading(usage: usage, cores: cores, renderer: fraction("Renderer Utilization %"),
                          tiler: fraction("Tiler Utilization %"))
    }

    private func readMemory(_ now: Double) -> MemoryReading? {
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride /
            MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, physicalMemory > 0 else { return nil }
        let pageSize = UInt64(vm_kernel_page_size)
        let cached = min(physicalMemory,
            (UInt64(vm.external_page_count) + UInt64(vm.purgeable_count)) * pageSize)
        // The VM free count includes speculative pages, which are also file cache.
        let free = UInt64(vm.free_count - min(vm.free_count, vm.speculative_count)) * pageSize
        let used = physicalMemory - min(physicalMemory, free + cached)
        if memoryDetails.map({ now - $0.time >= 1 }) ?? true {
            var swap = xsw_usage()
            var length = MemoryLayout<xsw_usage>.size
            let hasSwap = sysctlbyname("vm.swapusage", &swap, &length, nil, 0) == 0
            let pressure: String?
            switch sysctlValue("kern.memorystatus_vm_pressure_level", default: Int32(0)) {
            case 1: pressure = "Normal"
            case 2: pressure = "Elevated"
            case 4: pressure = "Critical"
            default: pressure = nil
            }
            memoryDetails = (now, hasSwap ? swap.xsu_used : nil, pressure)
        }
        return MemoryReading(used: used, total: physicalMemory, cached: cached,
                             wired: UInt64(vm.wire_count) * pageSize,
                             compressed: UInt64(vm.compressor_page_count) * pageSize,
                             swap: memoryDetails?.swap, pressure: memoryDetails?.pressure)
    }

    private func readStorage(_ now: Double) -> StorageReading? {
        if storageCapacity == nil || now - (storageCapacity?.time ?? 0) >= 5 {
            let path = FileManager.default.fileExists(atPath: "/System/Volumes/Data")
                ? "/System/Volumes/Data" : "/"
            if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path),
               let size = attributes[.systemSize] as? NSNumber, size.uint64Value > 0,
               let free = attributes[.systemFreeSize] as? NSNumber {
                storageCapacity = (now, size.uint64Value, min(size.uint64Value, free.uint64Value))
            } else {
                storageCapacity = nil
            }
        }
        if lastDiskSample.map({ now - $0.time >= 1.75 }) ?? true {
            let counters = readDiskCounters(now)
            let sampledAt = ProcessInfo.processInfo.systemUptime
            let throughput = rate(previous: previousDisk, current: counters, now: sampledAt)
            previousDisk = counters.map { (sampledAt, $0) }
            lastDiskSample = (now, throughput)
        }
        guard let storageCapacity else { return nil }
        return StorageReading(total: storageCapacity.total, available: storageCapacity.free,
                              deviceCapacity: physicalStorage?.size, throughput: lastDiskSample?.throughput)
    }

    private func readDiskCounters(_ now: Double) -> [UInt64: ByteCounters]? {
        var driverIterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"),
                                          &driverIterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(driverIterator) }
        var counters: [UInt64: ByteCounters] = [:]
        var internalSize: UInt64 = 0
        let refreshCapacity = physicalStorage == nil || now - (physicalStorage?.time ?? 0) >= 15
        while case let driver = IOIteratorNext(driverIterator), driver != 0 {
            defer { IOObjectRelease(driver) }
            let characteristics = IORegistryEntrySearchCFProperty(driver, kIOServicePlane,
                "Protocol Characteristics" as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
            guard (characteristics as? [String: Any])?["Physical Interconnect Location"] as? String
                == "Internal" else { continue }
            var identity: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(driver, &identity) == KERN_SUCCESS,
               let statistics = property(driver, "Statistics") as? [String: Any],
               let read = statistics["Bytes (Read)"] as? NSNumber,
               let written = statistics["Bytes (Write)"] as? NSNumber {
                counters[identity] = ByteCounters(inbound: read.uint64Value, outbound: written.uint64Value)
            }
            if refreshCapacity {
                var children: io_iterator_t = 0
                if IORegistryEntryGetChildIterator(driver, kIOServicePlane, &children) == KERN_SUCCESS {
                    while case let child = IOIteratorNext(children), child != 0 {
                        if (property(child, "Whole") as? Bool) == true,
                           let size = property(child, "Size") as? NSNumber {
                            internalSize += size.uint64Value
                        }
                        IOObjectRelease(child)
                    }
                    IOObjectRelease(children)
                }
            }
        }
        if refreshCapacity {
            physicalStorage = internalSize > 0 ? (now, internalSize) : nil
        }
        return counters.isEmpty ? nil : counters
    }

    private func readBattery(_ now: Double) -> BatteryReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef],
              let battery = sources.lazy.compactMap({
                  IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any]
              }).first(where: { ($0[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType })
        else { return nil }

        let current = (battery[kIOPSCurrentCapacityKey] as? NSNumber)?.intValue
        let maximum = positive(battery[kIOPSMaxCapacityKey])
        let percent = if let current, current >= 0, let maximum {
            min(100, Int((100.0 * Double(current) / Double(maximum)).rounded()))
        } else { nil as Int? }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        defer { if service != 0 { IOObjectRelease(service) } }
        let design = positive(property(service, "DesignCapacity"))
        let nominal = positive(property(service, "NominalChargeCapacity"))
            ?? positive(property(service, "AppleRawMaxCapacity"))
        let estimatedHealth = if let design, let nominal {
            min(100, Int((100.0 * Double(nominal) / Double(design)).rounded()))
        } else { nil as Int? }
        let liveCycles = (property(service, "CycleCount") as? NSNumber)?.intValue
        if lastHealthCheck.map({ now - $0 >= 1800 }) ?? true {
            lastHealthCheck = now
            batteryHealth = readSystemBatteryHealth()
        }
        let health = batteryHealth?.maximum ?? estimatedHealth
        let cycles = liveCycles ?? batteryHealth?.cycles
        let charging = battery[kIOPSIsChargingKey] as? Bool ?? false
        let pluggedIn = battery[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
        let estimate = IOPSGetTimeRemainingEstimate()
        let remaining = !pluggedIn && estimate.isFinite && estimate > 0 ? estimate : nil

        let voltage = positive(property(service, "Voltage"))
        let currentMilliamp = (property(service, "Amperage") as? NSNumber)?.int64Value
        let batteryWatts = if let voltage, let currentMilliamp {
            (Double(voltage) * Double(currentMilliamp) / 1_000_000).flatMapIfFinite(in: -250...250)
        } else { nil as Double? }
        let telemetry = property(service, "PowerTelemetryData") as? [String: Any]
        let systemWatts = (telemetry?["SystemLoad"] as? NSNumber).flatMap {
            ($0.doubleValue / 1000).flatMapIfFinite(in: 0...1000)
        }
        return BatteryReading(percent: percent, charging: charging, pluggedIn: pluggedIn,
                              health: health, healthEstimated: batteryHealth?.maximum == nil,
                              condition: batteryHealth?.condition, cycles: cycles,
                              remaining: remaining, batteryWatts: batteryWatts, systemWatts: systemWatts)
    }

    // System Information publishes Apple's managed maximum-capacity figure. The
    // raw battery capacity ratio can differ when macOS manages charging.
    private func readSystemBatteryHealth() -> (maximum: Int?, condition: String?, cycles: Int?)? {
        let task = Process()
        let output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        task.arguments = ["-json", "-timeout", "5", "SPPowerDataType"]
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0,
              let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let groups = result["SPPowerDataType"] as? [[String: Any]],
              let health = groups.lazy.compactMap({ $0["sppower_battery_health_info"] as? [String: Any] }).first
        else { return nil }
        let parsed = (health["sppower_battery_health_maximum_capacity"] as? String)
            .flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: " %"))) }
        let maximum = parsed.flatMap { (0...100).contains($0) ? $0 : nil }
        return (maximum, health["sppower_battery_health"] as? String,
                (health["sppower_battery_cycle_count"] as? NSNumber)?.intValue)
    }

    private func readThermal(_ now: Double) -> ThermalReading {
        if lastThermalLimits.map({ now - $0.time >= 4 }) ?? true {
            var limits: Unmanaged<CFDictionary>?
            let result = IOPMCopyCPUPowerStatus(&limits)
            let dictionary = limits?.takeRetainedValue() as? [String: Any]
            let values = result == kIOReturnSuccess ? dictionary : nil
            lastThermalLimits = (now, positive(values?[kIOPMCPUPowerLimitProcessorSpeedKey]),
                                 positive(values?[kIOPMCPUPowerLimitSchedulerTimeKey]),
                                 positive(values?[kIOPMCPUPowerLimitProcessorCountKey]))
        }
        return ThermalReading(state: ProcessInfo.processInfo.thermalState,
                              speedLimit: lastThermalLimits?.speed,
                              schedulerLimit: lastThermalLimits?.scheduler,
                              availableCPUs: lastThermalLimits?.cpus)
    }

    private func readNetwork() -> Throughput? {
        let count = MBReadNetwork(&interfaces, Int32(interfaces.count))
        guard count >= 0 else {
            previousNetwork = nil
            return nil
        }
        var values: [String: ByteCounters] = [:]
        for var interface in interfaces.prefix(Int(count)) {
            let name = String(cString: MBInterfaceName(&interface))
            values["\(interface.index):\(name)"] = ByteCounters(inbound: interface.received,
                                                              outbound: interface.sent)
        }
        let previous = previousNetwork
        let sampledAt = ProcessInfo.processInfo.systemUptime
        previousNetwork = (sampledAt, values)
        return rate(previous: previous, current: values, now: sampledAt)
    }

    private func rate<Key: Hashable>(previous: (time: Double, values: [Key: ByteCounters])?,
                                     current: [Key: ByteCounters]?, now: Double) -> Throughput? {
        guard let previous, let current, now > previous.time else { return nil }
        var inbound = 0.0
        var outbound = 0.0
        var matched = false
        for (key, counters) in current {
            guard let old = previous.values[key], counters.inbound >= old.inbound,
                  counters.outbound >= old.outbound else { continue }
            matched = true
            inbound += Double(counters.inbound - old.inbound)
            outbound += Double(counters.outbound - old.outbound)
        }
        if !matched && !current.isEmpty { return nil }
        let interval = now - previous.time
        return Throughput(inbound: inbound / interval, outbound: outbound / interval)
    }

    private func readProcesses() -> ([ProcessReading], [ProcessReading], Bool) {
        var count = Int(MBListProcessIDs(&pids, Int32(pids.count)))
        while count == pids.count && pids.count < 1_048_576 {
            pids = [pid_t](repeating: 0, count: pids.count * 2)
            count = Int(MBListProcessIDs(&pids, Int32(pids.count)))
        }
        guard count > 0 else {
            previousProcesses.removeAll(keepingCapacity: true)
            return ([], [], true)
        }
        var cpu: [ProcessReading] = []
        var memory: [ProcessReading] = []
        cpu.reserveCapacity(6)
        memory.reserveCapacity(6)
        for pid in pids.prefix(count) where pid > 0 {
            var process = MBProcessCounters()
            guard MBReadProcess(pid, &process) else { continue }
            currentProcesses[pid] = process
            var usage: Double?
            if let old = previousProcesses[pid], old.startTime == process.startTime,
               process.cpuTicks >= old.cpuTicks, process.sampledAt > old.sampledAt {
                usage = Double(process.cpuTicks - old.cpuTicks) / Double(process.sampledAt - old.sampledAt)
            }
            let reading = ProcessReading(id: pid, startTime: process.startTime,
                                         cpu: usage, memory: process.footprintBytes)
            if reading.cpu != nil {
                insertRanked(reading, into: &cpu) {
                    let left = $0.cpu ?? 0
                    let right = $1.cpu ?? 0
                    return left == right ? $0.id < $1.id : left > right
                }
            }
            if reading.memory > 0 {
                insertRanked(reading, into: &memory) {
                    $0.memory == $1.memory ? $0.id < $1.id : $0.memory > $1.memory
                }
            }
        }
        let ready = currentProcesses.isEmpty || !previousProcesses.isEmpty
        swap(&previousProcesses, &currentProcesses)
        currentProcesses.removeAll(keepingCapacity: true)
        return (cpu, memory, ready)
    }

    private func insertRanked(_ reading: ProcessReading, into ranking: inout [ProcessReading],
                              precedes: (ProcessReading, ProcessReading) -> Bool) {
        if ranking.count == 5, let last = ranking.last, !precedes(reading, last) { return }
        let position = ranking.firstIndex { precedes(reading, $0) } ?? ranking.endIndex
        ranking.insert(reading, at: position)
        if ranking.count > 5 { ranking.removeLast() }
    }
}

private func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    guard entry != 0 else { return nil }
    return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue()
}

private func positive(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, number.intValue > 0 else { return nil }
    return number.intValue
}

private func sysctlValue<T>(_ key: String, default fallback: T) -> T {
    var value = fallback
    var length = MemoryLayout<T>.size
    let result = withUnsafeMutableBytes(of: &value) {
        sysctlbyname(key, $0.baseAddress, &length, nil, 0)
    }
    return result == 0 ? value : fallback
}

private func sysctlString(_ key: String) -> String? {
    var length = 0
    guard sysctlbyname(key, nil, &length, nil, 0) == 0, (1...256).contains(length) else { return nil }
    var data = [CChar](repeating: 0, count: length + 1)
    guard sysctlbyname(key, &data, &length, nil, 0) == 0 else { return nil }
    return String(cString: data)
}

private extension Int {
    var nonzero: Int? { self > 0 ? self : nil }
}

private extension Double {
    func flatMapIfFinite(in range: ClosedRange<Double>) -> Double? {
        isFinite && range.contains(self) ? self : nil
    }
}
