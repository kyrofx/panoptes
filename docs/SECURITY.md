# Panoptes security design and threat model

This document is for reviewers. It covers what Panoptes protects, how, against whom, and what it
does **not** protect. The wire contract is in [API.md](API.md); the code is in
[`Panoptes/Security/`](../Panoptes/Security) and [`LiveBackend.swift`](../Panoptes/Network/LiveBackend.swift).

## 1. System

| Part | Role | Trusted with |
|---|---|---|
| iOS app | Collects location, encrypts, decrypts, shows | Everything (it's the endpoint) |
| Panoptes server (`panoptes.kyro.dog`) | Routes and stores ciphertext, sends pushes, enforces who may receive what | Routing metadata only |
| Aegis (`auth.kyro.dog`) | OpenID Connect provider; source of truth for name, username, bio and photo | Identity, profile |
| Cloudflare | TLS edge for both hosts | Sees HTTP after TLS termination: tokens and ciphertext, never content |
| APNs | Push delivery | Push payloads (sender name and event kind only) |
| iCloud (CloudKit private database) | Optional sync of the user's own history | History, under Apple's protection (Advanced Data Protection makes it end-to-end) |

## 2. Goals

1. The server, Cloudflare, and anyone who records traffic can't read locations, places, pings,
   ETAs, SOS and trip details, alerts, nearby tokens or talk audio, **now or after large quantum
   computers exist** (harvest now, decrypt later).
2. Only the intended recipients' current devices can read what a user sends. Someone removed from a
   circle can't read anything sent after the removal.
3. Nobody can forge content from another user, replay old content as new, or move content between
   message types.
4. Safety features never fail silently: if a contact can't receive SOS details, the user is told who.
5. Nothing falls back to plaintext.

## 3. Transport

- iOS 26 URLSession offers the hybrid post-quantum key exchange **X25519MLKEM768** on TLS 1.3. The
  app requires TLS 1.3 for every KyroNET connection (`SecureTransport`: ephemeral session,
  `tlsMinimumSupportedProtocolVersion = .TLSv13`, no URL cache, no cookies, no credential storage).
- App Transport Security has no exceptions. WebSockets are `wss` only; the app refuses any other
  scheme.
- Verified on 2026-12-04: `auth.kyro.dog` negotiates TLS 1.3 with X25519MLKEM768 at Cloudflare;
  zone SSL mode is Full (strict).
- Third-party public data (Blacksburg Transit, NWS alerts and forecast, Iowa Mesonet radar, Virginia
  Tech campus feeds) uses default ATS (TLS 1.2+), because those hosts are outside our control. None of
  them receive user content. NWS receives the user's position rounded to 0.01° (about 1 km) for
  forecasts and alerts; the radar service receives the visible map rectangle.

**TLS is not the confidentiality boundary for content.** Cloudflare terminates TLS and the server
is untrusted for content; end-to-end encryption (below) is.

## 4. End-to-end encryption

All primitives are Apple CryptoKit (iOS 26).

### 4.1 Device keys

Each device generates, on the device:

| Key | Algorithm | Storage |
|---|---|---|
| Key encapsulation | X-Wing (ML-KEM-768 + X25519), HPKE suite `XWingMLKEM768X25519_SHA256_AES_GCM_256` | Keychain |
| Signing (post-quantum) | ML-DSA-65 | **Secure Enclave** when available, otherwise Keychain |
| Signing (classical) | Ed25519 | Keychain |

Keychain items use `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: never synced, never in
backups, readable in the background after the first unlock (location updates arrive while locked).
The Secure Enclave doesn't offer X-Wing or Ed25519.

The public **bundle** (`DeviceKeyBundle`) carries all three public keys and a **hybrid
self-signature** (Ed25519 *and* ML-DSA-65 over the same transcript; both must verify). The `keyId`
is the first 16 bytes of SHA-256 over the three public keys, so the server can't substitute keys
under an existing ID. Keys are per account and per device; signing out deletes them.

### 4.2 Audiences and epochs

A message goes to an **audience**: every current device of every recipient plus the sender's own
other devices. For each audience the sender keeps an **epoch**: a random 256-bit key.

- A new epoch starts when the audience changes (member added or removed, device added or removed,
  sharing paused for a circle, SOS contacts added), after **7 days**, or after **100,000** messages.
- The epoch key reaches each audience device in a **grant set**: per device, HPKE X-Wing seal of the
  key with associated data binding epoch ID, sender user and device, recipient device, creation time
  and the audience hash. The whole set is signed once with Ed25519 **and** ML-DSA-65.
- Recipients check: version, sizes, sorted unique audience equal to the grant recipients, their own
  key ID present exactly once, sender bundle known and owned by `fromUserId`, both signatures, then
  HPKE open. The first verified grant for an epoch wins; a later one can't replace its key.
- The sender publishes the grant set **before** any message that uses it.

### 4.3 Messages

`Sealed` = header (`v`, `kind`, `fromUserId`, `fromKeyId`, `epochId`, `seq`, `sentAt`) + 96-bit
random nonce + AES-256-GCM ciphertext + Ed25519 signature.

- Message key = HKDF-SHA256(epoch key, salt = epoch ID, info = label + kind). Each kind has its own
  key, so a ping can't be opened as an SOS even before the signature check.
- The header (length-prefixed transcript with a domain label) is the AEAD associated data, and the
  signature covers header, nonce and ciphertext.
- Receivers check sizes and kind, find the sender's bundle (fetching it if needed) and require it to
  belong to `fromUserId`, verify the signature, get the epoch key (stored, from the mailbox, or by
  asking the sender), decrypt, then record `seq` in a 64-message sliding replay window. Only
  authenticated messages move the window.
- LiveBackend additionally requires the opened sender to equal the user the server claims (for
  example `MemberLocation.userId`).
- Events (pings, ETAs, alerts, place events) are acted on only if **fresh**. A repeated last-known
  location is accepted as state but never re-notified.
- Random 96-bit nonces with at most 100,000 messages per key keep the collision probability far
  below 2⁻⁶⁰.

### 4.4 Key directory and trust

- The server is the directory (`GET /keys`). The app verifies every bundle (self-signature,
  derived key ID, owner matches the requested user) and pins the set of key IDs per user on first
  use (**TOFU**).
- New keys for a known user produce a **key change notice** in Me › Encryption and void any
  verification the user had done for that person.
- **Security codes:** 60 digits derived (iterated SHA-512) from both users' sorted key IDs, shown
  in 12 groups. Matching codes, compared in person, prove no extra device is in the loop.

### 4.5 Specific flows

| Flow | Protection |
|---|---|
| Location, place events | Sealed to everyone in circles the user shares with (plus SOS contacts during an SOS) |
| Pings, ETAs, nearby tokens | Sealed to the named user or circle |
| SOS | Location and emergency info sealed to the SOS contacts. If some have no keys the alert still goes out (the server can say "an SOS started") and the SOS screen names who can't see the location |
| Trips, trip events, alerts | Sealed to watchers / safety contacts. `expectedArrival` stays plaintext so the server can raise a late alert if the phone dies |
| Check-ins | No content; the deadline is plaintext so the server can enforce it |
| Talk | A random per-session key travels sealed in `talk_start`; each audio frame is AES-256-GCM with the session ID and frame number as associated data |
| Temporary links | A random 256-bit key lives only in the URL fragment (`#k=…`). The app uploads its location encrypted with it; the viewer decrypts with WebCrypto. Swift↔WebCrypto interop was tested |
| Push notifications | Name the sender and event kind only. The server can't produce more |

## 5. Authentication (Aegis)

- Authorization code + PKCE S256, `state` and `nonce`, RFC 9207 `iss` check, `prompt=consent` for
  refresh tokens. No client secret.
- Discovery must name exactly `https://auth.kyro.dog` with HTTPS endpoints on that host.
- The ID token comes straight from the token endpoint over TLS 1.3 (OIDC Core 3.1.3.7); the app
  checks `iss`, `aud` contains the client ID, `azp` when there are several audiences, `exp`, `iat`
  and `nonce`.
- **Audience-restricted access tokens** (RFC 8707): one for `https://panoptes.kyro.dog`, one for
  Aegis's account API (`profile:write`, used only for profile edits and userinfo). The server must
  reject tokens for any other audience.
- Refreshes are serialized because Aegis rotates refresh tokens; concurrent use would trigger reuse
  detection. A rejected refresh token signs the user out.
- Tokens are stored in the Keychain (`AfterFirstUnlockThisDeviceOnly`). Sign-out revokes the refresh
  token, deletes tokens, device keys, epochs, pins and link keys.
- Profile data (name, username, bio, photo) is written only to Aegis. The Panoptes server reads it
  from Aegis with an API key; it never accepts profile data from the app. Photos are re-encoded on
  the phone (stripping EXIF and GPS) and checked by magic bytes on Aegis.

## 6. Threat model

| Adversary | Can | Can't |
|---|---|---|
| Passive network observer, now or with a future quantum computer | See that a phone talks to `kyro.dog` hosts, when and how much | Read anything: TLS 1.3 with X25519MLKEM768, and content is X-Wing/AES-256 end to end |
| Cloudflare or anyone with the server's database | Read routing metadata (who shares with whom, when, which kinds, sizes), tokens in flight | Read or forge content; link plaintext |
| **Malicious server operator** (active) | Drop, delay or reorder messages; replay old ciphertext (receivers flag it); withhold key changes; **add a device key it controls to a user's list** | Read content without adding a key; hide an added key from security codes; make a removed member able to read new content |
| Circle member | Read what's shared with them | Forge another member's messages (Ed25519 per message, see limits); read anything after removal |
| Removed member | Keep what they already received | Read new content (new epoch excludes their devices) |
| Thief with a locked phone | Nothing through the UI. Keychain items are `AfterFirstUnlock` (needed for background location), so a device exploit against a phone unlocked once since boot could reach the software keys | Extract the Secure Enclave ML-DSA key; move any key to another device (this-device-only) |
| Thief with an unlocked phone | Everything the user can see | Use keys on another device |
| Compromised Aegis | Sign in as the user, change the profile, register a new device key for them (contacts see a key change notice) | Read anything sent before, or anything sent to the user's existing keys: device keys are independent of Aegis |
| Whoever controls the share viewer page | Read the link key (it runs in that page) | — |

## 7. Not covered (known limitations)

1. **Metadata.** The server sees who shares with whom, when messages are sent, their kinds and
   sizes, push timing, check-in deadlines and trip arrival times. Hiding this would need mixnet-style
   delivery.
2. **No forward secrecy inside an epoch, and no post-compromise security.** There is no ratchet.
   Someone who extracts a device's keys can read that device's stored epochs (up to 30 days kept for
   last-known locations) and future messages until the device's keys are replaced (sign out and in).
3. **Trust on first use.** A malicious server can add a key before the first contact or at any time.
   Users are told about added keys after first contact and can compare security codes; there's no
   automatic transparency log.
4. **Per-message signatures are Ed25519 only** (classical), to keep location updates small. Key
   distribution and bundles are hybrid-signed. A quantum adversary can't decrypt anything, but a
   member of the same audience with a quantum computer *at the time of the attack* could forge a
   message from another member. The envelope has a version field for moving per-message signatures to
   ML-DSA.
5. **Talk frames** are authenticated with the session key, which every listener has. A listener in
   the same session could inject frames attributed to the speaker.
6. **Temporary link viewer.** The page that decrypts is served by the Panoptes server. A malicious
   server could serve a page that sends the key back. Links are opt-in, time-limited and revocable.
7. **Push banners** reveal the sender name and event kind to the server and APNs.
8. **History** stays on the device and in the user's private iCloud; its protection is Apple's
   (end-to-end only with Advanced Data Protection).
9. **Availability.** The server can withhold delivery, including SOS alerts. The SOS screen keeps
   Call 911 and texting phone contacts available, which don't depend on the server.
10. The server is not part of this repository. Everything above assumes it follows the rules in
    API.md; the app enforces what it can (sender checks, freshness, audience) regardless.

## 8. Server and edge requirements

Summarized from API.md; a reviewer should check the server against these:

- Verify JWT access tokens locally: signature, allowed algorithms, `iss`, `aud` = Panoptes,
  `client_id`/`azp`, `exp`/`nbf`.
- Check `Sealed.fromUserId`/`fromKeyId` and `GrantSet` ownership against the caller; deliver only to
  allowed users in `audience`; store and forward `Sealed` byte for byte; never log bodies.
- Restrict `GET /keys` to people who share with the caller; rate-limit key requests.
- `panoptes.kyro.dog`: TLS 1.3 only with X25519MLKEM768, HSTS. The zone still allows TLS 1.2 for
  other hosts; set the minimum to 1.3 for this host (Cloudflare per-hostname TLS settings or a
  configuration rule).
- Push payloads: sender and kind only.
- Share viewer: same-origin assets, strict CSP, `no-referrer`, no third-party scripts.

## 9. Verification

`xcodebuild test -scheme Panoptes` runs the `PanoptesTests` suite, including:

- X-Wing HPKE and ML-DSA-65 round trips; key and ciphertext sizes match the wire contract
- seal/open between users and between a user's own devices; the sender opening its own messages
- tampered ciphertext, tampered header (`seq`, `sentAt`), kind confusion, impersonation, outsiders,
  forged grant sets, server-substituted keys, all rejected
- replay flagged; reordering accepted within the window
- removing a recipient rotates the epoch and locks them out; the same audience reuses the epoch
- key change notices void verification; security codes match on both sides
- link and talk-frame binding; ID token claim checks; PKCE; `wss` only

Demo mode (debug builds only) runs every simulated person's location, pings and ETAs through the
same encryption with real keys.
