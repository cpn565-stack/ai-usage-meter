import AppKit

/// 使用量語意等級：<70% 正常、70–89% 注意、≥90% 危險。
enum UsageSeverity: Equatable {
    case normal
    case warning
    case critical
}

/// 品牌識別家族（僅用於 16pt Provider 圖塊、Gemini 卡片模型圓點與方案徽章）。
enum BrandIdentity: Equatable {
    case codex
    case gemini
    case claude
    case grok
}

extension NSAppearance {
    var isDarkAppearance: Bool {
        bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}

extension NSColor {
    /// 以明確 sRGB 建立顏色，確保與 WCAG 驗算及跨螢幕顯示一致。
    static func srgbHex(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    /// 依當下有效外觀動態切換明／暗色彩（避免靜態烘焙 Aqua 黑色）。
    static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.isDarkAppearance ? dark : light
        }
    }

    /// 產生支援明暗外觀動態切換的半透明色彩。
    static func dynamic(_ base: NSColor, alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved = base
            appearance.performAsCurrentDrawingAppearance {
                resolved = base.withAlphaComponent(alpha)
            }
            return resolved
        }
    }
}

/// 集中管理 UI 色彩 Token、語意色階與品牌小面積識別（對應 UI_COLOR_SURFACE_SPEC_20261203.md）。
/// 所有淺色對比皆以啟用態 NSPopover 霧灰底（~#D6D7D9）與微卡片（~#E3E4E5）校準，
/// 深色以啟用態深灰底（~#232428）與微卡片（~#2D2E32）校準。
enum Theme {
    /// 系統「增加對比」輔助設定（測試時可透過 override 模擬）。
    @MainActor static var increaseContrastOverrideForTest: Bool? = nil

    @MainActor static var increaseContrast: Bool {
        increaseContrastOverrideForTest ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    // MARK: - Appearance Resolution

    /// 將使用者外觀偏好解析為明確的非 vibrant 外觀（.aqua / .darkAqua），
    /// 避免 NSPopover 落入 VibrantLight 導致背光透色與未啟用暗灰。
    @MainActor static func resolvedAppearance(for mode: AppearanceMode) -> NSAppearance? {
        switch mode {
        case .light:
            return NSAppearance(named: .aqua)
        case .dark:
            return NSAppearance(named: .darkAqua)
        case .system:
            let isDark = NSApp.effectiveAppearance.isDarkAppearance
            return NSAppearance(named: isDark ? .darkAqua : .aqua)
        }
    }

    // MARK: - Reference Popover & Subtle Card Surfaces

    /// 啟用態 NSPopover 基準參考色（供 --render-preview 與 WCAG 自測對照）。
    static let referencePopoverBase = NSColor.adaptive(
        light: .srgbHex(0xD6D7D9),
        dark: .srgbHex(0x232428)
    )

    /// 帳號微卡片底（淺：white 32% → 合成約 #E3E4E5；深：white 4.5% → 合成約 #2D2E32）。
    static let cardFill = NSColor.adaptive(
        light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.32),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.045)
    )

    /// 帳號微卡片柔邊（增加對比開啟時自動加深至 16% / 18%）。
    @MainActor static var cardBorder: NSColor {
        let ic = increaseContrast
        return NSColor.adaptive(
            light: ic ? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16)
                      : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.38),
            dark: ic ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18)
                     : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.045)
        )
    }

    /// 使用中帳號微卡片頂部極淡綠漸層起始色。
    static let cardActiveTopTint = NSColor.adaptive(
        light: .srgbHex(0x1A8732, alpha: 0.035),
        dark: .srgbHex(0x32D74B, alpha: 0.04)
    )

    /// 使用中帳號低調綠細邊。
    @MainActor static var cardActiveBorder: NSColor {
        let ic = increaseContrast
        return NSColor.adaptive(
            light: .srgbHex(0x1A8732, alpha: ic ? 0.45 : 0.22),
            dark: .srgbHex(0x32D74B, alpha: ic ? 0.48 : 0.24)
        )
    }

    /// 有錯誤的帳號卡片細邊。
    static let cardErrorBorder = NSColor.adaptive(
        light: .srgbHex(0xD97706, alpha: 0.35),
        dark: .srgbHex(0xFB923C, alpha: 0.34)
    )

    static let separator = NSColor.adaptive(
        light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.08),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
    )

    static let hoverFill = NSColor.adaptive(
        light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.07),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
    )

    static let neutralBadgeBg = NSColor.adaptive(
        light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.065),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
    )

    // MARK: - Text Hierarchy

    static let textPrimary = NSColor.adaptive(
        light: .srgbHex(0x16171A),
        dark: .srgbHex(0xF3F4F6)
    )

    static let textSecondary = NSColor.adaptive(
        light: .srgbHex(0x464951),
        dark: .srgbHex(0xB4B8C2)
    )

    @MainActor static var textTertiary: NSColor {
        if increaseContrast { return textSecondary }
        return NSColor.adaptive(
            light: .srgbHex(0x555962),
            dark: .srgbHex(0x989DA8)
        )
    }

    // MARK: - Bar Track & Pace Tick

    static let trackFill = NSColor.adaptive(
        light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.085),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10)
    )

    static let paceTickNormal = NSColor.adaptive(
        light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.55)
    )

    static let paceTickOver = NSColor.adaptive(
        light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.82),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92)
    )

    // MARK: - Semantic Usage Scale (D1 = Option A)

    static func severity(for percent: Double) -> UsageSeverity {
        if percent >= 90 { return .critical }
        if percent >= 70 { return .warning }
        return .normal
    }

    static let normalBarStart = NSColor.adaptive(light: .srgbHex(0x0F766E), dark: .srgbHex(0x2DD4BF))
    static let normalBarEnd   = NSColor.adaptive(light: .srgbHex(0x0369A1), dark: .srgbHex(0x38BDF8))

    static let warningBarStart = NSColor.adaptive(light: .srgbHex(0xD97706), dark: .srgbHex(0xFBBF24))
    static let warningBarEnd   = NSColor.adaptive(light: .srgbHex(0xC2410C), dark: .srgbHex(0xFB923C))

    static let criticalBarStart = NSColor.adaptive(light: .srgbHex(0xE03131), dark: .srgbHex(0xFF7A6B))
    static let criticalBarEnd   = NSColor.adaptive(light: .srgbHex(0xB91C1C), dark: .srgbHex(0xFF5247))

    static let criticalGlow = NSColor.adaptive(
        light: .srgbHex(0xC92A2A, alpha: 0.24),
        dark: .srgbHex(0xFF5247, alpha: 0.38)
    )

    static let warningText = NSColor.adaptive(light: .srgbHex(0x9A3412), dark: .srgbHex(0xFBBF24))
    static let criticalText = NSColor.adaptive(light: .srgbHex(0xB91C1C), dark: .srgbHex(0xFF6B5E))

    static let attentionBg = NSColor.adaptive(
        light: .srgbHex(0xE03131, alpha: 0.12),
        dark: .srgbHex(0xFF5247, alpha: 0.14)
    )
    static let attentionHoverBg = NSColor.adaptive(
        light: .srgbHex(0xE03131, alpha: 0.18),
        dark: .srgbHex(0xFF5247, alpha: 0.22)
    )

    static let errorText = warningText
    static let errorBg = NSColor.adaptive(
        light: .srgbHex(0xD97706, alpha: 0.13),
        dark: .srgbHex(0xFB923C, alpha: 0.15)
    )
    static let errorHoverBg = NSColor.adaptive(
        light: .srgbHex(0xD97706, alpha: 0.22),
        dark: .srgbHex(0xFB923C, alpha: 0.24)
    )
    static let errorBorder = NSColor.adaptive(
        light: .srgbHex(0xD97706, alpha: 0.32),
        dark: .srgbHex(0xFB923C, alpha: 0.36)
    )

    @MainActor static func barGradient(for percent: Double) -> (start: NSColor, end: NSColor) {
        let ic = increaseContrast
        switch severity(for: percent) {
        case .normal:
            if ic {
                let high = NSColor.adaptive(light: .srgbHex(0x0369A1), dark: .srgbHex(0x2DD4BF))
                return (high, high)
            }
            return (normalBarStart, normalBarEnd)
        case .warning:
            if ic {
                let high = NSColor.adaptive(light: .srgbHex(0xC2410C), dark: .srgbHex(0xFBBF24))
                return (high, high)
            }
            return (warningBarStart, warningBarEnd)
        case .critical:
            if ic {
                let high = NSColor.adaptive(light: .srgbHex(0xB91C1C), dark: .srgbHex(0xFF7A6B))
                return (high, high)
            }
            return (criticalBarStart, criticalBarEnd)
        }
    }

    static func barPrimaryColor(for percent: Double) -> NSColor {
        switch severity(for: percent) {
        case .normal:   return normalBarStart
        case .warning:  return warningBarStart
        case .critical: return criticalBarStart
        }
    }

    static func percentTextColor(for percent: Double) -> NSColor {
        switch severity(for: percent) {
        case .normal:   return textPrimary
        case .warning:  return warningText
        case .critical: return criticalText
        }
    }

    @MainActor static func resetTextColor(for date: Date?, now: Date = Date()) -> NSColor {
        guard let date else { return textTertiary }
        return date.timeIntervalSince(now) < 3600 ? warningText : textTertiary
    }

    // MARK: - Brand Identity (Small-area Accents Only)

    static func brand(for provider: ProviderID) -> BrandIdentity {
        switch provider {
        case .codex:          return .codex
        case .gemini:         return .gemini
        case .claude:         return .claude
        case .grok, .grokBot: return .grok
        }
    }

    /// 依 bucket key 前綴判定模型家族（僅 Gemini 多模型卡片顯示圓點，單一模型家族回傳 nil）。
    static func modelIdentity(for bucket: UsageBucket, provider: ProviderID) -> BrandIdentity? {
        guard provider == .gemini else { return nil }
        if bucket.key.hasPrefix("partner.") { return .claude }
        if bucket.key.hasPrefix("gemini.") || bucket.key.hasPrefix("argon.") { return .gemini }
        return nil
    }

    static func brandTileGradient(_ brand: BrandIdentity) -> (start: NSColor, end: NSColor) {
        switch brand {
        case .codex:
            return (
                NSColor.adaptive(light: .srgbHex(0x10B981), dark: .srgbHex(0x34D399)),
                NSColor.adaptive(light: .srgbHex(0x0D9470), dark: .srgbHex(0x10A37F))
            )
        case .gemini:
            return (
                NSColor.adaptive(light: .srgbHex(0x3B82F6), dark: .srgbHex(0x4796E3)),
                NSColor.adaptive(light: .srgbHex(0x7C5CE6), dark: .srgbHex(0x9177C7))
            )
        case .claude:
            return (
                NSColor.adaptive(light: .srgbHex(0xD4704D), dark: .srgbHex(0xE08868)),
                NSColor.adaptive(light: .srgbHex(0xB5502E), dark: .srgbHex(0xC96442))
            )
        case .grok:
            return (
                NSColor.adaptive(light: .srgbHex(0x3A3D45), dark: .srgbHex(0xD5DAE1)),
                NSColor.adaptive(light: .srgbHex(0x18191C), dark: .srgbHex(0x9BA3B0))
            )
        }
    }

    /// Provider 16pt 圖塊內向量圖示前景色（深色模式 Grok 亮灰塊上改用深墨色確保對比）。
    static func brandTileGlyphColor(_ brand: BrandIdentity) -> NSColor {
        if brand == .grok {
            return NSColor.adaptive(light: .white, dark: .srgbHex(0x16171A))
        }
        return .white
    }

    static func brandDotGradient(_ brand: BrandIdentity) -> (start: NSColor, end: NSColor) {
        switch brand {
        case .gemini:
            return brandTileGradient(.gemini)
        case .claude:
            let c = NSColor.adaptive(light: .srgbHex(0xC25E3C), dark: .srgbHex(0xD97757))
            return (c, c)
        case .codex:
            return brandTileGradient(.codex)
        case .grok:
            return brandTileGradient(.grok)
        }
    }

    static func brandBadgeText(_ brand: BrandIdentity) -> NSColor {
        switch brand {
        case .codex:
            return NSColor.adaptive(light: .srgbHex(0x0B7A5C), dark: .srgbHex(0x34D399))
        case .gemini:
            return NSColor.adaptive(light: .srgbHex(0x3554C9), dark: .srgbHex(0x8DA8FF))
        case .claude:
            return NSColor.adaptive(light: .srgbHex(0x9A4223), dark: .srgbHex(0xF4A68A))
        case .grok:
            return textSecondary
        }
    }

    static func brandBadgeBg(_ brand: BrandIdentity) -> NSColor {
        switch brand {
        case .codex:
            return NSColor.adaptive(light: .srgbHex(0x0D9470, alpha: 0.14), dark: .srgbHex(0x10A37F, alpha: 0.18))
        case .gemini:
            return NSColor.adaptive(light: .srgbHex(0x3B82F6, alpha: 0.14), dark: .srgbHex(0x4796E3, alpha: 0.18))
        case .claude:
            return NSColor.adaptive(light: .srgbHex(0xC25E3C, alpha: 0.14), dark: .srgbHex(0xD97757, alpha: 0.18))
        case .grok:
            return neutralBadgeBg
        }
    }

    /// Header 25pt App 圖塊三色漸層（ok-a → ok-b → gemini-b）。
    static let appTileGradient: (start: NSColor, mid: NSColor, end: NSColor) = (
        normalBarStart,
        normalBarEnd,
        NSColor.adaptive(light: .srgbHex(0x7C5CE6), dark: .srgbHex(0x9177C7))
    )

    static let activeGreen = NSColor.adaptive(light: .srgbHex(0x167D2C), dark: .srgbHex(0x32D74B))
    static let activeBadgeBg = NSColor.adaptive(
        light: .srgbHex(0x1A8732, alpha: 0.14),
        dark: .srgbHex(0x32D74B, alpha: 0.16)
    )

    static let switchAccent = NSColor.adaptive(light: .srgbHex(0x0A5FD4), dark: .srgbHex(0x529DFF))
    static let switchNormalBg = NSColor.adaptive(
        light: .srgbHex(0x0A66E6, alpha: 0.09),
        dark: .srgbHex(0x529DFF, alpha: 0.10)
    )
    static let switchHoverBg = NSColor.adaptive(
        light: .srgbHex(0x0A66E6, alpha: 0.18),
        dark: .srgbHex(0x529DFF, alpha: 0.20)
    )
    static let switchBorder = NSColor.adaptive(
        light: .srgbHex(0x0A66E6, alpha: 0.28),
        dark: .srgbHex(0x529DFF, alpha: 0.30)
    )
}
