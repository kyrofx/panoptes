import CoreMotion
import Observation
import UIKit

/// Battery and motion activity for this device.
@Observable
final class DeviceMonitor {
    private(set) var batteryLevel: Double?
    private(set) var batteryState: BatteryState = .unknown
    private(set) var activity: MotionActivity = .unknown

    @ObservationIgnored private let motion = CMMotionActivityManager()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var isUpdatingActivity = false
    /// Called after the battery level or state changes.
    @ObservationIgnored var onBatteryChange: (() -> Void)?

    var isMotionAvailable: Bool { CMMotionActivityManager.isActivityAvailable() }

    func start() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        readBattery()
        let center = NotificationCenter.default
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.readBattery() }
                })
        }

        guard isMotionAvailable, !isUpdatingActivity else { return }
        isUpdatingActivity = true
        motion.startActivityUpdates(to: .main) { [weak self] activity in
            guard let activity, activity.confidence != .low else { return }
            MainActor.assumeIsolated { self?.activity = MotionActivity(activity) }
        }
    }

    func stop() {
        // Any CMMotionActivityManager call can raise the permission prompt, so only
        // stop updates that were actually started.
        if isUpdatingActivity {
            motion.stopActivityUpdates()
            isUpdatingActivity = false
        }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    private func readBattery() {
        let device = UIDevice.current
        batteryLevel = device.batteryLevel >= 0 ? Double(device.batteryLevel) : nil
        batteryState = BatteryState(device.batteryState)
        onBatteryChange?()
    }
}

nonisolated enum BatteryState: String, Codable, Sendable {
    case unknown, unplugged, charging, full

    init(_ state: UIDevice.BatteryState) {
        switch state {
        case .unplugged: self = .unplugged
        case .charging: self = .charging
        case .full: self = .full
        default: self = .unknown
        }
    }
}

nonisolated extension MotionActivity {
    init(_ activity: CMMotionActivity) {
        if activity.automotive {
            self = .automotive
        } else if activity.cycling {
            self = .cycling
        } else if activity.running {
            self = .running
        } else if activity.walking {
            self = .walking
        } else if activity.stationary {
            self = .stationary
        } else {
            self = .unknown
        }
    }
}
