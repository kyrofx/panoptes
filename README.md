# KyroNET Panoptes

A lightweight, native SwiftUI iPhone app for private location sharing, places and Blacksburg Transit.

- iOS 26+, iPhone, Swift 6, no third-party dependencies
- Sign-in: Aegis (`auth.kyro.dog`, OpenID Connect + PKCE)
- Live sharing: your own server, over REST + WebSocket ([docs/API.md](docs/API.md))
- Privacy: everything you share is end-to-end encrypted with post-quantum keys; the server only routes ciphertext ([docs/SECURITY.md](docs/SECURITY.md))
- Profile: name, username, bio and photo live in Aegis and are edited from the app
- History and places: SwiftData, synced to the user's private iCloud
- Transit: live Blacksburg Transit data from ridebt.org

## Build

```bash
brew install xcodegen   # once
xcodegen generate
open Panoptes.xcodeproj
```

The Xcode project is generated from [`project.yml`](project.yml). Edit that file, not the `.xcodeproj`. Use the XcodeGen version pinned in [`ci.yml`](.github/workflows/ci.yml) (`XCODEGEN_VERSION`, currently 2.45.3): another version writes a different project file and CI fails the sync check.

## Configure

Everything lives in [`Panoptes/App/AppConfig.swift`](Panoptes/App/AppConfig.swift):

| Setting | What to put there |
|---|---|
| `clientID` | A **public** client (no secret, auth method None) registered in Aegis: application type Native, grant types `authorization_code` + `refresh_token`, response type `code`, PKCE S256, scopes `openid profile email offline_access profile:write` |
| `redirectURI` | Register `dog.kyro.panoptes://oauth/callback` on that client |
| `panoptesResource` | Must match an entry in Aegis's `OIDC_RESOURCE_SERVERS` (default `https://panoptes.kyro.dog`). Your server checks it as the access token's `aud` |
| `apiBaseURL` | Your Panoptes server, e.g. `https://panoptes.kyro.dog/v1` |

Set `DEVELOPMENT_TEAM` in `project.yml` to run on a device. iCloud sync, background location and push all need a signed build. You also need to create the iCloud container `iCloud.dog.kyro.panoptes` in your Apple Developer account.

Debug builds also offer **Try the Demo**. It uses a simulated server with sample people moving around Blacksburg. Transit data is always live.

## CI and releases

GitHub Actions in [`.github/workflows`](.github/workflows):

- **CI** (pull requests, and every push to main through Release): swift-format lint, project/`project.yml` drift check, unit tests, Release build.
- **Release**: each push to main uploads a TestFlight build. A `vX.Y.Z` tag on a commit already on main uploads that version and submits it for App Store review. Add required reviewers to the `app-store` environment to gate that step. Release jobs skip forks.
- **CodeQL**: Swift and workflow scanning. Runs once the repository variable `CODE_SCANNING` is `true`.

Repository settings the release needs: variable `APPLE_TEAM_ID` (optionally `BUILD_NUMBER_OFFSET`), secrets `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` (base64 of a **team** App Store Connect API key with the Admin role), and optionally `BUILD_CERTIFICATE_P12` + `BUILD_CERTIFICATE_PASSWORD` (an exported Apple Development certificate, so runners don't create a new one each time). Details are at the top of [`release.yml`](.github/workflows/release.yml).

## Layout

```
Panoptes/
  App/        entry point, AppConfig, AppModel (connects the services)
  Auth/       Aegis OIDC + PKCE, Keychain, Aegis account API
  Security/   end-to-end encryption (device keys, key directory, sealing)
  Core/       location stream, motion and battery, geofences (CLMonitor), history recorder, notifications
  Data/       SwiftData models (LocationSample, SavedPlace)
  Network/    server protocol, live REST/WebSocket client, demo backend
  Sharing/    CircleStore: circles, member locations, publishing
  Transit/    Blacksburg Transit client and store
  UI/         map + bottom sheet (People / Transit / Places / Me)
```

## Notes

- **Blacksburg Transit** data comes from the JSON endpoints behind ridebt.org's live map. They are undocumented and could change. `TransitProvider` isolates them, so the documented XML service at bt4uclassic.org can replace them.
- **Geofences:** iOS lets an app watch about 20 regions at once. Panoptes watches the nearest 20 saved places.
- **Location updates** use `CLLocationUpdate.liveUpdates`, which pauses on its own while the device is still. In the background the app reports over HTTP, because iOS suspends the WebSocket there.

## Security

The encryption design and threat model are in [docs/SECURITY.md](docs/SECURITY.md). To report a vulnerability, see [.github/SECURITY.md](.github/SECURITY.md).

## License

[MIT](LICENSE)
