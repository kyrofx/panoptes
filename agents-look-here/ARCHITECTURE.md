# Architecture

## Layout

```
Panoptes/
  App/          PanoptesApp (entry, RootView), AppModel (owns and wires every service), AppConfig,
                AppDelegate + PushRegistrar (APNs token, silent pushes)
  Auth/         AuthService (Aegis OIDC + PKCE, per-resource tokens, serialized refresh), OIDC types, Keychain,
                AccountAPI (Aegis account API: profile, photo)
  Security/     End-to-end encryption: DeviceIdentity (device keys), KeyDirectory (TOFU, key changes, security codes),
                E2EE (epochs, grants, seal/open, replay window), E2EEModels (wire types), SymmetricCiphers (LinkCipher,
                FrameCipher, SecureTransport), Transcript (length-prefixed signing input, labels)
  Core/
    Location/   LocationService (live updates, background), DeviceMonitor (battery, motion)
    Places/     GeofenceService (CLMonitor)
    History/    HistoryRecorder (SwiftData samples)
    Notifications/ NotificationService (local notifications + foreground presentation)
    Navigation/ Directions (MapKit helpers), RouteOptionsModel, RoutePreview (map overlay), ParkingMemory
  Data/         SwiftData models: LocationSample, SavedPlace; PanoptesStore (container, CloudKit)
  Network/      PanoptesBackend protocol, LiveBackend (REST + WebSocket), DemoBackend, APIModels (wire types)
  Sharing/      CircleStore: circles, members' latest locations, publishing your own;
                AccountStore: device registration, My Devices, temporary links, access log
  Comms/        CommsStore (pings, location/ETA requests, live ETA sharing), NearbyFinder (NearbyInteraction)
  Safety/       SafetyStore: SOS, check-ins, Safe Trip monitoring, low battery, crash detection, emergency info
  Talk/         TalkService (walkie-talkie, spatial playback), PTTChannel (PushToTalk framework), TalkAudio (PCM codec)
  Campus/       CampusClient (VT hours, FoodPro menus, LibCal, ArcGIS buildings and parking), CampusStore (app lifetime, disk cache)
  Weather/      WeatherStore: NEXRAD radar image for the visible map, WeatherKit conditions with an NWS fallback
  Shared/       Code compiled into both the app and the widget extension: OpenSOSIntent, SOSLauncher, App Shortcuts
  Transit/      RideBTClient (TransitProvider), TransitStore, BT models, BusRideDetector, TransitReminders,
                TransitPlanner (one-bus trips), BusInterception, TransitGeometry
  UI/           Map (HomeView, MainMapView, MapCoordinator), People, Transit, Places, Me, Onboarding, Components,
                Comms (compose sheets, place picker, talk, Find Nearby), Safety (SOS, check-in, Safe Trip, settings), Weather,
                Campus (Places → Virginia Tech screens, CampusMapContent for parking lots and building pins)
  Resources/    Info.plist, entitlements, Assets.xcassets
PanoptesWidgets/ Widget extension: the Emergency SOS control (Control Center, Lock Screen, Action button)
PanoptesTests/  Swift Testing unit tests: crypto primitives, E2EE, sign-in validation
docs/API.md     The server contract
docs/SECURITY.md Security design and threat model. Read it before touching Security/, Auth/ or LiveBackend
docs/share-viewer.*  Web viewer for temporary links (the server hosts it; decrypts in the browser)
.github/, ci/   CI, CodeQL, Dependabot, release to TestFlight / App Store Connect
project.yml     xcodegen spec. Edit this, never the .xcodeproj
```

## Concurrency model

- Swift 6, `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, approachable concurrency. Everything is on the main actor unless marked `nonisolated`.
- Wire types (`APIModels.swift`, BT models) are `nonisolated` and `Sendable`.
- Anything passed into a task group must be `Sendable`. `TransitProvider` is `nonisolated ... Sendable` for that reason. `PanoptesBackend` is not, so `CircleStore` loads circles sequentially.
- Delegate callbacks from Apple frameworks arrive off the main actor: hop with `MainActor.assumeIsolated` (when the framework guarantees the main queue) or `Task { @MainActor in }`.

## Data flow

```
LocationService.onUpdate(fix)
  -> AppModel.handle(fix)
       -> TransitStore.handle             (bus detection, get-off reminders, parking memory)
       -> HistoryRecorder.record          (SwiftData, iCloud; activity is .transit while riding)
       -> CircleStore.publish             (WebSocket in foreground, HTTP in background, throttled;
                                           during an SOS it ignores paused sharing and the throttle)
       -> CommsStore.locationChanged      (re-estimates a live ETA, ends it on arrival)
       -> SafetyStore.locationChanged     (Safe Trip: arrival, deviation, stationary, late; crash detection)
       -> WeatherStore.refreshIfNeeded    (conditions at most every 15 min)

GeofenceService (CLMonitor events)
  -> AppModel.handle(event)
       -> NotificationService.post        (your own arrival/departure)
       -> CircleStore.sendPlaceEvent      (if the place shares events with circles)

PanoptesBackend.connect() -> AsyncStream<ServerEvent>
  -> CircleStore (locations, place events, circle changes)
  -> everything else via CircleStore.onOtherEvent -> AppModel.route
       -> SafetyStore (safety_alert), TalkService (talk_*), NearbyFinder (nearby_token), CommsStore (the rest)

Silent push -> AppDelegate -> PushRegistrar.onRemoteNotification -> AppModel.handleRemotePush
  (location_request, find_device; starts the session first if iOS launched the app in the background)
Notification tap/action -> NotificationService.onResponse -> AppModel.handle(response)
  (buffered until AppModel sets the handler, so a tap that launched the app isn't lost)
Control Center SOS -> OpenSOSIntent (opens the app) -> SOSLauncher.isRequested -> HomeView shows SOSView

TransitStore <- RideBTClient (network cached on disk, stale copy used offline; buses polled every 5 s while visible,
                and every 10 s while moving at vehicle speed near a route, for bus detection)
MapCoordinator: shared camera, selected tab, layers, playback path. Sheet tabs call focus()/fit()
```

`AppModel` is created once in `PanoptesApp` and injected with `.environment`. Its `init` starts the session when the user is already signed in, because iOS can relaunch the app in the background (place event, location) without showing any view.

Session-scoped stores (`comms`, `safety`, `account`, `talk`, `nearby`) are optional on `AppModel`: created in `startSession` and torn down in `endSession`. Views read them as `model.comms?` and hide their UI when nil. `weather` lives for the whole app.

Lifecycle: `scenePhaseChanged(.background)` flushes history, closes the WebSocket and stops bus polling; `.active` reconnects.

## Backend

- `PanoptesBackend` is the only way the app talks to the server. `LiveBackend` implements it over REST + one WebSocket; `DemoBackend` simulates it (sample people moving around Blacksburg) for debug builds and the simulator.
- `LiveBackend` adds `Authorization: Bearer` from `AuthService.validAccessToken(for: .panoptes)` and `Panoptes-Key-Id`, refreshes once on 401 and retries. It is also the `KeyTransport` for `E2EE` (key directory and grants).
- **`LiveBackend` is the encryption boundary.** Stores and views see plain wire types; `LiveBackend` seals every content field before it leaves (`E2EE.seal`, audience = the recipients' devices plus your own other devices) and opens every inbound one, checking that the sealed sender matches the user the server claims. Anything new that carries content must go through `seal`/`open` there, and `DemoBackend` relays through a simulated peer so the demo exercises the same path.
- Profile data (name, username, photo) never goes to the Panoptes server: `AccountAPI` talks to Aegis with its own audience-bound token.
- The WebSocket reconnects with backoff (1 s to 60 s) and pings every 25 s.

### Adding a feature that touches the server

1. Add the wire types to `APIModels.swift` or `APIModels+Phase2.swift` (`nonisolated`, `Codable`, `Sendable`, camelCase).
2. Add the method to `PanoptesBackend`, or a new `ServerEvent` case for something pushed over the socket. Route new events in `AppModel.route`.
3. Implement it in `LiveBackend` and in `DemoBackend` (the demo must keep working). Content goes in a sealed field: add a `SealedKind` and a content struct in `APIModels+Sealed.swift`. Only routing data (ids, timestamps, expiry) may stay in the clear.
4. Document the endpoint or message in [docs/API.md](../docs/API.md): method, path, body, response, and what the server must do. Update [docs/SECURITY.md](../docs/SECURITY.md) if it changes what the server can see.
5. Keep state in a store (`@Observable`, main actor). Views read stores from the environment.
6. Update [FEATURES.md](FEATURES.md).

## UI conventions

- The home screen is one `Map` plus one persistent `.sheet` (detents `.height(150)`, `.medium`, `.large`; background interaction enabled up to medium). Each tab is a `NavigationStack` inside the sheet's `TabView`.
- Lists in the sheet use `.scrollContentBackground(.hidden)` and `.contentMargins(.top, 4, for: .scrollContent)` so the glass shows through.
- Use `LabeledContent` for value rows. Don't put a `Label` inside `LabeledContent`'s content; use an `HStack` (see GOTCHAS).
- Distances, speeds and elevations go through `Format` in `Components.swift` (feet/miles in the US, meters/km elsewhere).
- Map focus goes through `MapCoordinator.focus` / `fit`, which offset the camera so points sit above the half-height sheet and clear of the map buttons.
- Destructive actions use `confirmationDialog` attached to the button that triggers them.
