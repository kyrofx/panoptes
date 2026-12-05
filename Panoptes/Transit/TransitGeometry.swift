import CoreLocation

/// Planar geometry for city-scale distances (equirectangular projection around the first point).
/// Accurate to well under a meter over a few kilometers, and much cheaper than `CLLocation`.
nonisolated enum Geo {
    static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        let offset = offset(from: a, to: b)
        return (offset.x * offset.x + offset.y * offset.y).squareRoot()
    }

    /// East and north offset in meters from `origin` to `point`.
    static func offset(from origin: CLLocationCoordinate2D, to point: CLLocationCoordinate2D) -> (x: Double, y: Double) {
        let x = (point.longitude - origin.longitude) * 111_320 * cos(origin.latitude * .pi / 180)
        let y = (point.latitude - origin.latitude) * 110_540
        return (x, y)
    }

    /// Distance from `point` to the segment a–b, and where along it (0...1) the closest point lies.
    static func project(
        _ point: CLLocationCoordinate2D, onto a: CLLocationCoordinate2D,
        _ b: CLLocationCoordinate2D
    ) -> (distance: CLLocationDistance, t: Double) {
        let segment = offset(from: a, to: b)
        let relative = offset(from: a, to: point)
        let lengthSquared = segment.x * segment.x + segment.y * segment.y
        let t =
            lengthSquared > 0
            ? max(0, min(1, (relative.x * segment.x + relative.y * segment.y) / lengthSquared))
            : 0
        let dx = relative.x - t * segment.x
        let dy = relative.y - t * segment.y
        return ((dx * dx + dy * dy).squareRoot(), t)
    }

    static func interpolate(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ t: Double) -> CLLocationCoordinate2D {
        .init(
            latitude: a.latitude + (b.latitude - a.latitude) * t,
            longitude: a.longitude + (b.longitude - a.longitude) * t)
    }

    /// The point `distance` meters from `coordinate` toward `bearing` (degrees from north).
    static func move(_ coordinate: CLLocationCoordinate2D, bearing: Double, distance: CLLocationDistance) -> CLLocationCoordinate2D {
        let radians = bearing * .pi / 180
        return .init(
            latitude: coordinate.latitude + distance * cos(radians) / 110_540,
            longitude: coordinate.longitude + distance * sin(radians) / (111_320 * cos(coordinate.latitude * .pi / 180))
        )
    }

    /// Smallest angle between two headings, 0...180 degrees.
    static func headingDifference(_ a: Double, _ b: Double) -> Double {
        let difference = abs(a - b).truncatingRemainder(dividingBy: 360)
        return difference > 180 ? 360 - difference : difference
    }
}

nonisolated extension BTPattern {
    /// Index into `shape` for each entry of `stopCodes`, in order. Stops are points of the
    /// pattern itself, so each one is matched to the first close shape point after the previous stop
    /// (loops list their first stop again at the end).
    func stopShapeIndices(stops: [String: BTStop]) -> [Int] {
        guard !shape.isEmpty else { return stopCodes.map { _ in 0 } }
        var result: [Int] = []
        var start = 0
        for code in stopCodes {
            guard let stop = stops[code], start < shape.count else {
                result.append(min(start, shape.count - 1))
                continue
            }
            var best = start
            var bestDistance = CLLocationDistance.greatestFiniteMagnitude
            for index in start..<shape.count {
                let distance = Geo.distance(shape[index].coordinate, stop.coordinate)
                if distance < bestDistance {
                    bestDistance = distance
                    best = index
                }
                if bestDistance < 5 { break }
            }
            result.append(best)
            start = min(best + 1, shape.count - 1)
        }
        return result
    }

    /// The shape segment nearest `coordinate` (the vehicle is between `shape[index]` and
    /// `shape[index + 1]`). With a heading, segments running the other way are penalized so
    /// out-and-back roads resolve to the right direction.
    func progress(of coordinate: CLLocationCoordinate2D, heading: Double?) -> (index: Int, distance: CLLocationDistance)? {
        guard shape.count >= 2 else { return nil }
        var best: (index: Int, score: Double, distance: Double)?
        for index in 0..<(shape.count - 1) {
            let a = shape[index].coordinate
            let b = shape[index + 1].coordinate
            let distance = Geo.project(coordinate, onto: a, b).distance
            var score = distance
            if let heading, Geo.distance(a, b) > 3, Geo.headingDifference(a.bearing(to: b), heading) > 100 {
                score += 200
            }
            if score < (best?.score ?? .greatestFiniteMagnitude) { best = (index, score, distance) }
        }
        return best.map { ($0.index, $0.distance) }
    }

    /// Distance in meters along the shape between two shape indices.
    func alongDistance(from start: Int, to end: Int) -> CLLocationDistance {
        guard start < end, end < shape.count else { return 0 }
        var total: CLLocationDistance = 0
        for index in start..<end {
            total += Geo.distance(shape[index].coordinate, shape[index + 1].coordinate)
        }
        return total
    }

    func coordinates(from start: Int, to end: Int) -> [CLLocationCoordinate2D] {
        guard !shape.isEmpty else { return [] }
        let lower = max(0, min(start, shape.count - 1))
        let upper = max(lower, min(end, shape.count - 1))
        return shape[lower...upper].map(\.coordinate)
    }

    /// Shortest distance from `coordinate` to the pattern's line.
    func distance(to coordinate: CLLocationCoordinate2D) -> CLLocationDistance {
        guard shape.count >= 2 else {
            return shape.first.map { Geo.distance($0.coordinate, coordinate) } ?? .greatestFiniteMagnitude
        }
        var best = CLLocationDistance.greatestFiniteMagnitude
        for index in 0..<(shape.count - 1) {
            best = min(best, Geo.project(coordinate, onto: shape[index].coordinate, shape[index + 1].coordinate).distance)
        }
        return best
    }
}
