import CoreLocation
import Foundation

/// Source of Blacksburg Transit data. `RideBTClient` uses the ridebt.org live-map JSON;
/// the documented XML service (bt4uclassic.org) could back this protocol if that changes.
nonisolated protocol TransitProvider: AnyObject, Sendable {
    func routes() async throws -> [BTRoute]
    func patterns() async throws -> [(routeID: String, name: String)]
    func pattern(named name: String, routeID: String) async throws -> BTPatternResult
    func buses() async throws -> [BTBus]
    func departures(stopCode: String, count: Int) async throws -> [BTDeparture]
}

nonisolated final class RideBTClient: TransitProvider {
    private let endpoint = URL(string: "https://ridebt.org/index.php")!
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 15
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    func routes() async throws -> [BTRoute] {
        let raw: [String: [RawRoute]] = try await call("getRoutes")
        return raw.values.compactMap(\.first).map { route in
            BTRoute(
                id: route.routeShortName,
                name: route.routeName,
                colorHex: route.routeColor ?? "8B1F41",
                textColorHex: route.routeTextColor ?? "FFFFFF",
                scheduleURL: route.routeUrl.flatMap { URL(string: $0.replacingOccurrences(of: "http://", with: "https://")) }
            )
        }
        .sorted { $0.id < $1.id }
    }

    func patterns() async throws -> [(routeID: String, name: String)] {
        let raw: [RawPattern] = try await call("getRoutePatterns")
        return raw.map { ($0.routeId, $0.name) }
    }

    func pattern(named name: String, routeID: String) async throws -> BTPatternResult {
        let raw: [RawPatternPoint] = try await call("getPatternPoints", form: ["patternName": name])
        var stops: [BTStop] = []
        for point in raw where point.isBusStop == "Y" {
            guard let code = point.stopCode, !code.isEmpty,
                let latitude = point.latitude.value, let longitude = point.longitude.value
            else { continue }
            stops.append(
                BTStop(
                    id: code, name: point.patternPointName ?? "Stop \(code)",
                    latitude: latitude, longitude: longitude, routeIDs: [routeID]))
        }
        let pattern = BTPattern(
            routeID: routeID, name: name,
            shape: raw.compactMap { point in
                guard let latitude = point.latitude.value, let longitude = point.longitude.value else { return nil }
                return .init(latitude: latitude, longitude: longitude)
            },
            stopCodes: stops.map(\.id)
        )
        return BTPatternResult(pattern: pattern, stops: stops)
    }

    func buses() async throws -> [BTBus] {
        let raw: [RawBus] = try await call("getBuses")
        return raw.compactMap { bus in
            guard let state = bus.states.max(by: { ($0.version ?? 0) < ($1.version ?? 0) }),
                let latitude = state.latitude.value, let longitude = state.longitude.value
            else { return nil }
            return BTBus(
                id: bus.id,
                routeID: bus.routeId,
                patternName: bus.patternName ?? "",
                stopCode: bus.stopId,
                coordinate: .init(latitude: latitude, longitude: longitude),
                heading: state.direction?.value,
                speed: state.speed?.value,
                passengers: state.passengers?.value.map { Int($0) },
                percentFull: bus.percentOfCapacity?.value,
                isAtStop: state.isBusAtStop == "Y",
                updatedAt: state.version.map { Date(timeIntervalSince1970: $0 / 1000) } ?? .now
            )
        }
    }

    func departures(stopCode: String, count: Int) async throws -> [BTDeparture] {
        // Must be a form-encoded POST body; query-string parameters silently return [].
        let raw: [RawDeparture] = try await call(
            "getNextDeparturesForStop",
            form: [
                "stopCode": stopCode, "numOfTrips": String(count),
            ])
        return raw.compactMap { departure in
            guard let time = JSON.parseDate(departure.adjustedDepartureTime) else { return nil }
            return BTDeparture(
                routeID: departure.routeShortName, patternName: departure.patternName ?? "",
                stopName: departure.stopName ?? "", time: time)
        }
        .sorted { $0.time < $1.time }
    }

    // MARK: Request

    private func call<T: Decodable>(_ method: String, form: [String: String] = [:]) async throws -> T {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            .init(name: "option", value: "com_ajax"),
            .init(name: "module", value: "bt_map"),
            .init(name: "format", value: "json"),
            .init(name: "method", value: method),
        ]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody =
            form
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
            .data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TransitError.unavailable }
        let envelope = try JSONDecoder().decode(BTEnvelope<T>.self, from: data)
        guard envelope.success, let value = envelope.data else { throw TransitError.unavailable }
        return value
    }
}

nonisolated enum TransitError: LocalizedError {
    case unavailable
    var errorDescription: String? { "Blacksburg Transit data isn't available right now." }
}
