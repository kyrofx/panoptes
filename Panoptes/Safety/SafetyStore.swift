import CoreLocation
import CoreMotion
import MapKit
import Observation
import UIKit

/// A phone contact who gets SOS text messages (they don't need Panoptes).
nonisolated struct PhoneContact: Codable, Hashable, Identifiable, Sendable {
    var name: String
    var number: String
    var id: String { number }
}

/// SOS, check-in timers, trip monitoring, battery and crash alerts, and alerts about others.
@Observable
final class SafetyStore {
    // MARK: Settings (this device)

    /// Panoptes users who receive SOS, check-in, trip and battery alerts. Empty = everyone in my circles.
    var contactIDs: [String] = UserDefaults.standard.stringArray(forKey: "safety.contacts") ?? [] {
        didSet {
            UserDefaults.standard.set(contactIDs, forKey: "safety.contacts")
            syncPreferences()
        }
    }
    var phoneContacts: [PhoneContact] = Keychain.load([PhoneContact].self, for: "safety.phoneContacts") ?? [] {
        didSet { try? Keychain.save(phoneContacts, for: "safety.phoneContacts") }
    }
    var emergencyInfo: EmergencyInfo = Keychain.load(EmergencyInfo.self, for: "safety.emergencyInfo") ?? EmergencyInfo() {
        didSet { try? Keychain.save(emergencyInfo, for: "safety.emergencyInfo") }
    }
    var shareEmergencyInfo: Bool = UserDefaults.standard.object(forKey: "safety.shareInfo") as? Bool ?? true {
        didSet { UserDefaults.standard.set(shareEmergencyInfo, forKey: "safety.shareInfo") }
    }
    var lowBatteryAlerts: Bool = UserDefaults.standard.object(forKey: "safety.lowBattery") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(lowBatteryAlerts, forKey: "safety.lowBattery")
            syncPreferences()
        }
    }
    var connectivityAlerts: Bool = UserDefaults.standard.bool(forKey: "safety.connectivity") {
        didSet {
            UserDefaults.standard.set(connectivityAlerts, forKey: "safety.connectivity")
            syncPreferences()
        }
    }
    /// Experimental. Off by default.
    var crashDetection: Bool = UserDefaults.standard.bool(forKey: "safety.crash") {
        didSet {
            UserDefaults.standard.set(crashDetection, forKey: "safety.crash")
            if !crashDetection { stopCrashSensor() }
        }
    }

    // MARK: Live state

    private(set) var sosID: String?
    private(set) var sosStartedAt: Date?
    private(set) var isStartingSOS = false
    private(set) var checkIn: CheckIn?
    private(set) var trip: Trip?
    private(set) var tripRoute: [CLLocationCoordinate2D] = []
    private(set) var tripStatus: String?
    /// Set while the "did you crash?" countdown runs.
    private(set) var crashDeadline: Date?
    /// Alerts about other people from the last day, newest first.
    private(set) var alerts: [SafetyAlert] = []
    var lastError: String?

    @ObservationIgnored private let backend: PanoptesBackend
    @ObservationIgnored private let circles: CircleStore
    @ObservationIgnored private let location: LocationService
    @ObservationIgnored private var lastBatteryAlert = UserDefaults.standard.object(forKey: "safety.lastBatteryAlert") as? Date
    @ObservationIgnored private var tripFlags: Set<TripEventReport.Kind> = []
    @ObservationIgnored private var stillSince: (date: Date, location: CLLocation)?
    @ObservationIgnored private var motion: CMMotionManager?
    @ObservationIgnored private var lastFastFix: Date?
    @ObservationIgnored private var impactAt: Date?
    @ObservationIgnored private var crashTask: Task<Void, Never>?

    init(backend: PanoptesBackend, circles: CircleStore, location: LocationService) {
        self.backend = backend
        self.circles = circles
        self.location = location
        if let data = UserDefaults.standard.data(forKey: "safety.checkIn") {
            checkIn = try? JSONDecoder().decode(CheckIn.self, from: data)
        }
        if let data = UserDefaults.standard.data(forKey: "safety.trip") {
            trip = try? JSONDecoder().decode(Trip.self, from: data)
            if trip != nil { Task { await loadTripRoute() } }
        }
        if let checkIn, checkIn.deadline.timeIntervalSinceNow < -3600 { self.checkIn = nil }
    }

    /// Who alerts go to: the chosen contacts, or everyone in my circles if none are chosen.
    var recipients: [String] {
        contactIDs.isEmpty ? circles.everyone.map(\.id) : contactIDs.filter { id in circles.member(id: id) != nil }
    }

    var isSOSActive: Bool { sosID != nil }

    func syncPreferences() {
        let preferences = SafetyPreferences(
            contacts: recipients, lowBatteryAlerts: lowBatteryAlerts, connectivityAlerts: connectivityAlerts)
        Task { try? await backend.updateSafety(preferences) }
    }

    // MARK: SOS

    func startSOS() async {
        guard sosID == nil, !isStartingSOS else { return }
        isStartingSOS = true
        defer { isStartingSOS = false }
        let fix = location.location
        let freshFix = await location.requestFreshLocation() ?? fix
        do {
            let id = try await backend.startSOS(
                SOSRequest(
                    latitude: freshFix?.coordinate.latitude ?? 0,
                    longitude: freshFix?.coordinate.longitude ?? 0,
                    horizontalAccuracy: freshFix?.horizontalAccuracy ?? -1,
                    timestamp: freshFix?.timestamp ?? .now,
                    contacts: recipients,
                    emergencyInfo: shareEmergencyInfo && !emergencyInfo.isEmpty ? emergencyInfo : nil
                ))
            sosID = id
            sosStartedAt = .now
            lastError = nil
        } catch {
            lastError = "Couldn't reach the Panoptes server. Call 911 or text your contacts."
        }
    }

    func endSOS() async {
        guard let id = sosID else { return }
        sosID = nil
        sosStartedAt = nil
        try? await backend.endSOS(id: id)
    }

    /// Text for the SOS message to phone contacts.
    func sosMessage() -> String {
        var text = "SOS from \(emergencyInfo.fullName.nonEmpty ?? "me"): I need help."
        if let fix = location.location {
            let lat = String(format: "%.5f", fix.coordinate.latitude)
            let lon = String(format: "%.5f", fix.coordinate.longitude)
            text += " My location: https://maps.apple.com/?ll=\(lat),\(lon)&q=SOS"
        }
        return text
    }

    // MARK: Check-in

    func startCheckIn(minutes: Int) async {
        let deadline = Date.now.addingTimeInterval(TimeInterval(minutes * 60))
        do {
            let created = try await backend.startCheckIn(CheckInRequest(deadline: deadline, contacts: recipients, tripId: trip?.id))
            setCheckIn(created)
            scheduleCheckInReminders(created)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func confirmCheckIn() async {
        guard let current = checkIn else { return }
        setCheckIn(nil)
        NotificationService.cancel(["checkin.soon.\(current.id)", "checkin.due.\(current.id)"])
        try? await backend.confirmCheckIn(id: current.id)
    }

    /// Pushes the deadline out by `minutes`.
    func extendCheckIn(minutes: Int) async {
        guard checkIn != nil else { return }
        await confirmCheckIn()
        await startCheckIn(minutes: minutes)
    }

    private func setCheckIn(_ value: CheckIn?) {
        checkIn = value
        UserDefaults.standard.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: "safety.checkIn")
    }

    private func scheduleCheckInReminders(_ checkIn: CheckIn) {
        if checkIn.deadline.timeIntervalSinceNow > 6 * 60 {
            NotificationService.post(
                title: "Check in soon", body: "Your check-in is due in 5 minutes.",
                identifier: "checkin.soon.\(checkIn.id)", category: .checkIn,
                timeSensitive: true, at: checkIn.deadline.addingTimeInterval(-300))
        }
        NotificationService.post(
            title: "Check in now", body: "Your contacts will be alerted if you don't check in.",
            identifier: "checkin.due.\(checkIn.id)", category: .checkIn,
            timeSensitive: true, at: checkIn.deadline)
    }

    // MARK: Trip monitoring

    func startTrip(to destination: PickedPlace, mode: TravelMode) async {
        let request = MKDirections.Request()
        request.source = .forCurrentLocation()
        request.destination = MKMapItem(
            location: CLLocation(latitude: destination.latitude, longitude: destination.longitude), address: nil)
        request.transportType = mode == .driving ? .automobile : (mode == .cycling ? .cycling : .walking)
        let route = try? await MKDirections(request: request).calculate().routes.first
        var duration = route?.expectedTravelTime
        if duration == nil {
            duration = await CommsStore.travelTime(from: location.location, to: destination.coordinate, mode: mode)
        }
        do {
            let created = try await backend.startTrip(
                TripRequest(
                    destinationName: destination.name, latitude: destination.latitude, longitude: destination.longitude,
                    expectedArrival: .now.addingTimeInterval(duration ?? 1800), mode: mode, watchers: recipients
                ))
            setTrip(created)
            tripRoute = route.map { Self.coordinates(of: $0.polyline) } ?? []
            tripFlags = []
            stillSince = nil
            tripStatus = "On track"
        } catch {
            lastError = error.localizedDescription
        }
    }

    func endTrip(arrived: Bool = false) async {
        guard let current = trip else { return }
        setTrip(nil)
        tripRoute = []
        tripStatus = nil
        let fix = location.location
        try? await backend.sendTripEvent(
            id: current.id,
            TripEventReport(
                kind: arrived ? .arrived : .ended, latitude: fix?.coordinate.latitude ?? current.latitude,
                longitude: fix?.coordinate.longitude ?? current.longitude, timestamp: .now
            ))
    }

    private func setTrip(_ value: Trip?) {
        trip = value
        UserDefaults.standard.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: "safety.trip")
    }

    private func loadTripRoute() async {
        guard let trip else { return }
        let request = MKDirections.Request()
        request.source = .forCurrentLocation()
        request.destination = MKMapItem(location: CLLocation(latitude: trip.latitude, longitude: trip.longitude), address: nil)
        request.transportType = trip.mode == .driving ? .automobile : (trip.mode == .cycling ? .cycling : .walking)
        if let route = try? await MKDirections(request: request).calculate().routes.first {
            tripRoute = Self.coordinates(of: route.polyline)
        }
        tripStatus = "On track"
    }

    private func checkTrip(_ fix: CLLocation) {
        guard let current = trip else { return }
        let destination = CLLocation(latitude: current.latitude, longitude: current.longitude)

        if fix.distance(from: destination) < 100 {
            Task {
                await endTrip(arrived: true)
                NotificationService.post(title: "You've arrived", body: "Your watchers were told you reached \(current.destinationName).")
            }
            return
        }

        // Off the planned route by more than 400 m.
        if !tripRoute.isEmpty {
            let off = Self.distance(from: fix.coordinate, toPolyline: tripRoute) > 400
            report(
                .deviation, when: off, fix: fix, trip: current,
                notify: ("Off your route?", "Your watchers were told you left the planned route."))
            tripStatus = off ? "Off route" : (tripFlags.contains(.late) ? "Running late" : "On track")
        }

        // Not moving for 10 minutes, away from the destination.
        if let still = stillSince, fix.distance(from: still.location) < 50 {
            report(
                .stationary, when: Date.now.timeIntervalSince(still.date) > 600, fix: fix, trip: current,
                notify: ("Stopped for a while", "Your watchers were told you haven't moved in 10 minutes."))
        } else {
            stillSince = (.now, fix)
            tripFlags.remove(.stationary)
        }

        // Well past the expected arrival.
        let grace = max(600, current.expectedArrival.timeIntervalSince(current.startedAt) * 0.25)
        report(
            .late, when: Date.now.timeIntervalSince(current.expectedArrival) > grace, fix: fix, trip: current,
            notify: ("Running late", "Your watchers were told you haven't arrived yet."))
    }

    /// Sends a trip event once each time `condition` becomes true.
    private func report(_ kind: TripEventReport.Kind, when condition: Bool, fix: CLLocation, trip: Trip, notify: (String, String)) {
        if !condition {
            if kind == .deviation { tripFlags.remove(kind) }
            return
        }
        guard !tripFlags.contains(kind) else { return }
        tripFlags.insert(kind)
        NotificationService.post(title: notify.0, body: notify.1, timeSensitive: true)
        Task {
            try? await backend.sendTripEvent(
                id: trip.id,
                TripEventReport(
                    kind: kind, latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude, timestamp: .now
                ))
        }
    }

    static func coordinates(of polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        var coordinates = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: polyline.pointCount)
        polyline.getCoordinates(&coordinates, range: NSRange(location: 0, length: polyline.pointCount))
        return coordinates
    }

    /// Shortest distance in meters from a point to a polyline.
    static func distance(from point: CLLocationCoordinate2D, toPolyline line: [CLLocationCoordinate2D]) -> CLLocationDistance {
        guard line.count > 1 else {
            return line.first.map {
                CLLocation(latitude: $0.latitude, longitude: $0.longitude)
                    .distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude))
            } ?? .infinity
        }
        let p = MKMapPoint(point)
        var best = Double.infinity
        for (a, b) in zip(line, line.dropFirst()) {
            let a = MKMapPoint(a)
            let b = MKMapPoint(b)
            let dx = b.x - a.x
            let dy = b.y - a.y
            let lengthSquared = dx * dx + dy * dy
            let t = lengthSquared == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared))
            let closest = MKMapPoint(x: a.x + t * dx, y: a.y + t * dy)
            best = min(best, p.distance(to: closest))
        }
        return best
    }

    // MARK: Battery

    /// Alerts contacts once when the battery drops to 10% or below while unplugged.
    func batteryChanged(level: Double?, state: BatteryState) {
        guard lowBatteryAlerts, let level, level <= 0.10, state == .unplugged else { return }
        if let last = lastBatteryAlert, Date.now.timeIntervalSince(last) < 6 * 3600 { return }
        lastBatteryAlert = .now
        UserDefaults.standard.set(Date.now, forKey: "safety.lastBatteryAlert")
        let fix = location.location
        Task {
            try? await backend.sendAlert(
                AlertReport(
                    kind: .lowBattery, latitude: fix?.coordinate.latitude, longitude: fix?.coordinate.longitude,
                    batteryLevel: level, timestamp: .now
                ))
        }
    }

    // MARK: Crash detection (experimental)

    /// The accelerometer only runs while moving at driving speed, to save battery.
    private func updateCrashSensor(_ fix: CLLocation) {
        guard crashDetection else { return }
        if fix.speed > 7 { lastFastFix = .now }
        let driving = lastFastFix.map { Date.now.timeIntervalSince($0) < 300 } ?? false
        if driving, motion == nil {
            let manager = CMMotionManager()
            guard manager.isDeviceMotionAvailable else { return }
            manager.deviceMotionUpdateInterval = 1.0 / 50
            manager.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
                guard let data else { return }
                let a = data.userAcceleration
                let g = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
                if g > 4 { MainActor.assumeIsolated { self?.impactAt = .now } }
            }
            motion = manager
        } else if !driving {
            stopCrashSensor()
        }
        // A hard impact at speed followed by a stop within a minute.
        if let impact = impactAt, crashDeadline == nil {
            if Date.now.timeIntervalSince(impact) > 60 {
                impactAt = nil
            } else if fix.speed >= 0, fix.speed < 1.5 {
                impactAt = nil
                beginCrashCountdown()
            }
        }
    }

    private func stopCrashSensor() {
        motion?.stopDeviceMotionUpdates()
        motion = nil
    }

    func beginCrashCountdown() {
        let deadline = Date.now.addingTimeInterval(30)
        crashDeadline = deadline
        NotificationService.post(
            title: "Were you in a crash?",
            body: "Your contacts will be alerted in 30 seconds unless you respond.",
            identifier: "crash.check", category: .crash, timeSensitive: true)
        crashTask = Task {
            try? await Task.sleep(until: .now + .seconds(30))
            guard !Task.isCancelled, crashDeadline == deadline else { return }
            crashDeadline = nil
            let fix = location.location
            try? await backend.sendAlert(
                AlertReport(
                    kind: .crash, latitude: fix?.coordinate.latitude,
                    longitude: fix?.coordinate.longitude, batteryLevel: nil, timestamp: .now))
            NotificationService.post(
                title: "Your contacts were alerted",
                body: "They were told you may have been in a crash.", identifier: "crash.check")
        }
    }

    func cancelCrashCountdown() {
        crashTask?.cancel()
        crashTask = nil
        crashDeadline = nil
        NotificationService.cancel(["crash.check"])
    }

    // MARK: Location updates

    func locationChanged(_ fix: CLLocation) {
        checkTrip(fix)
        updateCrashSensor(fix)
    }

    // MARK: Server events

    func handle(_ alert: SafetyAlert) {
        alerts.removeAll { $0.id == alert.id || $0.timestamp.timeIntervalSinceNow < -86400 }
        if alert.kind == .sosEnded {
            alerts.removeAll { $0.userId == alert.userId && $0.kind == .sos }
        }
        alerts.insert(alert, at: 0)
        let name = circles.name(of: alert.userId)
        let (title, body, urgent) = Self.describe(alert, name: name)
        NotificationService.post(
            title: title, body: body, category: .safetyAlert,
            info: ["userId": alert.userId, "alertId": alert.id], timeSensitive: urgent)
    }

    /// People with an SOS that hasn't ended.
    var activeSOSAlerts: [SafetyAlert] {
        alerts.filter { $0.kind == .sos }
    }

    static func describe(_ alert: SafetyAlert, name: String) -> (title: String, body: String, urgent: Bool) {
        let place = alert.destinationName.map { " to \($0)" } ?? ""
        switch alert.kind {
        case .sos: return ("SOS from \(name)", "\(name) needs help. Tap to see where they are.", true)
        case .sosEnded: return ("\(name) is safe", "\(name) ended their SOS.", false)
        case .checkInMissed: return ("\(name) missed a check-in", "They haven't checked in. Tap to see their last location.", true)
        case .lowBattery:
            let level = alert.batteryLevel.map { " (\(Int($0 * 100))%)" } ?? ""
            return ("\(name)'s battery is low\(level)", "Their location may stop updating soon.", false)
        case .offline: return ("\(name) went offline", "Their phone hasn't reported in a while.", false)
        case .crash: return ("\(name) may have been in a crash", "Their phone detected a crash. Tap to see where they are.", true)
        case .tripStarted: return ("\(name) started a trip\(place)", "You'll be told if anything looks wrong.", false)
        case .tripDeviation: return ("\(name) left their route", "On their trip\(place).", true)
        case .tripStationary: return ("\(name) stopped moving", "On their trip\(place), for 10 minutes.", true)
        case .tripLate: return ("\(name) is running late", "They haven't arrived\(place) yet.", true)
        case .tripArrived: return ("\(name) arrived", "They reached\(place.isEmpty ? " their destination" : place).", false)
        case .tripEnded: return ("\(name) ended their trip", "Trip\(place) ended before arriving.", false)
        }
    }
}
