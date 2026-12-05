import MapKit

/// MapKit directions shared by Route Options, departure reminders and Catch the Bus.
///
/// MapKit throttles directions requests per app, so callers ask for only a few routes at a
/// time, one after another, and walking times are cached for a minute.
enum Directions {
    /// Walking time for a straight-line distance: 1.3 m/s, with 30% added for the street grid.
    static func estimatedWalk(_ meters: CLLocationDistance) -> TimeInterval {
        meters * 1.3 / 1.3
    }

    static func route(
        from origin: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D,
        transport: MKDirectionsTransportType
    ) async throws -> MKRoute {
        let request = MKDirections.Request()
        request.source = MKMapItem(location: CLLocation(latitude: origin.latitude, longitude: origin.longitude), address: nil)
        request.destination = MKMapItem(
            location: CLLocation(latitude: destination.latitude, longitude: destination.longitude), address: nil)
        request.transportType = transport
        let response = try await MKDirections(request: request).calculate()
        guard let route = response.routes.first else { throw MKError(.directionsNotFound) }
        return route
    }

    private static var walkCache: [String: (time: TimeInterval, at: Date)] = [:]

    /// Walking time from `origin` to `destination`: MapKit's estimate (cached for a minute), or a
    /// straight-line estimate when MapKit can't answer.
    static func walkingTime(from origin: CLLocation?, to destination: CLLocationCoordinate2D) async -> TimeInterval? {
        guard let origin else { return nil }
        let key = String(
            format: "%.4f,%.4f>%.4f,%.4f", origin.coordinate.latitude, origin.coordinate.longitude,
            destination.latitude, destination.longitude)
        if let cached = walkCache[key], cached.at.timeIntervalSinceNow > -60 { return cached.time }

        let request = MKDirections.Request()
        request.source = MKMapItem(location: origin, address: nil)
        request.destination = MKMapItem(
            location: CLLocation(latitude: destination.latitude, longitude: destination.longitude), address: nil)
        request.transportType = .walking
        if let eta = try? await MKDirections(request: request).calculateETA() {
            walkCache[key] = (eta.expectedTravelTime, .now)
            return eta.expectedTravelTime
        }
        let straight = origin.distance(from: CLLocation(latitude: destination.latitude, longitude: destination.longitude))
        return estimatedWalk(straight)
    }

    /// Hands off to Apple Maps for turn-by-turn directions.
    static func openInMaps(to coordinate: CLLocationCoordinate2D, name: String, mode: String) {
        let item = MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil)
        item.name = name
        item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: mode])
    }
}

extension MKPolyline {
    var coordinateList: [CLLocationCoordinate2D] {
        var coordinates = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: pointCount)
        getCoordinates(&coordinates, range: NSRange(location: 0, length: pointCount))
        return coordinates
    }
}

nonisolated extension TimeInterval {
    /// "4 min", "1 hr 5 min". Never "0 min".
    var travelTimeText: String {
        let minutes = max(1, Int((self / 60).rounded()))
        return Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }
}
