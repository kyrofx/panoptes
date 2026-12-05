import CoreLocation
import SwiftData

/// Writes thinned location samples to SwiftData (synced to the user's private iCloud).
/// Works offline: samples are stored locally and CloudKit uploads them when it can.
final class HistoryRecorder {
    private let context: ModelContext
    private var lastSaved: CLLocation?
    private var pendingSaves = 0

    /// Minimum movement before a new point is kept, and the longest gap while still.
    private let minDistance: CLLocationDistance = 25
    private let stationaryInterval: TimeInterval = 15 * 60
    private let maxAccuracy: CLLocationAccuracy = 100

    var isEnabled = true

    init(context: ModelContext) {
        self.context = context
    }

    func record(_ location: CLLocation, activity: MotionActivity, batteryLevel: Double?) {
        guard isEnabled,
              location.horizontalAccuracy >= 0,
              location.horizontalAccuracy <= maxAccuracy
        else { return }

        if let lastSaved {
            let moved = location.distance(from: lastSaved)
            let elapsed = location.timestamp.timeIntervalSince(lastSaved.timestamp)
            guard elapsed > 0, moved >= minDistance || elapsed >= stationaryInterval else { return }
        }

        context.insert(LocationSample(location: location, activity: activity, batteryLevel: batteryLevel))
        lastSaved = location
        pendingSaves += 1
        if pendingSaves >= 10 { flush() }
    }

    func flush() {
        guard pendingSaves > 0 else { return }
        try? context.save()
        pendingSaves = 0
    }

    func deleteAll() throws {
        try context.delete(model: LocationSample.self)
        try context.save()
        lastSaved = nil
    }
}
