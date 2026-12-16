# MacInteractionKit

An opt-in interaction recorder for SwiftUI apps on macOS 14 or later, built with Swift 6.2 or newer. This Swift package links into the app. Add it once per app and attach it once per eligible window. No external runtime dependencies, account, global input monitor or screen capture.

[![Swift checks](https://github.com/yuric/MacInteractionKit/actions/workflows/checks.yml/badge.svg)](https://github.com/yuric/MacInteractionKit/actions/workflows/checks.yml)
[![MIT license](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Record section changes, focused and idle-adjusted time, local mouse presses, optional pointer paths and explicit outcomes. The library sends each event to your callback. Use the optional in-memory queue to batch uploads to an existing service. Explore a trace with the included [offline viewer](Examples/TraceViewer.html).

## Install

In Xcode choose **File → Add Package Dependencies** and enter `https://github.com/yuric/MacInteractionKit.git`. Add the **MacInteractionKit** library to your app target. SwiftPM users can add these entries to their package and target dependency lists respectively.

```swift
.package(url: "https://github.com/yuric/MacInteractionKit.git", from: "1.0.0")
```

```swift
.product(name: "MacInteractionKit", package: "MacInteractionKit")
```

## Try it

From this directory on a Mac with Xcode and Python 3, run the following.

```sh
swift test
python3 verify.py
swift run CaptureCheck
cd Examples/OtherApp
swift run OtherApp
```

The first two commands run the unit suite and an end-to-end check. The third prints the synthetic events. The final example is a separate consumer app with three tabs and an initially disabled switch. It prints event kinds and section IDs to its own console. It sends no data.

## Plug it in

The [sample manifest](Examples/OtherApp/Package.swift) also works from a local checkout. Use the same library for each app. Give each app a stable name and each window its own long-lived recorder.

```swift
import SwiftUI
import MacInteractionKit

enum Route: String, CaseIterable { case library, search, archive }

struct Content: View {
    @State private var route = Route.library
    @State private var recorder = InteractionRecorder(app: "catalog") { event in
        // Replace this with an enqueue into your app's own event queue.
        print(event.kind.rawValue, event.section)
    }
    let recordingAllowed: Bool

    var body: some View {
        HStack {
            ForEach(Route.allCases, id: \.self) { option in
                Button(option.rawValue) { route = option }
                    .interactionID(option: option)
            }
        }
        .recordInteractions(recorder, section: route, enabled: recordingAllowed)
    }
}
```

See the [complete app](Examples/OtherApp/Sources/OtherApp/OtherApp.swift). Add a fourth enum case. The loop creates the tab, its static name, and the updated list of routes. A new destination that uses another navigation mechanism needs a separate observation point. A computed list of account-specific or user-generated titles is never an appropriate route catalog.

### What happens when the app changes?

| Change | Automatically observed | Additional work |
|---|---|---|
| New tab using that enum and loop | Declared ID in the first enabled event, selected route and time on change. Also tagged in the loop. | Keep the raw ID stable when copy changes. |
| New ordinary SwiftUI button | Press coordinates and time on supported mouse input. Often a role such as AXButton. | For a stable product name, use a shared component or add `.interactionID("task.start")`. |
| Tagged button added or removed from the current tree | A changed set of the current tagged IDs, even before pressing them. | A conditional or offscreen control disappearing is different from deletion in a release. |
| New action inside shared UI or business logic | Any code already going through a shared hook inherits it. | Outcomes outside that hook need `recorder.outcome("task.sent")` or an equivalent call. |
| Removed tab | Disappears from that build's static catalog. | Compare catalogs across builds of the same app. Preserve history by build. |
| Keyboard command, menu, accessibility activation or background completion | A resulting observed route change can still be recorded. | Add an accepted-action or result hook in the common dispatcher. The SDK has no keyboard or menu listener. |

It is impossible to prove a button was removed just from a lack of clicks. Build a release catalog from static cases for features where this distinction matters. The recorder includes the enum catalog in the first section event of each recording. If the same app uses several navigation systems, add a catalog namespace before comparing. Exact coverage for every control in every build would also need a build inventory or UI tests.

### Connect the collection system

The recording callback runs on the main actor. Keep it short. The following example assumes your app already provides an asynchronous authenticated `upload` function returning `DeliveryResult`. Retain both objects for the current consent period.

```swift
let queue = InteractionDelivery { events in
    await upload(events)
}
let recorder = InteractionRecorder(app: "catalog") { [weak queue] event in
    queue?.enqueue(event)
}
```

By default the queue starts sending at 50 events or 10 seconds. Up to 500 events including one in-flight batch are held in memory. At capacity it drops queued movement first. Return `.accepted` for success, `.discard` for permanent failure or `.retry` to try that batch again up to five times with jittered exponential backoff. Use `pendingCount` and `droppedCount` to measure local loss. A crash, abrupt exit or prolonged offline period can lose data.

- On a temporary sensitive screen, pass `paused: true` while still enabled. Only the preceding approved section is closed.
- On normal teardown, call `recorder.finish()` then `queue.flush()` while authorized. Flushing schedules delivery. It never blocks quitting.
- On withdrawal or sign-out, first disable the transport, then call `recorder.cancel()` and `queue.cancel()`. Cancel stops future events and purges pending batches. The host transport must honor task cancellation. A request already received by the server cannot be recalled. Create fresh instances for the next consent period.
- Put authorization in the transport, refuse redirects, and validate the endpoint. For servers accepting an array the package provides a request builder.


```swift
let request = try InteractionBatch.request(for: batch, to: collectorURL)
// Pass the POST request to your authenticated first-party transport.
```

This helper creates a bare JSON array and requires HTTPS except for IPv4 loopback. The example port is assigned by [verify.py](verify.py). A production collector needs an authenticated route, server-side validation, an idempotency key of app + recording + sequence, bounded storage and a deletion policy. Never hard-code a server secret. Keep the opt-in state current on the device and the server, and clear unsent events on withdrawal. Avoid transmitting arbitrary headers, content, free-form errors and real account identifiers to third-party analytics.

## Inspect a trace locally

Open [TraceViewer.html](Examples/TraceViewer.html) from a local checkout in a browser. Choose [sample-events.ndjson](sample-events.ndjson), select a recording, then play or scrub. It accepts newline-delimited events, a JSON array, or an object containing an `events` array, up to 10 MiB and 50,000 events. Files stay in the tab. Replay is schematic. It draws the recorded pointer path and press locations within the recorded viewport. It cannot recreate a past layout, document or app state from coordinates alone.

Each schema 1 event carries a stable `app`, the bundle `build` (or `dev`), a random `recording` UUID, an increasing `sequence` starting at 1, `elapsedMS`, `section` and `kind`. Optional fields absent from an event are omitted. See [the wire type](Sources/MacInteractionKit/Interaction.swift).

| Kind | Additional data |
| --- | --- |
| `sectionEntered` | Current tagged `controls` and, on the first event, the declared route `catalog` |
| `controlsChanged` | Updated set of tagged controls |
| `sectionLeft` | `keyWindowMS` and estimated `activeMS` |
| `pointerDown` | `point` and `viewport` pairs in points from the top left, `button`, and optional `role` and `control` |
| `movement` | `point` and `viewport` with the same coordinate system |
| `outcome` | A host-declared static result ID in `control` |

Review new static IDs before enabling them at the receiver. A hosted product analytics service can receive aggregates or selected outcomes separately. No vendor account is required. Keep support outreach permissions separate from analytics consent.

## Coverage and limits

- The recorder observes one mounted view region in one app-owned window. It skips attached sheets. It does not identify every nested control or know whether a click triggered its action. [Apple documents gaps in local event monitors](https://developer.apple.com/documentation/appkit/nsevent/addlocalmonitorforevents%28matching%3Ahandler%3A%29) during nested tracking loops. Custom drawing, unusual containers and OS changes can make the role or target unavailable.
- The native approach follows the publicly documented idea behind [Datadog’s macOS click tracking](https://docs.datadoghq.com/real_user_monitoring/setup/enable_rum/track_user_interactions/#appkit). It queries the app's own accessibility role and checks only static tagged IDs. It does not read control labels, values, typed keys or screen pixels. If that hierarchy is unavailable, coordinate capture can still work. No global permission request is made.
- `.interactionID` uses the accessibility identifier slot with a reserved `metric.` prefix. It may conflict with an existing UI-test identifier. Use fixed names only. Never derive identifiers or enum values from user content. “Controls changed” refers to the membership of a set of tagged IDs. Repeated rows with the same ID count as one type of control.
- The default has no movement capture. Set `movement: true` only on approved surfaces with clear recording consent. It samples delivered movement and drag events at up to 10 Hz. The host owns exclusion of overlays, customized forms and any sensitive areas within a window. Do not deploy until this is enforced and tested.
- A monotonic clock excludes system sleep. Focus time requires a visible key window in the active app with no attached sheet. The active estimate counts up to 60 seconds after focus, a click, a scroll or a permitted pointer sample. It can underestimate reading and keyboard-only work. A route change, pause, normal window close or explicit finish emits timing. Disable and detachment are silent. Use these as engagement estimates.
- The synthetic run uses offscreen windows and app-local mouse events. It never clicks a live consumer app or executes its commands. It checks that the pointer reached the app event pipeline. The [test app](Sources/CaptureCheck/main.swift) deliberately absorbs the event before control activation. Its explicit outcome is simulated. The timing accumulator is unit-tested separately.

## License

[MIT](LICENSE).
