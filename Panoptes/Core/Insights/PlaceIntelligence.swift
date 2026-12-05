import CoreLocation
import Foundation

/// A frequent stay that isn't a saved place yet.
nonisolated struct PlaceSuggestion: Sendable, Identifiable {
    var placeID: Int
    var latitude: Double
    var longitude: Double
    /// Days visited in the last 30.
    var days: Int
    var totalTime: TimeInterval
    /// `house.fill` when most of the time there is overnight, otherwise a pin.
    var symbol: String

    var id: Int { placeID }
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

/// A place you'll probably go next, from what you usually do at this time and day.
nonisolated struct PredictedDestination: Sendable, Identifiable {
    var placeID: Int
    var latitude: Double
    var longitude: Double
    var probability: Double
    /// Typical time you leave for it, today.
    var usualDeparture: Date
    var supportingTrips: Int

    var id: Int { placeID }
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

/// Values to prefill the place editor with (from a suggestion).
nonisolated struct PlaceDraft: Sendable, Identifiable {
    var name: String
    var symbol: String
    var coordinate: CLLocationCoordinate2D

    var id: String { "\(coordinate.latitude),\(coordinate.longitude)" }
}

nonisolated enum PlaceIntelligence {
    /// UserDefaults key for suggestions the user hid ([[latitude, longitude]]).
    static let hiddenSuggestionsKey = "insights.hiddenSuggestions"

    /// Smart places: places visited on 3+ days in the last 30 that aren't inside a saved
    /// place. Days, not stays, so one hotel weekend doesn't look like a regular spot.
    static func suggestions(
        from analysis: HistoryAnalysis,
        saved: [PlaceRef],
        hidden: [CLLocationCoordinate2D],
        now: Date,
        calendar: Calendar = .current,
        minimumDays: Int = 3,
        limit: Int = 3
    ) -> [PlaceSuggestion] {
        let since = now.addingTimeInterval(-30 * 86_400)
        var visits: [Int: (days: Set<Date>, time: TimeInterval)] = [:]
        for stay in analysis.stays where stay.end > since {
            guard let id = stay.placeID else { continue }
            let time = stay.end.timeIntervalSince(max(stay.start, since))
            visits[id, default: ([], 0)].days.insert(calendar.startOfDay(for: max(stay.start, since)))
            visits[id, default: ([], 0)].time += time
        }
        return
            visits
            .filter { $0.value.days.count >= minimumDays }
            .compactMap { id, value -> PlaceSuggestion? in
                let place = analysis.places[id]
                // Inside (or right next to) a saved place: already covered.
                if PlaceRef.match(saved, place.latitude, place.longitude, slack: 50) != nil { return nil }
                if hidden.contains(where: { Haversine.distance($0, place.coordinate) < HistoryAnalysis.clusterRadius }) { return nil }
                return PlaceSuggestion(
                    placeID: id, latitude: place.latitude, longitude: place.longitude,
                    days: value.days.count, totalTime: value.time,
                    symbol: place.overnightShare > 0.4 ? "house.fill" : "mappin"
                )
            }
            .sorted { ($0.days, $0.totalTime) > ($1.days, $1.totalTime) }
            .prefix(limit)
            .map { $0 }
    }

    /// Predictive destinations: past stay-to-stay transitions, weighted by how close their
    /// departure time and weekday are to now, and by how recent they are.
    static func predictions(
        from analysis: HistoryAnalysis,
        here: CLLocationCoordinate2D?,
        now: Date,
        calendar: Calendar = .current,
        limit: Int = 2
    ) -> [PredictedDestination] {
        let stays = analysis.stays.filter { $0.placeID != nil }
        guard stays.count >= 4 else { return [] }

        // Where you are now: the place under your location, or the stay you are in.
        let origin: Int? = {
            if let here {
                return analysis.places
                    .filter { Haversine.distance($0.coordinate, here) <= HistoryAnalysis.clusterRadius }
                    .min { Haversine.distance($0.coordinate, here) < Haversine.distance($1.coordinate, here) }?.id
            }
            return stays.last?.isOngoing == true ? stays.last?.placeID : nil
        }()

        let since = now.addingTimeInterval(-60 * 86_400)
        let nowHour = hourOfDay(now, calendar: calendar)
        let nowWeekday = calendar.component(.weekday, from: now)
        struct Transition {
            var from: Int
            var to: Int
            var weight: Double
            var hourOffset: Double
        }
        var transitions: [Transition] = []
        for (a, b) in zip(stays, stays.dropFirst()) {
            guard let from = a.placeID, let to = b.placeID, from != to,
                a.end > since, b.start.timeIntervalSince(a.end) < 6 * 3600
            else { continue }
            var offset = hourOfDay(a.end, calendar: calendar) - nowHour
            if offset > 12 { offset -= 24 } else if offset < -12 { offset += 24 }
            let timeWeight = exp(-(offset * offset) / (2 * 1.5 * 1.5))
            let weekday = calendar.component(.weekday, from: a.end)
            let dayWeight: Double = weekday == nowWeekday ? 1 : (isWeekend(weekday) == isWeekend(nowWeekday) ? 0.5 : 0.15)
            let recency = exp(-now.timeIntervalSince(a.end) / (30 * 86_400))
            transitions.append(Transition(from: from, to: to, weight: timeWeight * dayWeight * recency, hourOffset: offset))
        }

        // From here if we know where here is and have left it before; otherwise from anywhere.
        var relevant = transitions.filter { $0.from == origin }
        if relevant.isEmpty { relevant = transitions }
        var scores: [Int: (score: Double, offset: Double, count: Int)] = [:]
        for t in relevant where t.to != origin && t.weight > 0.01 {
            if let here, Haversine.distance(analysis.places[t.to].coordinate, here) <= HistoryAnalysis.clusterRadius { continue }
            if let here, Haversine.distance(analysis.places[t.to].coordinate, here) > 50_000 { continue }
            scores[t.to, default: (0, 0, 0)].score += t.weight
            scores[t.to, default: (0, 0, 0)].offset += t.weight * t.hourOffset
            if t.weight > 0.1 { scores[t.to, default: (0, 0, 0)].count += 1 }
        }
        let total = scores.values.reduce(0) { $0 + $1.score }
        guard total > 0 else { return [] }
        return
            scores
            .map { id, value in
                let place = analysis.places[id]
                let offset = value.offset / value.score
                return PredictedDestination(
                    placeID: id, latitude: place.latitude, longitude: place.longitude,
                    probability: value.score / total,
                    usualDeparture: now.addingTimeInterval(offset * 3600),
                    supportingTrips: value.count
                )
            }
            .filter { $0.probability >= 0.3 && $0.supportingTrips >= 2 && (scores[$0.placeID]?.score ?? 0) >= 0.6 }
            .sorted { $0.probability > $1.probability }
            .prefix(limit)
            .map { $0 }
    }

    static func hourOfDay(_ date: Date, calendar: Calendar) -> Double {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return Double(parts.hour ?? 0) + Double(parts.minute ?? 0) / 60
    }

    static func isWeekend(_ weekday: Int) -> Bool { weekday == 1 || weekday == 7 }
}
