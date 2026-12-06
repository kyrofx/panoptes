# Gotchas

Problems already hit in this codebase, and the fix. Add to this list.

## Apple frameworks

- **CLMonitor name must not contain a dot.** `CLMonitor("dog.kyro.places")` crashes at launch with "Monitor name is not valid". It only shows in the device log (`xcrun simctl spawn <udid> log show ...`), not in Xcode's console. Use `"PanoptesPlaces"`.
- **CLMonitor reports the starting state of each condition.** The first event after `add` is not an arrival or departure. `GeofenceService` persists the last state per place in UserDefaults and only notifies on a real change.
- **iOS watches about 20 regions per app.** `GeofenceService` keeps the nearest 20 saved places.
- **Notifications posted while the app is open are dropped** unless a `UNUserNotificationCenterDelegate` returns presentation options. `NotificationService.configure()` sets one; it's called from `AppModel.init`.
- **`UNNotificationContent.interruptionLevel = .timeSensitive` needs the Time Sensitive Notifications entitlement.** The app has it now (`com.apple.developer.usernotifications.time-sensitive`); safety notifications use it, transit reminders still use the default level.
- **MapKit throttles directions requests.** Route Options asks for at most 5 routes per refresh (every 30 s), one at a time, and `Directions.walkingTime` caches results for a minute.
- **Any `CMMotionActivityManager` call can raise the Motion permission prompt**, including `stopActivityUpdates()`. `DeviceMonitor` only stops updates it started. In the simulator, activity updates are unavailable, so activity always reads Unknown.
- **The simulator has no battery level** (`UIDevice.batteryLevel` is -1). The UI shows "Unavailable".
- **Location permission:** ask When In Use first, then Always. `LocationService.requestAuthorization` does both with a timeout, and restarts updates when permission arrives later.
- **`confirmationDialog` is a popover on iOS 26.** Attach it to the button, or the arrow points at the middle of the list.
- **Live Activities can only be started while the app is in the foreground.** Updating and ending work from the background. `RideActivityController` starts the ride activity when the get-off reminder is set (the user is in the app then) and retries at the next sync if that failed.
- **`Activity.activities` is empty right after launch.** Looking up the previous process's activity in `init` finds nothing, and a second one gets started. `RideActivityController.sync` adopts a running activity for the same stop on first use and ends any others.
- **End Live Activities by id captured before the `Task`.** `end()` that ends "all activities" inside a task also ends the one started right after it (a new stop).
- **In the simulator, a Live Activity plus background location puts a "BackgroundLocation" element in the Dynamic Island,** even with Always access and `showsBackgroundLocationIndicator = false`. SpringBoard ranks it with the activity, so the activity only shows as the small detached circle (stops left), never the compact view. Without the activity there is no visible pill, just the small arrow by the clock. Dropping the `CLServiceSession` didn't change it. Check on a device before changing anything: look for `SystemApertureMediation` "Elements ordered by promotion" in the SpringBoard log.

- **MapKit reverse geocoding is rate-limited** (`MKError.loadingThrottled`, roughly dozens a minute). `PlaceNamer` runs lookups one at a time, caches them on disk, matches cached names within 80 m, and pauses for a minute after a throttle error. Geocode one point per area (cities) rather than every stay.
- **`MKPointsOfInterestRequestMaxRadius` is `MKLocalPointsOfInterestRequest.maxRadius` in Swift**, and the `.airportTerminal` POI category is iOS 27 only (deployment target is 26). Use `.airport`.
- **GPX and KML aren't system types on iOS** (GeoJSON is, `.geoJSON`), and this target can't declare types in Info.plist. `HistoryExport` uses `UTType(filenameExtension:conformingTo: .xml)` and one `FileRepresentation` per format with `.exportingCondition`.

- **PushToTalk doesn't work in the simulator** (and needs the push-to-talk background mode and entitlement). `TalkService.joinSystemChannel` skips the system channel in the simulator and in demo mode; talking still works in the app over the socket.
- **A joined Push to Talk channel shows iOS's Talk indicator and survives the app closing, being killed and updating;** iOS restores it when the next launch creates the channel manager. `TalkService` leaves it when Panoptes goes to the background (also at a background launch, which catches a restored one), clears the Push to Talk token and re-registers the device inside a background task, so the server falls back to the "X is talking" notification. The ephemeral token arrives again on each join, and is re-registered then.
- **NearbyInteraction (UWB) needs two real iPhones.** Find Nearby falls back to GPS bearing plus the compass (`HeadingTracker`), which is all the simulator can show.
- **`CNContactPickerViewController` breaks when wrapped in a SwiftUI sheet** (blank sheet or instant dismiss). `ContactPicker` presents it with UIKit from the top view controller.
- **WeatherKit needs the capability on the App ID** as well as the entitlement. Without it `WeatherService` throws and `WeatherStore` falls back to api.weather.gov (US only, generic User-Agent, no user details).
- **The radar is a screen-space image, not a map overlay.** SwiftUI `Map` has no image or tile overlays, so `RadarOverlay` sits on top of the map (and its pins) at 55 % opacity. The map is limited to pan and zoom while radar is on, the image hides while the camera moves, and a new image loads when it settles. It is requested at no more than one pixel per 500 m (the composite's resolution) and smoothed; asking for more only returns large blocks.

## SwiftUI

- **`Label` inside `LabeledContent` content, or inside a List row's secondary line, gets the list's icon column width**, leaving a big gap between icon and text. Use an `HStack(spacing: 4) { Image; Text }`.
- **Text fields that rewrite their own value in `onChange`** (invite code uppercasing) drop characters if they write back unconditionally. Only assign when the cleaned value differs.
- **Map content ignores the app's tint.** `.accentColor` inside `MapContent` (MapCircle, MapPolyline) draws system blue. Use `Color("AccentColor")`.
- **`.ignoresSafeArea()` on the Map must come before overlays**, or the map buttons slide under the status bar.
- **Inside a List `Button` label, `.foregroundStyle(.primary)` still draws in the tint color** (the button sets the foreground first). Use `Color.primary` / `Color.secondary` for row text that should look like plain text.
- **Relative date formatting on a start-of-day date reads "20 hours ago"**, not "Today". Section headers by day use `AccessLogView.dayTitle(_:)`; travel times use `TimeInterval.travelTimeText`, which never says "0 min".
- **Sheets with partial heights are Liquid Glass until fully expanded**, then turn opaque, so the sheet changes look as it is dragged. The owner wants the opaque look throughout: add `.opaqueSheetBackground()` next to `.presentationDetents` on every new sheet.
- **Map framing:** the visible map is the full screen but the sheet covers the bottom half and the map buttons sit top right. Use `MapCoordinator.fit`, which keeps points in the middle 60% of the width and between 14% and 45% of the height.

## Swift 6 concurrency

- "non-Sendable type ... cannot exit main actor-isolated context" in task groups: make the captured type `nonisolated` and `Sendable`, capture it in a local `let`, or loop sequentially.
- Returning a tuple from a `nonisolated` async function into a task group tripped a compiler bug ("region-based isolation checker does not understand"). Return a small `Sendable` struct instead (`BTPatternResult`).
- Delegates: use `self.manager`, not the `manager` parameter, inside `MainActor.assumeIsolated`, or the compiler complains about sending a non-Sendable value.
- **`Activity` (ActivityKit) isn't Sendable**, so capturing one in a `Task` fails with "sending ... risks causing data races". Pass the id and look it up again inside a `nonisolated static` function (`RideActivityController.update`/`end`).

- **Approachable concurrency runs a plain `nonisolated func ... async` on the caller's actor.** Called from a view, it runs on the main actor. Heavy work needs `@concurrent` (Core/Insights uses it, with a DEBUG `dispatchPrecondition(condition: .notOnQueue(.main))`).
- **Whole-history loads are expensive on the main actor** (about 2.6 s for 100k samples on a Mac, fetched in 2000-row batches). `InsightsStore` caches the analysis and, when only newer samples were added, fetches just those. Use `InsightsStore.shared.load(model)`, don't fetch all of history in a view.
- **Type names collide across features.** `Trip`, `TravelMode` and `Geo` already exist (Network, Transit), so Insights uses `TimelineTrip`, `TimelineStay`, `TripMode` and `Haversine`. Grep before naming a new top-level type.

- **Audio taps and AVFoundation completion handlers run off the main thread.** A closure created inside a main-actor type is main-actor isolated and traps when called there. Build them in `nonisolated static` helpers (`TalkAudioCodec.makeTap`, `.completion`).
- **`AVAudioPlayerNode.scheduleBuffer(buffer)` picks the `async` overload inside async code** and then waits for playback. Pass `completionHandler: nil` explicitly.
- **`async` calls aren't allowed in the right side of `??`** (it's an autoclosure). Compute into a `var` first.
- **AppIntent `perform()` isn't main-actor isolated.** Mark it `@MainActor` to touch app state (`OpenSOSIntent`).

## Encryption and sign-in

Design and threat model: [docs/SECURITY.md](../docs/SECURITY.md).

- If sign-in finishes in Aegis (login, then Allow access) but the sheet never returns to the app, the browser blocked the redirect to `dog.kyro.panoptes://oauth/callback`. Browsers check CSP `form-action` on every redirect after a form post, and Aegis's policy is `'self' https:`. Aegis adds the interaction's own redirect URI scheme to `form-action` on its sign-in pages. Check the header on a live `/interaction/<uid>` page before debugging the app.

- **`E2EE.transport` is `weak`.** Whatever you assign must be retained elsewhere. `LiveBackend` is its own transport; `DemoBackend` keeps its simulated transports in a `transports` array. An inline `E2EE.transport = DemoKeyTransport(...)` is deallocated at once and the demo hit an assertion in `setUpCrypto`.
- **Opened messages carry `freshness`.** `.duplicate` and `.old` are fine for state (a last known location) but must never trigger an action (a ping notification, an SOS). Check `opened.isFresh` before acting.
- **The first message from a new sender arrives before its grant.** `E2EE.open` throws `missingEpochKey`, and `syncGrants` is throttled to every 10 s, except that the first miss for an epoch forces a sync (`missingSince`). Don't remove that exception, or a sender's first ping is lost.
- **Never compare the sealed sender with nothing.** `LiveBackend.open` checks the sender inside the seal against the user id the server claims; a mismatch is dropped.
- **Link AAD uses the link code (the URL's last path component), not the share id**, because the web viewer only knows the URL.
- **CryptoKit sizes on iOS 26:** X-Wing public key 1216 B, encapsulated key 1120 B, ML-DSA-65 public key 1952 B. The Secure Enclave has ML-DSA but no X-Wing or Ed25519, so those keys live in the Keychain (this-device-only).
- **Wire types used in tests must be `nonisolated`.** A main-actor `Codable` struct in a test gives "main actor-isolated conformance" errors.
- **Aegis refresh tokens rotate, and a replayed one revokes the grant.** `AuthService.refresh` is serialized through `refreshQueue`; never refresh in parallel.
- **Resource indicators (RFC 8707):** send both `resource` values at authorize, exactly one at code exchange and at each refresh, and no `scope` at the token endpoint. Aegis spends the refresh token *before* it checks `resource`, so an `invalid_target` on refresh means the token is gone: `tokenRequest` maps it to `invalidGrant`, which signs out.
- **Aegis `userinfo` rejects audience-bound tokens.** The app reads the profile from `/api/account` (`AccountAPI`) with the account-audience token instead.
- **Profile photos:** Aegis takes JPEG/PNG/WebP up to 2 MB, not HEIC. `AccountAPI.sanitizedJPEG` converts, crops and redraws (which also strips EXIF and location).

## Blacksburg Transit feed (ridebt.org)

- Base: `https://ridebt.org/index.php?option=com_ajax&module=bt_map&format=json&method=<name>`, called with **POST** and form-encoded bodies.
- `getNextDeparturesForStop` needs `stopCode` and `numOfTrips` in the **body**, not the query string.
- Numbers arrive as numbers, strings, or `""`. `FlexibleDouble` decodes all three and never throws (an empty `percentOfCapacity` used to break the whole bus list).
- Dates are ISO 8601 with an offset like `-05:00`. Swift's `.iso8601` FormatStyle rejects them; use `JSON.parseDate` (ISO8601DateFormatter, with and without fractional seconds).
- Some buses report no coordinates; skip them.
- The documented fallback is the XML service at bt4uclassic.org. A static GTFS zip exists at `https://www.bt4uclassic.org/gtfs/google_transit.zip`. There is no GTFS-realtime feed.
- **Bus positions are 5 to 15 s old.** The state's `version` is the report time in milliseconds. At bus speed that is 50 to 150 m, so ride detection compares each bus report with where the rider was *at that timestamp* (interpolated from a fix buffer in `BusRideDetector`), never with the latest fix.
- Bus `speed` looks like mph and is unconfirmed; nothing depends on it.
- A bus can be a kilometer off its declared `patternName` line (detours, stale names). `TransitStore.upcomingStopPositions` falls back to the bus's `stopId` when the bus is more than 150 m off the line. `stopId` itself is ambiguous: sometimes the next stop, sometimes the one just passed.
- Most patterns are loops: the first stop code is repeated at the end. De-duplicate before using stop codes as `ForEach` IDs. A trip can wrap around the end of a loop (`TransitPlanner.rideSegment`).
- Departures carry no bus number. To predict one bus's arrivals, walk its pattern and take, at each stop, the earliest departure of that pattern no earlier than the previous stop's prediction (`TransitStore.predictArrivals`). Otherwise a bus ahead on the same pattern is mistaken for it. A pattern's last stop is the end of the trip (on loops it's the first stop again, such as Maroon Bay 4 on BMR): departures listed there are the *next* trip's, after a layover. Seen in the simulator as an 11-minute jump from the stop before. So `predictArrivals` and the trip planner's arrival use the distance estimate there, and Catch the Same Bus never offers it.

## Virginia Tech data

- **Hours are Eastern time.** `CampusClient` builds dates and "today" with America/New_York, not the device zone. A `close_time` earlier than `open_time` runs past midnight. A unit is open if any of its periods contains now.
- **Dining menus are keyed by FoodPro location number**, which is in the hours unit's "Today's Menu" URL (`locationNum=15`). Don't match names: hours say "Dietrick - D2", FoodPro says "D2 at Dietrick Hall".
- **A menu is about 110 KB** per location per day. Fetch on tap, cache by location and date.
- **Hours names aren't building names.** "Perry Place" is in Hitt Hall, "Turner Place" in Lavery Hall, "West End" in Cochrane Hall. `CampusStore.hallAliases` maps them; VTPlaceNames' dining entries are years out of date.
- **Ask ArcGIS for `outSR=4326`.** The native spatial reference is Virginia state plane (102747). Parking lots come simplified (`maxAllowableOffset`, `geometryPrecision=5`) to about 140 KB. The 12k ParkingSpaces polygons are only used through a grouped count query (`outStatistics`, by lot and type).
- **Building names in parentheses** ("(Airport Shed)") are minor structures. They're left out of the nearby list and sorted last in search.
- **Don't fetch `apps.students.vt.edu` from an agent session**: its robots.txt blocks AI crawlers. Test with saved samples.

## Simulator

- When another session is using a simulator, `attach` without a device picks a free one. Named destinations can fail; build with `-destination 'generic/platform=iOS Simulator'`.
- Simulated movement: `xcrun simctl location <udid> start --speed=20 --interval=1 lat,lon lat,lon ...`. Useful to test geofences (Dorm place at 37.2244,-80.4197 in the demo) and history.
- **Background location without the blue pill:** `CLLocationUpdate.liveUpdates` stops about 10 s after the app leaves the screen unless a `CLBackgroundActivitySession` is held, even with Always access (checked in the simulator). That session is what shows the pill. So with Always, `LocationService` uses CLLocationManager standard updates (`allowsBackgroundLocationUpdates`, `showsBackgroundLocationIndicator = false`). iOS's automatic pausing takes many minutes with activity type `.other`, so it's off: our own stillness check stops updates while closed, and a significant-change wakeup restarts them only if its fix moved. Restarting full-accuracy updates on every wakeup (as before 2026-12-06) kept GPS on for long stretches while the phone sat still.
- **At 100 m accuracy iOS suspends the app between fixes.** In the simulator (Always), locationd logs "force intermediation - high dF or acc (#cblsPowerSaver)" once Panoptes is closed: it suspends about 20 s later and wakes for each fix that passes the 50 m filter, then suspends again. The arrow state drops from 2 (active) to 1 (recent) about 10 s after each fix. The stillness timer only runs while the app is awake, so it matters where iOS keeps the app running.
- **The arrow next to the clock is not the pill.** iOS shows it whenever any app receives location, briefly after a one-off fix too; `showsBackgroundLocationIndicator` only controls the blue pill. With updates stopped while still, it goes away within a couple of minutes. On a device, a build that held a session can leave the pill showing after an update: force-quit and relaunch before judging.
- `simctl location set` gives fixes with speed and course of -1. Bus detection derives them from consecutive fixes; the get-off reminder's direction check is skipped without a course. To test bus detection, script `location set` to follow a live bus's reported position, projected forward to now.
- SourceKit shows "Cannot find X in scope" for files opened outside the project. Trust `xcodebuild`, not those diagnostics.
- **Sample history for Insights:** Me → History → Insights → Debug → Generate Sample History seeds 30 days around Blacksburg (classes, downtown, Saturday drives to Christiansburg, a ROA → DCA flight). Set `xcrun simctl location <udid> set 37.2244,-80.4197` so Places → Likely Next has an origin. Delete Sample History removes only the seeded samples.
- **Launch arguments (`-key value`) go into UserDefaults' argument domain**, which wins over `UserDefaults.set` for the whole run, and a value starting with "-" (like `-12`) is read as another key.
- **`simctl` can't tap.** If the simulator panel isn't available, check deep screens with a throwaway copy of the project in the scratchpad that reads launch arguments to pick the tab and push the screen. Never add such hooks to the shared tree.
