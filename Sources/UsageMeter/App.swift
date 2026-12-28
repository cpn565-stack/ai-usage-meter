import AppKit
import Combine

/// 純 menu bar app 進入點:NSStatusItem + NSPopover(取代 SwiftUI MenuBarExtra,降低常駐記憶體)。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var store: UsageStore!
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var panel: PanelViewController!
    private var settingsWC: SettingsWindowController?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var appearanceObservation: NSKeyValueObservation?
    private var cancellables = Set<AnyCancellable>()
    private var presentationGeneration = 0
    private var lastMenuPercent: Int?
    private var lastMenuButton: NSStatusBarButton?
    private var hasMenuRender = false
    private var lastMenuAppearance: NSAppearance.Name?
    private var lastMenuContrast: Bool?
    private var titlePending = false
    private var appearancePending = false

    // main.swift 頂層(nonisolated)要能建立本物件;@MainActor 物件改在啟動時才建。
    nonisolated override init() { super.init() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // 不顯示 Dock 圖示
        store = UsageStore()
        popover = NSPopover()
        AppUpdater.shared.start()               // Sparkle 自動更新(依 SUFeedURL)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            MenuBarRenderer.apply(to: button, percent: nil)
            button.target = self
            button.action = #selector(togglePopover)
        }

        panel = PanelViewController(store: store, openSettings: { [weak self] in self?.openSettings() })
        // 只設 contentSize;不要改 window frame / view frame,否則會裁 header。
        panel.contentSizeDidChange = { [weak self] size in
            self?.popover.contentSize = size
        }
        popover.delegate = self
        popover.behavior = .transient
        popover.animates = false
        popover.contentSize = NSSize(width: panelWidth, height: 280)
        popover.contentViewController = panel
        applyAppearance()
        installPopoverDismissMonitors()
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleTitle() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshScreenBudgetIfShown() }
            .store(in: &cancellables)

        // 監聽外觀偏好與系統深淺切換，即時同步至 popover 與偏好設定視窗。
        Prefs.shared.$appearanceMode
            .sink { [weak self] _ in Task { @MainActor in self?.scheduleAppearance() } }
            .store(in: &cancellables)
        DistributedNotificationCenter.default()
            .publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))
            .sink { [weak self] _ in Task { @MainActor in self?.scheduleAppearance() } }
            .store(in: &cancellables)
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.scheduleAppearance() }
        }

        // 選單列文字:用量或偏好(選單來源/語言)改變時更新。
        store.$results
            .sink { [weak self] _ in self?.scheduleTitle() }
            .store(in: &cancellables)
        store.$switchingGeminiProfile
            .sink { [weak self] _ in self?.scheduleTitle() }
            .store(in: &cancellables)
        store.$geminiDiscovery
            .sink { [weak self] _ in self?.scheduleTitle() }
            .store(in: &cancellables)
        Prefs.shared.objectWillChange
            .sink { [weak self] _ in self?.scheduleTitle() }
            .store(in: &cancellables)
        updateTitle()
    }

    func applicationDidResignActive(_ notification: Notification) {
        closePopover()
    }

    private func scheduleTitle() {
        guard !titlePending else { return }
        titlePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.titlePending = false
            self.updateTitle()
        }
    }

    private func scheduleAppearance() {
        guard !appearancePending else { return }
        appearancePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.appearancePending = false
            self.applyAppearance()
            self.scheduleTitle()
        }
    }

    private func updateTitle() {
        guard let button = statusItem?.button else { return }
        let percent = store.menuBarPercent
        let rounded = percent.map { Int(min(max($0, 0), 100).rounded()) }
        let appearance = button.effectiveAppearance.name
        let contrast = Theme.increaseContrast
        guard !hasMenuRender || lastMenuButton !== button || lastMenuPercent != rounded ||
            lastMenuAppearance != appearance || lastMenuContrast != contrast else { return }
        hasMenuRender = true
        lastMenuAppearance = appearance
        lastMenuContrast = contrast
        lastMenuButton = button
        lastMenuPercent = rounded
        MenuBarRenderer.apply(to: button, percent: percent)
        PerfMetrics.count("menuBarRender")
    }

    private func applyAppearance() {
        let resolved = Theme.resolvedAppearance(for: Prefs.shared.appearanceMode)
        if popover?.appearance?.name != resolved?.name { popover?.appearance = resolved }
        settingsWC?.applyAppearance()
        if popover?.isShown == true {
            panel?.enforceActivePopoverSurface()
        }
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            closePopover()
        } else {
            let perfID = PerfMetrics.begin("PopoverOpenAction")
            defer { PerfMetrics.end("PopoverOpenAction", perfID) }
            presentationGeneration += 1
            let generation = presentationGeneration
            applyAppearance()
            panel.setScreenContentBudget(screenBudget(for: button))
            panel.prepareForOpen()
            // D2 穩定啟用態：先啟用 .accessory app 並設為 key window，避免 NSPopoverFrame 掉入未啟用暗灰材質，
            // 同時讓 ⌘R / ⌘, / ⌘Q / Esc 打開當下即可使用。
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            panel.enforceActivePopoverSurface()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.popover.isShown, self.presentationGeneration == generation else { return }
                self.popover.contentViewController?.view.window?.makeKey()
                self.panel.enforceActivePopoverSurface()
            }
            Task { await store.refreshIfStale(60) }
        }
    }

    private func refreshScreenBudgetIfShown() {
        guard popover?.isShown == true, let button = statusItem?.button else { return }
        panel.setScreenContentBudget(screenBudget(for: button))
    }

    private func screenBudget(for button: NSStatusBarButton) -> CGFloat? {
        guard let window = button.window else { return nil }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = NSScreen.screens.max { lhs, rhs in
            let l = lhs.frame.intersection(anchor), r = rhs.frame.intersection(anchor)
            let la = l.isNull ? 0 : l.width * l.height
            let ra = r.isNull ? 0 : r.width * r.height
            return la < ra
        }
        let target = screen.flatMap { $0.frame.intersects(anchor) ? $0 : nil } ?? window.screen ?? NSScreen.main
        guard let target else { return nil }
        return PopoverHeightPolicy.budget(anchor: anchor, visibleFrame: target.visibleFrame)
    }

    private func installPopoverDismissMonitors() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            Task { @MainActor in self?.closePopoverIfEventIsOutside(event) }
            return event
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            Task { @MainActor in self?.closePopover() }
        }
    }

    private func closePopoverIfEventIsOutside(_ event: NSEvent) {
        guard popover?.isShown == true else { return }
        if let popoverWindow = popover.contentViewController?.view.window,
           event.window === popoverWindow { return }
        if let statusWindow = statusItem.button?.window,
           event.window === statusWindow { return }
        closePopover()
    }

    func popoverDidClose(_ notification: Notification) {
        presentationGeneration += 1
        panel?.presentationDidClose()
    }

    private func closePopover() {
        guard popover?.isShown == true else { return }
        presentationGeneration += 1
        panel.presentationDidClose()
        popover.performClose(nil)
    }

    private func openSettings() {
        closePopover()
        if settingsWC == nil { settingsWC = SettingsWindowController(store: store) }
        settingsWC?.applyAppearance()
        settingsWC?.showWindow(nil)
        settingsWC?.window?.center()
        settingsWC?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
