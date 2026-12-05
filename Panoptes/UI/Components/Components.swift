import CoreLocation
import SwiftUI

// MARK: Avatar

struct AvatarView: View {
    let name: String
    var url: URL?
    var size: CGFloat = 40

    var body: some View {
        ZStack {
            Circle().fill(Self.color(for: name).gradient)
            Text(initials)
                .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
            if let url {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
                .clipShape(Circle())
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var initials: String {
        name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }

    static func color(for name: String) -> Color {
        let palette: [Color] = [.blue, .green, .orange, .pink, .purple, .teal, .indigo, .mint, .red, .cyan]
        let hash = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7FFF_FFFF }
        return palette[hash % palette.count]
    }
}

// MARK: Battery

struct BatteryView: View {
    let level: Double?
    let state: BatteryState

    var body: some View {
        if let level {
            HStack(spacing: 3) {
                Text(level, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                Image(systemName: symbol)
                    .symbolRenderingMode(.hierarchical)
            }
            .font(.caption)
            .foregroundStyle(level <= 0.2 && state == .unplugged ? .red : .secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Battery \(Int(level * 100)) percent\(state == .charging ? ", charging" : "")")
        }
    }

    private var symbol: String {
        if state == .charging || state == .full { return "battery.100percent.bolt" }
        switch level ?? 0 {
        case ..<0.13: return "battery.0percent"
        case ..<0.38: return "battery.25percent"
        case ..<0.63: return "battery.50percent"
        case ..<0.88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

// MARK: Freshness

/// "Now", "2 min ago", refreshed every 30 seconds.
struct FreshnessText: View {
    let date: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(Self.label(for: date, now: context.date))
        }
    }

    static func label(for date: Date, now: Date = .now) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "Now" }
        return date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }

    static func isStale(_ date: Date) -> Bool { date.timeIntervalSinceNow < -15 * 60 }
}

// MARK: Formatting

nonisolated enum Format {
    /// "350 ft" / "0.4 mi" in the US, "120 m" / "1.2 km" elsewhere.
    static func distance(_ meters: CLLocationDistance) -> String {
        let measurement = Measurement(value: meters, unit: UnitLength.meters)
        let usesMiles = Locale.current.measurementSystem != .metric
        let (unit, small, threshold): (UnitLength, UnitLength, Double) =
            usesMiles
            ? (.miles, .feet, 160.9) : (.kilometers, .meters, 1000)
        if meters < threshold {
            return measurement.converted(to: small)
                .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0))))
        }
        return measurement.converted(to: unit)
            .formatted(
                .measurement(
                    width: .abbreviated, usage: .asProvided,
                    numberFormatStyle: .number.precision(.fractionLength(meters < threshold * 10 ? 1 : 0))))
    }

    static func speed(_ metersPerSecond: Double) -> String {
        Measurement(value: metersPerSecond, unit: UnitSpeed.metersPerSecond)
            .formatted(.measurement(width: .abbreviated, usage: .general, numberFormatStyle: .number.precision(.fractionLength(0))))
    }

    static func elevation(_ meters: Double) -> String {
        Measurement(value: meters, unit: UnitLength.meters)
            .converted(to: Locale.current.measurementSystem == .us ? .feet : .meters)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0))))
    }

    static func compass(_ degrees: Double) -> String {
        let points = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return points[Int((degrees + 22.5).truncatingRemainder(dividingBy: 360) / 45) % 8]
    }
}

nonisolated extension CLLocationCoordinate2D {
    func bearing(to other: CLLocationCoordinate2D) -> Double {
        let lat1 = latitude * .pi / 180
        let lat2 = other.latitude * .pi / 180
        let dLon = (other.longitude - longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
}

// MARK: Route badge

struct RouteBadge: View {
    let route: BTRoute?
    let id: String
    var compact = false

    var body: some View {
        Text(id)
            .font(.system(compact ? .caption2 : .caption, design: .rounded).weight(.bold))
            .foregroundStyle(route?.textColor ?? .white)
            .padding(.horizontal, compact ? 5 : 7)
            .padding(.vertical, compact ? 2 : 3)
            .background(route?.color ?? .gray, in: .rect(cornerRadius: compact ? 5 : 6))
            .accessibilityLabel("Route \(route?.name ?? id)")
    }
}

// MARK: Icon tile

/// Settings-style rounded square icon.
struct IconTile: View {
    let symbol: String
    var color: Color = .accentColor

    var body: some View {
        // Settings proportions: the glyph fits a 17 pt box inside a 29 pt tile, so wide
        // symbols ("sos", "car.rear.road.lane") shrink to fit instead of spilling out.
        Image(systemName: symbol)
            .resizable()
            .scaledToFit()
            .fontWeight(.semibold)
            .frame(width: 17, height: 17)
            .foregroundStyle(.white)
            .frame(width: 29, height: 29)
            .background(color.gradient, in: .rect(cornerRadius: 7, style: .continuous))
    }
}

extension View {
    /// The sheet's opaque background at every height. By default an iOS 26 sheet is Liquid Glass
    /// at partial heights and turns opaque only when fully expanded; the owner wants the expanded
    /// look (black in Dark Mode) throughout.
    func opaqueSheetBackground() -> some View {
        presentationBackground(Color(uiColor: .systemBackground))
    }
}
