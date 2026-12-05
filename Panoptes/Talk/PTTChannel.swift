import AVFoundation
import PushToTalk
import UIKit

/// Apple's Push to Talk framework: a system channel for the selected circle, so people
/// can talk from the Lock Screen and receive audio while Panoptes is closed.
/// Optional: it needs the push-to-talk entitlement and a real device. When setup fails,
/// TalkService uses its in-app path only.
nonisolated final class PTTChannel: NSObject, PTChannelManagerDelegate, PTChannelRestorationDelegate, @unchecked Sendable {
    /// Events delivered to TalkService on the main actor.
    enum Event: Sendable {
        case joined, left
        case beginTransmitting, endTransmitting
        case audioActivated, audioDeactivated
        case pushToken(String)
        /// A push woke the app for incoming audio from `fromUserId` in session `sessionId`.
        case incoming(sessionId: String, fromUserId: String)
    }

    private let lock = NSLock()
    private var manager: PTChannelManager?
    private var channelName = "Panoptes"
    private let onEvent: @Sendable (Event) -> Void

    static var channelUUID: UUID {
        if let saved = UserDefaults.standard.string(forKey: "ptt.channel"), let id = UUID(uuidString: saved) { return id }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: "ptt.channel")
        return id
    }

    init(onEvent: @escaping @Sendable (Event) -> Void) {
        self.onEvent = onEvent
    }

    var isReady: Bool { lock.withLock { manager != nil } }

    /// Creates the channel manager. Throws on the simulator or without the entitlement.
    func setUp() async throws {
        let created = try await PTChannelManager.channelManager(delegate: self, restorationDelegate: self)
        lock.withLock { manager = created }
    }

    func join(name: String) {
        lock.withLock { channelName = name }
        manager?.requestJoinChannel(channelUUID: Self.channelUUID, descriptor: PTChannelDescriptor(name: name, image: nil))
    }

    func leave() {
        manager?.leaveChannel(channelUUID: Self.channelUUID)
    }

    func beginTransmitting() {
        manager?.requestBeginTransmitting(channelUUID: Self.channelUUID)
    }

    func stopTransmitting() {
        manager?.stopTransmitting(channelUUID: Self.channelUUID)
    }

    func setActiveSpeaker(_ name: String?) {
        manager?.setActiveRemoteParticipant(
            name.map { PTParticipant(name: $0, image: nil) }, channelUUID: Self.channelUUID, completionHandler: nil)
    }

    // MARK: PTChannelManagerDelegate

    func channelManager(_ channelManager: PTChannelManager, didJoinChannel channelUUID: UUID, reason: PTChannelJoinReason) {
        onEvent(.joined)
    }

    func channelManager(_ channelManager: PTChannelManager, didLeaveChannel channelUUID: UUID, reason: PTChannelLeaveReason) {
        onEvent(.left)
    }

    func channelManager(
        _ channelManager: PTChannelManager, channelUUID: UUID, didBeginTransmittingFrom source: PTChannelTransmitRequestSource
    ) {
        onEvent(.beginTransmitting)
    }

    func channelManager(
        _ channelManager: PTChannelManager, channelUUID: UUID, didEndTransmittingFrom source: PTChannelTransmitRequestSource
    ) {
        onEvent(.endTransmitting)
    }

    func channelManager(_ channelManager: PTChannelManager, receivedEphemeralPushToken pushToken: Data) {
        onEvent(.pushToken(pushToken.map { String(format: "%02x", $0) }.joined()))
    }

    /// The server's PTT push carries `sessionId`, `fromUserId` and `fromName`.
    func incomingPushResult(channelManager: PTChannelManager, channelUUID: UUID, pushPayload: [String: Any]) -> PTPushResult {
        guard let session = pushPayload["sessionId"] as? String, let from = pushPayload["fromUserId"] as? String else {
            return .leaveChannel
        }
        onEvent(.incoming(sessionId: session, fromUserId: from))
        return .activeRemoteParticipant(PTParticipant(name: pushPayload["fromName"] as? String ?? "Panoptes", image: nil))
    }

    func channelManager(_ channelManager: PTChannelManager, didActivate audioSession: AVAudioSession) {
        onEvent(.audioActivated)
    }

    func channelManager(_ channelManager: PTChannelManager, didDeactivate audioSession: AVAudioSession) {
        onEvent(.audioDeactivated)
    }

    // MARK: PTChannelRestorationDelegate

    func channelDescriptor(restoredChannelUUID channelUUID: UUID) -> PTChannelDescriptor {
        PTChannelDescriptor(name: lock.withLock { channelName }, image: nil)
    }
}
