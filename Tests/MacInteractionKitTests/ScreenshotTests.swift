import AppKit
import CryptoKit
import ImageIO
import SwiftUI
import Testing
@testable import MacInteractionKit

private let key = "mik_" + String(repeating: "aZ8_-", count: 6) + "b9"
private let hash = String(repeating: "0a", count: 32)

private func frameEvent(_ sha256: String = hash, sequence: Int = 12) -> Interaction {
    Interaction(schema: 1, app: "app", build: "1", recording: UUID(), sequence: sequence, elapsedMS: 5310,
                section: "taskBoard", kind: .frame, catalog: nil, controls: nil, role: nil, control: nil,
                point: nil, viewport: CGSize(width: 1581, height: 961), button: nil, keyWindowMS: nil,
                frame: sha256, pixels: [3162, 1922])
}

private func frame(_ number: Int) -> InteractionFrame {
    let sha256 = String(format: "%064x", number)
    return InteractionFrame(sha256: sha256, jpeg: Data([0xFF, 0xD8, 0xFF, UInt8(number)]), pixels: [1, 1],
                            event: frameEvent(sha256, sequence: number))
}

@Test func frameEventsCarryOnlyTheWireFields() throws {
    let body = try #require(ConnectedBodies([frameEvent()]).chunks.first)
    let text = String(decoding: body, as: UTF8.self)
    #expect(text.contains("\"viewport\":[1581,961]"))
    #expect(text.contains("\"pixels\":[3162,1922]"))
    let batch = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let wire = try #require((batch["events"] as? [[String: Any]])?.first)
    #expect(Set(wire.keys) == ["schema", "app", "build", "recording", "sequence", "elapsedMS", "section", "kind",
                               "viewport", "pixels", "frame"])
    #expect(wire["kind"] as? String == "frame")
    #expect(wire["frame"] as? String == hash)
    let decoded = try JSONDecoder().decode(Interaction.self, from: JSONEncoder().encode(frameEvent()))
    #expect(decoded.kind == .frame && decoded.frame == hash && decoded.pixels == [3162, 1922])
}

@Test func connectedConfigurationBuildsFrameURLsWithTheSameOriginRules() throws {
    for (server, url) in [
        ("https://COLLECTOR.EXAMPLE:8443/", "https://collector.example:8443/v1/frames/" + hash),
        ("http://127.0.0.1:8118", "http://127.0.0.1:8118/v1/frames/" + hash),
        ("http://localhost:8118/", "http://localhost:8118/v1/frames/" + hash)
    ] {
        let configuration = ConnectedConfiguration(key: key, server: try #require(URL(string: server)), screenshots: true)
        #expect(configuration?.screenshots == true)
        #expect(configuration?.frameURL(for: hash)?.absoluteString == url)
        #expect(configuration?.endpoint.path == "/v1/batch")
    }
    let server = try #require(URL(string: "https://collector.example"))
    let configuration = try #require(ConnectedConfiguration(key: key, server: server, screenshots: true))
    for invalid in [hash.uppercased(), String(hash.dropLast()), String(hash.dropLast(2)) + "/.", ""] {
        #expect(configuration.frameURL(for: invalid) == nil)
    }
    #expect(configuration != ConnectedConfiguration(key: key, server: server))
    #expect(ConnectedConfiguration(key: key, server: server)?.screenshots == false)
    for invalid in ["http://collector.example", "https://collector.example/subpath", "https://user@collector.example"] {
        #expect(ConnectedConfiguration(key: key, server: try #require(URL(string: invalid)), screenshots: true) == nil)
    }
    let setting = "MACINTERACTIONKIT_TOKEN"
    #expect(ConnectedConfiguration(screenshots: true, environment: [setting: key], infoDictionary: nil)?.screenshots == true)
}

@Test func frameRequestsPutTheJPEGWithoutCredentials() throws {
    let shot = frame(7)
    for server in ["https://collector.example", "https://collector.example/", "http://127.0.0.1:8118"] {
        let request = try InteractionBatch.frameRequest(for: shot, server: try #require(URL(string: server)))
        #expect(request.url?.absoluteString == server.trimmingCharacters(in: ["/"]) + "/v1/frames/" + shot.sha256)
        #expect(request.httpMethod == "PUT")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "image/jpeg")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.httpBody == shot.jpeg)
        #expect(!request.httpShouldHandleCookies)
    }
    for server in ["http://collector.example", "http://localhost:8118", "https://collector.example/subpath",
                   "https://user@collector.example", "https://collector.example/?q", "https://collector.example/#f"] {
        #expect(throws: InteractionBatch.Invalid.endpoint) {
            try InteractionBatch.frameRequest(for: shot, server: try #require(URL(string: server)))
        }
    }
}

@Test @MainActor func customTransportCallShapeStaysSourceCompatible() {
    let queue = InteractionDelivery { _ in .accepted }
    let outlines = InteractionRecorder(app: "leverage", captureArea: .windowContent, checkpointInterval: .seconds(5),
                                       visualReplay: true) { event in queue.enqueue(event) }
    let screenshots = InteractionRecorder(app: "leverage", captureArea: .windowContent,
                                          checkpointInterval: .seconds(5), visualReplay: true,
                                          screenshots: true) { event in queue.enqueue(event) }
    screenshots.frames = { frame in
        _ = try? InteractionBatch.frameRequest(for: frame, server: URL(string: "https://collector.example")!)
    }
    #expect(!outlines.screenshots && outlines.frames == nil)
    #expect(screenshots.screenshots && screenshots.frames != nil)
    queue.cancel()
}

@Test func pacingCoalescesSpacesAndCapsFrames() {
    let start = ContinuousClock.now
    func at(_ ms: Int) -> ContinuousClock.Instant { start + .milliseconds(ms) }
    var pacing = FramePacing()
    #expect(pacing.next == nil)
    pacing.request(at(400))
    pacing.request(at(500))
    #expect(pacing.next == at(500))
    pacing.request(at(900))
    pacing.request(at(700))
    #expect(pacing.next == at(500))
    pacing.fired(rendered: at(800), emitted: true)
    #expect(pacing.next == at(1100))
    pacing.fired(rendered: nil, emitted: false)
    #expect(pacing.next == nil)
    for _ in 1..<FramePacing.limit {
        pacing.request(at(0))
        pacing.fired(rendered: at(0), emitted: true)
    }
    #expect(pacing.emitted == 400)
    pacing.request(at(2000))
    #expect(pacing.next == nil)
}

@Test func encoderDownscalesAndFallsBackUntilTheImageFits() throws {
    // Noise defeats compression, so this needs the quality and scale fallbacks.
    let (width, height) = (3000, 1875)
    var seed: UInt64 = 42
    let pixels = (0..<(width * height)).map { _ -> UInt32 in
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return UInt32(truncatingIfNeeded: seed >> 32)
    }
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let provider = try #require(CGDataProvider(data: pixels.withUnsafeBytes { Data($0) } as CFData))
    let image = try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                     bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let (jpeg, size) = try #require(Screenshot.encode(image, background: CGColor(gray: 1, alpha: 1)))
    #expect(jpeg.count <= Screenshot.maxBytes)
    #expect(size[0] < 2880 && size[1] < 1800)
    #expect(abs(Double(size[0]) / Double(size[1]) - 1.6) < 0.01)
    #expect(try decode(jpeg).size == size)
}

@Test func frameStatusesMapToDoneRetryOrDrop() {
    #expect(ConnectedTransport.frameResult(for: 204) == .accepted)
    for status in [408, 429, 500, 503, 599] {
        #expect(ConnectedTransport.frameResult(for: status) == .retry)
    }
    for status in [200, 201, 301, 307, 400, 401, 403, 404, 413, 415, 422] {
        #expect(ConnectedTransport.frameResult(for: status) == .discard)
    }
}

private struct DecodedJPEG {
    let size: [Int]
    let bytes: [UInt8]
    /// sRGB components at a point measured from the top left of the image.
    func color(x: Int, y: Int) -> [UInt8] {
        let offset = (y * size[0] + x) * 4
        return Array(bytes[offset..<offset + 3])
    }
}

private func decode(_ jpeg: Data) throws -> DecodedJPEG {
    let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    bytes.withUnsafeMutableBytes { buffer in
        let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return DecodedJPEG(size: [image.width, image.height], bytes: bytes)
}

private func isClose(_ color: [UInt8], to expected: [UInt8]) -> Bool {
    zip(color, expected).allSatisfy { abs(Int($0) - Int($1)) < 40 }
}

@MainActor
private func waitUntil(seconds: Int = 5, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor
struct ScreenshotRecordingTests {
    private final class Swatch: NSView {
        var color: NSColor = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1) { didSet { needsDisplay = true } }
        override func draw(_ dirtyRect: NSRect) {
            color.setFill()
            bounds.fill()
        }
    }

    // Absorb synthetic presses after the recorder's local monitor has seen them.
    private final class ProbeWindow: NSWindow {
        override func sendEvent(_ event: NSEvent) {
            if event.type != .leftMouseDown { super.sendEvent(event) }
        }
    }

    private func window(_ rect: CGRect, background: NSColor) -> NSWindow {
        _ = NSApplication.shared
        let window = ProbeWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.backgroundColor = background
        window.setFrameOrigin(CGPoint(x: -50_000, y: -50_000))
        return window
    }

    @Test func capturesOnlyTheRecordedWindowAfterSectionsAndClicks() async throws {
        let rect = CGRect(x: 0, y: 0, width: 480, height: 300)
        let blue = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
        let window = window(rect, background: blue)
        defer { window.close() }
        let root = NSView(frame: rect)
        window.contentView = root
        let swatch = Swatch(frame: CGRect(x: 0, y: 0, width: 240, height: 300))
        root.addSubview(swatch)
        let view = AttachmentView(frame: rect)
        root.addSubview(view)
        window.orderBack(nil)
        // Another window in front of the same region must never appear in a frame.
        let other = self.window(rect, background: NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        defer { other.close() }
        other.orderFront(nil)

        var rows: [Interaction] = []
        var shots: [InteractionFrame] = []
        let recorder = InteractionRecorder(app: "probe", captureArea: .windowContent, screenshots: true) { rows.append($0) }
        recorder.isFocused = { $0 === window }
        recorder.frames = { shots.append($0) }
        func attach(_ section: String) {
            view.configure(recorder: recorder, section: section, catalog: ["board", "editor"], controls: [],
                           movement: false, paused: false)
        }
        attach("editor")
        try await waitUntil { shots.count == 1 }
        let shot = try #require(shots.first)
        #expect(rows.map(\.kind) == [.sectionEntered, .frame])
        #expect(shot.event.sequence == rows.last?.sequence)
        #expect(shot.event.frame == shot.sha256 && shot.event.pixels == shot.pixels)
        #expect(shot.event.viewport == rect.size)
        #expect(shot.sha256 == SHA256.hash(data: shot.jpeg).map { String(format: "%02x", $0) }.joined())
        #expect(shot.jpeg.prefix(3) == Data([0xFF, 0xD8, 0xFF]))
        #expect(shot.jpeg.count <= 1_048_576)
        let scale = window.backingScaleFactor
        #expect(shot.pixels == [Int(rect.width * scale), Int(rect.height * scale)])
        let image = try decode(shot.jpeg)
        #expect(image.size == shot.pixels)
        #expect(isClose(image.color(x: Int(120 * scale), y: Int(150 * scale)), to: [255, 0, 0]))
        // The transparent part of the content view shows this window's own background.
        #expect(isClose(image.color(x: Int(360 * scale), y: Int(150 * scale)), to: [0, 0, 255]))
        let body = try #require(ConnectedBodies(rows).chunks.first)
        #expect(String(decoding: body, as: UTF8.self).contains("\"viewport\":[480,300]"))

        // An unchanged window is not sent twice, even across a section change.
        attach("board")
        try await Task.sleep(for: .milliseconds(900))
        #expect(shots.count == 1)
        #expect(rows.map(\.kind) == [.sectionEntered, .frame, .sectionLeft, .sectionEntered])

        // A click is followed by the state it produced.
        swatch.color = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
        let press = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: CGPoint(x: 100, y: 100), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        NSApplication.shared.sendEvent(press)
        try await waitUntil { shots.count == 2 }
        #expect(rows.suffix(2).map(\.kind) == [.pointerDown, .frame])
        let next = try #require(shots.last)
        #expect(next.sha256 != shot.sha256 && next.event.section == "board")
        #expect(next.event.recording == shot.event.recording)
        #expect(isClose(try decode(next.jpeg).color(x: Int(120 * scale), y: Int(150 * scale)), to: [0, 255, 0]))

        // Pending work stops with the recorder.
        swatch.color = NSColor(srgbRed: 1, green: 1, blue: 0, alpha: 1)
        NSApplication.shared.sendEvent(press)
        recorder.cancel()
        let ended = rows.count
        attach("editor")
        try await Task.sleep(for: .milliseconds(700))
        #expect(rows.count == ended && shots.count == 2)
    }

    @Test func swiftUIFramesCoverOnlyTheAttachedView() async throws {
        enum Route: String, CaseIterable { case library }
        var shots: [InteractionFrame] = []
        let recorder = InteractionRecorder(app: "probe", screenshots: true) { _ in }
        recorder.isFocused = { _ in true }
        recorder.frames = { shots.append($0) }
        let rect = CGRect(x: 0, y: 0, width: 200, height: 200)
        let window = window(rect, background: .white)
        defer { window.close() }
        let content = VStack(spacing: 0) {
            Color(red: 0, green: 1, blue: 0).frame(width: 200, height: 100)
                .recordInteractions(recorder, section: Route.library, enabled: true)
            Color(red: 1, green: 0, blue: 0).frame(width: 200, height: 100)
        }
        let host = NSHostingView(rootView: content)
        window.contentView = host
        host.frame = rect
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await waitUntil { shots.count == 1 }
        let shot = try #require(shots.first)
        #expect(shot.event.viewport == CGSize(width: 200, height: 100))
        let image = try decode(shot.jpeg)
        for (x, y) in [(0.1, 0.1), (0.5, 0.5), (0.9, 0.9)] {
            let point = (x: Int(Double(image.size[0]) * x), y: Int(Double(image.size[1]) * y))
            #expect(isClose(image.color(x: point.x, y: point.y), to: [0, 255, 0]))
        }
        recorder.cancel()
    }

    @Test func nothingIsRenderedWithoutBothTheFlagAndAHandler() async throws {
        let rect = CGRect(x: 0, y: 0, width: 120, height: 80)
        let window = window(rect, background: .white)
        defer { window.close() }
        let root = NSView(frame: rect)
        window.contentView = root
        let view = AttachmentView(frame: rect)
        root.addSubview(view)
        window.orderBack(nil)
        var rows: [Interaction] = []
        var handled = 0
        let disabled = InteractionRecorder(captureArea: .windowContent) { rows.append($0) }
        disabled.isFocused = { _ in true }
        disabled.frames = { _ in handled += 1 }
        let unhandled = InteractionRecorder(captureArea: .windowContent, screenshots: true) { rows.append($0) }
        unhandled.isFocused = { _ in true }
        for recorder in [disabled, unhandled] {
            view.configure(recorder: recorder, section: "app", catalog: ["app"], controls: [],
                           movement: false, paused: false)
            try await Task.sleep(for: .milliseconds(700))
            view.configure(recorder: nil, section: nil, catalog: [], controls: [], movement: false, paused: false)
        }
        #expect(rows.count == 2 && rows.allSatisfy { $0.kind == .sectionEntered })
        #expect(handled == 0)
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor
struct InteractionFrameDeliveryTests {
    @MainActor
    private final class Collector {
        var attempts: [String] = []
        var script: [DeliveryResult] = []
        var holding = false
        var cancellations = 0
        private var held: CheckedContinuation<DeliveryResult, Never>?

        func put(_ frame: InteractionFrame) async -> DeliveryResult {
            attempts.append(frame.sha256)
            guard holding else { return script.isEmpty ? .accepted : script.removeFirst() }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { held = $0 }
            } onCancel: {
                Task { @MainActor in
                    self.cancellations += 1
                    self.release(.retry)
                }
            }
        }

        func release(_ result: DeliveryResult) {
            holding = false
            held?.resume(returning: result)
            held = nil
        }
    }

    private func uploader(_ collector: Collector) -> InteractionFrameDelivery {
        InteractionFrameDelivery(timing: .init(now: { ContinuousClock.now }, sleepUntil: { _ in }, jitterMultiplier: { 1 })) {
            await collector.put($0)
        }
    }

    @Test func keepsTheNewestEightImagesInOrder() async throws {
        let collector = Collector()
        collector.holding = true
        let uploads = uploader(collector)
        for number in 1...10 { uploads.enqueue(frame(number)) }
        try await waitUntil { collector.attempts.count == 1 }
        #expect(uploads.pendingCount == 8)
        #expect(uploads.droppedCount == 2)
        collector.release(.accepted)
        try await waitUntil { uploads.pendingCount == 0 }
        #expect(collector.attempts == ([1] + Array(4...10)).map { frame($0).sha256 })
        #expect(uploads.droppedCount == 2)
    }

    @Test func retriesTransientFailuresAndDropsPermanentOnes() async throws {
        let collector = Collector()
        collector.script = [.retry, .retry, .accepted, .discard] + Array(repeating: .retry, count: 6)
        let uploads = uploader(collector)
        for number in 1...4 { uploads.enqueue(frame(number)) }
        try await waitUntil { uploads.pendingCount == 0 }
        let hashes = (1...4).map { frame($0).sha256 }
        #expect(collector.attempts == [hashes[0], hashes[0], hashes[0], hashes[1]]
                + Array(repeating: hashes[2], count: 6) + [hashes[3]])
        #expect(uploads.droppedCount == 2)
    }

    @Test func cancelPurgesQueuedImagesAndTheActiveUpload() async throws {
        let collector = Collector()
        collector.holding = true
        let uploads = uploader(collector)
        uploads.enqueue(frame(1))
        uploads.enqueue(frame(2))
        try await waitUntil { collector.attempts.count == 1 }
        uploads.cancel()
        #expect(uploads.pendingCount == 0 && uploads.droppedCount == 2)
        try await waitUntil { collector.cancellations == 1 }
        #expect(collector.cancellations == 1)
        uploads.enqueue(frame(3))
        try await Task.sleep(for: .milliseconds(50))
        #expect(collector.attempts == [frame(1).sha256])
    }
}
