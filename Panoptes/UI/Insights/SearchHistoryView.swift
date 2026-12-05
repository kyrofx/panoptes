import CoreLocation
import SwiftData
import SwiftUI

/// Search past visits and trips by date, place name or activity ("christiansburg",
/// "driving december", "monday classes", "flight").
struct SearchHistoryView: View {
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @Query(sort: \SavedPlace.name) private var places: [SavedPlace]
    @State private var query = ""
    @State private var analysis: HistoryAnalysis?
    @State private var items: [HistorySearchItem] = []
    /// Place names by `PlaceCluster.id`, refreshed as lookups finish.
    @State private var placeNames: [Int: String] = [:]
    /// Lowercased name and city by `PlaceCluster.id`, so "christiansburg" finds the street addresses there.
    @State private var placeTerms: [Int: String] = [:]

    private var namer: PlaceNamer { .shared }

    var body: some View {
        List {
            if analysis == nil {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else if items.isEmpty {
                ContentUnavailableView(
                    "No History", systemImage: "magnifyingglass",
                    description: Text("Visits and trips appear here once history is recorded.")
                )
                .listRowBackground(Color.clear)
            } else {
                let groups = groupedByDay(filtered)
                if groups.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .listRowBackground(Color.clear)
                }
                ForEach(groups, id: \.day) { group in
                    Section {
                        ForEach(group.items) { item in
                            Button {
                                show(item.entry)
                            } label: {
                                row(item)
                            }
                            .tint(.primary)
                        }
                    } header: {
                        Text(group.day, format: .dateTime.weekday(.wide).month(.wide).day().year())
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Search History")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Places, dates or activities")
        .task(id: InsightsStore.shared.generation) { await load() }
        .onDisappear {
            map.playbackPath = []
            map.playbackMarker = nil
        }
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ item: HistorySearchItem) -> some View {
        switch item.entry {
        case .stay(let stay):
            StayRow(stay: stay, label: label(for: stay))
        case .trip(let trip):
            TripRow(trip: trip, route: route(for: item, trip: trip))
        }
    }

    private func label(for stay: TimelineStay) -> PlaceLabel {
        let refs = places.map(PlaceRef.init)
        if let place = PlaceRef.match(refs, stay.latitude, stay.longitude, slack: 25) {
            return PlaceLabel(name: place.name, symbol: place.symbol, isSaved: true)
        }
        return PlaceLabel(name: stay.placeID.flatMap { placeNames[$0] }, symbol: "mappin", isSaved: false)
    }

    private func route(for item: HistorySearchItem, trip: TimelineTrip) -> String? {
        if trip.isFlight { return TimelineEntryRow.flightRoute(trip) }
        let from = item.fromPlaceID.flatMap { placeNames[$0] }
        let to = item.toPlaceID.flatMap { placeNames[$0] }
        guard from != nil || to != nil else { return nil }
        return "\(from ?? "Somewhere") → \(to ?? "Somewhere")"
    }

    // MARK: Search

    private var filtered: [HistorySearchItem] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return items }
        return items.filter { item in
            var haystack = item.text
            for id in [item.placeID, item.fromPlaceID, item.toPlaceID].compactMap({ $0 }) {
                if let terms = placeTerms[id] { haystack += " " + terms }
            }
            if let trip = item.entry.trip, trip.isFlight, let route = TimelineEntryRow.flightRoute(trip) {
                haystack += " " + route.lowercased()
            }
            return terms.allSatisfy { haystack.contains($0) }
        }
    }

    private struct DayGroup {
        var day: Date
        var items: [HistorySearchItem]
    }

    private func groupedByDay(_ items: [HistorySearchItem]) -> [DayGroup] {
        Dictionary(grouping: items, by: \.day)
            .map { DayGroup(day: $0.key, items: $0.value.sorted { $0.entry.start > $1.entry.start }) }
            .sorted { $0.day > $1.day }
    }

    private func show(_ entry: TimelineEntry) {
        detent = .medium
        switch entry {
        case .stay(let stay):
            map.playbackPath = []
            map.playbackMarker = stay.coordinate
            map.focus(stay.coordinate, distance: 900)
        case .trip(let trip):
            map.playbackPath = trip.path
            map.playbackMarker = nil
            map.fit(trip.path)
        }
    }

    // MARK: Loading

    private func load() async {
        let analysis = await InsightsStore.shared.load(model)
        guard !Task.isCancelled else { return }
        items = await HistorySearchItem.make(analysis)
        self.analysis = analysis
        refreshNames()

        // Name the most visited places first; MapKit allows only so many lookups a minute.
        let refs = places.map(PlaceRef.init)
        let unnamed = analysis.places
            .filter { PlaceRef.match(refs, $0.latitude, $0.longitude, slack: 25) == nil }
            .sorted { $0.visits > $1.visits }
            .prefix(40)
            .map(\.coordinate)
        for start in stride(from: 0, to: unnamed.count, by: 5) where !Task.isCancelled {
            await namer.resolve(Array(unnamed[start..<min(start + 5, unnamed.count)]), limit: 5)
            refreshNames()
        }
        for trip in analysis.trips where trip.isFlight && !Task.isCancelled {
            _ = await namer.airport(near: trip.origin)
            _ = await namer.airport(near: trip.destination)
        }
    }

    private func refreshNames() {
        guard let analysis else { return }
        let refs = places.map(PlaceRef.init)
        var names: [Int: String] = [:]
        var terms: [Int: String] = [:]
        for place in analysis.places {
            let name = namer.label(for: place.coordinate, places: refs).name
            let city = namer.cached(near: place.coordinate).flatMap { $0.cityWithContext ?? $0.city }
            if let name { names[place.id] = name }
            terms[place.id] = [name, city].compactMap { $0 }.joined(separator: " ").lowercased()
        }
        placeNames = names
        placeTerms = terms
    }
}

/// One searchable visit or trip, with its date and activity words prepared in advance.
nonisolated struct HistorySearchItem: Sendable, Identifiable {
    var entry: TimelineEntry
    var day: Date
    /// Lowercased date forms and activity words.
    var text: String
    var placeID: Int?
    var fromPlaceID: Int?
    var toPlaceID: Int?

    var id: String { entry.id }

    @concurrent static func make(_ analysis: HistoryAnalysis) async -> [HistorySearchItem] {
        let calendar = Calendar.current
        let entries = analysis.entries
        var items: [HistorySearchItem] = []
        items.reserveCapacity(entries.count)
        var previousStay: Int?
        for (index, entry) in entries.enumerated() {
            let start = entry.start
            let dates = [
                start.formatted(.dateTime.weekday(.wide).month(.wide).day().year()),
                start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()),
                start.formatted(.dateTime.month(.defaultDigits).day().year()),
                start.formatted(.iso8601.year().month().day()),
            ].joined(separator: " ")
            var item = HistorySearchItem(entry: entry, day: calendar.startOfDay(for: start), text: "")
            switch entry {
            case .stay(let stay):
                item.placeID = stay.placeID
                item.text = "\(dates) visit stay"
                previousStay = stay.placeID
            case .trip(let trip):
                item.fromPlaceID = previousStay
                item.toPlaceID = entries[(index + 1)...].lazy.compactMap(\.stay).first?.placeID
                item.text = "\(dates) trip \(trip.mode.searchTerms)"
            }
            item.text = item.text.lowercased()
            items.append(item)
        }
        return items
    }
}
