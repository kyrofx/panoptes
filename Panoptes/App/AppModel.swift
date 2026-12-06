import CoreLocation
import Observation
import SwiftData
import SwiftUI

/// Owns every service and wires them together: location fixes go to history and to
/// circles; geofence events become notifications and circle events.
@Observable
final class AppModel {
    let auth = AuthService()
    let location = LocationService()
    let device = DeviceMonitor()
    let transit = TransitStore()
    let map = MapCoordinator()
    let weather = WeatherStore()
    let campus = CampusStore()
    let container: ModelContainer
    private(set) var circles: CircleStore?
    private(set) var comms: CommsStore?
    private(set) var safety: SafetyStore?
    private(set) var account: AccountStore?
    private(set) var talk: TalkService?
    private(set) var nearby: NearbyFinder?
    /// End-to-end encryption state for the signed-in session (security codes, key changes).
    private(set) var crypto: E2EE?

    var hasCompletedOnboarding: Bool = UserDefaults.standard.bool(forKey: "onboarding.complete") {
        didSet { UserDefaults.standard.set(hasCompletedOnboarding, forKey: "onboarding.complete") }
    }

    var isHistoryEnabled: Bool = UserDefaults.standard.object(forKey: "history.enabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isHistoryEnabled, forKey: "history.enabled")
            history.isEnabled = isHistoryEnabled
        }
    }

    @ObservationIgnored let history: HistoryRecorder
    @ObservationIgnored private let geofences = GeofenceService()
    @ObservationIgnored private var started = false

    init() {
        container = PanoptesStore.makeContainer()
        history = HistoryRecorder(context: container.mainContext)
        history.isEnabled = isHistoryEnabled
        NotificationService.configure()

        location.onUpdate = { [weak self] fix in self?.handle(fix) }
        geofences.onEvent = { [weak self] event in self?.handle(event) }
        PushRegistrar.onToken = { [weak self] token in
            Task { await self?.account?.registerThisDevice(apnsToken: token) }
        }
        PushRegistrar.onRemoteNotification = { [weak self] info in await self?.handleRemotePush(info) }
        trackLocationNeeds()

        // Start here, not from a view: when iOS relaunches the app in the background for a
        // place event or location update, no view appears, but monitoring must resume.
        if auth.isSignedIn && hasCompletedOnboarding {
            Task { await startSession() }
        }
    }

    // MARK: Session

    /// Starts everything once signed in. Safe to call repeatedly.
    func startSession() async {
        guard let user = auth.user, !started else { return }
        started = true

        let backend: PanoptesBackend = auth.isDemo ? DemoBackend(me: user) : LiveBackend(auth: auth)
        crypto = backend.crypto
        let store = CircleStore(backend: backend, meID: user.sub)
        store.onPlaceEvent = { event, name in
            NotificationService.post(
                title: event.kind == .arrived ? "\(name) arrived" : "\(name) left",
                body: event.kind == .arrived ? "at \(event.placeName)" : event.placeName
            )
        }
        circles = store
        let comms = CommsStore(backend: backend, circles: store, location: location, device: device)
        self.comms = comms
        let safety = SafetyStore(backend: backend, circles: store, location: location)
        self.safety = safety
        let account = AccountStore(backend: backend)
        self.account = account
        let talk = TalkService(backend: backend, circles: store, location: location, isDemo: auth.isDemo)
        talk.onPushTokenChange = { [weak self] in self?.registerDeviceInBackground() }
        self.talk = talk
        nearby = NearbyFinder(backend: backend, circles: store)
        device.onBatteryChange = { [weak self] in
            guard let self else { return }
            self.safety?.batteryChanged(level: self.device.batteryLevel, state: self.device.batteryState)
        }
        store.onOtherEvent = { [weak self] event in self?.route(event) }
        NotificationService.onResponse = { [weak self] response in self?.handle(response) }

        device.start()
        location.start()
        await geofences.start()
        await syncGeofences()
        await store.start()
        safety.syncPreferences()
        await account.registerThisDevice()
        // The Talk channel is joined only while Panoptes is open (no Talk indicator while it's closed).
        if UIApplication.shared.applicationState == .background {
            await talk.leaveSystemChannel()
        } else if let circle = store.selectedCircle {
            await talk.joinSystemChannel(circleName: circle.name)
        }
    }

    func endSession() async {
        NotificationService.onResponse = nil
        await comms?.endETA()
        comms = nil
        safety?.cancelCrashCountdown()
        safety = nil
        account = nil
        talk?.shutDown()
        talk = nil
        nearby?.stop()
        nearby = nil
        device.onBatteryChange = nil
        circles?.stop()
        circles = nil
        location.stop()
        device.stop()
        transit.stopLiveUpdates()
        await geofences.removeAll()
        history.flush()
        crypto = nil
        started = false
    }

    func signOut() async {
        crypto?.reset()
        await endSession()
        await auth.signOut()
        hasCompletedOnboarding = false
    }

    /// In the background only location keeps running (reported over HTTP); the WebSocket
    /// and bus polling pause to save battery and data, and the Talk channel is left.
    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            history.flush()
            circles?.stop()
            transit.stopLiveUpdates()
            location.appIsActive = false
            if let talk { runInBackground("talk.leave") { await talk.leaveSystemChannel() } }
        case .active:
            location.appIsActive = true
            Task { await circles?.start() }
            if map.showsBuses { transit.startLiveUpdates() }
            if let talk, let circle = circles?.selectedCircle {
                Task { await talk.joinSystemChannel(circleName: circle.name) }
            }
        default:
            break
        }
    }

    /// Tells the server this device's push tokens, finishing even if Panoptes is closing.
    private func registerDeviceInBackground() {
        guard let account else { return }
        runInBackground("device.register") { await account.registerThisDevice() }
    }

    /// Runs `work` inside a background task, so it can finish after Panoptes leaves the screen.
    private func runInBackground(_ name: String, _ work: @escaping () async -> Void) {
        let task = BackgroundTask(name: name)
        Task {
            await work()
            task.end()
        }
    }

    // MARK: Wiring

    private func handle(_ fix: CLLocation) {
        // Transit: bus-ride detection, get-off reminders and parking memory see every fix.
        transit.handle(fix, activity: device.activity)
        // While riding a detected Blacksburg Transit bus, record `.transit`, not CoreMotion's "automotive".
        let activity: MotionActivity = transit.currentRide != nil ? .transit : device.activity
        history.record(fix, activity: activity, batteryLevel: device.batteryLevel)
        circles?.publish(fix, device: device, activity: activity, emergency: safety?.isSOSActive ?? false)
        comms?.locationChanged(fix)
        safety?.locationChanged(fix)
        weather.refreshIfNeeded(at: fix)
    }

    /// Keeps full-accuracy location running, also while Panoptes is closed and the phone is still,
    /// whenever something needs every fix: a bus ride or get-off reminder (ride progress), SOS, a
    /// shared ETA or monitored trip; and while driving. Re-evaluated whenever any of them changes,
    /// not only on new fixes, since none arrive while updates are stopped.
    private func trackLocationNeeds() {
        let (needsEveryFix, isDriving) = withObservationTracking {
            (
                transit.currentRide != nil || transit.reminders.getOff != nil || safety?.isSOSActive == true
                    || safety?.trip != nil || comms?.myETA != nil,
                device.activity == .automotive
            )
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackLocationNeeds() }
        }
        location.keepsUpdatesRunning = needsEveryFix
        location.isDriving = isDriving
    }

    /// Server events CircleStore doesn't handle itself.
    private func route(_ event: ServerEvent) {
        switch event {
        case .safetyAlert(let alert):
            safety?.handle(alert)
        case .findDevice:
            Task { await handleRemotePush(["type": "find_device"]) }
        case .talkStart, .talkAudio, .talkEnd:
            talk?.handle(event)
        case .nearbyToken(let token):
            nearby?.received(token)
        default:
            comms?.handle(event)
        }
    }

    /// Silent pushes. The app may have just been launched in the background for this.
    private func handleRemotePush(_ info: [String: String]) async {
        await startSession()
        for _ in 0..<20 where comms == nil { try? await Task.sleep(for: .milliseconds(250)) }
        switch info["type"] {
        case "location_request":
            await comms?.sendFreshLocation(to: info["userId"])
        case "find_device":
            NotificationService.post(
                title: "Finding this iPhone", body: "Requested from another of your devices.",
                identifier: "find.device", timeSensitive: true)
            await comms?.sendFreshLocation()
        default:
            break
        }
    }

    /// Taps on notifications and their buttons.
    private func handle(_ response: NotificationService.Response) {
        let userID = response.info["userId"]
        switch (response.category, response.action) {
        case (NotificationService.Category.locationRequest.rawValue, NotificationService.Action.sendLocation):
            Task { await comms?.sendFreshLocation(to: userID) }
        case (NotificationService.Category.etaRequest.rawValue, _):
            guard let userID else { return }
            map.selectedTab = .people
            map.focusedMemberID = userID
            comms?.composeETAFor = userID
        case (NotificationService.Category.checkIn.rawValue, NotificationService.Action.confirmCheckIn):
            Task { await safety?.confirmCheckIn() }
        case (NotificationService.Category.crash.rawValue, NotificationService.Action.imOK):
            safety?.cancelCrashCountdown()
        case (NotificationService.Category.ping.rawValue, _):
            if let id = response.info["pingId"], let ping = comms?.pings.first(where: { $0.id == id }) {
                map.selectedTab = .people
                map.focus(ping.coordinate, distance: 800)
            }
        default:
            if let userID, circles?.member(id: userID) != nil {
                map.selectedTab = .people
                map.focusedMemberID = userID
            }
        }
    }

    private func handle(_ event: GeofenceService.Event) {
        // Leaving or reaching a place means moving: restart updates stopped while sitting still.
        location.noteMovement()
        let context = container.mainContext
        let id = event.placeID
        guard let place = try? context.fetch(FetchDescriptor<SavedPlace>(predicate: #Predicate { $0.id == id })).first
        else { return }

        if (event.arrived && place.notifyOnArrival) || (!event.arrived && place.notifyOnDeparture) {
            NotificationService.post(
                title: event.arrived ? "Arrived at \(place.name)" : "Left \(place.name)",
                body: event.date.formatted(date: .omitted, time: .shortened)
            )
        }
        if place.shareEventsWithCircles {
            circles?.sendPlaceEvent(
                PlaceEventReport(
                    placeName: place.name, kind: event.arrived ? .arrived : .departed,
                    latitude: place.latitude, longitude: place.longitude, timestamp: event.date
                ))
        }
    }

    /// Call after places change so monitoring matches the saved list.
    func syncGeofences() async {
        let places = (try? container.mainContext.fetch(FetchDescriptor<SavedPlace>())) ?? []
        await geofences.sync(places: places, near: location.location)
    }
}

/// A UIKit background task that ends exactly once: when the work finishes or time runs out.
private final class BackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in self?.end() }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
