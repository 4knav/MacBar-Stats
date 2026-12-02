import AppKit

enum Statistic: String, CaseIterable, Identifiable {
    case cpu, gpu, memory, storage, temperature, battery, network, display, processes
    var id: Self { self }

    var title: String {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: "Memory"
        case .storage: "Storage"
        case .temperature: "Temperature & thermal state"
        case .battery: "Battery"
        case .network: "Network"
        case .display: "Displays"
        case .processes: "Top Processes"
        }
    }
}

enum Indicator: String, CaseIterable, Identifiable {
    case cpu = "CPU", gpu = "GPU", memory = "RAM", temperature = "Temperature", icon = "Icon only"
    var id: Self { self }
}

enum PanelAppearance: String, CaseIterable, Identifiable {
    case dark = "Dark", light = "Light", system = "System"
    var id: Self { self }

    var appKitAppearance: NSAppearance? {
        switch self {
        case .dark: NSAppearance(named: .darkAqua)
        case .light: NSAppearance(named: .aqua)
        case .system: nil
        }
    }
}

enum TemperatureUnit: String, CaseIterable, Identifiable {
    case celsius = "Celsius", fahrenheit = "Fahrenheit"
    var id: Self { self }
    var symbol: String { self == .celsius ? "°C" : "°F" }
}

enum ProcessSort: String, CaseIterable, Identifiable {
    case cpu = "CPU %", memory = "Memory"
    var id: Self { self }
}

struct Preferences: Codable, Equatable {
    static let refreshIntervals: [Double] = [0.1, 0.3, 0.5, 0.8, 1, 2, 5]

    var hover = true
    var indicator: Indicator = .icon
    var interval = 2.0
    var hidden: Set<Statistic> = []
    var temperature: TemperatureUnit = .celsius
    var appearance: PanelAppearance = .dark
    var processSort: ProcessSort = .cpu

    func shows(_ statistic: Statistic) -> Bool { !hidden.contains(statistic) }
}

extension Statistic: Codable {}
extension Indicator: Codable {}
extension PanelAppearance: Codable {}
extension TemperatureUnit: Codable {}
extension ProcessSort: Codable {}

struct CPUReading {
    let usage: Double?
    let cores: Int
    let clusters: [(name: String, cores: Int)]
}

struct GPUReading {
    let usage: Double?
    let cores: Int?
    let renderer: Double?
    let tiler: Double?
}

struct MemoryReading {
    let used: UInt64
    let total: UInt64
    let cached: UInt64
    let wired: UInt64
    let compressed: UInt64
    let swap: UInt64?
    let pressure: String?
    var available: UInt64 { total - used }
    var fraction: Double { Double(used) / Double(total) }
}

struct StorageReading: Equatable {
    let total: UInt64
    let available: UInt64
    let deviceCapacity: UInt64?
    let throughput: Throughput?
    var used: UInt64 { total - available }
    var fraction: Double { Double(used) / Double(total) }
}

struct BatteryReading: Equatable {
    let percent: Int?
    let charging: Bool
    let pluggedIn: Bool
    let health: Int?
    let healthEstimated: Bool
    let condition: String?
    let cycles: Int?
    let remaining: TimeInterval?
    let batteryWatts: Double?
    let systemWatts: Double?
}

struct Throughput: Equatable {
    let inbound: Double
    let outbound: Double
}

struct ThermalReading: Equatable {
    let state: ProcessInfo.ThermalState
    let speedLimit: Int?
    let schedulerLimit: Int?
    let availableCPUs: Int?
}

struct ProcessReading: Identifiable, Equatable {
    let id: pid_t
    let startTime: UInt64
    let cpu: Double?
    let memory: UInt64
}

struct ProcessRow: Identifiable {
    let reading: ProcessReading
    let name: String
    let icon: NSImage?
    var id: pid_t { reading.id }
}

struct DisplayReading: Identifiable {
    let id: CGDirectDisplayID
    let name: String
    let width: Int
    let height: Int
    let logicalWidth: Int
    let logicalHeight: Int
    let refresh: Double?
    let maximumRefresh: Int
    let builtIn: Bool
    let panelDisplay: Bool

    var resolution: String { "\(width) × \(height)" }
    var logicalResolution: String? {
        guard logicalWidth != width || logicalHeight != height else { return nil }
        return "\(logicalWidth) × \(logicalHeight)"
    }

    var refreshLabel: String {
        if let refresh {
            return abs(refresh.rounded() - refresh) < 0.01
                ? "\(Int(refresh.rounded())) Hz"
                : String(format: "%.2f Hz", refresh)
        }
        return maximumRefresh > 0 ? "Up to \(maximumRefresh) Hz" : "Unavailable"
    }
}

struct Snapshot {
    var cpu: CPUReading?
    var gpu: GPUReading?
    var memory: MemoryReading?
    var storage: StorageReading?
    var battery: BatteryReading?
    var network: Throughput?
    var thermal: ThermalReading?
    var cpuProcesses: [ProcessReading] = []
    var memoryProcesses: [ProcessReading] = []
    var processSampleReady = false
}

enum Units {
    static func percent(_ fraction: Double?) -> String {
        fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
    }

    static func bytes(_ bytes: UInt64, binary: Bool = false) -> String {
        let (value, unit) = scaled(Double(bytes), base: binary ? 1024 : 1000)
        let digits = unit == "B" || value >= 100 || value.rounded() == value ? 0 : 1
        return String(format: "%.*f %@", digits, value, unit)
    }

    static func rate(_ bytes: Double) -> String {
        let (display, unit) = scaled(bytes, base: 1000)
        return String(format: "%.*f %@/s", unit == "B" || display >= 100 ? 0 : 1, display, unit)
    }

    private static func scaled(_ input: Double, base: Double) -> (Double, String) {
        var value = input
        let units = ["B", "KB", "MB", "GB", "TB"]
        var unit = 0
        while value >= base, unit < units.count - 1 {
            value /= base
            unit += 1
        }
        return (value, units[unit])
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }
}
