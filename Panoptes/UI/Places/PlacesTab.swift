import CoreLocation
import SwiftData
import SwiftUI

struct PlacesTab: View {
    @Binding var detent: PresentationDetent
    @Environment(AppModel.self) private var model
    @Environment(MapCoordinator.self) private var map
    @Environment(LocationService.self) private var location
    @Environment(\.modelContext) private var context
    @Query(sort: \SavedPlace.name) private var places: [SavedPlace]
    @State private var editing: SavedPlace?
    @State private var isAdding = false
    @State private var insights = PlaceInsights()
    @State private var draft: PlaceDraft?

    var body: some View {
        let refs = places.map(PlaceRef.init)
        NavigationStack {
            Group {
                List {
                    if places.isEmpty && insights.isEmpty {
                        Section {
                            ContentUnavailableView {
                                Label("No Places", systemImage: "mappin.and.ellipse")
                            } description: {
                                Text("Save places like Home or Work to get notified on arrival and departure.")
                            } actions: {
                                Button("Add Place") { isAdding = true }
                                    .buttonStyle(.glassProminent)
                            }
                        }
                        .listRowBackground(Color.clear)
                    } else {
                        SuggestedPlacesSection(insights: insights, places: refs) { draft = $0 }
                        LikelyNextSection(insights: insights, places: refs)
                        if !places.isEmpty {
                            Section {
                                ForEach(places) { place in
                                    Button {
                                        map.focus(place.coordinate, distance: max(800, place.radius * 6))
                                        editing = place
                                    } label: {
                                        PlaceRow(place: place, me: location.location)
                                    }
                                    .tint(.primary)
                                }
                                .onDelete(perform: delete)
                            } footer: {
                                if places.count > GeofenceService.maxConditions {
                                    Text(
                                        "iOS can watch \(GeofenceService.maxConditions) places at once. Panoptes watches the nearest ones.")
                                }
                            }
                        }
                    }
                    CampusSection(detent: $detent)
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .contentMargins(.top, 4, for: .scrollContent)
            }
            // Smart places and predictions, recomputed when places, location or history change.
            .task(id: PlaceInsights.refreshKey(places: refs, here: location.location)) {
                await insights.refresh(model: model, places: refs, here: location.location)
            }
            .navigationTitle("Places")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add Place", systemImage: "plus") { isAdding = true }
                }
            }
        }
        .sheet(isPresented: $isAdding) {
            PlaceEditorView(place: nil)
        }
        .sheet(item: $editing) { place in
            PlaceEditorView(place: place)
        }
        .sheet(item: $draft) { draft in
            PlaceEditorView(place: nil, draft: draft)
        }
    }

    private func delete(at offsets: IndexSet) {
        for index in offsets { context.delete(places[index]) }
        try? context.save()
        Task { await model.syncGeofences() }
    }
}

private struct PlaceRow: View {
    let place: SavedPlace
    let me: CLLocation?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: place.symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Color.accentColor.gradient, in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text(place.name).font(.headline)
                HStack(spacing: 4) {
                    if let me {
                        let distance = me.distance(from: CLLocation(latitude: place.latitude, longitude: place.longitude))
                        Text(distance <= place.radius ? "You're here" : Format.distance(distance))
                        Text("·")
                    }
                    Text(alerts)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .contentShape(.rect)
    }

    private var alerts: String {
        switch (place.notifyOnArrival, place.notifyOnDeparture) {
        case (true, true): "Arrivals & departures"
        case (true, false): "Arrivals"
        case (false, true): "Departures"
        case (false, false): "No alerts"
        }
    }
}
