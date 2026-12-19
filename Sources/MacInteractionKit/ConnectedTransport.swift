import Foundation

struct ConnectedConfiguration: Equatable, Sendable {
    let key: String
    let endpoint: URL
    let frames: URL
    let visualReplay: Bool
    let screenshots: Bool

    init?(
        server: URL? = nil, visualReplay: Bool = false, screenshots: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) {
        let setting = "MACINTERACTIONKIT_TOKEN"
        guard let key = environment[setting] ?? (infoDictionary?[setting] as? String),
              let server = server ?? URL(string: "https://macinteractionkit.ageoflever.com") else { return nil }
        self.init(key: key, server: server, visualReplay: visualReplay, screenshots: screenshots)
    }

    init?(key: String, server: URL, visualReplay: Bool = false, screenshots: Bool = false) {
        self.visualReplay = visualReplay
        self.screenshots = screenshots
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
        url.path = "/v1/frames/"
        guard let frames = url.url else { return nil }
        self.key = key
        self.endpoint = endpoint
        self.frames = frames
    }

    func frameURL(for sha256: String) -> URL? {
        guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return frames.appendingPathComponent(sha256)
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

    var groups: [ArraySlice<Data>] = []
    var chunks: [Data] { groups.map(Self.body) }
    var discardedEvent = false

    init(_ events: [Interaction]) {
        let encoder = JSONEncoder()
        var rows: [Data] = []
        var size = Self.prefix.count + Self.suffix.count
        for event in events {
            guard event.viewport.map({ $0.width <= Self.maxViewport && $0.height <= Self.maxViewport }) ?? true,
                  let encoded = try? Self.encode(event, with: encoder),
                  Self.prefix.count + encoded.count + Self.suffix.count <= Self.maxBytes else {
                discardedEvent = true
                continue
            }
            if rows.count == Self.maxEvents || size + encoded.count + 1 > Self.maxBytes {
                if !rows.isEmpty { groups.append(rows[...]) }
                rows = []
                size = Self.prefix.count + Self.suffix.count
            }
            size += encoded.count + (rows.isEmpty ? 0 : 1)
            rows.append(encoded)
        }
        if !rows.isEmpty { groups.append(rows[...]) }
    }

    static func body(_ rows: ArraySlice<Data>) -> Data {
        var body = prefix
        for (index, row) in rows.enumerated() {
            if index > 0 { body.append(comma) }
            body.append(row)
        }
        body.append(suffix)
        return body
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
    private let configuration: ConnectedConfiguration
    private let session: URLSession
    private let uploads: URLSession
    private var retryAfter: ContinuousClock.Instant?
    // Frame limits are separate on the collector, so they never hold back event batches.
    private var frameRetryAfter: ContinuousClock.Instant?

    init(configuration: ConnectedConfiguration) {
        self.configuration = configuration
        session = Self.session(timeout: 10)
        // A 1 MiB image can take longer than a batch on a slow uplink.
        uploads = Self.session(timeout: 60)
    }

    deinit {
        session.invalidateAndCancel()
        uploads.invalidateAndCancel()
    }

    private static func session(timeout: TimeInterval) -> URLSession {
        let settings = URLSessionConfiguration.ephemeral
        settings.httpCookieStorage = nil
        settings.httpShouldSetCookies = false
        settings.urlCache = nil
        settings.urlCredentialStorage = nil
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        settings.timeoutIntervalForResource = timeout
        return URLSession(configuration: settings, delegate: RejectRedirects(), delegateQueue: nil)
    }

    func post(_ body: Data) async throws -> HostedBatchSender.Response {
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

    /// Waits for both the batch and the frame Retry-After deadlines. Throws on transport errors.
    func put(_ frame: InteractionFrame) async throws -> FrameUploader.Result {
        guard let url = configuration.frameURL(for: frame.sha256) else { return .drop }
        if let deadline = [retryAfter, frameRetryAfter].compactMap({ $0 }).max() {
            try await ContinuousClock().sleep(until: deadline)
        }
        try Task.checkCancellation()
        var request = InteractionBatch.frameRequest(for: frame, at: url)
        request.setValue("Bearer " + configuration.key, forHTTPHeaderField: "Authorization")
        let (_, response) = try await uploads.data(for: request)
        guard let http = response as? HTTPURLResponse else { return .retry }
        if let delay = Self.retryDelay(status: http.statusCode, seconds: http.value(forHTTPHeaderField: "Retry-After")) {
            frameRetryAfter = ContinuousClock.now + delay
        }
        return Self.frameResult(for: http.statusCode)
    }

    static func frameResult(for status: Int) -> FrameUploader.Result {
        switch status {
        case 204: .done
        case 408, 429, 500...599: .retry
        default: .drop
        }
    }

    // The service uses delta-seconds for backpressure. Keep a bounded, cancellable
    // deadline across batches even if the retry limit is reached.
    static func retryDelay(status: Int, seconds: String?) -> Duration? {
        guard status == 429 || status == 503, let seconds, let value = Int(seconds), value > 0 else { return nil }
        return .seconds(min(value, 3600))
    }

    static func result(for status: Int) -> HostedBatchSender.Response {
        switch status {
        case 204: .accepted
        case 400, 413: .invalidBatch
        case 408, 429, 500...599: .retry
        default: .discard
        }
    }
}
