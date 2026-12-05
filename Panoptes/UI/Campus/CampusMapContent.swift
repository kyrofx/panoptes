import MapKit
import SwiftUI

/// Campus layers on the main map: parking lot outlines with tappable lot numbers, and the
/// building or dining hall picked in the Places tab.
struct CampusMapContent: MapContent {
    let campus: CampusStore

    var body: some MapContent {
        if campus.showsParking {
            ForEach(campus.lots) { lot in
                ForEach(Array(lot.rings.enumerated()), id: \.offset) { _, ring in
                    MapPolygon(coordinates: ring.map(\.clCoordinate))
                        .foregroundStyle(.blue.opacity(0.14))
                        .stroke(.blue.opacity(0.55), lineWidth: 1)
                }
                Annotation(lot.name, coordinate: lot.center.clCoordinate, anchor: .center) {
                    Button {
                        campus.selectedLot = lot
                    } label: {
                        Text("\(lot.number)")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .frame(minWidth: 20, minHeight: 18)
                            .background(.blue, in: .rect(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Parking lot \(lot.number), \(lot.name)")
                }
                .annotationTitles(.hidden)
            }
        }
        if let pin = campus.pin {
            Marker(pin.name, systemImage: "building.columns.fill", coordinate: pin.coordinate)
                .tint(.brown)
        }
    }
}
