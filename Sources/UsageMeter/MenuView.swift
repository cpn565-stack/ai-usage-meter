import AppKit
import Combine

let panelWidth: CGFloat = 320
private let fallbackListHeight: CGFloat = 460
private let headerHorizontalPad: CGFloat = 14
private let cardOuterPad: CGFloat = 10
private let cardInnerHPad: CGFloat = 11
private let cardInnerVPad: CGFloat = 9
private let compactCardInnerVPad: CGFloat = 6
/// Header 上下留白：用外層 constraint 常數（不要用 NSStackView.cross-axis edgeInsets——
/// 實測它會被取成 min(top, bottom) 兩邊通用，非對稱設定直接失效）。
private let headerTopPad: CGFloat = 14
private let headerBottomPad: CGFloat = 11
private let attentionBottomGap: CGFloat = 10

/// 用量列左側標籤欄寬（含 Gemini 卡片 5.5pt 模型圓點 + 5pt 間距）。
/// 三語最長標籤 `Claude 5 小時` / `Gemini 5 小時`（11pt 約 70pt + 10.5pt 圓點 ≈ 81pt），86pt 保留安全餘裕。
let barLabelWidth: CGFloat = 86
let modelDotDiameter: CGFloat = 5.5
let modelDotSpacing: CGFloat = 5
private let barPercentWidth: CGFloat = 38
private let barResetMinWidth: CGFloat = 44

/// 點選單列 icon 後彈出的面板（原生 NSPopover 鎖定啟用態 + 低調微卡片 + 語意漸層進度條）。
@MainActor
final class PanelViewController: NSViewController {
    private let store: UsageStore
    private let openSettings: () -> Void
    private var cancellables = Set<AnyCancellable>()
    private var presentationVisible = false
    private var hasRendered = false
    private var renderDirty = true
    private var pendingRender: Task<Void, Never>?
    private var renderGeneration = 0

    private let appTile = AppTileView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let errorBadge = ErrorBadgeView()
    private let refreshButton = IconHoverButton(symbolName: "arrow.clockwise")
    private let spinner = NSProgressIndicator()
    private let headerStack = NSStackView()

    private let attentionHost = NSView()
    private var attentionHeight: NSLayoutConstraint!
    private var scrollTopGap: NSLayoutConstraint!
    private var attentionBannerView: NSView?

    private let providerStack = NSStackView()
    private let scrollView = NSScrollView()
    private var scrollHeight: NSLayoutConstraint!
    private let footerStack = NSStackView()
    private var rowViewsBySlot: [String: NSView] = [:]
    private struct CardStructure: Equatable {
        var usage: ProviderUsage
        var bucketKeys: [String]
        var bucketLabels: [String]
        var sharedReset: Bool
        var multi: Bool
        var language: AppLanguage
        var contrast: Bool
        var aisw: Bool
        var mismatch: Bool
        var switching: String?
        var suggestion: String?
        var statusNote: String?
        var cliIsolated: Bool
        var showAccessory: Bool
        var compact: Bool
        var collapsible: Bool
    }
    private struct CardBinding {
        let structure: CardStructure
        let view: NSView
        let update: ([UsageBucket], Date) -> Void
    }
    private var cardBindings: [String: CardBinding] = [:]
    private var expandedCompactSlots = Set<String>()
    private var lastAttention: AttentionInfo?
    private var switchBanner: NSView?
    private var switchBannerText: String?
    private var emptyRow: NSView?
    private var emptyLanguage: AppLanguage?
    private var prefsFooter: FooterActionButton?
    private var quitFooter: FooterActionButton?
    private var lastHeader: String?
    private var lastErrorTooltip: String?
    private var lastFooterLanguage: AppLanguage?
    private var lastContrast: Bool?
    private var screenContentBudget: CGFloat?
    private var measuredListHeight: CGFloat?
    private var measuredFixedHeight: CGFloat?
    private var geometryDirty = true

    var contentSizeDidChange: ((NSSize) -> Void)?
    /// 測試用：強制模擬本機是否有裝 `aisw`，確保切換按鈕布局在無 `aisw` 環境也能回歸測試。
    var aiswInstalledOverrideForTest: Bool? = nil

    private var lang: AppLanguage { Prefs.shared.language }
    private var isAiswAvailable: Bool { aiswInstalledOverrideForTest ?? store.aiswAvailable }

    init(store: UsageStore, openSettings: @escaping () -> Void) {
        self.store = store
        self.openSettings = openSettings
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = PanelRootView()
        root.onRefresh = { [weak self] in self?.refreshTapped() }
        root.onOpenSettings = { [weak self] in self?.openSettings() }
        root.onQuit = { NSApp.terminate(nil) }
        root.onEscape = { [weak self] in self?.view.window?.performClose(nil) }
        root.widthAnchor.constraint(equalToConstant: panelWidth).isActive = true

        // ── Header：25pt App 圖塊 + 標題/狀態列 + 錯誤徽章（有錯才出現）+ 右上角重新整理 ──
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = Theme.textPrimary
        statusLabel.font = .systemFont(ofSize: 10.5)
        statusLabel.textColor = Theme.textSecondary
        statusLabel.lineBreakMode = .byTruncatingTail

        errorBadge.isHidden = true

        refreshButton.target = self
        refreshButton.action = #selector(refreshTapped)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true

        let titleCol = NSStackView(views: [titleLabel, statusLabel])
        titleCol.orientation = .vertical
        titleCol.spacing = 1.5
        titleCol.alignment = .leading
        titleCol.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        headerSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        headerStack.orientation = .horizontal
        headerStack.spacing = 6
        headerStack.alignment = .centerY
        headerStack.edgeInsets = NSEdgeInsets(top: 0, left: headerHorizontalPad, bottom: 0, right: headerHorizontalPad)
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        for v in [appTile as NSView, titleCol, headerSpacer, errorBadge, refreshButton, spinner] {
            headerStack.addArrangedSubview(v)
        }
        headerStack.setCustomSpacing(9, after: appTile)

        // ── 注意橫幅容器（僅在有 ≥90% 項目時顯示）──
        attentionHost.translatesAutoresizingMaskIntoConstraints = false
        attentionHeight = attentionHost.heightAnchor.constraint(equalToConstant: 0)
        attentionHeight.isActive = true

        // ── 用量清單（可捲動微卡片群組）──
        providerStack.orientation = .vertical
        providerStack.alignment = .leading
        providerStack.spacing = 7
        providerStack.translatesAutoresizingMaskIntoConstraints = false

        let doc = FlippedDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(providerStack)
        NSLayoutConstraint.activate([
            providerStack.topAnchor.constraint(equalTo: doc.topAnchor),
            providerStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: cardOuterPad),
            providerStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -cardOuterPad),
            providerStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -3),
        ])

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = doc
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        doc.widthAnchor.constraint(equalTo: scrollView.widthAnchor).isActive = true
        scrollHeight = scrollView.heightAnchor.constraint(equalToConstant: 60)
        scrollHeight.isActive = true

        // ── 分隔線 + 單列精簡動作列 ──
        let sep = HairlineView(color: Theme.separator)
        sep.translatesAutoresizingMaskIntoConstraints = false

        footerStack.orientation = .horizontal
        footerStack.alignment = .centerY
        footerStack.spacing = 8
        footerStack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 8, right: 10)
        footerStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerStack)
        root.addSubview(attentionHost)
        root.addSubview(scrollView)
        root.addSubview(sep)
        root.addSubview(footerStack)

        scrollTopGap = scrollView.topAnchor.constraint(equalTo: attentionHost.bottomAnchor, constant: 0)

        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: headerTopPad),
            headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            attentionHost.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: headerBottomPad),
            attentionHost.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: cardOuterPad),
            attentionHost.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -cardOuterPad),

            scrollTopGap,
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            sep.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 7),
            sep.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: headerHorizontalPad),
            sep.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -headerHorizontalPad),
            sep.heightAnchor.constraint(equalToConstant: 1),

            footerStack.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 5),
            footerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerStack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let refresh: () -> Void = { [weak self] in self?.scheduleRender() }
        store.$results.sink { _ in refresh() }.store(in: &cancellables)
        store.$isRefreshing.sink { _ in refresh() }.store(in: &cancellables)
        store.$lastRefresh.sink { _ in refresh() }.store(in: &cancellables)
        store.$lastSuccessfulRefresh.sink { _ in refresh() }.store(in: &cancellables)
        store.$switchingGeminiProfile.sink { _ in refresh() }.store(in: &cancellables)
        store.$geminiSwitchError.sink { _ in refresh() }.store(in: &cancellables)
        store.$geminiDiscovery.sink { _ in refresh() }.store(in: &cancellables)
        store.$aiswAvailable.sink { _ in refresh() }.store(in: &cancellables)
        Prefs.shared.objectWillChange.sink { _ in refresh() }.store(in: &cancellables)
        if !store.isFixture {
            NSWorkspace.shared.notificationCenter
                .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
                .receive(on: RunLoop.main)
                .sink { _ in refresh() }
                .store(in: &cancellables)
        }
    }

    private func scheduleRender() {
        renderDirty = true
        PerfMetrics.count("panelNotification")
        guard presentationVisible, pendingRender == nil else { return }
        PerfMetrics.count("panelFlushScheduled")
        let generation = renderGeneration
        pendingRender = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
            guard let self, self.presentationVisible, self.renderGeneration == generation else { return }
            self.pendingRender = nil
            if self.renderDirty { self.rebuild() }
        }
    }

    // Await the actual queued flush rather than guessing a wall-clock delay in CI.
    func awaitPendingRenderForTest() async {
        let task = pendingRender
        await task?.value
    }

    /// Called before show; an existing rendered tree is immediately reusable.
    func prepareForOpen() {
        _ = view
        presentationVisible = true
        if !hasRendered { rebuild() }
        else if geometryDirty { applyCachedHeight() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        PerfMetrics.event("PopoverWillAppear")
        prepareForOpen()
        enforceActivePopoverSurface()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        PerfMetrics.event("PopoverDidAppear")
        // Recompute time-derived presentation and consume latest dirty data.
        scheduleRender()
    }

    func presentationDidClose() {
        presentationVisible = false
        renderGeneration += 1
        pendingRender?.cancel()
        pendingRender = nil
        renderDirty = true
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        presentationDidClose()
    }

    /// 強制外層 NSPopoverFrame（NSVisualEffectView）維持 active 狀態，避免未啟用時掉入暗灰材質。
    func enforceActivePopoverSurface() {
        if isViewLoaded { (view as? PanelRootView)?.enforceActiveSurface() }
    }

    override func cancelOperation(_ sender: Any?) {
        view.window?.performClose(nil)
    }

    @objc private func refreshTapped() { Task { await store.refreshAll() } }

    @objc private func switchGeminiTapped(_ sender: NSButton) {
        guard let profile = sender.identifier?.rawValue, !profile.isEmpty else { return }
        Task { await store.switchGeminiProfile(profile) }
    }

    /// Self-test probe。不改布局，只量測。
    func probeLayoutForTest() -> PanelLayoutProbe {
        _ = view
        rebuild()
        view.layoutSubtreeIfNeeded()
        let refreshFrame = refreshButton.convert(refreshButton.bounds, to: view)
        let headerFrame = headerStack.convert(headerStack.bounds, to: view)
        let statusFrame = statusLabel.convert(statusLabel.bounds, to: view)
        let titleFrame = titleLabel.convert(titleLabel.bounds, to: view)
        let attentionFrame = attentionBannerView.map { $0.convert($0.bounds, to: view) }
        let scrollFrame = scrollView.convert(scrollView.bounds, to: view)
        var rightmost: CGFloat = 0
        func walk(_ v: NSView) {
            if v.isHidden { return }
            let f = v.convert(v.bounds, to: self.view)
            rightmost = max(rightmost, f.maxX)
            for c in v.subviews { walk(c) }
        }
        walk(view)
        return PanelLayoutProbe(
            contentSize: preferredContentSize,
            headerHeight: headerFrame.height,
            headerMinY: headerFrame.minY,
            titleMinY: titleFrame.minY,
            statusMinY: statusFrame.minY,
            statusHeight: statusFrame.height,
            refreshVisible: !refreshButton.isHidden,
            refreshMaxX: refreshFrame.maxX,
            refreshMinY: refreshFrame.minY,
            rightmostContentX: rightmost,
            panelWidth: panelWidth,
            attentionBannerFrame: attentionFrame,
            scrollViewFrame: scrollFrame
        )
    }

    func renderForPerformanceTest(now: Date) {
        _ = view
        rebuild(now: now)
    }

    func cardForPerformanceTest(slot: String) -> NSView? { rowViewsBySlot[slot] }

    func isSlotCompactForTest(_ slotID: String) -> Bool {
        cardBindings[slotID]?.structure.compact == true
    }

    private func toggleCompactSlot(_ slotID: String) {
        if expandedCompactSlots.contains(slotID) {
            expandedCompactSlots.remove(slotID)
        } else {
            expandedCompactSlots.insert(slotID)
        }
        rebuild()
    }

    private func rebuild(now: Date = Date()) {
        guard isViewLoaded else { return }
        let perfID = PerfMetrics.begin("PanelRender")
        defer { PerfMetrics.end("PanelRender", perfID) }
        PerfMetrics.count("panelRender")
        renderDirty = false
        hasRendered = true
        var layoutDirty = measuredListHeight == nil
        let language = lang
        let contrast = Theme.increaseContrast
        let themeChanged = lastContrast != contrast
        lastContrast = contrast
        let title = Loc.tr("app.title", language)
        if titleLabel.stringValue != title { titleLabel.stringValue = title }
        titleLabel.textColor = Theme.textPrimary
        refreshButton.toolTip = Loc.tr("btn.refresh", language)

        let ordered = store.orderedUsages()
        let active = ordered.filter { usage in
            guard Prefs.shared.isProviderEnabled(usage.provider) else { return false }
            if usage.provider == .codex && !usage.accountKey.isEmpty { return Prefs.shared.isCodexAccountEnabled(usage.accountKey) }
            if usage.provider == .gemini && !usage.accountKey.isEmpty { return Prefs.shared.isGeminiAccountEnabled(usage.accountKey) }
            return true
        }
        let multiCodex = active.filter { $0.provider == .codex }.count > 1
        let multiGemini = active.filter { $0.provider == .gemini }.count > 1

        let errorUsages = active.filter { $0.error != nil }
        let status = statusInfo(now: now, errorCount: errorUsages.count)
        if lastHeader != status.text {
            statusLabel.stringValue = status.text
            statusLabel.toolTip = status.text
            lastHeader = status.text
        }
        statusLabel.textColor = status.isWarning ? Theme.errorText : Theme.textSecondary

        if errorUsages.isEmpty {
            errorBadge.isHidden = true
            lastErrorTooltip = nil
        } else {
            errorBadge.isHidden = false
            let names = errorUsages.map {
                $0.rowTitle(multiCodex: multiCodex, multiGemini: multiGemini, lang: lang)
            }
            let tooltip = names.joined(separator: "\n")
            if tooltip != lastErrorTooltip {
                errorBadge.configure(count: errorUsages.count, tooltip: tooltip)
                lastErrorTooltip = tooltip
            }
        }

        if store.isRefreshing && spinner.isHidden {
            refreshButton.isHidden = true; spinner.isHidden = false; spinner.startAnimation(nil)
        } else if !store.isRefreshing && !spinner.isHidden {
            spinner.stopAnimation(nil); spinner.isHidden = true; refreshButton.isHidden = false
        }

        // 收集顯示中的項目，同時用來建注意橫幅與用量清單
        var visibleEntries: [(usage: ProviderUsage, shown: [UsageBucket])] = []
        for usage in active {
            let enabled = Prefs.shared.effectiveEnabled(usage.slotID, buckets: usage.buckets)
            let shown = usage.buckets.filter { enabled.contains($0.key) }
            if shown.isEmpty && usage.error == nil && !usage.buckets.isEmpty { continue }
            visibleEntries.append((usage, shown))
        }

        let policy = store.quotaPolicy(at: now)
        let suggested = store.switchingGeminiProfile == nil && isAiswAvailable
            ? policy.suggestedSlot(in: visibleEntries.map(\.usage)) : nil
        let nextAttention = Self.attentionBannerInfo(entries: visibleEntries, multiCodex: multiCodex,
                                                        multiGemini: multiGemini, lang: language, now: now)
        if nextAttention != lastAttention || themeChanged {
            let previous = lastAttention
            lastAttention = nextAttention
            for v in attentionHost.subviews { v.removeFromSuperview() }
            attentionBannerView = nil
            if let attention = nextAttention {
                let banner = makeAttentionBanner(attention)
                banner.translatesAutoresizingMaskIntoConstraints = false
                attentionHost.addSubview(banner)
                NSLayoutConstraint.activate([
                    banner.topAnchor.constraint(equalTo: attentionHost.topAnchor),
                    banner.leadingAnchor.constraint(equalTo: attentionHost.leadingAnchor),
                    banner.trailingAnchor.constraint(equalTo: attentionHost.trailingAnchor),
                    banner.bottomAnchor.constraint(equalTo: attentionHost.bottomAnchor),
                ])
                attentionBannerView = banner
            }
            // The attention banner is explicitly single-line; only its presence or
            // changed badge/locale can change vertical geometry.
            if (previous == nil) != (nextAttention == nil) ||
                (previous?.extraCount ?? 0) != (nextAttention?.extraCount ?? 0) ||
                lastFooterLanguage != language || themeChanged { layoutDirty = true }
        }

        var desired: [NSView] = []
        var nextBindings: [String: CardBinding] = [:]
        var showedGeminiSwitchError = false
        for entry in visibleEntries {
            let usage = entry.usage
            if usage.provider == .gemini, !showedGeminiSwitchError,
               let message = store.geminiSwitchError, !message.isEmpty {
                if switchBanner == nil || switchBannerText != message {
                    switchBanner = makeSwitchErrorBanner(message)
                    switchBannerText = message
                    layoutDirty = true
                }
                if let banner = switchBanner { desired.append(banner) }
                showedGeminiSwitchError = true
            }
            var metadata = usage
            metadata.buckets = []
            metadata.updatedAt = nil
            metadata.lastAttemptAt = nil
            let suggestion = suggested == usage.slotID ? (policy.order == .weeklyReset ? "weekly" : policy.order.model) : nil
            let statusNote = quotaStatusNote(usage, shown: entry.shown, now: now)
            let isGemini = usage.provider == .gemini
            if isGemini && (usage.isActiveAccount || usage.isLiveAccount) {
                expandedCompactSlots.remove(usage.slotID)
            }
            let isThisSwitching = isGemini
                && store.switchingGeminiProfile != nil
                && store.switchingGeminiProfile == usage.aiswProfileName
            let canCompactGemini = Prefs.shared.compactIdleGeminiCards
                && isGemini
                && multiGemini
                && !usage.isActiveAccount
                && !usage.isLiveAccount
                && statusNote == nil
                && !entry.shown.isEmpty
                && !isThisSwitching
            let isCompact = canCompactGemini && !expandedCompactSlots.contains(usage.slotID)
            let structure = CardStructure(usage: metadata,
                bucketKeys: entry.shown.map(\.key), bucketLabels: entry.shown.map(\.label),
                sharedReset: isCompact ? false : (Self.sharedResetDate(for: entry.shown) != nil),
                multi: isGemini ? multiGemini : (usage.provider == .codex && multiCodex),
                language: language, contrast: contrast,
                aisw: isGemini && isAiswAvailable,
                mismatch: isGemini && store.geminiDiscovery.liveMismatch,
                switching: isGemini ? store.switchingGeminiProfile : nil,
                suggestion: suggestion, statusNote: statusNote,
                cliIsolated: isGemini && Prefs.shared.isolateGeminiCliSwitch,
                showAccessory: shouldShowPlanAccessory(usage),
                compact: isCompact,
                collapsible: canCompactGemini)
            let binding: CardBinding
            if let previous = cardBindings[usage.slotID], previous.structure == structure {
                binding = previous
                previous.update(entry.shown, now)
            } else {
                let built = isCompact
                    ? makeCompactGeminiCard(usage, shown: entry.shown, suggestion: suggestion, now: now)
                    : makeProviderCard(usage, shown: entry.shown,
                        multiCodex: multiCodex, multiGemini: multiGemini,
                        collapsibleBackup: canCompactGemini, suggestion: suggestion, statusNote: statusNote, now: now)
                binding = CardBinding(structure: structure, view: built.view, update: built.update)
                PerfMetrics.count("cardCreate")
                layoutDirty = true
            }
            nextBindings[usage.slotID] = binding
            desired.append(binding.view)
        }
        if !showedGeminiSwitchError { switchBanner = nil; switchBannerText = nil }
        if visibleEntries.isEmpty {
            if emptyRow == nil || emptyLanguage != language {
                emptyRow = makeLabel(Loc.tr("row.noProviders", language), size: 11, color: Theme.textSecondary)
                emptyLanguage = language
            }
            if let emptyRow { desired.append(emptyRow) }
        }
        cardBindings = nextBindings
        rowViewsBySlot = nextBindings.mapValues(\.view)
        let existing = providerStack.arrangedSubviews
        let orderChanged = existing.count != desired.count ||
            !zip(existing, desired).allSatisfy { pair in pair.0 === pair.1 }
        if orderChanged {
            for v in existing where !desired.contains(where: { $0 === v }) {
                providerStack.removeArrangedSubview(v)
                v.removeFromSuperview()
                PerfMetrics.count("rowRemove")
            }
            for (index, v) in desired.enumerated() {
                let current = providerStack.arrangedSubviews
                if index < current.count && current[index] === v { continue }
                if current.contains(where: { $0 === v }) {
                    providerStack.removeArrangedSubview(v)
                    v.removeFromSuperview()
                }
                providerStack.insertArrangedSubview(v, at: index)
                v.widthAnchor.constraint(equalTo: providerStack.widthAnchor).isActive = true
            }
            layoutDirty = true
        }

        if prefsFooter == nil || quitFooter == nil {
            let prefsBtn = FooterActionButton(title: Loc.tr("btn.prefs", language), shortcut: "⌘,") { [weak self] in
                self?.openSettings()
            }
            let footerSpacer = NSView()
            footerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
            footerSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            let quitBtn = FooterActionButton(title: Loc.tr("btn.quit", language), shortcut: "⌘Q") {
                NSApp.terminate(nil)
            }
            prefsFooter = prefsBtn; quitFooter = quitBtn
            for v in [prefsBtn as NSView, footerSpacer, quitBtn] { footerStack.addArrangedSubview(v) }
            layoutDirty = true
        }
        if lastFooterLanguage != language || themeChanged {
            prefsFooter?.configure(title: Loc.tr("btn.prefs", language))
            quitFooter?.configure(title: Loc.tr("btn.quit", language))
            lastFooterLanguage = language
            layoutDirty = true
        }
        if layoutDirty { updateContentSize() }
        else if geometryDirty { applyCachedHeight() }
    }

    private func scrollToProvider(slotID: String) {
        guard let target = rowViewsBySlot[slotID], let doc = scrollView.documentView else { return }
        let rectInDoc = target.convert(target.bounds, to: doc)
        doc.scrollToVisible(rectInDoc.insetBy(dx: 0, dy: -6))
    }

    func setScreenContentBudget(_ budget: CGFloat?) {
        guard screenContentBudget != budget else { return }
        screenContentBudget = budget
        geometryDirty = true
        if presentationVisible && hasRendered { applyCachedHeight() }
    }

    private func updateContentSize() {
        let perfID = PerfMetrics.begin("PanelLayout")
        defer { PerfMetrics.end("PanelLayout", perfID) }
        PerfMetrics.count("panelLayout")
        // 絕不 setFrameSize 到異常高度 — 那會讓 popover 只顯示一截並裁掉 header。
        // 高度用各段加總，不用 view.fittingSize（它會被上一輪 frame 污染）。
        let savedOrigin = scrollView.contentView.bounds.origin
        scrollHeight.constant = 1

        let attentionBlockH: CGFloat
        if let banner = attentionBannerView {
            banner.layoutSubtreeIfNeeded()
            let h = max(ceil(banner.fittingSize.height), 26)
            attentionHeight.constant = h
            scrollTopGap.constant = attentionBottomGap
            attentionBlockH = h + attentionBottomGap
        } else {
            attentionHeight.constant = 0
            scrollTopGap.constant = 0
            attentionBlockH = 0
        }

        view.layoutSubtreeIfNeeded()

        var stackH: CGFloat = 0
        let rows = providerStack.arrangedSubviews
        if rows.isEmpty {
            stackH = 1
        } else {
            for (i, row) in rows.enumerated() {
                row.layoutSubtreeIfNeeded()
                stackH += max(row.fittingSize.height, 1)
                if i > 0 { stackH += providerStack.spacing }
            }
            stackH += 3 // providerStack bottom inset
        }
        let headerH = max(headerStack.fittingSize.height, 30) + headerTopPad + headerBottomPad
        let footerH = max(footerStack.fittingSize.height, 30)
        let chrome: CGFloat = 7 + 1 + 5
        measuredListHeight = max(ceil(stackH), 1)
        measuredFixedHeight = ceil(headerH + attentionBlockH + chrome + footerH)
        applyCachedHeight(savedOrigin: savedOrigin)
    }

    private func applyCachedHeight(savedOrigin: NSPoint? = nil) {
        guard let natural = measuredListHeight, let fixed = measuredFixedHeight else { return }
        geometryDirty = false
        let target = PopoverHeightPolicy.size(naturalList: natural, fixed: fixed,
            budget: screenContentBudget, fallbackList: fallbackListHeight)
        let origin = savedOrigin ?? scrollView.contentView.bounds.origin
        if scrollHeight.constant != target.list { scrollHeight.constant = target.list }
        let size = NSSize(width: panelWidth, height: target.content)
        if preferredContentSize != size {
            preferredContentSize = size
            contentSizeDidChange?(size)
            PerfMetrics.count("panelResize")
        }
        view.layoutSubtreeIfNeeded()
        if let doc = scrollView.documentView {
            let maxY = max(0, doc.bounds.height - scrollView.contentView.bounds.height)
            scrollView.contentView.scroll(to: NSPoint(x: origin.x, y: min(max(origin.y, 0), maxY)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    // MARK: - Pure UI helpers (testable)

    /// 同一家所有顯示中 bucket 的重置時間皆存在且差距 < 60 秒（且至少 2 列）時，合併到標題列右側。
    static func sharedResetDate(for buckets: [UsageBucket]) -> Date? {
        guard buckets.count >= 2 else { return nil }
        let dates = buckets.compactMap(\.resetsAt)
        guard dates.count == buckets.count,
              let earliest = dates.min(),
              let latest = dates.max(),
              latest.timeIntervalSince(earliest) < 60 else {
            return nil
        }
        return earliest
    }

    struct AttentionInfo: Equatable {
        /// 左側精簡項目名（可優雅尾端省略，不截斷半字）
        var subject: String
        /// 右側固定狀態與倒數（例如「已用完 · 3h03m」或「95% · 3h35m」，絕不截斷）
        var detail: String
        /// 完整單行／多行 tooltip（列出全部 ≥90% 項目）
        var tooltip: String
        var firstSlotID: String
        var count: Int
        var extraCount: Int { max(0, count - 1) }
    }

    /// 彙整所有顯示中 ≥90% 的項目（多帳號 Gemini 僅提醒使用中／實際登入帳號，避免切走後的舊帳號讓頂部常駐紅條）。
    /// 橫幅採單行「左精簡名稱 ＋ 右固定狀態倒數 ＋ 選填 +N」，避免長帳號名擠爆或截字。
    static func attentionBannerInfo(
        entries: [(usage: ProviderUsage, shown: [UsageBucket])],
        multiCodex: Bool,
        multiGemini: Bool,
        lang: AppLanguage,
        now: Date = Date()
    ) -> AttentionInfo? {
        struct Item {
            var usage: ProviderUsage
            var bucket: UsageBucket
            var order: Int
        }
        var items: [Item] = []
        var idx = 0
        for entry in entries {
            // 多帳號 Gemini：已切換走的備用帳號靠列表紅條提示即可，不霸佔頂部注意橫幅
            if entry.usage.provider == .gemini, multiGemini,
               !entry.usage.isActiveAccount && !entry.usage.isLiveAccount {
                continue
            }
            for b in entry.shown where b.usedPercent >= 90 {
                items.append(Item(usage: entry.usage, bucket: b, order: idx))
                idx += 1
            }
        }
        guard !items.isEmpty else { return nil }
        items.sort { a, b in
            if a.bucket.usedPercent != b.bucket.usedPercent {
                return a.bucket.usedPercent > b.bucket.usedPercent
            }
            switch (a.bucket.resetsAt, b.bucket.resetsAt) {
            case let (da?, db?) where da != db: return da < db
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.order < b.order
            }
        }

        func shortSubject(_ item: Item) -> String {
            let bucketLabel = Loc.tr(item.bucket.label, lang)
            if item.usage.provider == .gemini, multiGemini {
                let acct = item.usage.localizedAccountLabel(lang)
                if !acct.isEmpty { return "\(acct) · \(bucketLabel)" }
            }
            let provTitle = item.usage.rowTitle(multiCodex: multiCodex, multiGemini: multiGemini, lang: lang)
            return "\(provTitle) \(bucketLabel)"
        }

        func compactDetail(_ item: Item) -> String {
            let pctInt = Int(item.bucket.usedPercent.rounded())
            let status = pctInt >= 100 ? Loc.tr("banner.status.exhausted", lang) : "\(pctInt)%"
            let resetStr = formatReset(item.bucket.resetsAt, lang: lang, glyph: false, now: now)
            return resetStr.isEmpty ? status : "\(status) · \(resetStr)"
        }

        func fullTooltipLine(_ item: Item) -> String {
            let provTitle = item.usage.rowTitle(multiCodex: multiCodex, multiGemini: multiGemini, lang: lang)
            let bucketLabel = Loc.tr(item.bucket.label, lang)
            let pctInt = Int(item.bucket.usedPercent.rounded())
            let resetStr = formatReset(item.bucket.resetsAt, lang: lang, glyph: false, now: now)
            if pctInt >= 100 {
                if !resetStr.isEmpty {
                    return String(format: Loc.tr("banner.exhausted.reset", lang), provTitle, bucketLabel, resetStr)
                }
                return String(format: Loc.tr("banner.exhausted", lang), provTitle, bucketLabel)
            } else {
                if !resetStr.isEmpty {
                    return String(format: Loc.tr("banner.high.reset", lang), provTitle, bucketLabel, pctInt, resetStr)
                }
                return String(format: Loc.tr("banner.high", lang), provTitle, bucketLabel, pctInt)
            }
        }

        let top = items[0]
        return AttentionInfo(
            subject: shortSubject(top),
            detail: compactDetail(top),
            tooltip: items.map(fullTooltipLine).joined(separator: "\n"),
            firstSlotID: top.usage.slotID,
            count: items.count
        )
    }

    static func barTooltip(label: String, bucket: UsageBucket, lang: AppLanguage, now: Date = Date()) -> String {
        var parts: [String] = [label]
        if let elapsed = bucket.elapsedFraction(now: now) {
            parts.append(String(format: Loc.tr("tip.elapsed", lang), Int((elapsed * 100).rounded())))
        }
        parts.append(String(format: Loc.tr("tip.used", lang), Int(bucket.usedPercent.rounded())))
        if let resetsAt = bucket.resetsAt {
            let absStr = formatAbsoluteReset(resetsAt, lang: lang, now: now)
            if !absStr.isEmpty {
                parts.append(String(format: Loc.tr("tip.resetsAt", lang), absStr))
            }
        }
        return parts.joined(separator: " · ")
    }

    static func barColor(_ p: Double) -> NSColor {
        Theme.barPrimaryColor(for: p)
    }

    static func percentColor(_ p: Double) -> NSColor {
        Theme.percentTextColor(for: p)
    }

    static func resetColor(_ date: Date?, now: Date = Date()) -> NSColor {
        Theme.resetTextColor(for: date, now: now)
    }

    // MARK: - Card & Row builders

    private func makeAttentionBanner(_ info: AttentionInfo) -> NSView {
        let box = InteractiveTintBoxView(
            normalColor: Theme.attentionBg,
            hoverColor: Theme.attentionHoverBg,
            cornerRadius: 8
        ) { [weak self] in
            self?.scrollToProvider(slotID: info.firstSlotID)
        }
        box.layer?.masksToBounds = true
        box.toolTip = info.tooltip

        let accentBar = TintBoxView(backgroundColor: Theme.criticalText, cornerRadius: 0)
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.setAccessibilityElement(false)
        box.addSubview(accentBar)

        let dot = TintBoxView(backgroundColor: Theme.criticalText, cornerRadius: 3)
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
        ])

        let subjectLbl = makeLabel(info.subject, size: 11, weight: .medium, color: Theme.criticalText, truncates: true)
        subjectLbl.isSelectable = false
        subjectLbl.usesSingleLineMode = true
        subjectLbl.maximumNumberOfLines = 1
        subjectLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subjectLbl.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let detailLbl = makeLabel(info.detail, size: 10.5, weight: .semibold, color: Theme.criticalText, mono: true)
        detailLbl.isSelectable = false
        detailLbl.usesSingleLineMode = true
        detailLbl.alignment = .right
        detailLbl.setContentHuggingPriority(.required, for: .horizontal)
        detailLbl.setContentCompressionResistancePriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        var rowViews: [NSView] = [dot, subjectLbl, spacer, detailLbl]
        if info.extraCount > 0 {
            let moreBadge = makeBadge(
                "+\(info.extraCount)",
                textColor: Theme.criticalText,
                backgroundColor: Theme.attentionBg
            )
            rowViews.append(moreBadge)
        }

        let h = NSStackView(views: rowViews)
        h.orientation = .horizontal
        h.spacing = 6
        h.alignment = .centerY
        h.distribution = .fill
        h.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(h)

        NSLayoutConstraint.activate([
            accentBar.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            accentBar.topAnchor.constraint(equalTo: box.topAnchor),
            accentBar.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: 3),

            h.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            h.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            h.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            h.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
        ])
        return box
    }

    static func compactCardTooltip(usage: ProviderUsage, buckets: [UsageBucket], lang: AppLanguage, now: Date) -> String {
        var lines: [String] = []
        if let email = usage.accountEmail, !email.isEmpty {
            lines.append(email)
        } else {
            lines.append(usage.rowTitle(multiCodex: false, multiGemini: true, lang: lang))
        }
        for b in buckets {
            let label = Loc.tr(b.label, lang)
            let pct = "\(Int(b.usedPercent.rounded()))%"
            let reset = formatReset(b.resetsAt, lang: lang, glyph: true, now: now)
            lines.append(reset.isEmpty ? "\(label): \(pct)" : "\(label): \(pct) (\(reset))")
        }
        return lines.joined(separator: "\n")
    }

    private func makeChevronIndicator(symbolName: String) -> NSImageView {
        let iconView = NSImageView()
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        iconView.image = img?.withSymbolConfiguration(cfg) ?? img
        iconView.contentTintColor = Theme.textSecondary
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        return iconView
    }

    private func quotaStatusNote(_ usage: ProviderUsage, shown: [UsageBucket], now: Date) -> String? {
        let stale = usage.needsUpdate(at: now, interval: Prefs.shared.pollInterval, shown: shown)
        guard stale || usage.error != nil else { return nil }
        var parts: [String] = []
        if usage.needsLogin {
            parts.append(Loc.tr("usage.login", lang))
        } else if stale {
            parts.append(Loc.tr("usage.stale", lang))
        }
        if let last = usage.updatedAt {
            let time = Calendar.current.isDate(last, inSameDayAs: now)
                ? shortTime(last) : DateFormatter.localizedString(from: last, dateStyle: .short, timeStyle: .short)
            parts.append(String(format: Loc.tr("usage.lastGood", lang), time))
        }
        if let attempt = usage.lastAttemptAt, usage.error != nil {
            parts.append(String(format: Loc.tr("usage.attempt", lang), shortTime(attempt)))
        }
        if let error = usage.error { parts.append(error) }
        return parts.joined(separator: " · ")
    }

    private func makeGeminiActionPillButton(for usage: ProviderUsage, suggestion: String?) -> PillButton? {
        guard usage.provider == .gemini,
              isAiswAvailable,
              let profile = usage.aiswProfileName, !profile.isEmpty else {
            return nil
        }
        let showSync = usage.isActiveAccount && store.geminiDiscovery.liveMismatch
        let showSwitch = !usage.isActiveAccount
        guard showSwitch || showSync else { return nil }

        let isThisSwitching = (store.switchingGeminiProfile == profile)
        let btn: PillButton
        if isThisSwitching {
            btn = PillButton(
                title: Loc.tr("gemini.action.switching", lang),
                textColor: Theme.textSecondary,
                normalBg: Theme.neutralBadgeBg,
                hoverBg: Theme.neutralBadgeBg,
                borderColor: nil,
                target: self,
                action: #selector(switchGeminiTapped)
            )
        } else if showSync {
            btn = PillButton(
                title: Loc.tr("gemini.action.sync", lang),
                textColor: Theme.errorText,
                normalBg: Theme.errorBg,
                hoverBg: Theme.errorHoverBg,
                borderColor: Theme.errorBorder,
                target: self,
                action: #selector(switchGeminiTapped)
            )
            btn.toolTip = Loc.tr("gemini.mismatch.tooltip", lang)
        } else {
            btn = PillButton(
                title: Loc.tr(suggestion != nil ? "gemini.recommend" : "gemini.action.switch", lang),
                textColor: Theme.switchAccent,
                normalBg: Theme.switchNormalBg,
                hoverBg: Theme.switchHoverBg,
                borderColor: Theme.switchBorder,
                target: self,
                action: #selector(switchGeminiTapped)
            )
        }
        if let suggestion {
            if suggestion == "weekly" {
                btn.toolTip = Loc.tr("gemini.suggestTip.weekly", lang)
            } else {
                let model = suggestion == "partner" ? "Claude/GPT" : suggestion.capitalized
                btn.toolTip = String(format: Loc.tr("gemini.suggestTip", lang), model)
            }
        } else if showSwitch {
            btn.toolTip = Loc.tr("gemini.backup", lang)
        }
        btn.identifier = NSUserInterfaceItemIdentifier(profile)
        btn.isEnabled = (store.switchingGeminiProfile == nil)
        return btn
    }

    private func makeCompactGeminiCard(_ usage: ProviderUsage, shown: [UsageBucket], suggestion: String?, now: Date)
        -> (view: NSView, update: ([UsageBucket], Date) -> Void) {
        let cardLanguage = lang
        let slotID = usage.slotID
        let tile = ProviderTileView(brand: .gemini)

        let shortLabel = usage.localizedAccountLabel(lang)
        let displayTitle = shortLabel.isEmpty
            ? usage.rowTitle(multiCodex: false, multiGemini: true, lang: lang)
            : shortLabel
        let name = makeStyledProviderTitle(displayTitle)
        name.maximumNumberOfLines = 1
        name.cell?.truncatesLastVisibleLine = true
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let maxPct = shown.map(\.usedPercent).max() ?? 0
        let pctText = "\(Int(maxPct.rounded()))%"
        let pctWeight: NSFont.Weight = maxPct >= 70 ? .semibold : .medium
        let pctLbl = makeLabel(pctText, size: 12, weight: pctWeight,
                               color: Self.percentColor(maxPct), mono: true)
        pctLbl.alignment = .right
        pctLbl.setContentHuggingPriority(.required, for: .horizontal)
        pctLbl.setContentCompressionResistancePriority(.required, for: .horizontal)

        let chevron = makeChevronIndicator(symbolName: "chevron.right")

        var rowViews: [NSView] = [tile, name, spacer, pctLbl, chevron]
        if let btn = makeGeminiActionPillButton(for: usage, suggestion: suggestion) {
            rowViews.append(btn)
        }

        let head = NSStackView(views: rowViews)
        head.orientation = .horizontal
        head.spacing = 5.5
        head.alignment = .centerY
        head.translatesAutoresizingMaskIntoConstraints = false
        head.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true

        let initialTip = Self.compactCardTooltip(usage: usage, buckets: shown, lang: lang, now: now)
        name.toolTip = initialTip
        pctLbl.toolTip = initialTip

        let toggleSurface = CompactToggleSurfaceView { [weak self] in
            self?.toggleCompactSlot(slotID)
        }
        toggleSurface.translatesAutoresizingMaskIntoConstraints = false
        toggleSurface.toolTip = initialTip
        toggleSurface.addSubview(head)

        let card = AccountCardView(style: .normal)
        card.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(toggleSurface)

        NSLayoutConstraint.activate([
            toggleSurface.topAnchor.constraint(equalTo: card.topAnchor),
            toggleSurface.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            toggleSurface.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            toggleSurface.trailingAnchor.constraint(equalTo: card.trailingAnchor),

            head.topAnchor.constraint(equalTo: toggleSurface.topAnchor, constant: compactCardInnerVPad),
            head.bottomAnchor.constraint(equalTo: toggleSurface.bottomAnchor, constant: -compactCardInnerVPad),
            head.leadingAnchor.constraint(equalTo: toggleSurface.leadingAnchor, constant: cardInnerHPad),
            head.trailingAnchor.constraint(equalTo: toggleSurface.trailingAnchor, constant: -cardInnerHPad),
        ])

        return (card, { buckets, date in
            let newMax = buckets.map(\.usedPercent).max() ?? 0
            let newPctText = "\(Int(newMax.rounded()))%"
            if pctLbl.stringValue != newPctText { pctLbl.stringValue = newPctText }
            let newFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: newMax >= 70 ? .semibold : .medium)
            if pctLbl.font != newFont { pctLbl.font = newFont }
            let newColor = Self.percentColor(newMax)
            if pctLbl.textColor != newColor { pctLbl.textColor = newColor }
            let newTip = Self.compactCardTooltip(usage: usage, buckets: buckets, lang: cardLanguage, now: date)
            if toggleSurface.toolTip != newTip {
                toggleSurface.toolTip = newTip
                name.toolTip = newTip
                pctLbl.toolTip = newTip
            }
        })
    }

    private func makeProviderCard(_ usage: ProviderUsage, shown: [UsageBucket],
                                  multiCodex: Bool, multiGemini: Bool,
                                  collapsibleBackup: Bool = false, suggestion: String?, statusNote: String?, now: Date)
        -> (view: NSView, update: ([UsageBucket], Date) -> Void) {
        var bucketUpdates: [String: (UsageBucket, Date) -> Void] = [:]
        var sharedResetLabel: NSTextField?
        let cardLanguage = lang
        let brand = Theme.brand(for: usage.provider)
        let tile = ProviderTileView(brand: brand)

        let title = usage.rowTitle(multiCodex: multiCodex, multiGemini: multiGemini, lang: lang)
        let name = makeStyledProviderTitle(title)
        name.maximumNumberOfLines = 1
        name.cell?.truncatesLastVisibleLine = true
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        if let email = usage.accountEmail, !email.isEmpty {
            name.toolTip = email
        } else {
            name.toolTip = title
        }

        let head = NSStackView(views: [tile, name])
        head.orientation = .horizontal
        head.spacing = 5.5
        head.alignment = .centerY

        if usage.provider == .gemini {
            if !multiGemini, let plan = usage.plan {
                head.addArrangedSubview(makeBadge(
                    plan,
                    textColor: Theme.brandBadgeText(.gemini),
                    backgroundColor: Theme.brandBadgeBg(.gemini)
                ))
            }
            if usage.isActiveAccount && (multiGemini || Prefs.shared.isolateGeminiCliSwitch) {
                let badgeKey: String
                if store.geminiDiscovery.liveMismatch {
                    badgeKey = "gemini.mismatch.short"
                } else if Prefs.shared.isolateGeminiCliSwitch {
                    badgeKey = usage.isLiveAccount ? "gemini.cli.verified" : "gemini.cli.selected"
                } else {
                    badgeKey = "gemini.profile.active"
                }
                let badge = ActiveBadgeView(title: Loc.tr(badgeKey, lang))
                if store.geminiDiscovery.liveMismatch {
                    badge.toolTip = Loc.tr("gemini.cli.different", lang)
                } else if Prefs.shared.isolateGeminiCliSwitch && !usage.isLiveAccount {
                    badge.toolTip = Loc.tr("gemini.cli.unknown", lang)
                }
                head.addArrangedSubview(badge)
            }
            if (usage.isLiveAccount && !usage.isActiveAccount) || usage.geminiSource == .liveKeychain {
                let liveBadge = makeBadge(
                    Loc.tr("gemini.profile.liveBadge", lang),
                    textColor: Theme.errorText,
                    backgroundColor: Theme.errorBg
                )
                if store.geminiDiscovery.liveMismatch {
                    liveBadge.toolTip = Loc.tr("gemini.mismatch.tooltip", lang)
                }
                head.addArrangedSubview(liveBadge)
            }
        } else {
            if let plan = usage.plan {
                head.addArrangedSubview(makeBadge(
                    plan,
                    textColor: Theme.brandBadgeText(brand),
                    backgroundColor: Theme.brandBadgeBg(brand)
                ))
            }
            if shouldShowPlanAccessory(usage), let extra = usage.planAccessory, !extra.isEmpty {
                head.addArrangedSubview(makeBadge(extra))
            }
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        head.addArrangedSubview(spacer)

        let sharedReset = Self.sharedResetDate(for: shown)
        if let sharedReset {
            let resetStr = formatReset(sharedReset, lang: lang, glyph: false, now: now)
            let resetLbl = makeLabel(resetStr, size: 10.5, weight: .regular,
                                     color: Self.resetColor(sharedReset, now: now), mono: true)
            resetLbl.alignment = .right
            resetLbl.setContentHuggingPriority(.required, for: .horizontal)
            resetLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            let absStr = formatAbsoluteReset(sharedReset, lang: lang, now: now)
            if !absStr.isEmpty {
                resetLbl.toolTip = String(format: Loc.tr("tip.resetsAt", lang), absStr)
            }
            head.addArrangedSubview(resetLbl)
            sharedResetLabel = resetLbl
        }

        if collapsibleBackup {
            head.addArrangedSubview(makeChevronIndicator(symbolName: "chevron.down"))
        }

        if let btn = makeGeminiActionPillButton(for: usage, suggestion: suggestion) {
            head.addArrangedSubview(btn)
        }

        let headItem: NSView
        if collapsibleBackup {
            let slotID = usage.slotID
            let wrap = CompactToggleSurfaceView { [weak self] in
                self?.toggleCompactSlot(slotID)
            }
            wrap.translatesAutoresizingMaskIntoConstraints = false
            head.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(head)
            NSLayoutConstraint.activate([
                head.topAnchor.constraint(equalTo: wrap.topAnchor),
                head.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
                head.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
                head.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
            ])
            headItem = wrap
        } else {
            headItem = head
        }

        let col = NSStackView(views: [headItem])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 4
        col.setCustomSpacing(7, after: headItem)
        col.translatesAutoresizingMaskIntoConstraints = false
        headItem.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true

        if let statusNote {
            let errRow = makeErrorRow(statusNote)
            col.addArrangedSubview(errRow)
            errRow.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
            col.setCustomSpacing(5, after: errRow)
        }

        if shown.isEmpty {
            if usage.error == nil {
                for w in [64.0, 48.0] {
                    let sk = makeSkeletonRow(labelBarWidth: w)
                    col.addArrangedSubview(sk)
                    sk.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
                }
            }
        } else {
            for b in shown {
                let built = makeBarRow(b, provider: usage.provider, providerTitle: title,
                                       hideReset: sharedReset != nil, now: now)
                col.addArrangedSubview(built.view)
                built.view.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
                bucketUpdates[b.key] = built.update
            }
        }

        let cardStyle: AccountCardView.Style
        if usage.error != nil {
            cardStyle = .error
        } else if usage.provider == .gemini && multiGemini && usage.isActiveAccount {
            cardStyle = .active
        } else {
            cardStyle = .normal
        }

        let card = AccountCardView(style: cardStyle)
        card.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: card.topAnchor, constant: cardInnerVPad),
            col.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -cardInnerVPad),
            col.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: cardInnerHPad),
            col.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -cardInnerHPad),
        ])
        return (card, { buckets, date in
            for bucket in buckets { bucketUpdates[bucket.key]?(bucket, date) }
            if let label = sharedResetLabel, let reset = Self.sharedResetDate(for: buckets) {
                let value = formatReset(reset, lang: cardLanguage, glyph: false, now: date)
                if label.stringValue != value { label.stringValue = value }
                let color = Self.resetColor(reset, now: date)
                if label.textColor != color { label.textColor = color }
                let absolute = formatAbsoluteReset(reset, lang: cardLanguage, now: date)
                let tooltip = absolute.isEmpty ? nil : String(format: Loc.tr("tip.resetsAt", cardLanguage), absolute)
                if label.toolTip != tooltip { label.toolTip = tooltip }
            }
        })
    }

    private func makeStyledProviderTitle(_ title: String) -> NSTextField {
        let tf = NSTextField(labelWithString: "")
        tf.lineBreakMode = .byTruncatingTail
        let baseFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let sepFont = NSFont.systemFont(ofSize: 13, weight: .medium)
        let attr = NSMutableAttributedString(
            string: title,
            attributes: [.font: baseFont, .foregroundColor: Theme.textPrimary]
        )
        let sep = " · "
        var searchRange = title.startIndex..<title.endIndex
        while let r = title.range(of: sep, range: searchRange) {
            let nsRange = NSRange(r, in: title)
            attr.addAttributes([.font: sepFont, .foregroundColor: Theme.textTertiary], range: nsRange)
            searchRange = r.upperBound..<title.endIndex
        }
        tf.attributedStringValue = attr
        return tf
    }

    private func makeErrorRow(_ message: String) -> NSView {
        let iconView = NSImageView()
        let img = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        iconView.image = img?.withSymbolConfiguration(cfg) ?? img
        iconView.contentTintColor = Theme.errorText
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),
        ])

        let err = NSTextField(wrappingLabelWithString: message)
        err.font = .systemFont(ofSize: 10)
        err.textColor = Theme.errorText
        err.toolTip = message
        err.maximumNumberOfLines = 2
        err.lineBreakMode = .byTruncatingTail
        err.preferredMaxLayoutWidth = panelWidth - (cardOuterPad * 2) - (cardInnerHPad * 2) - 17
        err.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let h = NSStackView(views: [iconView, err])
        h.orientation = .horizontal
        h.spacing = 5
        h.alignment = .top
        return h
    }

    private func makeSkeletonRow(labelBarWidth: CGFloat) -> NSView {
        let labelHost = NSView()
        labelHost.translatesAutoresizingMaskIntoConstraints = false
        labelHost.widthAnchor.constraint(equalToConstant: barLabelWidth).isActive = true
        labelHost.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let labelPill = TintBoxView(backgroundColor: Theme.trackFill, cornerRadius: 3)
        labelPill.translatesAutoresizingMaskIntoConstraints = false
        labelHost.addSubview(labelPill)
        NSLayoutConstraint.activate([
            labelPill.leadingAnchor.constraint(equalTo: labelHost.leadingAnchor),
            labelPill.centerYAnchor.constraint(equalTo: labelHost.centerYAnchor),
            labelPill.widthAnchor.constraint(equalToConstant: labelBarWidth),
            labelPill.heightAnchor.constraint(equalToConstant: 7),
        ])

        let bar = BarView()
        bar.percent = 0
        bar.elapsedFraction = nil
        bar.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let pctHost = NSView()
        pctHost.translatesAutoresizingMaskIntoConstraints = false
        pctHost.widthAnchor.constraint(equalToConstant: barPercentWidth).isActive = true
        pctHost.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let pctPill = TintBoxView(backgroundColor: Theme.trackFill, cornerRadius: 3)
        pctPill.translatesAutoresizingMaskIntoConstraints = false
        pctHost.addSubview(pctPill)
        NSLayoutConstraint.activate([
            pctPill.trailingAnchor.constraint(equalTo: pctHost.trailingAnchor),
            pctPill.centerYAnchor.constraint(equalTo: pctHost.centerYAnchor),
            pctPill.widthAnchor.constraint(equalToConstant: 24),
            pctPill.heightAnchor.constraint(equalToConstant: 7),
        ])

        let resetSpacer = NSView()
        resetSpacer.translatesAutoresizingMaskIntoConstraints = false
        resetSpacer.widthAnchor.constraint(equalToConstant: barResetMinWidth).isActive = true
        resetSpacer.heightAnchor.constraint(equalToConstant: 16).isActive = true

        let h = NSStackView(views: [labelHost, bar, pctHost, resetSpacer])
        h.orientation = .horizontal
        h.spacing = 7
        h.setCustomSpacing(4, after: pctHost)
        h.alignment = .centerY
        h.distribution = .fill
        h.setAccessibilityLabel(Loc.tr("row.loading", lang))
        return h
    }

    /// Codex 的 planAccessory 受偏好「重置數量」控制；其他家若有 accessory 一律顯示。
    private func shouldShowPlanAccessory(_ usage: ProviderUsage) -> Bool {
        if usage.provider == .codex {
            return Prefs.shared.showCodexResetCredits
        }
        return true
    }

    private func makeBarRow(_ b: UsageBucket, provider: ProviderID, providerTitle: String,
                            hideReset: Bool, now: Date) -> (view: NSView, update: (UsageBucket, Date) -> Void) {
        let rowLanguage = lang
        let labelText = Loc.tr(b.label, lang)
        let tip = Self.barTooltip(label: labelText, bucket: b, lang: lang, now: now)

        let labelView: NSView
        if let modelBrand = Theme.modelIdentity(for: b, provider: provider) {
            let dot = ModelDotView(brand: modelBrand)
            let name = makeLabel(labelText, size: 11, color: Theme.textSecondary, truncates: true)
            name.toolTip = tip
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let group = NSStackView(views: [dot, name])
            group.orientation = .horizontal
            group.spacing = modelDotSpacing
            group.alignment = .centerY
            group.translatesAutoresizingMaskIntoConstraints = false
            group.widthAnchor.constraint(equalToConstant: barLabelWidth).isActive = true
            group.setContentCompressionResistancePriority(.required, for: .horizontal)
            group.toolTip = tip
            labelView = group
        } else {
            let name = makeLabel(labelText, size: 11, color: Theme.textSecondary, truncates: true)
            name.toolTip = tip
            name.widthAnchor.constraint(equalToConstant: barLabelWidth).isActive = true
            name.setContentCompressionResistancePriority(.required, for: .horizontal)
            labelView = name
        }

        let bar = BarView()
        bar.percent = b.usedPercent
        bar.elapsedFraction = b.elapsedFraction(now: now)
        bar.toolTip = tip
        bar.setAccessibilityLabel("\(providerTitle) \(labelText)")
        bar.setAccessibilityHelp(tip)
        bar.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let pctText = "\(Int(b.usedPercent.rounded()))%"
        let pctWeight: NSFont.Weight = b.usedPercent >= 70 ? .semibold : .medium
        let pct = makeLabel(pctText, size: 12, weight: pctWeight,
                            color: Self.percentColor(b.usedPercent), mono: true)
        pct.alignment = .right
        pct.toolTip = tip
        pct.widthAnchor.constraint(equalToConstant: barPercentWidth).isActive = true
        pct.setContentCompressionResistancePriority(.required, for: .horizontal)

        let resetStr = hideReset ? "" : formatReset(b.resetsAt, lang: lang, glyph: false, now: now)
        let reset = makeLabel(resetStr, size: 10.5, weight: .regular,
                              color: Self.resetColor(b.resetsAt, now: now), mono: true)
        reset.alignment = .right
        reset.toolTip = tip
        reset.widthAnchor.constraint(greaterThanOrEqualToConstant: barResetMinWidth).isActive = true
        reset.setContentHuggingPriority(.required, for: .horizontal)
        reset.setContentCompressionResistancePriority(.required, for: .horizontal)

        let h = NSStackView(views: [labelView, bar, pct, reset])
        h.orientation = .horizontal
        h.spacing = 7
        h.setCustomSpacing(4, after: pct)
        h.alignment = .centerY
        h.distribution = .fill
        h.heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true
        h.toolTip = tip
        PerfMetrics.count("barRowCreate")
        return (h, { bucket, date in
            let newTip = Self.barTooltip(label: labelText, bucket: bucket, lang: rowLanguage, now: date)
            bar.apply(percent: bucket.usedPercent, elapsed: bucket.elapsedFraction(now: date))
            let newPercent = "\(Int(bucket.usedPercent.rounded()))%"
            if pct.stringValue != newPercent { pct.stringValue = newPercent }
            let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: bucket.usedPercent >= 70 ? .semibold : .medium)
            if pct.font != font { pct.font = font }
            let color = Self.percentColor(bucket.usedPercent)
            if pct.textColor != color { pct.textColor = color }
            let newReset = hideReset ? "" : formatReset(bucket.resetsAt, lang: rowLanguage, glyph: false, now: date)
            if reset.stringValue != newReset { reset.stringValue = newReset }
            let resetColor = Self.resetColor(bucket.resetsAt, now: date)
            if reset.textColor != resetColor { reset.textColor = resetColor }
            if h.toolTip != newTip {
                h.toolTip = newTip
                labelView.toolTip = newTip
                if let group = labelView as? NSStackView {
                    for child in group.arrangedSubviews where child is NSTextField { child.toolTip = newTip }
                }
                bar.toolTip = newTip
                bar.setAccessibilityHelp(newTip)
                pct.toolTip = newTip
                reset.toolTip = newTip
            }
        })
    }

    private func makeLabel(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular,
                           color: NSColor = Theme.textPrimary, mono: Bool = false,
                           truncates: Bool = false) -> NSTextField {
        let tf = NSTextField(labelWithString: s)
        tf.font = mono ? .monospacedDigitSystemFont(ofSize: size, weight: weight)
                       : .systemFont(ofSize: size, weight: weight)
        tf.textColor = color
        if truncates {
            tf.lineBreakMode = .byTruncatingTail
        }
        return tf
    }

    private func statusInfo(now: Date, errorCount: Int) -> (text: String, isWarning: Bool) {
        if store.isRefreshing { return (Loc.tr("status.refreshing", lang), false) }
        let enabledCount = ProviderID.allCases.filter { Prefs.shared.isProviderEnabled($0) }.count
        if enabledCount == 0 { return (Loc.tr("status.noProviders", lang), false) }
        if errorCount > 0 {
            return (String(format: Loc.tr("status.errors", lang), errorCount), true)
        }
        guard let last = store.lastSuccessfulRefresh ?? store.lastRefresh else {
            return (Loc.tr("foot.never", lang), false)
        }
        let updated = String(format: Loc.tr("status.updated", lang), shortTime(last))
        let isStale: Bool = {
            guard let interval = Prefs.shared.pollInterval.seconds,
                  let lastOK = store.lastSuccessfulRefresh else { return false }
            return now.timeIntervalSince(lastOK) > 2 * interval
        }()
        if isStale {
            return (updated + " · " + Loc.tr("status.stale", lang), true)
        }
        if let next = store.nextRefresh {
            return (updated + " · " + String(format: Loc.tr("status.next", lang), shortTime(next)), false)
        }
        return (updated + " · " + Loc.tr("interval.manual", lang), false)
    }

    private func shortTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    private func makeBadge(_ s: String,
                           textColor: NSColor = Theme.textSecondary,
                           backgroundColor: NSColor = Theme.neutralBadgeBg) -> NSView {
        let box = TintBoxView(backgroundColor: backgroundColor, cornerRadius: 4.5)
        let tf = makeLabel(s, size: 10, weight: .medium, color: textColor)
        tf.setContentHuggingPriority(.required, for: .horizontal)
        tf.setContentCompressionResistancePriority(.required, for: .horizontal)
        tf.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(tf)
        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 5.5),
            tf.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -5.5),
            tf.topAnchor.constraint(equalTo: box.topAnchor, constant: 1.5),
            tf.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -1.5),
        ])
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.required, for: .horizontal)
        return box
    }

    private func makeSwitchErrorBanner(_ message: String) -> NSView {
        let box = TintBoxView(backgroundColor: Theme.errorBg, cornerRadius: 6)
        let tf = NSTextField(wrappingLabelWithString: message)
        tf.font = .systemFont(ofSize: 10)
        tf.textColor = Theme.errorText
        tf.toolTip = message
        tf.maximumNumberOfLines = 2
        tf.lineBreakMode = .byTruncatingTail
        tf.preferredMaxLayoutWidth = panelWidth - (cardOuterPad * 2) - 14
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tf.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(tf)
        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 7),
            tf.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -7),
            tf.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
            tf.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -4),
        ])
        return box
    }
}

// MARK: - Supporting Views

private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// 支援鍵盤快捷鍵（⌘R / ⌘, / ⌘Q / Esc）並自動鎖定外層 NSPopoverFrame 啟用態的面板根視圖。
final class PanelRootView: NSView {
    var onRefresh: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onQuit: (() -> Void)?
    var onEscape: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        enforceActiveSurface()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        enforceActiveSurface()
    }

    /// 向上尋找外層 NSPopoverFrame（NSVisualEffectView）並鎖定 state = .active，
    /// 避免在 .accessory app 短暫未啟用時退化為暗灰半透明材質。
    func enforceActiveSurface() {
        var cur: NSView? = superview
        while let v = cur {
            if let vev = v as? NSVisualEffectView {
                if vev.state != .active { vev.state = .active }
            }
            cur = v.superview
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let ch = event.charactersIgnoringModifiers?.lowercased() {
            switch ch {
            case "r": onRefresh?(); return true
            case ",": onOpenSettings?(); return true
            case "q": onQuit?(); return true
            default: break
            }
        }
        if flags.isEmpty && event.keyCode == 53 {
            onEscape?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 緊湊備用卡片／手動展開標題列點擊容器：攔截標題與留白點擊以切換展開／收合，
/// 但放行所有 `NSButton`（如 `[切換]` `PillButton`）維持獨立按鈕事件。
final class CompactToggleSurfaceView: NSView {
    private let onToggle: () -> Void

    init(onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard let hit else { return nil }
        var cur: NSView? = hit
        while let v = cur, v !== self {
            if v is NSButton { return hit }
            cur = v.superview
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        // 接收 mouseDown 以確保後續 mouseUp 送達此視圖
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onToggle()
        }
    }

    func performToggleForTest() {
        onToggle()
    }
}

/// 帳號微卡片容器（D5：低對比微區隔，使用中帳號帶極淡綠細邊與頂部柔和漸層）。
private final class AccountCardView: NSView {
    enum Style { case normal, active, error }

    private let style: Style
    private let activeGradient = CAGradientLayer()

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        if style == .active {
            activeGradient.locations = [0.0, 0.75]
            layer?.insertSublayer(activeGradient, at: 0)
        }
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateColors() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        if style == .active {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            activeGradient.frame = bounds
            let flipped = layer?.isGeometryFlipped == true
            activeGradient.startPoint = CGPoint(x: 0.5, y: flipped ? 0.0 : 1.0)
            activeGradient.endPoint = CGPoint(x: 0.5, y: flipped ? 1.0 : 0.0)
            CATransaction.commit()
        }
        updateColors()
    }

    private var lastColorKey: String?
    private func updateColors() {
        let key = effectiveAppearance.name.rawValue + (Theme.increaseContrast ? ":contrast" : ":normal")
        guard lastColorKey != key else { return }
        lastColorKey = key
        PerfMetrics.count("tilePaletteWrite")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill = Theme.cardFill.cgColor
            self.layer?.backgroundColor = fill
            switch self.style {
            case .normal:
                self.layer?.borderColor = Theme.cardBorder.cgColor
            case .active:
                self.layer?.borderColor = Theme.cardActiveBorder.cgColor
                self.activeGradient.colors = [Theme.cardActiveTopTint.cgColor, NSColor.clear.cgColor]
            case .error:
                self.layer?.borderColor = Theme.cardErrorBorder.cgColor
            }
        }
    }
}

/// Header 左側 25pt App 漸層圖塊（三色漸層＋白色儀表 SF Symbol）。
private final class AppTileView: NSView {
    private let grad = CAGradientLayer()
    private let iconView = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6.5
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5

        grad.locations = [0.0, 0.58, 1.0]
        layer?.addSublayer(grad)

        let img = NSImage(systemSymbolName: "gauge.with.dots.needle.50percent", accessibilityDescription: nil)
        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
        iconView.image = img?.withSymbolConfiguration(cfg) ?? img
        iconView.contentTintColor = .white
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.setAccessibilityElement(false)
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 25, height: 25) }
    override func isAccessibilityElement() -> Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateColors() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        grad.frame = bounds
        let flipped = layer?.isGeometryFlipped == true
        grad.startPoint = CGPoint(x: 0.0, y: flipped ? 0.0 : 1.0)
        grad.endPoint = CGPoint(x: 1.0, y: flipped ? 1.0 : 0.0)
        CATransaction.commit()
        updateColors()
    }

    private var lastColorKey: String?
    private func updateColors() {
        let key = effectiveAppearance.name.rawValue + (Theme.increaseContrast ? ":contrast" : ":normal")
        guard lastColorKey != key else { return }
        lastColorKey = key
        PerfMetrics.count("tilePaletteWrite")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let g = Theme.appTileGradient
            self.grad.colors = [g.start.cgColor, g.mid.cgColor, g.end.cgColor]
            self.layer?.borderColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.26).cgColor
        }
    }
}

/// 16×16pt Provider 品牌識別圖塊（純幾何向量符號，不含商標圖檔）。
private final class ProviderTileView: NSView {
    private let brand: BrandIdentity
    private let grad = CAGradientLayer()
    private let glyph = CAShapeLayer()

    init(brand: BrandIdentity) {
        self.brand = brand
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4.5
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.addSublayer(grad)

        glyph.isGeometryFlipped = true
        glyph.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        configureGlyphPath()
        layer?.addSublayer(glyph)

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 16, height: 16) }
    override func isAccessibilityElement() -> Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateColors() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        grad.frame = bounds
        let flipped = layer?.isGeometryFlipped == true
        grad.startPoint = CGPoint(x: 0.0, y: flipped ? 0.0 : 1.0)
        grad.endPoint = CGPoint(x: 1.0, y: flipped ? 1.0 : 0.0)
        glyph.frame = bounds
        CATransaction.commit()
        updateColors()
    }

    private func configureGlyphPath() {
        let p = CGMutablePath()
        switch brand {
        case .codex:
            // < > 程式碼括號
            p.move(to: CGPoint(x: 6.4, y: 4.8))
            p.addLine(to: CGPoint(x: 3.4, y: 8.0))
            p.addLine(to: CGPoint(x: 6.4, y: 11.2))
            p.move(to: CGPoint(x: 9.6, y: 4.8))
            p.addLine(to: CGPoint(x: 12.6, y: 8.0))
            p.addLine(to: CGPoint(x: 9.6, y: 11.2))
            glyph.fillColor = nil
            glyph.lineWidth = 1.6
            glyph.lineCap = .round
            glyph.lineJoin = .round
        case .gemini:
            // ✦ 四芒星
            p.move(to: CGPoint(x: 8.0, y: 2.5))
            p.addCurve(to: CGPoint(x: 13.5, y: 8.0),
                       control1: CGPoint(x: 8.3, y: 6.1),
                       control2: CGPoint(x: 9.9, y: 7.7))
            p.addCurve(to: CGPoint(x: 8.0, y: 13.5),
                       control1: CGPoint(x: 9.9, y: 8.3),
                       control2: CGPoint(x: 8.3, y: 9.9))
            p.addCurve(to: CGPoint(x: 2.5, y: 8.0),
                       control1: CGPoint(x: 7.7, y: 9.9),
                       control2: CGPoint(x: 6.1, y: 8.3))
            p.addCurve(to: CGPoint(x: 8.0, y: 2.5),
                       control1: CGPoint(x: 6.1, y: 7.7),
                       control2: CGPoint(x: 7.7, y: 6.1))
            p.closeSubpath()
            glyph.strokeColor = nil
        case .claude:
            // ✳ 六芒星芒
            let cx: CGFloat = 8.0, cy: CGFloat = 8.0, r: CGFloat = 4.3
            for deg in [0.0, 60.0, 120.0] {
                let rad = CGFloat(deg * .pi / 180.0)
                let dx = sin(rad) * r
                let dy = cos(rad) * r
                p.move(to: CGPoint(x: cx - dx, y: cy - dy))
                p.addLine(to: CGPoint(x: cx + dx, y: cy + dy))
            }
            glyph.fillColor = nil
            glyph.lineWidth = 1.5
            glyph.lineCap = .round
        case .grok:
            // ⚡ 閃電
            p.move(to: CGPoint(x: 9.2, y: 2.4))
            p.addLine(to: CGPoint(x: 4.3, y: 8.6))
            p.addLine(to: CGPoint(x: 7.8, y: 8.6))
            p.addLine(to: CGPoint(x: 6.8, y: 13.6))
            p.addLine(to: CGPoint(x: 11.7, y: 7.4))
            p.addLine(to: CGPoint(x: 8.2, y: 7.4))
            p.closeSubpath()
            glyph.strokeColor = nil
        }
        glyph.path = p
    }

    private var lastColorKey: String?
    private func updateColors() {
        let key = effectiveAppearance.name.rawValue + (Theme.increaseContrast ? ":contrast" : ":normal")
        guard lastColorKey != key else { return }
        lastColorKey = key
        PerfMetrics.count("tilePaletteWrite")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let g = Theme.brandTileGradient(self.brand)
            self.grad.colors = [g.start.cgColor, g.end.cgColor]
            let fg = Theme.brandTileGlyphColor(self.brand).cgColor
            switch self.brand {
            case .codex, .claude:
                self.glyph.strokeColor = fg
            case .gemini, .grok:
                self.glyph.fillColor = fg
            }
        }
    }
}

/// 5.5pt 模型識別圓點（僅用於 Gemini 多模型卡片內的模型區隔）。
private final class ModelDotView: NSView {
    private let brand: BrandIdentity
    private let grad = CAGradientLayer()

    init(brand: BrandIdentity) {
        self.brand = brand
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = modelDotDiameter / 2
        layer?.masksToBounds = true
        layer?.addSublayer(grad)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: modelDotDiameter, height: modelDotDiameter) }
    override func isAccessibilityElement() -> Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateColors() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        grad.frame = bounds
        let flipped = layer?.isGeometryFlipped == true
        grad.startPoint = CGPoint(x: 0.0, y: flipped ? 0.0 : 1.0)
        grad.endPoint = CGPoint(x: 1.0, y: flipped ? 1.0 : 0.0)
        CATransaction.commit()
        updateColors()
    }

    private var lastColorKey: String?
    private func updateColors() {
        let key = effectiveAppearance.name.rawValue + (Theme.increaseContrast ? ":contrast" : ":normal")
        guard lastColorKey != key else { return }
        lastColorKey = key
        PerfMetrics.count("tilePaletteWrite")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let g = Theme.brandDotGradient(self.brand)
            self.grad.colors = [g.start.cgColor, g.end.cgColor]
        }
    }
}

/// 「使用中」綠點狀態徽章（5pt 實心綠點 ＋ 綠字 ＋ 14% 淡綠底）。
private final class ActiveBadgeView: NSView {
    private let bg = TintBoxView(backgroundColor: Theme.activeBadgeBg, cornerRadius: 4.5)

    init(title: String) {
        super.init(frame: .zero)
        bg.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bg)

        let dot = TintBoxView(backgroundColor: Theme.activeGreen, cornerRadius: 2.5)
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 5),
            dot.heightAnchor.constraint(equalToConstant: 5),
        ])

        let tf = NSTextField(labelWithString: title)
        tf.font = .systemFont(ofSize: 10, weight: .medium)
        tf.textColor = Theme.activeGreen
        tf.setContentHuggingPriority(.required, for: .horizontal)
        tf.setContentCompressionResistancePriority(.required, for: .horizontal)

        let h = NSStackView(views: [dot, tf])
        h.orientation = .horizontal
        h.spacing = 4
        h.alignment = .centerY
        h.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(h)

        NSLayoutConstraint.activate([
            bg.topAnchor.constraint(equalTo: topAnchor),
            bg.leadingAnchor.constraint(equalTo: leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: trailingAnchor),
            bg.bottomAnchor.constraint(equalTo: bottomAnchor),

            h.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 5.5),
            h.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -5.5),
            h.topAnchor.constraint(equalTo: bg.topAnchor, constant: 1.5),
            h.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -1.5),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// 支援明暗外觀動態切換的 1px 分隔線。
private final class HairlineView: NSView {
    private let lineColor: NSColor

    init(color: NSColor) {
        self.lineColor = color
        super.init(frame: .zero)
        wantsLayer = true
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateColors() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.lineColor.cgColor
        }
    }
}

/// 支援明暗外觀動態切換的圓角色塊背景。
private final class TintBoxView: NSView {
    private let bgColor: NSColor

    init(backgroundColor: NSColor, cornerRadius: CGFloat) {
        self.bgColor = backgroundColor
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateColors() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.bgColor.cgColor
        }
    }
}

/// 可點擊、帶 hover 高亮的圓角橫幅背景（用於注意橫幅點擊捲動到對應來源）。
private final class InteractiveTintBoxView: NSView {
    private let normalColor: NSColor
    private let hoverColor: NSColor
    private let onClick: () -> Void
    private var hovering = false

    init(normalColor: NSColor, hoverColor: NSColor, cornerRadius: CGFloat, onClick: @escaping () -> Void) {
        self.normalColor = normalColor
        self.hoverColor = hoverColor
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateColors() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = (self.hovering ? self.hoverColor : self.normalColor).cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateColors()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateColors()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) { onClick() }
    }
}

/// Header 右上角錯誤徽章（僅在 activeErrorCount > 0 時顯示）。
private final class ErrorBadgeView: NSView {
    private let bg = TintBoxView(backgroundColor: Theme.errorBg, cornerRadius: 4.5)
    private let countLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bg.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bg)

        let iconView = NSImageView()
        let img = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .medium)
        iconView.image = img?.withSymbolConfiguration(cfg) ?? img
        iconView.contentTintColor = Theme.errorText

        countLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        countLabel.textColor = Theme.errorText

        let h = NSStackView(views: [iconView, countLabel])
        h.orientation = .horizontal
        h.spacing = 3
        h.alignment = .centerY
        h.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(h)

        NSLayoutConstraint.activate([
            bg.topAnchor.constraint(equalTo: topAnchor),
            bg.leadingAnchor.constraint(equalTo: leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: trailingAnchor),
            bg.bottomAnchor.constraint(equalTo: bottomAnchor),

            h.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 5),
            h.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -5),
            h.topAnchor.constraint(equalTo: bg.topAnchor, constant: 2),
            h.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -2),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(count: Int, tooltip: String) {
        countLabel.stringValue = "\(count)"
        toolTip = tooltip
    }
}

/// 帶 hover 視覺回饋的無框圖示按鈕（Header 重新整理用）。
private final class IconHoverButton: NSButton {
    private var hovering = false

    init(symbolName: String) {
        super.init(frame: .zero)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        self.image = img?.withSymbolConfiguration(cfg) ?? img
        self.isBordered = false
        self.imagePosition = .imageOnly
        self.wantsLayer = true
        self.layer?.cornerRadius = 6
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        updateStyle()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 24, height: 24) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }

    private func updateStyle() {
        contentTintColor = hovering ? Theme.textPrimary : Theme.textSecondary
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.hovering
                ? Theme.hoverFill.cgColor
                : NSColor.clear.cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateStyle()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateStyle()
    }
}

/// 輕量描邊膠囊動作按鈕（用於 Antigravity 一鍵切換 / 同步）。
private final class PillButton: NSButton {
    private let normalBg: NSColor
    private let hoverBg: NSColor
    private let borderColor: NSColor?
    private var hovering = false

    init(title: String, textColor: NSColor, normalBg: NSColor, hoverBg: NSColor,
         borderColor: NSColor?, target: AnyObject?, action: Selector?) {
        self.normalBg = normalBg
        self.hoverBg = hoverBg
        self.borderColor = borderColor
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        self.isBordered = false
        self.alignment = .center
        self.wantsLayer = true
        self.font = .systemFont(ofSize: 10, weight: .medium)
        self.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                .foregroundColor: textColor,
            ]
        )
        self.layer?.cornerRadius = 5.5
        self.layer?.cornerCurve = .continuous
        self.layer?.borderWidth = borderColor == nil ? 0 : 1
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 14, height: max(ceil(base.height) + 4, 18))
    }

    override var isEnabled: Bool {
        didSet { alphaValue = isEnabled ? 1.0 : 0.55 }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = (self.hovering ? self.hoverBg : self.normalBg).cgColor
            self.layer?.borderColor = self.borderColor?.cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        hovering = true
        updateColors()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateColors()
    }
}

/// 用量進度條（CAGradientLayer 語意漸層、≥90% 柔和光暈、2pt 時間節奏刻度與 VoiceOver 支援）。
final class BarView: NSView {
    private let criticalGlowLayer = CALayer()
    private let track = CALayer()
    private let fillGradient = CAGradientLayer()
    private let paceTick = CALayer()

    private var storedPercent: Double = 0
    private var storedElapsed: Double?
    private struct GeometryKey: Equatable {
        let bounds: CGRect
        let fill: CGFloat
        let tick: CGFloat?
    }
    private struct PaletteKey: Equatable {
        let appearance: NSAppearance.Name
        let contrast: Bool
        let severity: UsageSeverity
        let overPace: Bool?
    }
    private var geometryKey: GeometryKey?
    private var paletteKey: PaletteKey?
    var percent: Double {
        get { storedPercent }
        set { apply(percent: newValue, elapsed: storedElapsed) }
    }
    var elapsedFraction: Double? {
        get { storedElapsed }
        set { apply(percent: storedPercent, elapsed: newValue) }
    }
    func apply(percent: Double, elapsed: Double?) {
        guard storedPercent != percent || storedElapsed != elapsed else {
            updateLayerColors()
            return
        }
        storedPercent = percent
        storedElapsed = elapsed
        updateGeometry()
        updateLayerColors()
    }

    private static let barHeight: CGFloat = 6
    private static let tickWidth: CGFloat = 2.0
    private static let tickExtraHeight: CGFloat = 4 // barHeight + 4 = 10pt

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        criticalGlowLayer.cornerRadius = Self.barHeight / 2
        criticalGlowLayer.masksToBounds = false
        criticalGlowLayer.shadowOffset = .zero
        criticalGlowLayer.shadowRadius = 3.5
        criticalGlowLayer.shadowOpacity = 1.0
        criticalGlowLayer.isHidden = true

        track.cornerRadius = Self.barHeight / 2
        track.masksToBounds = true

        fillGradient.cornerRadius = Self.barHeight / 2
        fillGradient.startPoint = CGPoint(x: 0, y: 0.5)
        fillGradient.endPoint = CGPoint(x: 1, y: 0.5)

        paceTick.cornerRadius = Self.tickWidth / 2

        track.addSublayer(fillGradient)
        layer?.addSublayer(criticalGlowLayer)
        layer?.addSublayer(track)
        layer?.addSublayer(paceTick)
        PerfMetrics.count("barCreate")
        updateLayerColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.barHeight + Self.tickExtraHeight)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        updateLayerColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColors()
    }

    private func updateLayerColors() {
        let severity = Theme.severity(for: percent)
        let key = PaletteKey(appearance: effectiveAppearance.name, contrast: Theme.increaseContrast,
            severity: severity, overPace: elapsedFraction.map { percent / 100 > $0 })
        guard paletteKey != key else { return }
        paletteKey = key
        PerfMetrics.count("barPaletteWrite")
        let grad = Theme.barGradient(for: percent)
        let isCritical = (severity == .critical && percent > 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.track.backgroundColor = Theme.trackFill.cgColor
            self.fillGradient.colors = [grad.start.cgColor, grad.end.cgColor]

            self.criticalGlowLayer.isHidden = !isCritical
            if isCritical {
                self.criticalGlowLayer.backgroundColor = grad.end.cgColor
                self.criticalGlowLayer.shadowColor = Theme.criticalGlow.cgColor
            }

            if let elapsed = self.elapsedFraction {
                let overPace = (self.percent / 100.0) > elapsed
                self.paceTick.backgroundColor = (overPace ? Theme.paceTickOver : Theme.paceTickNormal).cgColor
            }
        }
    }

    override func layout() {
        super.layout()
        updateGeometry()
        updateLayerColors()
    }

    private func updateGeometry() {
        let barY = floor((bounds.height - Self.barHeight) / 2)
        let ratio = CGFloat(min(max(percent, 0) / 100.0, 1.0))
        let rawFill = bounds.width * ratio
        let fillW: CGFloat = percent > 0 ? min(bounds.width, max(rawFill, Self.barHeight)) : 0
        let tick = elapsedFraction.map { max(0, bounds.width - Self.tickWidth) * CGFloat(min(max($0, 0), 1)) }
        let key = GeometryKey(bounds: bounds, fill: fillW, tick: tick)
        guard geometryKey != key else { return }
        geometryKey = key
        PerfMetrics.count("barGeometryWrite")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let trackFrame = NSRect(x: 0, y: barY, width: bounds.width, height: Self.barHeight)
        if track.frame != trackFrame { track.frame = trackFrame }
        let fillFrame = NSRect(x: 0, y: 0, width: fillW, height: Self.barHeight)
        if fillGradient.frame != fillFrame { fillGradient.frame = fillFrame }
        let glowFrame = NSRect(x: 0, y: barY, width: fillW, height: Self.barHeight)
        if criticalGlowLayer.frame != glowFrame { criticalGlowLayer.frame = glowFrame }
        if fillGradient.isHidden != (fillW <= 0) { fillGradient.isHidden = fillW <= 0 }
        if let tick {
            let frame = NSRect(x: tick, y: 0, width: Self.tickWidth, height: bounds.height)
            if paceTick.frame != frame { paceTick.frame = frame }
            if paceTick.isHidden { paceTick.isHidden = false }
        } else if !paceTick.isHidden { paceTick.isHidden = true }
    }

    // MARK: - Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .levelIndicator }
    override func accessibilityValue() -> Any? { "\(Int(percent.rounded()))%" }
}

/// 精簡底部動作按鈕（次要文字 + 三級灰快捷鍵提示，hover 轉主色＋柔和圓角底）。
private final class FooterActionButton: NSView {
    private let titleLabel: NSTextField
    private let shortcutLabel: NSTextField
    private let onClick: () -> Void
    private var hovering = false

    init(title: String, shortcut: String, onClick: @escaping () -> Void) {
        self.titleLabel = NSTextField(labelWithString: title)
        self.shortcutLabel = NSTextField(labelWithString: shortcut)
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6

        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.textColor = Theme.textSecondary
        shortcutLabel.font = .systemFont(ofSize: 10.5)
        shortcutLabel.textColor = Theme.textTertiary

        let h = NSStackView(views: [titleLabel, shortcutLabel])
        h.orientation = .horizontal
        h.spacing = 5
        h.alignment = .firstBaseline
        h.translatesAutoresizingMaskIntoConstraints = false
        addSubview(h)

        NSLayoutConstraint.activate([
            h.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            h.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            h.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            h.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        updateStyle()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }

    func configure(title: String) {
        if titleLabel.stringValue != title { titleLabel.stringValue = title }
        updateStyle()
    }

    private func updateStyle() {
        titleLabel.textColor = hovering ? Theme.textPrimary : Theme.textSecondary
        shortcutLabel.textColor = hovering ? Theme.textSecondary : Theme.textTertiary
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.hovering
                ? Theme.hoverFill.cgColor
                : NSColor.clear.cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateStyle()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateStyle()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) { onClick() }
    }
}
