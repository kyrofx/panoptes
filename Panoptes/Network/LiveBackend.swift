import Foundation

/// REST + WebSocket client for the user's Panoptes server. Every request carries the
/// Aegis access token as a Bearer token; a 401 triggers one refresh and retry.
final class LiveBackend: PanoptesBackend {
    private let auth: AuthService
    private let baseURL: URL
    private let session: URLSession
    private var socket: RealtimeSocket?

    init(auth: AuthService, baseURL: URL = AppConfig.apiBaseURL) {
        self.auth = auth
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration)
    }

    // MARK: Circles

    func circles() async throws -> [SharingCircle] {
        try await request("GET", "circles")
    }

    func createCircle(name: String) async throws -> SharingCircle {
        try await request("POST", "circles", body: ["name": name])
    }

    func renameCircle(id: String, name: String) async throws -> SharingCircle {
        try await request("PATCH", "circles/\(id)", body: ["name": name])
    }

    func leaveCircle(id: String) async throws {
        try await send("POST", "circles/\(id)/leave")
    }

    func createInvite(circleID: String) async throws -> Invite {
        try await request("POST", "circles/\(circleID)/invites")
    }

    func acceptInvite(code: String) async throws -> SharingCircle {
        try await request("POST", "invites/\(code.uppercased())/accept")
    }

    func removeMember(circleID: String, userID: String) async throws {
        try await send("DELETE", "circles/\(circleID)/members/\(userID)")
    }

    func setSharing(circleID: String, enabled: Bool) async throws {
        try await send("PUT", "circles/\(circleID)/sharing", body: ["enabled": enabled])
    }

    func locations(circleID: String) async throws -> [MemberLocation] {
        try await request("GET", "circles/\(circleID)/locations")
    }

    func sendPlaceEvent(_ event: PlaceEventReport) async throws {
        try await send("POST", "events", body: event)
    }

    // MARK: Location

    func report(_ location: LocationReport, preferHTTP: Bool) async throws {
        if !preferHTTP, let socket, socket.isConnected {
            socket.send(type: "location", data: location)
        } else {
            try await send("POST", "locations", body: location)
        }
    }

    // MARK: Realtime

    func connect() -> AsyncStream<ServerEvent> {
        socket?.close()
        let socket = RealtimeSocket(url: AppConfig.realtimeURL, session: session) { [auth] in
            try await auth.validAccessToken()
        }
        self.socket = socket
        return socket.open()
    }

    func disconnect() {
        socket?.close()
        socket = nil
    }

    // MARK: Devices

    func registerDevice(id: String, _ registration: DeviceRegistration) async throws {
        try await send("PUT", "devices/\(id)", body: registration)
    }

    func devices() async throws -> [UserDevice] {
        try await request("GET", "devices")
    }

    func findDevice(id: String) async throws {
        try await send("POST", "devices/\(id)/find")
    }

    // MARK: Communication

    func sendPing(_ ping: PingRequest) async throws {
        try await send("POST", "pings", body: ping)
    }

    func sendRequest(_ kind: UserRequest.Kind, to userID: String) async throws {
        try await send("POST", "requests", body: ["kind": kind.rawValue, "userId": userID])
    }

    func shareETA(_ eta: ETAShareRequest) async throws -> ETAShare {
        try await request("POST", "etas", body: eta)
    }

    func updateETA(id: String, expectedArrival: Date) async throws {
        try await send("PATCH", "etas/\(id)", body: ["expectedArrival": expectedArrival])
    }

    func endETA(id: String) async throws {
        try await send("DELETE", "etas/\(id)")
    }

    // MARK: Safety

    func updateSafety(_ preferences: SafetyPreferences) async throws {
        try await send("PUT", "safety", body: preferences)
    }

    func startSOS(_ request: SOSRequest) async throws -> String {
        let response: IDResponse = try await self.request("POST", "sos", body: request)
        return response.id
    }

    func endSOS(id: String) async throws {
        try await send("POST", "sos/\(id)/end")
    }

    func startCheckIn(_ request: CheckInRequest) async throws -> CheckIn {
        try await self.request("POST", "checkins", body: request)
    }

    func confirmCheckIn(id: String) async throws {
        try await send("POST", "checkins/\(id)/confirm")
    }

    func startTrip(_ request: TripRequest) async throws -> Trip {
        try await self.request("POST", "trips", body: request)
    }

    func updateTrip(id: String, expectedArrival: Date) async throws {
        try await send("PATCH", "trips/\(id)", body: ["expectedArrival": expectedArrival])
    }

    func sendTripEvent(id: String, _ event: TripEventReport) async throws {
        try await send("POST", "trips/\(id)/events", body: event)
    }

    func sendAlert(_ alert: AlertReport) async throws {
        try await send("POST", "alerts", body: alert)
    }

    func accessLog() async throws -> [AccessLogEntry] {
        try await request("GET", "access-log")
    }

    // MARK: Sharing links

    func createTemporaryShare(expiresAt: Date) async throws -> TemporaryShare {
        try await request("POST", "shares", body: ["expiresAt": expiresAt])
    }

    func temporaryShares() async throws -> [TemporaryShare] {
        try await request("GET", "shares")
    }

    func revokeTemporaryShare(id: String) async throws {
        try await send("DELETE", "shares/\(id)")
    }

    // MARK: Realtime extras

    func sendNearbyToken(_ token: Data, to userID: String) async throws {
        try await send("POST", "nearby/tokens", body: NearbyTokenBody(toUserId: userID, token: token))
    }

    func sendTalk(start: TalkStart) { socket?.send(type: "talk_start", data: start) }
    func sendTalk(audio: TalkAudio) { socket?.send(type: "talk_audio", data: audio) }
    func sendTalk(end: TalkEnd) { socket?.send(type: "talk_end", data: end) }

    func talkAudio(sessionID: String) async throws -> [TalkAudio] {
        try await request("GET", "talk/\(sessionID)/audio")
    }

    private struct IDResponse: Decodable { let id: String }
    private struct NearbyTokenBody: Encodable { let toUserId: String; let token: Data }

    // MARK: HTTP

    private struct NoBody: Encodable {}
    private struct Empty: Decodable {}

    private func send(_ method: String, _ path: String) async throws {
        let _: Empty? = try await perform(method, path, body: NoBody?.none)
    }

    private func send<B: Encodable>(_ method: String, _ path: String, body: B) async throws {
        let _: Empty? = try await perform(method, path, body: body)
    }

    private func request<T: Decodable>(_ method: String, _ path: String) async throws -> T {
        guard let value: T = try await perform(method, path, body: NoBody?.none) else {
            throw BackendError.http(status: 204, message: "The server returned no data.")
        }
        return value
    }

    private func request<T: Decodable, B: Encodable>(_ method: String, _ path: String, body: B) async throws -> T {
        guard let value: T = try await perform(method, path, body: body) else {
            throw BackendError.http(status: 204, message: "The server returned no data.")
        }
        return value
    }

    private func perform<T: Decodable, B: Encodable>(_ method: String, _ path: String, body: B?, isRetry: Bool = false) async throws -> T? {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(try await auth.validAccessToken())", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSON.encoder.encode(body)
        }

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        if status == 401, !isRetry {
            try await auth.refresh()
            return try await perform(method, path, body: body, isRetry: true)
        }
        guard (200..<300).contains(status) else {
            let message = (try? JSON.decoder.decode([String: String].self, from: data))?["error"]
            throw BackendError.http(status: status, message: message)
        }
        if data.isEmpty || T.self == Empty.self { return nil }
        return try JSON.decoder.decode(T.self, from: data)
    }
}

/// One WebSocket with automatic reconnect (exponential backoff) and keepalive pings.
final class RealtimeSocket {
    private let url: URL
    private let session: URLSession
    private let token: () async throws -> String
    private var task: URLSessionWebSocketTask?
    private var runner: Task<Void, Never>?
    private var continuation: AsyncStream<ServerEvent>.Continuation?
    private(set) var isConnected = false

    init(url: URL, session: URLSession, token: @escaping () async throws -> String) {
        self.url = url
        self.session = session
        self.token = token
    }

    func open() -> AsyncStream<ServerEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: ServerEvent.self)
        self.continuation = continuation
        runner = Task { [weak self] in await self?.run() }
        return stream
    }

    func close() {
        runner?.cancel()
        runner = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        setConnected(false)
        continuation?.finish()
        continuation = nil
    }

    func send<T: Encodable>(type: String, data: T) {
        guard let task, let payload = try? JSON.encoder.encode(Outgoing(type: type, data: data)),
              let text = String(data: payload, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    private func run() async {
        var backoff: Double = 1
        while !Task.isCancelled {
            do {
                var request = URLRequest(url: url)
                request.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
                let task = session.webSocketTask(with: request)
                self.task = task
                task.resume()
                let keepalive = Task { [weak task] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(25))
                        task?.sendPing { _ in }
                    }
                }
                defer { keepalive.cancel() }

                while !Task.isCancelled {
                    let message = try await task.receive()
                    if !isConnected { setConnected(true); backoff = 1 }
                    if case .string(let text) = message, let event = Self.decode(text) {
                        continuation?.yield(event)
                    }
                }
            } catch {
                setConnected(false)
            }
            if Task.isCancelled { break }
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 60)
        }
    }

    private func setConnected(_ connected: Bool) {
        guard connected != isConnected else { return }
        isConnected = connected
        continuation?.yield(.connectionChanged(connected))
    }

    private struct Outgoing<T: Encodable>: Encodable {
        let type: String
        let data: T
    }

    private struct Envelope: Decodable { let type: String }
    private struct Payload<T: Decodable>: Decodable { let data: T }
    private struct Removed: Decodable { let id: String }

    private static func decode(_ text: String) -> ServerEvent? {
        let data = Data(text.utf8)
        guard let type = try? JSON.decoder.decode(Envelope.self, from: data).type else { return nil }
        func payload<T: Decodable>(_: T.Type) -> T? { try? JSON.decoder.decode(Payload<T>.self, from: data).data }
        switch type {
        case "location": return payload(MemberLocation.self).map(ServerEvent.location)
        case "place_event": return payload(PlaceEvent.self).map(ServerEvent.placeEvent)
        case "circle_updated": return payload(SharingCircle.self).map(ServerEvent.circleUpdated)
        case "circle_removed": return payload(Removed.self).map { .circleRemoved(id: $0.id) }
        case "ping": return payload(Ping.self).map(ServerEvent.ping)
        case "request": return payload(UserRequest.self).map(ServerEvent.request)
        case "eta": return payload(ETAShare.self).map(ServerEvent.etaShare)
        case "eta_ended": return payload(Removed.self).map { .etaEnded(id: $0.id) }
        case "safety_alert": return payload(SafetyAlert.self).map(ServerEvent.safetyAlert)
        case "trip": return payload(Trip.self).map(ServerEvent.trip)
        case "nearby_token": return payload(NearbyToken.self).map(ServerEvent.nearbyToken)
        case "talk_start": return payload(TalkStart.self).map(ServerEvent.talkStart)
        case "talk_audio": return payload(TalkAudio.self).map(ServerEvent.talkAudio)
        case "talk_end": return payload(TalkEnd.self).map(ServerEvent.talkEnd)
        case "find_device": return .findDevice
        default: return nil
        }
    }
}
