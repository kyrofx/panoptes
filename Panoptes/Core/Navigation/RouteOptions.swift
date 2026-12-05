import CoreLocation
import MapKit
import Observation
import SwiftUI

/// Where Route Options goes: a circle member's live location, a bus stop, or a place.
nonisolated enum TripDestination: Hashable, Sendable {
    case member(String)
    case stop(String)
    case place(name: String, latitude: Double, longitude: Double)
}

struct RouteOption: Identifiable {
    enum Mode: String, CaseIterable, Identifiable {
        // Apple Maps' order.
        case driving, walking, transit, cycling
        var id: String { rawValue }

        var title: String {
            switch self {
            case .driving: "Drive"
            case .walking: "Walk"
            case .transit: "Blacksburg Transit"
            case .cycling: "Cycle"
            }
        }

        var symbol: String {
            switch self {
            case .driving: "car.fill"
            case .walking: "figure.walk"
            case .transit: "bus.fill"
            case .cycling: "bicycle"
            }
        }

        var color: Color {
            switch self {
            case .driving: .blue
            case .walking: .orange
            case .transit: Color(red: 0.55, green: 0.12, blue: 0.25)  // VT maroon
            case .cycling: .green
            }
        }

        var transportType: MKDirectionsTransportType? {
            switch self {
            case .driving: .automobile
            case .walking: .walking
            case .cycling: .cycling
            case .transit: nil
            }
        }

        var mapsMode: String {
            switch self {
            case .driving: MKLaunchOptionsDirectionsModeDriving
            case .walking, .transit: MKLaunchOptionsDirectionsModeWalking
            case .cycling: MKLaunchOptionsDirectionsModeCycling
            }
        }

        var legStyle: RoutePreview.Leg.Style {
            switch self {
            case .driving: .drive
            case .walking, .transit: .walk
            case .cycling: .cycle
            }
        }
    }

    let mode: Mode
    var travelTime: TimeInterval
    var distance: CLLocationDistance?
    var arrival: Date
    var legs: [RoutePreview.Leg]
    var transit: TransitPlan?
    var id: Mode { mode }
}

/// Route Options to one destination: walking, driving and cycling from MapKit, plus a Blacksburg
/// Transit trip we plan ourselves. `refreshIfNeeded` keeps the ETAs current as the user (or the
/// friend being navigated to) moves: every 30 s or 100 m.
@Observable
final class RouteOptionsModel {
    private(set) var options: [RouteOption] = []
    /// Why a mode has no option (cycling is simply left out when MapKit has no route).
    private(set) var unavailable: [RouteOption.Mode: String] = [:]
    private(set) var isLoading = false
    private(set) var updatedAt: Date?
    var selectedMode: RouteOption.Mode?

    @ObservationIgnored private var lastOrigin: CLLocation?
    @ObservationIgnored private var lastDestination: CLLocationCoordinate2D?

    var selected: RouteOption? {
        options.first { $0.mode == selectedMode } ?? options.first
    }

    func needsRefresh(from origin: CLLocation, to destination: CLLocationCoordinate2D) -> Bool {
        guard let lastOrigin, let lastDestination, let updatedAt else { return true }
        return updatedAt.timeIntervalSinceNow <= -30
            || origin.distance(from: lastOrigin) >= 100
            || Geo.distance(destination, lastDestination) >= 100
    }

    func refreshIfNeeded(from origin: CLLocation, to destination: CLLocationCoordinate2D, transit: TransitStore) async {
        guard needsRefresh(from: origin, to: destination) else { return }
        await refresh(from: origin, to: destination, transit: transit)
    }

    func refresh(from origin: CLLocation, to destination: CLLocationCoordinate2D, transit: TransitStore) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        lastOrigin = origin
        lastDestination = destination

        var results: [RouteOption] = []
        var reasons: [RouteOption.Mode: String] = [:]
        // One request at a time: MapKit throttles bursts of directions requests.
        for mode in [RouteOption.Mode.driving, .walking, .cycling] {
            guard let transport = mode.transportType else { continue }
            do {
                let route = try await Directions.route(from: origin.coordinate, to: destination, transport: transport)
                results.append(
                    RouteOption(
                        mode: mode, travelTime: route.expectedTravelTime, distance: route.distance,
                        arrival: .now.addingTimeInterval(route.expectedTravelTime),
                        legs: [.init(style: mode.legStyle, coordinates: route.polyline.coordinateList)]
                    ))
            } catch {
                if mode != .cycling { reasons[mode] = "No \(mode.title.lowercased()) route found." }
            }
        }

        switch await transit.planTrip(from: origin, to: CLLocation(latitude: destination.latitude, longitude: destination.longitude)) {
        case .success(let plan):
            let colorHex = transit.routes[plan.routeID]?.colorHex ?? "8B1F41"
            results.append(
                RouteOption(
                    mode: .transit, travelTime: plan.arrival.timeIntervalSinceNow, distance: nil, arrival: plan.arrival,
                    legs: [
                        .init(style: .walk, coordinates: plan.walkToCoordinates),
                        .init(style: .bus(colorHex: colorHex), coordinates: plan.busCoordinates),
                        .init(style: .walk, coordinates: plan.walkFromCoordinates),
                    ],
                    transit: plan
                ))
        case .failure(let failure):
            reasons[.transit] = failure.message
        }

        options = results.sorted {
            RouteOption.Mode.allCases.firstIndex(of: $0.mode)! < RouteOption.Mode.allCases.firstIndex(of: $1.mode)!
        }
        unavailable = reasons
        updatedAt = .now
        if selectedMode == nil || !options.contains(where: { $0.mode == selectedMode }) {
            // Default to the fastest.
            selectedMode = options.min { $0.arrival < $1.arrival }?.mode
        }
    }

    /// The selected option as a map preview, with pins at the boarding stop and destination.
    func preview(owner: String, destinationName: String, destination: CLLocationCoordinate2D) -> RoutePreview? {
        guard let option = selected else { return nil }
        var pins = [RoutePreview.Pin(title: destinationName, symbol: "mappin", coordinate: destination)]
        if let plan = option.transit {
            pins.append(.init(title: plan.boardStop.name, symbol: "bus", coordinate: plan.boardStop.coordinate))
            pins.append(.init(title: plan.alightStop.name, symbol: "bus", coordinate: plan.alightStop.coordinate))
        }
        return RoutePreview(owner: owner, legs: option.legs, pins: pins)
    }
}
