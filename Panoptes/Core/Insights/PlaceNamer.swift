import CoreLocation
import Foundation
import MapKit
import Observation

/// A reverse-geocoded name for a spot, cached on disk.
nonisolated struct CachedPlaceName: Codable, Sendable {
    var latitude: Double
    var longitude: Double
    var name: String?
    var city: String?
    /// "Blacksburg, VA": the city with its region, for the visited-cities list.
    var cityWithContext: String?

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

nonisolated struct CachedAirport: Codable, Sendable {
    /// Where we searched from.
    var latitude: Double
    var longitude: Double
    var name: String?
    var city: String?
}

/// Names stays and finds airports. MapKit rate-limits geocoding, so requests run one at
/// a time, results are cached in Caches (on this iPhone only), and after a throttle error
/// lookups pause for a minute.
@Observable
final class PlaceNamer {
    static let shared = PlaceNamer()

    private(set) var names: [CachedPlaceName] = []
    private(set) var airports: [CachedAirport] = []
    private(set) var isResolving = false

    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var pausedUntil = Date.distantPast

    /// A cached name within this distance counts as the same spot.
    nonisolated static let matchRadius: CLLocationDistance = 80

    private static var fileURL: URL {
        URL.cachesDirectory.appending(path: "PanoptesPlaceNames.json")
    }

    private nonisolated struct Store: Codable {
        var names: [CachedPlaceName]
        var airports: [CachedAirport]
    }

    init() {
        if let data = try? Data(contentsOf: Self.fileURL),
            let store = try? JSONDecoder().decode(Store.self, from: data)
        {
            names = store.names
            airports = store.airports
        }
    }

    // MARK: Lookups (no network)

    func cached(near coordinate: CLLocationCoordinate2D) -> CachedPlaceName? {
        var best: CachedPlaceName?
        var bestDistance = Self.matchRadius
        for entry in names {
            let d = Haversine.distance(entry.coordinate, coordinate)
            if d <= bestDistance {
                best = entry
                bestDistance = d
            }
        }
        return best
    }

    func cachedAirport(near coordinate: CLLocationCoordinate2D) -> CachedAirport? {
        airports.first { Haversine.distance(.init(latitude: $0.latitude, longitude: $0.longitude), coordinate) < 5000 }
    }

    /// The saved place's name when the point is inside one, else the cached geocode.
    func label(for coordinate: CLLocationCoordinate2D, places: [PlaceRef]) -> PlaceLabel {
        if let place = PlaceRef.match(places, coordinate.latitude, coordinate.longitude, slack: 25) {
            return PlaceLabel(name: place.name, symbol: place.symbol, isSaved: true)
        }
        return PlaceLabel(name: cached(near: coordinate)?.name, symbol: "mappin", isSaved: false)
    }

    // MARK: Network

    /// Reverse-geocodes a spot if it isn't cached yet.
    @discardableResult
    func resolve(_ coordinate: CLLocationCoordinate2D) async -> CachedPlaceName? {
        if let hit = cached(near: coordinate) { return hit }
        let key = Self.key(coordinate)
        guard Date.now >= pausedUntil, !inFlight.contains(key),
            let request = MKReverseGeocodingRequest(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
        else { return nil }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        do {
            let item = try await request.mapItems.first
            let entry = CachedPlaceName(
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                name: item?.name ?? item?.address?.shortAddress,
                city: item?.addressRepresentations?.cityName,
                cityWithContext: item?.addressRepresentations?.cityWithContext
            )
            remember(entry)
            return entry
        } catch {
            handle(error, coordinate: coordinate)
            return nil
        }
    }

    /// Resolves several spots one after another, stopping early when throttled or cancelled.
    func resolve(_ coordinates: [CLLocationCoordinate2D], limit: Int = 25) async {
        let missing = coordinates.filter { cached(near: $0) == nil }.prefix(limit)
        guard !missing.isEmpty else { return }
        isResolving = true
        defer { isResolving = false }
        for coordinate in missing {
            if Task.isCancelled || Date.now < pausedUntil { break }
            await resolve(coordinate)
        }
    }

    /// The nearest airport to a point (within ~60 km), cached.
    func airport(near coordinate: CLLocationCoordinate2D) async -> CachedAirport? {
        if let hit = cachedAirport(near: coordinate) { return hit }
        guard Date.now >= pausedUntil else { return nil }
        let filter = MKPointOfInterestFilter(including: [.airport])
        var items: [MKMapItem] = []
        var succeeded = false
        // Nearby points of interest first (no text query, up to MapKit's maximum radius).
        let nearby = MKLocalPointsOfInterestRequest(center: coordinate, radius: MKLocalPointsOfInterestRequest.maxRadius)
        nearby.pointOfInterestFilter = filter
        if let response = try? await MKLocalSearch(request: nearby).start() {
            items = response.mapItems
            succeeded = true
        }
        if items.isEmpty {
            let search = MKLocalSearch.Request()
            search.naturalLanguageQuery = "airport"
            search.pointOfInterestFilter = filter
            search.resultTypes = .pointOfInterest
            search.region = MKCoordinateRegion(center: coordinate, latitudinalMeters: 120_000, longitudinalMeters: 120_000)
            do {
                items = try await MKLocalSearch(request: search).start().mapItems
                succeeded = true
            } catch {
                // "No results" is an answer worth caching; network and throttle errors aren't.
                if (error as? MKError)?.code == .placemarkNotFound { succeeded = true }
                handle(error, coordinate: nil)
            }
        }
        guard succeeded else { return nil }
        let nearest =
            items
            .filter { Haversine.distance($0.location.coordinate, coordinate) < 60_000 }
            .min { Haversine.distance($0.location.coordinate, coordinate) < Haversine.distance($1.location.coordinate, coordinate) }
        let entry = CachedAirport(
            latitude: coordinate.latitude, longitude: coordinate.longitude,
            name: nearest?.name, city: nearest?.addressRepresentations?.cityName)
        airports.append(entry)
        save()
        return entry
    }

    /// Clears the cache. Called when history is deleted, since names reveal visited places.
    func clear() {
        names = []
        airports = []
        try? FileManager.default.removeItem(at: Self.fileURL)
    }

    // MARK: Private

    private func handle(_ error: Error, coordinate: CLLocationCoordinate2D?) {
        switch (error as? MKError)?.code {
        case .loadingThrottled:
            pausedUntil = .now.addingTimeInterval(60)
        case .placemarkNotFound:
            // Remember there's nothing here so we don't ask again.
            if let coordinate { remember(CachedPlaceName(latitude: coordinate.latitude, longitude: coordinate.longitude)) }
        default:
            break
        }
    }

    private func remember(_ entry: CachedPlaceName) {
        names.append(entry)
        if names.count > 3000 { names.removeFirst(names.count - 3000) }
        save()
    }

    private func save() {
        let store = Store(names: names, airports: airports)
        guard let data = try? JSONEncoder().encode(store) else { return }
        try? data.write(to: Self.fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func key(_ coordinate: CLLocationCoordinate2D) -> String {
        String(format: "%.4f,%.4f", coordinate.latitude, coordinate.longitude)
    }
}

/// What to call a stay in the timeline.
nonisolated struct PlaceLabel: Sendable, Hashable {
    var name: String?
    var symbol: String
    var isSaved: Bool
}

extension CachedAirport {
    /// "Roanoke-Blacksburg Regional" rather than "Roanoke-Blacksburg Regional Airport".
    nonisolated var shortName: String? {
        guard let name else { return nil }
        for suffix in [" International Airport", " Airport"] where name.hasSuffix(suffix) && name.count > suffix.count + 2 {
            return String(name.dropLast(suffix.count))
        }
        return name
    }
}
