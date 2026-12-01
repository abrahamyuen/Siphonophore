import SwiftUI
import UserNotifications

@main
struct SiphonophoreApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Siphonophore", id: "main") {
            ContentView()
                .environment(appDelegate.model)
                .tint(Theme.accent)
        }
        .defaultSize(width: 1200, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appInfo) { AboutCommand() }
            CommandGroup(after: .appInfo) { CheckForUpdatesCommand() }
        }

        Window("About Siphonophore", id: "about") {
            AboutView()
                .tint(Theme.accent)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)

        Settings {
            SettingsView()
                .tint(Theme.accent)
        }
    }
}

/// Handles quitting (stop copying cleanly and save the queue first) and notifications.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["SIPHON_SNAPSHOT"] == nil {
            UNUserNotificationCenter.current().delegate = self
        }
        Updater.shared.startAutomaticChecks()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.prepareToQuit()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if !model.quitting { model.saveNow(immediately: true) }
    }

    /// Show notifications even while Siphonophore is the app in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}
