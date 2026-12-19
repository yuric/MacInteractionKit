import AppKit
import SwiftUI

/// A per-window, opt-in recorder. The host owns transport, storage and consent.
@MainActor
public final class InteractionRecorder {
    public enum CaptureArea: Sendable {
        /// Restrict capture to the attached view, even if drawing can extend outside it.
        case view
        /// For a root attachment only. Every eligible point in the window content is in scope.
        case windowContent
    }

    let visualReplay: Bool
    let screenshots: Bool
    /// Receives each screenshot after its `frame` event reached the receive callback.
    /// Upload it with `InteractionBatch.frameRequest(for:server:)` and the app's own
    /// authorization. Nothing is rendered unless screenshots are enabled and this is set.
    public var frames: (@MainActor (InteractionFrame) -> Void)?
    // A test runner cannot become the active app.
    var isFocused: @MainActor (NSWindow) -> Bool = { NSApp.isActive && $0.isKeyWindow }
    private var pacing = FramePacing()
    private var frameTask: Task<Void, Never>?
    private var lastFrame: String?
    private var lastLayout: VisualLayout?
    private var visualTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var readingLayout = false
    private let captureArea: CaptureArea
    private let app: String
    private let build: String
    private let emit: (Interaction) -> Void
    private let checkpointInterval: Duration?
    private var recording = UUID()
    private let origin = SuspendingClock.now
    private var start: TimeInterval = 0
    private var sequence = 0
    private var interval = Interval()
    private var section: String?
    private var currentControls: [String] = []
    private var lastMove: TimeInterval?
    private weak var host: AttachmentView?
    private weak var observed: NSWindow?
    private var monitor: Any?
    private var notifications: [NSObjectProtocol] = []
    private var changedMovement = false
    private var movement = false
    private var axReady = false
    private var cancelled = false
    private var checkpointTask: Task<Void, Never>?

    /// Pass a positive interval to send incremental timing at that cadence and on blur.
    /// Use HostedBatchSender to encode these deltas as sectionTime for the hosted service.
    /// With `screenshots`, also set `frames` to receive JPEGs of the recorded surface.
    public init(app: StaticString, captureArea: CaptureArea = .view, checkpointInterval: Duration? = nil,
                visualReplay: Bool = false, screenshots: Bool = false,
                receive: @escaping @MainActor (Interaction) -> Void) {
        self.visualReplay = visualReplay
        self.screenshots = screenshots
        self.captureArea = captureArea
        self.app = app.description
        self.build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
        self.emit = receive
        self.checkpointInterval = checkpointInterval.flatMap { $0 > .zero ? $0 : nil }
    }

    init(visualReplay: Bool = false, captureArea: CaptureArea = .view, screenshots: Bool = false,
         receive: @escaping @MainActor (Interaction) -> Void) {
        self.visualReplay = visualReplay
        self.screenshots = screenshots
        app = Bundle.main.bundleIdentifier.flatMap { ProductName.checked($0, maxLength: 160) } ?? "app"
        build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            .flatMap { ProductName.checked($0, maxLength: 160) } ?? "dev"
        emit = receive
        self.captureArea = captureArea
        checkpointInterval = .seconds(30)
    }

    deinit {
        checkpointTask?.cancel()
        visualTask?.cancel()
        refreshTask?.cancel()
        frameTask?.cancel()
    }

    private var now: TimeInterval {
        let span = origin.duration(to: .now).components
        return Double(span.seconds) + Double(span.attoseconds) / 1e18
    }

    /// Add this only where the app knows something a pointer cannot prove.
    public func outcome(_ name: StaticString) {
        guard let id = ProductName.checked(name.description) else { return }
        send(.outcome, control: id)
    }

    /// Close the current interval while consent is still valid. A future view update
    /// may start a new recording. Use cancel() instead when revoking consent.
    public func finish() {
        if section != nil { send(.sectionLeft, duration: interval.finish(at: now)) }
        stop()
    }

    /// Immediately stop monitoring. Even a stale view cannot reconnect this instance.
    public func cancel() {
        cancelled = true
        stop()
    }

    func connect(_ view: AttachmentView, section name: String?, movement moves: Bool) {
        guard !cancelled, let name, let window = view.window else { disconnect(view); return }
        if view !== host || observed !== window {
            stop()
            host = view
            observed = window
            start = now
            recording = UUID()
            sequence = 0
            // Resolve only this process's own accessibility hierarchy.
            var role: CFTypeRef?
            axReady = AXUIElementCopyAttributeValue(
                AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role
            ) == .success
            observeFocus(window)
            let mask: NSEvent.EventTypeMask = [
                .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved, .scrollWheel,
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
            ]
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                MainActor.assumeIsolated { self?.observe(event) }
                return event
            }
        }
        if moves != movement {
            if moves && !window.acceptsMouseMovedEvents {
                window.acceptsMouseMovedEvents = true
                changedMovement = true
            } else if !moves && changedMovement {
                window.acceptsMouseMovedEvents = false
                changedMovement = false
            }
            movement = moves
            lastMove = nil
        }
        if name != section {
            if section != nil { send(.sectionLeft, duration: interval.finish(at: now)) }
            section = name
            lastLayout = nil
            updateFocus()
            currentControls = view.controls
            send(.sectionEntered, catalog: sequence == 0 ? view.catalog : nil, controls: currentControls)
            requestFrame(after: .milliseconds(400))
        } else if currentControls != view.controls {
            currentControls = view.controls
            send(.controlsChanged, controls: currentControls)
        }
        guard visualReplay else { return }
        scheduleLayout()
        if visualTask == nil {
            // Catch changes in untagged native controls even if SwiftUI did not update.
            visualTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self else { return }
                    if self.observed?.isKeyWindow == true && NSApp.isActive { self.captureLayout() }
                }
            }
        }
    }

    private func scheduleLayout() {
        guard visualReplay, refreshTask == nil, section != nil else { return }
        // Never walk an accessibility tree inside a SwiftUI view update.
        refreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.refreshTask = nil
            self.captureLayout()
        }
    }

    private func captureLayout() {
        guard visualReplay, !readingLayout, let host, let section, let w = observed, host.window === w,
              w.isVisible, !w.isMiniaturized, w.alphaValue > 0, w.attachedSheet == nil, w.sheetParent == nil,
              !host.isHiddenOrHasHiddenAncestor,
              let surface = captureArea == .windowContent ? w.contentView : host else { return }
        readingLayout = true
        defer { readingLayout = false }
        guard let layout = VisualLayout(surface: surface, host: host, allowedIDs: Set(currentControls)),
              layout != lastLayout, self.host === host, self.section == section, !cancelled,
              w.attachedSheet == nil else { return }
        lastLayout = layout
        send(.layout, size: layout.viewport, nodes: layout.nodes)
    }

    func disconnect(_ view: AttachmentView) {
        if host === view { stop() }
    }

    private func stop() {
        // Detachment also covers withdrawal. Never flush a final event after consent ends.
        checkpointTask?.cancel()
        checkpointTask = nil
        visualTask?.cancel()
        visualTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        frameTask?.cancel()
        frameTask = nil
        pacing = FramePacing()
        lastFrame = nil
        lastLayout = nil
        section = nil
        currentControls = []
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        notifications.forEach(NotificationCenter.default.removeObserver)
        notifications.removeAll()
        if changedMovement { observed?.acceptsMouseMovedEvents = false }
        observed = nil
        host = nil
        changedMovement = false
        movement = false
        lastMove = nil
        interval = Interval()
    }

    private func observeFocus(_ window: NSWindow) {
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, from sender: AnyObject) {
            notifications.append(center.addObserver(forName: name, object: sender, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.updateFocus() }
            })
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification] {
            observe(name, from: window)
        }
        for (name, sender) in [(NSWindow.willCloseNotification, window as AnyObject),
                               (NSApplication.willTerminateNotification, NSApp as AnyObject)] {
            notifications.append(center.addObserver(forName: name, object: sender, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.finish() }
            })
        }
        observe(NSApplication.didBecomeActiveNotification, from: NSApp)
        observe(NSApplication.didResignActiveNotification, from: NSApp)
    }

    private func updateFocus() {
        guard let w = observed else { return }
        let focused = NSApp.isActive && w.isKeyWindow && w.isVisible && !w.isMiniaturized
            && w.attachedSheet == nil
        let time = now
        interval.setFocused(focused, at: time)
        if focused { scheduleLayout() }
        guard let checkpointInterval else { return }
        if !focused {
            guard let checkpointTask else { return }
            checkpointTask.cancel()
            self.checkpointTask = nil
            emitCheckpoint(at: time)
        } else if checkpointTask == nil {
            checkpointTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: checkpointInterval, clock: SuspendingClock())
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, let self else { return }
                    self.emitCheckpoint(at: self.now)
                }
            }
        }
    }

    private func emitCheckpoint(at time: TimeInterval) {
        let duration = interval.checkpoint(at: time)
        if duration.key > 0 { send(.sectionLeft, duration: duration, checkpoint: true) }
    }

    private func observe(_ e: NSEvent) {
        guard let w = observed, e.window === w, w.isVisible, w.attachedSheet == nil,
              let host, host.window === w, !host.isHiddenOrHasHiddenAncestor else { return }
        let press = e.type == .leftMouseDown || e.type == .rightMouseDown || e.type == .otherMouseDown
        guard press || e.type == .scrollWheel || (movement && (lastMove.map { e.timestamp - $0 >= 0.1 } ?? true)) else { return }
        // An unclipped NSView's visibleRect can extend past its bounds. Use the
        // same reference view for hit testing, the point and its viewport.
        guard let surface = captureArea == .windowContent ? w.contentView : host else { return }
        let local = surface.convert(e.locationInWindow, from: nil)
        let bounds = surface.bounds
        guard bounds.contains(local), surface.visibleRect.contains(local),
              bounds.width > 0, bounds.height > 0, bounds.width.isFinite, bounds.height.isFinite else { return }
        interval.activity(at: now)
        guard e.type != .scrollWheel else { scheduleLayout(); return }
        let point = CGPoint(x: (local.x - bounds.minX).rounded(),
                            y: (surface.isFlipped ? local.y - bounds.minY : bounds.maxY - local.y).rounded())
        if !press {
            lastMove = e.timestamp
            send(.movement, point: point, size: bounds.size)
            return
        }
        // Take the pre-action layout before the control can change the current view.
        captureLayout()
        scheduleLayout()
        let screenPoint = w.convertPoint(toScreen: e.locationInWindow)
        let target = axReady ? Self.control(at: screenPoint, in: w) : nil
        let id = target?.name.flatMap { currentControls.contains($0) ? $0 : nil }
        let marker = lastLayout?.control(at: point).flatMap { currentControls.contains($0) ? $0 : nil }
        send(.pointerDown, role: target?.role, control: id ?? marker, point: point, size: bounds.size,
             button: e.buttonNumber)
        // Show the result of the click, not the state it was made on.
        requestFrame(after: .milliseconds(350))
    }

    private func requestFrame(after delay: Duration) {
        guard screenshots, frames != nil, !cancelled, section != nil else { return }
        pacing.request(ContinuousClock.now + delay)
        guard frameTask == nil else { return }
        frameTask = Task { [weak self] in
            while !Task.isCancelled, let due = self?.pacing.next {
                if ContinuousClock.now >= due {
                    self?.captureFrame()
                    continue
                }
                do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.frameTask = nil
        }
    }

    private func captureFrame() {
        guard screenshots, frames != nil, !cancelled, let host, let section, let w = observed, host.window === w,
              isFocused(w), w.isVisible, !w.isMiniaturized, w.alphaValue > 0, w.attachedSheet == nil,
              w.sheetParent == nil, !host.isHiddenOrHasHiddenAncestor,
              let surface = captureArea == .windowContent ? w.contentView : host else {
            pacing.fired(rendered: nil, emitted: false)
            return
        }
        let shot = Screenshot(surface: surface, in: w)
        // Drawing can run a view update that moves, pauses or withdraws the recorder.
        let current = self.host === host && self.section == section && !cancelled && w.attachedSheet == nil
        let fresh = current && shot != nil && shot?.sha256 != lastFrame
        pacing.fired(rendered: ContinuousClock.now, emitted: fresh)
        guard fresh, let shot else { return }
        lastFrame = shot.sha256
        guard let event = send(.frame, size: shot.viewport, frame: shot.sha256, pixels: shot.pixels),
              !cancelled, self.host === host else { return }
        frames?(InteractionFrame(sha256: shot.sha256, jpeg: shot.jpeg, pixels: shot.pixels, event: event))
    }

    // Match interactive roles only. Never query titles, values, labels or text.
    private static func control(at point: CGPoint, in window: NSWindow) -> (role: String, name: String?)? {
        var item = window.accessibilityHitTest(point) as AnyObject?
        for _ in 0..<12 {
            guard let node = item, node.responds(to: #selector(NSAccessibilityProtocol.accessibilityRole)),
                  let role = node.accessibilityRole()?.rawValue else { break }
            switch role {
            case "AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton",
                 "AXSlider", "AXLink", "AXTab", "AXSwitch", "AXRow", "AXIncrementor":
                let id = node.responds(to: #selector(NSAccessibilityElementProtocol.accessibilityIdentifier))
                    ? node.accessibilityIdentifier() : nil
                return (role, ProductName.control(id))
            default:
                guard node.responds(to: #selector(NSAccessibilityProtocol.accessibilityParent)) else { return nil }
                item = node.accessibilityParent() as AnyObject?
            }
        }
        return nil
    }

    @discardableResult
    private func send(_ kind: Interaction.Kind, catalog: [String]? = nil, controls: [String]? = nil,
                      role: String? = nil, control: String? = nil,
                      point: CGPoint? = nil, size: CGSize? = nil, button: Int? = nil,
                      duration: (key: Int, active: Int)? = nil, checkpoint: Bool = false,
                      nodes: [Interaction.LayoutNode]? = nil, frame: String? = nil, pixels: [Int]? = nil) -> Interaction? {
        guard let section else { return nil }
        sequence += 1
        let event = Interaction(schema: 1, app: app, build: build, recording: recording, sequence: sequence,
                                elapsedMS: Int((now - start) * 1000), section: section, kind: kind,
                                catalog: catalog, controls: controls, role: role, control: control, point: point,
                                viewport: size, button: button, keyWindowMS: duration?.key, activeMS: duration?.active,
                                nodes: nodes, frame: frame, pixels: pixels, isTimingCheckpoint: checkpoint)
        emit(event)
        return event
    }
}

struct Attachment: NSViewRepresentable {
    let recorder: InteractionRecorder?
    let section: String?
    let catalog: [String]
    let controls: [String]
    let movement: Bool
    let paused: Bool
    let frames: [TaggedFrame]
    func makeNSView(context: Context) -> AttachmentView { AttachmentView() }
    func updateNSView(_ view: AttachmentView, context: Context) {
        view.configure(recorder: recorder, section: section, catalog: catalog, controls: controls,
                       movement: movement, paused: paused, frames: frames)
    }
    static func dismantleNSView(_ view: AttachmentView, coordinator: ()) {
        view.recorder?.disconnect(view)
        view.recorder = nil
    }
}

final class AttachmentView: NSView {
    var recorder: InteractionRecorder?
    var section: String?
    var catalog: [String] = []
    var controls: [String] = []
    var movement = false
    var frames: [TaggedFrame] = []
    var windowChanged: ((AttachmentView) -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowChanged?(self)
        refresh()
    }
    func refresh() { recorder?.connect(self, section: section, movement: movement) }

    func configure(recorder: InteractionRecorder?, section: String?, catalog: [String],
                   controls: [String], movement: Bool, paused: Bool, frames: [TaggedFrame] = []) {
        if self.recorder !== recorder { self.recorder?.disconnect(self) }
        if paused, self.section != nil { recorder?.finish() }
        self.recorder = recorder
        self.section = section
        self.catalog = Array(catalog.prefix(512))
        self.controls = Array(controls.prefix(512))
        self.movement = movement
        self.frames = frames
        refresh()
    }
}
