import CoreLocation
import NearbyInteraction
import Observation

/// Precise finding with Ultra Wideband (NearbyInteraction). Discovery tokens are exchanged
/// through the server. Without UWB (or until the peer answers), the UI falls back to the
/// GPS bearing and distance.
@Observable
final class NearbyFinder: NSObject, NISessionDelegate {
    private(set) var peerID: String?
    /// Meters to the peer, from UWB.
    private(set) var distance: Float?
    /// Direction to the peer relative to where the phone points, in radians (UWB only).
    private(set) var horizontalAngle: Float?
    private(set) var status = "Waiting for the other phone…"

    static var isSupported: Bool { NISession.deviceCapabilities.supportsPreciseDistanceMeasurement }

    @ObservationIgnored private let backend: PanoptesBackend
    @ObservationIgnored private let circles: CircleStore
    @ObservationIgnored private var session: NISession?
    @ObservationIgnored private var sentToken = false

    init(backend: PanoptesBackend, circles: CircleStore) {
        self.backend = backend
        self.circles = circles
    }

    /// Starts finding `userID` and sends them my token.
    func start(with userID: String) {
        stop()
        peerID = userID
        guard Self.isSupported else {
            status = "This iPhone can't measure precise distance."
            return
        }
        let session = NISession()
        session.delegate = self
        self.session = session
        status = "Waiting for \(circles.name(of: userID))…"
        sendMyToken()
    }

    func stop() {
        session?.invalidate()
        session = nil
        peerID = nil
        distance = nil
        horizontalAngle = nil
        sentToken = false
    }

    /// A token from someone. Answer only if they can already see my location.
    func received(_ token: NearbyToken) {
        guard Self.isSupported,
            let peerToken = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from: token.token)
        else { return }
        if peerID != token.fromUserId {
            guard circles.isSharing(with: token.fromUserId) else { return }
            start(with: token.fromUserId)
        }
        session?.run(NINearbyPeerConfiguration(peerToken: peerToken))
        status = "Connecting…"
        if !sentToken { sendMyToken() }
    }

    private func sendMyToken() {
        guard let peerID, let token = session?.discoveryToken,
            let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
        else { return }
        sentToken = true
        Task { try? await backend.sendNearbyToken(data, to: peerID) }
    }

    // MARK: NISessionDelegate (delivered on the main queue)

    nonisolated func session(_ session: NISession, didUpdate nearbyObjects: [NINearbyObject]) {
        guard let object = nearbyObjects.first else { return }
        let meters = object.distance
        let angle = object.horizontalAngle ?? object.direction.map { atan2($0.x, -$0.z) }
        MainActor.assumeIsolated {
            distance = meters
            horizontalAngle = angle
            status = "Connected"
        }
    }

    nonisolated func session(_ session: NISession, didRemove nearbyObjects: [NINearbyObject], reason: NINearbyObject.RemovalReason) {
        MainActor.assumeIsolated {
            distance = nil
            horizontalAngle = nil
            status = reason == .timeout ? "Lost the connection. Move closer." : "The other phone stopped sharing."
        }
    }

    nonisolated func sessionWasSuspended(_ session: NISession) {
        MainActor.assumeIsolated { status = "Paused" }
    }

    nonisolated func sessionSuspensionEnded(_ session: NISession) {
        MainActor.assumeIsolated {
            if let peerID { start(with: peerID) }
        }
    }

    nonisolated func session(_ session: NISession, didInvalidateWith error: any Error) {
        MainActor.assumeIsolated {
            status = "Precise finding isn't available right now."
            self.session = nil
        }
    }
}
