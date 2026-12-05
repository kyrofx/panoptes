import CoreLocation
import Foundation

// Wire types for phase 2: devices, communication, safety, sharing links, nearby finding
// and push to talk. Same conventions as APIModels.swift. See docs/API.md.

// MARK: Devices

/// Body for PUT /devices/{deviceId}. Registers this device for pushes on the caller's account.
nonisolated struct DeviceRegistration: Codable, Sendable {
    var name: String
    var model: String
    var platform = "ios"
    var appVersion: String
    var apnsToken: String?
    /// Push to Talk token from PTChannelManager, when the device has joined a channel.
    var pttToken: String?
    var apnsEnvironment: String
    /// This device's end-to-end encryption key ID (set by LiveBackend).
    var keyId: Data?
}

nonisolated struct UserDevice: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var model: String
    var lastSeen: Date?
    var location: LocationReport?
}

// MARK: Communication

/// Who a message goes to: one person, or everyone in a circle.
nonisolated struct Recipient: Codable, Hashable, Sendable {
    var userId: String?
    var circleId: String?

    static func user(_ id: String) -> Recipient { Recipient(userId: id) }
    static func circle(_ id: String) -> Recipient { Recipient(circleId: id) }
}

nonisolated struct PingRequest: Codable, Sendable {
    var to: Recipient
    var latitude: Double
    var longitude: Double
    var label: String?
    var message: String?
}

/// A location someone sent you. Shown on the map for an hour; never stored by the server.
nonisolated struct Ping: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let fromUserId: String
    var latitude: Double
    var longitude: Double
    var label: String?
    var message: String?
    let timestamp: Date

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

/// "Where are you?" or "When will you get here?" from another user.
nonisolated struct UserRequest: Codable, Identifiable, Hashable, Sendable {
    nonisolated enum Kind: String, Codable, Sendable { case location, eta }
    let id: String
    let kind: Kind
    let fromUserId: String
    let timestamp: Date
}

nonisolated struct ETAShareRequest: Codable, Sendable {
    var to: Recipient
    var destinationName: String
    var latitude: Double
    var longitude: Double
    var expectedArrival: Date
    var mode: TravelMode
}

nonisolated enum TravelMode: String, Codable, Sendable, CaseIterable {
    case walking, driving, cycling, transit

    var symbol: String {
        switch self {
        case .walking: "figure.walk"
        case .driving: "car.fill"
        case .cycling: "bicycle"
        case .transit: "bus.fill"
        }
    }
}

/// A live ETA someone is sharing. The sender's app keeps `expectedArrival` current.
nonisolated struct ETAShare: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let userId: String
    var destinationName: String
    var latitude: Double
    var longitude: Double
    var expectedArrival: Date
    var mode: TravelMode
    var updatedAt: Date

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

// MARK: Safety

nonisolated struct EmergencyInfo: Codable, Hashable, Sendable {
    var fullName = ""
    var dateOfBirth = ""
    var bloodType = ""
    var allergies = ""
    var medications = ""
    var conditions = ""
    var notes = ""

    var isEmpty: Bool {
        [fullName, dateOfBirth, bloodType, allergies, medications, conditions, notes].allSatisfy {
            $0.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }
}

/// Body for PUT /safety. The server uses it for alerts it raises itself (missed
/// check-ins, connectivity loss) and to know who receives SOS and low-battery alerts.
nonisolated struct SafetyPreferences: Codable, Sendable {
    var contacts: [String]
    var lowBatteryAlerts: Bool
    var connectivityAlerts: Bool
}

nonisolated struct SOSRequest: Codable, Sendable {
    var latitude: Double
    var longitude: Double
    var horizontalAccuracy: Double
    var timestamp: Date
    var contacts: [String]
    var emergencyInfo: EmergencyInfo?
}

nonisolated struct CheckInRequest: Codable, Sendable {
    var deadline: Date
    var contacts: [String]
    var tripId: String?
}

nonisolated struct CheckIn: Codable, Identifiable, Hashable, Sendable {
    nonisolated enum Status: String, Codable, Sendable { case active, confirmed, missed, cancelled }
    let id: String
    var deadline: Date
    var contacts: [String]
    var status: Status
}

nonisolated struct TripRequest: Codable, Sendable {
    var destinationName: String
    var latitude: Double
    var longitude: Double
    var expectedArrival: Date
    var mode: TravelMode
    var watchers: [String]
}

nonisolated struct Trip: Codable, Identifiable, Hashable, Sendable {
    nonisolated enum Status: String, Codable, Sendable { case active, arrived, ended }
    let id: String
    let userId: String
    var destinationName: String
    var latitude: Double
    var longitude: Double
    var expectedArrival: Date
    var mode: TravelMode
    var watchers: [String]
    var status: Status
    var startedAt: Date

    var destination: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

nonisolated struct TripEventReport: Codable, Sendable {
    nonisolated enum Kind: String, Codable, Sendable { case deviation, stationary, late, arrived, ended }
    var kind: Kind
    var latitude: Double
    var longitude: Double
    var timestamp: Date
}

/// Body for POST /alerts: alerts the app detects itself.
nonisolated struct AlertReport: Codable, Sendable {
    nonisolated enum Kind: String, Codable, Sendable {
        case lowBattery = "low_battery"
        case crash
    }
    var kind: Kind
    var latitude: Double?
    var longitude: Double?
    var batteryLevel: Double?
    var timestamp: Date
}

/// A safety alert about someone else, pushed by the server.
nonisolated struct SafetyAlert: Codable, Identifiable, Hashable, Sendable {
    nonisolated enum Kind: String, Codable, Sendable {
        case sos
        case sosEnded = "sos_ended"
        case checkInMissed = "check_in_missed"
        case lowBattery = "low_battery"
        case offline, crash
        case tripStarted = "trip_started"
        case tripDeviation = "trip_deviation"
        case tripStationary = "trip_stationary"
        case tripLate = "trip_late"
        case tripArrived = "trip_arrived"
        case tripEnded = "trip_ended"
    }
    let id: String
    let kind: Kind
    let userId: String
    var latitude: Double?
    var longitude: Double?
    var batteryLevel: Double?
    var emergencyInfo: EmergencyInfo?
    /// The SOS, check-in or trip this alert belongs to.
    var refId: String?
    var destinationName: String?
    let timestamp: Date

    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        return .init(latitude: latitude, longitude: longitude)
    }
}

nonisolated struct AccessLogEntry: Codable, Identifiable, Hashable, Sendable {
    nonisolated enum Kind: String, Codable, Sendable {
        case viewed
        case linkOpened = "link_opened"
        case requested
    }
    let id: String
    var viewerId: String?
    var viewerName: String
    var kind: Kind
    var circleId: String?
    let timestamp: Date
}

// MARK: Sharing links

nonisolated struct TemporaryShare: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let createdAt: Date
    let expiresAt: Date
}

// MARK: Nearby finding and push to talk

nonisolated struct NearbyToken: Codable, Hashable, Sendable {
    let fromUserId: String
    /// NIDiscoveryToken archived with NSKeyedArchiver.
    let token: Data
}

nonisolated struct TalkStart: Codable, Hashable, Sendable {
    let sessionId: String
    let fromUserId: String
    var circleId: String?
    var toUserIds: [String]?
    /// Linear PCM, mono, 16-bit little-endian.
    var sampleRate: Double
}

nonisolated struct TalkAudio: Codable, Hashable, Sendable {
    let sessionId: String
    let seq: Int
    let pcm: Data
}

nonisolated struct TalkEnd: Codable, Hashable, Sendable {
    let sessionId: String
}
