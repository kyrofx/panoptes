import CoreLocation
import Foundation

// Wire types for the Panoptes server. JSON keys are camelCase; dates are ISO 8601.
// See docs/API.md for the full contract.

nonisolated struct SharingCircle: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var ownerId: String
    var members: [Member]
    /// Whether the signed-in user is currently sharing location with this circle.
    var isSharing: Bool
}

nonisolated struct Member: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var avatarURL: URL?
    var role: Role
    var isSharing: Bool

    nonisolated enum Role: String, Codable, Sendable { case owner, member }

    var initials: String {
        let parts = name.split(separator: " ").prefix(2)
        return parts.compactMap(\.first).map(String.init).joined().uppercased()
    }
}

nonisolated struct LocationReport: Codable, Hashable, Sendable {
    var latitude: Double
    var longitude: Double
    var altitude: Double?
    var horizontalAccuracy: Double
    var verticalAccuracy: Double?
    var speed: Double?
    var course: Double?
    var floor: Int?
    var timestamp: Date
    var batteryLevel: Double?
    var batteryState: BatteryState
    var activity: MotionActivity
    var deviceId: String
    var deviceName: String

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var clLocation: CLLocation {
        CLLocation(
            coordinate: coordinate, altitude: altitude ?? 0,
            horizontalAccuracy: horizontalAccuracy, verticalAccuracy: verticalAccuracy ?? -1,
            course: course ?? -1, speed: speed ?? -1, timestamp: timestamp
        )
    }
}

nonisolated struct MemberLocation: Codable, Hashable, Sendable {
    let userId: String
    var location: LocationReport
}

nonisolated struct Invite: Codable, Hashable, Sendable {
    let code: String
    let url: URL
    let circleId: String
    let expiresAt: Date
}

nonisolated struct PlaceEvent: Codable, Hashable, Sendable {
    nonisolated enum Kind: String, Codable, Sendable { case arrived, departed }
    let userId: String
    let placeName: String
    let kind: Kind
    let timestamp: Date
}

/// Body for POST /events. The server fans it out to circles the user shares with.
nonisolated struct PlaceEventReport: Codable, Sendable {
    let placeName: String
    let kind: PlaceEvent.Kind
    let latitude: Double
    let longitude: Double
    let timestamp: Date
}

/// Messages pushed by the server over the WebSocket.
nonisolated enum ServerEvent: Sendable {
    case location(MemberLocation)
    case placeEvent(PlaceEvent)
    case circleUpdated(SharingCircle)
    case circleRemoved(id: String)
    case connectionChanged(Bool)
    case ping(Ping)
    case request(UserRequest)
    case etaShare(ETAShare)
    case etaEnded(id: String)
    case safetyAlert(SafetyAlert)
    case trip(Trip)
    case nearbyToken(NearbyToken)
    case talkStart(TalkStart)
    case talkAudio(TalkAudio)
    case talkEnd(TalkEnd)
    /// Find My-style request from the user's own other device.
    case findDevice
}

nonisolated enum JSON {
    // ISO8601DateFormatter is thread-safe; it accepts "Z" and "+hh:mm" offsets.
    nonisolated(unsafe) private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    nonisolated(unsafe) private static let plain = ISO8601DateFormatter()

    static func parseDate(_ string: String) -> Date? {
        fractional.date(from: string) ?? plain.date(from: string)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(fractional.string(from: date))
        }
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let string = try decoder.singleValueContainer().decode(String.self)
            guard let date = parseDate(string) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad date: \(string)"))
            }
            return date
        }
        return decoder
    }()
}
