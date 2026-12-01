import Foundation
import UserNotifications

// Mac notifications (Settings → General → "Notify me when transfers finish or fail").
// macOS asks the user once whether Siphonophore may show notifications: the first time
// Start All is clicked, or when the setting is switched on.
enum Notifier {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "notifications") as? Bool ?? true
    }

    /// Self-tests print notifications instead of showing them (and never ask for permission).
    private static var testMode: Bool { ProcessInfo.processInfo.environment["SIPHON_SNAPSHOT"] != nil }

    /// Asks macOS for permission if it hasn't been asked yet.
    static func requestPermissionIfNeeded() {
        guard enabled, !testMode else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    static func post(_ title: String, _ body: String, sound: Bool = true) {
        guard enabled else { return }
        if testMode {
            print("NOTIFICATION: \(title) — \(body)")
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if sound { content.sound = .default }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// Whether macOS currently blocks Siphonophore's notifications (for the Settings window).
    static func isBlocked() async -> Bool {
        guard !testMode else { return false }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .denied
    }
}
