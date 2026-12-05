import CoreLocation
import Foundation
import SwiftUI

// Splits history into stays (visits) and trips (the movement between them).
// Everything here is nonisolated and pure, so it runs off the main actor.

/// Time spent in one place: points within about 100 m for at least 10 minutes.
nonisolated struct TimelineStay: Sendable, Identifiable, Hashable {
    var start: Date
    var end: Date
    var latitude: Double
    var longitude: Double
    var pointCount: Int
    /// Index into `HistoryAnalysis.places` once stays are clustered into places.
    var placeID: Int?
    /// True when this is the stay you're in right now.
    var isOngoing = false

    var id: Date { start }
    var duration: TimeInterval { end.timeIntervalSince(start) }
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

/// How a trip was made. Flights are detected from history, the rest come from CoreMotion
/// (or from speed when CoreMotion didn't know).
nonisolated enum TripMode: String, Sendable, CaseIterable, Identifiable {
    case walking, running, cycling, driving, transit, flight, other

    var id: String { rawValue }

    init(_ activity: MotionActivity) {
        switch activity {
        case .walking: self = .walking
        case .running: self = .running
        case .cycling: self = .cycling
        case .automotive: self = .driving
        case .transit: self = .transit
        case .stationary, .unknown: self = .other
        }
    }

    var label: String {
        switch self {
        case .walking: "Walking"
        case .running: "Running"
        case .cycling: "Cycling"
        case .driving: "Driving"
        case .transit: "Transit"
        case .flight: "Flying"
        case .other: "Other"
        }
    }

    var symbol: String {
        switch self {
        case .walking: "figure.walk"
        case .running: "figure.run"
        case .cycling: "figure.outdoor.cycle"
        case .driving: "car.fill"
        case .transit: "bus.fill"
        case .flight: "airplane"
        case .other: "location.fill"
        }
    }

    var color: Color {
        switch self {
        case .walking: .green
        case .running: .mint
        case .cycling: .teal
        case .driving: .blue
        case .transit: .orange
        case .flight: .indigo
        case .other: .gray
        }
    }

    /// Extra words that find this mode in Search History.
    var searchTerms: String {
        switch self {
        case .walking: "walking walk"
        case .running: "running run"
        case .cycling: "cycling bike biking"
        case .driving: "driving drive car automotive"
        case .transit: "transit bus train"
        case .flight: "flight flying fly plane airplane airport"
        case .other: "trip"
        }
    }
}

/// Movement between two stays.
nonisolated struct TimelineTrip: Sendable, Identifiable {
    var start: Date
    var end: Date
    var distance: CLLocationDistance
    var mode: TripMode
    var path: [CLLocationCoordinate2D]
    var maxSpeed: Double
    var maxAltitude: Double?

    var id: Date { start }
    var duration: TimeInterval { end.timeIntervalSince(start) }
    var isFlight: Bool { mode == .flight }
    var origin: CLLocationCoordinate2D { path.first ?? .init() }
    var destination: CLLocationCoordinate2D { path.last ?? .init() }
}

nonisolated enum TimelineEntry: Sendable, Identifiable {
    case stay(TimelineStay)
    case trip(TimelineTrip)

    var id: String {
        switch self {
        case .stay(let stay): "stay-\(stay.start.timeIntervalSinceReferenceDate)"
        case .trip(let trip): "trip-\(trip.start.timeIntervalSinceReferenceDate)"
        }
    }

    var start: Date {
        switch self {
        case .stay(let stay): stay.start
        case .trip(let trip): trip.start
        }
    }

    var end: Date {
        switch self {
        case .stay(let stay): stay.end
        case .trip(let trip): trip.end
        }
    }

    var stay: TimelineStay? { if case .stay(let stay) = self { stay } else { nil } }
    var trip: TimelineTrip? { if case .trip(let trip) = self { trip } else { nil } }
}

nonisolated enum TimelineBuilder {
    static let stayRadius: CLLocationDistance = 100
    static let minimumStay: TimeInterval = 10 * 60
    /// Flight signals (owner decision: detect on device, no flight API).
    static let flightSpeed: Double = 70  // m/s, about 250 km/h
    static let flightJump: CLLocationDistance = 150_000  // between two consecutive samples
    static let flightJumpMaxGap: TimeInterval = 6 * 3600
    static let flightJumpMinSpeed: Double = 25  // m/s averaged over the gap
    /// A flight has to get somewhere: one bad fix that jumps out and back isn't one.
    static let minimumFlightDistance: CLLocationDistance = 50_000

    /// Builds the timeline for points sorted by time.
    static func build(_ points: [HistoryPoint], now: Date = .now) -> [TimelineEntry] {
        guard let lastPoint = points.last else { return [] }
        let stays = mergeNearbyStays(findStays(points), points: points)

        var entries: [TimelineEntry] = []
        var previousLast: Int?  // last point of the previous stay
        for (index, found) in stays.enumerated() {
            // Movement before this stay starts at the previous stay's last point.
            let from = previousLast ?? 0
            if found.first > from {
                let departure = entries.last?.end ?? points[from].timestamp
                entries.append(contentsOf: trips(points[from...found.first], departure: departure, arrival: points[found.first].timestamp))
            }
            var stay = TimelineStay(
                start: points[found.first].timestamp,
                end: found.end,
                latitude: found.latitude,
                longitude: found.longitude,
                pointCount: found.last - found.first + 1
            )
            // Still there: the last stay runs until now while history is recent.
            if index == stays.count - 1, found.last == points.count - 1,
                now.timeIntervalSince(lastPoint.timestamp) < 3600, now > stay.end
            {
                stay.end = now
                stay.isOngoing = true
            }
            entries.append(.stay(stay))
            previousLast = found.last
        }
        // Movement after the last stay, or the whole range when there was no stay.
        let from = previousLast ?? 0
        if from < points.count - 1 {
            let departure = entries.last?.end ?? points[from].timestamp
            entries.append(contentsOf: trips(points[from...], departure: departure, arrival: lastPoint.timestamp))
        }
        return entries
    }

    /// Keeps entries that overlap `range`, with their times clamped to it.
    static func clip(_ entries: [TimelineEntry], to range: Range<Date>) -> [TimelineEntry] {
        entries.compactMap { entry in
            guard entry.end > range.lowerBound, entry.start < range.upperBound else { return nil }
            switch entry {
            case .stay(var stay):
                stay.start = max(stay.start, range.lowerBound)
                stay.end = min(stay.end, range.upperBound)
                return .stay(stay)
            case .trip(var trip):
                trip.start = max(trip.start, range.lowerBound)
                trip.end = min(trip.end, range.upperBound)
                return .trip(trip)
            }
        }
    }

    // MARK: Stays

    struct FoundStay {
        var first: Int
        var last: Int
        var end: Date
        var latitude: Double
        var longitude: Double
    }

    /// TimelineStay-point detection: grow a cluster while points stay within `stayRadius` of its
    /// running centroid; keep it when it spans at least `minimumStay`.
    static func findStays(_ points: [HistoryPoint]) -> [FoundStay] {
        var stays: [FoundStay] = []
        var i = 0
        let n = points.count
        while i < n {
            var j = i
            var sumLat = points[i].latitude
            var sumLon = points[i].longitude
            while j + 1 < n {
                let count = Double(j - i + 1)
                let next = points[j + 1]
                if Haversine.distance(sumLat / count, sumLon / count, next.latitude, next.longitude) <= stayRadius {
                    sumLat += next.latitude
                    sumLon += next.longitude
                    j += 1
                } else {
                    break
                }
            }
            let count = Double(j - i + 1)
            let lat = sumLat / count
            let lon = sumLon / count
            var end = points[j].timestamp
            // Live updates pause while you're still, so the next point after a long gap is
            // often the first fix after leaving. Give most of that gap to this stay.
            if j + 1 < n {
                let next = points[j + 1]
                let gap = next.timestamp.timeIntervalSince(points[j].timestamp)
                let moved = Haversine.distance(lat, lon, next.latitude, next.longitude)
                if gap > 20 * 60, moved / gap < 1 {
                    let travel = moved / (moved > 2000 ? 15 : 1.4)
                    end = max(end, next.timestamp.addingTimeInterval(-min(gap, travel)))
                }
            }
            if end.timeIntervalSince(points[i].timestamp) >= minimumStay {
                stays.append(FoundStay(first: i, last: j, end: end, latitude: lat, longitude: lon))
                i = j + 1
            } else {
                i += 1
            }
        }
        return stays
    }

    /// GPS drift can split one long stay in two. Join neighbors that are close together
    /// when the "trip" between them barely went anywhere.
    static func mergeNearbyStays(_ stays: [FoundStay], points: [HistoryPoint]) -> [FoundStay] {
        var merged: [FoundStay] = []
        for stay in stays {
            if let previous = merged.last,
                Haversine.distance(previous.latitude, previous.longitude, stay.latitude, stay.longitude) < stayRadius,
                pathLength(points[previous.last...stay.first]) < 300
            {
                let a = Double(previous.last - previous.first + 1)
                let b = Double(stay.last - stay.first + 1)
                merged[merged.count - 1] = FoundStay(
                    first: previous.first,
                    last: stay.last,
                    end: stay.end,
                    latitude: (previous.latitude * a + stay.latitude * b) / (a + b),
                    longitude: (previous.longitude * a + stay.longitude * b) / (a + b)
                )
            } else {
                merged.append(stay)
            }
        }
        return merged
    }

    // MARK: Trips

    static func pathLength(_ points: ArraySlice<HistoryPoint>) -> CLLocationDistance {
        zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
    }

    /// One trip, or several when part of it was a flight (drive to the airport, flight,
    /// drive from the airport).
    static func trips(_ points: ArraySlice<HistoryPoint>, departure: Date, arrival: Date) -> [TimelineEntry] {
        guard points.count >= 2 else { return [] }
        let indices = Array(points.indices)
        var firstAir: Int?
        var lastAir: Int?
        for k in 0..<(indices.count - 1) where isAirborne(points[indices[k]], points[indices[k + 1]]) {
            if firstAir == nil { firstAir = k }
            lastAir = k
        }
        guard let firstAir, let lastAir,
            points[indices[firstAir]].distance(to: points[indices[lastAir + 1]]) >= minimumFlightDistance
        else {
            let trip = makeTrip(points, start: departure, end: arrival, mode: nil)
            return trip.distance >= 50 ? [.trip(trip)] : []
        }
        var result: [TimelineEntry] = []
        let flightStart = indices[firstAir]
        let flightEnd = indices[lastAir + 1]
        let before = points[points.startIndex...flightStart]
        let hasLegBefore = before.count >= 2 && pathLength(before) >= 300
        if hasLegBefore {
            result.append(.trip(makeTrip(before, start: departure, end: points[flightStart].timestamp, mode: nil)))
        }
        let after = points[flightEnd...]
        let hasLegAfter = after.count >= 2 && pathLength(after) >= 300
        result.append(
            .trip(
                makeTrip(
                    points[flightStart...flightEnd],
                    start: hasLegBefore ? points[flightStart].timestamp : departure,
                    end: hasLegAfter ? points[flightEnd].timestamp : arrival,
                    mode: .flight)))
        if hasLegAfter {
            result.append(.trip(makeTrip(after, start: points[flightEnd].timestamp, end: arrival, mode: nil)))
        }
        return result
    }

    /// Whether the user was most likely in the air between two consecutive samples.
    static func isAirborne(_ a: HistoryPoint, _ b: HistoryPoint) -> Bool {
        let gap = b.timestamp.timeIntervalSince(a.timestamp)
        guard gap > 0 else { return false }
        let moved = a.distance(to: b)
        let speed = moved / gap
        // Airplane-mode gap: a long jump in a few hours, faster than any drive.
        if moved > flightJump, gap <= flightJumpMaxGap, speed >= flightJumpMinSpeed { return true }
        // Recorded in flight: very high speed, or high and fast.
        if (b.speed ?? 0) > flightSpeed || (moved > 2000 && speed > flightSpeed) { return true }
        if let altitude = b.altitude, altitude > 3000, max(b.speed ?? 0, speed) > 50 { return true }
        return false
    }

    static func makeTrip(_ points: ArraySlice<HistoryPoint>, start: Date, end: Date, mode: TripMode?) -> TimelineTrip {
        let distance = pathLength(points)
        var maxSpeed: Double = 0
        var weights: [TripMode: TimeInterval] = [:]
        for (a, b) in zip(points, points.dropFirst()) {
            let gap = b.timestamp.timeIntervalSince(a.timestamp)
            if gap > 0 { maxSpeed = max(maxSpeed, b.speed ?? (a.distance(to: b) / gap)) }
            let pairMode = TripMode(b.activity)
            if pairMode != .other { weights[pairMode, default: 0] += min(max(gap, 1), 600) }
        }
        let duration = max(end.timeIntervalSince(start), 1)
        let resolved =
            mode ?? weights.max { $0.value < $1.value }?.key ?? inferredMode(averageSpeed: distance / duration, maxSpeed: maxSpeed)
        return TimelineTrip(
            start: start,
            end: end,
            distance: distance,
            mode: resolved,
            path: points.map(\.coordinate),
            maxSpeed: maxSpeed,
            maxAltitude: points.compactMap(\.altitude).max()
        )
    }

    /// When CoreMotion didn't say (the simulator never does), guess from speed.
    static func inferredMode(averageSpeed: Double, maxSpeed: Double) -> TripMode {
        if averageSpeed < 2.5 { return .walking }
        if averageSpeed < 6, maxSpeed < 10 { return .cycling }
        return .driving
    }
}

/// Everything HistoryView shows for a time range, computed off the main actor.
nonisolated struct HistoryRangeSummary: Sendable {
    struct ActivityShare: Sendable, Identifiable {
        var activity: MotionActivity
        var share: Double
        var id: MotionActivity { activity }
    }

    var points: [HistoryPoint]
    var timeline: [TimelineEntry]
    var distance: CLLocationDistance
    var activities: [ActivityShare]

    static let empty = HistoryRangeSummary(points: [], timeline: [], distance: 0, activities: [])

    /// `padded` covers more than `range` so stays that cross its edges keep their real length.
    @concurrent static func make(_ padded: [HistoryPoint], range: Range<Date>, now: Date) async -> HistoryRangeSummary {
        let points = padded.filter { range.contains($0.timestamp) }
        let timeline = TimelineBuilder.clip(TimelineBuilder.build(padded, now: now), to: range)
        let counts = Dictionary(grouping: points, by: \.activity).mapValues(\.count)
        let activities =
            counts
            .filter { $0.key != .unknown }
            .map { ActivityShare(activity: $0.key, share: Double($0.value) / Double(max(points.count, 1))) }
            .sorted { $0.share > $1.share }
        return HistoryRangeSummary(
            points: points,
            timeline: timeline,
            distance: timeline.compactMap(\.trip).reduce(0) { $0 + $1.distance },
            activities: activities
        )
    }
}
