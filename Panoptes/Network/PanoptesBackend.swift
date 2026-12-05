import Foundation

/// Everything the app needs from the Panoptes server. `LiveBackend` talks to the real
/// server; `DemoBackend` simulates one for the simulator and previews.
protocol PanoptesBackend: AnyObject {
    /// End-to-end encryption for everything with content. The server only relays ciphertext.
    var crypto: E2EE { get }

    func circles() async throws -> [SharingCircle]
    func createCircle(name: String) async throws -> SharingCircle
    func renameCircle(id: String, name: String) async throws -> SharingCircle
    func leaveCircle(id: String) async throws
    func createInvite(circleID: String) async throws -> Invite
    func acceptInvite(code: String) async throws -> SharingCircle
    func removeMember(circleID: String, userID: String) async throws
    func setSharing(circleID: String, enabled: Bool) async throws
    func locations(circleID: String) async throws -> [MemberLocation]
    func sendPlaceEvent(_ event: PlaceEventReport) async throws

    /// Sends this device's location: over the WebSocket when connected, otherwise HTTP.
    func report(_ location: LocationReport, preferHTTP: Bool) async throws

    /// Opens the realtime connection; events arrive on the returned stream until `disconnect()`.
    func connect() -> AsyncStream<ServerEvent>
    func disconnect()

    // MARK: Devices
    func registerDevice(id: String, _ registration: DeviceRegistration) async throws
    func devices() async throws -> [UserDevice]
    /// Asks one of the caller's other devices to report its location and play a sound.
    func findDevice(id: String) async throws

    // MARK: Communication (relayed, never stored)
    func sendPing(_ ping: PingRequest) async throws
    func sendRequest(_ kind: UserRequest.Kind, to userID: String) async throws
    func shareETA(_ eta: ETAShareRequest) async throws -> ETAShare
    func updateETA(id: String, expectedArrival: Date) async throws
    func endETA(id: String) async throws

    // MARK: Safety
    func updateSafety(_ preferences: SafetyPreferences) async throws
    func startSOS(_ request: SOSRequest) async throws -> String
    func endSOS(id: String) async throws
    func startCheckIn(_ request: CheckInRequest) async throws -> CheckIn
    func confirmCheckIn(id: String) async throws
    func startTrip(_ request: TripRequest) async throws -> Trip
    func updateTrip(id: String, expectedArrival: Date) async throws
    func sendTripEvent(id: String, _ event: TripEventReport) async throws
    func sendAlert(_ alert: AlertReport) async throws
    func accessLog() async throws -> [AccessLogEntry]

    // MARK: Sharing links
    func createTemporaryShare(expiresAt: Date) async throws -> TemporaryShare
    func temporaryShares() async throws -> [TemporaryShare]
    func revokeTemporaryShare(id: String) async throws

    // MARK: Realtime extras
    func sendNearbyToken(_ token: Data, to userID: String) async throws
    /// Push to talk frames go over the WebSocket only (they're useless late).
    func sendTalk(start: TalkStart)
    func sendTalk(audio: TalkAudio)
    func sendTalk(end: TalkEnd)
    /// Buffered audio of a talk session, for a device woken by a Push to Talk push.
    func talkAudio(sessionID: String) async throws -> [TalkAudio]
}

nonisolated enum BackendError: LocalizedError {
    case http(status: Int, message: String?)
    case notConfigured

    var errorDescription: String? {
        switch self {
        case .http(let status, let message): message ?? "The server returned an error (\(status))."
        case .notConfigured: "The Panoptes server isn't configured."
        }
    }
}
