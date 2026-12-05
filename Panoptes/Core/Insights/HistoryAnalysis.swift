import CoreLocation
import Foundation
import Observation
import SwiftData

/// Stays at the same spot (within about 150 m), grouped into one place.
nonisolated struct PlaceCluster: Sendable, Identifiable {
    var id: Int
    var latitude: Double
    var longitude: Double
    var visits: Int
    var totalTime: TimeInterval
    var firstVisit: Date
    var lastVisit: Date
    /// Share of the time spent here between 10 PM and 6 AM (a hint that it's home).
    var overnightShare: Double

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

/// The whole history, segmented once and shared by Insights, Search History and the
/// Places tab's suggestions and predictions.
nonisolated struct HistoryAnalysis: Sendable {
    var points: [HistoryPoint]
    var entries: [TimelineEntry]
    var places: [PlaceCluster]

    var stays: [TimelineStay] { entries.compactMap(\.stay) }
    var trips: [TimelineTrip] { entries.compactMap(\.trip) }
    var isEmpty: Bool { points.isEmpty }

    static let empty = HistoryAnalysis(points: [], entries: [], places: [])

    static let clusterRadius: CLLocationDistance = 150

    /// Segments the points and clusters stays into places. Runs off the main actor.
    @concurrent static func make(_ points: [HistoryPoint], now: Date) async -> HistoryAnalysis {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        var entries = TimelineBuilder.build(points, now: now)
        let places = cluster(&entries)
        return HistoryAnalysis(points: points, entries: entries, places: places)
    }

    /// Greedy clustering in time order: each stay joins the nearest place within
    /// `clusterRadius`, otherwise it starts a new one. Writes `placeID` into each stay.
    static func cluster(_ entries: inout [TimelineEntry]) -> [PlaceCluster] {
        var places: [PlaceCluster] = []
        var weights: [Double] = []
        let calendar = Calendar.current
        for index in entries.indices {
            guard case .stay(var stay) = entries[index] else { continue }
            let overnight = overnightTime(stay, calendar: calendar)
            var best: Int?
            var bestDistance = clusterRadius
            for (i, place) in places.enumerated() {
                let d = Haversine.distance(place.latitude, place.longitude, stay.latitude, stay.longitude)
                if d <= bestDistance {
                    best = i
                    bestDistance = d
                }
            }
            if let best {
                var place = places[best]
                // Weight the center by visit count so it settles on the usual spot.
                let w = weights[best]
                place.latitude = (place.latitude * w + stay.latitude) / (w + 1)
                place.longitude = (place.longitude * w + stay.longitude) / (w + 1)
                let overnightBefore = place.overnightShare * place.totalTime
                place.visits += 1
                place.totalTime += stay.duration
                place.overnightShare = place.totalTime > 0 ? (overnightBefore + overnight) / place.totalTime : 0
                place.lastVisit = stay.end
                places[best] = place
                weights[best] = w + 1
                stay.placeID = best
            } else {
                stay.placeID = places.count
                places.append(
                    PlaceCluster(
                        id: places.count, latitude: stay.latitude, longitude: stay.longitude, visits: 1,
                        totalTime: stay.duration, firstVisit: stay.start, lastVisit: stay.end,
                        overnightShare: stay.duration > 0 ? overnight / stay.duration : 0
                    ))
                weights.append(1)
            }
            entries[index] = .stay(stay)
        }
        return places
    }

    /// Seconds of the stay that fall between 10 PM and 6 AM.
    static func overnightTime(_ stay: TimelineStay, calendar: Calendar) -> TimeInterval {
        var total: TimeInterval = 0
        guard var day = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: stay.start)) else { return 0 }
        while day < stay.end {
            // Calendar math, so the night is still 10 PM to 6 AM on daylight-saving days.
            guard let next = calendar.date(byAdding: .day, value: 1, to: day),
                let nightStart = calendar.date(bySettingHour: 22, minute: 0, second: 0, of: day),
                let nightEnd = calendar.date(bySettingHour: 6, minute: 0, second: 0, of: next)
            else { break }
            let overlap = min(stay.end, nightEnd).timeIntervalSince(max(stay.start, nightStart))
            if overlap > 0 { total += overlap }
            day = next
        }
        return total
    }
}

/// Shared cache of the analyzed history. Rebuilt only when the history changes, and then
/// incrementally: new samples are fetched and appended, and only a deletion or an older
/// sample arriving (iCloud sync, sample data) causes a full reload.
@Observable
final class InsightsStore {
    static let shared = InsightsStore()

    private(set) var analysis: HistoryAnalysis?
    private(set) var isLoading = false
    /// Bumped whenever the history is replaced, so views can reload.
    private(set) var generation = 0

    @ObservationIgnored private var fingerprint: HistoryFingerprint?
    @ObservationIgnored private var inflight: Task<HistoryAnalysis, Never>?
    @ObservationIgnored private var inflightFingerprint: HistoryFingerprint?

    /// The analyzed history, reusing the cached copy when nothing changed.
    func load(_ model: AppModel) async -> HistoryAnalysis {
        model.history.flush()
        return await load(container: model.container)
    }

    /// Fetching happens on the main actor in batches; segmentation runs in the background.
    func load(container: ModelContainer) async -> HistoryAnalysis {
        let context = ModelContext(container)
        let current = HistoryLoader.fingerprint(in: context)
        if let analysis, current == fingerprint { return analysis }
        if let inflight, inflightFingerprint == current { return await inflight.value }

        isLoading = true
        let previous = analysis
        let previousFingerprint = fingerprint
        let task = Task { () -> HistoryAnalysis in
            // Only newer samples were added: fetch those and re-segment (segmenting is cheap).
            if let previous, let old = previousFingerprint, let newest = old.newest, current.count > old.count {
                let added = await HistoryLoader.points(in: context, after: newest)
                if previous.points.count + added.count == current.count {
                    return await HistoryAnalysis.make(previous.points + added, now: .now)
                }
            }
            let points = await HistoryLoader.points(in: context, from: .distantPast, to: .distantFuture)
            return await HistoryAnalysis.make(points, now: .now)
        }
        inflight = task
        inflightFingerprint = current
        let result = await task.value
        // Keep it unless the history was replaced (or a newer load started) meanwhile.
        if inflightFingerprint == current {
            inflight = nil
            inflightFingerprint = nil
            analysis = result
            fingerprint = current
        }
        isLoading = false
        return result
    }

    /// Forget the cached analysis (after deleting or generating history).
    func invalidate() {
        analysis = nil
        fingerprint = nil
        inflight = nil
        inflightFingerprint = nil
        generation += 1
    }

    /// Delete All History: drop everything derived from it too. Cached place names and
    /// hidden suggestions are coordinates of places you went.
    func forgetHistory() {
        invalidate()
        PlaceNamer.shared.clear()
        UserDefaults.standard.removeObject(forKey: PlaceIntelligence.hiddenSuggestionsKey)
    }
}
