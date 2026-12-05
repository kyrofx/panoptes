import CoreLocation
import Observation

/// Owns location authorization and the live update stream.
/// Uses `CLLocationUpdate.liveUpdates`, which pauses itself while the device is still
/// (adaptive tracking), plus a background activity session to keep running when closed.
@Observable
final class LocationService: NSObject, CLLocationManagerDelegate {
    private(set) var authorization: CLAuthorizationStatus
    private(set) var isPreciseLocation = true
    private(set) var location: CLLocation?
    private(set) var isStationary = false
    private(set) var isRunning = false

    /// Called for every new fix, on the main actor.
    @ObservationIgnored var onUpdate: ((CLLocation) -> Void)?

    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private var updatesTask: Task<Void, Never>?
    @ObservationIgnored private var serviceSession: CLServiceSession?
    @ObservationIgnored private var backgroundSession: CLBackgroundActivitySession?
    @ObservationIgnored private var authorizationContinuation: CheckedContinuation<Void, Never>?
    /// Set by `start()`; lets updates begin as soon as access is granted later (e.g. in Settings).
    @ObservationIgnored private var wantsUpdates = false

    override init() {
        authorization = manager.authorizationStatus
        super.init()
        manager.delegate = self
        isPreciseLocation = manager.accuracyAuthorization == .fullAccuracy
        location = manager.location
    }

    var canTrack: Bool { authorization == .authorizedAlways || authorization == .authorizedWhenInUse }
    var hasAlways: Bool { authorization == .authorizedAlways }

    // MARK: Authorization

    /// Asks for When In Use, then immediately offers the upgrade to Always.
    func requestAuthorization() async {
        if authorization == .notDetermined {
            await withCheckedContinuation { continuation in
                authorizationContinuation = continuation
                manager.requestWhenInUseAuthorization()
            }
        }
        if authorization == .authorizedWhenInUse {
            await withCheckedContinuation { continuation in
                authorizationContinuation = continuation
                manager.requestAlwaysAuthorization()
                // The Always prompt may not appear (already asked once); don't wait forever.
                Task {
                    try? await Task.sleep(for: .seconds(8))
                    self.resumeAuthorizationWaiter()
                }
            }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let precise = manager.accuracyAuthorization == .fullAccuracy
        MainActor.assumeIsolated {
            authorization = status
            isPreciseLocation = precise
            if status != .notDetermined { resumeAuthorizationWaiter() }
            if wantsUpdates {
                if canTrack, updatesTask == nil { start() }
                if hasAlways { self.manager.startMonitoringSignificantLocationChanges() }
            }
        }
    }

    private func resumeAuthorizationWaiter() {
        authorizationContinuation?.resume()
        authorizationContinuation = nil
    }

    // MARK: Updates

    func start() {
        wantsUpdates = true
        guard canTrack, updatesTask == nil else { return }
        isRunning = true
        serviceSession = CLServiceSession(authorization: .whenInUse)
        backgroundSession = CLBackgroundActivitySession()
        if hasAlways { manager.startMonitoringSignificantLocationChanges() }

        updatesTask = Task { [weak self] in
            do {
                for try await update in CLLocationUpdate.liveUpdates(.default) {
                    guard let self else { return }
                    self.isStationary = update.stationary
                    if let location = update.location {
                        self.location = location
                        self.onUpdate?(location)
                    }
                }
            } catch {
                // Stream ended (e.g. authorization revoked); allow a restart later.
            }
            self?.updatesTask = nil
            self?.isRunning = false
        }
    }

    func stop() {
        wantsUpdates = false
        updatesTask?.cancel()
        updatesTask = nil
        backgroundSession?.invalidate()
        backgroundSession = nil
        serviceSession?.invalidate()
        serviceSession = nil
        manager.stopMonitoringSignificantLocationChanges()
        isRunning = false
    }

    /// A single fresh fix, used for "find my device" style requests.
    func requestFreshLocation() async -> CLLocation? {
        do {
            for try await update in CLLocationUpdate.liveUpdates(.default) {
                if let location = update.location, location.timestamp.timeIntervalSinceNow > -10 {
                    return location
                }
            }
        } catch {}
        return location
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Significant-change wakeups land here; the live stream handles normal updates.
    }
}
