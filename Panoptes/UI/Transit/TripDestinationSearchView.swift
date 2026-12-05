import MapKit
import SwiftData
import SwiftUI

/// Picks a destination for Route Options: someone in your circle, a saved place, a bus stop,
/// or a place from Apple Maps search.
struct TripDestinationSearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(TransitStore.self) private var transit
    @Query(sort: \SavedPlace.name) private var places: [SavedPlace]
    @State private var query = ""
    @State private var results: [SearchResult] = []

    private struct SearchResult: Identifiable {
        let id = UUID()
        let name: String
        let detail: String?
        let coordinate: CLLocationCoordinate2D
    }

    var body: some View {
        List {
            let people = matchingPeople
            if !people.isEmpty {
                Section("People") {
                    ForEach(people) { member in
                        NavigationLink(value: TransitRoute.trip(.member(member.id))) {
                            Label {
                                Text(member.name)
                            } icon: {
                                AvatarView(name: member.name, url: member.avatarURL, size: 30)
                            }
                        }
                    }
                }
            }

            let savedPlaces = matchingPlaces
            if !savedPlaces.isEmpty {
                Section("Places") {
                    ForEach(savedPlaces) { place in
                        NavigationLink(
                            value: TransitRoute.trip(.place(name: place.name, latitude: place.latitude, longitude: place.longitude))
                        ) {
                            Label {
                                Text(place.name)
                            } icon: {
                                IconTile(symbol: place.symbol, color: .accentColor)
                            }
                        }
                    }
                }
            }

            if !query.isEmpty {
                let stops = matchingStops
                if !stops.isEmpty {
                    Section("Bus Stops") {
                        ForEach(stops) { stop in
                            NavigationLink(value: TransitRoute.trip(.stop(stop.id))) {
                                HStack {
                                    Label {
                                        Text(stop.name)
                                    } icon: {
                                        IconTile(symbol: "bus", color: .orange)
                                    }
                                    Spacer()
                                    HStack(spacing: 3) {
                                        ForEach(stop.routeIDs.prefix(3), id: \.self) { id in
                                            RouteBadge(route: transit.routes[id], id: id, compact: true)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if !results.isEmpty {
                    Section("Maps") {
                        ForEach(results) { result in
                            NavigationLink(
                                value: TransitRoute.trip(
                                    .place(
                                        name: result.name, latitude: result.coordinate.latitude,
                                        longitude: result.coordinate.longitude))
                            ) {
                                Label {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(result.name)
                                        if let detail = result.detail {
                                            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                } icon: {
                                    IconTile(symbol: "mappin", color: .red)
                                }
                            }
                        }
                    }
                }
            } else if people.isEmpty && savedPlaces.isEmpty {
                ContentUnavailableView(
                    "Where To?", systemImage: "magnifyingglass",
                    description: Text("Search for a place, a bus stop or someone in your circle.")
                )
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .navigationTitle("Directions")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Places, stops and people")
        .task(id: query) { await search() }
    }

    private var matchingPeople: [Member] {
        guard let circles = model.circles else { return [] }
        return circles.visibleMembers.filter {
            circles.locations[$0.id] != nil && (query.isEmpty || $0.name.localizedStandardContains(query))
        }
    }

    private var matchingPlaces: [SavedPlace] {
        places.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
    }

    private var matchingStops: [BTStop] {
        transit.stops.values
            .filter { $0.name.localizedStandardContains(query) || $0.id == query }
            .sorted { $0.name < $1.name }
            .prefix(8)
            .map { $0 }
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard text.count >= 2 else {
            results = []
            return
        }
        try? await Task.sleep(for: .milliseconds(350))  // debounce typing
        guard !Task.isCancelled else { return }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        request.region = .blacksburg
        guard let response = try? await MKLocalSearch(request: request).start(), !Task.isCancelled else { return }
        results = response.mapItems.prefix(8).map { item in
            SearchResult(name: item.name ?? text, detail: item.address?.shortAddress, coordinate: item.location.coordinate)
        }
    }
}
