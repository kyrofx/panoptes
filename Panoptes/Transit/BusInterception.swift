import CoreLocation

/// One stop where the user could catch a friend's bus.
nonisolated struct InterceptOption: Identifiable, Sendable {
    let stop: BTStop
    let walkTime: TimeInterval
    let busArrival: Date
    /// From a ridebt.org prediction rather than a distance estimate.
    let isLive: Bool

    var id: String { stop.id }
    /// Time to spare at the stop if the user leaves now.
    var slack: TimeInterval { busArrival.timeIntervalSinceNow - walkTime }
    var isReachable: Bool { slack >= 60 }
}

nonisolated struct InterceptPlan: Sendable {
    let bus: BTBus
    let options: [InterceptOption]

    /// The reachable stop with the shortest walk.
    var best: InterceptOption? {
        options.filter(\.isReachable).min { $0.walkTime < $1.walkTime }
    }
}

nonisolated struct PredictedArrival: Sendable {
    let position: Int
    let time: Date
    let isLive: Bool
}

extension TransitStore {
    /// The live bus a circle member seems to be riding: their latest report, projected to the
    /// bus report's time with their speed and course, lies within 50 m of the bus and moves the
    /// same way (150 m if their reported activity already says transit).
    func bus(forMember memberID: String, report: LocationReport) -> BTBus? {
        #if DEBUG
        if let busID = debugMemberBuses[memberID], let bus = buses.first(where: { $0.id == busID }) { return bus }
        #endif
        guard report.timestamp.timeIntervalSinceNow > -180 else { return nil }
        let isMoving = (report.speed ?? 0) >= 3
        guard isMoving || report.activity == .transit else { return nil }
        let limit: CLLocationDistance = report.activity == .transit ? 150 : 50

        var best: (bus: BTBus, distance: CLLocationDistance)?
        for bus in buses where bus.updatedAt.timeIntervalSinceNow > -90 {
            var position = report.coordinate
            if let speed = report.speed, let course = report.course, speed > 0.5 {
                let elapsed = bus.updatedAt.timeIntervalSince(report.timestamp)
                if abs(elapsed) <= 45 { position = Geo.move(position, bearing: course, distance: speed * elapsed) }
            }
            let distance = Geo.distance(position, bus.coordinate)
            guard distance <= limit else { continue }
            if isMoving, let course = report.course, let heading = bus.heading, !bus.isAtStop, (bus.speed ?? 0) > 0,
                Geo.headingDifference(course, heading) > 45
            {
                continue
            }
            if distance < (best?.distance ?? .greatestFiniteMagnitude) { best = (bus, distance) }
        }
        return best?.bus
    }

    /// Predicted arrival of `bus` at stops of its pattern (`positions` index `pattern.stopCodes`,
    /// in travel order). Departures carry no bus number, so each stop takes the earliest departure
    /// of the bus's pattern that is no earlier than the previous stop's prediction and plausible
    /// for the distance left (a bus ahead on the same pattern would arrive sooner). Without one,
    /// the time comes from the distance along the route.
    func predictArrivals(of bus: BTBus, on pattern: BTPattern, at positions: [Int]) async -> [PredictedArrival] {
        let indices = stopShapeIndices(for: pattern)
        guard let located = pattern.progress(of: bus.coordinate, heading: bus.isAtStop ? nil : bus.heading),
            let first = positions.first, first < indices.count
        else { return [] }
        // Off the pattern's line, measure from the first stop asked about instead.
        let progress = located.distance <= 150 ? located.index : max(0, indices[first] - 1)
        var previous = Date.now
        var result: [PredictedArrival] = []
        for position in positions where position < pattern.stopCodes.count {
            let code = pattern.stopCodes[position]
            let along = pattern.alongDistance(from: progress, to: indices[position])
            let estimate = Date.now.addingTimeInterval(along / 6.5 + Double(position - first) * 15)
            // The trip ends at the last stop (on loops, the first stop again). Departures listed
            // there are the next trip's, after a layover, not this bus's arrival.
            let isTripEnd = position > 0 && position == pattern.stopCodes.count - 1
            if !isTripEnd { await loadDepartures(for: code, count: 10) }
            let earliest = max(
                previous.addingTimeInterval(-30),
                Date.now.addingTimeInterval(estimate.timeIntervalSinceNow * 0.4 - 60))
            let live =
                isTripEnd
                ? nil
                : (departures[code] ?? []).first {
                    $0.routeID == bus.routeID && ($0.patternName == pattern.name || $0.patternName.isEmpty) && $0.time >= earliest
                }
            if let live, live.time.timeIntervalSince(estimate) < 15 * 60 {
                result.append(PredictedArrival(position: position, time: live.time, isLive: true))
                previous = live.time
            } else {
                let time = max(estimate, previous)
                result.append(PredictedArrival(position: position, time: time, isLive: false))
                previous = time
            }
        }
        return result
    }

    /// Stops ahead of `bus` that the user could walk to, with the walk (MapKit) and the bus's
    /// predicted arrival at each.
    func planIntercept(of bus: BTBus, from origin: CLLocation?) async -> InterceptPlan? {
        await loadNetwork()
        guard let origin, let pattern = pattern(for: bus) else { return nil }
        var seen = Set<String>()
        // Not the last stop: the friend's trip ends there and the bus lays over.
        let candidates = upcomingStopPositions(of: bus, on: pattern)
            .filter { $0 < pattern.stopCodes.count - 1 }
            .prefix(24)
            .filter { position in
                let code = pattern.stopCodes[position]
                guard seen.insert(code).inserted, let stop = stops[code] else { return false }
                return origin.distance(from: stop.location) <= 1600
            }
            .prefix(6)
        guard !candidates.isEmpty else { return InterceptPlan(bus: bus, options: []) }

        var options: [InterceptOption] = []
        for prediction in await predictArrivals(of: bus, on: pattern, at: Array(candidates)) {
            guard let stop = stops[pattern.stopCodes[prediction.position]] else { continue }
            let walk =
                await Directions.walkingTime(from: origin, to: stop.coordinate)
                ?? Directions.estimatedWalk(origin.distance(from: stop.location))
            options.append(InterceptOption(stop: stop, walkTime: walk, busArrival: prediction.time, isLive: prediction.isLive))
        }
        return InterceptPlan(bus: bus, options: options)
    }
}
