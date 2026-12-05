import CoreLocation
import SwiftUI

// Blacksburg Transit models, decoded from the ridebt.org live-map JSON.
// That feed mixes strings and numbers for numeric fields, hence `FlexibleDouble`.

nonisolated struct BTRoute: Identifiable, Hashable, Codable, Sendable {
    let id: String          // short name, e.g. "HWA"
    let name: String        // e.g. "Harding Avenue"
    let colorHex: String
    let textColorHex: String
    let scheduleURL: URL?

    var color: Color { Color(hex: colorHex) ?? .accentColor }
    var textColor: Color { Color(hex: textColorHex) ?? .white }
}

nonisolated struct BTBus: Identifiable, Hashable, Sendable {
    let id: String          // bus number
    let routeID: String
    let patternName: String
    let stopCode: String?
    let coordinate: CLLocationCoordinate2D
    let heading: Double?
    let speed: Double?
    let passengers: Int?
    let percentFull: Double?
    let isAtStop: Bool
    let updatedAt: Date

    static func == (a: BTBus, b: BTBus) -> Bool { a.id == b.id && a.updatedAt == b.updatedAt }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

nonisolated struct BTStop: Identifiable, Hashable, Codable, Sendable {
    let id: String          // stop code
    let name: String
    let latitude: Double
    let longitude: Double
    var routeIDs: [String]

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
}

nonisolated struct BTPattern: Hashable, Codable, Sendable {
    let routeID: String
    let name: String
    var shape: [Point]
    var stopCodes: [String]

    nonisolated struct Point: Hashable, Codable, Sendable {
        let latitude: Double
        let longitude: Double
        var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    }
}

nonisolated struct BTPatternResult: Sendable {
    let pattern: BTPattern
    let stops: [BTStop]
}

nonisolated struct BTDeparture: Identifiable, Hashable, Sendable {
    let routeID: String
    let patternName: String
    let stopName: String
    let time: Date
    var id: String { "\(routeID)-\(patternName)-\(time.timeIntervalSince1970)" }
}

// MARK: Raw JSON

nonisolated struct BTEnvelope<T: Decodable>: Decodable {
    let success: Bool
    let data: T?
}

nonisolated struct RawRoute: Decodable {
    let routeName: String
    let routeShortName: String
    let routeColor: String?
    let routeTextColor: String?
    let routeUrl: String?
}

nonisolated struct RawPattern: Decodable {
    let routeId: String
    let name: String
}

nonisolated struct RawPatternPoint: Decodable {
    let patternPointName: String?
    let isBusStop: String?
    let stopCode: String?
    let latitude: FlexibleDouble
    let longitude: FlexibleDouble
}

nonisolated struct RawBus: Decodable {
    let id: String
    let routeId: String
    let stopId: String?
    let patternName: String?
    let percentOfCapacity: FlexibleDouble?
    let states: [RawBusState]
}

nonisolated struct RawBusState: Decodable {
    let direction: FlexibleDouble?
    let speed: FlexibleDouble?
    let passengers: FlexibleDouble?
    let isBusAtStop: String?
    let latitude: FlexibleDouble
    let longitude: FlexibleDouble
    let version: Double?
}

nonisolated struct RawDeparture: Decodable {
    let routeShortName: String
    let patternName: String?
    let stopName: String?
    let adjustedDepartureTime: String
}

/// A number sent as a JSON number, a numeric string, or junk like "" (→ nil). Never throws,
/// so one odd field can't fail a whole list.
nonisolated struct FlexibleDouble: Decodable, Sendable {
    let value: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Double.self) {
            value = number
        } else if let string = try? container.decode(String.self) {
            value = Double(string.trimmingCharacters(in: .whitespaces))
        } else {
            value = nil
        }
    }
}

nonisolated extension Color {
    init?(hex: String) {
        var string = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if string.hasPrefix("#") { string.removeFirst() }
        guard string.count == 6, let value = UInt32(string, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
