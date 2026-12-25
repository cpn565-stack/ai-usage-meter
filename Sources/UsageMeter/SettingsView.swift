import AppKit
import Combine

private let settingsWindowWidth: CGFloat = 440
private let settingsMinHeight: CGFloat = 360
private let settingsMaxHeight: CGFloat = 760
private let settingsOuterPad: CGFloat = 16
private let settingsCardPad: CGFloat = 12
private let settingsCardInnerWidth: CGFloat = settingsWindowWidth - (settingsOuterPad * 2) - (settingsCardPad * 2)

/// 偏好設定視窗（對齊 macOS 系統設定分組表單；合併讀取來源與顯示項目、即時選單列預覽、保留捲動位置）。
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let store: UsageStore
    private var cancellables = Set<AnyCancellable>()
    private let scrollView = NSScrollView()
    private let docView = SettingsFlippedView()
    private let contentStack = NSStackView()
    private var rebuilding = false
    private var renderDirty = true
    private var pendingRender: Task<Void, Never>?
    private var hasSizedInitially = false
    private var infoPopover: NSPopover?

    private var lang: AppLanguage { Prefs.shared.language }

    init(store: UsageStore) {
        self.store = store
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: settingsWindowWidth, height: 560),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self
        win.title = Loc.tr("set.title", lang)
        applyAppearance()
        setupScroll()
        rebuild()

        let refresh: () -> Void = { [weak self] in self?.scheduleRender() }
        store.$results.sink { _ in refresh() }.store(in: &cancellables)
        store.$geminiDiscovery.sink { _ in refresh() }.store(in: &cancellables)
        store.$codexDiscovery.sink { _ in refresh() }.store(in: &cancellables)
        Prefs.shared.objectWillChange.sink { _ in refresh() }.store(in: &cancellables)
    }
    required init?(coder: NSCoder) { fatalError() }

    func applyAppearance() {
        let resolved = Theme.resolvedAppearance(for: Prefs.shared.appearanceMode)
        if window?.appearance?.name != resolved?.name { window?.appearance = resolved }
    }

    private func scheduleRender() {
        renderDirty = true
        guard window?.isVisible == true, pendingRender == nil else { return }
        pendingRender = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
            guard let self else { return }
            self.pendingRender = nil
            guard self.window?.isVisible == true, self.renderDirty else { return }
            self.rebuild()
        }
    }

    override func showWindow(_ sender: Any?) {
        if renderDirty { rebuild() }
        super.showWindow(sender)
    }

    func windowWillClose(_ notification: Notification) {
        pendingRender?.cancel()
        pendingRender = nil
    }

    private func setupScroll() {
        guard let win = window, let cv = win.contentView else { return }
        scrollView.frame = cv.bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        docView.translatesAutoresizingMaskIntoConstraints = false
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 12
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: docView.topAnchor, constant: settingsOuterPad),
            contentStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor, constant: settingsOuterPad),
            contentStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor, constant: -settingsOuterPad),
            contentStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor, constant: -settingsOuterPad),
        ])
        scrollView.documentView = docView
        docView.widthAnchor.constraint(equalTo: scrollView.widthAnchor).isActive = true
        cv.addSubview(scrollView)
    }

    /// 供 self-test 驗證重建前後捲動位置不跳動與布局不溢出。
    func probeScrollAndRebuildForTest(scrollToY: CGFloat) -> (beforeY: CGFloat, afterY: CGFloat, docHeight: CGFloat, windowWidth: CGFloat) {
        docView.layoutSubtreeIfNeeded()
        let maxY = max(0, docView.frame.height - scrollView.contentView.bounds.height)
        let targetY = min(max(scrollToY, 0), maxY)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        let beforeY = scrollView.contentView.bounds.origin.y
        rebuild()
        let afterY = scrollView.contentView.bounds.origin.y
        return (beforeY, afterY, docView.frame.height, window?.contentLayoutRect.width ?? settingsWindowWidth)
    }

    private func rebuild() {
        guard !rebuilding else { return }
        let perfID = PerfMetrics.begin("SettingsRender")
        defer { PerfMetrics.end("SettingsRender", perfID) }
        PerfMetrics.count("settingsRender")
        renderDirty = false
        rebuilding = true
        defer { rebuilding = false }

        // S-5：記下重建前的捲動位置，重建後還原（避免切換選項時跳回頂端）。
        let savedOrigin = scrollView.contentView.bounds.origin

        window?.title = Loc.tr("set.title", lang)
        for v in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        // ── 1. 一般 ──
        let langPopup = popup(
            AppLanguage.allCases.map { $0 == .system ? Loc.tr("lang.system", lang) : $0.nativeName },
            selected: AppLanguage.allCases.firstIndex(of: Prefs.shared.language) ?? 0,
            action: #selector(languageChanged)
        )
        let appearanceSeg = NSSegmentedControl(
            labels: AppearanceMode.allCases.map { Loc.tr($0.locKey, lang) },
            trackingMode: .selectOne,
            target: self,
            action: #selector(appearanceChanged)
        )
        appearanceSeg.controlSize = .small
        appearanceSeg.selectedSegment = AppearanceMode.allCases.firstIndex(of: Prefs.shared.appearanceMode) ?? 0
        appearanceSeg.setContentHuggingPriority(.required, for: .horizontal)
        appearanceSeg.setContentCompressionResistancePriority(.required, for: .horizontal)

        let intervalPopup = popup(
            PollInterval.allCases.map { Loc.tr($0.locKey, lang) },
            selected: PollInterval.allCases.firstIndex(of: Prefs.shared.pollInterval) ?? 0,
            action: #selector(intervalChanged)
        )
        let launchSwitch = makeSwitch(isOn: LoginItem.isEnabled, action: #selector(launchToggled))

        addGroupedSection(Loc.tr("set.general", lang), rows: [
            labeledRow(Loc.tr("set.language", lang), langPopup),
            labeledRow(Loc.tr("pref.appearance", lang), appearanceSeg),
            labeledRow(Loc.tr("set.interval", lang), intervalPopup),
            labeledRow(Loc.tr("set.launch", lang), launchSwitch),
        ])

        // ── 2. 選單列（S-1 修正重複標題 + S-6 即時預覽）──
        let previewView = MenuBarRenderer.makePreviewView(percent: store.menuBarPercent)
        let sources = store.menuSources(lang: lang)
        let provOpts = sources.map(\.id)
        let provTitles = sources.map(\.title)
        let provPopup = popup(
            provTitles,
            selected: provOpts.firstIndex(of: Prefs.shared.menuProvider) ?? 0,
            action: #selector(menuProviderChanged)
        )
        var menubarRows: [NSView] = [
            labeledRow(Loc.tr("set.menubar.preview", lang), previewView),
            labeledRow(Loc.tr("set.menubar.source", lang), provPopup),
        ]
        if let windowUsage = menuWindowUsage() {
            let shown = store.enabledBuckets(for: windowUsage)
            let keys = [""] + shown.map(\.key)
            let titles = [Loc.tr("bucket.max", lang)] + shown.map { Loc.tr($0.label, lang) }
            let bucketPopup = popup(
                titles,
                selected: keys.firstIndex(of: Prefs.shared.menuBucketKey) ?? 0,
                action: #selector(menuBucketChanged)
            )
            menubarRows.append(labeledRow(Loc.tr("menu.window", lang), bucketPopup))
        }
        addGroupedSection(Loc.tr("set.menubar.section", lang), rows: menubarRows)

        // ── 3. 來源與顯示項目（S-2 合併讀取來源與顯示細項）──
        let providerBlocks = ProviderID.allCases.map { buildProviderBlock($0) }
        addGroupedSection(Loc.tr("set.sourcesAndItems", lang), rows: providerBlocks)

        // ── 4. 底部版本資訊與檢查更新（S-3 移至最底置中）──
        let footerRow = buildVersionFooter()
        contentStack.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        // 量測並調整視窗高度（固定上緣、不超過 720pt）＋還原捲動位置
        docView.layoutSubtreeIfNeeded()
        let contentH = ceil(contentStack.fittingSize.height + settingsOuterPad * 2)
        if let win = window {
            let screenCap = win.screen.map { max(settingsMinHeight, $0.visibleFrame.height - 80) } ?? settingsMaxHeight
            let desiredH = min(max(contentH, settingsMinHeight), min(settingsMaxHeight, screenCap))
            let currentContentH = win.contentLayoutRect.height
            if !hasSizedInitially || abs(desiredH - currentContentH) > 1 {
                let frame = win.frame
                let targetFrameSize = win.frameRect(forContentRect: NSRect(x: 0, y: 0, width: settingsWindowWidth, height: desiredH)).size
                let newY = frame.maxY - targetFrameSize.height
                win.setFrame(NSRect(x: frame.origin.x, y: newY, width: targetFrameSize.width, height: targetFrameSize.height),
                             display: true, animate: false)
                hasSizedInitially = true
            }
        }

        docView.layoutSubtreeIfNeeded()
        let maxScrollY = max(0, docView.frame.height - scrollView.contentView.bounds.height)
        let restoredY = min(max(savedOrigin.y, 0), maxScrollY)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: restoredY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: - Provider unified block builder

    private func buildProviderBlock(_ provider: ProviderID) -> NSView {
        let isEnabled = Prefs.shared.isProviderEnabled(provider)
        let providerUsages = store.usages(for: provider)
        let distinctPlans = Set(providerUsages.compactMap(\.plan).filter { !$0.isEmpty })
        let planText = distinctPlans.count == 1 ? distinctPlans.first : nil

        let nameLabel = makeLabel(provider.displayName, size: 13, weight: .semibold)
        let titleStack = NSStackView(views: [nameLabel])
        titleStack.orientation = .horizontal
        titleStack.spacing = 6
        titleStack.alignment = .centerY
        if let planText, !planText.isEmpty {
            titleStack.addArrangedSubview(makeBadge(planText))
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let toggle = makeSwitch(isOn: isEnabled, action: #selector(providerToggled))
        toggle.identifier = NSUserInterfaceItemIdentifier(provider.rawValue)

        let head = NSStackView(views: [titleStack, spacer, toggle])
        head.orientation = .horizontal
        head.spacing = 8
        head.alignment = .centerY
        head.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true

        let col = NSStackView(views: [head])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 6
        head.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true

        guard isEnabled else {
            // 關閉時整塊收起，不顯示帳號與細項
            return col
        }

        // 多帳號勾選與 provider 專屬設定
        var showedAccountGroup = false
        if provider == .codex {
            let accounts = store.codexDiscovery.accounts
            if accounts.count > 1 {
                let accountBoxes: [NSView] = accounts.map { account in
                    let cb = NSButton(
                        checkboxWithTitle: codexAccountTitle(account),
                        target: self,
                        action: #selector(codexAccountToggled)
                    )
                    cb.font = .systemFont(ofSize: 12)
                    cb.state = Prefs.shared.isCodexAccountEnabled(account.accountKey) ? .on : .off
                    cb.identifier = NSUserInterfaceItemIdentifier("codexAccount|\(account.accountKey)")
                    cb.toolTip = codexAccountTooltip(account)
                    return cb
                }
                addSubGroup(title: Loc.tr("set.accounts", lang), flowItems: accountBoxes, to: col)
                showedAccountGroup = true
            }
        } else if provider == .gemini {
            let accounts = store.geminiDiscovery.accounts
            if accounts.count > 1 {
                let accountBoxes: [NSView] = accounts.map { account in
                    let cb = NSButton(
                        checkboxWithTitle: geminiAccountTitle(account),
                        target: self,
                        action: #selector(geminiAccountToggled)
                    )
                    cb.font = .systemFont(ofSize: 12)
                    cb.state = Prefs.shared.isGeminiAccountEnabled(account.accountKey) ? .on : .off
                    cb.identifier = NSUserInterfaceItemIdentifier("geminiAccount|\(account.accountKey)")
                    cb.toolTip = geminiAccountTooltip(account)
                    return cb
                }
                addSubGroup(title: Loc.tr("set.accounts", lang), flowItems: accountBoxes, to: col)
                showedAccountGroup = true
            }

            let sortPopup = popup(
                GeminiSortOrder.allCases.map { Loc.tr($0.locKey, lang) },
                selected: GeminiSortOrder.allCases.firstIndex(of: Prefs.shared.geminiSortOrder) ?? 0,
                action: #selector(geminiSortOrderChanged),
                controlSize: .small
            )
            let sortRow = labeledRow(Loc.tr("gemini.sort.label", lang), sortPopup, fontSize: 12, labelColor: .labelColor)
            col.addArrangedSubview(sortRow)
            sortRow.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true

            let compactCb = NSButton(
                checkboxWithTitle: Loc.tr("gemini.compact.idle", lang),
                target: self,
                action: #selector(geminiCompactIdleToggled)
            )
            compactCb.font = .systemFont(ofSize: 12)
            compactCb.state = Prefs.shared.compactIdleGeminiCards ? .on : .off
            compactCb.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            col.addArrangedSubview(compactCb)

            let isolateCliRow = buildGeminiIsolateCliRow()
            col.addArrangedSubview(isolateCliRow)
            isolateCliRow.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true

            let keyringRow = buildGeminiKeyringRow()
            col.addArrangedSubview(keyringRow)
            keyringRow.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        }

        // 各 slot 細項（橫向自動換行）
        let multiCodex = store.visibleCodexCount > 1
        let multiGemini = store.visibleGeminiCount > 1
        var didShowCodexReset = false

        let activeSlots = providerUsages.filter { usage in
            if provider == .codex, !usage.accountKey.isEmpty,
               !Prefs.shared.isCodexAccountEnabled(usage.accountKey) {
                return false
            }
            if provider == .gemini, !usage.accountKey.isEmpty,
               !Prefs.shared.isGeminiAccountEnabled(usage.accountKey) {
                return false
            }
            return true
        }

        for usage in activeSlots {
            let showSlotHeader = (provider == .codex && multiCodex) || (provider == .gemini && multiGemini)
            if showSlotHeader {
                let sub = makeLabel(
                    usage.rowTitle(multiCodex: multiCodex, multiGemini: multiGemini, lang: lang),
                    size: 11.5, weight: .medium, color: .secondaryLabelColor
                )
                col.addArrangedSubview(sub)
            } else if showedAccountGroup {
                let sub = makeLabel(Loc.tr("set.display", lang), size: 11, weight: .medium, color: .secondaryLabelColor)
                col.addArrangedSubview(sub)
            }

            let all = usage.buckets
            var items: [NSView] = []
            for b in all {
                let cb = NSButton(
                    checkboxWithTitle: Loc.tr(b.label, lang),
                    target: self,
                    action: #selector(bucketToggled)
                )
                cb.font = .systemFont(ofSize: 12)
                cb.state = Prefs.shared.isOn(usage.slotID, b.key, buckets: all) ? .on : .off
                cb.identifier = NSUserInterfaceItemIdentifier("\(usage.slotID)|\(b.key)")
                items.append(cb)
            }
            if provider == .codex, !didShowCodexReset {
                let resetCb = NSButton(
                    checkboxWithTitle: Loc.tr("codex.reset.show", lang),
                    target: self,
                    action: #selector(codexResetShowToggled)
                )
                resetCb.font = .systemFont(ofSize: 12)
                resetCb.state = Prefs.shared.showCodexResetCredits ? .on : .off
                items.append(resetCb)
                didShowCodexReset = true
            }

            if all.isEmpty {
                if let err = usage.error, !err.isEmpty {
                    let errLabel = makeLabel(err, size: 11, color: .secondaryLabelColor)
                    errLabel.lineBreakMode = .byTruncatingTail
                    errLabel.toolTip = err
                    col.addArrangedSubview(errLabel)
                } else {
                    let loading = makeLabel(Loc.tr("row.loading", lang), size: 11, color: .tertiaryLabelColor)
                    col.addArrangedSubview(loading)
                }
            }
            if !items.isEmpty {
                let flow = FlowWrapView(items: items, maxWidth: settingsCardInnerWidth, hSpacing: 14, vSpacing: 6)
                col.addArrangedSubview(flow)
                flow.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
            }
        }

        return col
    }

    private func addSubGroup(title: String, flowItems: [NSView], to parent: NSStackView) {
        let lbl = makeLabel(title, size: 11, weight: .medium, color: .secondaryLabelColor)
        let flow = FlowWrapView(items: flowItems, maxWidth: settingsCardInnerWidth, hSpacing: 14, vSpacing: 6)
        let box = NSStackView(views: [lbl, flow])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 4
        flow.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        parent.addArrangedSubview(box)
        box.widthAnchor.constraint(equalTo: parent.widthAnchor).isActive = true
    }

    private func buildGeminiIsolateCliRow() -> NSView {
        let cb = NSButton(
            checkboxWithTitle: Loc.tr("gemini.cli.isolate", lang),
            target: self,
            action: #selector(geminiIsolateCliToggled)
        )
        cb.font = .systemFont(ofSize: 12)
        cb.state = Prefs.shared.isolateGeminiCliSwitch ? .on : .off
        cb.toolTip = Loc.tr("gemini.cli.isolate.tooltip", lang)
        cb.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let infoBtn = makeInfoButton(
            tooltip: Loc.tr("gemini.cli.isolate.tooltip", lang),
            action: #selector(geminiIsolateCliInfoTapped)
        )

        let h = NSStackView(views: [cb, infoBtn])
        h.orientation = .horizontal
        h.spacing = 6
        h.alignment = .centerY
        return h
    }

    private func buildGeminiKeyringRow() -> NSView {
        let keyringCb = NSButton(
            checkboxWithTitle: Loc.tr("gemini.keyring.read", lang),
            target: self,
            action: #selector(geminiKeyringToggled)
        )
        keyringCb.font = .systemFont(ofSize: 12)
        keyringCb.state = Prefs.shared.readAiswKeyringProfiles ? .on : .off
        keyringCb.toolTip = Loc.tr("gemini.keyring.tooltip", lang)
        keyringCb.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let infoBtn = makeInfoButton(
            tooltip: Loc.tr("gemini.keyring.tooltip", lang),
            action: #selector(geminiKeyringInfoTapped)
        )

        let h = NSStackView(views: [keyringCb, infoBtn])
        h.orientation = .horizontal
        h.spacing = 6
        h.alignment = .centerY
        return h
    }

    private func makeInfoButton(tooltip: String, action: Selector) -> NSButton {
        let infoBtn = NSButton()
        let img = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        infoBtn.image = img?.withSymbolConfiguration(cfg) ?? img
        infoBtn.isBordered = false
        infoBtn.imagePosition = .imageOnly
        infoBtn.contentTintColor = .secondaryLabelColor
        infoBtn.target = self
        infoBtn.action = action
        infoBtn.toolTip = tooltip
        infoBtn.setContentHuggingPriority(.required, for: .horizontal)
        infoBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
        return infoBtn
    }

    private func buildVersionFooter() -> NSView {
        let verLabel = makeLabel("UsageMeter \(appVersion())", size: 11, color: .secondaryLabelColor)
        let dot = makeLabel("·", size: 11, color: .tertiaryLabelColor)
        let checkUpdate = NSButton(
            title: Loc.tr("btn.checkUpdate", lang),
            target: self,
            action: #selector(checkUpdateTapped)
        )
        checkUpdate.bezelStyle = .rounded
        checkUpdate.controlSize = .small

        let inner = NSStackView(views: [verLabel, dot, checkUpdate])
        inner.orientation = .horizontal
        inner.spacing = 6
        inner.alignment = .centerY
        inner.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            inner.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
            inner.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
        ])
        return container
    }

    // MARK: - Grouped card helpers

    private func addGroupedSection(_ title: String, rows: [NSView]) {
        let header = makeLabel(title, size: 12, weight: .semibold, color: .secondaryLabelColor)

        let headerWrap = NSView()
        headerWrap.translatesAutoresizingMaskIntoConstraints = false
        header.translatesAutoresizingMaskIntoConstraints = false
        headerWrap.addSubview(header)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor, constant: 4),
            header.trailingAnchor.constraint(lessThanOrEqualTo: headerWrap.trailingAnchor),
            header.topAnchor.constraint(equalTo: headerWrap.topAnchor),
            header.bottomAnchor.constraint(equalTo: headerWrap.bottomAnchor),
        ])

        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false

        for (index, row) in rows.enumerated() {
            if index > 0 {
                let div = SettingsHairlineView()
                div.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(div)
                NSLayoutConstraint.activate([
                    div.widthAnchor.constraint(equalTo: stack.widthAnchor),
                    div.heightAnchor.constraint(equalToConstant: 0.5),
                ])
            }
            let rowWrap = NSView()
            rowWrap.translatesAutoresizingMaskIntoConstraints = false
            row.translatesAutoresizingMaskIntoConstraints = false
            rowWrap.addSubview(row)
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: rowWrap.topAnchor, constant: 5),
                row.bottomAnchor.constraint(equalTo: rowWrap.bottomAnchor, constant: -5),
                row.leadingAnchor.constraint(equalTo: rowWrap.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: rowWrap.trailingAnchor),
                rowWrap.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
            ])
            stack.addArrangedSubview(rowWrap)
            rowWrap.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: settingsCardPad),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -settingsCardPad),
        ])

        let section = NSStackView(views: [headerWrap, card])
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 5
        section.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        headerWrap.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        card.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
    }

    private func makeSwitch(isOn: Bool, action: Selector) -> NSSwitch {
        let sw = NSSwitch()
        sw.controlSize = .small
        sw.state = isOn ? .on : .off
        sw.target = self
        sw.action = action
        sw.setContentHuggingPriority(.required, for: .horizontal)
        sw.setContentCompressionResistancePriority(.required, for: .horizontal)
        return sw
    }

    private func makeBadge(_ text: String) -> NSView {
        let box = SettingsBadgeView()
        let tf = makeLabel(text, size: 10, weight: .medium, color: .secondaryLabelColor)
        tf.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(tf)
        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 5),
            tf.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -5),
            tf.topAnchor.constraint(equalTo: box.topAnchor, constant: 1.5),
            tf.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -1.5),
        ])
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.required, for: .horizontal)
        return box
    }

    private func codexAccountTitle(_ account: CodexAccount) -> String {
        let rawLabel = account.displayLabel
        let label = rawLabel == "default" ? Loc.tr("codex.home.default", lang) : rawLabel
        if let plan = CodexProvider.displayPlan(account.planHint) {
            return "\(label) · \(plan)"
        }
        return label
    }

    private func codexAccountTooltip(_ account: CodexAccount) -> String? {
        var parts: [String] = []
        if let email = account.email, !email.isEmpty {
            parts.append(email)
        }
        let shortHome = (account.homePath as NSString).abbreviatingWithTildeInPath
        if !account.alternateHomePaths.isEmpty {
            let alts = account.alternateHomePaths
                .map { ($0 as NSString).abbreviatingWithTildeInPath }
                .joined(separator: ", ")
            parts.append("\(shortHome) (\(alts))")
        } else {
            parts.append(shortHome)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func geminiAccountTitle(_ account: GeminiAccount) -> String {
        let base: String
        if account.source == .liveKeychain && (account.displayLabel == "live" || account.displayLabel.isEmpty) {
            base = Loc.tr("gemini.profile.live", lang)
        } else if account.source == .jetskiStandalone && account.displayLabel == "standalone" {
            base = Loc.tr("gemini.profile.standalone", lang)
        } else {
            base = account.displayLabel
        }
        var tags: [String] = []
        if account.isActive {
            tags.append(Loc.tr("gemini.profile.active", lang))
        }
        if (account.isLiveActive && !account.isActive) || account.source == .liveKeychain {
            tags.append(Loc.tr("gemini.profile.liveBadge", lang))
        }
        if tags.isEmpty { return base }
        return "\(base) · \(tags.joined(separator: " · "))"
    }

    private func geminiAccountTooltip(_ account: GeminiAccount) -> String {
        let sourceLabel: String
        switch account.source {
        case .aiswFile:         sourceLabel = "aisw (file)"
        case .aiswKeyring:      sourceLabel = "aisw (system_keyring)"
        case .jetskiStandalone: sourceLabel = "jetski-standalone"
        case .liveKeychain:     sourceLabel = "Keychain"
        }
        var parts: [String] = []
        if let email = account.email, !email.isEmpty { parts.append(email) }
        if account.displayLabel != account.profileName, !account.profileName.isEmpty {
            parts.append("profile: \(account.profileName)")
        }
        parts.append(sourceLabel)
        return parts.joined(separator: " · ")
    }

    /// 選單列「窗口」只在鎖定單一來源（含單一帳號）時出現。
    private func menuWindowUsage() -> ProviderUsage? {
        let mp = Prefs.shared.menuProvider
        if mp == UsageStore.activeGeminiMenuID {
            return store.activeGeminiUsage()
        }
        if mp.hasPrefix("codex:") || mp.hasPrefix("gemini:") {
            return store.usage(slotID: mp)
        }
        guard let p = ProviderID(rawValue: mp) else { return nil }
        if p == .codex, store.visibleCodexCount > 1 { return nil }
        if p == .gemini, store.visibleGeminiCount > 1 { return nil }
        return store.usages(for: p).first
    }

    private func labeledRow(_ title: String, _ control: NSView,
                            fontSize: CGFloat = 13, labelColor: NSColor = .labelColor) -> NSView {
        let l = makeLabel(title, size: fontSize, color: labelColor)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let h = NSStackView(views: [l, spacer, control])
        h.orientation = .horizontal
        h.spacing = 8
        h.alignment = .centerY
        control.widthAnchor.constraint(lessThanOrEqualToConstant: 210).isActive = true
        control.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return h
    }

    private func popup(_ titles: [String], selected: Int, action: Selector,
                       controlSize: NSControl.ControlSize = .regular) -> NSPopUpButton {
        let b = NSPopUpButton(frame: .zero, pullsDown: false)
        b.controlSize = controlSize
        if controlSize == .small { b.font = .systemFont(ofSize: 12) }
        b.addItems(withTitles: titles)
        if selected >= 0 && selected < titles.count { b.selectItem(at: selected) }
        b.target = self
        b.action = action
        return b
    }

    private func makeLabel(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular,
                           color: NSColor = .labelColor) -> NSTextField {
        let tf = NSTextField(labelWithString: s)
        tf.font = .systemFont(ofSize: size, weight: weight)
        tf.textColor = color
        return tf
    }

    private func appVersion() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        return "\(version) (\(build))"
    }

    // MARK: - Actions

    @objc private func checkUpdateTapped(_ sender: Any?) {
        AppUpdater.shared.checkForUpdates()
    }

    private func showInfoPopover(text: String, from sender: NSButton) {
        infoPopover?.performClose(nil)
        let pop = NSPopover()
        pop.behavior = .transient
        let vc = NSViewController()
        let wrap = NSView()
        let tf = NSTextField(wrappingLabelWithString: text)
        tf.font = .systemFont(ofSize: 11.5)
        tf.textColor = .labelColor
        tf.preferredMaxLayoutWidth = 260
        tf.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(tf)
        NSLayoutConstraint.activate([
            tf.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 10),
            tf.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -10),
            tf.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 12),
            tf.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -12),
        ])
        vc.view = wrap
        pop.contentViewController = vc
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
        infoPopover = pop
    }

    @objc private func geminiIsolateCliInfoTapped(_ sender: NSButton) {
        showInfoPopover(text: Loc.tr("gemini.cli.isolate.tooltip", lang), from: sender)
    }

    @objc private func geminiKeyringInfoTapped(_ sender: NSButton) {
        showInfoPopover(text: Loc.tr("gemini.keyring.tooltip", lang), from: sender)
    }

    @objc private func languageChanged(_ sender: NSPopUpButton) {
        Prefs.shared.language = AppLanguage.allCases[sender.indexOfSelectedItem]
    }
    @objc private func appearanceChanged(_ sender: NSSegmentedControl) {
        let idx = sender.selectedSegment
        guard idx >= 0, idx < AppearanceMode.allCases.count else { return }
        Prefs.shared.appearanceMode = AppearanceMode.allCases[idx]
        applyAppearance()
    }
    @objc private func intervalChanged(_ sender: NSPopUpButton) {
        Prefs.shared.pollInterval = PollInterval.allCases[sender.indexOfSelectedItem]
    }
    @objc private func launchToggled(_ sender: NSSwitch) {
        LoginItem.set(sender.state == .on)
    }
    @objc private func providerToggled(_ sender: NSSwitch) {
        guard let raw = sender.identifier?.rawValue, let p = ProviderID(rawValue: raw) else { return }
        Prefs.shared.setProvider(p, enabled: sender.state == .on)
        store.providerSettingsChanged(p)
    }
    @objc private func menuProviderChanged(_ sender: NSPopUpButton) {
        let opts = store.menuSources(lang: lang).map(\.id)
        guard sender.indexOfSelectedItem >= 0, sender.indexOfSelectedItem < opts.count else { return }
        Prefs.shared.menuProvider = opts[sender.indexOfSelectedItem]
        Prefs.shared.menuBucketKey = ""
    }
    @objc private func menuBucketChanged(_ sender: NSPopUpButton) {
        guard let usage = menuWindowUsage() else { return }
        let keys = [""] + store.enabledBuckets(for: usage).map(\.key)
        guard sender.indexOfSelectedItem < keys.count else { return }
        Prefs.shared.menuBucketKey = keys[sender.indexOfSelectedItem]
    }
    @objc private func bucketToggled(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        let parts = id.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let all = store.usage(slotID: parts[0])?.buckets ?? []
        Prefs.shared.toggle(parts[0], parts[1], on: sender.state == .on, buckets: all)
        store.scheduleNextResetWakeupIfNeeded()
    }
    @objc private func codexAccountToggled(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue else { return }
        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0] == "codexAccount" else { return }
        Prefs.shared.setCodexAccount(parts[1], enabled: sender.state == .on)
        store.providerSettingsChanged(.codex)
    }
    @objc private func geminiAccountToggled(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue else { return }
        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0] == "geminiAccount" else { return }
        Prefs.shared.setGeminiAccount(parts[1], enabled: sender.state == .on)
        store.providerSettingsChanged(.gemini)
    }
    @objc private func geminiSortOrderChanged(_ sender: NSPopUpButton) {
        guard sender.indexOfSelectedItem >= 0,
              sender.indexOfSelectedItem < GeminiSortOrder.allCases.count else { return }
        Prefs.shared.geminiSortOrder = GeminiSortOrder.allCases[sender.indexOfSelectedItem]
    }
    @objc private func geminiCompactIdleToggled(_ sender: NSButton) {
        Prefs.shared.compactIdleGeminiCards = (sender.state == .on)
    }
    @objc private func geminiIsolateCliToggled(_ sender: NSButton) {
        Prefs.shared.isolateGeminiCliSwitch = (sender.state == .on)
        GeminiProvider.resetLiveKeychainDenialGuard()
        store.providerSettingsChanged(.gemini)
    }
    @objc private func geminiKeyringToggled(_ sender: NSButton) {
        Prefs.shared.readAiswKeyringProfiles = (sender.state == .on)
        store.providerSettingsChanged(.gemini)
    }
    @objc private func codexResetShowToggled(_ sender: NSButton) {
        let wasShown = Prefs.shared.showCodexResetCredits
        let nowShown = (sender.state == .on)
        Prefs.shared.showCodexResetCredits = nowShown
        if !wasShown && nowShown, Prefs.shared.isProviderEnabled(.codex) {
            let needsBackfill = store.usages(for: .codex).contains { usage in
                (usage.accountKey.isEmpty || Prefs.shared.isCodexAccountEnabled(usage.accountKey))
                    && usage.error == nil
                    && usage.planAccessory == nil
            }
            if needsBackfill {
                store.providerSettingsChanged(.codex)
            }
        }
    }
}

// MARK: - Settings Supporting Views

private final class SettingsFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 分組表單卡片（對齊 macOS 系統設定，支援明暗外觀切換）。
private final class SettingsCardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 0.5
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
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bg: NSColor = isDark
                ? NSColor.labelColor.withAlphaComponent(0.06)
                : NSColor.controlBackgroundColor
            self.layer?.backgroundColor = bg.cgColor
            self.layer?.borderColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.12 : 0.09).cgColor
        }
    }
}

private final class SettingsHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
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
            self.layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }
}

private final class SettingsBadgeView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4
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
            self.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        }
    }
}

/// 橫向自動換行容器（用於細項與多帳號 checkbox 排列）。
private final class FlowWrapView: NSView {
    private let items: [NSView]
    private let maxWidth: CGFloat
    private let hSpacing: CGFloat
    private let vSpacing: CGFloat
    private var cachedHeight: CGFloat = 0

    init(items: [NSView], maxWidth: CGFloat, hSpacing: CGFloat = 14, vSpacing: CGFloat = 6) {
        self.items = items
        self.maxWidth = max(maxWidth, 60)
        self.hSpacing = hSpacing
        self.vSpacing = vSpacing
        super.init(frame: .zero)
        for item in items {
            item.translatesAutoresizingMaskIntoConstraints = true
            addSubview(item)
        }
        layoutItems(width: self.maxWidth)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: cachedHeight)
    }

    override func layout() {
        super.layout()
        let w = bounds.width > 1 ? bounds.width : maxWidth
        let prev = cachedHeight
        layoutItems(width: w)
        if abs(cachedHeight - prev) > 0.5 {
            invalidateIntrinsicContentSize()
        }
    }

    private func layoutItems(width: CGFloat) {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for item in items {
            var size = item.fittingSize
            size.width = min(ceil(size.width), width)
            size.height = ceil(size.height)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + vSpacing
                rowHeight = 0
            }
            item.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            x += size.width + hSpacing
            rowHeight = max(rowHeight, size.height)
        }
        cachedHeight = items.isEmpty ? 0 : (y + rowHeight)
    }
}
