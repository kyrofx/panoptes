import CoreLocation
import MapKit
import Observation
import SwiftUI

/// Smart places and predicted destinations for the Places tab, from on-device history.
@Observable
final class PlaceInsights {
    private(set) var suggestions: [PlaceSuggestion] = []
    private(set) var predictions: [PredictedDestination] = []
    /// Travel time to each predicted place, by `placeID`.
    private(set) var travelTimes: [Int: TravelTime] = [:]

    struct TravelTime {
        var seconds: TimeInterval
        var isWalking: Bool
    }

    private static let hiddenKey = PlaceIntelligence.hiddenSuggestionsKey

    var isEmpty: Bool { suggestions.isEmpty && predictions.isEmpty }

    /// Changes when saved places, your location (to about 100 m) or the history change.
    static func refreshKey(places: [PlaceRef], here: CLLocation?) -> String {
        let saved = places.map { String(format: "%.5f,%.5f,%.0f", $0.latitude, $0.longitude, $0.radius) }.joined(separator: ";")
        let location = here.map { String(format: "%.3f,%.3f", $0.coordinate.latitude, $0.coordinate.longitude) } ?? "-"
        return "\(saved)|\(location)|\(InsightsStore.shared.generation)"
    }

    func refresh(model: AppModel, places: [PlaceRef], here: CLLocation?) async {
        let analysis = await InsightsStore.shared.load(model)
        guard !Task.isCancelled else { return }
        let now = Date.now
        suggestions = PlaceIntelligence.suggestions(from: analysis, saved: places, hidden: hidden, now: now)
        predictions = PlaceIntelligence.predictions(from: analysis, here: here?.coordinate, now: now)

        let unnamed = (suggestions.map(\.coordinate) + predictions.map(\.coordinate))
            .filter { PlaceRef.match(places, $0.latitude, $0.longitude, slack: 25) == nil }
        await PlaceNamer.shared.resolve(unnamed, limit: 6)

        var times: [Int: TravelTime] = [:]
        if let here {
            for prediction in predictions where !Task.isCancelled {
                if let time = await Self.travelTime(from: here, to: prediction.coordinate) { times[prediction.placeID] = time }
            }
        }
        travelTimes = times
    }

    /// "Not interested": stop suggesting this spot.
    func hide(_ suggestion: PlaceSuggestion) {
        var stored = UserDefaults.standard.array(forKey: Self.hiddenKey) as? [[Double]] ?? []
        stored.append([suggestion.latitude, suggestion.longitude])
        UserDefaults.standard.set(stored, forKey: Self.hiddenKey)
        suggestions.removeAll { $0.id == suggestion.id }
    }

    private var hidden: [CLLocationCoordinate2D] {
        (UserDefaults.standard.array(forKey: Self.hiddenKey) as? [[Double]] ?? [])
            .filter { $0.count == 2 }
            .map { CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) }
    }

    /// Walking under 1.5 km, driving beyond.
    private static func travelTime(from here: CLLocation, to destination: CLLocationCoordinate2D) async -> TravelTime? {
        let target = CLLocation(latitude: destination.latitude, longitude: destination.longitude)
        let walking = here.distance(from: target) < 1500
        let request = MKDirections.Request()
        request.source = MKMapItem(location: here, address: nil)
        request.destination = MKMapItem(location: target, address: nil)
        request.transportType = walking ? .walking : .automobile
        guard let eta = try? await MKDirections(request: request).calculateETA() else { return nil }
        return TravelTime(seconds: eta.expectedTravelTime, isWalking: walking)
    }
}

/// "Suggested": frequent stays that aren't saved places yet, with an Add button.
struct SuggestedPlacesSection: View {
    let insights: PlaceInsights
    let places: [PlaceRef]
    let onAdd: (PlaceDraft) -> Void
    @Environment(MapCoordinator.self) private var map

    var body: some View {
        if !insights.suggestions.isEmpty {
            Section {
                ForEach(insights.suggestions) { suggestion in
                    let name = PlaceNamer.shared.cached(near: suggestion.coordinate)?.name
                    HStack(spacing: 12) {
                        Image(systemName: suggestion.symbol)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 40, height: 40)
                            .background(Color.accentColor.opacity(0.15), in: .circle)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name ?? "Frequent Place").font(.headline).lineLimit(1)
                            Text("Visited on \(suggestion.days) of the last 30 days")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Button("Add") {
                            onAdd(PlaceDraft(name: name ?? "", symbol: suggestion.symbol, coordinate: suggestion.coordinate))
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                    }
                    .padding(.vertical, 2)
                    .contentShape(.rect)
                    .onTapGesture { map.focus(suggestion.coordinate, distance: 800) }
                    .swipeActions {
                        Button("Hide", systemImage: "eye.slash") { insights.hide(suggestion) }
                    }
                }
            } header: {
                Text("Suggested")
            } footer: {
                Text("Places you go often, found on this iPhone from your history.")
            }
        }
    }
}

/// "Likely Next": where you usually go from here at this time.
struct LikelyNextSection: View {
    let insights: PlaceInsights
    let places: [PlaceRef]
    @Environment(MapCoordinator.self) private var map

    var body: some View {
        if !insights.predictions.isEmpty {
            Section("Likely Next") {
                ForEach(insights.predictions) { prediction in
                    let label = PlaceNamer.shared.label(for: prediction.coordinate, places: places)
                    Button {
                        map.focus(prediction.coordinate, distance: 1200)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: label.isSaved ? label.symbol : "arrow.triangle.turn.up.right.diamond.fill")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .background(Color.accentColor.gradient, in: .circle)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(label.name ?? "Frequent Place").font(.headline).lineLimit(1)
                                Text(detail(prediction))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 2)
                        .contentShape(.rect)
                    }
                    .tint(.primary)
                }
            }
        }
    }

    private func detail(_ prediction: PredictedDestination) -> String {
        var parts: [String] = []
        if let time = insights.travelTimes[prediction.placeID] {
            parts.append("\(InsightsFormat.duration(time.seconds)) \(time.isWalking ? "walk" : "drive")")
        }
        parts.append("Usually around \(prediction.usualDeparture.formatted(date: .omitted, time: .shortened))")
        return parts.joined(separator: " · ")
    }
}
