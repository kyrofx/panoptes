# Workflow

## Build

```bash
brew install xcodegen          # once
xcodegen generate              # after adding or removing files, or editing project.yml
xcodebuild -project Panoptes.xcodeproj -scheme Panoptes -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build build
```

New Swift files under `Panoptes/` are picked up by `xcodegen generate`; no project edits needed. Build both Debug and Release before calling something done (demo code is `#if DEBUG`).

## Run and verify

The app has no unit tests yet. Verify features by running them in the iOS Simulator:

1. Build, then install and launch `build/Build/Products/Debug-iphonesimulator/Panoptes.app`.
2. On the sign-in screen tap **Try the Demo** (debug builds only, while `AppConfig.clientID` is empty).
3. Drive the app and look at it. For location features, simulate movement with `xcrun simctl location`.
4. Read the app's log with `xcrun simctl spawn <udid> log show --last 2m --predicate 'process == "Panoptes"'`.
5. Inspect stored data: the SwiftData store is `Library/Application Support/default.store` inside `xcrun simctl get_app_container <udid> dog.kyro.panoptes data`; preferences are in `Library/Preferences/dog.kyro.panoptes.plist`.
6. Reset a permission: `xcrun simctl privacy <udid> reset motion dog.kyro.panoptes` (or `location`, `notifications`).

A feature is done when it works in the demo, the server part is written down in docs/API.md, and Debug and Release both build without warnings in our files.

## Commit

Only when the owner asks. Author `kyrofx <me@kyro.dog>`. Plain messages, no emojis, no AI attribution, no `Co-Authored-By`.
