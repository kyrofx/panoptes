import MapKit
import SwiftData
import SwiftUI

/// Create or edit a saved place: drag the map under the pin, set the radius, choose alerts.
struct PlaceEditorView: View {
    let place: SavedPlace?
    /// Prefill for a new place (from a Suggested place).
    var draft: PlaceDraft? = nil
    @Environment(AppModel.self) private var model
    @Environment(LocationService.self) private var location
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var symbol = "house.fill"
    @State private var center = MKCoordinateRegion.blacksburg.center
    @State private var radius: Double = 150
    @State private var notifyOnArrival = true
    @State private var notifyOnDeparture = true
    @State private var shareEvents = true
    @State private var camera: MapCameraPosition = .region(.blacksburg)
    @State private var search = ""
    @State private var isSearching = false
    @State private var confirmDelete = false

    static let symbols = [
        "house.fill", "building.2.fill", "briefcase.fill", "graduationcap.fill", "books.vertical.fill",
        "cart.fill", "fork.knife", "cup.and.saucer.fill", "dumbbell.fill", "heart.fill",
        "cross.case.fill", "car.fill", "bus.fill", "tree.fill", "star.fill", "mappin",
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    mapPicker
                        .frame(height: 240)
                        .listRowInsets(.init())
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search for an address", text: $search)
                            .submitLabel(.search)
                            .onSubmit { Task { await runSearch() } }
                        if isSearching { ProgressView() }
                    }
                    Button("Use Current Location", systemImage: "location.fill") {
                        if let here = location.location?.coordinate { move(to: here) }
                    }
                    .disabled(location.location == nil)
                }

                Section("Name") {
                    TextField("Home", text: $name)
                        .textInputAutocapitalization(.words)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 10) {
                        ForEach(Self.symbols, id: \.self) { item in
                            Button {
                                symbol = item
                            } label: {
                                Image(systemName: item)
                                    .font(.system(size: 15, weight: .semibold))
                                    .frame(width: 34, height: 34)
                                    .foregroundStyle(symbol == item ? .white : .primary)
                                    .background(symbol == item ? Color.accentColor : Color.secondary.opacity(0.12), in: .circle)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(item)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    VStack(alignment: .leading) {
                        LabeledContent("Radius", value: Format.distance(radius))
                        Slider(value: $radius, in: 50...1000, step: 25)
                    }
                } footer: {
                    Text("A larger radius triggers alerts more reliably; iOS needs at least about 100 m to be dependable.")
                }

                Section {
                    Toggle("Notify on Arrival", isOn: $notifyOnArrival)
                    Toggle("Notify on Departure", isOn: $notifyOnDeparture)
                    Toggle("Tell My Circles", isOn: $shareEvents)
                } footer: {
                    Text("When on, people in circles you share with are told when you arrive at or leave this place.")
                }

                if place != nil {
                    Section {
                        Button("Delete Place", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            .navigationTitle(place == nil ? "New Place" : "Edit Place")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") { Task { await save() } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .confirmationDialog("Delete \(place?.name ?? "this place")?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete Place", role: .destructive) { Task { await deletePlace() } }
            }
        }
        .onAppear(perform: load)
    }

    private var mapPicker: some View {
        Map(position: $camera) {
            MapCircle(center: center, radius: radius)
                .foregroundStyle(Color("AccentColor").opacity(0.18))
                .stroke(Color("AccentColor"), lineWidth: 2)
            UserAnnotation()
        }
        .mapControlVisibility(.hidden)
        .onMapCameraChange(frequency: .continuous) { context in
            center = context.region.center
        }
        .overlay {
            Image(systemName: symbol)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.tint, in: .circle)
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .shadow(radius: 3)
                .allowsHitTesting(false)
        }
    }

    private func load() {
        if let place {
            name = place.name
            symbol = place.symbol
            radius = place.radius
            notifyOnArrival = place.notifyOnArrival
            notifyOnDeparture = place.notifyOnDeparture
            shareEvents = place.shareEventsWithCircles
            move(to: place.coordinate)
        } else if let draft {
            name = draft.name
            symbol = draft.symbol
            move(to: draft.coordinate)
        } else if let here = location.location?.coordinate {
            move(to: here)
        }
    }

    private func move(to coordinate: CLLocationCoordinate2D) {
        center = coordinate
        withAnimation {
            camera = .region(
                MKCoordinateRegion(center: coordinate, latitudinalMeters: max(radius * 5, 600), longitudinalMeters: max(radius * 5, 600)))
        }
    }

    private func runSearch() async {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        isSearching = true
        defer { isSearching = false }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.region = MKCoordinateRegion(center: center, latitudinalMeters: 50_000, longitudinalMeters: 50_000)
        guard let item = try? await MKLocalSearch(request: request).start().mapItems.first else { return }
        move(to: item.location.coordinate)
        if name.isEmpty { name = item.name ?? "" }
    }

    private func save() async {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let target = place ?? SavedPlace(name: trimmed, symbol: symbol, coordinate: center, radius: radius)
        target.name = trimmed
        target.symbol = symbol
        target.coordinate = center
        target.radius = radius
        target.notifyOnArrival = notifyOnArrival
        target.notifyOnDeparture = notifyOnDeparture
        target.shareEventsWithCircles = shareEvents
        if place == nil { context.insert(target) }
        try? context.save()
        if notifyOnArrival || notifyOnDeparture { _ = await NotificationService.requestAuthorization() }
        await model.syncGeofences()
        dismiss()
    }

    private func deletePlace() async {
        guard let place else { return }
        context.delete(place)
        try? context.save()
        await model.syncGeofences()
        dismiss()
    }
}
