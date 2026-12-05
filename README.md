# KyroNET Panoptes

A lightweight, native SwiftUI iPhone app for private location sharing, places and Blacksburg Transit.

- iOS 26+, iPhone, Swift 6, no third-party dependencies
- Sign-in: Aegis (`auth.kyro.dog`, OpenID Connect + PKCE)
- Live sharing: your own server, over REST + WebSocket ([docs/API.md](docs/API.md))
- History and places: SwiftData, synced to the user's private iCloud
- Transit: live Blacksburg Transit data from ridebt.org

## Build

```bash
brew install xcodegen   # once
xcodegen generate
open Panoptes.xcodeproj
```

The Xcode project is generated from [`project.yml`](project.yml). Edit that file, not the `.xcodeproj`.

## Configure

Everything lives in [`Panoptes/App/AppConfig.swift`](Panoptes/App/AppConfig.swift):

| Setting | What to put there |
|---|---|
| `clientID` | A **public** client (no secret) registered in Aegis, with grant types `authorization_code` + `refresh_token` and PKCE S256 |
| `redirectURI` | Register `dog.kyro.panoptes://oauth/callback` on that client |
| `apiBaseURL` | Your Panoptes server, e.g. `https://panoptes.kyro.dog/v1` |

Set `DEVELOPMENT_TEAM` in `project.yml` to run on a device. iCloud sync, background location and push all need a signed build. You also need to create the iCloud container `iCloud.dog.kyro.panoptes` in your Apple Developer account.

Until `clientID` is set, debug builds offer **Try the Demo**. It uses a simulated server with sample people moving around Blacksburg. Transit data is always live.

## Layout

```
Panoptes/
  App/        entry point, AppConfig, AppModel (connects the services)
  Auth/       Aegis OIDC + PKCE, Keychain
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
