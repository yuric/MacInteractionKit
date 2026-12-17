import AppKit
import Testing
@testable import MacInteractionKit

@MainActor
struct VisualRecordingTests {
    @Test func layoutIsOptInAndTracksChangesAcrossPauses() async throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 480, height: 300)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setFrameOrigin(CGPoint(x: -50_000, y: -50_000))
        let root = NSView(frame: frame)
        window.contentView = root
        let button = NSButton(title: "PRIVATE_TITLE", target: nil, action: nil)
        button.frame = CGRect(x: 25, y: 150, width: 160, height: 40)
        button.setAccessibilityIdentifier("metric.save")
        root.addSubview(button)
        let view = AttachmentView(frame: frame)
        root.addSubview(view)
        window.animationBehavior = .none
        window.orderBack(nil)
        var rows: [Interaction] = []
        let recorder = InteractionRecorder(app: "probe", captureArea: .windowContent, visualReplay: true) {
            rows.append($0)
        }
        func attach(_ section: String?) {
            view.configure(recorder: recorder, section: section, catalog: ["editor", "board"],
                           controls: ["save"], movement: false, paused: section == nil)
        }
        // A cold AppKit launch can keep the main actor busy until after
        // the recorder's scheduled frame and a fixed test delay are both due.
        func waitForLayout(after count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !rows.dropFirst(count).contains(where: { $0.kind == .layout }),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        attach("editor")
        try await waitForLayout(after: 0)
        let first = try #require(rows.first { $0.kind == .layout })
        #expect(first.viewport == frame.size)
        #expect(first.nodes?.first { $0.id == "save" }?.rect == [25, 110, 160, 40])
        #expect(rows.map(\.kind) == [.sectionEntered, .layout])
        let beforeMove = rows.count
        button.frame.origin.x += 10
        attach("editor")
        try await waitForLayout(after: beforeMove)
        #expect(rows.count == beforeMove + 1)
        #expect(rows.last?.nodes?.first { $0.id == "save" }?.rect.first == 35)
        let data = try #require(ConnectedBodies(rows).chunks.first)
        #expect(!String(decoding: data, as: UTF8.self).contains("PRIVATE_TITLE"))
        attach(nil)
        let count = rows.count
        button.frame.origin.y += 10
        try await Task.sleep(for: .milliseconds(550))
        #expect(rows.count == count)
        attach("board")
        try await waitForLayout(after: count)
        #expect(rows.count == count + 2)
        #expect(rows.last?.kind == .layout)
        #expect(rows.last?.recording != first.recording)
        recorder.cancel()
        let ended = rows.count
        attach("editor")
        try await Task.sleep(for: .milliseconds(310))
        #expect(rows.count == ended)
    }
}
