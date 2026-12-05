import UserNotifications

/// Local notifications, their actions, and taps on them.
enum NotificationService {
    /// Without a delegate, iOS drops notifications posted while the app is open.
    private static let delegate = ForegroundPresenter()

    /// Categories decide which buttons a notification offers.
    enum Category: String {
        case locationRequest = "LOCATION_REQUEST"
        case etaRequest = "ETA_REQUEST"
        case ping = "PING"
        case eta = "ETA"
        case checkIn = "CHECK_IN"
        case safetyAlert = "SAFETY_ALERT"
        case crash = "CRASH"
        case talk = "TALK"
    }

    enum Action {
        static let sendLocation = "SEND_LOCATION"
        static let shareETA = "SHARE_ETA"
        static let confirmCheckIn = "CONFIRM_CHECK_IN"
        static let imOK = "IM_OK"
        static let open = UNNotificationDefaultActionIdentifier
    }

    /// A tap on a notification or one of its buttons. `info` carries ids such as `userId`.
    struct Response: Sendable {
        let category: String
        let action: String
        let info: [String: String]
    }

    /// Set by AppModel. Responses that arrive before it is set are kept until it is.
    static var onResponse: ((Response) -> Void)? {
        didSet {
            guard let onResponse else { return }
            pending.forEach(onResponse)
            pending.removeAll()
        }
    }

    private static var pending: [Response] = []

    static func configure() {
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Category.locationRequest.rawValue,
                actions: [
                    UNNotificationAction(
                        identifier: Action.sendLocation, title: "Send My Location",
                        icon: UNNotificationActionIcon(systemImageName: "location.fill"))
                ], intentIdentifiers: []),
            UNNotificationCategory(
                identifier: Category.etaRequest.rawValue,
                actions: [
                    UNNotificationAction(
                        identifier: Action.shareETA, title: "Share ETA", options: [.foreground],
                        icon: UNNotificationActionIcon(systemImageName: "clock.fill"))
                ], intentIdentifiers: []),
            UNNotificationCategory(
                identifier: Category.checkIn.rawValue,
                actions: [
                    UNNotificationAction(
                        identifier: Action.confirmCheckIn, title: "I'm OK",
                        icon: UNNotificationActionIcon(systemImageName: "checkmark.circle.fill"))
                ], intentIdentifiers: []),
            UNNotificationCategory(
                identifier: Category.crash.rawValue,
                actions: [
                    UNNotificationAction(
                        identifier: Action.imOK, title: "I'm OK, Cancel Alert",
                        icon: UNNotificationActionIcon(systemImageName: "checkmark.circle.fill"))
                ], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.ping.rawValue, actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.eta.rawValue, actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.safetyAlert.rawValue, actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.talk.rawValue, actions: [], intentIdentifiers: []),
        ])
    }

    static func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    static func post(
        title: String,
        body: String,
        identifier: String = UUID().uuidString,
        category: Category? = nil,
        info: [String: String] = [:],
        timeSensitive: Bool = false,
        at date: Date? = nil
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let category { content.categoryIdentifier = category.rawValue }
        content.userInfo = info
        // Breaks through Focus. Needs the time-sensitive entitlement; without it iOS
        // delivers the notification at the normal level.
        if timeSensitive { content.interruptionLevel = .timeSensitive }
        var trigger: UNNotificationTrigger?
        if let date, date.timeIntervalSinceNow > 1 {
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: date.timeIntervalSinceNow, repeats: false)
        }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request)
    }

    static func cancel(_ identifiers: [String]) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    fileprivate static func deliver(_ response: Response) {
        if let onResponse { onResponse(response) } else { pending.append(response) }
    }
}

/// Shows banners while the app is in the foreground too, and forwards taps and actions.
nonisolated private final class ForegroundPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        var info: [String: String] = [:]
        for (key, value) in content.userInfo {
            if let key = key as? String, let value = value as? String { info[key] = value }
        }
        let item = NotificationService.Response(
            category: content.categoryIdentifier, action: response.actionIdentifier, info: info
        )
        await MainActor.run { NotificationService.deliver(item) }
    }
}
