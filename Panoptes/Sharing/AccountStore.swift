import Foundation
import Observation
import UIKit

/// This account's other devices, temporary share links, and who viewed my location.
@Observable
final class AccountStore {
    private(set) var devices: [UserDevice] = []
    private(set) var shares: [TemporaryShare] = []
    private(set) var accessLog: [AccessLogEntry] = []
    private(set) var isLoading = false
    var lastError: String?

    @ObservationIgnored private let backend: PanoptesBackend

    init(backend: PanoptesBackend) {
        self.backend = backend
    }

    /// Registers this iPhone (name, model, push tokens) so the server can wake it.
    func registerThisDevice(apnsToken: String? = nil, pttToken: String? = nil) async {
        let registration = DeviceRegistration(
            name: UIDevice.current.name,
            model: UIDevice.current.model,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
            apnsToken: apnsToken ?? PushRegistrar.apnsToken,
            pttToken: pttToken ?? PushRegistrar.pttToken,
            apnsEnvironment: PushRegistrar.environment
        )
        try? await backend.registerDevice(id: CircleStore.deviceID, registration)
    }

    func loadDevices() async {
        do {
            devices = try await backend.devices().filter { $0.id != CircleStore.deviceID }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Asks another of my devices to play a sound and report a fresh location.
    func find(_ device: UserDevice) async {
        do {
            try await backend.findDevice(id: device.id)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func loadShares() async {
        do {
            shares = try await backend.temporaryShares().filter { $0.expiresAt > .now }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func createShare(lasting duration: TimeInterval) async -> TemporaryShare? {
        do {
            let share = try await backend.createTemporaryShare(expiresAt: .now.addingTimeInterval(duration))
            shares.insert(share, at: 0)
            return share
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func revoke(_ share: TemporaryShare) async {
        do {
            try await backend.revokeTemporaryShare(id: share.id)
            shares.removeAll { $0.id == share.id }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func loadAccessLog() async {
        isLoading = true
        defer { isLoading = false }
        do {
            accessLog = try await backend.accessLog().sorted { $0.timestamp > $1.timestamp }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }
}
