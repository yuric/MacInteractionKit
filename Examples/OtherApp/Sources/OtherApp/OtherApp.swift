import SwiftUI
import MacInteractionKit

enum Route: String, CaseIterable { case library, search, archive }

struct OtherRoot: View {
    @State private var recording = false
    @State private var route = Route.library
    @State private var recorder = InteractionRecorder(app: "catalog") { event in
        print(event.kind.rawValue, event.section)
    }

    var body: some View {
        VStack {
            Toggle("Share interactions", isOn: $recording)
            HStack {
                ForEach(Route.allCases, id: \.self) { option in
                    Button(option.rawValue) { route = option }
                        .interactionID(option: option)
                }
            }
            Text(route.rawValue)
        }
        .recordInteractions(recorder, section: route, enabled: recording)
    }
}

@main
struct OtherApp: App {
    var body: some Scene {
        Window("Library", id: "library") { OtherRoot() }
    }
}
