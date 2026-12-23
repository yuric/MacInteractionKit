# MacInteractionKit

See where people click and how long they spend in each part of your macOS app. Reconstruct the controls under each click and follow tab changes. Optionally add screenshots of your app's own window, taken only when something changes: after a click or a section change. There is never video, never another app's window, and no Screen Recording permission. MacInteractionKit adds opt-in interaction analytics with one SwiftUI modifier. Use the hosted dashboard or run the same MIT-licensed service yourself.

[Website](https://macinteractionkit.ageoflever.com/) · [Create an account](https://macinteractionkit.ageoflever.com/signup/) · [Live demo with synthetic data](https://macinteractionkit.ageoflever.com/demo/) · [Integration guide](https://macinteractionkit.ageoflever.com/docs/)

[![Swift checks](https://github.com/yuric/MacInteractionKit/actions/workflows/checks.yml/badge.svg)](https://github.com/yuric/MacInteractionKit/actions/workflows/checks.yml)
[![MIT license](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

<a href="https://macinteractionkit.ageoflever.com/demo/"><img src="Service/docs/replay.webp" width="960" alt="Play a sample editing session with click markers, a timeline and individual events"></a>

## Integrate with Codex

The [MacInteractionKit skill](skills/integrate-macinteractionkit/SKILL.md) guides Codex through app registration, SwiftUI or AppKit setup, privacy controls and replay verification. Install it once in Codex.

```text
Use $skill-installer to install skills/integrate-macinteractionkit from yuric/MacInteractionKit.
```

Then open your Mac app's repository and ask Codex on the next turn.

```text
$integrate-macinteractionkit Register this app and verify clicks, tab timing and visual replays end to end.
```

For a local trial, add `Use my local collector only`. Keep the upload token out of the prompt. The skill explains how to configure it for the packaged app.

## Start with the hosted service

1. [Create an account](https://macinteractionkit.ageoflever.com/signup/) and register your app. The dashboard gives you a write-only upload token and a Swift snippet.
2. In Xcode, choose **File → Add Package Dependencies**, enter `https://github.com/yuric/MacInteractionKit.git`, and add **MacInteractionKit** to your app target. The SDK requires macOS 14 or later and Swift 6.2 or later. For sandboxed builds, enable Outgoing Connections (Client).
3. Paste the modifier on one root view per eligible window and pass your app’s current opt-in setting.

```swift
import SwiftUI
import MacInteractionKit

struct CatalogView: View {
    @AppStorage("interactionAnalyticsEnabled") private var consent = false

    var body: some View {
        VStack {
            Text("Catalog")
            Toggle("Share interaction analytics", isOn: $consent)
        }
        .macInteractionKit("mik_...", enabled: consent, visualReplay: true)
    }
}
```

Replace `mik_...` with the app’s write-only ingestion key. Run the app, opt in, click inside the window, and keep it open for at least 10 seconds while the SDK sends its first batch. SwiftPM manifests use the package and target dependency entries below.

```swift
// Package dependencies
.package(url: "https://github.com/yuric/MacInteractionKit.git", from: "1.6.0")

// App target dependencies
.product(name: "MacInteractionKit", package: "MacInteractionKit")
```

## Configure the token outside Swift

[Profile](https://macinteractionkit.ageoflever.com/account/) lists your apps. Register another app, copy its token or choose **Copy .env**. Each app has one active token. Rotating it stops uploads from older builds immediately. Existing recordings stay available. Change your account password on the same page.

```dotenv
MACINTERACTIONKIT_TOKEN=mik_...
```

- **Xcode builds.** Choose **App setup → Download Xcode configuration**. The ZIP includes a dedicated `.env`, an `.xcconfig` that includes it, a plist fragment and a short README. Use the build configuration for each app target configuration or include it from your current one. Merge the custom string into your existing Info.plist. If Xcode generates your plist, leave generation on and set **Info.plist File** to the supplied plist. Keep the files out of Copy Bundle Resources.
- **Local runs.** Export the variable through your usual environment loader or set it under **Edit Scheme → Run → Arguments → Environment Variables**. Xcode does not automatically load `.env`.

With SDK 1.2.0 or later, use `.macInteractionKit(enabled: consent)` or `.macInteractionKit(section: route, enabled: consent)`. For a private instance, also pass `server:` as shown on its setup page. The launch environment takes precedence over Info.plist. A missing or invalid token disables collection. The explicit Swift token still works and takes precedence over both.

The token is visible to anyone with the built app. It only allows uploads. Never ship account passwords, private keys or a general-purpose `.env` file in a Mac app.

## Run it yourself

No hosted account or license fee is required. Clone this repository and start the service with Docker and Compose. If you prefer to [download the ZIP](https://github.com/yuric/MacInteractionKit/archive/refs/heads/main.zip), run the last command from the extracted folder.

```sh
git clone https://github.com/yuric/MacInteractionKit.git
cd MacInteractionKit
docker compose up -d --build
```

Open [http://localhost:8118/](http://localhost:8118/), sign up with your email and a password, and register an app. Paste the generated snippet, or set the local endpoint on the modifier.

```swift
.macInteractionKit(
    "mik_...",
    enabled: consent,
    server: URL(string: "http://127.0.0.1:8118")!
)
```

Loopback HTTP is for testing from the same Mac. Use HTTPS when serving other machines. The [operator guide](Service/README.md) covers public deployment, configuration, and recovery.

## Update the service and SDK

Back up the self-hosted service first, then pull and rebuild from the original directory. Keep the same Compose project and named volume so the new container can migrate the existing data on startup. Store the backup privately because it contains account data and the signing key.

```sh
umask 077
docker compose exec -T kit python manage.py backup > "../mik-$(date +%Y%m%d-%H%M%S).tar.gz" &&
  git pull --ff-only &&
  docker compose up -d --build &&
  docker compose ps
```

If you deployed with both Compose files for HTTPS, use both files for these Compose commands as well.

To update the SDK in Xcode, choose **File → Packages → Update to Latest Package Versions**. From a SwiftPM project, run `swift package update macinteractionkit`. Rebuild, verify a test session, and release your app. Users receive the updated SDK when they update your app.

## What gets recorded

| Signal | How it works |
| --- | --- |
| Sections and time | The SDK records route changes and measures key-window time. The active estimate counts up to 60 seconds after focus, a click, a scroll, or an enabled pointer sample. Change routes or pause the recorder to send completed timing while the app is still open. |
| Mouse presses | App-local press coordinates and a best-effort accessibility role. Use `.interactionID("task.start")` for a stable control name. |
| Pointer paths | Off by default. Enable with `movement: true` on approved surfaces to sample app-local moves and drags at up to 10 Hz. |
| Visual layout | Off by default. SDK 1.5.0 can send a bounded snapshot of generic control roles and whole-point rectangles in the app window. It sends snapshots on layout changes, not pixels or video. |
| Screenshots | Off by default. SDK 1.6.0 can send a JPEG of the recorded view in the app's own window shortly after a click or a section change, only when the picture changed. The SDK draws the view itself, so other windows, other apps and the desktop never appear and no Screen Recording permission is needed. A screenshot shows whatever text and data that view displays, so pause sensitive views. |
| Outcomes | Report a result your app knows happened, such as a successful save. |

The recorder observes its attached geometrical scope in an app-owned window and does not collect typed keys, accessibility labels or values, or input from other apps. Without `screenshots: true` it sends no pixels. For SwiftUI, unrelated overlays wholly inside the hosting view’s area may contribute control rectangles. Approve the entire scope. Connected sessions send incremental timing every 30 seconds while focused, on focus loss and when leaving a section. A closing window or terminated process can lose unsent events. Use static route and control IDs, and keep user content out of them. Use `paused: true` while a sensitive view is visible. Pass `enabled: false` when consent is withdrawn to stop recording and discard unsent events.

### Optional visual playback (SDK 1.5.0)

Visual playback adds generic geometry for standard controls in the app’s own window. Each bounded snapshot has schema `1`, a `kind` of `layout`, a required viewport `[width, height]`, and nodes such as `[{"role":"AXButton","rect":[x,y,width,height],"id":"task.add"}]`. Rectangles use whole points. The optional static `id` comes from `.interactionID`; unnamed controls use placeholders. An empty node list clears the displayed layout. Snapshots are bounded to 128 controls and sent when layout changes. No accessibility text, labels or values are collected. Custom canvases need explicit hints.

Existing integrations remain nonvisual until you explicitly enable this feature. Upgrade the collector to 1.5.0 first because older collectors reject layout events. With a route, opt in on the modifier:

```swift
.macInteractionKit(section: section, enabled: sharing, movement: true,
                   paused: sensitive, visualReplay: true)
```

Without a route, use `.macInteractionKit(enabled: sharing, visualReplay: true)`. For a raw recorder, use `InteractionRecorder(app: "sample", captureArea: .windowContent, checkpointInterval: .seconds(5), visualReplay: true) { event in ... }`. Visual playback does not require macOS screen-recording permission or a mandatory external paid service. Layout events use storage and bandwidth, so account for them within your service capacity. Keep sensitive views paused, explain the capture to users, and obtain appropriate permission. Older recordings retain their section and click narrative, while the exact UI cannot be recovered. Layout geometry does not guarantee capture of every control and does not reliably reveal control outcomes.

For AppKit, retain one `MacInteractionWindow` per approved window and update it when consent or eligibility changes:

```swift
let recorder = MacInteractionWindow(window, projectKey: "mik_...", enabled: sharing,
                                    paused: sensitive, visualReplay: true)
recorder?.identify(addButton, as: "task.add")
recorder?.update(section: "library", enabled: sharing, paused: sensitive)
```

The recorder covers the window content area. Approve that entire area, including overlays within it. See [MacInteractionWindow.swift](Sources/MacInteractionKit/MacInteractionWindow.swift) for the API.

### Optional screenshots (SDK 1.6.0)

Screenshots replace the outlines in replay with what the window actually looked like. About 350 ms after each click and 400 ms after each section change, the SDK renders the recorded view in-process and sends it as a JPEG: at most 2880 × 1800 pixels and 1 MiB, one per 300 ms and 400 per recording, skipping a picture identical to the previous one. It never records video, never captures other windows or apps, and never uses ScreenCaptureKit or Screen Recording permission. Each picture becomes a `frame` event, such as `{"kind":"frame","viewport":[1581,961],"pixels":[3162,1922],"frame":"<sha256>"}`, sent with the other events, and the JPEG is uploaded separately to `PUT /v1/frames/<sha256>`. Either may arrive first. Keep sensitive views paused and explain the capture to users.

Upgrade the collector before enabling screenshots; older collectors reject frame events. Then opt in next to `visualReplay`, which keeps the outline view as a fallback when an image is missing:

```swift
.macInteractionKit(section: section, enabled: sharing, paused: sensitive,
                   visualReplay: true, screenshots: true)
```

For AppKit, pass `screenshots: true` to `MacInteractionWindow(window, projectKey: "mik_...", enabled: sharing, visualReplay: true, screenshots: true)`. The connected integration keeps at most eight images waiting, drops the oldest first, honors `Retry-After` and discards waiting images when consent is withdrawn.

With your own transport, enable screenshots on the recorder and hand each image from its `frames` handler to an `InteractionFrameDelivery`. It uploads one image at a time beside the event queue, keeps at most eight waiting, drops the oldest first and retries a `.retry` result five times. The `frame` event still reaches your receive callback like any other event. Without a handler, nothing is rendered.

```swift
let recorder = InteractionRecorder(app: "myApp", captureArea: .windowContent, checkpointInterval: .seconds(5),
                                   visualReplay: true, screenshots: true) { event in queue.enqueue(event) }
let images = InteractionFrameDelivery { frame in
    guard var request = try? InteractionBatch.frameRequest(for: frame, server: collector) else { return .discard }
    request.setValue("Bearer mik_...", forHTTPHeaderField: "Authorization")
    guard let (_, response) = try? await session.data(for: request),
          let status = (response as? HTTPURLResponse)?.statusCode else { return .retry }
    // 204 is stored. Retry 408, 429 and 5xx, after Retry-After when present. Drop other statuses.
    return status == 204 ? .accepted : [408, 429].contains(status) || status >= 500 ? .retry : .discard
}
recorder.frames = { images.enqueue($0) }
// When consent is withdrawn: recorder.cancel(); queue.cancel(); images.cancel()
```

`frameRequest(for:server:)` takes the collector origin and builds a `PUT` with `Content-Type: image/jpeg` and no credentials. Screenshots use far more storage and bandwidth than events. Self-hosted collectors cap stored image bytes per app with `MIK_MAX_FRAME_MB`. Exports list `frame` events with their hashes, not the images, so the offline viewer shows outlines.

The dashboard lists exact active and focused milliseconds for each section. Focused time includes idle time in the frontmost key window. Active time stops accruing after a minute without eligible pointer activity. The next click or other eligible activity restarts it.

### Name sections and outcomes

Pass `section: route` when you want to track navigation. Give the route enum stable `String` raw values and make it conform to `CaseIterable`.

```swift
enum Route: String, CaseIterable {
    case library, search, archive
}

// In the window’s root view, pass its currently selected Route.
content.macInteractionKit("mik_...", section: route, enabled: consent)
```

In a child view, read `@Environment(\.macInteractionOutcome) var outcome` and call `outcome("task.saved")` after a save succeeds. Route catalogs include the enum’s declared cases in the first section event. Keep those IDs stable across builds. Tagged control sets reflect what is mounted in the current view tree.

## Use your own collector or inspect traces offline

The Swift package can run independently of the dashboard. Create an `InteractionRecorder` with an event callback and attach it with `.recordInteractions`. Use `InteractionDelivery` for an in-memory batching queue and `InteractionBatch.request(for:to:)` for a JSON request to your own collector. See the [standalone SwiftUI example](Examples/OtherApp/Sources/OtherApp/OtherApp.swift), the [delivery API](Sources/MacInteractionKit/InteractionDelivery.swift), and the [event schema](Sources/MacInteractionKit/Interaction.swift).

For a custom session gate with the hosted endpoint, use one `HostedBatchSender` per serial delivery queue. Return `.invalidBatch` only for HTTP 400 or 413 when the collector rejected the whole request. The sender isolates invalid rows, preserves the original order and resumes retries at the first unacknowledged group. Check `rejectedEventCount` for individually rejected rows. A partial rejection returns `.discard` for the logical batch, so the queue's dropped count can include recovered neighbors.

By default a recorder captures only the intersection of the visible area and the attached view's bounds. For an approved window root, `InteractionRecorder(app: "myApp", captureArea: .windowContent, checkpointInterval: .seconds(5))` measures clicks in the entire content view and sends incremental focus deltas to your callback. Enable this only when all visible content is eligible. The hosted sender encodes these deltas as `sectionTime` without adding visits.

Keep the checkout together so the offline viewer can load its local player assets. Open [TraceViewer.html](Examples/TraceViewer.html) and load [sample-events.ndjson](sample-events.ndjson). The trace stays in the browser tab. The viewer draws pointer paths and presses using recorded coordinates. With layout events, it can also show the recorded generic control geometry.

<details>
<summary>Recorder and delivery details</summary>

- Add one long-lived recorder per window for a custom integration. Its callback runs on the main actor. Tag controls with fixed IDs only. The modifier uses the accessibility identifier slot with a reserved `metric.` prefix.
- For a custom integration, call `finish()` and then `flush()` on normal teardown while authorized. On consent withdrawal, disable transport and cancel both recorder and queue. Create fresh instances for the next consent period. A request the server already received stays on the server.
- The queue defaults to 50 events or 10 seconds per batch and holds up to 500 events including an in-flight batch. It drops queued movement first at capacity. The hosted integration keeps the oldest unacknowledged batch in memory during temporary outages and retries in order, with backoff capped at 60 seconds. Custom transports default to five retries. For an idempotent endpoint, choose `InteractionDelivery(retryPolicy: .untilCancelled)` and return `.retry` for transient failures only. Overflow, process exit, cancellation and permanent errors can still leave gaps. Use `pendingCount` and `droppedCount` to observe local loss.
- Focus time requires a visible key window in the active app, without an attached sheet. The active estimate can undercount reading or keyboard-only work. AppKit [local event monitors](https://developer.apple.com/documentation/appkit/nsevent/addlocalmonitorforevents%28matching%3Ahandler%3A%29) have limited coverage during nested tracking loops.
- The offline viewer accepts newline-delimited JSON, a JSON array, or an object with an `events` array, up to 10 MiB and 50,000 events.

</details>

## Develop

On a Mac with Xcode and Python 3, run the Swift tests and the synthetic capture check.

```sh
swift test
python3 verify.py
python3 verify_service.py
```

With Node.js, Playwright and Chromium available, run `node --test Tests/Replay.cjs Tests/OfflineReplay.cjs` for the hosted and offline players.

Run `swift run CaptureCheck` to print synthetic events. Run `swift run --package-path Examples/OtherApp OtherApp` to try a standalone app that prints recording events to its console.

[Contributing](CONTRIBUTING.md) · [Security and privacy reporting](SECURITY.md) · [MIT license](LICENSE)
