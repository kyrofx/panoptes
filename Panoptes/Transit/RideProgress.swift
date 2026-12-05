import Foundation

/// How far the bus being ridden is from the stop of the get-off reminder: stops left and the
/// predicted arrival. Built by `TransitStore` from the bus's position on its pattern.
nonisolated struct RideProgress: Equatable, Sendable {
    let stopID: String
    let stopName: String
    /// Stops until the destination, counting it: 1 means it's the next stop, 0 that the bus is
    /// at it (or just passed it).
    var stopsLeft: Int
    var arrival: Date?
    /// `arrival` came from a ridebt.org prediction rather than a distance estimate.
    var isLiveArrival = false

    var isNext: Bool { stopsLeft == 1 }
    var isAtStop: Bool { stopsLeft == 0 }

    /// Stops until `stopID`, counting it, given the positions (indexes into `stopCodes`) of the
    /// stops the bus hasn't reached yet, in order. The first match counts: loops list a stop
    /// twice. Nil when the stop isn't ahead (wrong direction, or already passed).
    static func stopsLeft(to stopID: String, upcoming: [Int], stopCodes: [String]) -> Int? {
        upcoming.firstIndex { $0 >= 0 && $0 < stopCodes.count && stopCodes[$0] == stopID }.map { $0 + 1 }
    }

    /// "Your stop is next", "3 stops left" or "At your stop".
    var headline: String {
        switch stopsLeft {
        case 0: "You're at your stop"
        case 1: "Your stop is next"
        default: "\(stopsLeft) stops left"
        }
    }

    /// Minutes until `arrival`, rounded up; nil without a prediction or once it's at the stop.
    func minutesLeft(now: Date = .now) -> Int? {
        guard !isAtStop, let arrival else { return nil }
        return max(0, Int((arrival.timeIntervalSince(now) / 60).rounded(.up)))
    }

    /// "4 min", "<1 min", or nil.
    func timeLeftText(now: Date = .now) -> String? {
        guard let minutes = minutesLeft(now: now) else { return nil }
        return minutes == 0 ? "<1 min" : "\(minutes) min"
    }
}
