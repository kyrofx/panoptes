import SwiftUI

/// An arrow and distance to a nearby person: Ultra Wideband when both phones support it,
/// otherwise GPS with the compass.
struct FindNearbyView: View {
    let memberID: String
    let name: String

    @Environment(AppModel.self) private var model
    @Environment(LocationService.self) private var location
    @Environment(\.dismiss) private var dismiss
    @State private var heading = HeadingTracker()

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()
                if let angle = arrowAngle {
                    Image(systemName: "location.north.fill")
                        .font(.system(size: 150))
                        .foregroundStyle(.tint)
                        .rotationEffect(.degrees(angle))
                        .animation(.smooth, value: angle)
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 110))
                        .foregroundStyle(.secondary)
                        .symbolEffect(.variableColor.iterative)
                }
                if let meters = distance {
                    Text(Format.distance(meters))
                        .font(.system(size: 56, weight: .bold, design: .rounded).monospacedDigit())
                        .contentTransition(.numericText())
                }
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Spacer()
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
        }
        .onAppear {
            model.nearby?.start(with: memberID)
            heading.start()
        }
        .onDisappear {
            model.nearby?.stop()
            heading.stop()
        }
    }

    private var precise: NearbyFinder? {
        guard let finder = model.nearby, finder.peerID == memberID, finder.distance != nil else { return nil }
        return finder
    }

    private var gpsReport: LocationReport? { model.circles?.locations[memberID] }

    private var distance: Double? {
        if let meters = precise?.distance { return Double(meters) }
        guard let me = location.location, let report = gpsReport else { return nil }
        return me.distance(from: report.clLocation)
    }

    /// Degrees clockwise from the top of the phone.
    private var arrowAngle: Double? {
        if let angle = precise?.horizontalAngle { return Double(angle) * 180 / .pi }
        guard let me = location.location?.coordinate, let report = gpsReport else { return nil }
        return me.bearing(to: report.coordinate) - (heading.degrees ?? 0)
    }

    private var status: String {
        if precise != nil { return "Precise location from Ultra Wideband" }
        let gps =
            gpsReport.map { report in
                let age = Date.now.timeIntervalSince(report.timestamp)
                return age < 60
                    ? "Using GPS, updated just now."
                    : "Using GPS, updated \(report.timestamp.formatted(.relative(presentation: .numeric, unitsStyle: .wide)))."
            } ?? "No location yet."
        return [model.nearby?.status, gps].compactMap { $0 }.joined(separator: "\n")
    }
}
