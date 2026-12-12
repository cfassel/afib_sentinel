import SwiftUI
import UserNotifications

@main
struct AFibSentinelApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model.session)
                .environment(model.ble)
                .environment(model.alarms)
                .environment(model.settings)
                .preferredColorScheme(.dark)
        }
    }
}

@Observable
final class AppModel {
    let settings = SettingsStore()
    let ble = PolarH10Client()
    let alarms = AlarmController()
    let session: NightSession

    init() {
        session = NightSession(ble: ble, alarms: alarms, settings: settings)
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // The alarm's lock-screen notice is redundant while the alarm screen is on show.
        notification.request.identifier == "alarm" ? [] : [.banner, .list, .sound]
    }
}
