import AppKit
import MacInteractionKit
import SwiftUI

private final class ConnectedFixtureApplication: NSApplication {
    override var isActive: Bool { true }
}

private final class ConnectedFixtureWindow: FixtureWindow {
    var simulatedFocus = false
    override var isKeyWindow: Bool { simulatedFocus }
}

@MainActor
@Observable
private final class ConnectedModel {
    var key = "mik_" + String(repeating: "a", count: 32)
    var server: URL
    var enabled = false
    var movement = true
    var visualReplay = false
    var paused = false
    var defaultSection = false
    var section = Section.board
    var confirms = 0

    init(server: URL) { self.server = server }
}

private struct ConnectedControls: View {
    @Environment(\.macInteractionOutcome) private var outcome
    let model: ConnectedModel

    var body: some View {
        Button("PRIVATE_CONNECTED_ACTION") {}
            .interactionID("connected.action")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: model.confirms) { _, _ in outcome("connected.confirmed") }
    }
}

private struct ConnectedExample: View {
    let model: ConnectedModel

    var body: some View {
        if model.defaultSection {
            ConnectedControls(model: model)
                .macInteractionKit(model.key, enabled: model.enabled, paused: model.paused, server: model.server)
        } else {
            ConnectedControls(model: model)
                .macInteractionKit(model.key, section: model.section, enabled: model.enabled,
                                   movement: model.movement, paused: model.paused,
                                   visualReplay: model.visualReplay, server: model.server)
        }
    }
}

@MainActor
func checkConnectedCapture(firstPort: UInt16, secondPort: UInt16, receiptDirectory: String) async throws {
    let app = ConnectedFixtureApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    precondition(app.isActive)
    let model = ConnectedModel(server: URL(string: "http://localhost:\(firstPort)")!)
    let rect = NSRect(x: 0, y: 0, width: 320, height: 180)
    let w = ConnectedFixtureWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    w.setFrameOrigin(NSPoint(x: -50000, y: -50000))
    w.orderBack(nil)
    let originalMovement = w.acceptsMouseMovedEvents
    let view = NSHostingView(rootView: ConnectedExample(model: model))
    w.contentView = view
    view.frame = rect

    func settle() {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    }

    func send(_ type: NSEvent.EventType = .leftMouseDown) {
        let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: 160, y: 90), modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: w.windowNumber, context: nil, eventNumber: 0,
                                      clickCount: 1, pressure: 1)!
        app.sendEvent(event)
    }

    func awaitReceipt(_ name: String) async throws {
        let path = URL(fileURLWithPath: receiptDirectory, isDirectory: true).appendingPathComponent(name).path
        let receiptDeadline = ContinuousClock.now + .seconds(4)
        while !FileManager.default.fileExists(atPath: path) {
            precondition(ContinuousClock.now < receiptDeadline, "Receiver did not acknowledge \(name)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    settle()
    precondition(w.acceptsMouseMovedEvents == originalMovement)
    send()
    model.confirms += 1
    settle()

    // Withdraw with a nonempty partial batch. Keep the app alive through its flush deadline.
    model.enabled = true
    settle()
    precondition(w.acceptsMouseMovedEvents)
    try await awaitReceipt("original-entry-1")
    send()
    send(.mouseMoved)
    model.enabled = false
    settle()
    precondition(w.acceptsMouseMovedEvents == originalMovement)
    send()
    model.confirms += 1
    settle()

    // Both project and origin changes must purge the old partial batch.
    model.enabled = true
    settle()
    try await awaitReceipt("original-entry-2")
    send()
    model.key = "mik_" + String(repeating: "b", count: 32)
    settle()
    try await awaitReceipt("original-entry-3")
    send()
    model.server = URL(string: "http://127.0.0.1:\(secondPort)")!
    model.movement = false
    settle()
    let purgeDeadline = ContinuousClock.now + .seconds(12)
    precondition(w.acceptsMouseMovedEvents == originalMovement)
    send()
    send(.mouseMoved)

    model.section = .reports
    settle()
    send()
    model.confirms += 1
    settle()
    model.paused = true
    settle()
    send()
    model.confirms += 1
    settle()
    model.paused = false
    settle()

    // 8 lifecycle, pointer and outcome events precede these 42 presses.
    for _ in 0..<42 { send() }
    model.paused = true
    settle()
    try await awaitReceipt("approved-close")

    // The receiver changes to a redirect for this key. It must not escape to the first origin.
    model.key = "mik_" + String(repeating: "c", count: 32)
    model.paused = false
    settle()
    try await awaitReceipt("redirect-request-received")

    // The receiver returns a retryable response after withdrawal; no retry can follow it.
    model.key = "mik_" + String(repeating: "d", count: 32)
    settle()
    send()
    try await awaitReceipt("withdrawn-request-received")
    model.enabled = false
    settle()
    model.confirms += 1
    settle()

    // The default section emits timing on focus loss without ending the visit.
    // A later pause closes the section with only the time after focus returned.
    w.simulatedFocus = true
    model.key = "mik_" + String(repeating: "e", count: 32)
    model.defaultSection = true
    model.enabled = true
    settle()
    try await awaitReceipt("timing-entry")
    w.simulatedFocus = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: w)
    settle()
    try await awaitReceipt("timing-checkpoint")
    w.simulatedFocus = true
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: w)
    settle()
    model.paused = true
    settle()
    try await awaitReceipt("timing-left")
    model.paused = false
    settle()
    try await awaitReceipt("timing-resumed")

    send()
    w.contentView = nil
    settle()
    // Exercise both public visual entry points with new, independent sessions.
    let waitForStaleDelivery = max(purgeDeadline, ContinuousClock.now + .seconds(11))
    model.defaultSection = false
    model.key = "mik_" + String(repeating: "f", count: 32)
    model.visualReplay = true
    model.movement = false
    let visualView = NSHostingView(rootView: ConnectedExample(model: model))
    w.contentView = visualView
    visualView.frame = rect
    visualView.layoutSubtreeIfNeeded()
    settle()
    send()
    model.paused = true
    settle()
    try await awaitReceipt("swiftui-visual")
    send()
    w.contentView = nil

    let root = NSView(frame: rect)
    let action = NSButton(title: "PRIVATE_APPKIT_TITLE", target: nil, action: nil)
    action.frame = NSRect(x: 90, y: 70, width: 140, height: 40)
    root.addSubview(action)
    w.contentView = root
    let native = MacInteractionWindow(w, projectKey: "mik_" + String(repeating: "g", count: 32),
                                      enabled: false, visualReplay: true, server: model.server)!
    native.identify(action, as: "native.save")
    send()
    native.update(section: "editor", enabled: true)
    settle()
    send()
    native.outcome("save.done")
    native.update(enabled: true, paused: true)
    try await awaitReceipt("appkit-visual")
    send()
    native.stop()
    precondition(w.acceptsMouseMovedEvents == originalMovement)
    // Keep the detached hosting view alive past the queued pointer event's deadline.
    try await ContinuousClock().sleep(until: waitForStaleDelivery)
    withExtendedLifetime(view) {}
    print("PASS. Offscreen connected capture exercised the public modifier.")
}
