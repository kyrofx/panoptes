# Panoptes server API (v1)

The contract the iOS app expects from your server. The app's client is
[`LiveBackend.swift`](../Panoptes/Network/LiveBackend.swift); wire types are in
[`APIModels.swift`](../Panoptes/Network/APIModels.swift).

- Base URL: `AppConfig.apiBaseURL` (default `https://panoptes.kyro.dog/v1`)
- JSON everywhere, **camelCase** keys, dates as **ISO 8601** strings (`2026-12-04T19:11:42.123Z`; offsets like `-05:00` are accepted too)
- Errors: non-2xx status with an optional body `{"error": "Human-readable message"}`. The app shows `error` to the user.

## Authentication

Every request (REST and WebSocket upgrade) carries an Aegis access token and the caller's device key ID:

```
Authorization: Bearer <access_token>
Panoptes-Key-Id: <base64 keyId of the calling device>
```

The app asks Aegis for a token whose audience is this API (resource indicator `https://panoptes.kyro.dog`). Access tokens are JWTs. Verify every one locally:

- signature against `https://auth.kyro.dog/jwks` (cache the set, refetch on an unknown `kid`); accept only the algorithms Aegis signs with, never `none` or `HS*`
- `iss` is exactly `https://auth.kyro.dog`
- `aud` contains `https://panoptes.kyro.dog`; reject tokens minted for any other audience (including Aegis's own account API)
- `client_id` (or `azp`) is the Panoptes client ID
- `exp` / `nbf` with at most 60 s leeway

`sub` is the user ID. Return `401` for a bad or expired token; the app refreshes once and retries.

Names and avatars come from Aegis, never from the app: look them up with an Aegis API key that has the `user:read` scope and cache them briefly. A user changes them in the app through Aegis's account API, not through this server.

`Panoptes-Key-Id` must name a key bundle the caller published (`PUT /devices/{deviceId}/keys`) under the same `sub`. Use it to route grants and key requests to the right device. Reject the request with `403` if it names another user's key.

## End-to-end encryption

Locations, places, pings, ETAs, SOS and trip details, alerts, nearby tokens and talk audio are encrypted on the phone. **The server never sees them in plaintext and never has the keys.** It stores and relays opaque `Sealed` values and the routing metadata next to them. The full design and threat model are in [SECURITY.md](SECURITY.md); this section is the wire contract.

Binary fields are standard base64 strings in JSON. Times inside the crypto layer are integer milliseconds since 1970 (`Int64`), so they hash identically on every platform.

### Keys

Each device has its own keys, generated on the device and never exported:

- **X-Wing** (ML-KEM-768 + X25519) for receiving keys, via HPKE `XWingMLKEM768X25519_SHA256_AES_GCM_256`
- **ML-DSA-65** plus **Ed25519** for signing (ML-DSA-65 lives in the Secure Enclave where the device has one)

```jsonc
// DeviceKeyBundle: PUT /devices/{deviceId}/keys, returned by GET /keys
{
  "v": 1,
  "userId": "user-sub",            // MUST equal the token's sub; reject otherwise
  "keyId": "base64 16 bytes",      // SHA-256 over the three public keys, truncated; the client checks it
  "kem": "base64 X-Wing public key (1216 bytes)",
  "mldsa65": "base64 ML-DSA-65 public key (1952 bytes)",
  "ed25519": "base64 32 bytes",
  "createdAt": 1764875502123,
  "signature": { "ed25519": "base64", "mldsa65": "base64" }   // self-signature over all of the above
}
```

### Epochs and grants

A device encrypts to an **audience**: every device of every recipient user plus the sender's own other devices. For each audience it keeps an **epoch**: a random 256-bit key used for up to 7 days or 100,000 messages. Any change to the audience (a member joins or leaves, someone adds or removes a device, sharing is paused) starts a new epoch, so removed devices can't read anything sent after.

The sender hands the epoch key to each audience device in a `GrantSet`, sealed per device with HPKE X-Wing and signed once with **both** Ed25519 and ML-DSA-65.

```jsonc
// GrantSet: POST /keys/grants (app → server), key_grant event and GET /keys/grants (server → app)
{
  "v": 1,
  "epochId": "base64 16 bytes",
  "fromUserId": "user-sub", "fromKeyId": "base64",
  "createdAt": 1764875502123,
  "audience": ["base64 keyId", "..."],           // sorted
  "grants": [{ "to": "base64 keyId", "enc": "base64 HPKE encapsulated key (1120 bytes)", "ciphertext": "base64 48 bytes" }],
  "signature": { "ed25519": "base64", "mldsa65": "base64" }
}
```

### Sealed

```jsonc
// Sealed: every encrypted payload on the wire
{
  "v": 1,
  "kind": "location" | "place_event" | "ping" | "eta" | "sos" | "trip" | "trip_event" | "alert" | "nearby_token" | "talk_start",
  "fromUserId": "user-sub", "fromKeyId": "base64",
  "epochId": "base64", "seq": 42, "sentAt": 1764875502123,
  "nonce": "base64 12 bytes",
  "ciphertext": "base64",             // AES-256-GCM; the header fields above are the associated data
  "signature": "base64 Ed25519"       // sender device's signature over header, nonce and ciphertext
}
```

Server rules for `Sealed`:

- Check `fromUserId` equals the caller's `sub` and `fromKeyId` is one of the caller's published keys. Reject otherwise.
- Store and forward it byte for byte. Never decode, re-encode or reorder its fields.
- Deliver it only to the users the request names in `audience`, and only if each one is allowed to receive it (shares a circle with the sender, is one of their safety contacts or trip watchers, or is the sender). Drop the others silently.

### Key directory endpoints

| Method | Path | Body | Response | Notes |
|---|---|---|---|---|
| PUT | `/devices/{deviceId}/keys` | `DeviceKeyBundle` | 2xx | Replaces that device's previous bundle. Push `keys_changed` `{"userId"}` to everyone who shares a circle with the caller or has them as a safety contact |
| GET | `/keys?userIds=a,b` | — | `[DeviceKeyBundle]` | Current bundles of those users. Only return users who share a circle or a safety relationship with the caller (and the caller) |
| POST | `/keys/grants` | `GrantSet` | 2xx | Check `fromUserId`/`fromKeyId` as for `Sealed`. Deliver `key_grant` to every device in `grants[].to`; keep it for `GET /keys/grants` until 30 days after `createdAt` |
| GET | `/keys/grants` | — | `[GrantSet]` | Grant sets that include the calling device (`Panoptes-Key-Id`) |
| POST | `/keys/grants/request` | `{"fromKeyId", "epochId"}` | 2xx | The caller is missing an epoch key. Relay `key_request` `{"requesterUserId", "requesterKeyId", "epochId"}` to device `fromKeyId`, at most once a minute per pair |

WebSocket server → app: `key_grant` (`GrantSet`), `key_request`, `keys_changed` (`{"userId"}`).

### Temporary links

The app adds the link key to the URL fragment: `https://panoptes.kyro.dog/s/AB12CD#k=<base64url 32 bytes>`. Browsers never send the fragment to the server. While the link is active the app uploads its latest location encrypted with that key:

```jsonc
// PUT /shares/{id}/location
{ "nonce": "base64 12 bytes", "ciphertext": "base64" }   // AES-256-GCM, associated data = UTF-8 "panoptes.v1.share" followed by the link code (CODE)
```

The viewer page fetches `GET /s/{code}/location` (no auth, rate limited, `Cache-Control: no-store`) and decrypts in the browser with WebCrypto. The plaintext is `{"name","latitude","longitude","horizontalAccuracy","timestamp"}`. A reference viewer is in [share-viewer.html](share-viewer.html), [share-viewer.js](share-viewer.js) and [share-viewer.css](share-viewer.css). Serve them from the same origin with `Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`, `Referrer-Policy: no-referrer` and no third-party scripts: anything that runs on that page can read the key.

### Transport

- TLS 1.3 only, with the hybrid post-quantum key exchange `X25519MLKEM768` enabled (iOS 26 offers it first). HSTS with `includeSubDomains`. No TLS 1.2 fallback for `panoptes.kyro.dog`.
- `wss://` only. Close the socket when the access token it was opened with expires; the app reconnects with a fresh one.
- Don't log request bodies. Logs may contain user IDs, key IDs and timestamps, nothing from inside `Sealed`.

## Types

The types in this section and in Phase 2 are the **plaintext inside `Sealed`**, unless a row says otherwise. What the server actually sends and receives is listed under each endpoint.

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
| GET | `/circles/{id}/locations` | — | `[{"userId", "sealed": Sealed}]` | Latest sealed location of each member **who is sharing** with this circle |
| POST | `/locations` | `{"deviceId", "audience": ["user-sub"], "sealed": Sealed}` | 2xx | `kind` `location`, plaintext `LocationReport`. Used in the background, when the socket is suspended |
| POST | `/events` | `{"audience", "sealed": Sealed}` | 2xx | `kind` `place_event`, plaintext `{"placeName","kind","latitude","longitude","timestamp"}`. Fan out as `place_event` `{"userId", "sealed"}` |

Keep only the **latest** sealed location per user and device. History never leaves the device: it stays in SwiftData and the user's private iCloud.

## WebSocket

`GET wss://<host>/v1/realtime` with the same `Authorization` header. The app sends a ping every 25 s and reconnects with exponential backoff (1 s → 60 s).

All messages are `{"type": "...", "data": {...}}`.

**App → server**

| type | data | Server action |
|---|---|---|
| `location` | `{"deviceId", "audience", "sealed"}` | Store as the latest location; push `location` `{"userId", "sealed"}` to every audience member who is in a circle where the sender `isSharing` |

**Server → app**

| type | data |
|---|---|
| `location` | `{"userId", "sealed"}` |
| `place_event` | `{"userId", "sealed"}` |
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
  "apnsEnvironment": "development" | "production", "keyId": "base64" }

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

// SafetyAlert (server → app). Outer fields are plaintext; details travel in "sealed"
// (kind sos, trip, trip_event or alert, from the user the alert is about).
// Alerts the server raises itself (check_in_missed, offline, sos_ended, a server-side trip_late) have no "sealed".
{ "id": "a_1", "kind": "sos" | "sos_ended" | "check_in_missed" | "low_battery" | "offline" | "crash"
        | "trip_started" | "trip_deviation" | "trip_stationary" | "trip_late" | "trip_arrived" | "trip_ended",
  "userId": "user-sub", "refId": "sos/check-in/trip id"?, "timestamp", "sealed": Sealed? }

// WireTrip (server → app)
{ "id": "t_1", "userId", "expectedArrival", "watchers", "status": "active" | "arrived" | "ended", "startedAt", "sealed": Sealed }

// WireTalkAudio: one 20–100 ms PCM frame, AES-256-GCM with the session key from talk_start;
// associated data = "panoptes.v1.talk" + sessionId + seq
{ "sessionId", "seq": 0, "nonce": "base64 12 bytes", "ciphertext": "base64" }

// AccessLogEntry
{ "id", "viewerId"?, "viewerName": "Alex Rivera" | "Link viewer", "kind": "viewed" | "link_opened" | "requested", "circleId"?, "timestamp" }

// TemporaryShare
{ "id": "s_1", "url": "https://panoptes.kyro.dog/s/AB12CD", "createdAt": "…", "expiresAt": "…" }

// NearbyToken (server → app); NIDiscoveryToken archived with NSKeyedArchiver, base64 in JSON
{ "fromUserId": "user-sub", "token": "base64…" }

// Push to Talk (plaintext shapes; on the wire see the WebSocket table)
// TalkStart { "sessionId", "fromUserId", "circleId"?, "toUserIds"?: [...], "sampleRate": 16000 }
//   sealed as kind talk_start: { "sampleRate", "sessionKey": "base64 32 bytes" }
// TalkAudio { "sessionId", "seq": 0, "pcm": "base64 of 16-bit little-endian mono PCM" } → WireTalkAudio
// TalkEnd   { "sessionId" }
```

### Phase 2 REST

| Method | Path | Body | Response | Notes |
|---|---|---|---|---|
| PUT | `/devices/{deviceId}` | `DeviceRegistration` | 2xx | Sent at every session start and whenever a token changes. Includes `keyId` |
| GET | `/devices` | — | `[UserDevice]` | The caller's own devices. `location` is replaced by `sealedLocation` (the device's latest `Sealed` location, or null) |
| POST | `/devices/{deviceId}/find` | — | 2xx | Send that device a `find_device` silent push (and socket message if connected) |
| POST | `/pings` | `{"to": Recipient, "audience", "sealed"}` | 2xx | `kind` `ping`, plaintext `{"latitude","longitude","label"?,"message"?}`. Deliver `ping` `{"id","fromUserId","timestamp","sealed"}`. Don't store it |
| POST | `/requests` | `{"kind": "location" \| "eta", "userId"}` | 2xx | Deliver `request`. For `location`, also send a `location_request` silent push |
| POST | `/etas` | `{"to", "audience", "sealed"}` | `{"id","updatedAt"}` | `kind` `eta`, plaintext `ETAShareRequest` without `to`. Deliver `eta` `{"id","userId","updatedAt","sealed"}` |
| PATCH | `/etas/{id}` | `{"audience", "sealed"}` | 2xx | Re-deliver `eta` with the new sealed value |
| DELETE | `/etas/{id}` | — | 2xx | Deliver `eta_ended` `{"id"}` |
| PUT | `/safety` | `SafetyPreferences` | 2xx | Empty `contacts` means everyone the caller shares with |
| POST | `/sos` | `{"contacts", "audience", "sealed"}` | `{"id"}` | `kind` `sos`, plaintext `SOSRequest` without `contacts`. Push `safety_alert` kind `sos` with the `sealed` to contacts. While active the app adds the contacts to its location audience, so forward its `location` to them **even if sharing is paused** |
| POST | `/sos/{id}/end` | — | 2xx | `safety_alert` kind `sos_ended` |
| POST | `/checkins` | `CheckInRequest` | `CheckIn` | At `deadline` without a confirm: `safety_alert` kind `check_in_missed` |
| POST | `/checkins/{id}/confirm` | — | 2xx | |
| POST | `/trips` | `{"expectedArrival", "watchers", "audience", "sealed"}` | `WireTrip` | `kind` `trip`, plaintext `TripRequest`. `expectedArrival` stays plaintext so the server can raise `trip_late` if the phone goes silent. `safety_alert` kind `trip_started` and `trip` (`WireTrip`) to watchers |
| PATCH | `/trips/{id}` | `{"expectedArrival"}` | 2xx | Plaintext; deadline only |
| POST | `/trips/{id}/events` | `{"kind", "audience", "sealed"}` | 2xx | `kind` `trip_event`, plaintext `TripEventReport`. Map the outer `kind` to `trip_deviation`, `trip_stationary`, `trip_late`, `trip_arrived`, `trip_ended` alerts carrying the `sealed` |
| POST | `/alerts` | `{"kind", "audience", "sealed"}` | 2xx | `kind` `alert`, plaintext `AlertReport`. `low_battery` / `crash` alert to the caller's safety contacts carrying the `sealed` |
| GET | `/access-log` | — | `[AccessLogEntry]` | Newest first; last 30 days is enough |
| POST | `/shares` | `{"expiresAt"}` | `TemporaryShare` | Host the viewer page at `url` until `expiresAt`. See [Temporary links](#temporary-links) |
| PUT | `/shares/{id}/location` | `{"nonce","ciphertext"}` | 2xx | Latest location encrypted with the link key; keep only the newest |
| GET | `/shares` | — | `[TemporaryShare]` | Unexpired links |
| DELETE | `/shares/{id}` | — | 2xx | Revoke now |
| POST | `/nearby/tokens` | `{"toUserId", "audience", "sealed"}` | 2xx | `kind` `nearby_token`, plaintext `{"token"}`. Deliver `nearby_token` `{"fromUserId","sealed"}` to `toUserId` only if both share with each other |
| GET | `/talk/{sessionId}/audio` | — | `{"start": talk_start data or null, "frames": [WireTalkAudio]}` | Buffered encrypted audio for a session, for a device woken by a Push to Talk push. Include the sealed `talk_start` so the device can get the session key |

**Connectivity alerts** are server-side: if a device with `connectivityAlerts` on stops reporting while it was last seen moving or with battery above 20 %, send `safety_alert` kind `offline` after a timeout you choose (30 min suggested).

### Phase 2 WebSocket

**App → server**

| type | data | Server action |
|---|---|---|
| `talk_start` | `{"sessionId", "circleId"?, "toUserIds"?, "audience", "sealed"}` | Relay (adding `fromUserId`) to `toUserIds` or every member of `circleId`. Also send each recipient's `pttToken` a Push to Talk push (below) |
| `talk_audio` | `WireTalkAudio` | Relay; buffer for `GET /talk/{id}/audio` for a minute |
| `talk_end` | `TalkEnd` | Relay |

**Server → app**

| type | data |
|---|---|
| `ping` | `{"id", "fromUserId", "timestamp", "sealed"}` |
| `request` | `UserRequest` (plaintext, no content) |
| `eta` | `{"id", "userId", "updatedAt", "sealed"}` (new or updated) |
| `eta_ended` | `{"id"}` |
| `safety_alert` | `SafetyAlert` |
| `trip` | `WireTrip` |
| `nearby_token` | `{"fromUserId", "sealed"}` |
| `talk_start` / `talk_audio` / `talk_end` | as above, with `fromUserId` set by the server |
| `find_device` | `{}` |
| `key_grant` / `key_request` / `keys_changed` | see [Key directory endpoints](#key-directory-endpoints) |

### APNs

Use the token-based APNs API with topic `dog.kyro.panoptes` (Push to Talk: `dog.kyro.panoptes.voip-ptt`, push type `pushtotalk`, priority 10).

- **Silent pushes** (`"aps": {"content-available": 1}`, push type `background`) with top-level string keys:
  - `{"type": "location_request", "userId": "<requester>"}`: the app wakes and reports a fresh fix.
  - `{"type": "find_device"}`: the app posts a time-sensitive notification and reports a fresh fix.
- **Visible pushes** for socket events when the app is closed. The server can't read the content, so a banner names the sender and the kind of event only ("Sam sent you a ping", "Sam started an SOS"), never a place, address or message. Set `aps.category` so the app's actions work, and put `userId` (and `pingId` for pings) at the top level:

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
