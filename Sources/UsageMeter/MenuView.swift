import AppKit
import Combine

let panelWidth: CGFloat = 300
private let listMaxHeight: CGFloat = 460
/// Header 上下留白：用外層 constraint 常數（不要用 NSStackView.cross-axis edgeInsets——
/// 實測它會被取成 min(top, bottom) 兩邊通用，非對稱設定直接失效）。
private let headerTopPad: CGFloat = 16
private let headerBottomPad: CGFloat = 10

/// 用量列左側標籤欄寬。0.2.8 起 Gemini 標籤變長
///（`Claude/GPT · 5 小時` 11pt 約 106pt），74 會截成 `...`，故放到 110。
let barLabelWidth: CGFloat = 110

/// 點選單列 icon 後彈出的面板(取代 SwiftUI MenuView)。
/// 布局以 v0.2 為準;只多做「取消細項時高度能縮」與 self-test probe。
@MainActor
final class PanelViewController: NSViewController {
    private let store: UsageStore
    private let openSettings: () -> Void
    private var cancellables = Set<AnyCancellable>()

    private let titleLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let refreshButton = NSButton()
    private let spinner = NSProgressIndicator()
    private let headerStack = NSStackView()
    private let providerStack = NSStackView()
    private let scrollView = NSScrollView()
    private var scrollHeight: NSLayoutConstraint!
    private let footerStack = NSStackView()
    var contentSizeDidChange: ((NSSize) -> Void)?
    /// 測試用：強制模擬本機是否有裝 `aisw`，確保切換按鈕布局在無 `aisw` 環境也能回歸測試。
    var aiswInstalledOverrideForTest: Bool? = nil

    private var lang: AppLanguage { Prefs.shared.language }
    private var isAiswAvailable: Bool { aiswInstalledOverrideForTest ?? GeminiProvider.isAiswInstalled() }

    init(store: UsageStore, openSettings: @escaping () -> Void) {
        self.store = store
        self.openSettings = openSettings
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        root.widthAnchor.constraint(equalToConstant: panelWidth).isActive = true

        // ── Header:標題 + 時間 + 右上角重新整理 ──
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        statusLabel.font = .systemFont(ofSize: 10)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        timeLabel.font = .systemFont(ofSize: 10)
        timeLabel.textColor = .secondaryLabelColor

        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        refreshButton.isBordered = false
        refreshButton.imagePosition = .imageOnly
        refreshButton.contentTintColor = .labelColor
        refreshButton.target = self
        refreshButton.action = #selector(refreshTapped)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        let titleCol = NSStackView(views: [titleLabel, statusLabel])
        titleCol.orientation = .vertical
        titleCol.spacing = 2
        titleCol.alignment = .leading
        titleCol.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerStack.orientation = .horizontal
        headerStack.spacing = 6
        headerStack.alignment = .centerY
        headerStack.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        for v in [titleCol as NSView, headerSpacer, timeLabel, refreshButton, spinner] {
            headerStack.addArrangedSubview(v)
        }

        // ── 用量清單(可捲動)──
        providerStack.orientation = .vertical
        providerStack.alignment = .leading
        providerStack.spacing = 10
        providerStack.translatesAutoresizingMaskIntoConstraints = false

        let doc = NSView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(providerStack)
        NSLayoutConstraint.activate([
            providerStack.topAnchor.constraint(equalTo: doc.topAnchor),
            providerStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 12),
            providerStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -12),
            providerStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.documentView = doc
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        doc.widthAnchor.constraint(equalTo: scrollView.widthAnchor).isActive = true
        scrollHeight = scrollView.heightAnchor.constraint(equalToConstant: 60)
        scrollHeight.isActive = true

        // ── 分隔線 + 動作列 ──
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false

        footerStack.orientation = .vertical
        footerStack.alignment = .leading
        footerStack.spacing = 2
        footerStack.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 8, right: 6)
        footerStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerStack)
        root.addSubview(scrollView)
        root.addSubview(sep)
        root.addSubview(footerStack)
        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: headerTopPad),
            headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: headerBottomPad),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            sep.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 8),
            sep.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            sep.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            footerStack.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 8),
            footerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerStack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let refresh: () -> Void = { [weak self] in Task { @MainActor in self?.rebuild() } }
        store.$results.sink { _ in refresh() }.store(in: &cancellables)
        store.$isRefreshing.sink { _ in refresh() }.store(in: &cancellables)
        store.$lastRefresh.sink { _ in refresh() }.store(in: &cancellables)
        store.$lastSuccessfulRefresh.sink { _ in refresh() }.store(in: &cancellables)
        store.$switchingGeminiProfile.sink { _ in refresh() }.store(in: &cancellables)
        store.$geminiSwitchError.sink { _ in refresh() }.store(in: &cancellables)
        store.$geminiDiscovery.sink { _ in refresh() }.store(in: &cancellables)
        Prefs.shared.objectWillChange.sink { _ in refresh() }.store(in: &cancellables)
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        rebuild()
    }

    @objc private func refreshTapped() { Task { await store.refreshAll() } }

    @objc private func switchGeminiTapped(_ sender: NSButton) {
        guard let profile = sender.identifier?.rawValue, !profile.isEmpty else { return }
        Task { await store.switchGeminiProfile(profile) }
    }

    /// Self-test probe。不改布局,只量測。
    func probeLayoutForTest() -> PanelLayoutProbe {
        _ = view
        rebuild()
        view.layoutSubtreeIfNeeded()
        let refreshFrame = refreshButton.convert(refreshButton.bounds, to: view)
        let headerFrame = headerStack.convert(headerStack.bounds, to: view)
        let statusFrame = statusLabel.convert(statusLabel.bounds, to: view)
        let titleFrame = titleLabel.convert(titleLabel.bounds, to: view)
        var rightmost: CGFloat = 0
        func walk(_ v: NSView) {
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
            panelWidth: panelWidth
        )
    }

    private func rebuild() {
        guard isViewLoaded else { return }
        titleLabel.stringValue = Loc.tr("app.title", lang)
        refreshButton.toolTip = Loc.tr("btn.refresh", lang)
        statusLabel.stringValue = statusText()
        statusLabel.toolTip = statusLabel.stringValue

        if let d = store.lastRefresh {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            timeLabel.stringValue = f.string(from: d)
        } else {
            timeLabel.stringValue = ""
        }
        if store.activeErrorCount > 0 {
            timeLabel.stringValue = "\(store.activeErrorCount)!"
            timeLabel.textColor = .systemOrange
        } else {
            timeLabel.textColor = .secondaryLabelColor
        }
        if store.isRefreshing {
            refreshButton.isHidden = true; spinner.isHidden = false; spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil); spinner.isHidden = true; refreshButton.isHidden = false
        }

        // 重建各家用量列
        for v in providerStack.arrangedSubviews { providerStack.removeArrangedSubview(v); v.removeFromSuperview() }
        var rowCount = 0
        var showedGeminiSwitchError = false
        let multiCodex = store.visibleCodexCount > 1
        let multiGemini = store.visibleGeminiCount > 1
        for usage in store.orderedUsages() where Prefs.shared.isProviderEnabled(usage.provider) {
            if usage.provider == .codex, !usage.accountKey.isEmpty,
               !Prefs.shared.isCodexAccountEnabled(usage.accountKey) {
                continue
            }
            if usage.provider == .gemini, !usage.accountKey.isEmpty,
               !Prefs.shared.isGeminiAccountEnabled(usage.accountKey) {
                continue
            }
            let shown = usage.buckets.filter { Prefs.shared.isOn(usage.slotID, $0.key, buckets: usage.buckets) }
            // 全取消勾選且無錯誤就整家隱藏
            if shown.isEmpty && usage.error == nil && !usage.buckets.isEmpty { continue }
            if usage.provider == .gemini, !showedGeminiSwitchError,
               let switchErr = store.geminiSwitchError, !switchErr.isEmpty {
                let banner = makeSwitchErrorBanner(switchErr)
                providerStack.addArrangedSubview(banner)
                banner.widthAnchor.constraint(equalTo: providerStack.widthAnchor).isActive = true
                showedGeminiSwitchError = true
            }
            let row = makeProviderRow(usage, shown: shown, multiCodex: multiCodex, multiGemini: multiGemini)
            providerStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: providerStack.widthAnchor).isActive = true
            rowCount += 1
        }
        if rowCount == 0 {
            let empty = makeLabel(Loc.tr("row.noProviders", lang), size: 11, color: .secondaryLabelColor)
            providerStack.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: providerStack.widthAnchor).isActive = true
        }

        // 重建動作列
        for v in footerStack.arrangedSubviews { footerStack.removeArrangedSubview(v); v.removeFromSuperview() }
        let prefsRow = MenuRowView(title: Loc.tr("btn.prefs", lang)) { [weak self] in self?.openSettings() }
        let quitRow = MenuRowView(title: Loc.tr("btn.quit", lang)) { NSApp.terminate(nil) }
        for r in [prefsRow, quitRow] {
            footerStack.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: footerStack.widthAnchor).isActive = true
        }

        updateContentSize()
    }

    private func updateContentSize() {
        // 絕不 setFrameSize 到異常高度 — 那會讓 popover 只顯示一截並裁掉 header。
        //
        // 高度用各段加總,不用 view.fittingSize(它會被上一輪 frame 污染)。
        // scroll 先收成 1 再量 stack,避免取消細項後仍被撐高。
        scrollHeight.constant = 1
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
        }
        scrollHeight.constant = min(max(stackH, 1), listMaxHeight)
        view.layoutSubtreeIfNeeded()

        // fitting 只量內容高（header 內層 insets 已歸零避開 NSStackView min() 怪癖），
        // 上下留白由 headerTopPad / headerBottomPad 外層 constraint 提供，這裡要加回去。
        let headerH = max(headerStack.fittingSize.height, 30) + headerTopPad + headerBottomPad
        let footerH = max(footerStack.fittingSize.height, 54)
        let chrome: CGFloat = 8 + 1 + 8   // gaps around separator
        let totalH = ceil(headerH + scrollHeight.constant + chrome + footerH)
        let size = NSSize(width: panelWidth, height: max(totalH, 100))
        preferredContentSize = size
        contentSizeDidChange?(size)
    }

    // MARK: - Row builders

    private func makeProviderRow(_ usage: ProviderUsage, shown: [UsageBucket], multiCodex: Bool, multiGemini: Bool) -> NSView {
        let title = usage.rowTitle(multiCodex: multiCodex, multiGemini: multiGemini, lang: lang)
        let name = makeLabel(title, size: 13, weight: .semibold)
        name.maximumNumberOfLines = 1
        name.cell?.truncatesLastVisibleLine = true
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        if let email = usage.accountEmail, !email.isEmpty {
            name.toolTip = email
        } else {
            name.toolTip = title
        }

        let head = NSStackView(views: [name])
        head.orientation = .horizontal
        head.spacing = 5
        head.alignment = .centerY

        if usage.provider == .gemini {
            if !multiGemini, let plan = usage.plan {
                head.addArrangedSubview(makeBadge(plan))
            }
            if multiGemini && usage.isActiveAccount {
                head.addArrangedSubview(makeBadge(
                    Loc.tr("gemini.profile.active", lang),
                    textColor: .systemGreen,
                    backgroundColor: NSColor.systemGreen.withAlphaComponent(0.16)
                ))
            }
            if (usage.isLiveAccount && !usage.isActiveAccount) || usage.geminiSource == .liveKeychain {
                let liveBadge = makeBadge(
                    Loc.tr("gemini.profile.liveBadge", lang),
                    textColor: .systemOrange,
                    backgroundColor: NSColor.systemOrange.withAlphaComponent(0.16)
                )
                if store.geminiDiscovery.liveMismatch {
                    liveBadge.toolTip = Loc.tr("gemini.mismatch.tooltip", lang)
                }
                head.addArrangedSubview(liveBadge)
            }
        } else {
            if let plan = usage.plan { head.addArrangedSubview(makeBadge(plan)) }
            if shouldShowPlanAccessory(usage), let extra = usage.planAccessory, !extra.isEmpty {
                head.addArrangedSubview(makeBadge(extra))
            }
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        head.addArrangedSubview(spacer)

        if usage.provider == .gemini,
           isAiswAvailable,
           let profile = usage.aiswProfileName, !profile.isEmpty {
            let showSync = usage.isActiveAccount && store.geminiDiscovery.liveMismatch
            let showSwitch = !usage.isActiveAccount
            if showSwitch || showSync {
                let isThisSwitching = (store.switchingGeminiProfile == profile)
                let btnTitle: String
                let tint: NSColor
                if isThisSwitching {
                    btnTitle = Loc.tr("gemini.action.switching", lang)
                    tint = .secondaryLabelColor
                } else if showSync {
                    btnTitle = Loc.tr("gemini.action.sync", lang)
                    tint = .systemOrange
                } else {
                    btnTitle = Loc.tr("gemini.action.switch", lang)
                    tint = .controlAccentColor
                }
                let btn = PillButton(title: btnTitle, tint: tint, target: self, action: #selector(switchGeminiTapped))
                btn.identifier = NSUserInterfaceItemIdentifier(profile)
                btn.isEnabled = (store.switchingGeminiProfile == nil)
                if showSync {
                    btn.toolTip = Loc.tr("gemini.mismatch.tooltip", lang)
                }
                head.addArrangedSubview(btn)
            }
        }

        let col = NSStackView(views: [head])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 6
        head.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        if let e = usage.error {
            let err = makeLabel(e, size: 10, color: .systemOrange)
            err.toolTip = e
            err.maximumNumberOfLines = 2
            err.lineBreakMode = .byWordWrapping
            col.addArrangedSubview(err)
            err.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        }

        if shown.isEmpty {
            if usage.error == nil {
                col.addArrangedSubview(makeLabel(Loc.tr("row.loading", lang), size: 11, color: .secondaryLabelColor))
            }
        } else {
            for b in shown {
                let row = makeBarRow(b)
                col.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
            }
        }
        return col
    }

    /// Codex 的 planAccessory 受偏好「重置數量」控制；其他家若有 accessory 一律顯示。
    private func shouldShowPlanAccessory(_ usage: ProviderUsage) -> Bool {
        if usage.provider == .codex {
            return Prefs.shared.showCodexResetCredits
        }
        return true
    }

    private func makeBarRow(_ b: UsageBucket) -> NSView {
        let labelText = Loc.tr(b.label, lang)
        let name = makeLabel(labelText, size: 11)
        name.toolTip = labelText
        name.widthAnchor.constraint(equalToConstant: barLabelWidth).isActive = true
        name.setContentCompressionResistancePriority(.required, for: .horizontal)

        let bar = BarView()
        bar.percent = b.usedPercent
        bar.fillColor = Self.barColor(b.usedPercent)
        bar.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let pct = makeLabel("\(Int(b.usedPercent.rounded()))%", size: 11, mono: true)
        pct.alignment = .right
        pct.widthAnchor.constraint(equalToConstant: 36).isActive = true

        let reset = makeLabel(formatReset(b.resetsAt, lang: lang), size: 10, color: .secondaryLabelColor)
        reset.alignment = .right
        reset.widthAnchor.constraint(equalToConstant: 52).isActive = true

        let h = NSStackView(views: [name, bar, pct, reset])
        h.orientation = .horizontal
        h.spacing = 8
        h.alignment = .centerY
        h.distribution = .fill
        return h
    }

    private func makeLabel(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular,
                           color: NSColor = .labelColor, mono: Bool = false) -> NSTextField {
        let tf = NSTextField(labelWithString: s)
        tf.font = mono ? .monospacedDigitSystemFont(ofSize: size, weight: weight)
                       : .systemFont(ofSize: size, weight: weight)
        tf.textColor = color
        tf.lineBreakMode = .byTruncatingTail
        return tf
    }

    private func statusText() -> String {
        if store.isRefreshing { return Loc.tr("status.refreshing", lang) }
        let enabledCount = ProviderID.allCases.filter { Prefs.shared.isProviderEnabled($0) }.count
        if enabledCount == 0 { return Loc.tr("status.noProviders", lang) }
        if store.activeErrorCount > 0 {
            return String(format: Loc.tr("status.errors", lang), store.activeErrorCount)
        }
        guard let last = store.lastSuccessfulRefresh ?? store.lastRefresh else {
            return Loc.tr("foot.never", lang)
        }
        let updated = String(format: Loc.tr("status.updated", lang), shortTime(last))
        if let next = store.nextRefresh {
            return updated + " · " + String(format: Loc.tr("status.next", lang), shortTime(next))
        }
        return updated + " · " + Loc.tr("interval.manual", lang)
    }

    private func shortTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    private func makeBadge(_ s: String,
                           textColor: NSColor = .secondaryLabelColor,
                           backgroundColor: NSColor = NSColor.gray.withAlphaComponent(0.15)) -> NSView {
        let box = TintBoxView(backgroundColor: backgroundColor, cornerRadius: 4)
        let tf = makeLabel(s, size: 10, weight: textColor == .secondaryLabelColor ? .regular : .medium, color: textColor)
        tf.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(tf)
        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 5),
            tf.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -5),
            tf.topAnchor.constraint(equalTo: box.topAnchor, constant: 1),
            tf.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -1),
        ])
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.required, for: .horizontal)
        return box
    }

    private func makeSwitchErrorBanner(_ message: String) -> NSView {
        let box = TintBoxView(backgroundColor: NSColor.systemOrange.withAlphaComponent(0.14), cornerRadius: 5)
        let tf = makeLabel(message, size: 10, color: .systemOrange)
        tf.toolTip = message
        tf.maximumNumberOfLines = 2
        tf.lineBreakMode = .byWordWrapping
        tf.preferredMaxLayoutWidth = panelWidth - 24 - 14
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

    static func barColor(_ p: Double) -> NSColor {
        if p >= 90 { return .systemRed }
        if p >= 70 { return .systemOrange }
        return .systemGreen
    }
}

/// 支援明暗外觀切換的圓角色塊背景。
private final class TintBoxView: NSView {
    private let bgColor: NSColor

    init(backgroundColor: NSColor, cornerRadius: CGFloat) {
        self.bgColor = backgroundColor
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.backgroundColor = backgroundColor.cgColor
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = bgColor.cgColor
    }
}

/// 緊湊的膠囊動作按鈕（用於 Antigravity 一鍵切換 / 同步）。
private final class PillButton: NSButton {
    private let normalBg: NSColor
    private let hoverBg: NSColor
    private var hovering = false

    init(title: String, tint: NSColor, target: AnyObject?, action: Selector?) {
        self.normalBg = tint.withAlphaComponent(0.14)
        self.hoverBg = tint.withAlphaComponent(0.24)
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
                .foregroundColor: tint,
            ]
        )
        self.layer?.cornerRadius = 4
        self.layer?.backgroundColor = normalBg.cgColor
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 12, height: max(ceil(base.height) + 4, 18))
    }

    override var isEnabled: Bool {
        didSet { alphaValue = isEnabled ? 1.0 : 0.55 }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = (hovering ? hoverBg : normalBg).cgColor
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
        layer?.backgroundColor = hoverBg.cgColor
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        layer?.backgroundColor = normalBg.cgColor
    }
}

/// 用量進度條(layer 繪製,輕量)。
final class BarView: NSView {
    private let track = CALayer()
    private let fill = CALayer()
    var percent: Double = 0 { didSet { needsLayout = true } }
    var fillColor: NSColor = .systemGreen { didSet { fill.backgroundColor = fillColor.cgColor } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        track.backgroundColor = NSColor.gray.withAlphaComponent(0.22).cgColor
        track.cornerRadius = 4
        fill.cornerRadius = 4
        fill.backgroundColor = NSColor.systemGreen.cgColor
        layer?.addSublayer(track)
        layer?.addSublayer(fill)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 8) }
    override var wantsUpdateLayer: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.frame = bounds
        fill.frame = NSRect(x: 0, y: 0, width: bounds.width * CGFloat(min(percent / 100, 1)), height: bounds.height)
        CATransaction.commit()
    }
}

/// 全寬、滑過 highlight 的選單列(模擬原生 menu item)。
final class MenuRowView: NSView {
    private let titleLabel: NSTextField
    private let onClick: () -> Void

    init(title: String, onClick: @escaping () -> Void) {
        titleLabel = NSTextField(labelWithString: title)
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        addTrackingArea(NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        titleLabel.textColor = .white
    }
    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
        titleLabel.textColor = .labelColor
    }
    override func mouseUp(with event: NSEvent) { onClick() }
}
