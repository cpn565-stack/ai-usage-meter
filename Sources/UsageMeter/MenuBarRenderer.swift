import AppKit

/// 共用選單列渲染器：動態儀表指針 SF Symbol + 等寬數字標題（供 NSStatusBarButton 與偏好設定即時預覽共用）。
enum MenuBarRenderer {
    /// 依用量百分比對應五段儀表指針 SF Symbol（0 / 33 / 50 / 67 / 100）。
    /// 使用與顯示文字一致的四捨五入值，確保指針與數字同步。
    static func symbolName(for percent: Double?) -> String {
        guard let percent else { return "gauge.with.dots.needle.0percent" }
        let rounded = Int(min(max(percent, 0), 100).rounded())
        if rounded >= 90 { return "gauge.with.dots.needle.100percent" }
        if rounded >= 67 { return "gauge.with.dots.needle.67percent" }
        if rounded >= 50 { return "gauge.with.dots.needle.50percent" }
        if rounded >= 17 { return "gauge.with.dots.needle.33percent" }
        return "gauge.with.dots.needle.0percent"
    }

    static func iconImage(for percent: Double?, pointSize: CGFloat? = nil) -> NSImage? {
        let name = symbolName(for: percent)
        let base = NSImage(systemSymbolName: name, accessibilityDescription: "AI Usage")
        let img: NSImage?
        if let pointSize, let base {
            let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            img = base.withSymbolConfiguration(cfg) ?? base
        } else {
            img = base
        }
        img?.isTemplate = true
        return img
    }

    /// 產生等寬數字標題（nil 表示無資料：回傳空字串，只留半透明圖示）。
    static func attributedTitle(for percent: Double?, fontSize: CGFloat? = nil,
                                textColor: NSColor? = nil) -> NSAttributedString {
        guard let percent else { return NSAttributedString(string: "") }
        let size = fontSize ?? NSFont.menuBarFont(ofSize: 0).pointSize
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        let pctStr = "\(Int(min(max(percent, 0), 100).rounded()))%"
        var attrs: [NSAttributedString.Key: Any] = [.font: font]
        if let textColor { attrs[.foregroundColor] = textColor }

        // 用細空白（thin space）＋微量 kern 維持約 4pt 精準間距，不再依賴普通空白字元。
        let out = NSMutableAttributedString(string: "\u{2009}", attributes: [
            .font: font,
            .kern: 1.5,
        ])
        out.append(NSAttributedString(string: pctStr, attributes: attrs))
        return out
    }

    /// 套用到系統 NSStatusBarButton。
    @MainActor
    static func apply(to button: NSStatusBarButton, percent: Double?) {
        button.image = iconImage(for: percent)
        button.imagePosition = percent == nil ? .imageOnly : .imageLeading
        button.imageHugsTitle = true
        button.attributedTitle = attributedTitle(for: percent)
        button.alphaValue = percent == nil ? 0.5 : 1.0
    }

    /// 建立偏好設定用的即時選單列預覽視圖。
    @MainActor
    static func makePreviewView(percent: Double?) -> NSView {
        let box = PreviewPillView()
        let imgView = NSImageView()
        imgView.image = iconImage(for: percent, pointSize: 13)
        imgView.contentTintColor = .labelColor
        imgView.alphaValue = percent == nil ? 0.5 : 1.0
        imgView.setContentHuggingPriority(.required, for: .horizontal)
        imgView.setContentCompressionResistancePriority(.required, for: .horizontal)
        imgView.translatesAutoresizingMaskIntoConstraints = false

        let h = NSStackView(views: [imgView])
        h.orientation = .horizontal
        h.spacing = 4
        h.alignment = .centerY
        h.setContentHuggingPriority(.required, for: .horizontal)
        h.setContentCompressionResistancePriority(.required, for: .horizontal)
        h.translatesAutoresizingMaskIntoConstraints = false

        if let percent {
            let lbl = NSTextField(labelWithString: "\(Int(min(max(percent, 0), 100).rounded()))%")
            lbl.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
            lbl.textColor = .labelColor
            lbl.setContentHuggingPriority(.required, for: .horizontal)
            lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            h.addArrangedSubview(lbl)
        }

        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.required, for: .horizontal)
        box.addSubview(h)
        NSLayoutConstraint.activate([
            h.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            h.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            h.topAnchor.constraint(equalTo: box.topAnchor, constant: 3),
            h.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -3),
        ])
        return box
    }
}

private final class PreviewPillView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateColors() }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        }
    }
}
