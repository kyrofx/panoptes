import CoreLocation
import Observation
import UserNotifications

/// "Remind me to get off at <stop>". Fires once, about one stop before the destination.
nonisolated struct GetOffReminder: Codable, Hashable, Sendable {
    let stopID: String
    let stopName: String
    let routeID: String?
    /// The stop before the destination on the route, when known. Reaching it also fires.
    let previousStopID: String?
    let createdAt: Date
    /// False while the user is still within the alert distance of the stop when it was set;
    /// it arms once they're farther away, so it doesn't fire the moment it's created.
    var isArmed: Bool
    /// When "Your stop is next" was sent. The reminder stays after that, as the ride's
    /// destination, until the ride ends or the user is well past the stop. Optional so reminders
    /// stored before it existed still decode.
    var notifiedAt: Date?
    /// The user came within `getOffDistance` of the stop after the notification. Only then does
    /// moving away mean they passed it: the stop before can be farther than that.
    var approachedAfterNotifying: Bool?
}

/// "Remind me when to leave" for one departure from a stop.
nonisolated struct DepartureReminder: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let stopID: String
    let stopName: String
    let routeID: String
    let patternName: String
    var departure: Date
    var walkTime: TimeInterval
    var notifyAt: Date
}

/// Get-off and departure reminders. Both are local notifications and stored on this device.
/// Get-off reminders use location fixes, not CLMonitor: GeofenceService owns the app's
/// ~20 monitored regions.
@Observable
final class TransitReminders {
    private(set) var getOff: GetOffReminder? = TransitReminders.load(GetOffReminder.self, key: "transit.getOff") {
        didSet {
            Self.store(getOff, key: "transit.getOff")
            onGetOffChange?()
        }
    }
    /// Called after the get-off reminder is set, changed or cleared (the ride Live Activity).
    @ObservationIgnored var onGetOffChange: (() -> Void)?
    private(set) var departures: [DepartureReminder] =
        TransitReminders.load([DepartureReminder].self, key: "transit.departureReminders") ?? []
    {
        didSet { Self.store(departures, key: "transit.departureReminders") }
    }

    /// Fire the get-off reminder this far from the destination stop...
    static let getOffDistance: CLLocationDistance = 300
    /// ...or this close to the stop before it.
    static let previousStopRadius: CLLocationDistance = 40
    /// After notifying and coming close, forget the reminder once this far from the stop (got
    /// off and walked away, or rode past it)...
    nonisolated static let passedDistance: CLLocationDistance = 500
    /// ...or this long after notifying, whatever happened.
    nonisolated static let notifiedLifetime: TimeInterval = 30 * 60
    /// A reminder that never fired is forgotten after this long (no bus taken). Until then it keeps
    /// full-accuracy location running, also while Panoptes is closed.
    nonisolated static let unnotifiedLifetime: TimeInterval = 90 * 60
    /// Spare time added to the walk before a departure.
    static let leaveBuffer: TimeInterval = 120

    private static let getOffID = "transit.getOff"
    private static func departureID(_ id: String) -> String { "transit.departure.\(id)" }

    init() {
        // Forget reminders that can no longer fire.
        if let getOff, Self.isExpired(getOff) { self.getOff = nil }
        departures.removeAll { $0.departure.timeIntervalSinceNow < -60 }
    }

    // MARK: Get off

    func setGetOff(at stop: BTStop, previousStop: BTStop?, routeID: String?, from location: CLLocation?) async {
        _ = await NotificationService.requestAuthorization()
        let distance = location.map { $0.distance(from: stop.location) } ?? .greatestFiniteMagnitude
        getOff = GetOffReminder(
            stopID: stop.id, stopName: stop.name, routeID: routeID,
            previousStopID: previousStop?.id, createdAt: .now,
            isArmed: distance > Self.getOffDistance + 50)
    }

    func cancelGetOff() {
        getOff = nil
    }

    /// The ride ended: a reminder that already notified has done its job.
    func rideEnded() {
        if getOff?.notifiedAt != nil { getOff = nil }
    }

    /// Checks a fix against the get-off reminder and notifies once.
    func checkGetOff(_ fix: CLLocation, stops: [String: BTStop]) {
        guard var reminder = getOff else { return }
        if Self.isExpired(reminder) {
            getOff = nil
            return
        }
        guard let stop = stops[reminder.stopID] else { return }
        guard fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 100 else { return }
        let distance = fix.distance(from: stop.location)
        if reminder.notifiedAt != nil {
            if Self.isDone(reminder, distance: distance) {
                getOff = nil
            } else if reminder.approachedAfterNotifying != true, distance <= Self.getOffDistance {
                reminder.approachedAfterNotifying = true
                getOff = reminder
            }
            return
        }
        if !reminder.isArmed {
            if distance > Self.getOffDistance + 50 {
                reminder.isArmed = true
                getOff = reminder
            }
            return
        }
        let previous = reminder.previousStopID.flatMap { stops[$0] }
        let nearPrevious = previous.map { fix.distance(from: $0.location) <= Self.previousStopRadius } ?? false
        guard distance <= Self.getOffDistance || nearPrevious else { return }
        // Loops pass close to a stop on the opposite leg (across the street). Moving away from
        // the direction the bus arrives from means this isn't the approach yet.
        if !nearPrevious, let previous, fix.course >= 0, fix.speed > 2,
            Geo.headingDifference(fix.course, previous.coordinate.bearing(to: stop.coordinate)) > 100
        {
            return
        }

        notifyGetOff()
    }

    /// Whether a reminder can no longer fire: it never did within `unnotifiedLifetime`, or it's older
    /// than three hours.
    nonisolated static func isExpired(_ reminder: GetOffReminder, now: Date = .now) -> Bool {
        let age = now.timeIntervalSince(reminder.createdAt)
        return age > 3 * 3600 || (reminder.notifiedAt == nil && age > unnotifiedLifetime)
    }

    /// Whether a reminder that already notified has done its job, `distance` meters from its stop.
    nonisolated static func isDone(_ reminder: GetOffReminder, distance: CLLocationDistance, now: Date = .now) -> Bool {
        guard let notifiedAt = reminder.notifiedAt else { return false }
        if now.timeIntervalSince(notifiedAt) > notifiedLifetime { return true }
        return reminder.approachedAfterNotifying == true && distance > passedDistance
    }

    /// Sends "Your stop is next" once. Called from location fixes (`checkGetOff`) and when the
    /// ridden bus's next stop becomes the destination (`TransitStore`), which also calls it with
    /// `atStop` if the bus reached the stop without one being sent.
    func notifyGetOff(atStop: Bool = false) {
        guard var reminder = getOff, reminder.notifiedAt == nil else { return }
        let content = UNMutableNotificationContent()
        content.title = atStop ? "You're at your stop" : "Your stop is next"
        content.body = "Get off at \(reminder.stopName). Press the stop button to request it."
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.getOffID, content: content, trigger: nil))
        reminder.notifiedAt = .now
        getOff = reminder
    }

    // MARK: Departures

    enum DepartureResult {
        /// Scheduled; notifies at `notifyAt`.
        case scheduled(DepartureReminder)
        /// Already time to go: the walk plus buffer is longer than the time left.
        case leaveNow(walkTime: TimeInterval)
        case departed
    }

    func reminder(for departure: BTDeparture, stopID: String) -> DepartureReminder? {
        departures.first {
            $0.stopID == stopID && $0.routeID == departure.routeID && $0.patternName == departure.patternName
                && abs($0.departure.timeIntervalSince(departure.time)) < 5 * 60
        }
    }

    /// Schedules a notification at departure time minus the walk to the stop (MapKit walking ETA)
    /// minus `leaveBuffer`.
    func addDeparture(_ departure: BTDeparture, at stop: BTStop, from location: CLLocation?) async -> DepartureResult {
        guard departure.time.timeIntervalSinceNow > 0 else { return .departed }
        _ = await NotificationService.requestAuthorization()
        let walk = await Directions.walkingTime(from: location, to: stop.coordinate) ?? 0
        let notifyAt = departure.time.addingTimeInterval(-walk - Self.leaveBuffer)
        guard notifyAt.timeIntervalSinceNow > 30 else { return .leaveNow(walkTime: walk) }

        let reminder = DepartureReminder(
            id: "\(stop.id)-\(departure.routeID)-\(Int(departure.time.timeIntervalSince1970))",
            stopID: stop.id, stopName: stop.name, routeID: departure.routeID, patternName: departure.patternName,
            departure: departure.time, walkTime: walk, notifyAt: notifyAt
        )
        departures.removeAll { $0.id == reminder.id }
        departures.append(reminder)
        departures.sort { $0.departure < $1.departure }
        schedule(reminder)
        return .scheduled(reminder)
    }

    func removeDeparture(id: String) {
        departures.removeAll { $0.id == id }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.departureID(id)])
    }

    /// Re-plans a reminder after the prediction or the walk changed (the app became active).
    func update(_ id: String, departure: Date, walkTime: TimeInterval) {
        guard let index = departures.firstIndex(where: { $0.id == id }) else { return }
        var reminder = departures[index]
        if departure.timeIntervalSinceNow < -60 {
            removeDeparture(id: id)
            return
        }
        let alreadyNotified = reminder.notifyAt.timeIntervalSinceNow <= 0
        reminder.departure = departure
        reminder.walkTime = walkTime
        reminder.notifyAt = departure.addingTimeInterval(-walkTime - Self.leaveBuffer)
        departures[index] = reminder
        if reminder.notifyAt.timeIntervalSinceNow > 5 {
            schedule(reminder)
        } else if !alreadyNotified {
            // The bus is earlier, or the walk longer, than planned: it's time to go now.
            schedule(reminder, immediately: true)
        }
    }

    private func schedule(_ reminder: DepartureReminder, immediately: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = "Time to leave for the \(reminder.routeID)"
        let time = reminder.departure.formatted(date: .omitted, time: .shortened)
        content.body = "Walk \(reminder.walkTime.travelTimeText) to \(reminder.stopName). The bus leaves at \(time)."
        content.sound = .default
        let interval = max(1, immediately ? 1 : reminder.notifyAt.timeIntervalSinceNow)
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        // Same identifier: re-adding replaces the pending notification.
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(
                identifier: Self.departureID(reminder.id), content: content, trigger: trigger))
    }

    // MARK: Storage

    private static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func store<T: Encodable>(_ value: T?, key: String) {
        if let value, let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}
