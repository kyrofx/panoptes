import CoreLocation
import Foundation

/// Simulated server with a few people moving around Blacksburg. Used in demo mode
/// (debug builds only) so the app can be exercised before Aegis and the server exist.
///
/// Every simulated person has real device keys, and their locations, pings and ETAs go through
/// the same end-to-end encryption as LiveBackend: sealed by the person's engine, opened by ours.
final class DemoBackend: PanoptesBackend {
    let crypto = E2EE(persist: false)
    private let keyServer = DemoKeyServer()
    private var peers: [String: E2EE] = [:]
    /// Engines hold their transport weakly; the demo keeps them alive here.
    private var transports: [DemoKeyTransport] = []
    private var cryptoReady: Task<Void, Never>?
    private let meID: String
    private var storedCircles: [SharingCircle]
    private var people: [DemoPerson]
    private var ticker: Task<Void, Never>?
    private var continuation: AsyncStream<ServerEvent>.Continuation?
    private var shares: [TemporaryShare] = []

    init(me: AegisUser) {
        meID = me.sub
        let meMember = Member(id: me.sub, name: me.displayName, avatarURL: nil, role: .owner, isSharing: true)
        people = DemoPerson.sample
        let byID = Dictionary(uniqueKeysWithValues: people.map { ($0.member.id, $0.member) })
        storedCircles = [
            SharingCircle(
                id: "roommates", name: "Roommates", ownerId: me.sub,
                members: [meMember, byID["alex"]!, byID["sam"]!], isSharing: true),
            SharingCircle(
                id: "family", name: "Family", ownerId: "mom",
                members: [byID["mom"]!, meMember], isSharing: true),
        ]
        cryptoReady = Task { [weak self] in await self?.setUpCrypto() }
    }

    // MARK: Encryption

    private func setUpCrypto() async {
        do {
            let mine = DemoKeyTransport(server: keyServer, engine: crypto)
            transports.append(mine)
            crypto.transport = mine
            try crypto.activate(userId: meID)
            try await crypto.publishIdentityIfNeeded()
            for person in people {
                let peer = E2EE(persist: false)
                let transport = DemoKeyTransport(server: keyServer, engine: peer)
                transports.append(transport)
                peer.transport = transport
                try peer.activate(userId: person.member.id)
                try await peer.publishIdentityIfNeeded()
                peers[person.member.id] = peer
            }
        } catch {
            assertionFailure("Demo encryption setup failed: \(error)")
        }
    }

    /// Sends `value` from a simulated person to us through the encryption layer.
    private func relay<T: Codable & Sendable>(_ value: T, _ kind: SealedKind, from userId: String) async -> T? {
        await cryptoReady?.value
        guard let peer = peers[userId] else { return nil }
        do {
            let message = try await peer.seal(value, kind: kind, to: [meID])
            let opened = try await crypto.open(message.sealed, as: T.self, kind: kind)
            return opened.fromUserId == userId ? opened.value : nil
        } catch {
            assertionFailure("Demo encryption round trip failed: \(error)")
            return nil
        }
    }

    private func sealedLocation(of person: DemoPerson) async -> MemberLocation? {
        let location = person.memberLocation
        guard let opened = await relay(location.location, .location, from: person.member.id) else { return nil }
        return MemberLocation(userId: location.userId, location: opened)
    }

    func circles() async throws -> [SharingCircle] {
        try await Task.sleep(for: .milliseconds(250))
        return storedCircles
    }

    func createCircle(name: String) async throws -> SharingCircle {
        let me = Member(id: meID, name: "You", avatarURL: nil, role: .owner, isSharing: true)
        let circle = SharingCircle(id: UUID().uuidString, name: name, ownerId: meID, members: [me], isSharing: true)
        storedCircles.append(circle)
        return circle
    }

    func renameCircle(id: String, name: String) async throws -> SharingCircle {
        guard let index = storedCircles.firstIndex(where: { $0.id == id }) else {
            throw BackendError.http(status: 404, message: "Circle not found.")
        }
        storedCircles[index].name = name
        return storedCircles[index]
    }

    func leaveCircle(id: String) async throws {
        storedCircles.removeAll { $0.id == id }
    }

    func createInvite(circleID: String) async throws -> Invite {
        let code = String((0..<6).map { _ in "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".randomElement()! })
        return Invite(
            code: code, url: URL(string: "dog.kyro.panoptes://join/\(code)")!,
            circleId: circleID, expiresAt: .now.addingTimeInterval(7 * 86400))
    }

    func acceptInvite(code: String) async throws -> SharingCircle {
        guard code.count == 6 else { throw BackendError.http(status: 404, message: "That invite code isn't valid.") }
        let me = Member(id: meID, name: "You", avatarURL: nil, role: .member, isSharing: true)
        let jordan = people.first { $0.member.id == "jordan" }!.member
        let circle = SharingCircle(id: "study-\(code)", name: "Study Group", ownerId: jordan.id, members: [jordan, me], isSharing: true)
        storedCircles.append(circle)
        return circle
    }

    func removeMember(circleID: String, userID: String) async throws {
        guard let index = storedCircles.firstIndex(where: { $0.id == circleID }) else { return }
        storedCircles[index].members.removeAll { $0.id == userID }
    }

    func setSharing(circleID: String, enabled: Bool) async throws {
        guard let index = storedCircles.firstIndex(where: { $0.id == circleID }) else { return }
        storedCircles[index].isSharing = enabled
    }

    func locations(circleID: String) async throws -> [MemberLocation] {
        let ids = Set(storedCircles.first { $0.id == circleID }?.members.map(\.id) ?? [])
        var result: [MemberLocation] = []
        for person in people where ids.contains(person.member.id) {
            if let location = await sealedLocation(of: person) { result.append(location) }
        }
        return result
    }

    func sendPlaceEvent(_ event: PlaceEventReport) async throws {}

    /// Seals our location for everyone we share with and has one of them open it, so the
    /// sending half of the encryption runs in demo mode too.
    func report(_ location: LocationReport, preferHTTP: Bool) async throws {
        await cryptoReady?.value
        let audience = Set(storedCircles.filter(\.isSharing).flatMap { $0.members.map(\.id) })
        guard let message = try? await crypto.seal(location, kind: .location, to: audience),
            let reader = audience.subtracting([meID]).sorted().first.flatMap({ peers[$0] })
        else { return }
        _ = try await reader.open(message.sealed, as: LocationReport.self, kind: .location)
    }

    func connect() -> AsyncStream<ServerEvent> {
        disconnect()
        let (stream, continuation) = AsyncStream.makeStream(of: ServerEvent.self)
        self.continuation = continuation
        continuation.yield(.connectionChanged(true))
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                for index in self.people.indices {
                    self.people[index].step()
                    if let location = await self.sealedLocation(of: self.people[index]) {
                        continuation.yield(.location(location))
                    }
                }
            }
        }
        return stream
    }

    func disconnect() {
        ticker?.cancel()
        ticker = nil
        continuation?.finish()
        continuation = nil
    }

    /// Delivers a server event after a short delay, as if another person's app answered.
    private func later(_ seconds: Double, _ event: @escaping () async -> ServerEvent?) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, let value = await event() else { return }
            self.continuation?.yield(value)
        }
    }

    private func person(_ id: String) -> DemoPerson? { people.first { $0.member.id == id } }

    // MARK: Devices

    func registerDevice(id: String, _ registration: DeviceRegistration) async throws {}

    func devices() async throws -> [UserDevice] {
        try await Task.sleep(for: .milliseconds(250))
        let ipad = LocationReport(
            latitude: 37.2199, longitude: -80.4181, altitude: nil, horizontalAccuracy: 30,
            verticalAccuracy: nil, speed: nil, course: nil, floor: nil,
            timestamp: .now.addingTimeInterval(-3 * 3600), batteryLevel: 0.64,
            batteryState: .unplugged, activity: .stationary, deviceId: "demo-ipad", deviceName: "iPad")
        return [UserDevice(id: "demo-ipad", name: "iPad", model: "iPad Air", lastSeen: ipad.timestamp, location: ipad)]
    }

    func findDevice(id: String) async throws {}

    // MARK: Communication

    func sendPing(_ ping: PingRequest) async throws {
        guard ping.to.userId == "alex" || ping.to.circleId == "roommates" else { return }
        later(4) { [weak self] in
            let content = PingContent(latitude: 37.2296, longitude: -80.4152, label: "Squires", message: "On my way")
            guard let ping = await self?.relay(content, .ping, from: "alex") else { return nil }
            return .ping(
                Ping(
                    id: UUID().uuidString, fromUserId: "alex", latitude: ping.latitude, longitude: ping.longitude,
                    label: ping.label, message: ping.message, timestamp: .now))
        }
    }

    func sendRequest(_ kind: UserRequest.Kind, to userID: String) async throws {
        switch kind {
        case .location:
            later(1.5) { [weak self] in
                guard let self, let person = self.person(userID) else { return nil }
                return await self.sealedLocation(of: person).map(ServerEvent.location)
            }
        case .eta:
            later(2.5) { [weak self] in
                let content = DestinationContent(
                    destinationName: "Home", latitude: 37.2199, longitude: -80.4181,
                    expectedArrival: .now.addingTimeInterval(14 * 60), mode: .walking)
                guard let eta = await self?.relay(content, .eta, from: userID) else { return nil }
                return .etaShare(
                    ETAShare(
                        id: UUID().uuidString, userId: userID, destinationName: eta.destinationName,
                        latitude: eta.latitude, longitude: eta.longitude,
                        expectedArrival: eta.expectedArrival, mode: eta.mode, updatedAt: .now))
            }
        }
    }

    func shareETA(_ eta: ETAShareRequest) async throws -> ETAShare {
        ETAShare(
            id: UUID().uuidString, userId: meID, destinationName: eta.destinationName, latitude: eta.latitude,
            longitude: eta.longitude, expectedArrival: eta.expectedArrival, mode: eta.mode, updatedAt: .now)
    }

    func updateETA(id: String, expectedArrival: Date) async throws {}
    func endETA(id: String) async throws {}

    // MARK: Safety

    func updateSafety(_ preferences: SafetyPreferences) async throws {}

    func startSOS(_ request: SOSRequest) async throws -> String {
        try await Task.sleep(for: .milliseconds(400))
        return UUID().uuidString
    }

    func endSOS(id: String) async throws {}

    func startCheckIn(_ request: CheckInRequest) async throws -> CheckIn {
        CheckIn(id: UUID().uuidString, deadline: request.deadline, contacts: request.contacts, status: .active)
    }

    func confirmCheckIn(id: String) async throws {}

    func startTrip(_ request: TripRequest) async throws -> Trip {
        Trip(
            id: UUID().uuidString, userId: meID, destinationName: request.destinationName, latitude: request.latitude,
            longitude: request.longitude, expectedArrival: request.expectedArrival, mode: request.mode,
            watchers: request.watchers, status: .active, startedAt: .now)
    }

    func updateTrip(id: String, expectedArrival: Date) async throws {}
    func sendTripEvent(id: String, _ event: TripEventReport) async throws {}
    func sendAlert(_ alert: AlertReport) async throws {}

    func accessLog() async throws -> [AccessLogEntry] {
        try await Task.sleep(for: .milliseconds(250))
        return [
            AccessLogEntry(
                id: "a1", viewerId: "alex", viewerName: "Alex Rivera", kind: .viewed, circleId: "roommates",
                timestamp: .now.addingTimeInterval(-6 * 60)),
            AccessLogEntry(
                id: "a2", viewerId: "mom", viewerName: "Mom", kind: .requested, circleId: "family",
                timestamp: .now.addingTimeInterval(-2 * 3600)),
            AccessLogEntry(
                id: "a3", viewerId: "sam", viewerName: "Sam Okafor", kind: .viewed, circleId: "roommates",
                timestamp: .now.addingTimeInterval(-5 * 3600)),
            AccessLogEntry(
                id: "a4", viewerId: nil, viewerName: "Someone with your link", kind: .linkOpened, circleId: nil,
                timestamp: .now.addingTimeInterval(-26 * 3600)),
        ]
    }

    // MARK: Sharing links

    func createTemporaryShare(expiresAt: Date) async throws -> TemporaryShare {
        let code = String((0..<10).map { _ in "abcdefghijkmnpqrstuvwxyz23456789".randomElement()! })
        let share = TemporaryShare(
            id: code, url: URL(string: "https://panoptes.kyro.dog/s/\(code)")!,
            createdAt: .now, expiresAt: expiresAt)
        shares.append(share)
        return share
    }

    func temporaryShares() async throws -> [TemporaryShare] {
        shares.removeAll { $0.expiresAt < .now }
        return shares
    }

    func revokeTemporaryShare(id: String) async throws {
        shares.removeAll { $0.id == id }
    }

    // MARK: Realtime extras

    func sendNearbyToken(_ token: Data, to userID: String) async throws {}

    private var talkTargets: [String: String] = [:]

    func sendTalk(start: TalkStart) {
        talkTargets[start.sessionId] = start.toUserIds?.first ?? (start.circleId == "family" ? "mom" : "alex")
    }

    func sendTalk(audio: TalkAudio) {}

    /// The demo "answers" every transmission: a talk session from the person you spoke to,
    /// with no audio. TalkService speaks a canned reply for audio-less demo sessions.
    func sendTalk(end: TalkEnd) {
        guard let from = talkTargets.removeValue(forKey: end.sessionId) else { return }
        let reply = UUID().uuidString
        later(1.2) { .talkStart(TalkStart(sessionId: reply, fromUserId: from, sampleRate: 16000)) }
        later(3.2) { .talkEnd(TalkEnd(sessionId: reply)) }
    }

    func talkAudio(sessionID: String) async throws -> [TalkAudio] { [] }
}

private struct DemoPerson {
    var member: Member
    var route: [CLLocationCoordinate2D]
    var progress: Double
    var speed: Double  // route segments per tick
    var battery: Double
    var activity: MotionActivity
    var charging = false
    /// Reported error in meters, and how old each report is, so the demo shows every map state:
    /// precise, estimated (Wi-Fi), approximate and last known.
    var accuracy: Double = 5
    var age: TimeInterval = 0

    mutating func step() {
        guard speed > 0 else { return }
        progress = (progress + speed).truncatingRemainder(dividingBy: Double(route.count))
        battery = max(0.05, battery - 0.0005)
    }

    var coordinate: CLLocationCoordinate2D {
        guard route.count > 1 else { return route[0] }
        let i = Int(progress) % route.count
        let j = (i + 1) % route.count
        let t = progress - Double(Int(progress))
        return .init(
            latitude: route[i].latitude + (route[j].latitude - route[i].latitude) * t,
            longitude: route[i].longitude + (route[j].longitude - route[i].longitude) * t)
    }

    var course: Double? {
        guard speed > 0, route.count > 1 else { return nil }
        let i = Int(progress) % route.count
        let j = (i + 1) % route.count
        let dy = route[j].latitude - route[i].latitude
        let dx = (route[j].longitude - route[i].longitude) * cos(route[i].latitude * .pi / 180)
        return (atan2(dx, dy) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    var memberLocation: MemberLocation {
        MemberLocation(
            userId: member.id,
            location: LocationReport(
                latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 634,
                horizontalAccuracy: accuracy, verticalAccuracy: 4,
                speed: speed > 0 ? speed * 40 : 0, course: course, floor: nil,
                timestamp: .now.addingTimeInterval(-age),
                batteryLevel: battery, batteryState: charging ? .charging : .unplugged,
                activity: activity, deviceId: "demo-\(member.id)", deviceName: "iPhone"
            ))
    }

    static let sample: [DemoPerson] = [
        DemoPerson(
            member: Member(id: "alex", name: "Alex Rivera", avatarURL: nil, role: .member, isSharing: true),
            route: [
                .init(latitude: 37.2284, longitude: -80.4234), .init(latitude: 37.2297, longitude: -80.4206),
                .init(latitude: 37.2310, longitude: -80.4178), .init(latitude: 37.2296, longitude: -80.4152),
                .init(latitude: 37.2272, longitude: -80.4190),
            ],
            progress: 0, speed: 0.04, battery: 0.82, activity: .walking
        ),
        DemoPerson(
            member: Member(id: "sam", name: "Sam Okafor", avatarURL: nil, role: .member, isSharing: true),
            route: [
                .init(latitude: 37.2299, longitude: -80.4130), .init(latitude: 37.2335, longitude: -80.4087),
                .init(latitude: 37.2390, longitude: -80.4120), .init(latitude: 37.2353, longitude: -80.4195),
                .init(latitude: 37.2299, longitude: -80.4130),
            ],
            progress: 1.3, speed: 0.12, battery: 0.41, activity: .automotive, accuracy: 48
        ),
        DemoPerson(
            member: Member(id: "jordan", name: "Jordan Lee", avatarURL: nil, role: .member, isSharing: true),
            route: [.init(latitude: 37.2199, longitude: -80.4181)],
            progress: 0, speed: 0, battery: 0.97, activity: .stationary, charging: true, accuracy: 25, age: 2400
        ),
        DemoPerson(
            member: Member(id: "mom", name: "Mom", avatarURL: nil, role: .owner, isSharing: true),
            route: [.init(latitude: 37.2509, longitude: -79.9323)],
            progress: 0, speed: 0, battery: 0.18, activity: .stationary, accuracy: 1400, age: 540
        ),
    ]
}

// MARK: - In-memory key server

/// The demo's stand-in for the server's key directory and grant mailbox.
private final class DemoKeyServer {
    var bundles: [String: [DeviceKeyBundle]] = [:]
    var grants: [GrantSet] = []
}

private final class DemoKeyTransport: KeyTransport {
    private let server: DemoKeyServer
    private weak var engine: E2EE?

    init(server: DemoKeyServer, engine: E2EE) {
        self.server = server
        self.engine = engine
    }

    func publish(bundle: DeviceKeyBundle) async throws {
        server.bundles[bundle.userId, default: []].removeAll { $0.keyId == bundle.keyId }
        server.bundles[bundle.userId, default: []].append(bundle)
    }

    func fetchBundles(userIds: [String]) async throws -> [DeviceKeyBundle] {
        userIds.flatMap { server.bundles[$0] ?? [] }
    }

    func publish(grants: GrantSet) async throws {
        server.grants.append(grants)
    }

    func pendingGrants() async throws -> [GrantSet] {
        guard let keyId = engine?.identity?.keyId else { return [] }
        return server.grants.filter { $0.audience.contains(keyId) }
    }

    func requestGrant(fromKeyId: Data, epochId: Data) async throws {}
}
