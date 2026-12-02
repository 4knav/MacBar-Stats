import AppKit
import QuartzCore

struct PanelActions {
    let settings: () -> Void
    let quit: () -> Void
    let activityMonitor: () -> Void
    let sort: (ProcessSort) -> Void
    let resize: (CGFloat) -> Void
}

/// The status icon is a template so the menu bar adapts it to the active wallpaper.
enum Brand {
    static func mark(in rect: CGRect) -> CGPath {
        let points: [(CGFloat, CGFloat)] = [
            (0, 0.40), (0.20, 0.40), (0.34, 0.66), (0.45, 0.23),
            (0.61, 0.86), (0.73, 0.40), (1, 0.40)
        ]
        let path = CGMutablePath()
        path.addLines(between: points.map {
            CGPoint(x: rect.minX + rect.width * $0.0, y: rect.minY + rect.height * $0.1)
        })
        return path
    }

    static func statusImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 14), flipped: false) { rect in
            paintMark(in: rect.insetBy(dx: 1.0, dy: 0.6), color: .black, width: 1.55)
        }
        image.isTemplate = true
        return image
    }

    static func tile(appearance: NSAppearance) -> NSImage {
        let palette = PanelPalette(appearance: appearance)
        return NSImage(size: NSSize(width: 38, height: 38), flipped: false) { rect in
            let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 11, yRadius: 11)
            palette.tint(.cpu).withAlphaComponent(palette.dark ? 0.13 : 0.10).setFill()
            shape.fill()
            palette.tint(.cpu).withAlphaComponent(palette.dark ? 0.23 : 0.17).setStroke()
            shape.lineWidth = 1
            shape.stroke()
            return paintMark(in: rect.insetBy(dx: 7, dy: 9), color: palette.tint(.cpu), width: 1.85)
        }
    }

    @discardableResult
    private static func paintMark(in rect: CGRect, color: NSColor, width: CGFloat) -> Bool {
        let path = NSBezierPath(cgPath: mark(in: rect))
        path.lineWidth = width
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        color.setStroke()
        path.stroke()
        return true
    }
}

@MainActor
final class PanelView: NSView {
    private let monitor: Monitor
    private let actions: PanelActions
    private let glass = NSVisualEffectView()
    private let chrome = NSView()
    private let surface = CAShapeLayer()
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private let logo = NSImageView()
    private let title = panelLabel(16, weight: .semibold)
    private let live = panelLabel(10.5, weight: .medium)
    private let liveDot = NSView()
    private let settingsButton = PanelButton()
    private let quitButton = PanelButton()
    private let activityButton = PanelButton()
    private let footerIcon = NSImageView()
    private let footerText = panelLabel(12, weight: .medium)
    private let footerArrow = NSImageView()
    private let details = DetailCard()
    private let sortMenu = NSPopUpButton()
    private let processTitle = panelLabel(12, weight: .semibold)
    private let processEmpty = panelLabel(11, weight: .medium)
    private let processRows = (0..<5).map { _ in ProcessLine() }
    private let separators = (0..<3).map { _ in NSView() }
    private let metrics = [
        MetricLine(.cpu, symbol: "cpu", hasGraph: true),
        MetricLine(.gpu, symbol: "gpu", hasGraph: true),
        MetricLine(.memory, symbol: "memorychip"),
        MetricLine(.storage, symbol: "internaldrive")
    ]
    private let pingLine = SensorLine(.network, title: "Ping", symbol: "stopwatch")
    private let displaysLine = SensorLine(.display, title: "Displays", symbol: "display.2")
    private lazy var sensors = [
        SensorLine(.temperature, title: "Thermal State", symbol: "thermometer.medium"),
        SensorLine(.battery, title: "Battery", symbol: "battery.75percent"),
        SensorLine(.network, title: "Network", symbol: "wifi"),
        pingLine,
        displaysLine
    ]
    private(set) var expanded: Statistic?
    private var palette: PanelPalette = PanelPalette(appearance: nil)
    private var lastSize = CGSize.zero
    private var lastArrow: CGFloat = -1
    private var lastAtTop = true
    private var lastReducedTransparency: Bool?
    private var lastPreferences: Preferences?
    private var lastHeight: CGFloat = 0
    private var lastDocumentWidth: CGFloat = 0
    private var needsPlacement = true
    private var lastDetailCount = 0
    private var lastProcessCount = -1
    var arrowX: CGFloat = 190
    var arrowAtTop = true
    var pinned = false {
        didSet {
            guard pinned != oldValue else { return }
            refreshHeader()
        }
    }

    init(monitor: Monitor, actions: PanelActions, expanded: Statistic?) {
        self.monitor = monitor
        self.actions = actions
        self.expanded = expanded
        super.init(frame: .zero)
        wantsLayer = true
        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.translatesAutoresizingMaskIntoConstraints = true
        addSubview(glass)
        chrome.wantsLayer = true
        chrome.layer?.addSublayer(surface)
        addSubview(chrome)

        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        scroll.documentView = document
        addSubview(scroll)
        [
            logo, title, live, liveDot, settingsButton, quitButton, activityButton, details, sortMenu,
            processTitle, processEmpty
        ].forEach(document.addSubview)
        metrics.forEach(document.addSubview)
        sensors.forEach(document.addSubview)
        pingLine.setAccessibilityElement(true)
        pingLine.setAccessibilityRole(.group)
        pingLine.setAccessibilityChildren([pingLine.accessibilityControl])
        processRows.forEach(document.addSubview)
        separators.forEach {
            $0.wantsLayer = true
            document.addSubview($0)
        }

        title.stringValue = "MacBar Stats"
        liveDot.wantsLayer = true
        logo.imageScaling = .scaleProportionallyDown
        settingsButton.configure(symbol: "gearshape", title: "", accessibility: "Settings", action: actions.settings)
        quitButton.configure(symbol: "power", title: "", accessibility: "Quit MacBar Stats", action: actions.quit)
        activityButton.onPress = actions.activityMonitor
        activityButton.setAccessibilityLabel("Open Activity Monitor")
        footerIcon.image = symbol("waveform.path.ecg.rectangle", size: 13)
        footerText.stringValue = "Open Activity Monitor"
        footerArrow.image = symbol("arrow.up.right", size: 11)
        [footerIcon, footerText, footerArrow].forEach(activityButton.addSubview)
        metrics.forEach { row in
            let statistic = row.statistic
            row.button.onPress = { [weak self] in self?.toggle(statistic) }
        }
        sensors.filter { $0.statistic != .network }.forEach { row in
            let statistic = row.statistic
            row.button.onPress = { [weak self] in self?.toggle(statistic) }
        }

        processTitle.stringValue = "Top Processes"
        metrics.forEach { $0.setExpanded($0.statistic == expanded) }
        sensors.forEach { $0.setExpanded($0.statistic == expanded) }

        sortMenu.addItems(withTitles: ProcessSort.allCases.map(\.rawValue))
        sortMenu.controlSize = .small
        sortMenu.font = .systemFont(ofSize: 11, weight: .medium)
        sortMenu.bezelStyle = .rounded
        sortMenu.target = self
        sortMenu.action = #selector(changeSort)
        sortMenu.setAccessibilityLabel("Rank processes by")
        sortMenu.toolTip = "Rank five processes by CPU or memory"

        applyAppearance()
        refreshHeader()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    override func layout() {
        super.layout()
        updateGeometry()
        if needsPlacement || lastDocumentWidth != scroll.contentSize.width { placeRows() }
    }

    func setAnchor(x: CGFloat, atTop: Bool) {
        guard arrowX != x || arrowAtTop != atTop else { return }
        arrowX = x
        arrowAtTop = atTop
        needsLayout = true
    }

    func scrollToStart() {
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func render(slowReadingsChanged: Bool = true) {
        let prefs = monitor.preferences
        let s = monitor.snapshot
        if lastPreferences?.hidden != prefs.hidden {
            if let expanded, !prefs.shows(expanded) { self.expanded = nil }
            needsPlacement = true
        }
        if prefs.processSort != lastPreferences?.processSort {
            sortMenu.selectItem(at: prefs.processSort == .cpu ? 0 : 1)
        }
        lastPreferences = prefs
        let animates = prefs.interval >= 1 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if prefs.shows(.cpu) {
            metrics[0].update(value: s.cpu?.usage,
                              subtitle: s.cpu.map { "\($0.cores) cores" } ?? "Core count unavailable",
                              samples: monitor.cpuHistory, animate: animates)
        }
        if prefs.shows(.gpu) {
            metrics[1].update(value: s.gpu?.usage,
                              subtitle: s.gpu?.cores.map { "\($0) cores" } ?? "Core count unavailable",
                              samples: monitor.gpuHistory, animate: animates)
        }
        if prefs.shows(.memory) {
            metrics[2].update(value: s.memory?.fraction, subtitle: s.memory.map {
                "\(Units.bytes($0.used, binary: true)) / \(Units.bytes($0.total, binary: true))"
            } ?? "Unavailable", animate: animates)
        }
        if slowReadingsChanged && prefs.shows(.storage) {
            metrics[3].update(value: s.storage?.fraction, subtitle: s.storage.map {
                "\(Units.bytes($0.deviceCapacity ?? $0.total)) · \(Units.bytes($0.available)) free"
            } ?? "Unavailable", animate: animates)
        }
        if slowReadingsChanged && prefs.shows(.temperature) {
            sensors[0].update(s.thermal.map { thermalLabel($0.state) } ?? "Unavailable",
                              accent: s.thermal.map { thermalColor($0.state) })
        }
        if slowReadingsChanged && prefs.shows(.battery) {
            sensors[1].update(s.battery.map {
                let percent = $0.percent.map { "\($0)%" } ?? "Unavailable"
                let status = $0.charging ? "Charging" : ($0.pluggedIn ? "Plugged in" : "On battery")
                return "\(percent)   ·   \(status)"
            } ?? "Unavailable", accent: s.battery?.charging == true ? palette.tint(.cpu) : nil)
        }
        if prefs.shows(.network) {
            sensors[2].update(s.network.map {
                "↓ \(Units.rate($0.inbound))     ↑ \(Units.rate($0.outbound))"
            } ?? "Unavailable", voiceOver: s.network.map {
                "Download \(Units.rate($0.inbound)), upload \(Units.rate($0.outbound))"
            })
            if slowReadingsChanged { renderPing() }
        }
        if slowReadingsChanged && prefs.shows(.display) {
            let displays = monitor.displays
            let active = displays.first(where: \.panelDisplay) ?? displays.first
            displaysLine.update(active.map {
                "\($0.refreshLabel)\(displays.count > 1 ? "   ·   \(displays.count) connected" : "")"
            } ?? "Unavailable")
        }
        if slowReadingsChanged {
            if prefs.shows(.processes) {
                updateProcesses(prefs.processSort)
            } else {
                processEmpty.isHidden = true
                processRows.forEach { $0.isHidden = true }
            }
        }

        if slowReadingsChanged || expanded == .cpu || expanded == .gpu || expanded == .memory {
            let detailValues = detailRows(for: expanded)
            if lastDetailCount != detailValues.count {
                lastDetailCount = detailValues.count
                needsPlacement = true
            }
            details.update(detailValues)
        }
        if needsPlacement { needsLayout = true }
    }

    func renderPing() {
        switch monitor.ping {
        case .measuring:
            pingLine.update("Measuring…")
        case .unavailable:
            pingLine.update("Unavailable")
        case .milliseconds(let value):
            pingLine.update("\(value) ms", accent: palette.pingColor(value))
        }
    }

    @objc private func changeSort() {
        actions.sort(sortMenu.indexOfSelectedItem == 1 ? .memory : .cpu)
    }

    private func toggle(_ statistic: Statistic) {
        expanded = expanded == statistic ? nil : statistic
        metrics.forEach { $0.setExpanded($0.statistic == expanded) }
        sensors.forEach { $0.setExpanded($0.statistic == expanded) }
        needsPlacement = true
        render()
    }

    private func refreshHeader() {
        live.stringValue = pinned ? "Live monitoring · Pinned" : "Live monitoring"
    }

    private func applyAppearance() {
        palette = PanelPalette(appearance: effectiveAppearance)
        lastReducedTransparency = nil
        logo.image = Brand.tile(appearance: effectiveAppearance)
        title.textColor = .labelColor
        live.textColor = .secondaryLabelColor
        liveDot.layer?.backgroundColor = palette.tint(.cpu).cgColor
        liveDot.layer?.cornerRadius = 3
        processTitle.textColor = .labelColor
        processEmpty.textColor = .secondaryLabelColor
        [settingsButton, quitButton, activityButton].forEach { $0.setPalette(palette) }
        activityButton.baseFill = palette.plate
        activityButton.layer?.borderColor = palette.stroke.cgColor
        activityButton.layer?.borderWidth = 1
        footerIcon.contentTintColor = .labelColor
        footerArrow.contentTintColor = .secondaryLabelColor
        metrics.forEach { $0.applyPalette(palette) }
        sensors.forEach { $0.applyPalette(palette) }
        renderPing()
        processRows.forEach { $0.applyPalette(palette) }
        details.applyPalette(palette)
        separators.forEach { $0.layer?.backgroundColor = palette.rule.cgColor }
        needsLayout = true
    }

    private func updateGeometry() {
        let size = bounds.size
        let arrow = min(max(arrowX, 24), size.width - 24)
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        guard size != lastSize || arrow != lastArrow || arrowAtTop != lastAtTop
                || reduce != lastReducedTransparency else { return }
        guard size.width > 30, size.height > 20 else { return }
        lastSize = size
        lastArrow = arrow
        lastAtTop = arrowAtTop
        lastReducedTransparency = reduce
        glass.frame = bounds
        chrome.frame = bounds
        glass.isHidden = reduce
        let path = outline(size: size, arrow: arrow, atTop: arrowAtTop)
        if !reduce {
            glass.maskImage = NSImage(size: size, flipped: false) { _ in
                NSColor.black.setFill()
                NSBezierPath(cgPath: path).fill()
                return true
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.frame = bounds
        surface.path = path
        surface.fillColor = palette.surface.withAlphaComponent(reduce ? 1 : 0.90).cgColor
        surface.strokeColor = palette.stroke.cgColor
        surface.lineWidth = 1
        CATransaction.commit()
        scroll.frame = NSRect(x: 1, y: arrowAtTop ? 1 : 9, width: size.width - 2, height: size.height - 10)
        document.frame.size.width = scroll.contentSize.width
    }

    private func placeRows() {
        let prefs = monitor.preferences
        let width = scroll.contentSize.width
        guard width > 50 else { return }
        lastDocumentWidth = width
        needsPlacement = false
        func frame(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
            NSRect(x: x, y: y, width: max(0, w), height: h)
        }
        logo.frame = frame(15, 12, 38, 38)
        title.frame = frame(63, 12, width - 149, 21)
        liveDot.frame = frame(64, 39, 6, 6)
        live.frame = frame(75, 34, width - 161, 15)
        settingsButton.frame = frame(width - 76, 15, 30, 32)
        quitButton.frame = frame(width - 42, 15, 30, 32)
        var controls: [NSView] = [title, live, settingsButton, quitButton]
        var y: CGFloat = 62
        let margin: CGFloat = 13
        let rowWidth = width - margin * 2
        var divider = 0
        func separator() {
            if divider < separators.count {
                separators[divider].isHidden = false
                separators[divider].frame = frame(margin + 2, y, rowWidth - 4, 1)
                divider += 1
            }
            y += 7
        }
        func placeDetail(after statistic: Statistic) {
            guard expanded == statistic, lastDetailCount > 0 else { return }
            details.isHidden = false
            controls.append(details)
            details.frame = frame(margin + 34, y + 1, rowWidth - 38, details.preferredHeight)
            y += details.preferredHeight + 5
        }
        details.isHidden = true
        if metrics.contains(where: { prefs.shows($0.statistic) }) { separator() }
        for row in metrics {
            row.isHidden = !prefs.shows(row.statistic)
            guard !row.isHidden else { continue }
            row.frame = frame(margin, y, rowWidth, 45)
            controls.append(row.button)
            y += 45
            placeDetail(after: row.statistic)
        }
        if sensors.contains(where: { prefs.shows($0.statistic) }) {
            y += 3
            separator()
        }
        for row in sensors {
            row.isHidden = !prefs.shows(row.statistic)
            guard !row.isHidden else { continue }
            row.frame = frame(margin, y, rowWidth, 25)
            controls.append(row === pingLine ? row : row.accessibilityControl)
            y += 25
            placeDetail(after: row.statistic)
        }
        let showsProcesses = prefs.shows(.processes)
        processTitle.isHidden = !showsProcesses
        sortMenu.isHidden = !showsProcesses
        if showsProcesses {
            controls += [processTitle, sortMenu]
            if !processEmpty.isHidden { controls.append(processEmpty) }
            controls += processRows.filter { !$0.isHidden }
            y += 5
            separator()
            processTitle.frame = frame(margin + 5, y + 1, 170, 20)
            sortMenu.frame = frame(width - margin - 91, y, 88, 23)
            y += 26
            processEmpty.frame = frame(margin + 5, y + 2, rowWidth - 10, 19)
            for row in processRows {
                row.frame = frame(margin + 4, y, rowWidth - 8, 21)
                y += 21
            }
        }
        for separator in separators.dropFirst(divider) { separator.isHidden = true }
        y += 7
        activityButton.frame = frame(margin, y, rowWidth, 33)
        footerIcon.frame = frame(10, 8, 17, 17)
        footerText.frame = frame(35, 8, rowWidth - 68, 17)
        footerArrow.frame = frame(rowWidth - 24, 9, 13, 14)
        controls.append(activityButton)
        document.setAccessibilityChildren(controls)
        y += 45
        document.frame.size = CGSize(width: width, height: y)
        let height = y + 10
        if height != lastHeight {
            lastHeight = height
            actions.resize(height)
        }
    }

    private func updateProcesses(_ sort: ProcessSort) {
        let readings = monitor.processes
        if lastProcessCount != readings.count {
            lastProcessCount = readings.count
            needsPlacement = true
        }
        processEmpty.isHidden = !readings.isEmpty
        processEmpty.setText(monitor.snapshot.processSampleReady ? "No readable processes" : "Sampling processes…")
        for (index, view) in processRows.enumerated() {
            view.isHidden = index >= readings.count
            if !view.isHidden { view.update(readings[index], sort: sort) }
        }
    }

    private func detailRows(for statistic: Statistic?) -> [(String, String)] {
        let s = monitor.snapshot
        let unit = monitor.preferences.temperature.symbol
        func bytes(_ value: UInt64?) -> String {
            value.map { Units.bytes($0, binary: true) } ?? "Unavailable"
        }
        func fraction(_ value: Double?) -> String { value.map { Units.percent($0) } ?? "Unavailable" }
        switch statistic {
        case .cpu:
            return [("Physical cores", s.cpu.map { String($0.cores) } ?? "Unavailable")]
                + (s.cpu?.clusters ?? []).map { ("\($0.name) cores", String($0.cores)) }
                + [("Per-cluster utilization", "Unavailable"), ("Temperature (\(unit))", "Unavailable")]
        case .gpu:
            return [("GPU cores", s.gpu?.cores.map(String.init) ?? "Unavailable"),
                    ("Renderer activity", fraction(s.gpu?.renderer)),
                    ("Tiler activity", fraction(s.gpu?.tiler)),
                    ("Temperature (\(unit))", "Unavailable")]
        case .memory:
            return [("Physical memory", bytes(s.memory?.total)), ("Used", bytes(s.memory?.used)),
                    ("Available", bytes(s.memory?.available)), ("Cached files", bytes(s.memory?.cached)),
                    ("Wired", bytes(s.memory?.wired)), ("Compressed", bytes(s.memory?.compressed)),
                    ("Pressure", s.memory?.pressure ?? "Unavailable"), ("Swap used", bytes(s.memory?.swap))]
        case .storage:
            return [("Internal drive capacity", s.storage?.deviceCapacity.map { Units.bytes($0) } ?? "Unavailable"),
                    ("Startup volume capacity", s.storage.map { Units.bytes($0.total) } ?? "Unavailable"),
                    ("Used", s.storage.map { Units.bytes($0.used) } ?? "Unavailable"),
                    ("Available", s.storage.map { Units.bytes($0.available) } ?? "Unavailable"),
                    ("SSD read", s.storage?.throughput.map { Units.rate($0.inbound) } ?? "Unavailable"),
                    ("SSD write", s.storage?.throughput.map { Units.rate($0.outbound) } ?? "Unavailable")]
        case .temperature:
            return [("CPU temperature (\(unit))", "Unavailable"), ("GPU temperature (\(unit))", "Unavailable"),
                    ("Thermal pressure", s.thermal.map { thermalLabel($0.state) } ?? "Unavailable"),
                    ("CPU speed limit", s.thermal?.speedLimit.map { "\($0)%" } ?? "Unavailable"),
                    ("CPU scheduler limit", s.thermal?.schedulerLimit.map { "\($0)%" } ?? "Unavailable"),
                    ("CPUs available", s.thermal?.availableCPUs.map(String.init) ?? "Unavailable")]
        case .battery:
            let battery = s.battery
            return [(battery?.healthEstimated == true ? "Maximum capacity (estimate)" : "Maximum capacity",
                     battery?.health.map { "\($0)%" } ?? "Unavailable"),
                    ("Condition", battery?.condition ?? "Unavailable"),
                    ("Cycle count", battery?.cycles.map(String.init) ?? "Unavailable"),
                    ("Remaining on battery", battery?.remaining.map(Units.duration) ?? "Unavailable"),
                    ("System load", battery?.systemWatts.map { String(format: "%.1f W", $0) } ?? "Unavailable"),
                    ("Battery power", battery?.batteryWatts.map {
                        String(format: "%.1f W%@", abs($0), $0 < 0 ? " out" : ($0 > 0 ? " in" : ""))
                    } ?? "Unavailable")]
        case .display:
            if monitor.displays.isEmpty { return [("Connected displays", "Unavailable")] }
            return monitor.displays.flatMap { display -> [(String, String)] in
                var lines = [(display.name, display.refreshLabel),
                             (display.builtIn ? "Built-in resolution" : "External resolution", display.resolution)]
                if let logical = display.logicalResolution { lines.append(("Looks like", logical)) }
                return lines
            }
        case .network, .processes, nil:
            return []
        }
    }

    private func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unavailable"
        }
    }

    private func thermalColor(_ state: ProcessInfo.ThermalState) -> NSColor {
        switch state {
        case .fair, .serious: .systemOrange
        case .critical: .systemRed
        default: .secondaryLabelColor
        }
    }

    private func outline(size: CGSize, arrow: CGFloat, atTop: Bool) -> CGPath {
        let x0: CGFloat = 0.5
        let x1 = size.width - 0.5
        let y0: CGFloat = 0.5
        let y1 = size.height - 8.5
        let radius: CGFloat = 14
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x0 + radius, y: y0))
        path.addLine(to: CGPoint(x: x1 - radius, y: y0))
        path.addQuadCurve(to: CGPoint(x: x1, y: y0 + radius), control: CGPoint(x: x1, y: y0))
        path.addLine(to: CGPoint(x: x1, y: y1 - radius))
        path.addQuadCurve(to: CGPoint(x: x1 - radius, y: y1), control: CGPoint(x: x1, y: y1))
        path.addLine(to: CGPoint(x: arrow + 10, y: y1))
        path.addLine(to: CGPoint(x: arrow + 1, y: y1 + 7))
        path.addQuadCurve(to: CGPoint(x: arrow - 1, y: y1 + 7), control: CGPoint(x: arrow, y: y1 + 8))
        path.addLine(to: CGPoint(x: arrow - 10, y: y1))
        path.addLine(to: CGPoint(x: x0 + radius, y: y1))
        path.addQuadCurve(to: CGPoint(x: x0, y: y1 - radius), control: CGPoint(x: x0, y: y1))
        path.addLine(to: CGPoint(x: x0, y: y0 + radius))
        path.addQuadCurve(to: CGPoint(x: x0 + radius, y: y0), control: CGPoint(x: x0, y: y0))
        path.closeSubpath()
        if atTop { return path }
        var transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height)
        return path.copy(using: &transform) ?? path
    }
}

private struct PanelPalette {
    let dark: Bool

    init(appearance: NSAppearance?) {
        dark = appearance?.bestMatch(from: [.aqua, .darkAqua]) != .aqua
    }

    var surface: NSColor { dark ? rgb(0.072, 0.084, 0.091) : rgb(0.967, 0.976, 0.972) }
    var plate: NSColor { ink.withAlphaComponent(dark ? 0.065 : 0.055) }
    var hover: NSColor { ink.withAlphaComponent(dark ? 0.10 : 0.075) }
    var rule: NSColor { ink.withAlphaComponent(dark ? 0.10 : 0.10) }
    var stroke: NSColor { ink.withAlphaComponent(dark ? 0.18 : 0.145) }
    private var ink: NSColor { dark ? .white : .black }

    func tint(_ statistic: Statistic) -> NSColor {
        switch statistic {
        case .cpu: dark ? rgb(0.49, 0.92, 0.61) : rgb(0.11, 0.49, 0.27)
        case .gpu: dark ? rgb(0.74, 0.63, 1) : rgb(0.46, 0.30, 0.76)
        case .memory: dark ? rgb(0.42, 0.70, 1) : rgb(0.13, 0.44, 0.76)
        case .storage: dark ? rgb(0.79, 0.84, 0.86) : rgb(0.37, 0.43, 0.46)
        default: .secondaryLabelColor
        }
    }

    func pingColor(_ value: Int) -> NSColor {
        switch value {
        case ..<50: tint(.cpu)
        case 50...100: dark ? rgb(1, 0.83, 0.36) : rgb(0.52, 0.38, 0.02)
        case 101...150: dark ? rgb(1, 0.66, 0.37) : rgb(0.68, 0.32, 0.06)
        default: dark ? rgb(1, 0.48, 0.50) : rgb(0.73, 0.19, 0.22)
        }
    }

    private func rgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }
}

private class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private func panelLabel(_ size: CGFloat, weight: NSFont.Weight = .regular,
                        numeric: Bool = false, alignment: NSTextAlignment = .left) -> NSTextField {
    let label = NSTextField(labelWithString: "")
    label.font = numeric ? .monospacedDigitSystemFont(ofSize: size, weight: weight)
        : .systemFont(ofSize: size, weight: weight)
    label.alignment = alignment
    label.lineBreakMode = .byTruncatingTail
    label.usesSingleLineMode = true
    return label
}

private extension NSTextField {
    func setText(_ text: String) {
        if stringValue != text { stringValue = text }
    }
}

private func symbol(_ name: String, size: CGFloat) -> NSImage? {
    let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration)
}

private final class PanelButton: NSButton {
    var onPress: (() -> Void)?
    var baseFill = NSColor.clear { didSet { updateBackground() } }
    private var hoverFill = NSColor.clear
    private var hovered = false
    private var area: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        title = ""
        target = self
        action = #selector(pressed)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func configure(symbol name: String, title: String, accessibility: String, action: @escaping () -> Void) {
        image = symbol(name, size: title.isEmpty ? 15 : 13)
        imagePosition = title.isEmpty ? .imageOnly : .imageLeft
        self.title = title
        font = .systemFont(ofSize: 12, weight: .medium)
        onPress = action
        setAccessibilityLabel(accessibility)
        toolTip = accessibility
    }

    func setPalette(_ palette: PanelPalette) {
        hoverFill = palette.hover
        contentTintColor = .labelColor
        updateBackground()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                  owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateBackground()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        updateBackground()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard super.hitTest(point) != nil else { return nil }
        return self
    }

    private func updateBackground() {
        layer?.backgroundColor = (hovered ? hoverFill : baseFill).cgColor
    }

    @objc private func pressed() { onPress?() }
}

private final class MetricLine: FlippedView {
    let statistic: Statistic
    let button = PanelButton()
    private let tile = NSView()
    private let icon = NSImageView()
    private let name = panelLabel(12.5, weight: .semibold)
    private let note = panelLabel(10.5)
    private let reading = panelLabel(14, weight: .semibold, numeric: true, alignment: .right)
    private let disclosure = NSImageView()
    private let meter = MeterView()
    private let graph: SparklineView?

    init(_ statistic: Statistic, symbol name: String, hasGraph: Bool = false) {
        self.statistic = statistic
        graph = hasGraph ? SparklineView() : nil
        super.init(frame: .zero)
        [tile, self.name, note, reading, disclosure, meter].forEach(addSubview)
        if let graph { addSubview(graph) }
        addSubview(button, positioned: .below, relativeTo: tile)
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 9
        tile.addSubview(icon)
        icon.image = symbol(name, size: 16) ?? symbol("cpu", size: 16)
        self.name.stringValue = statistic.title
        reading.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        setExpanded(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func layout() {
        super.layout()
        let w = bounds.width
        let end = w - (graph == nil ? 22 : 100)
        button.frame = bounds
        tile.frame = NSRect(x: 4, y: 5, width: 33, height: 33)
        icon.frame = NSRect(x: 7, y: 7, width: 19, height: 19)
        name.frame = NSRect(x: 46, y: 3, width: end - 100, height: 16)
        note.frame = NSRect(x: 46, y: 19, width: end - 46, height: 13)
        reading.frame = NSRect(x: end - 70, y: 4, width: 70, height: 18)
        meter.frame = NSRect(x: 46, y: 35, width: end - 46, height: 4)
        graph?.frame = NSRect(x: w - 86, y: 8, width: 64, height: 30)
        disclosure.frame = NSRect(x: w - 14, y: 16, width: 9, height: 10)
    }

    func setExpanded(_ expanded: Bool) {
        disclosure.image = symbol(expanded ? "chevron.down" : "chevron.right", size: 8)
        button.setAccessibilityHelp(expanded ? "Hide details" : "Show details")
    }

    func applyPalette(_ palette: PanelPalette) {
        let tint = palette.tint(statistic)
        button.setPalette(palette)
        tile.layer?.backgroundColor = tint.withAlphaComponent(palette.dark ? 0.095 : 0.085).cgColor
        icon.contentTintColor = tint
        note.textColor = .secondaryLabelColor
        disclosure.contentTintColor = .tertiaryLabelColor
        meter.setColors(track: palette.rule, tint: tint)
        graph?.setColor(tint)
    }

    func update(value: Double?, subtitle: String, samples: [Double?] = [], animate: Bool) {
        let text = value.map { Units.percent($0) } ?? "—"
        reading.setText(text)
        note.setText(subtitle)
        let accessibility = "\(statistic.title), \(value == nil ? "Unavailable" : text), \(subtitle)"
        if button.accessibilityLabel() != accessibility { button.setAccessibilityLabel(accessibility) }
        meter.setValue(value, animate: animate)
        graph?.setSamples(samples)
    }

    // The row button covers all the display-only subviews.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return !isHidden && bounds.contains(local) ? button : nil
    }
}

private final class SensorLine: FlippedView {
    let statistic: Statistic
    let button = PanelButton()
    private let icon = NSImageView()
    private let name = panelLabel(11.5, weight: .medium)
    private let value = panelLabel(11.5, weight: .medium, numeric: true, alignment: .right)
    private let disclosure = NSImageView()
    var accessibilityControl: NSView { statistic == .network ? value : button }

    init(_ statistic: Statistic, title: String, symbol name: String) {
        self.statistic = statistic
        super.init(frame: .zero)
        [button, icon, self.name, value, disclosure].forEach(addSubview)
        button.isHidden = statistic == .network
        disclosure.isHidden = statistic == .network
        icon.image = symbol(name, size: 12) ?? symbol("display", size: 12)
        self.name.stringValue = title
        setExpanded(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func layout() {
        super.layout()
        let w = bounds.width
        button.frame = bounds
        icon.frame = NSRect(x: 9, y: 4, width: 16, height: 16)
        name.frame = NSRect(x: 34, y: 4, width: 108, height: 16)
        value.frame = NSRect(x: 140, y: 4, width: w - 162, height: 16)
        disclosure.frame = NSRect(x: w - 14, y: 7, width: 9, height: 10)
    }

    func setExpanded(_ expanded: Bool) {
        disclosure.image = symbol(expanded ? "chevron.down" : "chevron.right", size: 8)
        button.setAccessibilityHelp(expanded ? "Hide details" : "Show details")
    }

    func applyPalette(_ palette: PanelPalette) {
        button.setPalette(palette)
        icon.contentTintColor = .secondaryLabelColor
        disclosure.contentTintColor = .tertiaryLabelColor
    }

    func update(_ text: String, accent: NSColor? = nil, voiceOver: String? = nil) {
        value.setText(text)
        let color = accent ?? .secondaryLabelColor
        if value.textColor != color { value.textColor = color }
        let description = "\(name.stringValue), \(voiceOver ?? text)"
        if statistic == .network {
            if value.accessibilityLabel() != description { value.setAccessibilityLabel(description) }
        } else if button.accessibilityLabel() != description {
            button.setAccessibilityLabel(description)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard statistic != .network else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        return !isHidden && bounds.contains(local) ? button : nil
    }
}

private final class DetailCard: FlippedView {
    private var rows: [(NSTextField, NSTextField)] = []
    var preferredHeight: CGFloat { CGFloat(rows.count) * 16 + 12 }

    func applyPalette(_ palette: PanelPalette) {
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        layer?.cornerRadius = 8
        layer?.backgroundColor = palette.plate.cgColor
    }

    func update(_ values: [(String, String)]) {
        while rows.count > values.count {
            let (label, value) = rows.removeLast()
            label.removeFromSuperview()
            value.removeFromSuperview()
        }
        while rows.count < values.count {
            let label = panelLabel(10.5)
            label.textColor = .secondaryLabelColor
            let value = panelLabel(10.5, weight: .medium, numeric: true, alignment: .right)
            addSubview(label)
            addSubview(value)
            rows.append((label, value))
            needsLayout = true
        }
        for (row, text) in zip(rows, values) {
            row.0.setText(text.0)
            row.1.setText(text.1)
        }
    }

    override func layout() {
        super.layout()
        for (index, row) in rows.enumerated() {
            let y = 6 + CGFloat(index) * 16
            let split = floor(bounds.width * 0.60)
            row.0.frame = NSRect(x: 9, y: y, width: split - 11, height: 16)
            row.1.frame = NSRect(x: split, y: y, width: bounds.width - split - 9, height: 16)
        }
    }
}

private final class ProcessLine: FlippedView {
    private let icon = NSImageView()
    private let name = panelLabel(11.5, weight: .medium)
    private let value = panelLabel(11.5, weight: .medium, numeric: true, alignment: .right)
    private var identity: (pid_t, UInt64)?
    private static let fallbackIcon = symbol("gearshape.2", size: 12)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        [icon, name, value].forEach(addSubview)
        icon.imageScaling = .scaleProportionallyDown
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityChildren([])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func applyPalette(_ palette: PanelPalette) { value.textColor = .secondaryLabelColor }

    func update(_ process: ProcessRow, sort: ProcessSort) {
        let p = process.reading
        if identity?.0 != p.id || identity?.1 != p.startTime {
            identity = (p.id, p.startTime)
            name.setText(process.name)
            icon.image = process.icon ?? Self.fallbackIcon
            icon.contentTintColor = process.icon == nil ? .tertiaryLabelColor : nil
            toolTip = "\(process.name) (PID \(p.id))"
        }
        let text: String
        switch sort {
        case .cpu: text = p.cpu.map { String(format: "%.1f%%", $0 * 100) } ?? "Unavailable"
        case .memory: text = Units.bytes(p.memory, binary: true)
        }
        value.setText(text)
        let label = "\(process.name), \(text), PID \(p.id)"
        if accessibilityLabel() != label { setAccessibilityLabel(label) }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        icon.frame = NSRect(x: 3, y: 2, width: 16, height: 16)
        name.frame = NSRect(x: 27, y: 2, width: w - 106, height: 16)
        value.frame = NSRect(x: w - 88, y: 2, width: 82, height: 16)
    }
}

private final class MeterView: NSView {
    private let fill = CALayer()
    private var value: Double = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 2
        layer?.masksToBounds = true
        fill.anchorPoint = .zero
        fill.cornerRadius = 2
        layer?.addSublayer(fill)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func setColors(track: NSColor, tint: NSColor) {
        layer?.backgroundColor = track.cgColor
        fill.backgroundColor = tint.cgColor
    }

    func setValue(_ fraction: Double?, animate: Bool) {
        let next = (min(max(fraction ?? 0, 0), 1) * 100).rounded() / 100
        guard next != value else { return }
        value = next
        updateWidth(animate: animate)
    }

    override func layout() {
        super.layout()
        updateWidth(animate: false)
    }

    private func updateWidth(animate: Bool) {
        let width = bounds.width * value
        let previous = animate ? (fill.presentation()?.bounds.width ?? fill.bounds.width) : width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        CATransaction.commit()
        if !animate {
            fill.removeAnimation(forKey: "width")
            return
        }
        guard abs(previous - width) > 1 else { return }
        let movement = CABasicAnimation(keyPath: "bounds.size.width")
        movement.fromValue = previous
        movement.toValue = width
        movement.duration = 0.18
        movement.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fill.add(movement, forKey: "width")
    }
}

private final class SparklineView: NSView {
    private let pathLayer = CAShapeLayer()
    private let gradient = CAGradientLayer()
    private let gradientMask = CAShapeLayer()
    private var samples: [Double?] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        pathLayer.fillColor = nil
        pathLayer.lineWidth = 1.4
        pathLayer.lineCap = .round
        pathLayer.lineJoin = .round
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 0, y: 0)
        gradient.mask = gradientMask
        layer?.addSublayer(gradient)
        layer?.addSublayer(pathLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func setColor(_ tint: NSColor) {
        pathLayer.strokeColor = tint.cgColor
        gradient.colors = [tint.withAlphaComponent(0.37).cgColor, tint.withAlphaComponent(0.015).cgColor]
    }

    func setSamples(_ values: [Double?]) {
        guard values != samples else { return }
        samples = values
        updatePath()
    }

    override func layout() {
        super.layout()
        updatePath()
    }

    private func updatePath() {
        let stroke = CGMutablePath()
        let fill = CGMutablePath()
        let step = max(0, bounds.width - 2) / CGFloat(max(23, samples.count - 1))
        var previous: CGPoint?
        func finish() {
            if let previous {
                fill.addLine(to: CGPoint(x: previous.x, y: 0))
                fill.closeSubpath()
            }
            previous = nil
        }

        for (i, sample) in samples.enumerated() {
            guard let sample else { finish(); continue }
            let point = CGPoint(x: bounds.width - 1 - CGFloat(samples.count - 1 - i) * step,
                                y: 2 + min(max(sample, 0), 1) * max(0, bounds.height - 4))
            if let previous {
                let midX = (previous.x + point.x) / 2
                let left = CGPoint(x: midX, y: previous.y)
                let right = CGPoint(x: midX, y: point.y)
                stroke.addCurve(to: point, control1: left, control2: right)
                fill.addCurve(to: point, control1: left, control2: right)
            } else {
                stroke.move(to: CGPoint(x: point.x - 0.35, y: point.y))
                stroke.addLine(to: point)
                fill.move(to: CGPoint(x: point.x, y: 0))
                fill.addLine(to: point)
            }
            previous = point
        }
        finish()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pathLayer.frame = bounds
        pathLayer.path = stroke
        gradient.frame = bounds
        gradientMask.frame = bounds
        gradientMask.path = fill
        CATransaction.commit()
    }
}
