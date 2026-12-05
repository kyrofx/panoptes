import CoreLocation
import Foundation

/// The time window the Insights screen summarizes. Each one charts distance by a
/// different unit: days for a week, weeks for a month, months for a year, years for all.
nonisolated enum InsightsPeriod: String, CaseIterable, Identifiable, Sendable {
    case week, month, year, all

    var id: String { rawValue }

    var label: String {
        switch self {
        case .week: "Week"
        case .month: "Month"
        case .year: "Year"
        case .all: "All"
        }
    }

    var bucket: Calendar.Component {
        switch self {
        case .week: .day
        case .month: .weekOfYear
        case .year: .month
        case .all: .year
        }
    }

    func interval(now: Date, firstSample: Date?, calendar: Calendar) -> DateInterval {
        let today = calendar.startOfDay(for: now)
        let start: Date =
            switch self {
            case .week: calendar.date(byAdding: .day, value: -6, to: today)!
            case .month: calendar.date(byAdding: .day, value: -29, to: today)!
            case .year: calendar.date(byAdding: .month, value: -11, to: calendar.dateInterval(of: .month, for: today)!.start)!
            case .all: calendar.startOfDay(for: min(firstSample ?? today, today))
            }
        return DateInterval(start: start, end: max(now, start))
    }
}

nonisolated struct DistanceBucket: Sendable, Identifiable {
    var start: Date
    var meters: Double
    var id: Date { start }
}

nonisolated struct ModeTotal: Sendable, Identifiable {
    var mode: TripMode
    var duration: TimeInterval
    var distance: CLLocationDistance
    var trips: Int
    var id: TripMode { mode }
}

nonisolated struct PlaceTime: Sendable, Identifiable {
    var placeID: Int
    var latitude: Double
    var longitude: Double
    var time: TimeInterval
    var visits: Int
    var id: Int { placeID }
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

/// One square of the personal heatmap.
nonisolated struct HeatCell: Sendable, Identifiable {
    var id: Int
    var corners: [CLLocationCoordinate2D]
    var center: CLLocationCoordinate2D
    var count: Int
    /// 0...1, on a log scale so a few busy cells don't wash out the rest.
    var intensity: Double
}

/// A ~5 km area you stayed in. The view reverse-geocodes one point per area to a city.
nonisolated struct CityCandidate: Sendable, Identifiable {
    var id: Int
    var latitude: Double
    var longitude: Double
    var time: TimeInterval
    var visits: Int
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

nonisolated struct CommuteTrip: Sendable, Identifiable {
    var date: Date
    var duration: TimeInterval
    /// From the first place to the second (for example dorm to classes).
    var outbound: Bool
    var id: Date { date }
}

nonisolated struct CommuteStats: Sendable {
    var first: PlaceTime
    var second: PlaceTime
    var trips: [CommuteTrip]
    var average: TimeInterval
    var median: TimeInterval
    /// Recent half minus earlier half; negative means faster lately.
    var trend: TimeInterval?
}

nonisolated struct TransitStats: Sendable {
    var trips: Int
    var duration: TimeInterval
    var distance: CLLocationDistance
    /// Share of all travel time spent on transit.
    var share: Double
}

nonisolated struct InsightsReport: Sendable {
    var period: InsightsPeriod
    var interval: DateInterval
    var pointCount: Int
    var totalDistance: CLLocationDistance
    var daysWithData: Int
    var buckets: [DistanceBucket]
    var modes: [ModeTotal]
    var topPlaces: [PlaceTime]
    var heatCells: [HeatCell]
    /// Cells around the busiest one, for the heatmap's starting camera.
    var heatFocus: [CLLocationCoordinate2D]
    var cities: [CityCandidate]
    var commute: CommuteStats?
    var transit: TransitStats
    var flights: [TimelineTrip]

    var isEmpty: Bool { pointCount == 0 }

    @concurrent static func make(_ analysis: HistoryAnalysis, period: InsightsPeriod, now: Date) async -> InsightsReport {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        let calendar = Calendar.current
        let interval = period.interval(now: now, firstSample: analysis.points.first?.timestamp, calendar: calendar)
        let points = slice(analysis.points, in: interval)
        let entries = TimelineBuilder.clip(analysis.entries, to: interval.start..<interval.end)
        let stays = entries.compactMap(\.stay)
        let trips = entries.compactMap(\.trip)

        let days = Set(points.map { calendar.startOfDay(for: $0.timestamp) })
        let total = trips.reduce(0) { $0 + $1.distance }
        let places = topPlaces(stays, analysis: analysis)
        let heatmap = heat(points)

        return InsightsReport(
            period: period,
            interval: interval,
            pointCount: points.count,
            totalDistance: total,
            daysWithData: days.count,
            buckets: buckets(trips, period: period, interval: interval, calendar: calendar),
            modes: modes(trips),
            topPlaces: Array(places.prefix(5)),
            heatCells: heatmap.cells,
            heatFocus: heatmap.focus,
            cities: cities(stays),
            commute: commute(entries, places: places, calendar: calendar),
            transit: transit(trips),
            flights: trips.filter(\.isFlight)
        )
    }

    // MARK: Pieces

    /// Points inside the interval (binary search; points are sorted by time).
    static func slice(_ points: [HistoryPoint], in interval: DateInterval) -> ArraySlice<HistoryPoint> {
        func lowerBound(_ date: Date) -> Int {
            var low = 0
            var high = points.count
            while low < high {
                let mid = (low + high) / 2
                if points[mid].timestamp < date { low = mid + 1 } else { high = mid }
            }
            return low
        }
        return points[lowerBound(interval.start)..<lowerBound(interval.end)]
    }

    static func buckets(_ trips: [TimelineTrip], period: InsightsPeriod, interval: DateInterval, calendar: Calendar) -> [DistanceBucket] {
        var totals: [Date: Double] = [:]
        var cursor = calendar.dateInterval(of: period.bucket, for: interval.start)?.start ?? interval.start
        while cursor < interval.end {
            totals[cursor] = 0
            guard let next = calendar.date(byAdding: period.bucket, value: 1, to: cursor) else { break }
            cursor = next
        }
        for trip in trips {
            guard let start = calendar.dateInterval(of: period.bucket, for: trip.start)?.start else { continue }
            totals[start, default: 0] += trip.distance
        }
        return totals.map { DistanceBucket(start: $0.key, meters: $0.value) }.sorted { $0.start < $1.start }
    }

    static func modes(_ trips: [TimelineTrip]) -> [ModeTotal] {
        var totals: [TripMode: ModeTotal] = [:]
        for trip in trips {
            totals[trip.mode, default: ModeTotal(mode: trip.mode, duration: 0, distance: 0, trips: 0)].duration += trip.duration
            totals[trip.mode]!.distance += trip.distance
            totals[trip.mode]!.trips += 1
        }
        return totals.values.sorted { $0.duration > $1.duration }
    }

    static func topPlaces(_ stays: [TimelineStay], analysis: HistoryAnalysis) -> [PlaceTime] {
        var totals: [Int: PlaceTime] = [:]
        for stay in stays {
            guard let id = stay.placeID else { continue }
            let place = analysis.places[id]
            totals[id, default: PlaceTime(placeID: id, latitude: place.latitude, longitude: place.longitude, time: 0, visits: 0)].time +=
                stay.duration
            totals[id]!.visits += 1
        }
        return totals.values.sorted { $0.time > $1.time }
    }

    /// Counts points in ~170 m squares and keeps the busiest few hundred.
    static func heat(_ points: ArraySlice<HistoryPoint>, maxCells: Int = 500) -> (cells: [HeatCell], focus: [CLLocationCoordinate2D]) {
        struct Key: Hashable {
            var row: Int
            var column: Int
        }
        let step = 0.0015
        var counts: [Key: Int] = [:]
        for point in points {
            let row = Int((point.latitude / step).rounded(.down))
            let lonStep = step / max(cos((Double(row) + 0.5) * step * .pi / 180), 0.1)
            counts[Key(row: row, column: Int((point.longitude / lonStep).rounded(.down))), default: 0] += 1
        }
        let busiest = counts.sorted { $0.value > $1.value }.prefix(maxCells)
        guard let peak = busiest.first?.value, peak > 0 else { return ([], []) }
        let cells = busiest.enumerated().map { index, item -> HeatCell in
            let lat0 = Double(item.key.row) * step
            let lonStep = step / max(cos((Double(item.key.row) + 0.5) * step * .pi / 180), 0.1)
            let lon0 = Double(item.key.column) * lonStep
            let corners = [
                CLLocationCoordinate2D(latitude: lat0, longitude: lon0),
                CLLocationCoordinate2D(latitude: lat0 + step, longitude: lon0),
                CLLocationCoordinate2D(latitude: lat0 + step, longitude: lon0 + lonStep),
                CLLocationCoordinate2D(latitude: lat0, longitude: lon0 + lonStep),
            ]
            let intensity = peak > 1 ? log(Double(item.value)) / log(Double(peak)) : 1
            return HeatCell(
                id: index, corners: corners,
                center: .init(latitude: lat0 + step / 2, longitude: lon0 + lonStep / 2),
                count: item.value, intensity: max(0.08, intensity))
        }
        let center = cells[0].center
        let focus = cells.filter { Haversine.distance($0.center, center) < 3000 }.flatMap(\.corners)
        return (cells, focus)
    }

    /// Groups stays into ~5 km areas. One reverse-geocode per area keeps MapKit's
    /// rate limit happy.
    static func cities(_ stays: [TimelineStay]) -> [CityCandidate] {
        struct Key: Hashable {
            var row: Int
            var column: Int
        }
        var areas: [Key: (best: TimelineStay, time: TimeInterval, visits: Int)] = [:]
        for stay in stays {
            let key = Key(row: Int((stay.latitude / 0.05).rounded(.down)), column: Int((stay.longitude / 0.05).rounded(.down)))
            if var area = areas[key] {
                area.time += stay.duration
                area.visits += 1
                if stay.duration > area.best.duration { area.best = stay }
                areas[key] = area
            } else {
                areas[key] = (stay, stay.duration, 1)
            }
        }
        return areas.values
            .sorted { $0.time > $1.time }
            .enumerated()
            .map { CityCandidate(id: $0, latitude: $1.best.latitude, longitude: $1.best.longitude, time: $1.time, visits: $1.visits) }
    }

    /// Door-to-door weekday trips between your two most visited places.
    static func commute(_ entries: [TimelineEntry], places: [PlaceTime], calendar: Calendar) -> CommuteStats? {
        let ranked = places.sorted { $0.visits > $1.visits }
        guard ranked.count >= 2, ranked[1].visits >= 3 else { return nil }
        let first = ranked[0]
        let second = ranked[1]
        let stays = entries.compactMap(\.stay)
        var trips: [CommuteTrip] = []
        for (a, b) in zip(stays, stays.dropFirst()) {
            guard let from = a.placeID, let to = b.placeID,
                Set([from, to]) == Set([first.placeID, second.placeID])
            else { continue }
            let weekday = calendar.component(.weekday, from: a.end)
            let duration = b.start.timeIntervalSince(a.end)
            guard (2...6).contains(weekday), duration > 0, duration < 2 * 3600 else { continue }
            trips.append(CommuteTrip(date: a.end, duration: duration, outbound: from == first.placeID))
        }
        guard trips.count >= 2 else { return nil }
        let durations = trips.map(\.duration).sorted()
        let average = durations.reduce(0, +) / Double(durations.count)
        let median = durations[durations.count / 2]
        var trend: TimeInterval?
        if trips.count >= 4 {
            let half = trips.count / 2
            let earlier = trips.prefix(half).map(\.duration)
            let recent = trips.suffix(trips.count - half).map(\.duration)
            trend = recent.reduce(0, +) / Double(recent.count) - earlier.reduce(0, +) / Double(earlier.count)
        }
        return CommuteStats(first: first, second: second, trips: trips, average: average, median: median, trend: trend)
    }

    static func transit(_ trips: [TimelineTrip]) -> TransitStats {
        let transit = trips.filter { $0.mode == .transit }
        let duration = transit.reduce(0) { $0 + $1.duration }
        let all = trips.reduce(0) { $0 + $1.duration }
        return TransitStats(
            trips: transit.count, duration: duration,
            distance: transit.reduce(0) { $0 + $1.distance },
            share: all > 0 ? duration / all : 0)
    }
}
