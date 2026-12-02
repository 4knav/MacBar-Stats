import AppKit
import Combine
import ServiceManagement

enum PingReading: Equatable {
    case measuring
    case unavailable
    case milliseconds(Int)
}

@MainActor
final class Monitor: ObservableObject {
    private(set) var snapshot = Snapshot()
    private(set) var indicatorSnapshot = Snapshot()
    private(set) var cpuHistory: [Double?] = []
    private(set) var gpuHistory: [Double?] = []
    private(set) var processes: [ProcessRow] = []
    private(set) var displays: [DisplayReading] = []
    private(set) var ping: PingReading = .measuring
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginNeedsApproval = false
    @Published private(set) var loginError: String?
    @Published var preferences: Preferences {
        didSet {
            guard preferences != oldValue else { return }
            if let data = try? JSONEncoder().encode(preferences) {
                defaults.set(data, forKey: Self.preferencesKey)
            }
            if !preferences.shows(.cpu) { cpuHistory.removeAll(keepingCapacity: true) }
            if !preferences.shows(.gpu) { gpuHistory.removeAll(keepingCapacity: true) }
            if preferences.processSort != oldValue.processSort || preferences.hidden != oldValue.hidden {
                refreshProcessRows()
            }
            if preferences.indicator != oldValue.indicator || preferences.interval != oldValue.interval
                || preferences.hidden != oldValue.hidden {
                reschedule()
            } else {
                onUpdate?()
            }
        }
    }

    private static let preferencesKey = "monitorPreferences"
    private let defaults: UserDefaults
    private let worker = DispatchQueue(label: "com.macbarstats.sampling", qos: .utility)
    private let sampler = SystemSampler()
    private var timer: Timer?
    private var sampling = false
    private var revision = 0
    private var lastGraphSample = -Double.infinity
    private var panelVisible = false
    private var sleeping = false
    private let pingWorker = DispatchQueue(label: "com.macbarstats.ping", qos: .utility)
    private var pingTimer: Timer?
    private var pingInFlight = false
    private var pingGeneration = 0
    private struct ProcessIdentity {
        let startTime: UInt64
        let name: String
        let icon: NSImage?
    }
    private var processIdentity: [pid_t: ProcessIdentity] = [:]
    private var bundleIcons: [String: NSImage] = [:]
    var onUpdate: (() -> Void)?
    var onSample: ((_ slowReadingsChanged: Bool) -> Void)?
    var onPingUpdate: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.preferencesKey),
           var saved = try? JSONDecoder().decode(Preferences.self, from: data) {
            if !Preferences.refreshIntervals.contains(saved.interval) { saved.interval = Preferences().interval }
            preferences = saved
        } else {
            preferences = Preferences()
        }
        refreshLoginState()
    }

    func start() { reschedule() }

    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        lastGraphSample = -Double.infinity
        worker.async { [sampler] in sampler.resetPanelDeltas() }
        snapshot = Snapshot()
        processes = []
        if !visible {
            if cpuHistory.last.flatMap({ $0 }) != nil { cpuHistory = recording(nil, in: cpuHistory) }
            if gpuHistory.last.flatMap({ $0 }) != nil { gpuHistory = recording(nil, in: gpuHistory) }
        }
        reschedule()
    }

    func setSleeping(_ value: Bool) {
        guard value != sleeping else { return }
        sleeping = value
        worker.async { [sampler] in sampler.resetDeltas() }
        if value {
            snapshot = Snapshot()
            indicatorSnapshot = Snapshot()
            processes = []
            cpuHistory.removeAll(keepingCapacity: true)
            gpuHistory.removeAll(keepingCapacity: true)
        }
        reschedule()
    }

    func updateDisplays(for panelScreen: NSScreen?) {
        let connected = NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, NSScreen)? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return nil }
            return (number.uint32Value, screen)
        }
        let screens = Dictionary(uniqueKeysWithValues: connected)
        var ids = connected.map(\.0)
        var count: UInt32 = 0
        if CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 {
            var online = [CGDirectDisplayID](repeating: 0, count: Int(count))
            if CGGetOnlineDisplayList(count, &online, &count) == .success {
                ids += online.prefix(Int(count)).filter { screens[$0] == nil }
            }
        }
        displays = ids.map { id in
            let screen = screens[id]
            let mode = CGDisplayCopyDisplayMode(id)
            let current = mode?.refreshRate ?? 0
            let builtIn = CGDisplayIsBuiltin(id) != 0
            let width = mode?.pixelWidth ?? CGDisplayPixelsWide(id)
            let height = mode?.pixelHeight ?? CGDisplayPixelsHigh(id)
            return DisplayReading(id: id, name: screen?.localizedName
                                      ?? (builtIn ? "Built-in display" : "External display"),
                                  width: width, height: height,
                                  logicalWidth: screen.map { Int($0.frame.width.rounded()) } ?? mode?.width ?? width,
                                  logicalHeight: screen.map { Int($0.frame.height.rounded()) } ?? mode?.height ?? height,
                                  refresh: current.isFinite && current > 0 ? current : nil,
                                  maximumRefresh: screen?.maximumFramesPerSecond ?? 0,
                                  builtIn: builtIn,
                                  panelDisplay: screen != nil && screen == panelScreen)
        }
        if panelVisible { onUpdate?() }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        loginError = nil
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = error.localizedDescription
        }
        refreshLoginState()
    }

    func refreshLoginState() {
        let status = SMAppService.mainApp.status
        loginNeedsApproval = status == .requiresApproval
        loginEnabled = status == .enabled || loginNeedsApproval
    }

    private func reschedule() {
        updatePingSchedule()
        revision += 1
        timer?.invalidate()
        timer = nil
        onUpdate?()
        let needsIndicator = preferences.indicator != .icon && preferences.indicator != .temperature
        let needsPanelSamples = panelVisible && Statistic.allCases.contains { $0 != .display && preferences.shows($0) }
        guard !sleeping, needsPanelSamples || needsIndicator else { return }
        let sampleInterval = panelVisible ? preferences.interval : max(5, preferences.interval * 2)
        let timer = Timer(timeInterval: sampleInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer.tolerance = min(0.5, sampleInterval * 0.15)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        sample()
    }

    private func updatePingSchedule() {
        let active = panelVisible && !sleeping && preferences.shows(.network)
        guard active != (pingTimer != nil) else { return }
        pingGeneration += 1
        ping = .measuring
        pingTimer?.invalidate()
        pingTimer = nil
        guard active else { return }

        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.samplePing() }
        }
        timer.tolerance = 0.10
        RunLoop.main.add(timer, forMode: .common)
        pingTimer = timer
        samplePing()
    }

    private func samplePing() {
        guard pingTimer != nil, !pingInFlight else { return }
        pingInFlight = true
        let generation = pingGeneration
        pingWorker.async { [weak self] in
            let milliseconds = MBMeasurePing()
            let result: PingReading = milliseconds >= 0 ? .milliseconds(Int(milliseconds.rounded())) : .unavailable
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pingInFlight = false
                guard self.pingGeneration == generation else {
                    // An old probe can finish after a quick close and reopen.
                    self.samplePing()
                    return
                }
                if self.ping != result {
                    self.ping = result
                    self.onPingUpdate?()
                }
            }
        }
    }

    private func sample() {
        guard !sampling, !sleeping, timer != nil else { return }
        let request = SampleRequest(visible: panelVisible, preferences: preferences)
        let version = revision
        sampling = true
        worker.async { [sampler, weak self] in
            let result = sampler.read(request)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.sampling = false
                guard version == self.revision else {
                    self.sample()
                    return
                }
                self.accept(result)
            }
        }
    }

    private func accept(_ result: Snapshot) {
        indicatorSnapshot = result
        var slowReadingsChanged = false
        if panelVisible {
            let processChanged = snapshot.processSampleReady != result.processSampleReady
                || snapshot.cpuProcesses != result.cpuProcesses || snapshot.memoryProcesses != result.memoryProcesses
            slowReadingsChanged = processChanged || snapshot.storage != result.storage
                || snapshot.battery != result.battery || snapshot.thermal != result.thermal
            snapshot = result
            if processChanged { refreshProcessRows() }

            let now = ProcessInfo.processInfo.systemUptime
            if preferences.interval >= 1 || now - lastGraphSample >= 0.95 {
                lastGraphSample = now
                if preferences.shows(.cpu) {
                    cpuHistory = recording(result.cpu?.usage, in: cpuHistory)
                }
                if preferences.shows(.gpu) {
                    gpuHistory = recording(result.gpu?.usage, in: gpuHistory)
                }
            }
        }
        onSample?(slowReadingsChanged)
    }

    func releasePanelCaches() {
        guard !panelVisible else { return }
        processIdentity.removeAll()
        bundleIcons.removeAll()
    }

    private func recording(_ value: Double?, in history: [Double?]) -> [Double?] {
        var samples = history
        if samples.count == 48 { samples.removeFirst() }
        samples.append(value)
        return samples
    }

    private func refreshProcessRows() {
        guard panelVisible, preferences.shows(.processes) else {
            processes = []
            return
        }
        let readings = preferences.processSort == .cpu ? snapshot.cpuProcesses : snapshot.memoryProcesses
        if processIdentity.count > 48 {
            processIdentity = processIdentity.filter { pid, _ in readings.contains { $0.id == pid } }
        }
        if bundleIcons.count > 32 { bundleIcons.removeAll(keepingCapacity: true) }
        processes = readings.map { reading in
            let identity = identity(for: reading)
            return ProcessRow(reading: reading, name: identity.name, icon: identity.icon)
        }
    }

    private func identity(for reading: ProcessReading) -> ProcessIdentity {
        let pid = reading.id
        if let cached = processIdentity[pid], cached.startTime == reading.startTime { return cached }
        let app = NSRunningApplication(processIdentifier: pid)
        var nameBuffer = [CChar](repeating: 0, count: 256)
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        let name = MBProcessName(pid, &nameBuffer, UInt32(nameBuffer.count)) > 0
            ? String(cString: nameBuffer) : nil
        let path = MBProcessPath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0
            ? String(cString: pathBuffer) : nil
        let executable = path.map { URL(fileURLWithPath: $0) }
        let displayName = app?.localizedName ?? name ?? executable?.lastPathComponent ?? "Process \(pid)"
        let bundlePath: String? = if let executable,
            let bundle = executable.pathComponents.firstIndex(where: { $0.hasSuffix(".app") }) {
            NSString.path(withComponents: Array(executable.pathComponents.prefix(bundle + 1)))
        } else {
            app?.bundleURL?.path
        }
        var icon: NSImage?
        if let bundlePath {
            icon = bundleIcons[bundlePath]
            if icon == nil {
                icon = rasterIcon(NSWorkspace.shared.icon(forFile: bundlePath))
                if let icon { bundleIcons[bundlePath] = icon }
            }
        } else if let source = app?.icon {
            icon = rasterIcon(source)
        }
        let identity = ProcessIdentity(startTime: reading.startTime, name: displayName, icon: icon)
        processIdentity[pid] = identity
        return identity
    }

    private func rasterIcon(_ source: NSImage) -> NSImage? {
        let pixels = 48
        let size = NSSize(width: 16, height: 16)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        source.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels),
                    from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.cgImage.map { NSImage(cgImage: $0, size: size) }
    }
}
