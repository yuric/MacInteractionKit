import AppKit
import Testing
@testable import MacInteractionKit

@MainActor
private final class ProbeWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type != .leftMouseDown && event.type != .mouseMoved { super.sendEvent(event) }
    }
}

@MainActor
private func withInsetAttachment(_ check: (AttachmentView, (Double, NSEvent.EventType) -> Void) -> Void) {
    let app = NSApplication.shared
    let rect = NSRect(x: 0, y: 0, width: 1581, height: 930)
    let window = ProbeWindow(contentRect: rect, styleMask: [.titled, .fullSizeContentView],
                             backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.setFrameOrigin(NSPoint(x: -50000, y: -50000))
    window.orderBack(nil)
    let root = NSView(frame: rect)
    window.contentView = root
    let view = AttachmentView(frame: NSRect(x: 0, y: 0, width: 1581, height: 910))
    view.clipsToBounds = false
    root.addSubview(view)
    root.layoutSubtreeIfNeeded()
    check(view) { y, type in
        let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: 300, y: y), modifierFlags: [],
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        app.sendEvent(event)
    }
}

@Test @MainActor func visibleRegionBeyondBoundsDoesNotPoisonAViewBatch() {
    withInsetAttachment { view, mouse in
        var stream: [Interaction] = []
        let recorder = InteractionRecorder(app: "probe") { stream.append($0) }
        view.configure(recorder: recorder, section: "rules", catalog: [], controls: [], movement: true, paused: false)
        mouse(925, .mouseMoved)
        mouse(920, .leftMouseDown)
        mouse(879, .leftMouseDown)
        recorder.finish()
        #expect(stream.compactMap(\.point) == [CGPoint(x: 300, y: 31)])
        #expect(stream.map(\.kind) == [.sectionEntered, .pointerDown, .sectionLeft])
        #expect(stream.map(\.sequence) == [1, 2, 3])
    }
}

@Test @MainActor func fullWindowUsesContentCoordinatesAcrossAnInset() {
    withInsetAttachment { view, mouse in
        var stream: [Interaction] = []
        let recorder = InteractionRecorder(app: "probe", captureArea: .windowContent) { stream.append($0) }
        view.configure(recorder: recorder, section: "rules", catalog: [], controls: [], movement: true, paused: false)
        mouse(925, .mouseMoved)
        mouse(920, .leftMouseDown)
        mouse(879, .leftMouseDown)
        mouse(935, .leftMouseDown)
        recorder.finish()
        #expect(stream.compactMap(\.point) == [5, 10, 51].map { CGPoint(x: 300, y: $0) })
        #expect(stream.compactMap(\.viewport).allSatisfy { $0 == CGSize(width: 1581, height: 930) })
        #expect(stream.map(\.kind) == [.sectionEntered, .movement, .pointerDown, .pointerDown, .sectionLeft])
        #expect(stream.map(\.sequence) == Array(1...5))
    }
}
