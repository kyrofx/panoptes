# Features

The owner's full feature list, grouped as they wrote it. Status:

- **Done**: built and verified in the simulator
- **Partial**: some of it works; the note says what's missing
- **Planned**: not started
- **Needs server**: the app side can be built, but it only works end to end once the owner's server implements the matching part of [docs/API.md](../docs/API.md)
- **Limited**: iOS doesn't allow all of it; the note says what's possible

Two constraints from the owner apply throughout:

- Communication stays a utility inside the tracking experience. No social feeds, no persistent chat servers.
- Crash detection and emergency features must never be presented as replacements for certified emergency services.

## 1. Location tracking

| Feature | Owner's description | Status | Notes |
|---|---|---|---|
| Live location | Real-time position, direction, speed and elevation | Done | `LocationService`: CLLocationManager standard updates with Always access (no location pill while closed), `CLLocationUpdate.liveUpdates` with only When In Use, which stop when Panoptes closes (a background activity session, and its pill, only during a bus ride, SOS or a shared ETA or trip). Member detail shows speed, heading, elevation, floor |
| Location display | Find My-style dot that shows GPS error | Done | `MemberLocationContent` + `LocationFixStyle`: blue dot with white ring and a translucent circle as wide as `horizontalAccuracy`. Up to 20 m precise (circle only above 10 m), 20–150 m estimated, above 150 m (or Precise Location off) an area with no dot. Gray after 15 min, labeled Precise / Estimated / Approximate / Last known on member detail |
| Private circles | Independent friend, family and roommate groups | Done | `CircleStore`, invites by 6-character code or link |
| Location history | Historical routes and visited locations | Done | Routes are recorded (`HistoryRecorder`). Visits come from the movement timeline (Me → History → Timeline) and Search History |
| Location playback | Replay movements over a selected time range | Done | Me → History: pick a day, then From/To times (a To earlier than From runs into the next day). Scrub or play |
| Geofencing | Arrival and departure notifications | Done | `GeofenceService` (CLMonitor, nearest 20 places). Circle members' arrivals come from the server as `place_event` |
| Saved places | Named locations with configurable boundaries | Done | `SavedPlace`, editor with radius slider |
| Device status | Battery percentage, charging status and last online | Done | `DeviceMonitor`; last online = location freshness |
| Movement detection | Walking, cycling, driving, transit and stationary | Partial | CoreMotion gives walking/running/cycling/automotive/stationary. Transit comes from bus detection (section 3): recorded in history, not yet in circle reports |
| Precision finding | Bluetooth and UWB nearby finding on supported devices | Partial, needs server | `NearbyFinder` (NearbyInteraction): tokens go through `POST /nearby/tokens`; answered automatically only if you already share with them. Member detail → Find Nearby (within 2 km): arrow + distance from UWB, falling back to GPS bearing + compass. UWB needs two real iPhones; only the GPS fallback was seen in the simulator |
| Location freshness | GPS accuracy and time since last update | Done | |
| Offline tracking | Store location history locally during connectivity loss | Partial | History is always local. Reports sent while offline are dropped; queue the latest one |
| Temporary sharing | Expiring location-sharing links | Done, needs server | Me → Share Temporarily: 1 h / 8 h / 24 h / 7 days, share sheet, revoke. The server hosts the web viewer (`POST /shares`) |
| Multiple devices | Several devices on one account | Done, needs server | `AccountStore.registerThisDevice` (`PUT /devices/{id}`, with APNs and Push to Talk tokens) at every session start. Me → My Devices lists them with last location |
| Find device | Request location updates and audible alerts | Done, needs server | My Devices → Find: server sends a `find_device` silent push; the device posts a time-sensitive notification (its sound) and reports a fresh fix. iOS doesn't let apps play a loud sound in silent mode |

## 2. Communication

| Feature | Owner's description | Status | Notes |
|---|---|---|---|
| Walkie-talkie | Individual or circle-wide push-to-talk | Partial, needs server | `TalkService` + `PTTChannel` (PushToTalk framework system channel, joined only while Panoptes is open; while closed, the server sends an "X is talking" notification). Hold to Talk on member detail and the circle section. Audio: 16 kHz mono PCM over the socket (`talk_*`). Demo mode replies with spoken text. PushToTalk doesn't run in the simulator, so the system channel is device-only |
| Proximity voice | Optional voice with nearby friends | Planned | Builds on walkie-talkie: a "Nearby" target that sends to circle members within a radius |
| Spatial audio | Distance and direction-based voice attenuation | Done | Incoming talk plays through AVAudioEnvironmentNode (HRTFHQ), placed at the speaker's bearing relative to your heading and pushed farther away with real distance (about −3 dB at 500 m, −14 dB at 3 km and beyond, so far friends stay audible). Best with headphones |
| Location pings | Send a specific location to another user | Done, needs server | Send a Location (People tab circle section, member detail): My Location, saved places, people, Maps search. Pings show on the map for an hour (orange) with a notification |
| Location requests | Request an updated location from a friend | Done, needs server | Member detail → Ask → Where Are You?. Recipient auto-replies if they already share with you; otherwise a notification with a Send My Location action. A silent push wakes a closed app |
| Location-based reminders | Reminders when entering or leaving an area | Planned | Local, uses the same CLMonitor as places |
| ETA requests | Request an estimated arrival time | Done, needs server | Ask → When Will You Arrive?, and Share My ETA (MapKit travel time, re-estimated every 60 s or 150 m, ends on arrival within 75 m). Incoming ETAs show in "On the Way" and as teal map pins |

## 3. Transit and navigation

| Feature | Owner's description | Status | Notes |
|---|---|---|---|
| Blacksburg Transit integration | Live vehicles, routes, stops and predictions | Done | `RideBTClient` + `TransitStore`. See [GOTCHAS.md](GOTCHAS.md) for the feed's quirks |
| Automatic bus detection | Identify which bus a user is likely riding | Partial | `BusRideDetector` + `TransitStore.handle(_:activity:)`: at vehicle speed (or automotive) within 80 m of a route, buses are polled every 10 s (also in the background) and your fix *at each bus report's timestamp* must be within 50 m of the bus, heading within 45°, on 3 distinct reports. History records `.transit` while riding; "On the <route> bus" row and Your Ride screen in the Transit tab. Matching verified against the live feed in a harness (replayed bus tracks, plus the real `handle` gating and polling); in the simulator only the UI, with Debug menu → Ride Nearest Bus. Circle reports still say Driving: `CircleStore.publish` reads `device.activity` itself. To finish, add `activity: MotionActivity? = nil` to `publish` (use `activity ?? device.activity`) and pass the `activity` that `AppModel.handle(_ fix:)` already computes |
| Multimodal routing | Combine walking, driving, cycling and transit | Partial | Route Options (Transit tab → Directions, a stop, or a friend): MapKit drive/walk/cycle plus our own one-bus Blacksburg Transit plan (`TransitPlanner`: stops within 900 m of each end, a pattern serving them in order or around a loop, live departures, walking legs from MapKit). Selected option drawn on the map; Go opens Apple Maps (walking to the boarding stop for transit). Verified against live data in a harness and in the simulator (search → options → transit legs drawn, walking legs dashed). Go tapped once in the simulator, for a friend with Drive selected: Apple Maps opened but stayed on its first-run location prompt, so the route wasn't seen; the transit handoff wasn't tested. Back in the app, Route Options had re-planned to the friend's new position. One bus only, no transfers |
| Navigate to friend | Directions to another user's current or expected location | Partial | Directions button hands off to Apple Maps. Member detail → Transit → Route Options opens Route Options to their live location in the Transit tab. "Expected location" not done |
| Dynamic ETA | Continuously update arrival estimates | Partial | Route Options re-plans every 30 s, or after 100 m of your or the friend's movement (`RouteOptionsModel.refreshIfNeeded`); seen updating in the simulator. Only while the screen is open |
| Bus interception | How to catch the same bus as another user | Partial | Member detail → Transit → Catch the Same Bus (shown when their report matches a live bus, or says transit). Walks the bus's pattern ahead, chains live departures to predict its arrival at each stop, compares MapKit walking times: "Walk 4 min to Torgersen Hall; the bus arrives in 7 min". Debug builds can pretend a friend is on a bus. In the simulator with that Debug override (live predictions, walking preview); matching a real friend's report to a bus only in a harness |
| Departure reminders | Notify when it's time to leave | Done | Tap a departure on a stop (or Route Options → Remind Me When to Leave): notification at departure − MapKit walking time − 2 min; re-planned with fresh predictions when the app becomes active. Set from both places in the simulator, and the notification arrived on time. Re-plan checked there too: a stored reminder edited to a wrong time and walk (8:45, 10 min) came back as the live 8:51 bus with a 1-minute walk after relaunch |
| Get-off reminders | Notify before reaching the destination stop | Done | Swipe a stop on a route, the bell on Your Ride, Route Options (Remind Me to Get Off, or Go on a transit option). Fires once ("Your stop is next", time sensitive) within 300 m of the stop, 40 m of the stop before it, or when the ridden bus's next stop becomes the destination. After that the reminder stays, as the ride's destination, until the ride ends, the user comes within 300 m and then gets 500 m away (`TransitReminders.isDone`), or 30 min pass. While a ride or reminder is active, location updates don't auto-pause (`LocationService.keepsUpdatesRunning`). In the simulator: set from Your Ride, then a simulated trip away and back fired "Get off at Newman Library". The 40 m stop-before path wasn't tested |
| Ride progress | While riding toward the get-off stop: stops left, time until the stop, "Your stop is next" | Done | `RideProgress` + `TransitStore.updateRideProgress()` on every bus refresh: stops left from the bus's upcoming stops on its pattern (first match, so loops work), arrival from `predictArrivals` at most every 30 s. Shown in the "On the <route> bus" row ("4 stops left · 2 min", orange "Your stop is next") and as a card on Your Ride. In the simulator, following live bus 6307 (HDG) with scripted `location set` and Debug → Ride Nearest Bus: "4 stops left · Arrives 5:06 PM · 2 min", then, with the app in the background, the reminder was marked sent and the row read "You're at your stop" when reopened. The "Your stop is next" row and the banner weren't seen on screen |
| Ride Live Activity | Lock Screen and Dynamic Island: route, stops left, time until the stop, "Your stop is next" | Done | `RideActivityAttributes` (shared with the widget), `RideActivityController`, `RideLiveActivity` in PanoptesWidgets. Starts when a get-off reminder is set (Go on a transit route, or the bell on a stop), since iOS only starts Live Activities while the app is open; shows "Waiting for your bus" until the ride is detected, then follows `activeRideProgress`; ends when the reminder goes away. Swiping it away keeps it gone for that stop. In the simulator the Lock Screen view showed "HXS 4 stops left / Get off at Pritchard Hall / 3 min 5:20 PM" and kept updating with the app in the background. The compact island view was never seen: see GOTCHAS (location element in the island) |
| Convoy mode | Coordinate several vehicles traveling together | Planned, needs server | |
| Parking memory | Automatically record where the car was parked | Partial | `ParkingMemory`: automotive → walking (or 2 min stationary) saves the last automotive fix; bus rides don't count; driving off forgets it. Car pin on the map, Parked Car row at the top of the Transit tab (time, distance, Directions, Clear). Motion is unavailable in the simulator: Debug menu → Park Car Here (pin, row and persistence checked there); the automatic transitions only in a harness |
| Flight tracking | Associate journeys with commercial flights | Done | On device only (owner decision): `TimelineBuilder.isAirborne` flags speed > 70 m/s, altitude > 3 km while fast, or a > 150 km jump within 6 h at > 25 m/s (airplane mode). Labeled with the nearest airports (`PlaceNamer.airport`, MKLocalSearch). Shown in the timeline, Search and Insights. No flight numbers |
| Traffic overlay | Traffic conditions and road closures | Done | MapKit traffic layer (Me tab, Map section) |
| Weather overlay | Geographically relevant weather | Done | Layers menu → Weather Radar: Iowa State NEXRAD WMS image for the visible region (US only), smoothed, hidden while the map moves; the map can't rotate or tilt while it's on. Weather chip under the map buttons opens current conditions, alerts and 12 hours. WeatherKit first, api.weather.gov fallback |
| Offline maps | Download regions for offline navigation | Limited | MapKit has no offline tile API for apps. The transit network (routes, stops, shapes) is cached on disk and used, however old, when ridebt.org can't be reached; the Transit tab says it's offline |

## 4. Location intelligence

| Feature | Owner's description | Status | Notes |
|---|---|---|---|
| Predictive destinations | Likely destinations from personal patterns | Done | On device. `PlaceIntelligence.predictions`: past stay-to-stay transitions weighted by departure time, weekday and recency. Places tab "Likely Next" (at most 2) with MKDirections travel time |
| Smart places | Suggest frequent locations as saved places | Done | From history segmentation, not CLVisit (see DECISIONS). Places visited on 3+ days in 30, outside saved places. Places tab "Suggested" with Add (prefilled editor) and swipe to hide |
| Route deviation alerts | Notify contacts of deviations during an explicitly shared trip | Done, needs server | Safe Trip: more than 400 m from the MapKit route polyline sends a `deviation` event once |
| Stationary detection | Notice when someone stopped moving during a journey | Done, needs server | Safe Trip: 10 min within 50 m (away from the destination) sends a `stationary` event once |
| Movement timeline | Organize the day into trips and visits | Done | `TimelineBuilder` (Core/Insights): stays within 100 m for 10+ min, trips between them with distance, duration and dominant mode. Stays named from saved places or reverse geocoding (cached). Me → History → Timeline; rows focus the map |
| Time at location | How long someone has been at a place | Partial | Your own: stay durations in the timeline ("Since 4:10 PM" for the current stay) and Insights → Top Places. Circle members: not built (needs their place events or history) |
| Relative positioning | Distance, direction and travel time between users | Done | Member detail |
| Meeting point calculation | A convenient destination based on everyone's travel times | Partial | People tab → Pick a Meeting Point: midpoint of the circle's latest locations plus nearby POIs, sent as a ping. Doesn't yet weigh each person's travel time |
| Schedule-aware routing | Use calendar events to calculate departure times | Planned | EventKit; new permission, ask first |
| Location-based search | Search historical visits by date, place or activity | Done | Me → Search History (`.searchable`): dates, place names, cities, activities ("flight", "driving christiansburg") |
| Floor-level positioning | Estimate building floor where data allows | Partial | Floor is recorded and shown when CoreLocation provides it |
| Adaptive tracking | Adjust update frequency to movement and battery | Done | While closed (Always): ~100 m accuracy in 50 m steps, stopped after 2 min without movement (1 min on low power), restarted by significant-change wakeups that show movement and by place events. Full accuracy while open, riding, in SOS, sharing an ETA or trip, or driving (`AppModel.trackLocationNeeds`). Publishing is throttled |

## 5. Safety and device monitoring

| Feature | Owner's description | Status | Notes |
|---|---|---|---|
| SOS | Notify designated emergency contacts with current location | Done, needs server | Me → Emergency SOS, or the Control Center / Lock Screen / Action button control (widget extension). 3 s hold; alerts chosen circle members (live location even if sharing is paused) and offers a Messages sheet to chosen phone contacts. Call 911 on every SOS screen |
| Safety check-in | Require confirmation after a set period during a shared journey | Done, needs server | Me → Check-In: reminders 5 min before and at the deadline (time-sensitive, with an I'm OK action); extend from the Check-In screen; the server alerts contacts if it's missed |
| Low battery alerts | Notify contacts when a device is nearly discharged | Done, needs server | At 10 % and unplugged, at most once every 6 h (`POST /alerts`). Toggle in Safety Settings |
| Connectivity alerts | Notify contacts when a device unexpectedly goes offline | Needs server | Toggle in Safety Settings (sent in `PUT /safety`). Detection is the server's timer |
| Trip monitoring | Follow a journey until the user arrives | Done, needs server | Me → Safe Trip: destination, mode, watchers; route drawn on the map. Arrival within 100 m, deviation, stationary and late (grace: the larger of 10 min and 25 %) events, each sent once |
| Crash detection | Experimental sensor-based collision detection | Partial | Off by default, labeled Experimental. While driving (> 7 m/s in the last 5 min) samples the accelerometer at 50 Hz; > 4 g then speed < 1.5 m/s starts a 30 s "Are you OK?" countdown, then alerts contacts. Thresholds are untested on real crashes |
| Last known location | Keep the last reliable position before disconnection | Partial | Server keeps the latest report; UI should label it as last known when stale |
| Emergency information | Optionally share emergency contact and medical info | Done | Safety Settings → Emergency Information, stored in the Keychain; attached to an SOS only if "Share with SOS" is on |
| Location access log | Who accessed shared location data and when | Done, needs server | Me → Access Log (`GET /access-log`): views, link opens, requests |

## 6. Virginia Tech integrations

| Feature | Owner's description | Status | Notes |
|---|---|---|---|
| Blacksburg Transit | Full transit integration | Done | See section 3 |
| Campus map | Buildings, entrances, pathways, accessibility routes | Partial | Places → Virginia Tech → Buildings: the campus map's building directory (about 770, cached 7 days), nearby list and search, pin on the map, walking directions. Accessible entrances, elevators and access routes exist in the same ArcGIS service (`Accessibility` layers 3, 5, 4) but aren't drawn yet |
| Dining services | Locations, hours and menus | Done | Places → Virginia Tech → Dining: every location grouped by hall, open now / closes soon / opens at, Open Now filter. Detail: today's periods, Show on Map, Directions, today's menu by meal with Vegan/Vegetarian badges and allergens |
| Parking services | Restrictions, permit zones and lots | Partial | Layers menu (or Places → Virginia Tech) → Parking Lots: lot outlines with numbers; tap a number for the lot's spaces by permit type (Commuter/Graduate, Faculty/Staff, Resident, Visitor, Accessible, ...) and snow status. No time-of-day rules: the data doesn't have them |
| Class schedules | Calendar integration and departure planning | Planned | Same as schedule-aware routing |
| VT alerts | University emergency and operational alerts | Limited | VT Alerts has no public feed. Places → Virginia Tech → Campus Status opens vt.edu/status.html; weather alerts for the area come from WeatherKit/NWS (weather sheet) |
| Recreation facilities | Locations, hours and occupancy | Partial | Places → Virginia Tech → Hours → Recreation (today's hours, open now). Occupancy is only on a rec sports web page whose robots.txt disallows automated access; not used |
| Building hours | Operating hours for campus facilities | Done | Hours → Student Centers and Libraries (LibCal). Academic buildings don't publish hours |

Before using any VT data source, check that it's public and allowed to be used this way, and tell the owner which one you picked.

## 7. Personal analytics

All analytics are private by default and computed on the device.

| Item | Status | Notes |
|---|---|---|
| Daily, weekly, monthly and yearly travel distances | Done | Me → Insights. Week/Month/Year/All chart distance per day/week/month/year (Swift Charts) |
| Personal location heatmaps | Done | Insights → Heatmap: ~170 m grid cells as MapPolygons, log-scaled opacity, busiest 500 |
| Time spent at individual locations | Done | Insights → Top Places |
| Transportation method breakdown | Done | Insights → Getting Around (time and distance per mode, donut chart). History keeps its per-range breakdown |
| Travel history and visited cities | Done | Insights → Cities: one reverse geocode per ~5 km area, cached on device |
| Time spent with consenting friends | Planned | Needs consent in both directions |
| Commute duration and trends | Done | Insights → Commute: weekday door-to-door trips between your two most visited places; average, median, trend, chart |
| Transit usage statistics | Done | Insights → Transit (trips, time, distance, share) counts trips whose activity is `transit`, which history records while bus detection says you're riding |
| Export in GPX, KML, CSV and GeoJSON | Done | Me → Export: date range + format, ShareLink with a file written on demand. All four formats exported through `Transferable` on the iOS simulator; output checked as well-formed GPX 1.1/KML 2.2, valid GeoJSON and RFC 4180 CSV. The share sheet itself was not tapped through |

## 8. Account and security

Not on the owner's original list; asked for later.

| Feature | Status | Notes |
|---|---|---|
| Profile editing | Done | Me → profile row → Profile: photo (PhotosPicker, center-cropped to at most 1024 px, metadata stripped), first, last and display name, username, bio. Read and written through the Aegis account API (`AccountAPI`); Aegis is the source of truth. Demo mode saves locally. Verified in the demo; the Aegis side has route tests but hasn't been run against the live Aegis yet |
| End-to-end encryption | Done, needs server | `Security/`: every location, place event, ping, ETA, SOS detail, trip, alert, Nearby token and talk frame is sealed on the device (see [docs/SECURITY.md](../docs/SECURITY.md)). The server needs the key directory and grant endpoints in [docs/API.md](../docs/API.md). Verified with 24 unit tests and in the demo, whose simulated people encrypt to you |
| Key verification | Done | Me → Encryption: this iPhone's key storage (Secure Enclave or Keychain) and key ID, key changes, and a 60-digit security code per person with Mark as Verified. A new device voids verification |
| Encrypted temporary links | Done, needs server | The key travels after `#` in the link. [docs/share-viewer.html](../docs/share-viewer.html) decrypts with WebCrypto; interop with the Swift side was checked |
