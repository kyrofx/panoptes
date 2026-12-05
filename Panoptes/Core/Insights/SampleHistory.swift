#if DEBUG
import CoreLocation
import Foundation
import SwiftData

/// DEBUG only: 30 days of made-up history around Blacksburg, so the timeline, insights,
/// smart places, predictions and flight detection can be checked in the simulator.
enum SampleHistory {
    /// Seeded samples carry this exact horizontal accuracy so they can be found and deleted
    /// without changing the schema. Real fixes report values like 5, 10, 35 or 65.
    nonisolated static let accuracyMarker: Double = 7.654321

    /// Replaces any earlier sample history with a fresh 30 days. Returns the sample count.
    @discardableResult
    static func generate(in context: ModelContext, now: Date = .now) async throws -> Int {
        try deleteAll(in: context)
        let seeds = await SampleHistoryGenerator.make(now: now)
        for (index, seed) in seeds.enumerated() {
            let location = CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: seed.latitude, longitude: seed.longitude),
                altitude: seed.altitude,
                horizontalAccuracy: accuracyMarker,
                verticalAccuracy: 6,
                course: seed.course,
                speed: seed.speed,
                timestamp: seed.time
            )
            context.insert(LocationSample(location: location, activity: seed.activity, batteryLevel: seed.battery))
            if index % 2000 == 1999 {
                try context.save()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        try context.save()
        return seeds.count
    }

    static func deleteAll(in context: ModelContext) throws {
        let marker = accuracyMarker
        try context.delete(model: LocationSample.self, where: #Predicate { $0.horizontalAccuracy == marker })
        try context.save()
    }
}

nonisolated struct SeedSample: Sendable {
    var time: Date
    var latitude: Double
    var longitude: Double
    var altitude: Double
    var speed: Double
    var course: Double
    var activity: MotionActivity
    var battery: Double
}

/// Simulates a student's month: weekday classes, lunch downtown, Saturday drives to
/// Christiansburg, and a trip to Washington (flight ROA to DCA, drive back).
nonisolated struct SampleHistoryGenerator {
    struct Spot {
        var latitude: Double
        var longitude: Double
        var altitude: Double
        init(_ latitude: Double, _ longitude: Double, _ altitude: Double = 630) {
            self.latitude = latitude
            self.longitude = longitude
            self.altitude = altitude
        }
    }

    static let dorm = Spot(37.2244, -80.4197, 634)
    static let classes = Spot(37.2296, -80.4139, 625)
    static let downtown = Spot(37.2335, -80.4108, 620)
    static let christiansburg = Spot(37.1446, -80.4052, 610)
    static let roanokeAirport = Spot(37.3255, -79.9754, 358)
    static let reaganAirport = Spot(38.8512, -77.0402, 5)
    static let hotel = Spot(38.8990, -77.0300, 20)
    static let nationalMall = Spot(38.8895, -77.0353, 10)
    static let smithsonian = Spot(38.8913, -77.0261, 10)
    static let chinatown = Spot(38.9000, -77.0219, 15)
    static let harrisonburg = Spot(38.4300, -78.8700, 400)

    private var samples: [SeedSample] = []
    private var random: SplitMix64
    private var clock: Date
    private var here: Spot
    private var battery = 0.9
    private let end: Date

    private init(start: Date, end: Date, seed: UInt64) {
        clock = start
        self.end = end
        here = Self.dorm
        random = SplitMix64(seed: seed)
    }

    @concurrent static func make(now: Date) async -> [SeedSample] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let first = calendar.date(byAdding: .day, value: -30, to: today)!
        var g = SampleHistoryGenerator(start: first.addingTimeInterval(60), end: now, seed: UInt64(today.timeIntervalSince1970))

        for offset in -30...0 {
            let day = calendar.date(byAdding: .day, value: offset, to: today)!
            let weekday = calendar.component(.weekday, from: day)  // 1 = Sunday
            // Some nights live updates pause while still: only a point every few hours.
            let quietNight = offset % 3 == 0
            switch offset {
            case -12: g.flightDay(day, quietNight: quietNight)
            case -11: g.washingtonDay(day)
            case -10: g.driveHomeDay(day)
            default:
                switch weekday {
                case 2...6: g.weekday(day, weekday: weekday, quietNight: quietNight)
                case 7: g.saturday(day, quietNight: quietNight)
                default: g.sunday(day, quietNight: quietNight)
                }
            }
        }
        // Still at home now, so today ends with an ongoing stay.
        g.stay(until: now)
        return g.samples
    }

    // MARK: Days

    private mutating func weekday(_ day: Date, weekday: Int, quietNight: Bool) {
        stay(until: at(day, 8.5, jitter: 10), quietNight: quietNight)
        if weekday == 3 || weekday == 5 {
            // Tuesday and Thursday: the bus.
            move(to: Self.classes, via: [Spot(37.2275, -80.4200), Spot(37.2281, -80.4152)], speed: 7, activity: .transit)
        } else {
            move(to: Self.classes, via: [Spot(37.2284, -80.4185)], speed: 1.4, activity: .walking)
        }
        stay(until: at(day, 12, jitter: 10))
        move(to: Self.downtown, speed: 1.4, activity: .walking)
        stay(until: at(day, 12.9, jitter: 5))
        move(to: Self.classes, speed: 1.4, activity: .walking)
        stay(until: at(day, 16, jitter: 20))
        if weekday == 6 {
            move(to: Self.dorm, via: [Spot(37.2284, -80.4185)], speed: 4.5, activity: .cycling)
        } else {
            move(to: Self.dorm, via: [Spot(37.2284, -80.4185)], speed: 1.4, activity: .walking)
        }
        if weekday == 3 || weekday == 5 {
            stay(until: at(day, 19, jitter: 10))
            move(to: Self.downtown, speed: 1.4, activity: .walking)
            stay(until: at(day, 21, jitter: 15))
            move(to: Self.dorm, speed: 1.4, activity: .walking)
        }
    }

    private mutating func saturday(_ day: Date, quietNight: Bool) {
        stay(until: at(day, 11, jitter: 20), quietNight: quietNight)
        let route = [Spot(37.2180, -80.4300), Spot(37.1960, -80.4180), Spot(37.1700, -80.4050)]
        move(to: Self.christiansburg, via: route, speed: 18, activity: .automotive, spacing: 60)
        stay(until: at(day, 12.75, jitter: 15))
        move(to: Self.dorm, via: route.reversed(), speed: 18, activity: .automotive, spacing: 60)
    }

    private mutating func sunday(_ day: Date, quietNight: Bool) {
        stay(until: at(day, 10.5, jitter: 20), quietNight: quietNight)
        move(to: Self.downtown, speed: 1.3, activity: .walking)
        stay(until: at(day, 12, jitter: 10))
        move(to: Self.dorm, speed: 1.3, activity: .walking)
    }

    private mutating func flightDay(_ day: Date, quietNight: Bool) {
        stay(until: at(day, 5.75, jitter: 5), quietNight: quietNight)
        move(
            to: Self.roanokeAirport, via: [Spot(37.1950, -80.3200), Spot(37.2730, -80.0900, 330)],
            speed: 27, activity: .automotive, spacing: 100)
        stay(until: at(day, 8.3, jitter: 3))
        // Airplane mode: no samples until after landing at DCA.
        clock = clock.addingTimeInterval(70 * 60)
        here = Self.reaganAirport
        emit(jittered(here, meters: 15), speed: 0.8, course: -1, activity: .walking)
        stay(until: clock.addingTimeInterval(20 * 60))
        move(to: Self.hotel, via: [Spot(38.8700, -77.0450, 10), Spot(38.8840, -77.0280, 10)], speed: 11, activity: .transit, spacing: 40)
        stay(until: at(day, 13))
        move(to: Self.nationalMall, speed: 1.3, activity: .walking)
        stay(until: at(day, 15.5, jitter: 10))
        move(to: Self.hotel, speed: 1.3, activity: .walking)
    }

    private mutating func washingtonDay(_ day: Date) {
        stay(until: at(day, 9.5, jitter: 10))
        move(to: Self.smithsonian, speed: 1.3, activity: .walking)
        stay(until: at(day, 13, jitter: 10))
        move(to: Self.hotel, speed: 1.3, activity: .walking)
        stay(until: at(day, 18.5, jitter: 10))
        move(to: Self.chinatown, speed: 1.3, activity: .walking)
        stay(until: at(day, 20.5, jitter: 10))
        move(to: Self.hotel, speed: 1.3, activity: .walking)
    }

    private mutating func driveHomeDay(_ day: Date) {
        stay(until: at(day, 8, jitter: 5))
        move(
            to: Self.harrisonburg, via: [Spot(38.88, -77.25, 100), Spot(38.95, -78.20, 200)],
            speed: 28, activity: .automotive, spacing: 250)
        stay(until: clock.addingTimeInterval(25 * 60))
        move(
            to: Self.dorm, via: [Spot(37.80, -79.40, 330), Spot(37.27, -80.03, 300), Spot(37.15, -80.38, 600)],
            speed: 28, activity: .automotive, spacing: 250)
    }

    // MARK: Building blocks

    private mutating func at(_ day: Date, _ hour: Double, jitter minutes: Double = 0) -> Date {
        day.addingTimeInterval(hour * 3600 + Double.random(in: -minutes...max(minutes, 0.001), using: &random) * 60)
    }

    /// Stays put, recording a point about every 15 minutes (like `HistoryRecorder`).
    private mutating func stay(until time: Date, quietNight: Bool = false) {
        while clock < time {
            emit(jittered(here, meters: 12), speed: 0, course: -1, activity: .stationary)
            let hour = Calendar.current.component(.hour, from: clock)
            let interval: TimeInterval = quietNight && (hour >= 23 || hour < 6) ? 3 * 3600 : 15 * 60
            // Never past the departure time, or the next leg would start late.
            clock = min(clock.addingTimeInterval(interval + Double.random(in: -60...60, using: &random)), time)
        }
    }

    /// Moves along a polyline, recording a point every `spacing` meters.
    private mutating func move(
        to destination: Spot, via waypoints: [Spot] = [], speed: Double,
        activity: MotionActivity, spacing: Double = 25
    ) {
        let path = [here] + waypoints + [destination]
        for (a, b) in zip(path, path.dropFirst()) {
            let length = Haversine.distance(a.latitude, a.longitude, b.latitude, b.longitude)
            let steps = max(1, Int(length / spacing))
            let course = CLLocationCoordinate2D(latitude: a.latitude, longitude: a.longitude)
                .bearing(to: .init(latitude: b.latitude, longitude: b.longitude))
            for step in 1...steps {
                let f = Double(step) / Double(steps)
                let v = speed * Double.random(in: 0.85...1.15, using: &random)
                clock = clock.addingTimeInterval(length / Double(steps) / v)
                let point = Spot(
                    a.latitude + (b.latitude - a.latitude) * f,
                    a.longitude + (b.longitude - a.longitude) * f,
                    a.altitude + (b.altitude - a.altitude) * f)
                emit(jittered(point, meters: 3), speed: v, course: course, activity: activity)
            }
        }
        here = destination
    }

    private mutating func jittered(_ spot: Spot, meters: Double) -> Spot {
        let dLat = Double.random(in: -meters...meters, using: &random) / 111_000
        let dLon = Double.random(in: -meters...meters, using: &random) / (111_000 * cos(spot.latitude * .pi / 180))
        return Spot(spot.latitude + dLat, spot.longitude + dLon, spot.altitude + Double.random(in: -2...2, using: &random))
    }

    private mutating func emit(_ spot: Spot, speed: Double, course: Double, activity: MotionActivity) {
        guard clock <= end else { return }
        if let last = samples.last {
            guard clock > last.time else { return }
            let hours = clock.timeIntervalSince(last.time) / 3600
            let hour = Calendar.current.component(.hour, from: clock)
            let charging = activity == .stationary && (hour >= 22 || hour < 7)
            battery = charging ? min(1, battery + hours * 0.25) : max(0.08, battery - hours * 0.045)
        }
        samples.append(
            SeedSample(
                time: clock, latitude: spot.latitude, longitude: spot.longitude, altitude: spot.altitude,
                speed: speed, course: course, activity: activity, battery: (battery * 100).rounded() / 100
            ))
    }
}

/// Small deterministic generator, so the sample month looks the same each time.
nonisolated struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
#endif
