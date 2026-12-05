# Panoptes server

The relay and key directory for KyroNET Panoptes. It implements the contract in
[docs/API.md](../docs/API.md) for the iOS app (`Panoptes/Network/LiveBackend.swift`).

The server **never decrypts**. Locations, pings, ETAs, safety details, nearby tokens and talk
audio arrive as end-to-end encrypted `Sealed` envelopes. The server checks their shape, size and
claimed sender, stores what API.md says to keep, and forwards them unchanged. It holds no keys
that could open them. Public key bundles are stored as published, and grant sets are stored and
routed as opaque blobs.

- TypeScript, Node.js 26 (ESM), Express 5, zod, jose, ws, better-sqlite3
- SQLite in WAL mode with migrations in code (`src/db.ts`)
- One process holds every WebSocket and fans out in memory, so **run a single instance** (see
  [Scaling](#scaling))

## Run locally

```sh
cd server
npm ci --ignore-scripts
npm run build
OIDC_CLIENT_IDS=<panoptes client id> DATABASE_PATH=./panoptes.db VIEWER_DIR=../docs npm start
```

Checks:

```sh
npm run typecheck   # tsc --noEmit over src and test
npm test            # compiles, then node --test (about 12 s)
```

The tests start the real server against a fake Aegis (discovery, JWKS and the user API) and a
fake APNs (cleartext HTTP/2). They use real WebSockets, a temporary SQLite file and a
controllable clock.

## Configuration

Everything comes from environment variables. Settings that would weaken authentication don't
fall back to a permissive default; the server refuses to start instead.

| Variable | Default | Notes |
|---|---|---|
| `OIDC_CLIENT_IDS` | **required** | Comma-separated Aegis client IDs whose tokens are accepted (`client_id`, or `azp` if absent). The server won't start without it |
| `PORT` | `8080` | |
| `DATABASE_PATH` | `/data/panoptes.db` | SQLite file. `-wal` and `-shm` files sit next to it |
| `PUBLIC_BASE_URL` | `https://panoptes.kyro.dog` | Origin used in share-link URLs and for the WebSocket `Origin` check |
| `OIDC_ISSUER` | `https://auth.kyro.dog` | Must equal the token `iss` exactly. Discovery is `<issuer>/.well-known/openid-configuration`. HTTPS only (HTTP is allowed on loopback, for tests) |
| `OIDC_AUDIENCE` | `https://panoptes.kyro.dog` | Must appear in the token's `aud` |
| `OIDC_ALGORITHMS` | `RS256` | Allowlist. Only asymmetric algorithms are accepted; `none` and `HS*` are refused at startup |
| `OIDC_CLOCK_TOLERANCE_SECONDS` | `30` | Leeway for `exp`/`nbf`/`iat`, 0–60 |
| `OIDC_MAX_TOKEN_AGE_SECONDS` | `86400` | Rejects tokens whose `iat` is older than this, whatever their `exp` |
| `AEGIS_API_URL` | `OIDC_ISSUER` | Base URL of the Aegis user API |
| `AEGIS_API_KEY` | unset | **Secret.** Aegis API key with the `user:read` scope, used to look up member names and avatars. Without it, names show as "Panoptes user" (a warning is logged at startup) |
| `APNS_KEY_ID` | unset | 10-character key ID of the APNs auth key |
| `APNS_TEAM_ID` | unset | 10-character Apple team ID |
| `APNS_KEY_P8` | unset | **Secret.** The `.p8` key, base64-encoded (`base64 -i AuthKey_XXXX.p8`). Raw PEM also works |
| `APNS_TOPIC` | `dog.kyro.panoptes` | Bundle ID. Push to Talk uses `<topic>.voip-ptt` |
| `APNS_ENV` | `production` | `production` or `sandbox`. Only a fallback: each device says which environment its token belongs to (`apnsEnvironment`) and is pushed there |
| `CLIENT_IP_HEADER` | `none` | Where the client IP for rate limits comes from: `none` (the TCP peer), `cf-connecting-ip` or `x-forwarded-for`. **Set it on Dokploy** (`cf-connecting-ip` behind Cloudflare). With `none` behind a proxy, every client shares the proxy's IP in the per-IP limits; the server logs a warning once when it sees this |
| `TRUSTED_PROXIES` | `127.0.0.0/8,::1/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7` | CIDRs whose forwarding headers are believed (Traefik on the Docker network). A header from any other peer is ignored |
| `VIEWER_DIR` | `../docs` (image: `/app/viewer`) | Directory with `share-viewer.html/.js/.css` |
| `INVITE_URL_BASE` | `dog.kyro.panoptes://join/` | Prefix of invite URLs |
| `CONNECTIVITY_TIMEOUT_MINUTES` | `30` | Silence before an `offline` alert, 5–1440 |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn` or `error` |

If none of the three APNs variables is set, the server logs one warning and skips every push.
If they're set only partly or are invalid, it does the same and logs the reason. Without APNs,
everything works except notifications when the app is closed.

## Deploying on Dokploy

Create an application built from this repository with these settings (the field names in
Dokploy's UI may differ slightly):

| Setting | Value |
|---|---|
| Source | this repository, branch `main` |
| Build type | Dockerfile |
| Build context | the **repository root** (the image copies the viewer from `docs/`) |
| Dockerfile | `server/Dockerfile` |
| Container port | `8080` |
| Domain | `panoptes.kyro.dog`, HTTPS on, container port 8080 |
| Health check | `GET /healthz`, which returns `200 {"status":"ok"}` (the image also has a Docker `HEALTHCHECK`) |
| Volume | a named volume mounted at `/data` (the SQLite database). Back this volume up |
| Replicas | **1** |
| Environment | `OIDC_CLIENT_IDS`, `AEGIS_API_KEY`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_KEY_P8`, `CLIENT_IP_HEADER=cf-connecting-ip` |

`server/Dockerfile.dockerignore` limits the build context to the server sources and the three
viewer files. BuildKit reads it automatically for that Dockerfile (verified with local Docker;
not verified on Dokploy's builder). If a builder ignores it, nothing changes in the image: every
`COPY` names its files explicitly.

The image:

- is multi-stage, based on `node:26.14.0-alpine3.25` pinned by digest
- runs as the unprivileged `node` user (uid 1000)
- removes npm, npx, corepack and yarn from the runtime stage
- keeps application files owned by root, so they're read-only to the server

Cloudflare and Traefik:

- Enable WebSockets on the Cloudflare zone, and use SSL mode Full (strict).
- docs/API.md asks for TLS 1.3 only with the hybrid `X25519MLKEM768` exchange. TLS ends at
  Cloudflare and Traefik, not in Node, so set this there: minimum TLS 1.3 for
  `panoptes.kyro.dog` at Cloudflare, and check in Cloudflare's settings that post-quantum key
  agreement is offered to visitors.
- With `CLIENT_IP_HEADER=cf-connecting-ip`, the header is believed only from `TRUSTED_PROXIES`,
  which is Traefik. If the origin can also be reached without going through Cloudflare, a client
  can set its own `CF-Connecting-IP` and dodge the per-IP limits. Firewall the origin to
  Cloudflare's IP ranges, or use a Cloudflare Tunnel.
- Keep Traefik's idle timeout for the WebSocket at 90 s or more. The app pings every 25 s, and
  the server drops sockets that have been silent for 70 s.

## Aegis settings this server expects

- **Resource server:** `OIDC_RESOURCE_SERVERS` in Aegis includes `https://panoptes.kyro.dog`
  (exactly, with no trailing slash). Aegis then issues JWT access tokens (RS256, `typ: at+jwt`)
  with `aud: https://panoptes.kyro.dog` when the app sends `resource=https://panoptes.kyro.dog`,
  as `AuthService.swift` does.
- **The Panoptes client:**
  - A public client (no secret) with PKCE.
  - Redirect URI `dog.kyro.panoptes://oauth/callback`.
  - Scopes `openid profile email offline_access profile:write`.
  - Grant types `authorization_code` and `refresh_token`.
  - Put its client ID in `OIDC_CLIENT_IDS` here and in `AppConfig.clientID` in the app.
- **Users:** Aegis lets a non-admin use a client only with an authorization row, so authorize
  users for the Panoptes client.
- **Token lifetime:** the Aegis default access-token TTL (1 h) is fine. It must stay below
  `OIDC_MAX_TOKEN_AGE_SECONDS` (24 h).
- **Discovery:** `https://auth.kyro.dog/.well-known/openid-configuration` must report
  `issuer: https://auth.kyro.dog`, and a `jwks_uri` on the same host.
- **API key:** an Aegis API key with the `user:read` scope goes in `AEGIS_API_KEY`. The server
  calls `GET /api/v1/users/{sub}` with it, and caches each result for 10 min (1 min for misses).

## What the server keeps

| Data | Why | Deleted |
|---|---|---|
| Circles, members (role, sharing on/off) | Routing and authorization | When the owner leaves the circle (deletes it) or a member leaves |
| Invites (code, circle, creator, expiry) | Joining | At expiry (7 days) |
| Devices: name, model, platform, app version, APNs and PTT tokens, APNs environment, key ID, last seen | Push, `find_device`, `GET /devices` | 90 days after last seen, or when evicted by an 11th device |
| Public key bundles | Key directory | With the device, or 90 days without a refresh |
| Grant sets (sealed epoch keys) and which device each is addressed to | Key distribution | 30 days after `createdAt` |
| Latest sealed location per user and device, with its audience | `GET /circles/{id}/locations`, `GET /devices` | Replaced by each report; deleted 30 days after the last one |
| Safety preferences (contact list, two flags) | Who gets alerts | Replaced when changed |
| ETA routing: target, recipients, expiry (no content) | PATCH re-delivery, `eta_ended` | When ended, or 12 h after the last update |
| SOS: contacts, start, end | Forwarding locations while paused, `sos_ended` | 1 h after it ends; an SOS is treated as ended after 24 h |
| Check-ins: deadline, contacts, status | `check_in_missed` | 1 h after it's confirmed, missed or replaced |
| Trips: expected arrival, watchers, status | Server-side `trip_late` | 1 h after it ends; 24 h after the expected arrival if never ended |
| Time of each user's latest location report | Connectivity alerts | 30 days after it |
| Access log: who viewed, opened a link or requested, when, which circle | `GET /access-log` | After 30 days |
| Share links: code, expiry, latest `{nonce, ciphertext}` | The viewer | At expiry or revocation |

Held in memory only, lost on restart:

- talk sessions and their encrypted audio (dropped 1 min after the last activity)
- rate-limit buckets
- the profile cache
- open sockets

Never stored:

- pings, place events, nearby tokens and requests (relayed only; a request leaves an access-log
  entry)
- location history: only the latest location is kept

Cleanup runs every minute, and deadlines are checked every 15 s. The database has
`secure_delete` on, so deleted rows are overwritten in the file.

Logs (JSON lines on stdout) contain method, route pattern, status, timing, user IDs and
connection IDs. They never contain tokens, request bodies, sealed values, ciphertext or share and
invite codes: the route pattern is logged, never the raw path.

## Security model, in short

- **Authentication.** Every REST request and every WebSocket upgrade carries an Aegis access
  token, verified locally:
  - jose `jwtVerify` checks the signature against the JWKS found through discovery, `iss`,
    `aud`, `typ at+jwt`, `exp`/`nbf`/`iat` with leeway, the algorithm allowlist, the maximum
    token age, and that `sub`, `exp` and `iat` are present.
  - The client ID is checked against `OIDC_CLIENT_IDS`. `scope` is not checked: the audience
    and client ID already identify Panoptes tokens.
  - The key set is cached for 10 min. A token with an unknown `kid` triggers at most one
    refetch per 30 s.
  - Invalid tokens cost the client IP a token from an auth-failure bucket (30, then one every
    2 s). Once it's empty they get 429 instead of 401. A valid token is always accepted, so a
    client sending garbage can't lock out others behind the same address.
- **WebSocket.** The upgrade is authenticated before the socket exists:
  - Wrong path → 404. A browser `Origin` other than our own → 403.
  - Text frames only, 64 KiB each, no compression.
  - Per-connection message budgets. More than 20 invalid messages close the socket (1008).
  - Idle sockets are dropped after 70 s. The socket closes with 4001 when its token expires.
- **Authorization: circle co-membership.** Two users are related only while they share a circle.
  Every message's recipients are computed when it's sent, as the intersection of the `audience`
  the phone named and the people allowed to receive it:
  - Locations go to members of circles where the sender is sharing, plus active SOS contacts.
  - Pings, requests, ETAs, talk and nearby tokens need a shared circle.
  - Safety alerts go to contacts who share a circle.
  - Key bundles go to the caller and co-members, and grants to their devices.
  - Non-members get 404 on a circle, so they can't tell whether it exists. Members get 403 on
    owner-only actions.
- **Sealed sender.** `fromUserId` must be the token's `sub`, and `fromKeyId` must be a key that
  user published, or the request gets 403. Envelopes are validated strictly: exact field set,
  decoded byte lengths and kind.
- **Key bundles.** `keyId` must be derived from the three public keys, and the Ed25519
  self-signature must verify, so nobody can publish under someone else's key ID. The ML-DSA
  half is checked by the app, not here.
- **Rate limits.** Token buckets per IP, per user and per connection, all in `src/ratelimit.ts`.
  Invite acceptance is limited hardest: 10 tries, then 1 a minute per user. Failures are capped
  at 20 an hour per user and 30 an hour per IP.
- **Inputs.** Every route has a JSON body limit (1 KB–512 KB), refuses non-JSON bodies (415),
  and validates with strict zod schemas. Errors never echo the input.
- **Headers:**
  - HSTS (2 years, includeSubDomains), nosniff, `Referrer-Policy: no-referrer`, `X-Frame-Options: DENY`
  - COOP/CORP same-origin, a restrictive Permissions-Policy
  - `default-src 'none'` CSP everywhere, with the viewer's own CSP from API.md on `/s/{code}`
  - `Cache-Control: no-store`
  - No CORS headers at all.
- **IDs and codes.** All come from `crypto.randomBytes`:
  - Row IDs carry 128 bits.
  - Share codes are 22 base62 characters (about 131 bits).
  - Invite codes are the 6 characters API.md specifies (about 30 bits). The rate limits are what
    protect them.
- **Push payloads.** They name only the sender (their Aegis display name) and the kind of event,
  never content.

## Scaling

Fan-out, talk buffers and rate limits live in one process's memory, and SQLite is a local file.
Run exactly one instance; this is plenty for a family or friends deployment.

To scale out you would need:

- a shared pub/sub, such as Redis, for socket fan-out
- shared rate-limit state
- a server database

The routing code computes recipients per message from the database, so a pub/sub layer would
slot in at `Hub.sendToUsers`.

## Dependencies

| Package | Why |
|---|---|
| `express` | HTTP routing and body parsing. Same as Aegis |
| `zod` | Strict validation of every input and of the environment. Same as Aegis |
| `jose` | JWT verification with remote JWKS (cooldown, caching, alg allowlist), and signing the APNs ES256 provider token. Same as Aegis |
| `better-sqlite3` | Synchronous SQLite with WAL. It ships prebuilt N-API binaries, so no install scripts or compiler are needed. `node:sqlite` is still a release candidate (Stability 1.2) in Node 26, so it isn't used |
| `ws` | The WebSocket server: `noServer` upgrade handling, so authentication runs before the handshake completes, plus `maxPayload` and ping/pong |

Dev only: `typescript` and type packages. Tests use `node:test`; APNs uses `node:http2`. Exact
versions are pinned, and `.npmrc` disables install scripts.

## Deviations from docs/API.md

1. **Relationships are circle co-membership only.**
   - Safety contacts, trip watchers, SOS contacts and check-in contacts who don't share a circle
     with the user are ignored.
   - `GET /keys` and `keys_changed` cover circle members, not "or a safety relationship".
   - Given the first rule, those are the same set. Allowing arbitrary contacts would let anyone
     spam alerts at, or read the key bundles of, any user ID.
2. **The WebSocket sends `{"type":"ready","data":{}}` on connect.** The app marks the socket
   connected only after receiving a message.
3. **Events aren't echoed to the sender's own account.** That includes the sender's other
   devices. `GET /devices` shows your own devices' locations.
4. **"Store and forward unchanged".** The envelope is validated, then the parsed JSON object is
   stored and forwarded with the same fields, order and values. JSON whitespace and escaping are
   normalized. This doesn't matter to the app, because signatures cover a binary transcript of
   the decoded fields.
5. **`Panoptes-Key-Id` may name a key that isn't published yet.** The app registers the device
   before it publishes keys. It still has to be well-formed (16 bytes) and can't belong to
   another user (403). Grant endpoints need a published key: `GET /keys/grants` returns `[]`
   without one, and `POST /keys/grants/request` returns 400.
6. **Grant sets:**
   - Delivered and stored only for devices of the sender or co-members.
   - More than 16 targets outside that set → 400.
   - The first set per (`fromKeyId`, `epochId`) wins; a repeat re-delivers it.
   - At most 300 kept per sender.
7. **`key_request`** to an unrelated device, or over the per-pair limit, is dropped silently
   (still 204).
8. **Visible pushes:**
   - Sent only to devices without a live socket.
   - `sos`, `crash`, `check_in_missed`, `offline` and `trip_late` always push, because a socket
     can look alive for a while after iOS suspends the app.
   - `critical` interruption level isn't used (no entitlement), only `time-sensitive`.
   - An ETA request gets an `ETA_REQUEST` banner.
9. **Connectivity alerts are narrower than specified.** "Moving or battery above 20 %" lives
   inside sealed locations, which the server can't read. The app also stops reporting when it's
   stationary, so silence alone means nothing. The server alerts only when all of these hold:
   - the user has `connectivityAlerts` on
   - they have an active trip or SOS
   - they reported during it
   - they then stayed silent for `CONNECTIVITY_TIMEOUT_MINUTES`

   The alert goes to their safety contacts, SOS contacts and trip watchers, once per silence.
10. **Share codes** are 22 base62 characters, not 6 like the API.md example. The viewer accepts
    any `[A-Za-z0-9]` code.
11. **Invites:**
    - Any member can create one, valid for 7 days, with at most 20 open per circle.
    - Codes can be reused until they expire.
    - At most 50 members per circle and 25 circles per user.
12. **Limits API.md doesn't state:**
    - Check-in deadlines must be within 48 h.
    - Trip arrival must be within 7 days (and no more than 1 h in the past).
    - Links last at most 7 days, with at most 20 active.
    - An SOS lapses after 24 h, and an ETA 12 h after its last update.
    - A new SOS, check-in or trip replaces the user's active one.
13. **`GET /talk/{id}/audio`** returns `{"start": null, "frames": []}` for an unknown or expired
    session, and for anyone who isn't the speaker or a recipient.
14. **Talk relays:** `talk_audio` relays add `fromUserId`, and `talk_start` `toUserIds` is
    filtered to people who share a circle.
15. **Response details:**
    - `POST /checkins` echoes `contacts` as sent. A `tripId` that isn't the caller's own trip is
      ignored.
    - `POST /trips` echoes `watchers` and includes `sealed` only when sent. The `trip` event goes
      only to watchers in the sealed audience.
16. **`GET /circles/{id}/locations`** returns a member's location only if its stored audience
    includes the caller. While a member has paused sharing, it's returned only to their active
    SOS contacts.
17. **`POST /alerts` with `low_battery`** is dropped when the user turned `lowBatteryAlerts` off.
18. **`GET /s/{code}/location`** answers 204 until the app has uploaded a first location.
19. **TLS requirements** are edge configuration (see [Deploying](#deploying-on-dokploy)).

## Where the app and docs/API.md disagree

- **`POST /trips` without `sealed`.** API.md (and the app) allow omitting `sealed` when no
  watcher has keys, but `WireTrip.sealed` in `LiveBackend.swift` is not optional. The server
  can't invent a sealed value, so its response omits it, and `startTrip` then fails to decode in
  the app. Fix: make `WireTrip.sealed` optional in the app.
- **WebSocket readiness.** The app sets `isConnected` only after the first received message.
  API.md doesn't say the server sends one; this server sends `ready`.
- **The viewer and 204.** `share-viewer.js` treats the 204 "nothing uploaded yet" as a
  decryption failure until the first upload arrives. It keeps polling, but the message is
  misleading. Suggested tweak: show "Waiting for location" on 204.
- **`GET /keys` encoding.** The app percent-encodes `userIds` twice for characters outside
  `[A-Za-z0-9-_.]`. Aegis user IDs are nanoid (`[A-Za-z0-9_-]`), so this has no effect today.
