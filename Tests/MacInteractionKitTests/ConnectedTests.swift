import Foundation
import Testing
@testable import MacInteractionKit

private let key = "mik_" + String(repeating: "aZ8_-", count: 6) + "b9"

@Test func connectedServerAcceptsOnlyHTTPSAndLoopbackOrigins() throws {
    for (server, endpoint) in [
        ("https://collector.example", "https://collector.example/v1/batch"),
        ("https://COLLECTOR.EXAMPLE:8443/", "https://collector.example:8443/v1/batch"),
        ("http://127.0.0.1:8123", "http://127.0.0.1:8123/v1/batch"),
        ("http://localhost:8123/", "http://localhost:8123/v1/batch")
    ] {
        let configuration = ConnectedConfiguration(key: key, server: try #require(URL(string: server)))
        #expect(configuration?.endpoint.absoluteString == endpoint)
    }

    for server in [
        "http://collector.example", "http://localhost.example", "http://127.0.0.1.example",
        "http://127.0.0.1:0", "https://collector.example:65536", "https://user@collector.example",
        "https://collector.example/subpath", "https://collector.example/?", "https://collector.example/#",
        "file:///var/tmp", "//collector.example", "collector.example"
    ] {
        let url = try #require(URL(string: server))
        #expect(ConnectedConfiguration(key: key, server: url) == nil, Comment(rawValue: server))
    }
}

@Test func connectedConfigurationRequiresPublicIngestKeyFormat() throws {
    let endpoint = try #require(URL(string: "https://collector.example"))
    for invalid in ["", "mik_short", "mik_" + String(repeating: "é", count: 16), " " + key,
                    key + "\n", String(key.dropLast()) + "/", key.replacingOccurrences(of: "mik_", with: "mit_")] {
        #expect(ConnectedConfiguration(key: invalid, server: endpoint) == nil)
    }
    #expect(ConnectedConfiguration(key: key, server: endpoint)?.key == key)
}

@Test func connectedConfigurationReadsEnvironmentBeforeBundle() {
    let setting = "MACINTERACTIONKIT_TOKEN"
    let bundleKey = "mik_" + String(repeating: "B", count: 32)
    let infoDictionary = [setting: bundleKey]
    let fromEnvironment = ConnectedConfiguration(environment: [setting: key], infoDictionary: infoDictionary)
    #expect(fromEnvironment?.key == key)
    #expect(fromEnvironment?.endpoint.absoluteString == "https://macinteractionkit.ageoflever.com/v1/batch")
    #expect(ConnectedConfiguration(environment: [:], infoDictionary: infoDictionary)?.key == bundleKey)
}

@Test func connectedConfigurationFailsClosedWithoutAValidConfiguredToken() {
    let setting = "MACINTERACTIONKIT_TOKEN"
    for invalid in ["", "mik_short", "$(MACINTERACTIONKIT_TOKEN)"] {
        #expect(ConnectedConfiguration(environment: [setting: invalid], infoDictionary: [setting: key]) == nil)
        #expect(ConnectedConfiguration(environment: [:], infoDictionary: [setting: invalid]) == nil)
    }
    #expect(ConnectedConfiguration(environment: [:], infoDictionary: [setting: 42]) == nil)
    #expect(ConnectedConfiguration(environment: [:], infoDictionary: [:]) == nil)
    #expect(ConnectedConfiguration(environment: [:], infoDictionary: nil) == nil)
}

@Test func connectedConfigurationSupportsConfiguredTokensOnSelfHostedServers() throws {
    let setting = "MACINTERACTIONKIT_TOKEN"
    let loopback = try #require(URL(string: "http://127.0.0.1:8118"))
    let configuration = ConnectedConfiguration(server: loopback, environment: [:], infoDictionary: [setting: key])
    #expect(configuration?.endpoint.absoluteString == "http://127.0.0.1:8118/v1/batch")

    let insecure = try #require(URL(string: "http://collector.example"))
    #expect(ConnectedConfiguration(server: insecure, environment: [setting: key], infoDictionary: nil) == nil)
}

@Test func connectedBatchesRespectWireLimitsAndOrder() throws {
    let small = (1...101).map { interaction($0) }
    let byCount = ConnectedBodies(small)
    #expect(try byCount.chunks.map { try decode($0).count } == [100, 1])
    #expect(!byCount.discardedEvent)

    let largeInventory = (1...512).map { "\($0)" + String(repeating: "a", count: 60) }
    let large = (1...9).map { interaction($0, controls: largeInventory) }
    let byBytes = ConnectedBodies(large)
    #expect(byBytes.chunks.count > 1)
    #expect(byBytes.chunks.allSatisfy { $0.count <= 128 * 1024 })
    #expect(try byBytes.chunks.flatMap(decode).map(\.sequence) == Array(1...9))
    #expect(!byBytes.discardedEvent)

    let oversized = interaction(2, controls: [String(repeating: "a", count: 128 * 1024)])
    let withOversized = ConnectedBodies([small[0], oversized, small[2]])
    #expect(try withOversized.chunks.flatMap(decode).map(\.sequence) == [1, 3])
    #expect(withOversized.discardedEvent)
    #expect(ConnectedBodies([]).chunks.isEmpty)
}

@Test func connectedTransportRetriesOnlyTransientStatuses() {
    #expect(ConnectedTransport.result(for: 204) == .accepted)
    for status in [200, 301, 307, 401, 403, 422] {
        #expect(ConnectedTransport.result(for: status) == .discard)
    }
    for status in [400, 413] {
        #expect(ConnectedTransport.result(for: status) == .invalidBatch)
    }
    for status in [408, 429, 500, 503, 599] {
        #expect(ConnectedTransport.result(for: status) == .retry)
    }
}

@Test func timingCheckpointUsesOnlyTheConnectedWireKind() throws {
    let event = Interaction(schema: 1, app: "app", build: "1", recording: UUID(), sequence: 2,
                            elapsedMS: 30_000, section: "app", kind: .sectionLeft, catalog: nil, controls: nil,
                            role: nil, control: nil, point: nil, viewport: nil, button: nil,
                            keyWindowMS: 30_000, activeMS: 12_000, isTimingCheckpoint: true)
    let legacy = try JSONEncoder().encode(event)
    let legacyEvent = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
    #expect(legacyEvent["kind"] as? String == "sectionLeft")
    #expect(legacyEvent["isTimingCheckpoint"] == nil)
    #expect(try !JSONDecoder().decode(Interaction.self, from: legacy).isTimingCheckpoint)

    let connected = try #require(ConnectedBodies([event]).chunks.first)
    let batch = try #require(JSONSerialization.jsonObject(with: connected) as? [String: Any])
    let wireEvent = try #require((batch["events"] as? [[String: Any]])?.first)
    #expect(wireEvent["kind"] as? String == "sectionTime")
    #expect(wireEvent["keyWindowMS"] as? Int == 30_000)
    #expect(wireEvent["activeMS"] as? Int == 12_000)
    #expect(wireEvent["recording"] as? String == event.recording.uuidString)
    #expect(wireEvent["isTimingCheckpoint"] == nil)
}

private func interaction(_ sequence: Int, controls: [String]? = nil) -> Interaction {
    Interaction(schema: 1, app: "app", build: "1", recording: UUID(), sequence: sequence,
                elapsedMS: 0, section: "app", kind: .sectionEntered, catalog: nil, controls: controls,
                role: nil, control: nil, point: nil, viewport: nil, button: nil, keyWindowMS: nil)
}

private func decode(_ data: Data) throws -> [Interaction] {
    struct Envelope: Decodable { let events: [Interaction] }
    return try JSONDecoder().decode(Envelope.self, from: data).events
}

@Test func connectedTransportBoundsServerRateLimitWaits() {
    #expect(ConnectedTransport.retryDelay(status: 429, seconds: "60") == .seconds(60))
    #expect(ConnectedTransport.retryDelay(status: 503, seconds: "86400") == .seconds(3600))
    for invalid in [nil, "-2", "now", "0"] as [String?] {
        #expect(ConnectedTransport.retryDelay(status: 429, seconds: invalid) == nil)
    }
    #expect(ConnectedTransport.retryDelay(status: 204, seconds: "60") == nil)
}

private actor RejectionProbe {
    var accepted: [Int] = []
    var attempts: [[Int]] = []
    private var interrupted = false

    func post(_ body: Data) throws -> HostedBatchSender.Response {
        let numbers = try decode(body).map(\.sequence)
        attempts.append(numbers)
        guard !numbers.contains(47) else { return .invalidBatch }
        if numbers.first == 48 && !interrupted {
            interrupted = true
            return .retry
        }
        accepted += numbers
        return .accepted
    }
}

@Test func rejectedRowCannotDiscardNeighboursOrDuplicateAcceptedPrefixes() async throws {
    let rows = (43...53).map { interaction($0, controls: []) }
    let server = RejectionProbe()
    let sender = HostedBatchSender { try await server.post($0) }
    #expect(await sender.send(rows) == .retry)
    #expect(await sender.send(rows) == .discard)
    #expect(await server.accepted == Array(43...53).filter { $0 != 47 })
    #expect(await sender.rejectedEventCount == 1)
    #expect(await server.attempts.first == Array(43...53))
}

@Test func rejectedCredentialsDoNotFanOutRequests() async {
    let rows = (43...53).map { interaction($0, controls: []) }
    let server = RejectionProbe()
    let sender = HostedBatchSender { body in
        _ = try await server.post(body)
        return .discard
    }
    #expect(await sender.send(rows) == .discard)
    #expect(await server.attempts.count == 1)
}
