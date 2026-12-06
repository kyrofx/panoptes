# Start here

You are working on **KyroNET Panoptes**, a native SwiftUI iPhone app for private location sharing, places, safety and Blacksburg Transit. KyroNET is the brand; Panoptes is the app.

Read these files before you change anything:

| File | What it covers |
|---|---|
| [FEATURES.md](FEATURES.md) | The full feature list the owner asked for, with the status of each one |
| [DECISIONS.md](DECISIONS.md) | Every product and architecture decision so far, and who made it |
| [ARCHITECTURE.md](ARCHITECTURE.md) | How the code is laid out, how data flows, and the checklist for adding a feature |
| [GOTCHAS.md](GOTCHAS.md) | Bugs already hit and how they were fixed. Read it before you debug |
| [WORKFLOW.md](WORKFLOW.md) | Build, run, test in the simulator, commit |
| [BRAND.md](BRAND.md) | Name, colors and logo assets (sources in [brand/](brand/)) |

The server contract is [../docs/API.md](../docs/API.md).

## Rules from the owner

1. **Consult before significant decisions.** Ask the owner before any significant architectural or UI choice: a new dependency or external data source, new top-level navigation (a tab, a floating button, a new sheet on the map), a new permission prompt, a new app target, anything that changes how the app looks or feels overall. Small fixes, and new screens reached from an existing section that follow existing patterns, don't need a question. When you assume something, record it in [DECISIONS.md](DECISIONS.md) as "assumed, to confirm".
2. **Ultra lightweight and simple.** No third-party dependencies. Apple frameworks only. Every feature should feel like a native iOS feature, not a bolt-on. Prefer fewer screens.
3. **Apple-aligned UI.** iOS 26 Liquid Glass, system components, SF Symbols, Dynamic Type, standard navigation. If Apple's own apps (Find My, Maps, Weather) have a pattern for it, use that pattern.
4. **Private by default.** Location history and analytics stay on the device and the user's private iCloud. The server only ever holds each person's latest location and short-lived events.
5. **Safety features are not emergency services.** Crash detection is experimental. SOS and emergency features must never be presented as a replacement for calling emergency services, and should always offer a direct way to call them.
6. **Communication is a utility, not a social network.** No feeds, no persistent chat history on the server.
7. **Commits:** only when the owner asks. Author `kyrofx <me@kyro.dog>`. No mention of AI tools in commits, no `Co-Authored-By` trailers, no emojis in commit messages.

## Current state (keep this updated)

- Phase 1 (core tracking + Blacksburg Transit) is built and verified in the iOS 26 simulator.
- Phase 2 (everything else in [FEATURES.md](FEATURES.md)) is in progress.
- The server is in [server/](../server/) and implements [docs/API.md](../docs/API.md). Debug builds also have **Try the Demo**, which runs a simulated backend (`DemoBackend`). Every new server feature must also work in the demo.
- All content is end-to-end encrypted with post-quantum keys; [docs/SECURITY.md](../docs/SECURITY.md) is the design. Read it before changing `Security/`, `Auth/` or `LiveBackend`.
- Profile data comes from Aegis (`AccountAPI`). The Aegis changes this needs (resource indicators, `/api/account`) live in the Aegis repo, not here.
- Source: public repo `kyrofx/panoptes` (MIT), with CI and TestFlight/App Store release workflows (see [WORKFLOW.md](WORKFLOW.md)). Never commit secrets, account or key IDs, or infrastructure hostnames beyond the public `kyro.dog` endpoints.
- Aegis client: "KyroNET Panoptes" (public, first-party, 90-day refresh tokens). Signing comes from CI (`APPLE_TEAM_ID`); `DEVELOPMENT_TEAM` in project.yml stays empty.

When you finish a piece of work, update the status in [FEATURES.md](FEATURES.md), add any decision to [DECISIONS.md](DECISIONS.md), and add any new pitfall to [GOTCHAS.md](GOTCHAS.md).
