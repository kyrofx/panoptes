import CoreLocation
import Observation

nonisolated struct ParkedCar: Codable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double
    let horizontalAccuracy: Double
    let parkedAt: Date

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
}

/// Remembers where the car was left. When motion goes from automotive to walking (or stays
/// stationary for two minutes, so a red light doesn't count), the last automotive fix becomes
/// the parked car. Bus rides never count. Driving away from the car forgets it.
/// Stored on this device only (UserDefaults).
@Observable
final class ParkingMemory {
    private(set) var car: ParkedCar? = ParkingMemory.load() {
        didSet { save() }
    }

    @ObservationIgnored private var lastDrivingFix: CLLocation?
    @ObservationIgnored private var wasDriving = false
    @ObservationIgnored private var leftVehicleAt: Date?
    @ObservationIgnored private var startedDrivingNearCar = false

    private static let key = "navigation.parkedCar"

    /// Feed every fix with the current CoreMotion activity. `isBusRide` is true while riding a
    /// detected bus, or shortly after getting off one.
    func handle(_ fix: CLLocation, activity: MotionActivity, isBusRide: Bool) {
        switch activity {
        case .automotive:
            leftVehicleAt = nil
            if isBusRide {
                wasDriving = false
                lastDrivingFix = nil
                return
            }
            if !wasDriving, let car {
                startedDrivingNearCar = fix.distance(from: car.location) < 80
            }
            wasDriving = true
            if fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 100 { lastDrivingFix = fix }
            // Drove off in the parked car: forget it.
            if startedDrivingNearCar, let car, fix.distance(from: car.location) > 300 {
                self.car = nil
                startedDrivingNearCar = false
            }
        case .walking, .running, .stationary:
            guard wasDriving, let parked = lastDrivingFix else { return }
            if isBusRide {
                wasDriving = false
                lastDrivingFix = nil
                return
            }
            let since = leftVehicleAt ?? fix.timestamp
            leftVehicleAt = since
            if activity != .stationary || fix.timestamp.timeIntervalSince(since) >= 120 {
                park(at: parked)
            }
        default:
            break
        }
    }

    func park(at location: CLLocation) {
        car = ParkedCar(
            latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
            horizontalAccuracy: max(location.horizontalAccuracy, 0), parkedAt: location.timestamp)
        wasDriving = false
        lastDrivingFix = nil
        leftVehicleAt = nil
        startedDrivingNearCar = false
    }

    func clear() {
        car = nil
        startedDrivingNearCar = false
    }

    private func save() {
        if let car, let data = try? JSONEncoder().encode(car) {
            UserDefaults.standard.set(data, forKey: Self.key)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.key)
        }
    }

    private static func load() -> ParkedCar? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(ParkedCar.self, from: data)
    }
}
