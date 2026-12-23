---
name: integrate-macinteractionkit
description: Integrate or upgrade MacInteractionKit in a macOS SwiftUI or AppKit app. Use for app registration, upload-token configuration, click tracking, active and focused time per tab, visual session replay and end-to-end verification on a Mac.
---

# Integrate MacInteractionKit

Work in the requested Mac app. Resolve “this app” from its repository, bundle ID and shipping target. Follow the user's scope and the app's build and release instructions. An integration includes a working build and verification. Publish, merge, install over an existing app or change infrastructure only within the user's authorization. For a review or local-only request, keep the work local.

## Identify the integration point

- Inspect the actual window roots, navigation state, sensitive surfaces, consent settings, target dependencies, entitlements and packaging scripts. Reuse an existing integration. Avoid adding the SDK to a headless broker, background worker or shared library just because its manifest is at the repo root.
- Use the latest compatible stable release of [MacInteractionKit](https://github.com/yuric/MacInteractionKit). Check the resolved SDK's manifest and API. Version 1.6 introduced JPEG replay and requires Swift 6.2 and macOS 14. Preserve the app's deployment target. For a sandboxed app check outgoing client network access. For a web view or nonnative shell, verify rendered pixels and actual event coverage before promising support.
- Link the `MacInteractionKit` product from `https://github.com/yuric/MacInteractionKit.git` in the UI target with its existing dependency manager. Keep app-specific glue thin. Prefer the connected SDK over a new collector or custom transport.

## Register the app once

Use the [hosted profile](https://macinteractionkit.ageoflever.com/account/) in the user's authenticated browser for hosted setup. For a requested private deployment use its profile and server URL throughout. Verify the account, project and environment. Reuse a verified match or register a separate project for this app. Resolve ambiguous matches before creating duplicates. Never reuse another app's token or rotate an existing one as part of setup.

Use **Copy .env** or **App setup → Download Xcode configuration**. Transfer only the write-only `MACINTERACTIONKIT_TOKEN` through the project's ignored local configuration and release configuration. Keep values out of chat, logs, source control, test fixtures and screenshots. Avoid dumping a page or file containing tokens. The SDK reads the launch environment first, then the app's Info.plist. Xcode and Finder do not automatically read a .env file. Inject just that setting into the packaged plist before signing. Never bundle an account credential or a general .env file. The app's embedded upload token is extractable.

Verify a missing or invalid token disables capture without breaking launch. Check a packaged launch outside the IDE with no development environment override.

## Instrument eligible windows

Use the app's established sharing policy. For a new public integration keep capture opt-in. Explain pointer paths and window images, persist the choice, show a recording indicator and provide Stop and Resume. Disabling sharing cancels pending data. Use a temporary pause for exclusions.

Attach **one** recorder per eligible window. For SwiftUI attach the modifier outside the changing tab content. Here `route` is a stable `String`-backed `CaseIterable` enum, `sharing` is the user's choice and `sensitive` covers the full rendered area. Enable the optional signals below only where authorized.

```swift
import MacInteractionKit

// In the window's SwiftUI root
content.macInteractionKit(
    section: route, enabled: sharing, movement: true, paused: sensitive,
    visualReplay: true, screenshots: true
)
```

- Derive routes from the navigation model so new tab cases participate automatically. For associated values, map exhaustively to static product names. Never emit user text, object IDs or file paths. Let the SDK observe eligible presses. Add `.interactionID("report.open")` only where stable control names matter. Report a static outcome after a confirmed action.
- In AppKit retain one `MacInteractionWindow` per window with the same flags. Initialize paused until the first safe route is known. Call `update(section:enabled:paused:)` with a static section on changes, including **before** showing sensitive content. Call `finish()` for authorized normal teardown. Use `stop()` to detach and discard. Avoid attaching both AppKit and SwiftUI recorders to the same window.
- `visualReplay` provides control outlines. `screenshots` adds change-triggered JPEGs of the recorded view. A picture can expose text even when event labels are safe. Pause before showing credentials, private messages, source, terminal output, transcripts or customer data, including sheets, popovers and overlays. Resume after those pixels disappear. Default unknown surfaces to paused. If a view cannot be isolated safely, exclude it. Never record keys, clipboard contents, other apps, the desktop or continuous video.
- Keep timing and queues alive across route changes. Verify checkpointing, bounded retries, and normal termination with a final click. The connected SDK can lose pending data on exit. If tests expose a gap, use its supported delivery and lifecycle hooks or a small adapter with a bounded drain while authorized. Never drain pending data on withdrawal.

## Prove the result

Follow [the verification procedure](references/verification.md) for real sessions, click and time reconciliation, privacy checks and frame playback. Add regression tests for integration behavior. When release is requested follow repository review, versioning, signing, notarization and update procedures, preserve local state, and repeat verification on the installed build.

Report the build, relevant PR/release and dashboard links, expected versus observed counts and time by tab, working replay links, excluded surfaces, test results and remaining gaps. Distinguish local tests from observed hosted results. If access or signing is blocked, finish the independent work and identify the exact outstanding step.
