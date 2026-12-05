import CoreLocation
import Observation
import UIKit

/// Owns location authorization and the live update stream.
/// Uses `CLLocationUpdate.liveUpdates`, which pauses itself while the device is still
/// (adaptive tracking), with When In Use access, and CLLocationManager updates with Always
/// access, so no location indicator shows while Panoptes is closed (see `Mode`).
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
                // Switches between the two ways of tracking when access changes (e.g. in Settings).
                if canTrack { start() } else { stopUpdates() }
            }
        }
    }

    private func resumeAuthorizationWaiter() {
        authorizationContinuation?.resume()
        authorizationContinuation = nil
    }

    // MARK: Updates

    /// How updates are coming in.
    /// - `live`: When In Use access. `CLLocationUpdate.liveUpdates` plus a background activity
    ///   session, without which updates stop seconds after Panoptes leaves the screen. iOS shows
    ///   the blue location pill while that session runs in the background, and that can't be avoided.
    /// - `standard`: Always access. CLLocationManager updates with background updates allowed and
    ///   the indicator off, so nothing shows while Panoptes is closed. (liveUpdates without the
    ///   session stop in the background even with Always.) Updates pause when the phone sits still;
    ///   significant-change monitoring, or opening the app, starts them again.
    private enum Mode { case off, live, standard }

    /// Set while a bus ride or get-off reminder is active: standard updates don't pause
    /// automatically then, since a pause only ends at a significant-change wakeup (~500 m later).
    @ObservationIgnored var keepsUpdatesRunning = false {
        didSet {
            guard keepsUpdatesRunning != oldValue else { return }
            manager.pausesLocationUpdatesAutomatically = !keepsUpdatesRunning
            if keepsUpdatesRunning { resumeIfPaused() }
        }
    }

    @ObservationIgnored private var mode: Mode = .off
    @ObservationIgnored private var isPaused = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var activeObserver: NSObjectProtocol?

    func start() {
        wantsUpdates = true
        guard canTrack else { return }
        let wanted: Mode = hasAlways ? .standard : .live
        guard wanted != mode else { return }
        stopUpdates()
        mode = wanted
        isRunning = true
        generation += 1
        serviceSession = CLServiceSession(authorization: .whenInUse)

        switch wanted {
        case .standard:
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = false
            manager.pausesLocationUpdatesAutomatically = !keepsUpdatesRunning
            manager.activityType = .other
            manager.desiredAccuracy = kCLLocationAccuracyBest
            manager.distanceFilter = kCLDistanceFilterNone
            manager.startUpdatingLocation()
            manager.startMonitoringSignificantLocationChanges()
            if activeObserver == nil {
                activeObserver = NotificationCenter.default.addObserver(
                    forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.resumeIfPaused() }
                }
            }
        case .live:
            backgroundSession = CLBackgroundActivitySession()
            let generation = generation
            updatesTask = Task { [weak self] in
                do {
                    for try await update in CLLocationUpdate.liveUpdates(.default) {
                        guard let self else { return }
                        self.isStationary = update.stationary
                        if let location = update.location { self.deliver(location) }
                    }
                } catch {
                    // Stream ended (e.g. authorization revoked); allow a restart later.
                }
                guard let self, self.generation == generation else { return }
                self.updatesTask = nil
                self.mode = .off
                self.isRunning = false
            }
        case .off:
            break
        }
    }

    func stop() {
        wantsUpdates = false
        stopUpdates()
        manager.stopMonitoringSignificantLocationChanges()
    }

    private func stopUpdates() {
        updatesTask?.cancel()
        updatesTask = nil
        manager.stopUpdatingLocation()
        backgroundSession?.invalidate()
        backgroundSession = nil
        serviceSession?.invalidate()
        serviceSession = nil
        mode = .off
        isPaused = false
        isRunning = false
    }

    private func deliver(_ fix: CLLocation) {
        if let last = location, fix.timestamp <= last.timestamp { return }
        location = fix
        onUpdate?(fix)
    }

    private func resumeIfPaused() {
        guard mode == .standard, isPaused else { return }
        isPaused = false
        isStationary = false
        manager.startUpdatingLocation()
    }

    /// A single fresh fix (no older than 10 s), used for "find my device" style requests, which can
    /// arrive while Panoptes is closed. Gives up after `timeout` and returns the last known fix.
    func requestFreshLocation(timeout: Duration = .seconds(15)) async -> CLLocation? {
        let requestedAt = Date.now
        if mode == .standard {
            // Updates are already running (or paused): wait for the next one. liveUpdates wouldn't
            // deliver here while closed, since no background activity session is held.
            resumeIfPaused()
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while clock.now < deadline {
                if let location, location.timestamp.timeIntervalSince(requestedAt) > -10 { return location }
                try? await Task.sleep(for: .milliseconds(250))
            }
            return location
        }
        let fresh = await withTaskGroup(of: CLLocation?.self) { group in
            group.addTask {
                do {
                    for try await update in CLLocationUpdate.liveUpdates(.default) {
                        if let fix = update.location, fix.timestamp.timeIntervalSinceNow > -10 { return fix }
                    }
                } catch {}
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return fresh ?? location
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Standard updates, and significant-change wakeups (which also restart paused updates).
        MainActor.assumeIsolated {
            guard mode == .standard else { return }
            resumeIfPaused()
            isStationary = false
            for fix in locations { deliver(fix) }
        }
    }

    nonisolated func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            isPaused = true
            isStationary = true
        }
    }
}
