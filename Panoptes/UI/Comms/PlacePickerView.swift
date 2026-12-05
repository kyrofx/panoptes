import MapKit
import SwiftData
import SwiftUI

/// A named point picked from search, saved places, people or the current location.
struct PickedPlace: Hashable, Identifiable {
    var name: String
    var latitude: Double
    var longitude: Double
    var symbol = "mappin"

    var id: String { "\(name)|\(latitude)|\(longitude)" }
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }

    init(name: String, coordinate: CLLocationCoordinate2D, symbol: String = "mappin") {
        self.name = name
        latitude = coordinate.latitude
        longitude = coordinate.longitude
        self.symbol = symbol
    }
}

/// Search-as-you-type for addresses and points of interest (MKLocalSearchCompleter).
@Observable
final class PlaceSearchModel: NSObject, MKLocalSearchCompleterDelegate {
    var query = "" {
        didSet {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                results = []
            } else {
                completer.queryFragment = query
            }
        }
    }
    private(set) var results: [MKLocalSearchCompletion] = []
    @ObservationIgnored private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
        completer.region = .blacksburg
    }

    func bias(toward coordinate: CLLocationCoordinate2D?) {
        guard let coordinate else { return }
        completer.region = MKCoordinateRegion(center: coordinate, latitudinalMeters: 40_000, longitudinalMeters: 40_000)
    }

    func resolve(_ completion: MKLocalSearchCompletion) async -> PickedPlace? {
        guard let item = try? await MKLocalSearch(request: MKLocalSearch.Request(completion: completion)).start().mapItems.first
        else { return nil }
        return PickedPlace(name: item.name ?? completion.title, coordinate: item.location.coordinate)
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        MainActor.assumeIsolated { results = self.completer.results }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: any Error) {
        MainActor.assumeIsolated { results = [] }
    }
}

/// Pushed from a "Location" or "Destination" row. Calls `onPick` and pops itself.
struct PlacePickerView: View {
    var title = "Location"
    var includeMyLocation = false
    var suggestions: [PickedPlace] = []
    let onPick: (PickedPlace) -> Void

    @Environment(AppModel.self) private var model
    @Environment(LocationService.self) private var location
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \SavedPlace.name) private var places: [SavedPlace]
    @State private var search = PlaceSearchModel()
    @State private var resolving: String?

    var body: some View {
        List {
            if search.query.isEmpty {
                if includeMyLocation, let here = location.location {
                    row(PickedPlace(name: "My Location", coordinate: here.coordinate, symbol: "location.fill"), color: .blue)
                }
                if !suggestions.isEmpty {
                    Section("Suggested") {
                        ForEach(suggestions) { row($0, color: .orange) }
                    }
                }
                if !places.isEmpty {
                    Section("Places") {
                        ForEach(places) { place in
                            row(PickedPlace(name: place.name, coordinate: place.coordinate, symbol: place.symbol), color: .accentColor)
                        }
                    }
                }
                if let circles = model.circles {
                    let people = circles.everyone.compactMap { member in
                        circles.locations[member.id].map {
                            PickedPlace(name: member.name, coordinate: $0.coordinate, symbol: "person.fill")
                        }
                    }
                    if !people.isEmpty {
                        Section("People") {
                            ForEach(people) { row($0, color: .indigo) }
                        }
                    }
                }
            } else {
                ForEach(search.results, id: \.self) { completion in
                    Button {
                        Task {
                            resolving = completion.title
                            defer { resolving = nil }
                            if let place = await search.resolve(completion) { pick(place) }
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(completion.title).foregroundStyle(Color.primary)
                                if !completion.subtitle.isEmpty {
                                    Text(completion.subtitle).font(.footnote).foregroundStyle(Color.secondary)
                                }
                            }
                            Spacer()
                            if resolving == completion.title { ProgressView() }
                        }
                    }
                }
            }
        }
        .searchable(text: $search.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Maps")
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { search.bias(toward: location.location?.coordinate) }
    }

    private func row(_ place: PickedPlace, color: Color) -> some View {
        Button {
            pick(place)
        } label: {
            Label {
                Text(place.name).foregroundStyle(Color.primary)
            } icon: {
                IconTile(symbol: place.symbol, color: color)
            }
        }
    }

    private func pick(_ place: PickedPlace) {
        onPick(place)
        dismiss()
    }
}

extension TravelMode {
    var label: String {
        switch self {
        case .walking: "Walk"
        case .driving: "Drive"
        case .cycling: "Cycle"
        case .transit: "Transit"
        }
    }

    /// Best guess from what the phone is doing right now.
    init(activity: MotionActivity) {
        switch activity {
        case .automotive: self = .driving
        case .cycling: self = .cycling
        case .transit: self = .transit
        default: self = .walking
        }
    }
}
