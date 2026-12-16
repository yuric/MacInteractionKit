# MacInteractionKit

An opt-in interaction recorder for SwiftUI apps on macOS 14 or later, built with Swift 6.2 or newer. This Swift package links into the app. Add it once per app and attach it once per eligible window. No external runtime dependencies, account, global input monitor or screen capture.

**What works now.** An app-local pointer monitor, best-effort control roles, opt-in stable control names, an inventory of enum routes, changes to the set of named controls in the SwiftUI subtree, section timing, explicit outcomes and JSON batch requests. The host receives every emitted event through one callback. The package does not start a network client on its own.

**What is still application work.** Provide consent, indicate active recording, exclude sensitive surfaces, integrate authenticated transport, define the important outcomes, and build or connect a collection service. The capture layer does not implement persistent buffering, retry, idle detection, replay rendering or outreach. No change to Leverage is required to run the tests.

## Try it

From this directory on a Mac with Xcode and Python 3, run the following.

```sh
swift test
python3 verify.py
swift run CaptureCheck
cd Examples/OtherApp
swift run OtherApp
```

The first two commands run four unit tests and the end-to-end check. The third prints the synthetic events. The final example is a separate consumer app with three tabs and an initially disabled switch. It prints event kinds and section IDs to its own console. It sends no data.

## Plug it in

Add this folder as a local Swift package in Xcode. Link the **MacInteractionKit** library to the app target. For a SwiftPM app see [the sample manifest](Examples/OtherApp/Package.swift). Use the same library for each app. Give each app a stable name and each window its own long-lived recorder.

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
| Keyboard command, menu, accessibility activation or background completion | A resulting observed route change can still be recorded. | Add an accepted-action or result hook in the common dispatcher. This prototype has no keyboard or menu listener. |

It is impossible to prove a button was removed just from a lack of clicks. Build a release catalog from static cases for features where this distinction matters. The recorder includes the enum catalog in the first section event of each recording. If the same app uses several navigation systems, add a catalog namespace before comparing. Exact coverage for every control in every build would also need a build inventory or UI tests.

### Connect the collection system

The closure runs on the main actor. Enqueue quickly, then encode and upload off the UI thread. Do not synchronously modify observed SwiftUI state inside the callback. Use the same code for Leverage and future apps.

```swift
let request = try InteractionBatch.request(for: batch, to: collectorURL)
// Pass the POST request to your authenticated first-party transport.
```

This helper creates a JSON array and requires HTTPS except for IPv4 loopback. The example port is assigned by [verify.py](verify.py). A production collector needs an authenticated route, server-side validation, an idempotency key of app + recording + sequence, bounded storage and a deletion policy. Never hard-code a server secret. Keep the opt-in state current on the device and the server, and clear unsent events on withdrawal. Avoid transmitting arbitrary headers, content, free-form errors and real account identifiers to third-party analytics.

Send the full allowed stream to the first-party collector. Store movement and raw presses together in compressed, short-lived traces. Forward selected section summaries, accepted actions and outcomes to PostHog with common event names and `app`, `build`, `section`, `control` and `result` properties. Derive the feature list from those properties and catalogs, instead of adding a dashboard or schema per button. Keep outreach permissions separate from analytics consent.

## Coverage and limits

- The recorder observes one mounted view region in one app-owned window. It skips attached sheets. It does not identify every nested control or know whether a click triggered its action. [Apple documents gaps in local event monitors](https://developer.apple.com/documentation/appkit/nsevent/addlocalmonitorforevents%28matching%3Ahandler%3A%29) during nested tracking loops. Custom drawing, unusual containers and OS changes can make the role or target unavailable.
- The native approach follows the publicly documented idea behind [Datadog’s macOS click tracking](https://docs.datadoghq.com/real_user_monitoring/setup/enable_rum/track_user_interactions/#appkit). It queries the app's own accessibility role and checks only static tagged IDs. It does not read control labels, values, typed keys or screen pixels. If that hierarchy is unavailable, coordinate capture can still work. No global permission request is made.
- `.interactionID` uses the accessibility identifier slot with a reserved `metric.` prefix. It may conflict with an existing UI-test identifier. Use fixed names only. Never derive identifiers or enum values from user content. “Controls changed” refers to the membership of a set of tagged IDs. Repeated rows with the same ID count as one type of control.
- The default has no movement capture. Set `movement: true` only on approved surfaces with clear recording consent. It samples delivered movement and drag events at up to 10 Hz. The host owns exclusion of overlays, customized forms and any sensitive areas within a window. Do not deploy until this is enforced and tested.
- Elapsed time is measured at processing using system uptime. Section changes emit key-window time for the prior section. That time includes idle reading and may miss lifecycle edge cases. This example discards the final interval on disable or detach to avoid emitting after consent ends. It does not yet report complete active time. Add idle logic, explicit normal-close handling, periodic checkpoints, session boundaries and sleep/wake tests before treating it as billing or engagement data.
- The synthetic run uses offscreen windows and app-local mouse events. It never clicks a live consumer app or executes its commands. It checks that the pointer reached the app event pipeline. The [test app](Sources/CaptureCheck/main.swift) deliberately absorbs the event before control activation. Its explicit outcome is simulated. The timing accumulator is unit-tested separately. The second example was release-built, not tested with real users.

## License

[MIT](LICENSE).
