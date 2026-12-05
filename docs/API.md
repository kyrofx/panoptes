# Panoptes server API (v1)

The contract the iOS app expects from your server. The app's client is
[`LiveBackend.swift`](../Panoptes/Network/LiveBackend.swift); wire types are in
[`APIModels.swift`](../Panoptes/Network/APIModels.swift).

- Base URL: `AppConfig.apiBaseURL` (default `https://panoptes.kyro.dog/v1`)
- JSON everywhere, **camelCase** keys, dates as **ISO 8601** strings (`2026-12-04T19:11:42.123Z`; offsets like `-05:00` are accepted too)
- Errors: non-2xx status with an optional body `{"error": "Human-readable message"}`. The app shows `error` to the user.

## Authentication

Every request (REST and WebSocket upgrade) carries an Aegis access token:

```
Authorization: Bearer <access_token>
```

Validate it against Aegis (`https://auth.kyro.dog`):

- If access tokens are JWTs (Aegis configured with a resource indicator), verify the signature with `https://auth.kyro.dog/jwks`, then check `iss`, `aud` and `exp`.
- If they are opaque, call `POST https://auth.kyro.dog/token/introspection`.

Either way, `sub` is the user ID. Return `401` for a bad or expired token; the app refreshes once and retries.

## Types

```jsonc
// Member
{ "id": "user-sub", "name": "Alex Rivera", "avatarURL": "https://…/a.jpg" /* or null */, "role": "owner" | "member", "isSharing": true }

// SharingCircle
{ "id": "c_123", "name": "Roommates", "ownerId": "user-sub", "members": [Member], "isSharing": true /* the CALLER's sharing state in this circle */ }

// LocationReport (sent by the app)
{
  "latitude": 37.2296, "longitude": -80.4139,
  "altitude": 634.2,            // optional, meters
  "horizontalAccuracy": 8.0,    // meters
  "verticalAccuracy": 4.0,      // optional
  "speed": 1.4,                 // optional, m/s
  "course": 270.0,              // optional, degrees from north
  "floor": 2,                   // optional
  "timestamp": "2026-12-04T19:11:42.123Z",
  "batteryLevel": 0.82,         // optional, 0–1
  "batteryState": "unknown" | "unplugged" | "charging" | "full",
  "activity": "stationary" | "walking" | "running" | "cycling" | "automotive" | "transit" | "unknown",
  "deviceId": "UUID", "deviceName": "iPhone"
}

// MemberLocation (sent by the server)
{ "userId": "user-sub", "location": LocationReport }

// Invite
{ "code": "KX7P2Q", "url": "dog.kyro.panoptes://join/KX7P2Q", "circleId": "c_123", "expiresAt": "…" }

// PlaceEvent (server → app)
{ "userId": "user-sub", "placeName": "Home", "kind": "arrived" | "departed", "timestamp": "…" }
```

## REST

| Method | Path | Body | Response | Notes |
|---|---|---|---|---|
| GET | `/circles` | — | `[SharingCircle]` | Circles the caller belongs to |
| POST | `/circles` | `{"name"}` | `SharingCircle` | Caller becomes owner |
| PATCH | `/circles/{id}` | `{"name"}` | `SharingCircle` | Owner only |
| POST | `/circles/{id}/leave` | — | 2xx | If the owner leaves, delete the circle |
| POST | `/circles/{id}/invites` | — | `Invite` | 6 chars from `ABCDEFGHJKLMNPQRSTUVWXYZ23456789`, suggest a 7-day expiry |
| POST | `/invites/{code}/accept` | — | `SharingCircle` | Code is case-insensitive; `404` with `error` if invalid/expired |
| DELETE | `/circles/{id}/members/{userId}` | — | 2xx | Owner only |
| PUT | `/circles/{id}/sharing` | `{"enabled": bool}` | 2xx | Caller pauses/resumes sharing with this circle |
| GET | `/circles/{id}/locations` | — | `[MemberLocation]` | Latest location of each member **who is sharing** with this circle |
| POST | `/locations` | `LocationReport` | 2xx | Used in the background, when the socket is suspended |
| POST | `/events` | `{"placeName","kind","latitude","longitude","timestamp"}` | 2xx | Fan out as `place_event` to circles the caller shares with |

Keep only the **latest** location per user and device. History never leaves the device: it stays in SwiftData and the user's private iCloud.

## WebSocket

`GET wss://<host>/v1/realtime` with the same `Authorization` header. The app sends a ping every 25 s and reconnects with exponential backoff (1 s → 60 s).

All messages are `{"type": "...", "data": {...}}`.

**App → server**

| type | data | Server action |
|---|---|---|
| `location` | `LocationReport` | Store as the latest location; push `location` to every member of every circle where the sender `isSharing` |

**Server → app**

| type | data |
|---|---|
| `location` | `MemberLocation` |
| `place_event` | `PlaceEvent` |
| `circle_updated` | `SharingCircle` (also sent on join/leave/rename/member change) |
| `circle_removed` | `{"id": "c_123"}` |

Subscribe each connection to all of the user's circles on connect. Never send a user's location to a circle where they've paused sharing.

## Invite links

Invite URLs use `dog.kyro.panoptes://join/<CODE>` today. A universal link (for example `https://panoptes.kyro.dog/join/<CODE>`) can replace it later; that needs an `apple-app-site-association` file on the server.

## Phase 2

Everything below is called by the app today. In demo mode
[`DemoBackend.swift`](../Panoptes/Network/DemoBackend.swift) simulates the replies. Wire types are in
[`APIModels+Phase2.swift`](../Panoptes/Network/APIModels+Phase2.swift).

### Phase 2 types

```jsonc
// Recipient: exactly one of the two
{ "userId": "user-sub" } | { "circleId": "c_123" }

// DeviceRegistration (PUT /devices/{deviceId})
{ "name": "Kyro's iPhone", "model": "iPhone", "platform": "ios", "appVersion": "1.0",
  "apnsToken": "hex…" /* or null */, "pttToken": "hex…" /* Push to Talk token, or null */,
  "apnsEnvironment": "development" | "production" }

// UserDevice
{ "id": "UUID", "name": "iPad", "model": "iPad", "lastSeen": "…" /* or null */, "location": LocationReport /* or null */ }

// Ping (server → app); the app sends PingRequest = { "to": Recipient, "latitude", "longitude", "label"?, "message"? }
{ "id": "p_1", "fromUserId": "user-sub", "latitude": 37.23, "longitude": -80.42, "label": "Turner Place", "message": "Meet here", "timestamp": "…" }

// UserRequest (server → app)
{ "id": "r_1", "kind": "location" | "eta", "fromUserId": "user-sub", "timestamp": "…" }

// ETAShare (server → app); the app sends ETAShareRequest = everything except id, userId, updatedAt, plus "to": Recipient
{ "id": "e_1", "userId": "user-sub", "destinationName": "Home", "latitude": 37.2, "longitude": -80.4,
  "expectedArrival": "…", "mode": "walking" | "driving" | "cycling" | "transit", "updatedAt": "…" }

// EmergencyInfo (all strings, any may be empty)
{ "fullName", "dateOfBirth", "bloodType", "allergies", "medications", "conditions", "notes" }

// SafetyPreferences (PUT /safety)
{ "contacts": ["user-sub"], "lowBatteryAlerts": true, "connectivityAlerts": true }

// SOSRequest (POST /sos)
{ "latitude", "longitude", "horizontalAccuracy", "timestamp", "contacts": ["user-sub"], "emergencyInfo": EmergencyInfo /* only if the user opted in */ }

// CheckInRequest → CheckIn
{ "deadline": "…", "contacts": ["user-sub"], "tripId": "t_1" /* optional */ }
{ "id": "k_1", "deadline": "…", "contacts": [...], "status": "active" | "confirmed" | "missed" | "cancelled" }

// TripRequest → Trip
{ "destinationName", "latitude", "longitude", "expectedArrival", "mode", "watchers": ["user-sub"] }
{ "id": "t_1", "userId", "destinationName", "latitude", "longitude", "expectedArrival", "mode", "watchers", "status": "active" | "arrived" | "ended", "startedAt" }

// TripEventReport (POST /trips/{id}/events)
{ "kind": "deviation" | "stationary" | "late" | "arrived" | "ended", "latitude", "longitude", "timestamp" }

// AlertReport (POST /alerts): alerts the phone detects itself
{ "kind": "low_battery" | "crash", "latitude"?, "longitude"?, "batteryLevel"?, "timestamp" }

// SafetyAlert (server → app)
{ "id": "a_1", "kind": "sos" | "sos_ended" | "check_in_missed" | "low_battery" | "offline" | "crash"
        | "trip_started" | "trip_deviation" | "trip_stationary" | "trip_late" | "trip_arrived" | "trip_ended",
  "userId": "user-sub", "latitude"?, "longitude"?, "batteryLevel"?, "emergencyInfo"?,
  "refId": "sos/check-in/trip id"?, "destinationName"?, "timestamp" }

// AccessLogEntry
{ "id", "viewerId"?, "viewerName": "Alex Rivera" | "Link viewer", "kind": "viewed" | "link_opened" | "requested", "circleId"?, "timestamp" }

// TemporaryShare
{ "id": "s_1", "url": "https://panoptes.kyro.dog/s/AB12CD", "createdAt": "…", "expiresAt": "…" }

// NearbyToken (server → app); NIDiscoveryToken archived with NSKeyedArchiver, base64 in JSON
{ "fromUserId": "user-sub", "token": "base64…" }

// Push to Talk
// TalkStart { "sessionId", "fromUserId", "circleId"?, "toUserIds"?: [...], "sampleRate": 16000 }
// TalkAudio { "sessionId", "seq": 0, "pcm": "base64 of 16-bit little-endian mono PCM" }
// TalkEnd   { "sessionId" }
```

### Phase 2 REST

| Method | Path | Body | Response | Notes |
|---|---|---|---|---|
| PUT | `/devices/{deviceId}` | `DeviceRegistration` | 2xx | Sent at every session start and whenever a token changes |
| GET | `/devices` | — | `[UserDevice]` | The caller's own devices |
| POST | `/devices/{deviceId}/find` | — | 2xx | Send that device a `find_device` silent push (and socket message if connected) |
| POST | `/pings` | `PingRequest` | 2xx | Deliver `ping` to the recipient(s). Don't store it |
| POST | `/requests` | `{"kind": "location" \| "eta", "userId"}` | 2xx | Deliver `request`. For `location`, also send a `location_request` silent push |
| POST | `/etas` | `ETAShareRequest` | `ETAShare` | Deliver `eta` to the recipient(s) |
| PATCH | `/etas/{id}` | `{"expectedArrival"}` | 2xx | Re-deliver `eta` with the new time |
| DELETE | `/etas/{id}` | — | 2xx | Deliver `eta_ended` `{"id"}` |
| PUT | `/safety` | `SafetyPreferences` | 2xx | Empty `contacts` means everyone the caller shares with |
| POST | `/sos` | `SOSRequest` | `{"id"}` | Push `safety_alert` kind `sos` to contacts. While active, forward the sender's `location` to the contacts **even if sharing is paused** |
| POST | `/sos/{id}/end` | — | 2xx | `safety_alert` kind `sos_ended` |
| POST | `/checkins` | `CheckInRequest` | `CheckIn` | At `deadline` without a confirm: `safety_alert` kind `check_in_missed` |
| POST | `/checkins/{id}/confirm` | — | 2xx | |
| POST | `/trips` | `TripRequest` | `Trip` | `safety_alert` kind `trip_started` to watchers; `trip` to watchers |
| PATCH | `/trips/{id}` | `{"expectedArrival"}` | 2xx | |
| POST | `/trips/{id}/events` | `TripEventReport` | 2xx | Map to `trip_deviation`, `trip_stationary`, `trip_late`, `trip_arrived`, `trip_ended` alerts |
| POST | `/alerts` | `AlertReport` | 2xx | `low_battery` / `crash` alert to the caller's safety contacts |
| GET | `/access-log` | — | `[AccessLogEntry]` | Newest first; last 30 days is enough |
| POST | `/shares` | `{"expiresAt"}` | `TemporaryShare` | Host a small read-only web page at `url` showing the caller's latest location until `expiresAt` |
| GET | `/shares` | — | `[TemporaryShare]` | Unexpired links |
| DELETE | `/shares/{id}` | — | 2xx | Revoke now |
| POST | `/nearby/tokens` | `{"toUserId", "token"}` | 2xx | Deliver `nearby_token` to `toUserId` only if both share with each other |
| GET | `/talk/{sessionId}/audio` | — | `[TalkAudio]` | Buffered audio for a session, for a device woken by a Push to Talk push |

**Connectivity alerts** are server-side: if a device with `connectivityAlerts` on stops reporting while it was last seen moving or with battery above 20 %, send `safety_alert` kind `offline` after a timeout you choose (30 min suggested).

### Phase 2 WebSocket

**App → server**

| type | data | Server action |
|---|---|---|
| `talk_start` | `TalkStart` | Relay to `toUserIds` or every member of `circleId`. Also send each recipient's `pttToken` a Push to Talk push (below) |
| `talk_audio` | `TalkAudio` | Relay; buffer for `GET /talk/{id}/audio` for a minute |
| `talk_end` | `TalkEnd` | Relay |

**Server → app**

| type | data |
|---|---|
| `ping` | `Ping` |
| `request` | `UserRequest` |
| `eta` | `ETAShare` (new or updated) |
| `eta_ended` | `{"id"}` |
| `safety_alert` | `SafetyAlert` |
| `trip` | `Trip` |
| `nearby_token` | `NearbyToken` |
| `talk_start` / `talk_audio` / `talk_end` | as above, with `fromUserId` set by the server |
| `find_device` | `{}` |

### APNs

Use the token-based APNs API with topic `dog.kyro.panoptes` (Push to Talk: `dog.kyro.panoptes.voip-ptt`, push type `pushtotalk`, priority 10).

- **Silent pushes** (`"aps": {"content-available": 1}`, push type `background`) with top-level string keys:
  - `{"type": "location_request", "userId": "<requester>"}`: the app wakes and reports a fresh fix.
  - `{"type": "find_device"}`: the app posts a time-sensitive notification and reports a fresh fix.
- **Visible pushes** for socket events when the app is closed. Set `aps.category` so the app's actions work, and put `userId` (and `pingId` for pings) at the top level:

  | Event | `aps.category` | Notes |
  |---|---|---|
  | location request | `LOCATION_REQUEST` | Has a "Send My Location" action |
  | ETA request | `ETA_REQUEST` | Opens the Share ETA sheet |
  | ping | `PING` | |
  | ETA | `ETA` | |
  | safety alert | `SAFETY_ALERT` | Use `"interruption-level": "time-sensitive"`; for `sos` and `crash` use `critical` only if you get the entitlement |
  | talk | `TALK` | Only if Push to Talk isn't available |

- **Push to Talk pushes** carry `{"sessionId", "fromUserId", "fromName"}` at the top level. Without `sessionId` and `fromUserId` the app leaves the channel.

## Not built yet

Universal links, convoy mode, proximity voice beyond the walkie-talkie.
