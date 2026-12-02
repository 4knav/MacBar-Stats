import AppKit
import SwiftUI

@main
struct MacBarStatsMain {
    @MainActor static func main() {
        let application = NSApplication.shared
        let delegate = AppController()
        application.delegate = delegate
        application.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
private final class StatsPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

@MainActor
private final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private enum Presentation { case closed, preview, pinned }

    private let monitor = Monitor()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var tracking: NSTrackingArea?
    private var panel: StatsPanel?
    private var panelRelease: DispatchWorkItem?
    private var expandedStatistic: Statistic?
    private var panelView: PanelView? { panel?.contentView as? PanelView }
    private var settings: NSWindow?
    private var presentation = Presentation.closed
    private var hoverWork: DispatchWorkItem?
    private var hoverTimer: Timer?
    private var closingDeadline: TimeInterval?
    private var suppressHover = false
    private var animationID = 0
    private var contentHeight: CGFloat = 560
    private var indicatorTitle = ""
    private var previousIndicator: Indicator?
    private var previousHover = true
    private var previousAppearance: PanelAppearance?
    private var previousPanelScreen: NSScreen?
    private let panelWidth: CGFloat = 380

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(togglePanel(_:))
        button.imagePosition = .imageLeft
        button.image = Brand.statusImage()
        button.imageScaling = .scaleNone
        button.setAccessibilityLabel("MacBar Stats")
        button.setAccessibilityHelp("Click to pin or close the performance panel")
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways],
                                  owner: self, userInfo: nil)
        button.addTrackingArea(area)
        tracking = area

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep(_:)),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake(_:)),
                              name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(activeSpaceChanged(_:)),
                              name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        monitor.onUpdate = { [weak self] in
            guard let self else { return }
            self.applyPreferencesAndIndicator()
            if self.presentation != .closed { self.panelView?.render() }
        }
        monitor.onSample = { [weak self] slowReadingsChanged in
            guard let self else { return }
            if self.monitor.preferences.indicator != .icon { self.applyPreferencesAndIndicator() }
            if self.presentation != .closed {
                self.panelView?.render(slowReadingsChanged: slowReadingsChanged)
            }
        }
        monitor.onPingUpdate = { [weak self] in self?.panelView?.renderPing() }
        monitor.updateDisplays(for: nil)
        monitor.start()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if presentation != .closed { positionPanel() }
        monitor.updateDisplays(for: previousPanelScreen)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if settings?.isVisible == true { monitor.refreshLoginState() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if settings?.isVisible == true {
            settings?.makeKeyAndOrderFront(nil)
        } else if presentation == .closed {
            showPanel(pinned: true)
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === settings { settings = nil }
    }

    @objc private func activeSpaceChanged(_ notification: Notification) {
        hoverWork?.cancel()
        if presentation == .preview { closePanel() }
        if presentation == .pinned {
            DispatchQueue.main.async { [weak self] in self?.positionPanel() }
        }
    }

    @objc private func willSleep(_ notification: Notification) {
        hoverWork?.cancel()
        suppressHover = false
        closePanel(animated: false)
        monitor.setSleeping(true)
    }

    @objc private func didWake(_ notification: Notification) {
        monitor.setSleeping(false)
        monitor.updateDisplays(for: nil)
    }

    @objc private func togglePanel(_ sender: Any?) {
        hoverWork?.cancel()
        switch presentation {
        case .closed:
            showPanel(pinned: true)
        case .preview:
            presentation = .pinned
            panelView?.pinned = true
            stopHoverTimer()
            panel?.makeKey()
        case .pinned:
            suppressHover = true
            closePanel()
        }
    }

    @objc(mouseEntered:) private func mouseEntered(with event: NSEvent) {
        guard monitor.preferences.hover, presentation == .closed, !suppressHover,
              settings?.isKeyWindow != true else { return }
        hoverWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.presentation == .closed, !self.suppressHover,
                  self.monitor.preferences.hover, self.settings?.isKeyWindow != true,
                  self.anchorRect?.contains(NSEvent.mouseLocation) == true else { return }
            self.showPanel(pinned: false)
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    @objc(mouseExited:) private func mouseExited(with event: NSEvent) {
        hoverWork?.cancel()
        suppressHover = false
    }

    private var anchorRect: NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        // AppKit can expose a provisional off-screen status-item window at startup.
        let inMenuBar = NSScreen.screens.contains { screen in
            let bounds = screen.frame
            return frame.midX >= bounds.minX && frame.midX <= bounds.maxX
                && frame.midY >= bounds.maxY - 80 && frame.midY <= bounds.maxY
        }
        return inMenuBar ? frame : nil
    }

    private func showPanel(pinned: Bool) {
        guard anchorRect != nil else { return }
        panelRelease?.cancel()
        panelRelease = nil
        let panel = self.panel ?? createPanel()
        animationID += 1
        presentation = pinned ? .pinned : .preview
        panelView?.pinned = pinned
        positionPanel()
        panelView?.scrollToStart()
        if !panel.isVisible {
            panel.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 0
        }
        monitor.setPanelVisible(true)
        if pinned { panel.makeKeyAndOrderFront(nil) }
        else { panel.orderFrontRegardless() }
        animateAlpha(1, duration: 0.15)
        statusItem.button?.highlight(true)
        if !pinned { startHoverTimer() }
    }

    private func createPanel() -> StatsPanel {
        let panel = StatsPanel(contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: contentHeight),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = "MacBar Stats performance panel"
        panel.setAccessibilityLabel("MacBar Stats performance panel")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.appearance = monitor.preferences.appearance.appKitAppearance
        panel.onEscape = { [weak self] in
            self?.suppressHover = self?.anchorRect?.contains(NSEvent.mouseLocation) == true
            self?.closePanel()
        }
        let actions = PanelActions(settings: { [weak self] in self?.openSettings() },
                                   quit: { NSApp.terminate(nil) },
                                   activityMonitor: { [weak self] in self?.openActivityMonitor() },
                                   sort: { [weak self] sort in self?.monitor.preferences.processSort = sort },
                                   resize: { [weak self] height in
            DispatchQueue.main.async { [weak self] in self?.fitPanel(height) }
        })
        panel.contentView = PanelView(monitor: monitor, actions: actions, expanded: expandedStatistic)
        self.panel = panel
        return panel
    }

    private func fitPanel(_ height: CGFloat) {
        let rounded = ceil(height)
        guard rounded > 0, rounded != contentHeight else { return }
        contentHeight = rounded
        if presentation != .closed {
            positionPanel()
            panel?.invalidateShadow()
        }
    }

    private func positionPanel() {
        guard let panel, let anchor = anchorRect,
              let screen = NSScreen.screens.first(where: {
                  $0.frame.intersects(anchor.insetBy(dx: 1, dy: 1))
              }) ?? statusItem.button?.window?.screen ?? NSScreen.main else { return }
        let screenFrame = screen.frame
        let visible = screen.visibleFrame
        let below = anchor.minY - (visible.minY + 5)
        let above = screenFrame.maxY - anchor.maxY - 5
        let top = below >= min(contentHeight, 200) || below >= above
        let height = min(contentHeight, max(90, top ? below : above))
        let width = min(panelWidth, screenFrame.width - 12)
        let x = min(max(anchor.midX - width / 2, screenFrame.minX + 6), screenFrame.maxX - width - 6)
        let y = top ? anchor.minY - height + 1 : anchor.maxY - 1
        let frame = NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
        let arrow = anchor.midX - frame.minX
        panelView?.setAnchor(x: arrow, atTop: top)
        if frame != panel.frame { panel.setFrame(frame, display: true) }
        if previousPanelScreen != screen {
            previousPanelScreen = screen
            monitor.updateDisplays(for: screen)
        }
    }

    private func startHoverTimer() {
        stopHoverTimer()
        let timer = Timer(timeInterval: 0.075, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkHover() }
        }
        timer.tolerance = 0.015
        RunLoop.main.add(timer, forMode: .default)
        hoverTimer = timer
    }

    private func stopHoverTimer() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        closingDeadline = nil
    }

    private func checkHover() {
        checkHover(at: NSEvent.mouseLocation, now: ProcessInfo.processInfo.systemUptime)
    }

    private func checkHover(at point: NSPoint, now: TimeInterval) {
        guard presentation == .preview, let panel else { return }
        if anchorRect?.insetBy(dx: -4, dy: -6).contains(point) == true ||
            panel.frame.insetBy(dx: -5, dy: -7).contains(point) {
            closingDeadline = nil
            return
        }
        if let closingDeadline {
            if now >= closingDeadline { closePanel() }
        } else {
            closingDeadline = now + 0.27
        }
    }

    private func closePanel(animated: Bool = true) {
        guard presentation != .closed, let panel else { return }
        hoverWork?.cancel()
        stopHoverTimer()
        presentation = .closed
        panelView?.pinned = false
        monitor.setPanelVisible(false)
        statusItem.button?.highlight(false)
        animationID += 1
        let token = animationID
        if animated {
            animateAlpha(0, duration: 0.12) { [weak self, weak panel] in
                if self?.animationID == token { panel?.orderOut(nil) }
            }
        } else {
            panel.orderOut(nil)
        }
        let release = DispatchWorkItem { [weak self] in
            guard let self, self.presentation == .closed, self.animationID == token else { return }
            self.expandedStatistic = self.panelView?.expanded
            self.panel?.close()
            self.panel = nil
            self.panelRelease = nil
            self.monitor.releasePanelCaches()
        }
        panelRelease = release
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: release)
    }

    private func animateAlpha(_ alpha: CGFloat, duration: TimeInterval,
                              completion: (() -> Void)? = nil) {
        guard let panel else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = alpha
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            panel.animator().alphaValue = alpha
        } completionHandler: { completion?() }
    }

    private func applyPreferencesAndIndicator() {
        let preferences = monitor.preferences
        if previousAppearance != preferences.appearance {
            previousAppearance = preferences.appearance
            panel?.appearance = preferences.appearance.appKitAppearance
            settings?.appearance = preferences.appearance.appKitAppearance
        }
        if previousHover != preferences.hover {
            previousHover = preferences.hover
            hoverWork?.cancel()
            if !preferences.hover, presentation == .preview { closePanel() }
        }
        guard let button = statusItem.button else { return }
        let selection = preferences.indicator
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        if selection != previousIndicator {
            previousIndicator = selection
            button.imagePosition = selection == .icon ? .imageOnly : .imageLeft
            button.toolTip = selection == .temperature
                ? "MacBar Stats · Temperature unavailable" : "MacBar Stats"
            let widest = selection == .temperature ? "Temp —" : "\(selection.rawValue) 100%"
            let textWidth = (widest as NSString).size(withAttributes: [.font: font]).width
            statusItem.length = selection == .icon ? 26 : ceil(textWidth) + 29
            if presentation != .closed { positionPanel() }
        }
        let snapshot = monitor.indicatorSnapshot
        let title: String
        switch selection {
        case .cpu: title = "CPU \(Units.percent(snapshot.cpu?.usage))"
        case .gpu: title = "GPU \(Units.percent(snapshot.gpu?.usage))"
        case .memory: title = "RAM \(Units.percent(snapshot.memory?.fraction))"
        case .temperature: title = "Temp —"
        case .icon: title = ""
        }
        if indicatorTitle != title {
            indicatorTitle = title
            button.attributedTitle = NSAttributedString(string: title, attributes: [.font: font])
            button.setAccessibilityValue(selection == .temperature ? "Temperature unavailable" : title)
        }
    }

    private func openSettings() {
        suppressHover = anchorRect?.contains(NSEvent.mouseLocation) == true
        closePanel()
        let window: NSWindow
        if let settings { window = settings } else {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 455),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "MacBar Stats Settings"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.appearance = monitor.preferences.appearance.appKitAppearance
            window.contentView = NSHostingView(rootView: SettingsView(monitor: monitor))
            window.center()
            settings = window
        }
        monitor.refreshLoginState()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func openActivityMonitor() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor")
        else { NSSound.beep(); return }
        closePanel()
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

}
