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
        window.orderBack(nil)
        var rows: [Interaction] = []
        let recorder = InteractionRecorder(app: "probe", captureArea: .windowContent, visualReplay: true) {
            rows.append($0)
        }
        func attach(_ section: String?) {
            view.configure(recorder: recorder, section: section, catalog: ["editor", "board"],
                           controls: ["save"], movement: false, paused: section == nil)
        }
        attach("editor")
        try await Task.sleep(for: .milliseconds(550))
        let first = try #require(rows.first { $0.kind == .layout })
        #expect(first.viewport == frame.size)
        #expect(first.nodes?.first { $0.id == "save" }?.rect == [25, 110, 160, 40])
        #expect(rows.map(\.kind) == [.sectionEntered, .layout])
        button.frame.origin.x += 10
        attach("editor")
        try await Task.sleep(for: .milliseconds(520))
        #expect(rows.last?.nodes?.first { $0.id == "save" }?.rect.first == 35)
        let data = try #require(ConnectedBodies(rows).chunks.first)
        #expect(!String(decoding: data, as: UTF8.self).contains("PRIVATE_TITLE"))
        attach(nil)
        let count = rows.count
        button.frame.origin.y += 10
        try await Task.sleep(for: .milliseconds(550))
        #expect(rows.count == count)
        attach("board")
        try await Task.sleep(for: .milliseconds(500))
        #expect(rows.last?.kind == .layout)
        #expect(rows.last?.recording != first.recording)
        recorder.cancel()
        let ended = rows.count
        attach("editor")
        try await Task.sleep(for: .milliseconds(310))
        #expect(rows.count == ended)
    }
}
