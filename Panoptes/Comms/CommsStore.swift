import CoreLocation
import MapKit
import Observation

/// Pings ("here's a location"), location and ETA requests, and live ETA sharing.
@Observable
final class CommsStore {
    /// Locations people sent me, newest first. Kept for an hour.
    private(set) var pings: [Ping] = []
    /// ETAs other people are sharing with me, by sender.
    private(set) var incomingETAs: [String: ETAShare] = [:]
    /// The ETA I'm sharing, if any, and who sees it.
    private(set) var myETA: ETAShare?
    private(set) var myETARecipient: Recipient?
    /// Short confirmation shown after an action ("Asked Alex for their location").
    var toast: String?
    /// Set when a notification asks to share an ETA with someone; their detail screen opens the composer.
    var composeETAFor: String?

    @ObservationIgnored private let backend: PanoptesBackend
    @ObservationIgnored private let circles: CircleStore
    @ObservationIgnored private let location: LocationService
    @ObservationIgnored private let device: DeviceMonitor
    @ObservationIgnored private var lastETACheck: (date: Date, location: CLLocation)?

    static let pingLifetime: TimeInterval = 3600

    init(backend: PanoptesBackend, circles: CircleStore, location: LocationService, device: DeviceMonitor) {
        self.backend = backend
        self.circles = circles
        self.location = location
        self.device = device
    }

    var activePings: [Ping] {
        pings.filter { $0.timestamp.timeIntervalSinceNow > -Self.pingLifetime }
    }

    func eta(from userID: String) -> ETAShare? {
        guard let eta = incomingETAs[userID], eta.expectedArrival.timeIntervalSinceNow > -1800 else { return nil }
        return eta
    }

    // MARK: Sending

    func ping(_ recipient: Recipient, coordinate: CLLocationCoordinate2D, label: String?, message: String?) async throws {
        let text = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        try await backend.sendPing(
            PingRequest(
                to: recipient, latitude: coordinate.latitude, longitude: coordinate.longitude,
                label: label, message: text?.isEmpty == false ? text : nil
            ))
        toast = "Location sent"
    }

    func ask(_ kind: UserRequest.Kind, _ userID: String) async {
        do {
            try await backend.sendRequest(kind, to: userID)
            let first = circles.name(of: userID).split(separator: " ").first.map(String.init) ?? "them"
            toast = kind == .location ? "Asked \(first) where they are" : "Asked \(first) for their ETA"
        } catch {
            toast = error.localizedDescription
        }
    }

    /// Starts sharing a live ETA. Replaces any ETA already being shared.
    func shareETA(
        to recipient: Recipient, destination: CLLocationCoordinate2D, name: String,
        mode: TravelMode, expectedArrival: Date
    ) async throws {
        if myETA != nil { await endETA() }
        myETA = try await backend.shareETA(
            ETAShareRequest(
                to: recipient, destinationName: name, latitude: destination.latitude,
                longitude: destination.longitude, expectedArrival: expectedArrival, mode: mode
            ))
        myETARecipient = recipient
        lastETACheck = location.location.map { (.now, $0) }
        toast = "Sharing your ETA"
    }

    func endETA() async {
        guard let eta = myETA else { return }
        myETA = nil
        myETARecipient = nil
        lastETACheck = nil
        try? await backend.endETA(id: eta.id)
    }

    /// Travel time by `mode` from here to `destination`, from Apple Maps.
    static func travelTime(from origin: CLLocation?, to destination: CLLocationCoordinate2D, mode: TravelMode) async -> TimeInterval? {
        let request = MKDirections.Request()
        request.source = origin.map { MKMapItem(location: $0, address: nil) } ?? .forCurrentLocation()
        request.destination = MKMapItem(
            location: CLLocation(latitude: destination.latitude, longitude: destination.longitude), address: nil)
        request.transportType =
            switch mode {
            case .walking: .walking
            case .driving: .automobile
            case .cycling: .cycling
            case .transit: .transit
            }
        return try? await MKDirections(request: request).calculateETA().expectedTravelTime
    }

    // MARK: Location updates

    /// Keeps my shared ETA current: re-estimated every minute or 150 m, ended on arrival.
    func locationChanged(_ fix: CLLocation) {
        guard let eta = myETA else { return }
        let destination = CLLocation(latitude: eta.latitude, longitude: eta.longitude)
        if fix.distance(from: destination) < 75 {
            Task {
                await endETA()
                NotificationService.post(title: "You've arrived", body: "Stopped sharing your ETA to \(eta.destinationName).")
            }
            return
        }
        if let last = lastETACheck, Date.now.timeIntervalSince(last.date) < 60, fix.distance(from: last.location) < 150 { return }
        lastETACheck = (.now, fix)
        Task {
            guard let seconds = await Self.travelTime(from: fix, to: eta.coordinate, mode: eta.mode),
                let current = myETA, current.id == eta.id
            else { return }
            let arrival = Date.now.addingTimeInterval(seconds)
            guard abs(arrival.timeIntervalSince(current.expectedArrival)) >= 60 else { return }
            myETA?.expectedArrival = arrival
            myETA?.updatedAt = .now
            try? await backend.updateETA(id: current.id, expectedArrival: arrival)
        }
    }

    // MARK: Server events

    func handle(_ event: ServerEvent) {
        switch event {
        case .ping(let ping):
            pings.removeAll { $0.id == ping.id || $0.timestamp.timeIntervalSinceNow < -Self.pingLifetime }
            pings.insert(ping, at: 0)
            let name = circles.name(of: ping.fromUserId)
            NotificationService.post(
                title: "\(name) sent a location",
                body: [ping.label, ping.message].compactMap { $0 }.joined(separator: ": ").nonEmpty ?? "Tap to see it on the map.",
                category: .ping, info: ["pingId": ping.id, "userId": ping.fromUserId]
            )

        case .request(let request):
            receive(request)

        case .etaShare(let eta):
            let isNew = incomingETAs[eta.userId]?.id != eta.id
            incomingETAs[eta.userId] = eta
            if isNew {
                NotificationService.post(
                    title: "\(circles.name(of: eta.userId)) is on the way",
                    body: "To \(eta.destinationName), arriving \(eta.expectedArrival.formatted(date: .omitted, time: .shortened)).",
                    category: .eta, info: ["userId": eta.userId]
                )
            }

        case .etaEnded(let id):
            if let entry = incomingETAs.first(where: { $0.value.id == id }) {
                incomingETAs[entry.key] = nil
            }

        default:
            break
        }
    }

    private func receive(_ request: UserRequest) {
        let name = circles.name(of: request.fromUserId)
        switch request.kind {
        case .location:
            if circles.isSharing(with: request.fromUserId) {
                // They can already see me; send a fresh fix right away.
                Task { await sendFreshLocation() }
                NotificationService.post(
                    title: "\(name) checked where you are",
                    body: "Your current location was sent.",
                    info: ["userId": request.fromUserId])
            } else {
                NotificationService.post(
                    title: "\(name) asked where you are",
                    body: "You aren't sharing your location with them.",
                    category: .locationRequest,
                    info: ["userId": request.fromUserId])
            }
        case .eta:
            if let eta = myETA {
                // Already sharing an ETA: include them too.
                Task {
                    try? await backend.shareETA(
                        ETAShareRequest(
                            to: .user(request.fromUserId), destinationName: eta.destinationName,
                            latitude: eta.latitude, longitude: eta.longitude,
                            expectedArrival: eta.expectedArrival, mode: eta.mode
                        ))
                }
                NotificationService.post(
                    title: "\(name) asked when you'll arrive",
                    body: "They can now see your ETA to \(eta.destinationName).",
                    info: ["userId": request.fromUserId])
            } else {
                NotificationService.post(
                    title: "\(name) asked when you'll arrive",
                    body: "Share your ETA so they can follow along.",
                    category: .etaRequest,
                    info: ["userId": request.fromUserId])
            }
        }
    }

    /// Answers a location request: one fresh fix, sent even if it barely moved.
    func sendFreshLocation(to userID: String? = nil) async {
        guard let fix = await location.requestFreshLocation() else { return }
        if circles.isSharingLocation, circles.circles.contains(where: \.isSharing) {
            circles.publish(fix, device: device, force: true)
        }
        if let userID, !circles.isSharing(with: userID) {
            // Not sharing with them: send this one fix as a ping instead.
            try? await backend.sendPing(
                PingRequest(
                    to: .user(userID), latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
                    label: "My location", message: nil
                ))
        }
    }
}

extension String {
    nonisolated var nonEmpty: String? { isEmpty ? nil : self }
}
