import Foundation

/// REST + WebSocket client for the user's Panoptes server. Every request carries the Aegis
/// access token as a Bearer token; a 401 triggers one refresh and retry.
///
/// This is the end-to-end encryption boundary: everything with content is sealed here before it
/// leaves the phone and opened here when it arrives. The server sees only `Sealed` values plus the
/// routing metadata listed in docs/API.md. Nothing falls back to plaintext.
final class LiveBackend: PanoptesBackend, KeyTransport {
    let crypto = E2EE()
    private let auth: AuthService
    private let baseURL: URL
    private let session: URLSession
    private var socket: RealtimeSocket?
    private var eventPump: Task<Void, Never>?

    // Routing state, used to decide who gets keys. The server enforces the same rules.
    private var circleCache: [String: SharingCircle] = [:]
    private var safetyContacts: [String] = []
    private var sosContacts: Set<String> = []
    private var tripWatchers: [String: Set<String>] = [:]
    private var etaCache: [String: (to: Recipient, content: DestinationContent)] = [:]
    private var talkKeys: [String: Data] = [:]
    private var talkQueue: Task<Void, Never>?
    private var lastReport: LocationReport?
    private var deviceID: String?
    private var linkKeys: [String: LinkKey]

    private static let linkKeysKey = "e2ee.links"

    init(auth: AuthService, baseURL: URL = AppConfig.apiBaseURL) {
        self.auth = auth
        self.baseURL = baseURL
        session = URLSession(configuration: SecureTransport.configuration())
        linkKeys = Keychain.load([String: LinkKey].self, for: Self.linkKeysKey) ?? [:]
        crypto.transport = self
        if let userId = auth.user?.sub { try? crypto.activate(userId: userId) }
    }

    private var meID: String? { auth.user?.sub }

    // MARK: Circles

    func circles() async throws -> [SharingCircle] {
        let list: [SharingCircle] = try await request("GET", "circles")
        circleCache = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        return list
    }

    func createCircle(name: String) async throws -> SharingCircle {
        cache(try await request("POST", "circles", body: ["name": name]))
    }

    func renameCircle(id: String, name: String) async throws -> SharingCircle {
        cache(try await request("PATCH", "circles/\(id)", body: ["name": name]))
    }

    func leaveCircle(id: String) async throws {
        try await send("POST", "circles/\(id)/leave")
        circleCache[id] = nil
    }

    func createInvite(circleID: String) async throws -> Invite {
        try await request("POST", "circles/\(circleID)/invites")
    }

    func acceptInvite(code: String) async throws -> SharingCircle {
        cache(try await request("POST", "invites/\(code.uppercased())/accept"))
    }

    func removeMember(circleID: String, userID: String) async throws {
        try await send("DELETE", "circles/\(circleID)/members/\(userID)")
        circleCache[circleID]?.members.removeAll { $0.id == userID }
    }

    func setSharing(circleID: String, enabled: Bool) async throws {
        try await send("PUT", "circles/\(circleID)/sharing", body: ["enabled": enabled])
        circleCache[circleID]?.isSharing = enabled
    }

    func locations(circleID: String) async throws -> [MemberLocation] {
        let wire: [WireFromUser] = try await request("GET", "circles/\(circleID)/locations")
        var result: [MemberLocation] = []
        for item in wire {
            // A last known location is state, not an event: a repeat is fine here.
            guard let opened = await open(item.sealed, LocationReport.self, .location, from: item.userId) else { continue }
            result.append(MemberLocation(userId: item.userId, location: opened.value))
        }
        return result
    }

    func sendPlaceEvent(_ event: PlaceEventReport) async throws {
        guard let message = try await sealOrSkip(event, .placeEvent, to: try await locationAudience()) else { return }
        try await send("POST", "events", body: AudienceBody(audience: message.audience, sealed: message.sealed))
    }

    @discardableResult
    private func cache(_ circle: SharingCircle) -> SharingCircle {
        circleCache[circle.id] = circle
        return circle
    }

    // MARK: Location

    func report(_ location: LocationReport, preferHTTP: Bool) async throws {
        lastReport = location
        await uploadToLinks(location)
        guard let message = try await sealOrSkip(location, .location, to: try await locationAudience()) else { return }
        let body = LocationBody(deviceId: location.deviceId, audience: message.audience, sealed: message.sealed)
        if !preferHTTP, let socket, socket.isConnected {
            socket.send(type: "location", data: body)
        } else {
            try await send("POST", "locations", body: body)
        }
    }

    /// Everyone in a circle the user shares with, plus SOS contacts while an SOS is active.
    private func locationAudience() async throws -> Set<String> {
        if circleCache.isEmpty { _ = try? await circles() }
        let shared = circleCache.values.filter(\.isSharing).flatMap { $0.members.map(\.id) }
        return Set(shared).union(sosContacts)
    }

    /// After an audience change (someone joined, or asked for a key) send the latest location
    /// again so new recipients don't wait for the next movement.
    private func resendLatestLocation() {
        guard let lastReport else { return }
        Task { try? await report(lastReport, preferHTTP: false) }
    }

    // MARK: Realtime

    func connect() -> AsyncStream<ServerEvent> {
        disconnect()
        let socket = RealtimeSocket(url: AppConfig.realtimeURL, session: session) { [weak self] in
            guard let self else { throw AuthError.signedOut }
            return try await self.headers()
        }
        self.socket = socket
        let raw = socket.open()
        let (stream, continuation) = AsyncStream.makeStream(of: ServerEvent.self)
        // Events are opened one at a time, in arrival order, so a talk_start's key is
        // always known before that session's audio frames are decrypted.
        eventPump = Task { [weak self] in
            for await message in raw {
                guard let self else { break }
                if let event = await self.event(from: message) { continuation.yield(event) }
            }
            continuation.finish()
        }
        Task { await crypto.syncGrants(force: true) }
        return stream
    }

    func disconnect() {
        socket?.close()
        socket = nil
        eventPump?.cancel()
        eventPump = nil
    }

    private func event(from message: RealtimeSocket.Message) async -> ServerEvent? {
        switch message {
        case .connectionChanged(let connected):
            return .connectionChanged(connected)
        case .event(let type, let data):
            func payload<T: Decodable>(_: T.Type) -> T? { try? JSON.decoder.decode(Payload<T>.self, from: data).data }
            switch type {
            case "location":
                guard let wire = payload(WireFromUser.self),
                    let opened = await open(wire.sealed, LocationReport.self, .location, from: wire.userId), opened.isFresh
                else { return nil }
                return .location(MemberLocation(userId: wire.userId, location: opened.value))
            case "place_event":
                guard let wire = payload(WireFromUser.self),
                    let opened = await open(wire.sealed, PlaceEventReport.self, .placeEvent, from: wire.userId), opened.isFresh
                else { return nil }
                let event = opened.value
                return .placeEvent(
                    PlaceEvent(userId: wire.userId, placeName: event.placeName, kind: event.kind, timestamp: event.timestamp))
            case "circle_updated":
                guard let circle = payload(SharingCircle.self) else { return nil }
                let before = Set(circleCache[circle.id]?.members.map(\.id) ?? [])
                cache(circle)
                if circle.isSharing, !Set(circle.members.map(\.id)).subtracting(before).isEmpty { resendLatestLocation() }
                return .circleUpdated(circle)
            case "circle_removed":
                guard let removed = payload(Removed.self) else { return nil }
                circleCache[removed.id] = nil
                return .circleRemoved(id: removed.id)
            case "ping":
                guard let wire = payload(WirePing.self),
                    let opened = await open(wire.sealed, PingContent.self, .ping, from: wire.fromUserId), opened.isFresh
                else { return nil }
                let ping = opened.value
                return .ping(
                    Ping(
                        id: wire.id, fromUserId: wire.fromUserId, latitude: ping.latitude, longitude: ping.longitude,
                        label: ping.label, message: ping.message, timestamp: wire.timestamp))
            case "request":
                return payload(UserRequest.self).map(ServerEvent.request)
            case "eta":
                guard let wire = payload(WireETA.self),
                    let opened = await open(wire.sealed, DestinationContent.self, .eta, from: wire.userId), opened.isFresh
                else { return nil }
                let eta = opened.value
                return .etaShare(
                    ETAShare(
                        id: wire.id, userId: wire.userId, destinationName: eta.destinationName,
                        latitude: eta.latitude, longitude: eta.longitude,
                        expectedArrival: eta.expectedArrival, mode: eta.mode, updatedAt: wire.updatedAt))
            case "eta_ended":
                return payload(Removed.self).map { .etaEnded(id: $0.id) }
            case "safety_alert":
                guard let wire = payload(WireSafetyAlert.self) else { return nil }
                return await safetyAlert(from: wire).map(ServerEvent.safetyAlert)
            case "trip":
                guard let wire = payload(WireTrip.self), let trip = await trip(from: wire, freshOnly: true) else { return nil }
                return .trip(trip)
            case "nearby_token":
                guard let wire = payload(WireNearby.self),
                    let opened = await open(wire.sealed, NearbyContent.self, .nearbyToken, from: wire.fromUserId), opened.isFresh
                else { return nil }
                return .nearbyToken(NearbyToken(fromUserId: wire.fromUserId, token: opened.value.token))
            case "talk_start":
                guard let wire = payload(WireTalkStart.self), let start = await talkStart(from: wire, freshOnly: true) else { return nil }
                return .talkStart(start)
            case "talk_audio":
                guard let wire = payload(WireTalkAudio.self), let audio = talkAudio(from: wire) else { return nil }
                return .talkAudio(audio)
            case "talk_end":
                return payload(TalkEnd.self).map(ServerEvent.talkEnd)
            case "find_device":
                return .findDevice
            case "key_grant":
                if let set = payload(GrantSet.self) { try? await crypto.receive(set) }
                return nil
            case "key_request":
                if let request = payload(KeyRequest.self),
                    await crypto.handleKeyRequest(
                        requesterUserId: request.requesterUserId,
                        requesterKeyId: request.requesterKeyId, epochId: request.epochId)
                {
                    resendLatestLocation()
                }
                return nil
            case "keys_changed":
                if let changed = payload(KeysChanged.self) { crypto.keysChanged(for: changed.userId) }
                return nil
            default:
                return nil
            }
        }
    }

    // MARK: Devices

    func registerDevice(id: String, _ registration: DeviceRegistration) async throws {
        deviceID = id
        var registration = registration
        registration.keyId = crypto.identity?.keyId
        try await send("PUT", "devices/\(id)", body: registration)
        try await crypto.publishIdentityIfNeeded()
        await crypto.syncGrants(force: true)
    }

    func devices() async throws -> [UserDevice] {
        let wire: [WireUserDevice] = try await request("GET", "devices")
        var devices: [UserDevice] = []
        for device in wire {
            var location: LocationReport?
            if let sealed = device.sealedLocation, let meID {
                location = await open(sealed, LocationReport.self, .location, from: meID)?.value
            }
            devices.append(
                UserDevice(
                    id: device.id, name: device.name, model: device.model,
                    lastSeen: device.lastSeen, location: location))
        }
        return devices
    }

    func findDevice(id: String) async throws {
        try await send("POST", "devices/\(id)/find")
    }

    // MARK: Communication

    func sendPing(_ ping: PingRequest) async throws {
        let content = PingContent(latitude: ping.latitude, longitude: ping.longitude, label: ping.label, message: ping.message)
        let message = try await crypto.seal(content, kind: .ping, to: try await users(for: ping.to))
        try await send("POST", "pings", body: RecipientBody(to: ping.to, audience: message.audience, sealed: message.sealed))
    }

    func sendRequest(_ kind: UserRequest.Kind, to userID: String) async throws {
        try await send("POST", "requests", body: ["kind": kind.rawValue, "userId": userID])
    }

    func shareETA(_ eta: ETAShareRequest) async throws -> ETAShare {
        let content = DestinationContent(
            destinationName: eta.destinationName, latitude: eta.latitude, longitude: eta.longitude,
            expectedArrival: eta.expectedArrival, mode: eta.mode)
        let message = try await crypto.seal(content, kind: .eta, to: try await users(for: eta.to))
        let created: Created = try await request(
            "POST", "etas",
            body: RecipientBody(to: eta.to, audience: message.audience, sealed: message.sealed))
        etaCache[created.id] = (eta.to, content)
        return ETAShare(
            id: created.id, userId: meID ?? "", destinationName: eta.destinationName, latitude: eta.latitude,
            longitude: eta.longitude, expectedArrival: eta.expectedArrival, mode: eta.mode,
            updatedAt: created.updatedAt ?? .now)
    }

    func updateETA(id: String, expectedArrival: Date) async throws {
        guard var cached = etaCache[id] else { throw BackendError.http(status: 404, message: "That ETA has already ended.") }
        cached.content.expectedArrival = expectedArrival
        let message = try await crypto.seal(cached.content, kind: .eta, to: try await users(for: cached.to))
        try await send("PATCH", "etas/\(id)", body: AudienceBody(audience: message.audience, sealed: message.sealed))
        etaCache[id] = cached
    }

    func endETA(id: String) async throws {
        try await send("DELETE", "etas/\(id)")
        etaCache[id] = nil
    }

    private func users(for recipient: Recipient) async throws -> Set<String> {
        if let userId = recipient.userId { return [userId] }
        guard let circleId = recipient.circleId else { return [] }
        if circleCache[circleId] == nil { _ = try await circles() }
        return Set(circleCache[circleId]?.members.map(\.id) ?? [])
    }

    // MARK: Safety

    func updateSafety(_ preferences: SafetyPreferences) async throws {
        safetyContacts = preferences.contacts
        try await send("PUT", "safety", body: preferences)
    }

    func startSOS(_ request: SOSRequest) async throws -> String {
        let recipients = try await contacts(request.contacts)
        sosContacts = recipients
        crypto.clearUndeliverable()
        let content = SOSContent(
            latitude: request.latitude, longitude: request.longitude,
            horizontalAccuracy: request.horizontalAccuracy, timestamp: request.timestamp,
            emergencyInfo: request.emergencyInfo)
        // The alert goes out even if nobody can receive the details; who missed them is shown.
        let message = await sealForSafety(content, .sos, to: recipients)
        let response: IDResponse = try await self.request(
            "POST", "sos",
            body: SafetyBody(
                contacts: request.contacts, audience: message?.audience ?? Array(recipients), sealed: message?.sealed
            ))
        resendLatestLocation()
        return response.id
    }

    func endSOS(id: String) async throws {
        try await send("POST", "sos/\(id)/end")
        sosContacts = []
        crypto.clearUndeliverable()
    }

    func startCheckIn(_ request: CheckInRequest) async throws -> CheckIn {
        try await self.request("POST", "checkins", body: request)
    }

    func confirmCheckIn(id: String) async throws {
        try await send("POST", "checkins/\(id)/confirm")
    }

    func startTrip(_ request: TripRequest) async throws -> Trip {
        let recipients = try await contacts(request.watchers)
        let content = DestinationContent(
            destinationName: request.destinationName, latitude: request.latitude,
            longitude: request.longitude, expectedArrival: request.expectedArrival, mode: request.mode)
        let message = await sealForSafety(content, .trip, to: recipients)
        let wire: WireTrip = try await self.request(
            "POST", "trips",
            body: TripBody(
                expectedArrival: request.expectedArrival, watchers: request.watchers,
                audience: message?.audience ?? Array(recipients), sealed: message?.sealed
            ))
        tripWatchers[wire.id] = recipients
        return Trip(
            id: wire.id, userId: wire.userId, destinationName: request.destinationName, latitude: request.latitude,
            longitude: request.longitude, expectedArrival: wire.expectedArrival, mode: request.mode,
            watchers: wire.watchers, status: wire.status, startedAt: wire.startedAt)
    }

    func updateTrip(id: String, expectedArrival: Date) async throws {
        try await send("PATCH", "trips/\(id)", body: ["expectedArrival": expectedArrival])
    }

    func sendTripEvent(id: String, _ event: TripEventReport) async throws {
        let recipients: Set<String>
        if let watchers = tripWatchers[id] { recipients = watchers } else { recipients = try await contacts(safetyContacts) }
        let message = await sealForSafety(event, .tripEvent, to: recipients)
        try await send(
            "POST", "trips/\(id)/events",
            body: KindBody(
                kind: event.kind.rawValue, audience: message?.audience ?? Array(recipients), sealed: message?.sealed
            ))
        if event.kind == .arrived || event.kind == .ended { tripWatchers[id] = nil }
    }

    func sendAlert(_ alert: AlertReport) async throws {
        let recipients = try await contacts(safetyContacts)
        let message = await sealForSafety(alert, .alert, to: recipients)
        try await send(
            "POST", "alerts",
            body: KindBody(
                kind: alert.kind.rawValue, audience: message?.audience ?? Array(recipients), sealed: message?.sealed
            ))
    }

    func accessLog() async throws -> [AccessLogEntry] {
        try await request("GET", "access-log")
    }

    /// Empty means everyone the user shares with (as for `SafetyPreferences.contacts`).
    private func contacts(_ list: [String]) async throws -> Set<String> {
        if !list.isEmpty { return Set(list) }
        return try await locationAudience().subtracting(meID.map { [$0] } ?? [])
    }

    /// Seals safety details. Recipients without keys are recorded so the UI can name them;
    /// if nobody can receive them the alert still goes out, without details.
    private func sealForSafety<T: Encodable>(_ payload: T, _ kind: SealedKind, to recipients: Set<String>) async -> SealedMessage? {
        do {
            let message = try await crypto.seal(payload, kind: kind, to: recipients)
            crypto.noteUndeliverable(message.missing)
            return message
        } catch {
            crypto.noteUndeliverable(recipients)
            return nil
        }
    }

    private func safetyAlert(from wire: WireSafetyAlert) async -> SafetyAlert? {
        var alert = SafetyAlert(
            id: wire.id, kind: wire.kind, userId: wire.userId, latitude: nil, longitude: nil,
            batteryLevel: nil, emergencyInfo: nil, refId: wire.refId, destinationName: nil,
            timestamp: wire.timestamp)
        guard let sealed = wire.sealed else { return alert }
        // Details that fail to open are dropped, but the alert itself is always delivered.
        switch sealed.kind {
        case .sos:
            guard let opened = await open(sealed, SOSContent.self, .sos, from: wire.userId) else { break }
            guard opened.isFresh || wire.kind != .sos else { return nil }
            alert.latitude = opened.value.latitude
            alert.longitude = opened.value.longitude
            alert.emergencyInfo = opened.value.emergencyInfo
        case .alert:
            guard let opened = await open(sealed, AlertReport.self, .alert, from: wire.userId) else { break }
            guard opened.isFresh else { return nil }
            alert.latitude = opened.value.latitude
            alert.longitude = opened.value.longitude
            alert.batteryLevel = opened.value.batteryLevel
        case .trip:
            guard let opened = await open(sealed, DestinationContent.self, .trip, from: wire.userId) else { break }
            alert.destinationName = opened.value.destinationName
        case .tripEvent:
            guard let opened = await open(sealed, TripEventReport.self, .tripEvent, from: wire.userId) else { break }
            guard opened.isFresh else { return nil }
            alert.latitude = opened.value.latitude
            alert.longitude = opened.value.longitude
        default:
            break
        }
        return alert
    }

    private func trip(from wire: WireTrip, freshOnly: Bool) async -> Trip? {
        guard let sealed = wire.sealed,
            let opened = await open(sealed, DestinationContent.self, .trip, from: wire.userId),
            !freshOnly || opened.isFresh
        else { return nil }
        let content = opened.value
        return Trip(
            id: wire.id, userId: wire.userId, destinationName: content.destinationName, latitude: content.latitude,
            longitude: content.longitude, expectedArrival: wire.expectedArrival, mode: content.mode,
            watchers: wire.watchers, status: wire.status, startedAt: wire.startedAt)
    }

    // MARK: Sharing links

    func createTemporaryShare(expiresAt: Date) async throws -> TemporaryShare {
        let share: TemporaryShare = try await request("POST", "shares", body: ["expiresAt": expiresAt])
        let key = LinkCipher.newKey()
        linkKeys[share.id] = LinkKey(key: key, code: share.url.lastPathComponent, expiresAt: share.expiresAt)
        saveLinkKeys()
        if let lastReport { await uploadToLinks(lastReport) }
        return TemporaryShare(
            id: share.id, url: LinkCipher.url(share.url, key: key),
            createdAt: share.createdAt, expiresAt: share.expiresAt)
    }

    func temporaryShares() async throws -> [TemporaryShare] {
        let shares: [TemporaryShare] = try await request("GET", "shares")
        linkKeys = linkKeys.filter { id, link in link.expiresAt > .now && shares.contains { $0.id == id } }
        saveLinkKeys()
        // A link made on another device has no key here; it's shown without one.
        return shares.map { share in
            guard let link = linkKeys[share.id] else { return share }
            return TemporaryShare(
                id: share.id, url: LinkCipher.url(share.url, key: link.key),
                createdAt: share.createdAt, expiresAt: share.expiresAt)
        }
    }

    func revokeTemporaryShare(id: String) async throws {
        try await send("DELETE", "shares/\(id)")
        linkKeys[id] = nil
        saveLinkKeys()
    }

    private func uploadToLinks(_ location: LocationReport) async {
        let active = linkKeys.filter { $0.value.expiresAt > .now }
        guard !active.isEmpty else { return }
        let content = ShareLocationContent(
            name: auth.user?.displayName ?? "Panoptes", latitude: location.latitude,
            longitude: location.longitude, horizontalAccuracy: location.horizontalAccuracy,
            timestamp: location.timestamp)
        guard let plaintext = try? JSON.encoder.encode(content) else { return }
        for (id, link) in active {
            guard let box = try? LinkCipher.seal(plaintext, key: link.key, linkCode: link.code) else { continue }
            try? await send("PUT", "shares/\(id)/location", body: box)
        }
    }

    private func saveLinkKeys() {
        try? Keychain.save(linkKeys, for: Self.linkKeysKey)
    }

    // MARK: Realtime extras

    func sendNearbyToken(_ token: Data, to userID: String) async throws {
        let message = try await crypto.seal(NearbyContent(token: token), kind: .nearbyToken, to: [userID])
        try await send("POST", "nearby/tokens", body: NearbyBody(toUserId: userID, audience: message.audience, sealed: message.sealed))
    }

    /// Talk frames go out in order through one queue: start (sealed, async), then audio, then end.
    private func enqueueTalk(_ work: @escaping () async -> Void) {
        let previous = talkQueue
        talkQueue = Task {
            await previous?.value
            await work()
        }
    }

    func sendTalk(start: TalkStart) {
        let key = FrameCipher.newSessionKey()
        talkKeys[start.sessionId] = key
        enqueueTalk { [weak self] in
            guard let self else { return }
            let recipients: Set<String>
            if let ids = start.toUserIds {
                recipients = Set(ids)
            } else {
                recipients = (try? await self.users(for: Recipient(circleId: start.circleId))) ?? []
            }
            guard
                let message = try? await self.crypto.seal(
                    TalkStartContent(sampleRate: start.sampleRate, sessionKey: key),
                    kind: .talkStart, to: recipients)
            else { return }
            self.socket?.send(
                type: "talk_start",
                data: TalkStartBody(
                    sessionId: start.sessionId, circleId: start.circleId, toUserIds: start.toUserIds,
                    audience: message.audience, sealed: message.sealed
                ))
        }
    }

    func sendTalk(audio: TalkAudio) {
        guard let key = talkKeys[audio.sessionId],
            let box = try? FrameCipher.seal(audio.pcm, key: key, sessionId: audio.sessionId, seq: audio.seq)
        else { return }
        let wire = WireTalkAudio(sessionId: audio.sessionId, seq: audio.seq, nonce: box.nonce, ciphertext: box.ciphertext)
        enqueueTalk { [weak self] in self?.socket?.send(type: "talk_audio", data: wire) }
    }

    func sendTalk(end: TalkEnd) {
        enqueueTalk { [weak self] in
            self?.socket?.send(type: "talk_end", data: end)
            self?.talkKeys[end.sessionId] = nil
        }
    }

    func talkAudio(sessionID: String) async throws -> [TalkAudio] {
        let buffered: BufferedTalk = try await request("GET", "talk/\(sessionID)/audio")
        if talkKeys[sessionID] == nil, let start = buffered.start {
            _ = await talkStart(from: start, freshOnly: false)
        }
        return buffered.frames.compactMap(talkAudio(from:))
    }

    private func talkStart(from wire: WireTalkStart, freshOnly: Bool) async -> TalkStart? {
        guard let opened = await open(wire.sealed, TalkStartContent.self, .talkStart, from: wire.fromUserId),
            !freshOnly || opened.isFresh, opened.value.sessionKey.count == 32
        else { return nil }
        talkKeys[wire.sessionId] = opened.value.sessionKey
        return TalkStart(
            sessionId: wire.sessionId, fromUserId: wire.fromUserId, circleId: wire.circleId,
            toUserIds: wire.toUserIds, sampleRate: opened.value.sampleRate)
    }

    private func talkAudio(from wire: WireTalkAudio) -> TalkAudio? {
        guard let key = talkKeys[wire.sessionId],
            let pcm = try? FrameCipher.open(
                SymmetricBox(nonce: wire.nonce, ciphertext: wire.ciphertext),
                key: key, sessionId: wire.sessionId, seq: wire.seq)
        else { return nil }
        return TalkAudio(sessionId: wire.sessionId, seq: wire.seq, pcm: pcm)
    }

    // MARK: Sealing helpers

    /// Seals, or returns nil when nobody in the audience has keys yet (nothing to send).
    private func sealOrSkip<T: Encodable>(_ payload: T, _ kind: SealedKind, to recipients: Set<String>) async throws -> SealedMessage? {
        do {
            return try await crypto.seal(payload, kind: kind, to: recipients)
        } catch E2EEError.noRecipients {
            return nil
        }
    }

    /// Opens a sealed value and checks it came from the user the server says it did.
    /// Failures are dropped: a message that doesn't verify is never shown.
    private func open<T: Decodable & Sendable>(
        _ sealed: Sealed, _ type: T.Type, _ kind: SealedKind,
        from userId: String
    ) async -> Opened<T>? {
        do {
            let opened = try await crypto.open(sealed, as: type, kind: kind)
            guard opened.fromUserId == userId else { return nil }
            return opened
        } catch {
            #if DEBUG
            print("[E2EE] dropped \(kind.rawValue) from \(userId): \(error)")
            #endif
            return nil
        }
    }

    // MARK: KeyTransport

    func publish(bundle: DeviceKeyBundle) async throws {
        try await send("PUT", "devices/\(deviceID ?? CircleStore.deviceID)/keys", body: bundle)
    }

    func fetchBundles(userIds: [String]) async throws -> [DeviceKeyBundle] {
        let ids = userIds.map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-_."))) ?? $0 }
        return try await request("GET", "keys", query: [URLQueryItem(name: "userIds", value: ids.joined(separator: ","))])
    }

    func publish(grants: GrantSet) async throws {
        try await send("POST", "keys/grants", body: grants)
    }

    func pendingGrants() async throws -> [GrantSet] {
        try await request("GET", "keys/grants")
    }

    func requestGrant(fromKeyId: Data, epochId: Data) async throws {
        try await send("POST", "keys/grants/request", body: GrantRequest(fromKeyId: fromKeyId, epochId: epochId))
    }

    // MARK: HTTP

    private struct NoBody: Encodable {}
    private struct Empty: Decodable {}

    private func headers() async throws -> [String: String] {
        var headers = ["Authorization": "Bearer \(try await auth.validAccessToken())"]
        if let keyId = crypto.identity?.keyId { headers["Panoptes-Key-Id"] = keyId.base64EncodedString() }
        return headers
    }

    private func send(_ method: String, _ path: String) async throws {
        let _: Empty? = try await perform(method, path, body: NoBody?.none)
    }

    private func send<B: Encodable>(_ method: String, _ path: String, body: B) async throws {
        let _: Empty? = try await perform(method, path, body: body)
    }

    private func request<T: Decodable>(_ method: String, _ path: String, query: [URLQueryItem] = []) async throws -> T {
        guard let value: T = try await perform(method, path, query: query, body: NoBody?.none) else {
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

    private func perform<T: Decodable, B: Encodable>(
        _ method: String, _ path: String, query: [URLQueryItem] = [],
        body: B?, isRetry: Bool = false
    ) async throws -> T? {
        var url = baseURL.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in try await headers() { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSON.encoder.encode(body)
        }

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        if status == 401, !isRetry {
            try await auth.refresh()
            return try await perform(method, path, query: query, body: body, isRetry: true)
        }
        guard (200..<300).contains(status) else {
            let message = (try? JSON.decoder.decode([String: String].self, from: data))?["error"]
            throw BackendError.http(status: status, message: message)
        }
        if data.isEmpty || T.self == Empty.self { return nil }
        return try JSON.decoder.decode(T.self, from: data)
    }
}

// MARK: - Wire shapes (outer, routing-only; content is in `sealed`)

private nonisolated struct Payload<T: Decodable>: Decodable { let data: T }
private nonisolated struct Removed: Decodable { let id: String }
private nonisolated struct IDResponse: Decodable { let id: String }
private nonisolated struct Created: Decodable {
    let id: String
    let updatedAt: Date?
}

private nonisolated struct LocationBody: Encodable {
    let deviceId: String
    let audience: [String]
    let sealed: Sealed
}
private nonisolated struct AudienceBody: Encodable {
    let audience: [String]
    let sealed: Sealed
}
private nonisolated struct RecipientBody: Encodable {
    let to: Recipient
    let audience: [String]
    let sealed: Sealed
}
private nonisolated struct SafetyBody: Encodable {
    let contacts: [String]
    let audience: [String]
    let sealed: Sealed?
}
private nonisolated struct KindBody: Encodable {
    let kind: String
    let audience: [String]
    let sealed: Sealed?
}
private nonisolated struct NearbyBody: Encodable {
    let toUserId: String
    let audience: [String]
    let sealed: Sealed
}
private nonisolated struct GrantRequest: Encodable {
    let fromKeyId: Data
    let epochId: Data
}

private nonisolated struct TripBody: Encodable {
    let expectedArrival: Date
    let watchers: [String]
    let audience: [String]
    let sealed: Sealed?
}

private nonisolated struct TalkStartBody: Encodable {
    let sessionId: String
    let circleId: String?
    let toUserIds: [String]?
    let audience: [String]
    let sealed: Sealed
}

private nonisolated struct WireFromUser: Decodable {
    let userId: String
    let sealed: Sealed
}
private nonisolated struct WireNearby: Decodable {
    let fromUserId: String
    let sealed: Sealed
}
private nonisolated struct KeyRequest: Decodable {
    let requesterUserId: String
    let requesterKeyId: Data
    let epochId: Data
}
private nonisolated struct KeysChanged: Decodable { let userId: String }

private nonisolated struct WirePing: Decodable {
    let id: String
    let fromUserId: String
    let timestamp: Date
    let sealed: Sealed
}

private nonisolated struct WireETA: Decodable {
    let id: String
    let userId: String
    let updatedAt: Date
    let sealed: Sealed
}

private nonisolated struct WireSafetyAlert: Decodable {
    let id: String
    let kind: SafetyAlert.Kind
    let userId: String
    let refId: String?
    let timestamp: Date
    let sealed: Sealed?
}

private nonisolated struct WireTrip: Decodable {
    let id: String
    let userId: String
    let expectedArrival: Date
    let watchers: [String]
    let status: Trip.Status
    let startedAt: Date
    /// Absent when no watcher had published keys when the trip started (docs/API.md).
    let sealed: Sealed?
}

private nonisolated struct WireTalkStart: Decodable {
    let sessionId: String
    let fromUserId: String
    let circleId: String?
    let toUserIds: [String]?
    let sealed: Sealed
}

private nonisolated struct WireTalkAudio: Codable {
    let sessionId: String
    let seq: Int
    let nonce: Data
    let ciphertext: Data
}

private nonisolated struct BufferedTalk: Decodable {
    let start: WireTalkStart?
    let frames: [WireTalkAudio]
}

private nonisolated struct WireUserDevice: Decodable {
    let id: String
    let name: String
    let model: String
    let lastSeen: Date?
    let sealedLocation: Sealed?
}

private nonisolated struct LinkKey: Codable {
    let key: Data
    let code: String
    let expiresAt: Date
}

// MARK: - WebSocket

/// One WebSocket with automatic reconnect (exponential backoff) and keepalive pings.
/// Delivers raw messages; LiveBackend opens them.
final class RealtimeSocket {
    enum Message {
        case connectionChanged(Bool)
        case event(type: String, data: Data)
    }

    private let url: URL
    private let session: URLSession
    private let headers: () async throws -> [String: String]
    private var task: URLSessionWebSocketTask?
    private var runner: Task<Void, Never>?
    private var continuation: AsyncStream<Message>.Continuation?
    private(set) var isConnected = false

    init(url: URL, session: URLSession, headers: @escaping () async throws -> [String: String]) {
        self.url = url
        self.session = session
        self.headers = headers
    }

    func open() -> AsyncStream<Message> {
        let (stream, continuation) = AsyncStream.makeStream(of: Message.self)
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
            let text = String(data: payload, encoding: .utf8)
        else { return }
        task.send(.string(text)) { _ in }
    }

    private func run() async {
        var backoff: Double = 1
        while !Task.isCancelled {
            do {
                guard url.scheme == "wss" else { throw URLError(.secureConnectionFailed) }
                var request = URLRequest(url: url)
                for (name, value) in try await headers() { request.setValue(value, forHTTPHeaderField: name) }
                let task = session.webSocketTask(with: request)
                task.maximumMessageSize = 4 * 1024 * 1024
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
                    if !isConnected {
                        setConnected(true)
                        backoff = 1
                    }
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

    private static func decode(_ text: String) -> Message? {
        let data = Data(text.utf8)
        guard let type = try? JSON.decoder.decode(Envelope.self, from: data).type else { return nil }
        return .event(type: type, data: data)
    }
}
