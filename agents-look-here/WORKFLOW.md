# Workflow

## Build

```bash
brew install xcodegen          # once
xcodegen generate              # after adding or removing files, or editing project.yml
xcodebuild -project Panoptes.xcodeproj -scheme Panoptes -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build build
```

New Swift files under `Panoptes/` are picked up by `xcodegen generate`; no project edits needed. Generate with the XcodeGen version pinned as `XCODEGEN_VERSION` in `.github/workflows/ci.yml` (2.45.3). Homebrew installs the latest release, which writes a different project file (`LastUpgradeCheck`, target order) and fails CI's sync check; if `xcodegen --version` differs, use the release zip from GitHub instead. To move to a newer XcodeGen, update `XCODEGEN_VERSION` and `XCODEGEN_SHA256` together and commit the regenerated project. Build both Debug and Release before calling something done (demo code is `#if DEBUG`).

## Run and verify

Unit tests (Swift Testing, `PanoptesTests/`) cover the crypto primitives, end-to-end encryption and sign-in validation:

```bash
xcodebuild test -project Panoptes.xcodeproj -scheme Panoptes \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -derivedDataPath build -only-testing:PanoptesTests
```

The XCTest summary line says "Executed 0 tests"; look for "Test run with N tests" instead. Run them after any change to `Security/`, `Auth/` or `LiveBackend`.

Everything else is verified by running it in the iOS Simulator:

1. Build, then install and launch `build/Build/Products/Debug-iphonesimulator/Panoptes.app`.
2. On the sign-in screen tap **Try the Demo** (debug builds only).
3. Drive the app and look at it. For location features, simulate movement with `xcrun simctl location`.
4. Read the app's log with `xcrun simctl spawn <udid> log show --last 2m --predicate 'process == "Panoptes"'`.
5. Inspect stored data: the SwiftData store is `Library/Application Support/default.store` inside `xcrun simctl get_app_container <udid> dog.kyro.panoptes data`; preferences are in `Library/Preferences/dog.kyro.panoptes.plist`.
6. Reset a permission: `xcrun simctl privacy <udid> reset motion dog.kyro.panoptes` (or `location`, `notifications`).

A feature is done when it works in the demo, the server part is written down in docs/API.md, and Debug and Release both build without warnings in our files.

## CI

- `ci.yml`: swift-format lint (`--strict`), a check that `Panoptes.xcodeproj` matches `project.yml`, and Debug tests plus a Release build. Runs on pull requests, and through `release.yml` on pushes to main and tags. Before pushing, run `xcrun swift-format format --in-place --recursive Panoptes PanoptesWidgets PanoptesTests` and `xcodegen generate`.
- `release.yml`: every push to main archives and uploads a TestFlight build, then `ci/asc_testflight.sh` waits for processing, sets What to Test to the commit subject, adds the build to the external "Public" group and submits it for Beta App Review. If Apple refuses the submission the job warns instead of failing; the next build tries again. A `vX.Y.Z` tag on a commit already on main also submits that build for App Store review (`ci/asc_submit.sh`). Both scripts share `ci/asc_lib.sh` (token, requests, build wait) and take `--dry-run`.
- TestFlight test information (beta description, feedback email, review contact, and the reviewer's sign-in account) is set once in App Store Connect, not in the repo.
- `codeql.yml`: CodeQL for Swift and for the workflows. Runs only when the repository variable `CODE_SCANNING` is `true` (free on public repositories; a private one needs GitHub Code Security).
- Secrets (App Store Connect API key, optional signing certificate) are set by the owner with `gh secret set`. Never write them into the repo. Pin every action to a full commit SHA; Dependabot keeps the pins current.

## Accounts and deployment

Where everything outside the repo lives. Account identifiers, key IDs, hostnames and secret values are kept by the owner, not in this public repo.

- **Aegis** (`auth.kyro.dog`): public client "KyroNET Panoptes" (ID in `AppConfig.clientID`), first-party, PKCE, 90-day refresh tokens. Aegis's `OIDC_RESOURCE_SERVERS` lists `https://panoptes.kyro.dog`; any other resource indicator gets `invalid_target`. The Aegis changes Panoptes needs live in the Aegis repo.
- **Apple**: App ID `dog.kyro.panoptes` with iCloud container `iCloud.dog.kyro.panoptes` and push. The widget extension has no capabilities, so automatic signing covers it. App Store Connect app "KyroNET Panoptes" ("Panoptes" was taken). CI signs with a team App Store Connect API key (Admin role, GitHub secrets `ASC_*`) and the team ID in the `APPLE_TEAM_ID` variable.
- **APNs**: one auth key, production environment, topic-specific to `dog.kyro.panoptes`. TestFlight and App Store builds use production APNs; Debug builds run from Xcode register sandbox tokens, which this key cannot reach, so they get no pushes.
- **Server**: a single Dokploy application built from this repo's `main`; it redeploys only when `server/**` or `docs/share-viewer.*` change. Dockerfile `server/Dockerfile`, build context the repo root. Named volume at `/data` (SQLite). Domain `panoptes.kyro.dog`, container port 8080, HTTP with no certificate. Full settings are in [server/README.md](../server/README.md#deploying-on-dokploy).
- **DNS and TLS**: `panoptes.kyro.dog` is a proxied CNAME to a Cloudflare tunnel whose catch-all routes to Dokploy's Traefik. Cloudflare terminates TLS. Do not turn on HTTPS or a redirect for the domain in Dokploy: behind the tunnel it loops.
- **Server environment** (Dokploy, Environment tab): `OIDC_CLIENT_IDS` (the Aegis client ID), `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_ENV=production`, and the secret `APNS_KEY_P8` (base64 of the .p8), set by the owner. Defaults for the rest are in `server/src/config.ts`. "Create Environment File" is off so secrets never enter the build context.

## Commit

Only when the owner asks. Author `kyrofx <me@kyro.dog>`. Plain messages, no emojis, no AI attribution, no `Co-Authored-By`.
