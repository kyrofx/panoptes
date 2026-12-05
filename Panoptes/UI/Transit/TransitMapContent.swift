import MapKit
import SwiftUI

/// Transit and navigation overlays on the main map: the Route Options / Catch the Bus preview,
/// the parked car, and the bus you're riding (when the bus layer is otherwise hidden).
struct TransitMapContent: MapContent {
    let preview: RoutePreview?
    let parkedCar: ParkedCar?
    let rideBus: BTBus?
    let routes: [String: BTRoute]

    var body: some MapContent {
        if let preview {
            ForEach(preview.legs) { leg in
                MapPolyline(coordinates: leg.coordinates)
                    .stroke(leg.style.color, style: leg.style.strokeStyle)
            }
            ForEach(preview.pins) { pin in
                Marker(pin.title, systemImage: pin.symbol, coordinate: pin.coordinate)
                    .tint(pin.symbol == "bus" ? .orange : .red)
            }
        }
        if let parkedCar {
            Annotation("Parked Car", coordinate: parkedCar.coordinate, anchor: .center) {
                ParkedCarPin()
            }
        }
        if let rideBus {
            Annotation("Bus \(rideBus.id)", coordinate: rideBus.coordinate, anchor: .center) {
                BusPin(bus: rideBus, route: routes[rideBus.routeID], isRiding: true)
            }
            .annotationTitles(.hidden)
        }
    }
}

struct ParkedCarPin: View {
    var body: some View {
        Image(systemName: "car.fill")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(.blue.gradient, in: .circle)
            .overlay(Circle().stroke(.white, lineWidth: 2))
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            .accessibilityLabel("Parked car")
    }
}
