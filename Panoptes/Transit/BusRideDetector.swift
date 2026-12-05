import CoreLocation

/// A Blacksburg Transit bus the user is riding, as decided by `BusRideDetector`.
nonisolated struct BusRide: Hashable, Sendable {
    let busID: String
    let routeID: String
    var patternName: String
    let startedAt: Date
    var lastMatchedAt: Date
}

/// Decides which live bus the user is riding by matching their recent fixes to bus positions.
///
/// Bus positions in the feed are usually 5 to 15 seconds old, which is 50 to 150 m at bus speed.
/// So each bus report is compared with where the user was *at that report's timestamp*,
/// interpolated from a short buffer of fixes, not with the latest fix. A bus matches when that
/// position is within `matchRadius` and both are heading the same way. `requiredMatches` matches
/// on distinct bus reports start a ride; two clear misses end it.
struct BusRideDetector {
    static let matchRadius: CLLocationDistance = 50
    static let requiredMatches = 3
    /// While riding, how far the bus may be (GPS noise, stops) before a report counts as a miss.
    static let rideRadius: CLLocationDistance = 120

    private(set) var ride: BusRide?
    private var fixes: [CLLocation] = []
    private var streaks: [String: Streak] = [:]
    private var misses = 0
    private var lastRideReport: Date?

    private struct Streak {
        var count: Int
        var lastReport: Date
        var totalDistance: Double
    }

    enum Change {
        case started(BusRide)
        case ended(BusRide)
    }

    // MARK: Fixes

    mutating func add(_ fix: CLLocation) {
        guard fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 65 else { return }
        if let last = fixes.last, fix.timestamp <= last.timestamp { return }
        fixes.append(fix)
        fixes.removeAll { fix.timestamp.timeIntervalSince($0.timestamp) > 90 }
    }

    var latestFix: CLLocation? { fixes.last }

    /// Speed (m/s) and course (degrees) around `date`. CoreLocation's own values when it has them;
    /// otherwise derived from neighboring fixes (the simulator's `location set` leaves both unset).
    func motion(at date: Date) -> (speed: Double, course: Double?)? {
        guard
            let nearest = fixes.min(by: {
                abs($0.timestamp.timeIntervalSince(date)) < abs($1.timestamp.timeIntervalSince(date))
            }), abs(nearest.timestamp.timeIntervalSince(date)) <= 20
        else { return nil }

        var derived: (speed: Double, course: Double?)?
        let window = fixes.filter { abs($0.timestamp.timeIntervalSince(date)) <= 10 }
        if let first = window.first, let last = window.last {
            let elapsed = last.timestamp.timeIntervalSince(first.timestamp)
            if elapsed >= 2 {
                let moved = last.distance(from: first)
                derived = (moved / elapsed, moved > 8 ? first.coordinate.bearing(to: last.coordinate) : nil)
            }
        }
        if nearest.speed >= 0 {
            let course = nearest.course >= 0 && nearest.speed > 1 ? nearest.course : derived?.course
            return (nearest.speed, course)
        }
        return derived
    }

    /// Current speed in m/s, 0 when unknown.
    var currentSpeed: Double {
        guard let last = fixes.last else { return 0 }
        return motion(at: last.timestamp)?.speed ?? 0
    }

    /// Where the user was at `date`: interpolated between fixes, or projected a little past the latest.
    func position(at date: Date) -> CLLocationCoordinate2D? {
        guard let first = fixes.first, let last = fixes.last else { return nil }
        if date >= last.timestamp {
            let ahead = date.timeIntervalSince(last.timestamp)
            guard ahead <= 20 else { return nil }
            if let motion = motion(at: last.timestamp), let course = motion.course, motion.speed > 1 {
                return Geo.move(last.coordinate, bearing: course, distance: motion.speed * ahead)
            }
            return last.coordinate
        }
        if date <= first.timestamp {
            return first.timestamp.timeIntervalSince(date) <= 3 ? first.coordinate : nil
        }
        guard let index = fixes.firstIndex(where: { $0.timestamp >= date }), index > 0 else { return nil }
        let a = fixes[index - 1]
        let b = fixes[index]
        let span = b.timestamp.timeIntervalSince(a.timestamp)
        guard span > 0 else { return b.coordinate }
        if span > 30 {
            // A long gap (updates paused while still): use whichever fix is closer in time.
            return date.timeIntervalSince(a.timestamp) < b.timestamp.timeIntervalSince(date) ? a.coordinate : b.coordinate
        }
        return Geo.interpolate(a.coordinate, b.coordinate, date.timeIntervalSince(a.timestamp) / span)
    }

    /// Distance between a bus report and where the user was at the report's time.
    func alignedDistance(to bus: BTBus) -> CLLocationDistance? {
        position(at: bus.updatedAt).map { Geo.distance($0, bus.coordinate) }
    }

    // MARK: Matching

    /// Call after each new bus list. `isVehicleLike` gates starting a ride (vehicle speed or
    /// CoreMotion automotive, near a route); an existing ride is tracked regardless.
    mutating func evaluate(_ buses: [BTBus], isVehicleLike: Bool, now: Date = .now) -> Change? {
        if let ride { return track(ride, in: buses, now: now) }

        guard isVehicleLike else {
            streaks.removeAll()
            return nil
        }
        var updated: [String: Streak] = [:]
        for bus in buses where now.timeIntervalSince(bus.updatedAt) < 60 {
            guard let aligned = position(at: bus.updatedAt) else { continue }
            let distance = Geo.distance(aligned, bus.coordinate)
            guard distance <= Self.matchRadius else { continue }
            let existing = streaks[bus.id]
            let user = motion(at: bus.updatedAt)
            if let heading = bus.heading, !bus.isAtStop, (bus.speed ?? 0) > 0,
                let course = user?.course, (user?.speed ?? 0) >= 2.5
            {
                guard Geo.headingDifference(heading, course) <= 45 else { continue }
            } else if existing == nil {
                // Nothing to compare direction with (bus at a stop): only extend an existing streak.
                continue
            }
            if var streak = existing {
                if bus.updatedAt > streak.lastReport {
                    streak.count += 1
                    streak.lastReport = bus.updatedAt
                    streak.totalDistance += distance
                }
                updated[bus.id] = streak
            } else {
                updated[bus.id] = Streak(count: 1, lastReport: bus.updatedAt, totalDistance: distance)
            }
        }
        streaks = updated

        let winner =
            streaks
            .filter { $0.value.count >= Self.requiredMatches }
            .min { $0.value.totalDistance / Double($0.value.count) < $1.value.totalDistance / Double($1.value.count) }
        guard let winner, let bus = buses.first(where: { $0.id == winner.key }) else { return nil }
        let ride = BusRide(
            busID: bus.id, routeID: bus.routeID, patternName: bus.patternName,
            startedAt: now, lastMatchedAt: now)
        start(ride, report: bus.updatedAt)
        return .started(ride)
    }

    private mutating func track(_ current: BusRide, in buses: [BTBus], now: Date) -> Change? {
        var ride = current
        // No fixes for a long time (phone off, updates paused for good): stop claiming a ride.
        if let last = fixes.last, now.timeIntervalSince(last.timestamp) > 600 { return end() }

        guard let bus = buses.first(where: { $0.id == ride.busID }) else {
            return now.timeIntervalSince(ride.lastMatchedAt) > 120 ? end() : nil
        }
        guard bus.updatedAt != lastRideReport else { return nil }
        lastRideReport = bus.updatedAt
        guard let distance = alignedDistance(to: bus) else { return nil }
        if distance <= Self.rideRadius {
            misses = 0
            ride.lastMatchedAt = now
            ride.patternName = bus.patternName
            self.ride = ride
            return nil
        }
        misses += 1
        return misses >= 2 ? end() : nil
    }

    /// Starts tracking `ride` directly (debug tools).
    mutating func start(_ ride: BusRide, report: Date?) {
        self.ride = ride
        streaks.removeAll()
        misses = 0
        lastRideReport = report
    }

    @discardableResult
    mutating func end() -> Change? {
        guard let ride else { return nil }
        self.ride = nil
        misses = 0
        lastRideReport = nil
        streaks.removeAll()
        return .ended(ride)
    }
}
