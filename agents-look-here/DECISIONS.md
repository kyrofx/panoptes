# Decisions

Newest at the bottom of each section. "Owner" means the owner chose it. "Assumed" means an agent chose it and the owner hasn't confirmed yet. Don't re-ask anything marked Owner.

## Product and platform

| Date | Decision | By |
|---|---|---|
| 2026-12-04 | Name: KyroNET Panoptes. KyroNET is the brand, Panoptes is the app | Owner |
| 2026-12-04 | iOS 26+, iPhone only. Apple Watch maybe later | Owner |
| 2026-12-04 | Swift 6 + SwiftUI, Apple frameworks only, no third-party dependencies | Owner ("ultra lightweight") |
| 2026-12-04 | Sign-in through Aegis (`auth.kyro.dog`), standard OIDC with PKCE, public client | Owner |
| 2026-12-04 | Phase 1 scope: core tracking + Blacksburg Transit. Everything else is phase 2 | Owner |

## Architecture

| Date | Decision | By |
|---|---|---|
| 2026-12-04 | Backend is the owner's own server. The app is written against [docs/API.md](../docs/API.md); the server is the owner's job | Owner |
| 2026-12-04 | Realtime: REST/JSON plus one WebSocket for live location | Owner |
| 2026-12-04 | History lives on the device and in the user's private iCloud (SwiftData + CloudKit), never on the server | Owner |
| 2026-12-04 | Server keeps only the latest location per user and device | Assumed (follows from the history decision) |
| 2026-12-04 | In the background the app reports over HTTP (`POST /locations`); the WebSocket and bus polling pause | Assumed |
| 2026-12-04 | Blacksburg Transit data from the JSON endpoints behind ridebt.org's live map (undocumented). `TransitProvider` keeps the documented XML service at bt4uclassic.org as a drop-in fallback | Assumed, to confirm |
| 2026-12-04 | Debug builds include a demo mode with a simulated backend. Release builds never show it | Assumed, to confirm |
| 2026-12-04 | Invite links use the custom scheme `dog.kyro.panoptes://join/CODE`. Universal links later, once the server hosts an apple-app-site-association file | Assumed, to confirm |

## UI

| Date | Decision | By |
|---|---|---|
| 2026-12-04 | Full-screen map with a draggable bottom sheet (Find My style) | Owner |
| 2026-12-05 | Sheets on the map are opaque at every height (black in Dark Mode), like the fully expanded sheet, instead of Liquid Glass at partial heights. Applies to every sheet with partial heights (`opaqueSheetBackground()`) | Owner |
| 2026-12-04 | Sheet tabs: People / Transit / Places / Me. Buses show on the map while Transit is open or the "Always Show Buses" layer is on | Owner |
| 2026-12-04 | First run: 3 steps. Sign in, allow location, create or join a circle | Owner |
| 2026-12-04 | Motion permission is asked the first time the map loads after onboarding, not in the location step | Assumed, to confirm |
| 2026-12-04 | Signing out keeps this iPhone's history and saved places | Assumed, to confirm. Owner was asked and didn't answer |

## Phase 2

| Date | Decision | By |
|---|---|---|
| 2026-12-04 | The name stays Panoptes. The asset pack's wordmarks were renamed from "Panopto" to Panoptes and are not used in the app | Owner |
| 2026-12-04 | App icon: slate background, white mark, orange dot. Accent color: Signature Orange `#ff4500` | Owner |
| 2026-12-04 | Walkie-talkie uses Apple's PushToTalk framework (talk and receive from the Lock Screen, even when the app is closed; narrowed 2026-12-06: only while open). The server relays audio and sends Push to Talk pushes via APNs. Proximity voice and spatial audio build on it | Owner |
| 2026-12-04 | SOS goes to both: circle members the user picks (push with live location, via the server) and phone contacts the user picks (iOS Messages sheet pre-filled with the location; the user taps Send). Every SOS screen offers a one-tap call to 911 | Owner |
| 2026-12-04 | Safety lives in a Safety section at the top of the Me tab. SOS is also a Control Center / Lock Screen / Action button control (widget extension target) | Owner |
| 2026-12-04 | Weather: NOAA NEXRAD radar layer from Iowa State's public tile/WMS cache (US only, no key) plus current conditions and alerts from Apple WeatherKit (needs the WeatherKit capability) | Owner |
| 2026-12-04 | Flight tracking is on-device only: detect flights from speed/altitude/jumps in history and label them with airports. No flight-data API | Owner |
| 2026-12-04 | Calendar access is opt-in: requested only when the user turns on "Plan departures from my calendar" | Owner |
| 2026-12-04 | New screens reached from an existing section (for example Me → History → Insights) follow existing patterns and don't need a question. New top-level navigation (tabs, floating buttons, new sheets on the map) does | Assumed |
| 2026-12-04 | Bus detection polls ridebt.org every 10 s, in the background too, but only while moving at vehicle speed (or CoreMotion automotive) within 80 m of a route, or while riding. This narrows the earlier "bus polling pauses in the background" | Assumed, to confirm |
| 2026-12-04 | Route Options and Catch the Same Bus from a friend's detail open in the Transit tab, where the bus layer is on. (A screen pushed in the People tab could also be popped when MemberDetailView's onDisappear clears `focusedMemberID`; not tested) | Assumed, to confirm |
| 2026-12-04 | The Blacksburg Transit route option is one bus, no transfers, boarding and alighting within 900 m (about 12 min) walk. Go opens Apple Maps walking directions to the boarding stop | Assumed, to confirm |
| 2026-12-04 | Route Options destinations: people in the circle, saved places, bus stops, and Apple Maps search (MKLocalSearch) from Transit → Directions | Assumed, to confirm |
| 2026-12-04 | Parking memory, get-off and departure reminders stay on this device (UserDefaults), never synced or sent. The parked car is forgotten when you drive away from it | Assumed, to confirm |
| 2026-12-04 | Departure reminders leave 2 minutes to spare; get-off reminders fire 300 m before the stop or at the stop before it | Assumed, to confirm |
| 2026-12-04 | A transit network cache younger than a day is used without asking ridebt.org (routes included); an older one is used when ridebt.org can't be reached | Assumed, to confirm |
| 2026-12-04 | Debug builds have a Transit tab Debug menu (Park Car Here, Ride Nearest Bus) and "Pretend They're on a Bus" on member detail, because the simulator has no motion and the demo's people never ride buses | Assumed, to confirm |
| 2026-12-04 | Insights, Search History and Export are rows under Me → History, below Location History. Insights opens on Month; its Week/Month/Year/All picker charts distance per day/week/month/year | Assumed, to confirm |
| 2026-12-04 | History playback range: pick a day, then From/To times on it. A To earlier than From runs into the next day. Multi-day ranges live in Export, not playback | Assumed, to confirm |
| 2026-12-04 | Visits, smart places and predictions come from segmenting the recorded history (stays: within 100 m for 10+ min), not CLVisit. CLVisit would need a second monitoring mode in LocationService and gives nothing the history doesn't already have | Assumed, to confirm |
| 2026-12-04 | Smart places suggest places visited on 3+ different days in the last 30 (days, not stays, so a single hotel weekend isn't suggested), up to 3, outside saved places. Swipe to hide; hidden spots are kept in UserDefaults | Assumed, to confirm |
| 2026-12-04 | Flight detection thresholds: speed above 70 m/s, altitude above 3 km while faster than 50 m/s, or a jump of more than 150 km between consecutive samples within 6 hours at an average above 25 m/s (fast enough to rule out most drives with the phone off). Airports come from MKLocalSearch; no flight numbers | Assumed, to confirm |
| 2026-12-04 | Stay names and cities come from Apple's reverse geocoder (MKReverseGeocodingRequest), which sends the stay's coordinates to Apple, as Maps does. Results are cached on this iPhone only (Caches/PanoptesPlaceNames.json) and cleared by Delete All History | Assumed, to confirm |
| 2026-12-04 | Debug "Generate Sample History" (Insights) marks seeded samples with `horizontalAccuracy == 7.654321` instead of a schema change, and "Delete Sample History" deletes by that marker. If iCloud sync is on in a debug build, seeded samples sync like real ones | Assumed, to confirm |
| 2026-12-04 | Server-side pieces of phase 2 are specified in [docs/API.md](../docs/API.md) (Phase 2 section) and simulated by `DemoBackend` | Assumed |
| 2026-12-04 | Temporary links are web pages hosted by the server at `https://panoptes.kyro.dog/s/<code>` (lengths 1 h, 8 h, 24 h, 7 days) | Assumed, to confirm |
| 2026-12-04 | Location requests are answered automatically when the recipient already shares with the requester; otherwise they get a notification with a Send My Location button | Assumed, to confirm |
| 2026-12-04 | Find Nearby exchanges NearbyInteraction tokens only between people who already share with each other, and falls back to GPS bearing + compass | Assumed, to confirm |
| 2026-12-04 | Weather falls back to api.weather.gov when WeatherKit isn't available (capability not yet enabled on the App ID) | Assumed |
| 2026-12-04 | SOS: 3-second hold to start, "I'm Safe" with confirmation to end. SOS contacts default to everyone you share with | Assumed, to confirm |
| 2026-12-04 | Emergency information and SOS phone contacts are stored in the Keychain on this device only | Assumed |
| 2026-12-04 | Crash detection is off by default and labeled Experimental. Thresholds: > 4 g impact while driving, then speed < 1.5 m/s, then a 30 s countdown before alerting | Assumed, to confirm |
| 2026-12-04 | Low battery alert at 10 % and unplugged, at most once every 6 hours | Assumed, to confirm |
| 2026-12-04 | Safe Trip events: deviation > 400 m from the route, stationary 10 min within 50 m, late after the larger of 10 min and 25 % of the trip, arrival within 100 m | Assumed, to confirm |
| 2026-12-04 | Virginia Tech data comes straight from the university's public endpoints, read by the app with no key: hours (`apps.students.vt.edu/{hours,rshours,schours}/Api/NonRestricted/UnitsOpenOnDay/Date/…`), menus (`foodpro.students.vt.edu/menus/API/MenuAtLocation.aspx`), libraries (LibCal `api3.libcal.com/api_hours_today.php?iid=3029`), buildings and parking (`arcgis-central.gis.vt.edu/…/vtcampusmap` FeatureServers). None is documented for outside use and none has a license. `apps.students.vt.edu`'s robots.txt allows general clients but blocks AI crawlers; routing these through the owner's server later is the fallback | Assumed, to confirm |
| 2026-12-04 | Campus features live in a "Virginia Tech" section of the Places tab (shown within 50 km of campus or when location is unknown) and a Parking Lots toggle in the map layers menu. No new tab | Assumed, to confirm |
| 2026-12-04 | Rec center occupancy isn't shown: it's only on a web page that disallows automated access | Assumed |

## Security, accounts and delivery

Full design: [docs/SECURITY.md](../docs/SECURITY.md).

| Date | Decision | By |
|---|---|---|
| 2026-12-04 | Encryption: post-quantum TLS (X25519MLKEM768 at the edge) plus end-to-end encryption of all content. The server routes ciphertext and never sees locations, places, messages or audio | Owner ("PQ TLS + end-to-end") |
| 2026-12-04 | E2EE primitives, all CryptoKit: X-Wing (ML-KEM-768 + X25519) HPKE to wrap per-sender epoch keys for each recipient device; ML-DSA-65 + Ed25519 hybrid signatures (both must verify) on key bundles and grants; AES-256-GCM per message with an Ed25519 signature. ML-DSA key in the Secure Enclave when available | Assumed |
| 2026-12-04 | Keys are trusted on first use, key changes are shown in Me → Encryption, and a 60-digit security code per contact can be compared and marked verified | Assumed |
| 2026-12-04 | Push banners name only the sender and the kind of event ("Alex sent a location"); content stays sealed | Owner |
| 2026-12-04 | Temporary links carry their key after `#` in the URL, so the server only hosts ciphertext and the viewer page decrypts with WebCrypto | Owner |
| 2026-12-04 | Cloudflare: TLS 1.3 on (1.2 still allowed zone-wide), SSL mode Full (strict). Recommended: TLS 1.3 minimum for panoptes.kyro.dog | Owner (settings), assumed (recommendation) |
| 2026-12-04 | The app asks Aegis for audience-bound tokens with RFC 8707 resource indicators: one for `https://panoptes.kyro.dog`, one for the Aegis account API | Assumed |
| 2026-12-04 | Aegis is the source of truth for name, username, bio and photo. The app reads and edits them through Aegis's account API (`/api/account`, scope `profile:write`), never through the Panoptes server | Owner |
| 2026-12-04 | Source in a private GitHub repo, `kyrofx/panoptes`, pushed at the owner's request on 2026-12-04 | Owner |
| 2026-12-04 | CI with plain `xcodebuild` and an App Store Connect API key (no fastlane): build and test on every push and PR, CodeQL, Dependabot for Actions; tagged releases archive, upload to TestFlight and can submit for review | Owner |
| 2026-12-05 | Export compliance: `ITSAppUsesNonExemptEncryption` is `false`. The app uses only Apple's built-in encryption (CryptoKit, system TLS). With `true`, App Store Connect rejects uploads that have no `ITSEncryptionExportComplianceCode` | Owner |
| 2026-12-05 | No location pill in the status bar / Dynamic Island while Panoptes is closed, when the user allows Always. With only When In Use, iOS needs the background activity session that shows it, so it stays (superseded 2026-12-06) | Owner |
| 2026-12-05 | Ride progress (stops left, time until the stop, "Your stop is next") shows in the ride row, on Your Ride, and as a Live Activity on the Lock Screen and Dynamic Island. The activity starts when the get-off reminder is set and ends with it | Owner |
| 2026-12-05 | Go on a transit option in Route Options also sets the get-off reminder for its drop-off stop | Assumed, to confirm |
| 2026-12-05 | Public TestFlight: an external "Public" group with an open link, and every main build goes to it and to Beta App Review automatically | Owner |
| 2026-12-06 | Nothing in the status bar pill or Dynamic Island while Panoptes is closed and no ride or Live Activity is running ("I do not want any of these on my thing when i do not have the app open"). With only When In Use, location stops when Panoptes closes, except during a bus ride, SOS or a shared ETA or trip; sharing while closed needs Always | Owner |
| 2026-12-06 | The Push to Talk system channel is joined only while Panoptes is open, so iOS shows no Talk indicator while it's closed. Then there's no talking from the Lock Screen, and incoming talk arrives as an "X is talking" notification | Owner |
| 2026-12-06 | Closed-app tracking is "Balanced": ~100 m accuracy in 50 m steps, stopped by our own stillness check after 2 minutes without movement (1 minute on low power), not iOS's automatic pause. Significant-change wakeups that show movement, and place arrivals and departures, restart it. Full accuracy while open, on a bus ride or get-off reminder, in SOS, while sharing an ETA or trip, and while driving | Owner |
| 2026-12-06 | A get-off reminder that never fired expires after 90 minutes (was 3 hours), since it keeps full-accuracy location running | Assumed, to confirm |
