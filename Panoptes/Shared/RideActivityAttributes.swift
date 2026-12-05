import ActivityKit
import Foundation

/// The Live Activity for a bus ride toward the get-off reminder's stop: Lock Screen and Dynamic
/// Island. Started by the app when the reminder is set (Live Activities can only start while the
/// app is open), updated from the ride's progress, ended when the reminder goes away.
/// Compiled into the app and the widget extension.
nonisolated struct RideActivityAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        /// Route of the bus being ridden, or of the planned trip before boarding.
        var routeID: String?
        var routeColorHex: String?
        var routeTextColorHex: String?
        /// Stops until the destination, counting it. Nil until the ridden bus is known to be
        /// heading there (before boarding, or on a bus going elsewhere).
        var stopsLeft: Int?
        /// Minutes until the bus reaches the stop, rounded up. Recomputed by the app, which
        /// updates the activity whenever it changes.
        var minutesLeft: Int?
        var arrival: Date?
        var isLiveArrival: Bool

        var isRiding: Bool { stopsLeft != nil }
        var isNext: Bool { stopsLeft == 1 }
        var isAtStop: Bool { stopsLeft == 0 }
        var isClose: Bool { (stopsLeft ?? 2) <= 1 }

        /// "3 stops left", "Your stop is next", "You're at your stop", or "Waiting for your bus".
        var headline: String {
            switch stopsLeft {
            case nil: "Waiting for your bus"
            case 0: "You're at your stop"
            case 1: "Your stop is next"
            case let left?: "\(left) stops left"
            }
        }

        /// "5 min", "<1 min", or nil.
        var timeLeftText: String? {
            guard !isAtStop, let minutesLeft else { return nil }
            return minutesLeft == 0 ? "<1 min" : "\(minutesLeft) min"
        }
    }

    let stopID: String
    let stopName: String
}
