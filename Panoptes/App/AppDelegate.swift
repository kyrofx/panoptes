import UIKit

/// Push tokens and the hooks that act on remote pushes.
enum PushRegistrar {
    static var apnsToken: String? {
        get { UserDefaults.standard.string(forKey: "push.apnsToken") }
        set { UserDefaults.standard.set(newValue, forKey: "push.apnsToken") }
    }
    /// Push to Talk token, set by TalkService once a channel is joined and cleared when it leaves.
    static var pttToken: String? {
        get { UserDefaults.standard.string(forKey: "push.pttToken") }
        set { UserDefaults.standard.set(newValue, forKey: "push.pttToken") }
    }

    static var environment: String {
        #if DEBUG
        "development"
        #else
        "production"
        #endif
    }

    /// Set by AppModel: a new APNs token to register with the server.
    static var onToken: ((String) -> Void)?
    /// Set by AppModel: handles a silent push. `info` holds the push's string fields.
    static var onRemoteNotification: (([String: String]) async -> Void)?
}

/// UIKit entry points SwiftUI doesn't offer: APNs registration and silent pushes.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        guard token != PushRegistrar.apnsToken else { return }
        PushRegistrar.apnsToken = token
        PushRegistrar.onToken?(token)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        // Expected without a development team or on some simulators; pushes are optional.
    }

    /// Silent pushes from the server: `type` is `location_request` or `find_device`.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        var info: [String: String] = [:]
        for (key, value) in userInfo {
            if let key = key as? String, let value = value as? String { info[key] = value }
        }
        guard info["type"] != nil, let handler = PushRegistrar.onRemoteNotification else { return .noData }
        await handler(info)
        return .newData
    }
}
