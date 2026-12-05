import AppKit
import Combine

/// 純 menu bar app 進入點:NSStatusItem + NSPopover(取代 SwiftUI MenuBarExtra,降低常駐記憶體)。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: UsageStore!
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var panel: PanelViewController!
    private var settingsWC: SettingsWindowController?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var appearanceObservation: NSKeyValueObservation?
    private var cancellables = Set<AnyCancellable>()

    // main.swift 頂層(nonisolated)要能建立本物件;@MainActor 物件改在啟動時才建。
    nonisolated override init() { super.init() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // 不顯示 Dock 圖示
        AtomicSecureFile.convergeUserCredentialPermissions()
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
        popover.behavior = .transient
        popover.animates = false
        popover.contentSize = NSSize(width: panelWidth, height: 280)
        popover.contentViewController = panel
        applyAppearance()
        installPopoverDismissMonitors()

        // 監聽外觀偏好與系統深淺切換，即時同步至 popover 與偏好設定視窗。
        Prefs.shared.$appearanceMode
            .sink { [weak self] _ in Task { @MainActor in self?.applyAppearance() } }
            .store(in: &cancellables)
        DistributedNotificationCenter.default()
            .publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))
            .sink { [weak self] _ in Task { @MainActor in self?.applyAppearance() } }
            .store(in: &cancellables)
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.applyAppearance() }
        }

        // 選單列文字:用量或偏好(選單來源/語言)改變時更新。
        store.$results
            .sink { [weak self] _ in Task { @MainActor in self?.updateTitle() } }
            .store(in: &cancellables)
        Prefs.shared.objectWillChange
            .sink { [weak self] _ in Task { @MainActor in self?.updateTitle() } }
            .store(in: &cancellables)
        updateTitle()
    }

    func applicationDidResignActive(_ notification: Notification) {
        closePopover()
    }

    private func updateTitle() {
        guard let button = statusItem?.button else { return }
        MenuBarRenderer.apply(to: button, percent: store.menuBarPercent)
    }

    private func applyAppearance() {
        let resolved = Theme.resolvedAppearance(for: Prefs.shared.appearanceMode)
        popover?.appearance = resolved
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
            applyAppearance()
            let perfID = PerfMetrics.begin("PopoverOpenAction")
            defer { PerfMetrics.end("PopoverOpenAction", perfID) }
            Task { await store.refreshIfStale(60) }   // 打開時資料過舊就重抓
            // D2 穩定啟用態：先啟用 .accessory app 並設為 key window，避免 NSPopoverFrame 掉入未啟用暗灰材質，
            // 同時讓 ⌘R / ⌘, / ⌘Q / Esc 打開當下即可使用。
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            panel.enforceActivePopoverSurface()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.popover.isShown else { return }
                self.popover.contentViewController?.view.window?.makeKey()
                self.panel.enforceActivePopoverSurface()
            }
        }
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

    private func closePopover() {
        guard popover?.isShown == true else { return }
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
