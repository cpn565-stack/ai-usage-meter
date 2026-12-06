import Foundation
@preconcurrency import UserNotifications

enum MaintenanceNotifier {
    private static let throttle: TimeInterval = 6 * 60 * 60
    private static let defaultsPrefix = "maintenanceNotice."

    static func formatNotice(provider: ProviderID, hint: String, lang: AppLanguage) -> (title: String, body: String) {
        let title = Loc.tr("notify.maintenance.title", lang)
        let body = String(format: Loc.tr("notify.maintenance.body", lang), provider.displayName, hint)
        return (title, body)
    }

    static func formatNotice(provider: ProviderID, error: ProviderError, lang: AppLanguage) -> (title: String, body: String)? {
        guard let hint = error.maintenanceHint(lang: lang) else { return nil }
        return formatNotice(provider: provider, hint: hint, lang: lang)
    }

    @MainActor
    static func notifyIfNeeded(provider: ProviderID, error: ProviderError) {
        let lang = Prefs.shared.language
        guard Bundle.main.bundleURL.pathExtension == "app",
              let dedupeKey = error.maintenanceDedupeKey,
              let notice = formatNotice(provider: provider, error: error, lang: lang) else { return }

        let key = defaultsPrefix + provider.rawValue + "." + stableKey(dedupeKey)
        let defaults = UserDefaults.standard
        if let last = defaults.object(forKey: key) as? Date,
           Date().timeIntervalSince(last) < throttle {
            return
        }
        defaults.set(Date(), forKey: key)
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "ai-usage-meter.\(provider.rawValue).maintenance.\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )

        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            center.add(request)
        }
    }

    private static func stableKey(_ value: String) -> String {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}
