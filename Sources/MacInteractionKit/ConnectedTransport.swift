import Foundation

struct ConnectedConfiguration: Equatable, Sendable {
    let key: String
    let endpoint: URL

    init?(
        server: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) {
        let setting = "MACINTERACTIONKIT_TOKEN"
        guard let key = environment[setting] ?? (infoDictionary?[setting] as? String),
              let server = server ?? URL(string: "https://macinteractionkit.ageoflever.com") else { return nil }
        self.init(key: key, server: server)
    }

    init?(key: String, server: URL) {
        guard key.hasPrefix("mik_"), key.utf8.count == 36, key.utf8.dropFirst(4).allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 95].contains($0)
        }) else { return nil }

        guard var url = URLComponents(url: server, resolvingAgainstBaseURL: true),
              let host = url.host?.lowercased(), !host.isEmpty, let scheme = url.scheme?.lowercased(),
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1"].contains(host)),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.port.map({ (1...65_535).contains($0) }) ?? true,
              url.percentEncodedPath.isEmpty || url.percentEncodedPath == "/"
        else { return nil }

        url.scheme = scheme
        url.host = host
        url.path = "/v1/batch"
        guard let endpoint = url.url else { return nil }
        self.key = key
        self.endpoint = endpoint
    }
}

struct ConnectedBodies {
    private struct TimingCheckpoint: Encodable {
        let schema: Int
        let app: String
        let build: String
        let recording: UUID
        let sequence: Int
        let elapsedMS: Int
        let section: String
        let kind = "sectionTime"
        let keyWindowMS: Int
        let activeMS: Int

        init(_ event: Interaction, keyWindowMS: Int, activeMS: Int) {
            schema = event.schema
            app = event.app
            build = event.build
            recording = event.recording
            sequence = event.sequence
            elapsedMS = event.elapsedMS
            section = event.section
            self.keyWindowMS = keyWindowMS
            self.activeMS = activeMS
        }
    }

    static let maxEvents = 100
    static let maxBytes = 128 * 1024
    private static let maxViewport = 100_000.0

    private static let prefix = Data("{\"events\":[".utf8)
    private static let suffix = Data("]}".utf8)
    private static let comma: UInt8 = 44

    var chunks: [Data] = []
    var discardedEvent = false

    init(_ events: [Interaction]) {
        let encoder = JSONEncoder()
        var body = Self.prefix
        var count = 0
        for event in events {
            guard event.viewport.map({ $0.width <= Self.maxViewport && $0.height <= Self.maxViewport }) ?? true,
                  let encoded = try? Self.encode(event, with: encoder),
                  Self.prefix.count + encoded.count + Self.suffix.count <= Self.maxBytes else {
                discardedEvent = true
                continue
            }
            let extraBytes = (count > 0 ? 1 : 0) + encoded.count + Self.suffix.count
            if count == Self.maxEvents || body.count + extraBytes > Self.maxBytes {
                body.append(Self.suffix)
                chunks.append(body)
                body = Self.prefix
                count = 0
            }
            if count > 0 { body.append(Self.comma) }
            body.append(encoded)
            count += 1
        }
        if count > 0 {
            body.append(Self.suffix)
            chunks.append(body)
        }
    }

    private static func encode(_ event: Interaction, with encoder: JSONEncoder) throws -> Data {
        if event.isTimingCheckpoint, let keyWindowMS = event.keyWindowMS, let activeMS = event.activeMS {
            return try encoder.encode(TimingCheckpoint(event, keyWindowMS: keyWindowMS, activeMS: activeMS))
        }
        return try encoder.encode(event)
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

actor ConnectedTransport {
    private struct BatchID: Equatable {
        let recording: UUID
        let sequence: Int
    }

    private struct PendingBatch {
        let id: BatchID
        var chunks: ArraySlice<Data>
        var discardedEvent: Bool
    }

    private let configuration: ConnectedConfiguration
    private let session: URLSession
    private var pending: PendingBatch?
    private var retryAfter: ContinuousClock.Instant?

    init(configuration: ConnectedConfiguration) {
        self.configuration = configuration
        let settings = URLSessionConfiguration.ephemeral
        settings.httpCookieStorage = nil
        settings.httpShouldSetCookies = false
        settings.urlCache = nil
        settings.urlCredentialStorage = nil
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        settings.timeoutIntervalForResource = 10
        session = URLSession(configuration: settings, delegate: RejectRedirects(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    // InteractionDelivery calls this serially and retries the same logical batch.
    // Keep the failed chunk at the head so accepted chunks are never sent again.
    func send(_ events: [Interaction]) async -> DeliveryResult {
        guard !Task.isCancelled, let first = events.first else { return .discard }
        let id = BatchID(recording: first.recording, sequence: first.sequence)
        var batch: PendingBatch
        if let pending, pending.id == id {
            batch = pending
        } else {
            let bodies = ConnectedBodies(events)
            batch = PendingBatch(id: id, chunks: bodies.chunks[...], discardedEvent: bodies.discardedEvent)
        }
        pending = nil

        while let body = batch.chunks.first {
            do {
                try Task.checkCancellation()
                let result = try await post(body)
                try Task.checkCancellation()
                switch result {
                case .retry:
                    pending = batch
                    return .retry
                case .discard:
                    batch.discardedEvent = true
                case .accepted:
                    break
                }
            } catch {
                guard !Task.isCancelled else { return .discard }
                pending = batch
                return .retry
            }
            batch.chunks.removeFirst()
        }

        return batch.discardedEvent ? .discard : .accepted
    }

    private func post(_ body: Data) async throws -> DeliveryResult {
        if let deadline = retryAfter {
            try await ContinuousClock().sleep(until: deadline)
            retryAfter = nil
        }
        try Task.checkCancellation()
        var request = URLRequest(url: configuration.endpoint, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + configuration.key, forHTTPHeaderField: "Authorization")
        request.httpBody = body
        let (bytes, response) = try await session.bytes(for: request)
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse else { return .retry }
        if let delay = Self.retryDelay(status: http.statusCode, seconds: http.value(forHTTPHeaderField: "Retry-After")) {
            retryAfter = ContinuousClock.now + delay
        }
        return Self.result(for: http.statusCode)
    }

    // The service uses delta-seconds for backpressure. Keep a bounded, cancellable
    // deadline across batches even if the retry limit is reached.
    static func retryDelay(status: Int, seconds: String?) -> Duration? {
        guard status == 429 || status == 503, let seconds, let value = Int(seconds), value > 0 else { return nil }
        return .seconds(min(value, 3600))
    }

    static func result(for status: Int) -> DeliveryResult {
        switch status {
        case 204: .accepted
        case 408, 429, 500...599: .retry
        default: .discard
        }
    }
}
