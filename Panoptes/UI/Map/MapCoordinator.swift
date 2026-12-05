import MapKit
import Observation
import SwiftUI

/// Shared map state so sheet tabs can focus the map and choose which layers it shows.
@Observable
final class MapCoordinator {
    enum Tab: Hashable { case people, transit, places, me }

    var position: MapCameraPosition = .userLocation(fallback: .region(.blacksburg))
    var selectedTab: Tab = .people
    var focusedMemberID: String?
    var focusedStopID: String?
    var showsTraffic = false
    var showsBusesAlways = false
    var isSatellite = false
    /// History route being played back on the map, if any.
    var playbackPath: [CLLocationCoordinate2D] = []
    var playbackMarker: CLLocationCoordinate2D?
    /// Route drawn by Route Options or Catch the Bus (Transit), if any.
    var routePreview: RoutePreview?

    var showsBuses: Bool { selectedTab == .transit || showsBusesAlways }

    /// Centers slightly south of `coordinate` so it sits above the half-height sheet.
    func focus(_ coordinate: CLLocationCoordinate2D, distance: CLLocationDistance = 1200) {
        let shifted = CLLocationCoordinate2D(
            latitude: coordinate.latitude - distance * 0.1 / 111_000,
            longitude: coordinate.longitude
        )
        withAnimation(.smooth) {
            position = .camera(MapCamera(centerCoordinate: shifted, distance: distance))
        }
    }

    func fit(_ coordinates: [CLLocationCoordinate2D]) {
        guard !coordinates.isEmpty else { return }
        if coordinates.count == 1 { return focus(coordinates[0]) }
        let rect = coordinates.reduce(MKMapRect.null) { rect, coordinate in
            rect.union(MKMapRect(origin: MKMapPoint(coordinate), size: MKMapSize(width: 1, height: 1)))
        }
        // Keep everyone in the upper part of the screen, above the half-height sheet.
        // Match the portrait screen's aspect so MapKit doesn't re-center vertically, and
        // place the points between 14% and 45% of the height and the middle 60% of the
        // width, clear of the map buttons in the top-right corner.
        let aspect = 2.1
        var width = max(rect.width, 800) / 0.6
        let height = max(max(rect.height, 800) / 0.31, width * aspect)
        width = max(width, height / aspect)
        let padded = MKMapRect(x: rect.midX - width / 2, y: rect.minY - height * 0.14, width: width, height: height)
        withAnimation(.smooth) {
            position = .rect(padded)
        }
    }

    func followUser() {
        withAnimation(.smooth) { position = .userLocation(followsHeading: false, fallback: .region(.blacksburg)) }
    }
}

nonisolated extension MKCoordinateRegion {
    static let blacksburg = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 37.2296, longitude: -80.4139),
        span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
    )
}
