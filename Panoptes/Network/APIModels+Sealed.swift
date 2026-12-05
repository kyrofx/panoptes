import Foundation

// Plaintext payloads that only ever travel inside `Sealed` (end-to-end encrypted).
// Where an existing type already has the right fields (LocationReport, PlaceEventReport,
// TripEventReport, AlertReport) it is sealed as is. See docs/API.md.

nonisolated struct PingContent: Codable, Sendable {
    var latitude: Double
    var longitude: Double
    var label: String?
    var message: String?
}

/// An ETA or a trip destination.
nonisolated struct DestinationContent: Codable, Sendable {
    var destinationName: String
    var latitude: Double
    var longitude: Double
    var expectedArrival: Date
    var mode: TravelMode
}

nonisolated struct SOSContent: Codable, Sendable {
    var latitude: Double
    var longitude: Double
    var horizontalAccuracy: Double
    var timestamp: Date
    var emergencyInfo: EmergencyInfo?
}

nonisolated struct NearbyContent: Codable, Sendable {
    var token: Data
}

nonisolated struct TalkStartContent: Codable, Sendable {
    var sampleRate: Double
    var sessionKey: Data
}

/// What a temporary link's web viewer decrypts. Kept minimal on purpose.
nonisolated struct ShareLocationContent: Codable, Sendable {
    var name: String
    var latitude: Double
    var longitude: Double
    var horizontalAccuracy: Double
    var timestamp: Date
}
