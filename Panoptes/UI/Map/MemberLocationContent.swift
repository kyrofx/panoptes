import MapKit
import SwiftUI

/// How a reported location is drawn, following Find My: a blue dot at the fix, a translucent
/// circle as wide as the reported error, gray once the fix is old, and only an area (no dot)
/// when the location is approximate.
nonisolated struct LocationFixStyle: Equatable, Sendable {
    enum Precision: Equatable, Sendable {
        /// GPS-grade fix, error up to 20 m.
        case precise
        /// Wi-Fi or cell estimate, error 20–150 m.
        case estimated
        /// Error over 150 m (cell only, or the person turned Precise Location off), or unknown.
        case approximate
    }

    let precision: Precision
    let isStale: Bool
    let accuracy: CLLocationDistance

    init(_ report: LocationReport, now: Date = .now) {
        accuracy = report.horizontalAccuracy
        isStale = now.timeIntervalSince(report.timestamp) > 15 * 60
        switch report.horizontalAccuracy {
        case 0...20: precision = .precise
        case 20...150: precision = .estimated
        default: precision = .approximate
        }
    }

    var showsDot: Bool { precision != .approximate }

    /// Radius of the error circle, or nil when it would hide under the dot.
    var haloRadius: CLLocationDistance? {
        switch precision {
        case .precise: accuracy > 10 ? accuracy : nil
        case .estimated: accuracy
        case .approximate: max(accuracy, 300)
        }
    }

    var color: Color { isStale ? Color(.systemGray) : .blue }

    /// "Precise", "Estimated", "Approximate", with "Last known" for old fixes.
    var label: String {
        if isStale { return String(localized: "Last known") }
        switch precision {
        case .precise: return String(localized: "Precise")
        case .estimated: return String(localized: "Estimated")
        case .approximate: return String(localized: "Approximate")
        }
    }
}

/// One person on the map: error circle, blue dot and the photo bubble pointing at the dot.
struct MemberLocationContent: MapContent {
    let member: Member
    let report: LocationReport
    let isFocused: Bool
    let onTap: () -> Void

    var body: some MapContent {
        let style = LocationFixStyle(report)
        if let radius = style.haloRadius {
            MapCircle(center: report.coordinate, radius: radius)
                .foregroundStyle(style.color.opacity(isFocused ? 0.18 : 0.12))
                .stroke(style.color.opacity(0.35), lineWidth: 1)
        }
        let pin = MemberPin(member: member, report: report, isFocused: isFocused, style: style)
        Annotation(member.name, coordinate: report.coordinate, anchor: pin.anchor) {
            pin.onTapGesture(perform: onTap)
        }
    }
}

/// The blue location dot with its white ring, like the one Apple draws for you.
struct LocationDot: View {
    var color: Color = .blue
    static let size: CGFloat = 18

    var body: some View {
        Circle()
            .fill(color)
            .padding(3)
            .background(.white, in: .circle)
            .frame(width: Self.size, height: Self.size)
            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
    }
}
