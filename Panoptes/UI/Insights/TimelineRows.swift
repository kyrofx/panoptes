import CoreLocation
import SwiftUI

// Rows shared by History's timeline, Search History and Insights.

nonisolated enum InsightsFormat {
    /// "2 hr, 25 min", "12 min", "3 days, 4 hr".
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int((max(seconds, 0) / 60).rounded())
        if minutes < 1 { return "Under 1 min" }
        return Duration.seconds(Double(minutes * 60))
            .formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
    }

    /// "9:05 – 11:30 AM".
    static func timeRange(_ start: Date, _ end: Date) -> String {
        (start..<max(end, start)).formatted(.interval.hour().minute())
    }

    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }
}

/// Distances for charts, in the same unit `Format.distance` uses for long distances.
nonisolated enum DistanceUnit {
    static var usesMiles: Bool { Locale.current.measurementSystem != .metric }
    static var symbol: String { usesMiles ? "mi" : "km" }
    static func value(_ meters: Double) -> Double { meters / (usesMiles ? 1609.344 : 1000) }
}

struct StayRow: View {
    let stay: TimelineStay
    let label: PlaceLabel
    var showsDate = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: label.symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background((label.isSaved ? Color.accentColor : Color.purple).gradient, in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text(label.name ?? "Unnamed Place")
                    .font(.headline)
                    .foregroundStyle(label.name == nil ? .secondary : .primary)
                    .lineLimit(1)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        let times =
            stay.isOngoing
            ? "Since \(stay.start.formatted(date: .omitted, time: .shortened))"
            : InsightsFormat.timeRange(stay.start, stay.end)
        let text = "\(times) · \(InsightsFormat.duration(stay.duration))"
        return showsDate ? "\(InsightsFormat.day(stay.start)) · \(text)" : text
    }
}

struct TripRow: View {
    let trip: TimelineTrip
    /// "Dorm → Classes", or the airports for a flight.
    var route: String?
    var showsDate = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: trip.mode.symbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(trip.mode.color)
                .frame(width: 34, height: 34)
                .background(trip.mode.color.opacity(0.15), in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(trip.isFlight ? "Flight" : trip.mode.label) · \(Format.distance(trip.distance))")
                    .font(.subheadline.weight(.semibold))
                if let route {
                    Text(route)
                        .font(.footnote)
                        .lineLimit(2)
                }
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        let text = "\(InsightsFormat.timeRange(trip.start, trip.end)) · \(InsightsFormat.duration(trip.duration))"
        return showsDate ? "\(InsightsFormat.day(trip.start)) · \(text)" : text
    }
}

/// A timeline entry named from saved places and the geocode cache.
struct TimelineEntryRow: View {
    let entry: TimelineEntry
    let places: [PlaceRef]
    var showsDate = false

    var body: some View {
        switch entry {
        case .stay(let stay):
            StayRow(stay: stay, label: PlaceNamer.shared.label(for: stay.coordinate, places: places), showsDate: showsDate)
        case .trip(let trip):
            TripRow(trip: trip, route: trip.isFlight ? Self.flightRoute(trip) : nil, showsDate: showsDate)
        }
    }

    /// "Roanoke-Blacksburg Regional → Ronald Reagan Washington National", once looked up.
    static func flightRoute(_ trip: TimelineTrip) -> String? {
        let namer = PlaceNamer.shared
        let from = namer.cachedAirport(near: trip.origin)?.shortName
        let to = namer.cachedAirport(near: trip.destination)?.shortName
        guard from != nil || to != nil else { return nil }
        return "\(from ?? "Unknown airport") → \(to ?? "Unknown airport")"
    }
}
