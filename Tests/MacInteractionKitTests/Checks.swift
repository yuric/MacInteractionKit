import Foundation
import Testing
@testable import MacInteractionKit

@Test func identifierPolicy() {
    #expect(ProductName.control(nil) == nil)
    #expect(ProductName.control("unrelated-id") == nil)
    #expect(ProductName.control("metric.") == nil)
    #expect(ProductName.control("metric.user@example.com") == nil)
    #expect(ProductName.control("metric.task.start") == "task.start")
    #expect(ProductName.control("metric." + String(repeating: "x", count: 65)) == nil)
}

@Test func timingDoesNotDoubleCount() {
    var interval = Interval()
    interval.setFocused(true, at: 1)
    interval.setFocused(true, at: 2)
    interval.setFocused(false, at: 3)
    interval.setFocused(false, at: 8)
    interval.setFocused(true, at: 10)
    #expect(interval.finish(at: 10.25) == (2250, 2250))
    #expect(interval.finish(at: 14) == (0, 0))
}

@Test func transportAcceptsHTTPSAndRejectsCleartext() throws {
    let item = Interaction(schema: 1, app: "sample", build: "1", recording: UUID(),
                           sequence: 1, elapsedMS: 0, section: "board", kind: .sectionEntered,
                           catalog: ["board"], controls: [], role: nil, control: nil, point: nil,
                           viewport: nil, button: nil, keyWindowMS: nil)
    let url = try #require(URL(string: "https://example.invalid/v1/interactions"))
    let insecure = try #require(URL(string: "http://example.invalid/v1/interactions"))
    #expect(throws: InteractionBatch.Invalid.empty) { try InteractionBatch.request(for: [], to: url) }
    #expect(throws: InteractionBatch.Invalid.endpoint) { try InteractionBatch.request(for: [item], to: insecure) }
    let request = try InteractionBatch.request(for: [item], to: url)
    #expect(request.httpMethod == "POST")
    let bytes = try #require(request.httpBody)
    let values = try JSONDecoder().decode([Interaction].self, from: bytes)
    #expect(values.first?.catalog == ["board"])
}

@Test @MainActor func disabledRecorderIgnoresOutcomes() {
    var sent = 0
    let recorder = InteractionRecorder(app: "tester") { _ in sent += 1 }
    recorder.outcome("never")
    #expect(sent == 0)
}

@Test func activeTimeIgnoresIdleTailsAndBackgroundActivity() {
    var interval = Interval()
    interval.setFocused(true, at: 0)
    interval.setFocused(true, at: 70)
    interval.activity(at: 100)
    interval.setFocused(false, at: 105)
    interval.activity(at: 210)
    interval.setFocused(true, at: 300)
    interval.activity(at: 350)
    let timing = interval.finish(at: 500)
    #expect(timing.key == 305_000)
    #expect(timing.active == 175_000)
}
