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
        didSet { Self.store(getOff, key: "transit.getOff") }
    }
    private(set) var departures: [DepartureReminder] =
        TransitReminders.load([DepartureReminder].self, key: "transit.departureReminders") ?? []
    {
        didSet { Self.store(departures, key: "transit.departureReminders") }
    }

    /// Fire the get-off reminder this far from the destination stop...
    static let getOffDistance: CLLocationDistance = 300
    /// ...or this close to the stop before it.
    static let previousStopRadius: CLLocationDistance = 40
    /// Spare time added to the walk before a departure.
    static let leaveBuffer: TimeInterval = 120

    private static let getOffID = "transit.getOff"
    private static func departureID(_ id: String) -> String { "transit.departure.\(id)" }

    init() {
        // Forget reminders that can no longer fire.
        if let getOff, getOff.createdAt.timeIntervalSinceNow < -3 * 3600 { self.getOff = nil }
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

    /// Checks a fix against the get-off reminder and notifies once.
    func checkGetOff(_ fix: CLLocation, stops: [String: BTStop]) {
        guard var reminder = getOff, let stop = stops[reminder.stopID] else { return }
        if reminder.createdAt.timeIntervalSinceNow < -3 * 3600 {
            getOff = nil
            return
        }
        guard fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 100 else { return }
        let distance = fix.distance(from: stop.location)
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

        let content = UNMutableNotificationContent()
        content.title = "Get off at \(reminder.stopName)"
        content.body = "Your stop is next. Press the stop button to request it."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.getOffID, content: content, trigger: nil))
        getOff = nil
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
