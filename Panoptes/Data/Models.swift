import CoreLocation
import Foundation
import SwiftData

// SwiftData models synced to the user's private iCloud database.
// CloudKit rules: no unique constraints, every property optional or defaulted.

/// One point of the user's own location history.
@Model
final class LocationSample {
    var timestamp: Date = Date.now
    var latitude: Double = 0
    var longitude: Double = 0
    var altitude: Double?
    var horizontalAccuracy: Double = -1
    var speed: Double?
    var course: Double?
    var floor: Int?
    var activityRaw: String = MotionActivity.unknown.rawValue
    var batteryLevel: Double?

    init(location: CLLocation, activity: MotionActivity, batteryLevel: Double?) {
        timestamp = location.timestamp
        latitude = location.coordinate.latitude
        longitude = location.coordinate.longitude
        altitude = location.verticalAccuracy >= 0 ? location.altitude : nil
        horizontalAccuracy = location.horizontalAccuracy
        speed = location.speed >= 0 ? location.speed : nil
        course = location.course >= 0 ? location.course : nil
        floor = location.floor?.level
        activityRaw = activity.rawValue
        self.batteryLevel = batteryLevel
    }

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var activity: MotionActivity { MotionActivity(rawValue: activityRaw) ?? .unknown }
}

/// A named place with a circular boundary, monitored for arrival/departure.
@Model
final class SavedPlace {
    var id: UUID = UUID()
    var name: String = ""
    var symbol: String = "mappin"
    var latitude: Double = 0
    var longitude: Double = 0
    var radius: Double = 150
    var notifyOnArrival: Bool = true
    var notifyOnDeparture: Bool = true
    var shareEventsWithCircles: Bool = true
    var createdAt: Date = Date.now

    init(name: String, symbol: String, coordinate: CLLocationCoordinate2D, radius: Double) {
        self.name = name
        self.symbol = symbol
        latitude = coordinate.latitude
        longitude = coordinate.longitude
        self.radius = radius
    }

    var coordinate: CLLocationCoordinate2D {
        get { .init(latitude: latitude, longitude: longitude) }
        set {
            latitude = newValue.latitude
            longitude = newValue.longitude
        }
    }
}

nonisolated enum MotionActivity: String, Codable, Sendable, CaseIterable {
    case stationary, walking, running, cycling, automotive, transit, unknown

    var label: String {
        switch self {
        case .stationary: "Stationary"
        case .walking: "Walking"
        case .running: "Running"
        case .cycling: "Cycling"
        case .automotive: "Driving"
        case .transit: "On transit"
        case .unknown: "Unknown"
        }
    }

    var symbol: String {
        switch self {
        case .stationary: "figure.stand"
        case .walking: "figure.walk"
        case .running: "figure.run"
        case .cycling: "figure.outdoor.cycle"
        case .automotive: "car.fill"
        case .transit: "bus.fill"
        case .unknown: "location.fill"
        }
    }
}

enum PanoptesStore {
    static let schema = Schema([LocationSample.self, SavedPlace.self])

    /// iCloud-synced container, falling back to local-only when iCloud isn't available
    /// (no team/entitlement, simulator without an account, or signed out of iCloud).
    static func makeContainer() -> ModelContainer {
        let cloud = ModelConfiguration(schema: schema, cloudKitDatabase: .private(AppConfig.cloudKitContainer))
        if FileManager.default.ubiquityIdentityToken != nil,
            let container = try? ModelContainer(for: schema, configurations: cloud)
        {
            return container
        }
        let local = ModelConfiguration(schema: schema, cloudKitDatabase: .none)
        do {
            return try ModelContainer(for: schema, configurations: local)
        } catch {
            fatalError("Couldn't open the local store: \(error)")
        }
    }

    static var isCloudSyncAvailable: Bool { FileManager.default.ubiquityIdentityToken != nil }
}
