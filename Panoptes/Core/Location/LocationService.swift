import CoreLocation
import Observation
import UIKit

/// Owns location authorization and the live update stream.
/// Uses `CLLocationUpdate.liveUpdates` with When In Use access, and CLLocationManager updates with
/// Always access. Nothing shows in the status bar pill or Dynamic Island while Panoptes is closed,
/// unless something like a bus ride or SOS needs updates with only When In Use (see `Mode`).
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
    /// - `live`: When In Use access. `CLLocationUpdate.liveUpdates`, which stop when Panoptes leaves
    ///   the screen. While `keepsUpdatesRunning` (a bus ride, SOS...) a background activity session
    ///   keeps them running; iOS shows the blue location pill while it does, so it's held only then.
    /// - `standard`: Always access. CLLocationManager updates with background updates allowed and
    ///   the indicator off. Best accuracy while Panoptes is open, `keepsUpdatesRunning` or driving;
    ///   otherwise "balanced": about 100 m accuracy in 50 m steps (Wi-Fi and cell, little GPS),
    ///   stopped after two minutes without movement (one on low power). Significant-change
    ///   monitoring (about 500 m) and leaving or reaching a place start them again.
    private enum Mode { case off, live, standard }

    /// Set while something needs every fix (a bus ride or get-off reminder, SOS, a shared ETA or
    /// trip; see AppModel): full-accuracy updates keep running, also while Panoptes is closed.
    @ObservationIgnored var keepsUpdatesRunning = false {
        didSet {
            guard keepsUpdatesRunning != oldValue else { return }
            applyProfile()
        }
    }

    /// Set while CoreMotion says driving: full accuracy with Always access (friends follow the car,
    /// and the parked spot needs a precise last fix). With When In Use it holds no background
    /// session, so the pill doesn't show for every drive.
    @ObservationIgnored var isDriving = false {
        didSet {
            guard isDriving != oldValue else { return }
            applyProfile()
        }
    }

    /// Whether Panoptes is on screen. Set from the scene phase; updates relax while it's closed.
    @ObservationIgnored var appIsActive = true {
        didSet {
            guard appIsActive != oldValue else { return }
            // A liveUpdates stream that ended while closed starts again on opening.
            if appIsActive, wantsUpdates, mode == .off {
                start()
                return
            }
            applyProfile()
        }
    }

    @ObservationIgnored private var mode: Mode = .off
    /// Standard updates are stopped because the phone sat still (significant-change monitoring stays on).
    @ObservationIgnored private var isPaused = false
    @ObservationIgnored private var generation = 0
    /// Full accuracy until then, for a fresh fix requested while closed.
    @ObservationIgnored private var boostUntil = Date.distantPast
    /// Where the phone last moved from, and when; the stillness check compares fixes with it.
    @ObservationIgnored private var movementAnchor: CLLocation?
    @ObservationIgnored private var lastMovement = Date.now
    @ObservationIgnored private var stillnessTask: Task<Void, Never>?

    /// Full accuracy: open, riding, driving, or answering a fresh-location request.
    private var wantsFullAccuracy: Bool { appIsActive || keepsUpdatesRunning || isDriving || boostUntil > .now }

    /// Low Power Mode, or 20% or less and not charging.
    private static var isLowOnPower: Bool {
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return true }
        let device = UIDevice.current
        return device.isBatteryMonitoringEnabled && device.batteryState == .unplugged
            && device.batteryLevel >= 0 && device.batteryLevel <= 0.2
    }

    /// How long without movement before closed-app updates stop.
    private static var stillnessTimeout: TimeInterval { isLowOnPower ? 60 : 120 }

    func start() {
        appIsActive = UIApplication.shared.applicationState != .background
        wantsUpdates = true
        guard canTrack else { return }
        let wanted: Mode = hasAlways ? .standard : .live
        guard wanted != mode else { return }
        stopUpdates()
        mode = wanted
        isRunning = true
        generation += 1
        lastMovement = .now
        serviceSession = CLServiceSession(authorization: .whenInUse)

        switch wanted {
        case .standard:
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = false
            // Our own stillness check stops updates; iOS's automatic pause is slow to kick in.
            manager.pausesLocationUpdatesAutomatically = false
            manager.activityType = .other
            applyProfile()
            manager.startUpdatingLocation()
            manager.startMonitoringSignificantLocationChanges()
        case .live:
            applyProfile()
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
        stillnessTask?.cancel()
        stillnessTask = nil
        manager.stopUpdatingLocation()
        backgroundSession?.invalidate()
        backgroundSession = nil
        serviceSession?.invalidate()
        serviceSession = nil
        mode = .off
        isPaused = false
        isRunning = false
    }

    /// Matches accuracy, the background session and the stillness check to the current state.
    private func applyProfile() {
        switch mode {
        case .standard:
            if wantsFullAccuracy {
                manager.desiredAccuracy = kCLLocationAccuracyBest
                manager.distanceFilter = kCLDistanceFilterNone
                resume()
            } else {
                manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
                manager.distanceFilter = 50
                scheduleStillnessCheck()
            }
        case .live:
            // The session (and its pill) only while a ride needs updates with Panoptes closed.
            // It has to start while Panoptes is open, which is when a get-off reminder is set.
            if keepsUpdatesRunning {
                if backgroundSession == nil { backgroundSession = CLBackgroundActivitySession() }
            } else {
                backgroundSession?.invalidate()
                backgroundSession = nil
            }
        case .off:
            break
        }
    }

    /// Something outside location updates says the phone is moving (leaving or reaching a place):
    /// start closed-app updates again.
    func noteMovement() {
        lastMovement = .now
        movementAnchor = nil
        guard mode == .standard, isPaused else { return }
        resume()
    }

    private func resume() {
        guard mode == .standard else { return }
        if isPaused {
            isPaused = false
            isStationary = false
            manager.startUpdatingLocation()
        }
        scheduleStillnessCheck()
    }

    /// Movement means leaving the last anchor by more than either fix's uncertainty (at least
    /// 50 m), or a measured speed above walking pace.
    private func noteFix(_ fix: CLLocation) {
        guard fix.horizontalAccuracy >= 0 else { return }
        guard let anchor = movementAnchor else {
            movementAnchor = fix
            return
        }
        if fix.distance(from: anchor) > max(50, fix.horizontalAccuracy, anchor.horizontalAccuracy) || fix.speed > 1.5 {
            movementAnchor = fix
            lastMovement = fix.timestamp
        }
    }

    private func scheduleStillnessCheck() {
        stillnessTask?.cancel()
        stillnessTask = nil
        guard mode == .standard, !isPaused, !wantsFullAccuracy else { return }
        let wait = max(1, lastMovement.addingTimeInterval(Self.stillnessTimeout).timeIntervalSinceNow)
        stillnessTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.checkStillness()
        }
    }

    private func checkStillness() {
        guard mode == .standard, !isPaused, !wantsFullAccuracy else { return }
        guard Date.now.timeIntervalSince(lastMovement) >= Self.stillnessTimeout else {
            scheduleStillnessCheck()
            return
        }
        isPaused = true
        isStationary = true
        manager.stopUpdatingLocation()
    }

    private func deliver(_ fix: CLLocation) {
        if let last = location, fix.timestamp <= last.timestamp { return }
        location = fix
        onUpdate?(fix)
    }

    /// A single fresh fix (no older than 10 s), used for "find my device" style requests, which can
    /// arrive while Panoptes is closed. Gives up after `timeout` and returns the last known fix.
    func requestFreshLocation(timeout: Duration = .seconds(15)) async -> CLLocation? {
        let requestedAt = Date.now
        if mode == .standard {
            // Full accuracy until a fix arrives (restarting stopped updates), then back to the usual
            // profile. liveUpdates wouldn't deliver here while closed, since no background activity
            // session is held.
            boostUntil = .now.addingTimeInterval(timeout / .seconds(1))
            applyProfile()
            defer {
                boostUntil = .distantPast
                applyProfile()
            }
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
        // Standard updates, and significant-change wakeups while they're stopped.
        MainActor.assumeIsolated {
            guard mode == .standard else { return }
            let movedBefore = lastMovement
            for fix in locations {
                noteFix(fix)
                deliver(fix)
            }
            // A wakeup restarts updates only if the phone really moved.
            if isPaused, lastMovement > movedBefore { resume() }
        }
    }
}
