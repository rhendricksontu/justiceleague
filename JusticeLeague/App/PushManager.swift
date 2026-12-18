import UIKit
import UserNotifications

// Owns remote-notification registration and uploads the APNs device token to
// the backend (device_tokens) once the member is signed in. Push alerts for new
// chat messages are sent server-side by the `send-push` edge function.
@MainActor
final class PushManager: NSObject {
    static let shared = PushManager()

    private var deviceToken: String?
    private var signedIn = false

    // Called after a successful sign-in / session restore.
    func onSignIn() async {
        signedIn = true
        await requestAuthorizationAndRegister()
        await uploadTokenIfReady()
    }

    func onSignOut() {
        signedIn = false
    }

    // The AppDelegate hands us the token string from APNs.
    func didRegister(token: String) {
        deviceToken = token
        Task { await uploadTokenIfReady() }
    }

    private func requestAuthorizationAndRegister() async {
        #if DEBUG
        if ProcessInfo.processInfo.environment["NO_PUSH_PROMPT"] != nil { return }
        #endif
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard granted else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    private func uploadTokenIfReady() async {
        guard signedIn, let token = deviceToken else { return }
        try? await TriviaService.registerDeviceToken(token)
    }
}

// UIKit app delegate, bridged into SwiftUI via @UIApplicationDelegateAdaptor.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        configureBarAppearance()
        return true
    }

    // Keep the tab bar's material background always visible, not just when
    // content scrolls behind it. By default the scroll-edge appearance is
    // transparent, so the bar blends into the sand background at rest; making it
    // match the standard appearance keeps the background persistent.
    private func configureBarAppearance() {
        let tabBar = UITabBarAppearance()
        tabBar.configureWithDefaultBackground()
        UITabBar.appearance().standardAppearance = tabBar
        UITabBar.appearance().scrollEdgeAppearance = tabBar
    }

    // The app is portrait-only except while the full-screen media viewer is up,
    // which opens the gate so photos/videos can rotate with the device.
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationGate.allowsAllOrientations ? .allButUpsideDown : .portrait
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in PushManager.shared.didRegister(token: hex) }
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // Simulator / no-entitlement builds land here; nothing to do.
    }

    // Show banners even when the app is in the foreground — except a Comms message
    // that arrives while the member is already reading Comms. In that case the
    // message is appearing live in the open chat, so a banner + sound would just be
    // a redundant second alert. Trivia/event notifications still alert normally.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        let isComms = notification.request.content.threadIdentifier == "league-comms"
        let readingComms = await MainActor.run { AppFocus.isViewingComms }
        if isComms && readingComms { return [] }
        return [.banner, .sound, .badge]
    }

    // Tapping a notification: if it carries a `route`, jump to that tab.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let userInfo = response.notification.request.content.userInfo
        guard let route = userInfo["route"] as? String else { return }
        await MainActor.run { PushRouter.shared.pendingRoute = route }
    }
}

// Carries the tab a tapped push wants to open, from the UIKit delegate into the
// SwiftUI tab view (which applies it and clears it).
@MainActor
final class PushRouter: ObservableObject {
    static let shared = PushRouter()
    @Published var pendingRoute: String?
}

// Whether the member is actively looking at the Comms tab (app foregrounded +
// Comms selected). Read by the notification delegate to avoid double-notifying
// for a message that's already showing up live in the open chat.
@MainActor
enum AppFocus {
    static var isViewingComms = false
}

// Gate that lets specific screens (the full-screen media viewer) opt into
// rotation while the rest of the app stays portrait.
@MainActor
enum OrientationGate {
    static var allowsAllOrientations = false

    // Ask UIKit to re-query supported orientations; force back to portrait when
    // leaving the screen that allowed rotation.
    static func refresh(forcePortrait: Bool) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else { return }
        if forcePortrait {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}
