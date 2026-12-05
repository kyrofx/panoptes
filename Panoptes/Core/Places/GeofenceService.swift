import CoreLocation
import Foundation

/// Arrival/departure monitoring for saved places using `CLMonitor`.
/// iOS allows about 20 monitored conditions per app, so only the nearest 20 places are watched.
final class GeofenceService {
    nonisolated struct Event: Sendable {
        let placeID: UUID
        let arrived: Bool
        let date: Date
    }

    static let maxConditions = 20

    var onEvent: ((Event) -> Void)?

    private var monitor: CLMonitor?
    private var eventsTask: Task<Void, Never>?
    private let statesKey = "geofence.lastStates"

    /// Last known inside/outside state per place, persisted so a background relaunch
    /// can tell a real transition from the initial state report.
    private var lastStates: [String: Bool] {
        get { UserDefaults.standard.dictionary(forKey: statesKey) as? [String: Bool] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: statesKey) }
    }

    func start() async {
        guard monitor == nil else { return }
        let monitor = await CLMonitor("PanoptesPlaces")
        self.monitor = monitor
        eventsTask = Task { [weak self] in
            do {
                for try await event in await monitor.events {
                    self?.handle(identifier: event.identifier, state: event.state, date: event.date)
                }
            } catch {}
        }
    }

    /// Makes the monitored set match `places` (nearest first when over the limit).
    func sync(places: [SavedPlace], near location: CLLocation?) async {
        guard let monitor else { return }
        var chosen = places
        if let location, places.count > Self.maxConditions {
            chosen.sort {
                CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: location)
                    < CLLocation(latitude: $1.latitude, longitude: $1.longitude).distance(from: location)
            }
        }
        chosen = Array(chosen.prefix(Self.maxConditions))

        let wanted = Dictionary(uniqueKeysWithValues: chosen.map { ($0.id.uuidString, $0) })
        let existing = Set(await monitor.identifiers)

        for id in existing where wanted[id] == nil {
            await monitor.remove(id)
            lastStates[id] = nil
        }
        for (id, place) in wanted {
            // Re-adding replaces the condition, so edits to center/radius take effect.
            let condition = CLMonitor.CircularGeographicCondition(center: place.coordinate, radius: place.radius)
            let assumed: CLMonitor.Event.State = lastStates[id].map { $0 ? .satisfied : .unsatisfied } ?? .unknown
            await monitor.add(condition, identifier: id, assuming: assumed)
        }
    }

    /// Stops watching every place (used on sign-out).
    func removeAll() async {
        guard let monitor else { return }
        for id in await monitor.identifiers { await monitor.remove(id) }
        lastStates = [:]
    }

    private func handle(identifier: String, state: CLMonitor.Event.State, date: Date) {
        guard let placeID = UUID(uuidString: identifier) else { return }
        let inside: Bool
        switch state {
        case .satisfied: inside = true
        case .unsatisfied: inside = false
        default: return
        }
        let previous = lastStates[identifier]
        lastStates[identifier] = inside
        // First report for a place is its starting state, not an arrival or departure.
        guard let previous, previous != inside else { return }
        onEvent?(Event(placeID: placeID, arrived: inside, date: date))
    }
}
