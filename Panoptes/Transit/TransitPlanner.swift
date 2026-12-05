import CoreLocation
import MapKit

/// A Blacksburg Transit trip: walk to a stop, ride one bus, walk to the destination.
struct TransitPlan {
    let routeID: String
    let patternName: String
    let boardStop: BTStop
    let alightStop: BTStop
    var walkToStop: TimeInterval
    let departure: Date
    let arrivalAtStop: Date
    var walkFromStop: TimeInterval
    let stopCount: Int
    /// Positions of the two stops in the pattern's `stopCodes`.
    let boardPosition: Int
    let alightPosition: Int
    /// The arrival at the destination stop came from a ridebt.org prediction.
    let isLiveArrival: Bool
    var walkToCoordinates: [CLLocationCoordinate2D]
    let busCoordinates: [CLLocationCoordinate2D]
    var walkFromCoordinates: [CLLocationCoordinate2D]

    var arrival: Date { arrivalAtStop.addingTimeInterval(walkFromStop) }
    var rideTime: TimeInterval { arrivalAtStop.timeIntervalSince(departure) }
}

enum TransitPlanFailure: Error {
    case noNetwork, tooClose, noStopNearOrigin, noStopNearDestination, noRoute, noDepartures

    var message: String {
        switch self {
        case .noNetwork: "Blacksburg Transit data isn't available."
        case .tooClose: "It's quicker to walk."
        case .noStopNearOrigin: "No bus stop within a 12-minute walk of you."
        case .noStopNearDestination: "No bus stop within a 12-minute walk of the destination."
        case .noRoute: "No single bus connects nearby stops."
        case .noDepartures: "No buses on these routes in the next while."
        }
    }
}

extension TransitStore {
    /// Plans a one-bus trip from `origin` to `destination` using our own network data and live
    /// departures: candidate stops near both ends, a pattern that serves the boarding stop
    /// *before* the alighting stop, the next live departure at the boarding stop, and the same
    /// pattern's next departure at the alighting stop for the arrival.
    func planTrip(from origin: CLLocation, to destination: CLLocation) async -> Result<TransitPlan, TransitPlanFailure> {
        await loadNetwork()
        guard !patterns.isEmpty else { return .failure(.noNetwork) }
        guard origin.distance(from: destination) >= 400 else { return .failure(.tooClose) }

        let maxWalk: CLLocationDistance = 900
        // Every stop within walking distance: campus has dozens, and the right bay for a route
        // is often not among the closest few.
        let boards = nearbyStops(to: origin, limit: 40).filter { $0.distance <= maxWalk }
        let alights = nearbyStops(to: destination, limit: 40).filter { $0.distance <= maxWalk }
        guard !boards.isEmpty else { return .failure(.noStopNearOrigin) }
        guard !alights.isEmpty else { return .failure(.noStopNearDestination) }
        let boardDistance = Dictionary(boards.map { ($0.stop.id, $0.distance) }, uniquingKeysWith: min)
        let alightDistance = Dictionary(alights.map { ($0.stop.id, $0.distance) }, uniquingKeysWith: min)

        // Best boarding/alighting pair per pattern by a rough time estimate.
        struct Candidate {
            let pattern: BTPattern
            let board: Int
            let alight: Int
            let estimate: TimeInterval
        }
        var candidates: [Candidate] = []
        for pattern in patterns.values {
            let indices = stopShapeIndices(for: pattern)
            var best: Candidate?
            for (i, code) in pattern.stopCodes.enumerated() {
                guard let toStop = boardDistance[code] else { continue }
                for j in pattern.stopCodes.indices where j != i {
                    let alightCode = pattern.stopCodes[j]
                    guard alightCode != code, let fromStop = alightDistance[alightCode],
                        let segment = rideSegment(on: pattern, indices: indices, from: i, to: j)
                    else { continue }
                    let ride = segment.distance / 6 + Double(segment.stops) * 20
                    let estimate = Directions.estimatedWalk(toStop) + ride + Directions.estimatedWalk(fromStop)
                    if estimate < (best?.estimate ?? .greatestFiniteMagnitude) {
                        best = Candidate(pattern: pattern, board: i, alight: j, estimate: estimate)
                    }
                }
            }
            if let best { candidates.append(best) }
        }
        guard !candidates.isEmpty else { return .failure(.noRoute) }

        // Live departures for the most promising few, one at a time (polite to ridebt.org).
        var plans: [TransitPlan] = []
        for candidate in candidates.sorted(by: { $0.estimate < $1.estimate }).prefix(4) {
            let pattern = candidate.pattern
            guard let board = stops[pattern.stopCodes[candidate.board]],
                let alight = stops[pattern.stopCodes[candidate.alight]]
            else { continue }
            let walkTo = Directions.estimatedWalk(boardDistance[board.id] ?? 0)
            let walkFrom = Directions.estimatedWalk(alightDistance[alight.id] ?? 0)
            guard
                let plan = await plan(
                    candidatePattern: pattern, board: candidate.board, alight: candidate.alight,
                    boardStop: board, alightStop: alight, walkTo: walkTo, walkFrom: walkFrom)
            else { continue }
            plans.append(plan)
        }
        guard var best = plans.min(by: { $0.arrival < $1.arrival }) else { return .failure(.noDepartures) }

        // Real walking routes for the winner, then re-check that the bus can still be caught.
        if let walk = try? await Directions.route(from: origin.coordinate, to: best.boardStop.coordinate, transport: .walking) {
            best.walkToStop = walk.expectedTravelTime
            best.walkToCoordinates = walk.polyline.coordinateList
        } else {
            best.walkToCoordinates = [origin.coordinate, best.boardStop.coordinate]
        }
        if let walk = try? await Directions.route(from: best.alightStop.coordinate, to: destination.coordinate, transport: .walking) {
            best.walkFromStop = walk.expectedTravelTime
            best.walkFromCoordinates = walk.polyline.coordinateList
        } else {
            best.walkFromCoordinates = [best.alightStop.coordinate, destination.coordinate]
        }
        if Date.now.addingTimeInterval(best.walkToStop + 30) > best.departure,
            let pattern = patterns[best.patternName],
            var later = await plan(
                candidatePattern: pattern, board: best.boardPosition, alight: best.alightPosition,
                boardStop: best.boardStop, alightStop: best.alightStop,
                walkTo: best.walkToStop, walkFrom: best.walkFromStop)
        {
            later.walkToCoordinates = best.walkToCoordinates
            later.walkFromCoordinates = best.walkFromCoordinates
            best = later
        }
        return .success(best)
    }

    private func plan(
        candidatePattern pattern: BTPattern, board: Int, alight: Int, boardStop: BTStop, alightStop: BTStop,
        walkTo: TimeInterval, walkFrom: TimeInterval
    ) async -> TransitPlan? {
        await loadDepartures(for: boardStop.id, count: 12)
        await loadDepartures(for: alightStop.id, count: 12)
        let sameTrip: (BTDeparture) -> Bool = {
            $0.routeID == pattern.routeID && ($0.patternName == pattern.name || $0.patternName.isEmpty)
        }
        let catchable = Date.now.addingTimeInterval(walkTo + 30)
        guard let departure = (departures[boardStop.id] ?? []).first(where: { sameTrip($0) && $0.time >= catchable })
        else { return nil }

        let indices = stopShapeIndices(for: pattern)
        guard let segment = rideSegment(on: pattern, indices: indices, from: board, to: alight) else { return nil }
        let rideEstimate = segment.distance / 6 + Double(segment.stops) * 20
        var arrival = departure.time.addingTimeInterval(rideEstimate)
        var isLive = false
        // At the trip's last stop (on loops, the first stop again) departures are the next trip's,
        // after a layover: keep the estimate.
        let endsTrip = alight > 0 && alight == pattern.stopCodes.count - 1
        if !endsTrip,
            let next = (departures[alightStop.id] ?? []).first(where: { sameTrip($0) && $0.time > departure.time.addingTimeInterval(30) }),
            next.time.timeIntervalSince(departure.time) < rideEstimate * 2.5 + 300
        {
            arrival = next.time
            isLive = true
        }
        return TransitPlan(
            routeID: pattern.routeID, patternName: pattern.name, boardStop: boardStop, alightStop: alightStop,
            walkToStop: walkTo, departure: departure.time, arrivalAtStop: arrival, walkFromStop: walkFrom,
            stopCount: segment.stops, boardPosition: board, alightPosition: alight, isLiveArrival: isLive,
            walkToCoordinates: [], busCoordinates: segment.coordinates, walkFromCoordinates: []
        )
    }

    /// The ride from stop position `board` to `alight` on a pattern. Alighting before boarding is
    /// only possible on a loop (first stop listed again at the end): the bus carries on into its
    /// next trip around.
    private func rideSegment(on pattern: BTPattern, indices: [Int], from board: Int, to alight: Int)
        -> (distance: CLLocationDistance, stops: Int, coordinates: [CLLocationCoordinate2D])?
    {
        let codes = pattern.stopCodes
        guard board < codes.count, alight < codes.count, indices.count == codes.count else { return nil }
        if alight > board {
            return (
                pattern.alongDistance(from: indices[board], to: indices[alight]), alight - board,
                pattern.coordinates(from: indices[board], to: indices[alight])
            )
        }
        guard codes.count > 2, codes.first == codes.last, board < codes.count - 1, alight > 0 else { return nil }
        let last = codes.count - 1
        let distance =
            pattern.alongDistance(from: indices[board], to: indices[last])
            + pattern.alongDistance(from: indices[0], to: indices[alight])
        let coordinates =
            pattern.coordinates(from: indices[board], to: indices[last])
            + pattern.coordinates(from: indices[0], to: indices[alight])
        return (distance, last - board + alight, coordinates)
    }
}
