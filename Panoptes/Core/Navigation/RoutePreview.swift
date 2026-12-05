import CoreLocation
import SwiftUI

/// A route drawn on the main map by Route Options or Catch the Bus. Set on
/// `MapCoordinator.routePreview`; the screen that set it clears it when it goes away.
struct RoutePreview {
    struct Leg: Identifiable {
        enum Style: Hashable {
            case walk, drive, cycle
            case bus(colorHex: String)
        }

        let id = UUID()
        var style: Style
        var coordinates: [CLLocationCoordinate2D]
    }

    struct Pin: Identifiable {
        let id = UUID()
        var title: String
        var symbol: String
        var coordinate: CLLocationCoordinate2D
    }

    /// Identifies the screen that owns the preview, so it only clears its own.
    var owner: String
    var legs: [Leg]
    var pins: [Pin] = []

    var allCoordinates: [CLLocationCoordinate2D] {
        legs.flatMap(\.coordinates) + pins.map(\.coordinate)
    }
}

extension RoutePreview.Leg.Style {
    var color: Color {
        switch self {
        case .walk: .blue
        case .drive: .blue
        case .cycle: .green
        case .bus(let hex): Color(hex: hex) ?? .accentColor
        }
    }

    var strokeStyle: StrokeStyle {
        switch self {
        case .walk: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round, dash: [1, 9])
        default: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round)
        }
    }
}
