import CoreLocation
import Foundation
import SwiftData

/// A copy of one `LocationSample`, safe to hand to work that runs off the main actor.
nonisolated struct HistoryPoint: Sendable, Hashable {
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    var altitude: Double?
    var horizontalAccuracy: Double
    var speed: Double?
    var course: Double?
    var floor: Int?
    var activity: MotionActivity
    var batteryLevel: Double?

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }

    func distance(to other: HistoryPoint) -> CLLocationDistance {
        Haversine.distance(latitude, longitude, other.latitude, other.longitude)
    }
}

extension HistoryPoint {
    init(_ sample: LocationSample) {
        self.init(
            timestamp: sample.timestamp,
            latitude: sample.latitude,
            longitude: sample.longitude,
            altitude: sample.altitude,
            horizontalAccuracy: sample.horizontalAccuracy,
            speed: sample.speed,
            course: sample.course,
            floor: sample.floor,
            activity: sample.activity,
            batteryLevel: sample.batteryLevel
        )
    }
}

/// A saved place, copied so background work can test whether a point falls inside it.
nonisolated struct PlaceRef: Sendable, Hashable {
    var name: String
    var symbol: String
    var latitude: Double
    var longitude: Double
    var radius: Double

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }

    func contains(_ latitude: Double, _ longitude: Double, slack: Double = 0) -> Bool {
        Haversine.distance(self.latitude, self.longitude, latitude, longitude) <= radius + slack
    }

    /// The saved place a coordinate falls in, nearest first.
    static func match(_ places: [PlaceRef], _ latitude: Double, _ longitude: Double, slack: Double = 0) -> PlaceRef? {
        places
            .filter { $0.contains(latitude, longitude, slack: slack) }
            .min {
                Haversine.distance($0.latitude, $0.longitude, latitude, longitude)
                    < Haversine.distance($1.latitude, $1.longitude, latitude, longitude)
            }
    }
}

extension PlaceRef {
    init(_ place: SavedPlace) {
        self.init(name: place.name, symbol: place.symbol, latitude: place.latitude, longitude: place.longitude, radius: place.radius)
    }
}

nonisolated enum Haversine {
    /// Great-circle distance in meters (haversine). Cheaper than building two CLLocations.
    static func distance(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let rad = Double.pi / 180
        let dLat = (lat2 - lat1) * rad
        let dLon = (lon2 - lon1) * rad
        let a = sin(dLat / 2) * sin(dLat / 2) + cos(lat1 * rad) * cos(lat2 * rad) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * 6_371_000 * asin(min(1, sqrt(a)))
    }

    static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        distance(a.latitude, a.longitude, b.latitude, b.longitude)
    }
}

/// Reads history from SwiftData on the main actor and copies it into `HistoryPoint`s.
enum HistoryLoader {
    /// Samples in `start..<end`, oldest first. Large ranges are fetched in batches with a
    /// short pause between them, so a year of history doesn't freeze the UI.
    static func points(in context: ModelContext, from start: Date, to end: Date, batchSize: Int = 2000) async -> [HistoryPoint] {
        var result: [HistoryPoint] = []
        var offset = 0
        while !Task.isCancelled {
            var descriptor = FetchDescriptor<LocationSample>(
                predicate: #Predicate { $0.timestamp >= start && $0.timestamp < end },
                sortBy: [SortDescriptor(\.timestamp)]
            )
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = batchSize
            guard let batch = try? context.fetch(descriptor), !batch.isEmpty else { break }
            result.append(contentsOf: batch.map(HistoryPoint.init))
            if batch.count < batchSize { break }
            offset += batchSize
            // A short sleep (not Task.yield) so the run loop gets a turn to handle touches.
            try? await Task.sleep(for: .milliseconds(2))
        }
        return result
    }

    /// Samples strictly newer than `date`, oldest first (for incremental loads).
    static func points(in context: ModelContext, after date: Date) async -> [HistoryPoint] {
        let descriptor = FetchDescriptor<LocationSample>(
            predicate: #Predicate { $0.timestamp > date },
            sortBy: [SortDescriptor(\.timestamp)]
        )
        return ((try? context.fetch(descriptor)) ?? []).map(HistoryPoint.init)
    }

    /// Cheap fingerprint of the whole history, used to tell when cached analysis is stale.
    static func fingerprint(in context: ModelContext) -> HistoryFingerprint {
        let count = (try? context.fetchCount(FetchDescriptor<LocationSample>())) ?? 0
        var newest = FetchDescriptor<LocationSample>(sortBy: [SortDescriptor(\.timestamp, order: .reverse)])
        newest.fetchLimit = 1
        let last = (try? context.fetch(newest))?.first?.timestamp
        return HistoryFingerprint(count: count, newest: last)
    }
}

nonisolated struct HistoryFingerprint: Sendable, Equatable {
    var count: Int
    var newest: Date?
}
