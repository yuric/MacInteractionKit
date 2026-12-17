import AppKit
import MacInteractionKit
import SwiftUI

if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--connected",
   let firstPort = UInt16(CommandLine.arguments[2]), let secondPort = UInt16(CommandLine.arguments[3]),
   firstPort > 0, secondPort > 0 {
    try await checkConnectedCapture(firstPort: firstPort, secondPort: secondPort,
                                    receiptDirectory: CommandLine.arguments[4])
    exit(EXIT_SUCCESS)
}

// Local synthetic UI only. Forward the event through NSApplication's real monitor.
// The test window absorbs it before normal click tracking, so no physical input
// or global automation is needed. A pointer press is not proof of activation.
class FixtureWindow: NSWindow {
    var received = 0
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .mouseMoved: received += 1
        default: super.sendEvent(event)
        }
    }
}

enum Section: String, CaseIterable { case board, reports }
@MainActor @Observable final class Model {
    var reports = false
    var showsNew = false
    var enabled = true
    var movement = false
    var paused = false
}

struct Example: View {
    let recorder: InteractionRecorder
    let model: Model
    var body: some View {
        VStack(spacing: 0) {
            Button("PRIVATE_LABEL") {}.frame(width: 320, height: 60)
            Button("PRIVATE_SECOND") {}.interactionID("task.start").frame(width: 320, height: 60)
            if model.showsNew {
                Button("PRIVATE_THIRD") {}.buttonStyle(.plain)
                    .interactionID("reports.export").frame(width: 320, height: 60)
            } else {
                Button("PRIVATE_FOURTH") {}.accessibilityIdentifier("PRIVATE_INTERNAL")
                    .frame(width: 320, height: 60)
            }
        }
        .recordInteractions(recorder, section: model.reports ? Section.reports : .board,
                            enabled: model.enabled, movement: model.movement, paused: model.paused)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.finishLaunching()
let model = Model()
var events: [Interaction] = []
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
let recorder = InteractionRecorder(app: "sample") { event in
    events.append(event)
    let data = try! encoder.encode(event)
    let json = String(decoding: data, as: UTF8.self)
    precondition(!json.contains("PRIVATE"), "Unexpected content")
    print(json)
}
let rect = NSRect(x: 0, y: 0, width: 320, height: 180)
@MainActor func makeWindow() -> FixtureWindow {
    let w = FixtureWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    w.setFrameOrigin(NSPoint(x: -50000, y: -50000))
    w.orderBack(nil)
    return w
}
let w = makeWindow()
let unrelated = makeWindow()
let originalMovement = w.acceptsMouseMovedEvents
let view = NSHostingView(rootView: Example(recorder: recorder, model: model))
w.contentView = view
view.frame = rect
@MainActor func settle() {
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
}
@MainActor func mouse(_ y: Double, window: FixtureWindow = w, type: NSEvent.EventType = .leftMouseDown,
           timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: 160, y: y), modifierFlags: [],
                                  timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                                  eventNumber: 0, clickCount: 1, pressure: 1)!
    app.sendEvent(event)
}
settle()
precondition(events.map(\.kind) == [.sectionEntered])
precondition(events.first?.catalog == ["board", "reports"])
precondition(events.first?.controls == ["task.start"])
mouse(150)
mouse(90)
mouse(30)
mouse(30, window: unrelated)
mouse(30, type: .mouseMoved)
precondition(events.count == 4 && events[1].role == "AXButton" && events[1].control == nil)
precondition(events[2].control == "task.start" && events[3].control == nil)
precondition(events[1].point == CGPoint(x: 160, y: 30))
model.showsNew = true
settle()
precondition(events.last?.kind == .controlsChanged && events.last?.controls == ["reports.export", "task.start"])
model.reports = true
settle()
mouse(30)
precondition(events.suffix(3).map(\.kind) == [.sectionLeft, .sectionEntered, .pointerDown])
precondition(events.last?.section == "reports" && events.last?.control == "reports.export")
recorder.outcome("export.finished")
model.movement = true
settle()
let before = events.count
let t = ProcessInfo.processInfo.systemUptime
for delta in [0.0, 0.05, 0.12] { mouse(60, type: .mouseMoved, timestamp: t + delta) }
precondition(events.count == before + 2 && events.last?.kind == .movement)
model.showsNew = false
settle()
precondition(events.last?.kind == .controlsChanged && events.last?.controls == ["task.start"])
model.reports = false
settle()
mouse(30)
precondition(events.last?.section == "board" && events.last?.control == nil)
precondition(events.map(\.sequence) == Array(1...events.count))
let count = events.count
model.enabled = false
settle()
mouse(150)
recorder.outcome("ignored")
precondition(events.count == count && w.acceptsMouseMovedEvents == originalMovement)
model.enabled = true
settle()
mouse(90)
precondition(events.count == count + 2 && events.last?.recording != events.first?.recording)
precondition(events.last?.sequence == 2 && events.last?.control == "task.start")
model.paused = true
settle()
precondition(events.last?.kind == .sectionLeft)
let pausedCount = events.count
mouse(90)
recorder.outcome("ignored")
precondition(events.count == pausedCount)
model.paused = false
settle()
precondition(events.last?.kind == .sectionEntered && events.last?.sequence == 1)
recorder.finish()
precondition(events.last?.kind == .sectionLeft && events.last?.activeMS != nil)
let finished = events.count
mouse(90)
precondition(events.count == finished && w.acceptsMouseMovedEvents == originalMovement)
model.reports = true
settle()
precondition(events.last?.kind == .sectionEntered && events.last?.sequence == 1)
recorder.cancel()
let cancelled = events.count
model.reports = false
settle()
mouse(90)
recorder.outcome("ignored")
precondition(events.count == cancelled && w.acceptsMouseMovedEvents == originalMovement)
w.contentView = nil
settle()
let detachedCount = events.count
mouse(30)
precondition(events.count == detachedCount)
precondition(w.received >= 10 && unrelated.received == 1)
print("PASS. New and removed controls, unnamed role, stable IDs, section changes, explicit outcome, movement, opt-out, other window, reattach and teardown.")

// Optional local integration check. Point only at the test receiver's loopback port.
if CommandLine.arguments.count == 2, let port = UInt16(CommandLine.arguments[1]), port > 0 {
    let endpoint = URL(string: "http://127.0.0.1:\(port)/v1/interactions")!
    let request = try InteractionBatch.request(for: events, to: endpoint)
    let session = URLSession(configuration: .ephemeral)
    let (_, response) = try await session.data(for: request)
    precondition((response as? HTTPURLResponse)?.statusCode == 204)
    session.finishTasksAndInvalidate()
}
