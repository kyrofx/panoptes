import CoreLocation
import Observation
import UIKit

/// Circles, their members' live locations, and publishing this device's location.
@Observable
final class CircleStore {
    private(set) var circles: [SharingCircle] = []
    private(set) var locations: [String: LocationReport] = [:]
    private(set) var isConnected = false
    private(set) var isLoading = false
    private(set) var lastError: String?
    var selectedCircleID: String? {
        didSet { UserDefaults.standard.set(selectedCircleID, forKey: "circles.selected") }
    }

    /// Master switch from the Me tab. Off = nothing is sent to any circle.
    var isSharingLocation: Bool = UserDefaults.standard.object(forKey: "sharing.enabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(isSharingLocation, forKey: "sharing.enabled") }
    }

    @ObservationIgnored let meID: String
    @ObservationIgnored private let backend: PanoptesBackend
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var lastSent: LocationReport?
    @ObservationIgnored var onPlaceEvent: ((PlaceEvent, String) -> Void)?
    /// Every event CircleStore doesn't handle itself (pings, safety, talk, ...).
    @ObservationIgnored var onOtherEvent: ((ServerEvent) -> Void)?

    init(backend: PanoptesBackend, meID: String) {
        self.backend = backend
        self.meID = meID
        selectedCircleID = UserDefaults.standard.string(forKey: "circles.selected")
    }

    var selectedCircle: SharingCircle? {
        circles.first { $0.id == selectedCircleID } ?? circles.first
    }

    /// Members of the selected circle other than me, people with a location first.
    var visibleMembers: [Member] {
        (selectedCircle?.members ?? [])
            .filter { $0.id != meID }
            .sorted { (locations[$0.id] != nil ? 0 : 1, $0.name) < (locations[$1.id] != nil ? 0 : 1, $1.name) }
    }

    func member(id: String) -> Member? {
        circles.lazy.flatMap(\.members).first { $0.id == id }
    }

    func name(of userID: String) -> String {
        member(id: userID)?.name ?? "Someone"
    }

    /// Whether `userID` can currently see my location through at least one circle.
    func isSharing(with userID: String) -> Bool {
        isSharingLocation && circles.contains { $0.isSharing && $0.members.contains { $0.id == userID } }
    }

    /// Everyone I share at least one circle with, except me, sorted by name.
    var everyone: [Member] {
        var seen = Set<String>()
        return circles.flatMap(\.members)
            .filter { $0.id != meID && seen.insert($0.id).inserted }
            .sorted { $0.name < $1.name }
    }

    // MARK: Lifecycle

    /// Opens the realtime connection (once) and loads circles. Safe to call repeatedly.
    func start() async {
        if eventsTask == nil {
            let stream = backend.connect()
            eventsTask = Task { [weak self] in
                for await event in stream {
                    self?.handle(event)
                }
            }
        }
        await refresh()
    }

    func stop() {
        eventsTask?.cancel()
        eventsTask = nil
        backend.disconnect()
        isConnected = false
    }

    func refresh() async {
        isLoading = true
        defer { isLoading = false }
        do {
            circles = try await backend.circles()
            if selectedCircle == nil || !circles.contains(where: { $0.id == selectedCircleID }) {
                selectedCircleID = circles.first?.id
            }
            for circle in circles {
                for item in try await backend.locations(circleID: circle.id) { merge(item) }
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func handle(_ event: ServerEvent) {
        switch event {
        case .location(let item):
            merge(item)
        case .placeEvent(let placeEvent):
            let name = member(id: placeEvent.userId)?.name ?? "Someone"
            onPlaceEvent?(placeEvent, name)
        case .circleUpdated(let circle):
            if let index = circles.firstIndex(where: { $0.id == circle.id }) {
                circles[index] = circle
            } else {
                circles.append(circle)
            }
        case .circleRemoved(let id):
            circles.removeAll { $0.id == id }
        case .connectionChanged(let connected):
            isConnected = connected
            if connected { lastSent = nil }
        default:
            onOtherEvent?(event)
        }
    }

    private func merge(_ item: MemberLocation) {
        guard item.userId != meID else { return }
        if let existing = locations[item.userId], existing.timestamp > item.location.timestamp { return }
        locations[item.userId] = item.location
    }

    // MARK: Publishing

    /// Sends this device's location if it changed enough. Uses HTTP in the background,
    /// where the WebSocket is suspended.
    /// `force` skips the change threshold, for answering "where are you?". During an SOS
    /// (`emergency`) every fix is sent, even with sharing off; the server forwards it to
    /// the SOS contacts.
    func publish(
        _ location: CLLocation, device: DeviceMonitor, activity: MotionActivity? = nil,
        force: Bool = false, emergency: Bool = false
    ) {
        guard emergency || (isSharingLocation && circles.contains(where: \.isSharing)) else { return }
        let report = LocationReport(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitude: location.verticalAccuracy >= 0 ? location.altitude : nil,
            horizontalAccuracy: location.horizontalAccuracy,
            verticalAccuracy: location.verticalAccuracy >= 0 ? location.verticalAccuracy : nil,
            speed: location.speed >= 0 ? location.speed : nil,
            course: location.course >= 0 ? location.course : nil,
            floor: location.floor?.level,
            timestamp: location.timestamp,
            batteryLevel: device.batteryLevel,
            batteryState: device.batteryState,
            activity: activity ?? device.activity,
            deviceId: Self.deviceID,
            deviceName: UIDevice.current.model
        )
        guard emergency || force || shouldSend(report) else { return }
        lastSent = report
        let inBackground = UIApplication.shared.applicationState == .background
        Task {
            try? await backend.report(report, preferHTTP: inBackground)
        }
    }

    private func shouldSend(_ report: LocationReport) -> Bool {
        guard let last = lastSent else { return true }
        let moved = report.clLocation.distance(from: last.clLocation)
        let elapsed = report.timestamp.timeIntervalSince(last.timestamp)
        return moved >= 10
            || elapsed >= 60
            || report.activity != last.activity
            || report.batteryState != last.batteryState
    }

    func sendPlaceEvent(_ report: PlaceEventReport) {
        guard isSharingLocation else { return }
        Task { try? await backend.sendPlaceEvent(report) }
    }

    // MARK: Circle management

    @discardableResult
    func createCircle(name: String) async throws -> SharingCircle {
        let circle = try await backend.createCircle(name: name)
        circles.append(circle)
        selectedCircleID = circle.id
        return circle
    }

    @discardableResult
    func join(code: String) async throws -> SharingCircle {
        let circle = try await backend.acceptInvite(code: code.trimmingCharacters(in: .whitespaces))
        if !circles.contains(where: { $0.id == circle.id }) { circles.append(circle) }
        selectedCircleID = circle.id
        await refresh()
        return circle
    }

    func invite(to circleID: String) async throws -> Invite {
        try await backend.createInvite(circleID: circleID)
    }

    func rename(_ circleID: String, to name: String) async throws {
        let updated = try await backend.renameCircle(id: circleID, name: name)
        if let index = circles.firstIndex(where: { $0.id == circleID }) { circles[index] = updated }
    }

    func leave(_ circleID: String) async throws {
        try await backend.leaveCircle(id: circleID)
        circles.removeAll { $0.id == circleID }
        if selectedCircleID == circleID { selectedCircleID = circles.first?.id }
    }

    func remove(memberID: String, from circleID: String) async throws {
        try await backend.removeMember(circleID: circleID, userID: memberID)
        if let index = circles.firstIndex(where: { $0.id == circleID }) {
            circles[index].members.removeAll { $0.id == memberID }
        }
    }

    func setSharing(_ enabled: Bool, in circleID: String) async throws {
        try await backend.setSharing(circleID: circleID, enabled: enabled)
        if let index = circles.firstIndex(where: { $0.id == circleID }) { circles[index].isSharing = enabled }
    }

    static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "device.id") { return id }
        let id = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        UserDefaults.standard.set(id, forKey: "device.id")
        return id
    }
}
