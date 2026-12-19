/// Uploads screenshot bytes one at a time beside the ordered event queue, never inside
/// it. At most eight images wait, including the one sending, and a full queue drops its
/// oldest. A `.retry` result is retried five times with backoff, then the image is dropped,
/// because a newer image is worth more than an old one. Feed it from
/// `InteractionRecorder.frames` and keep the instance alive while sharing is on.
@MainActor
public final class InteractionFrameDelivery {
    public static let capacity = 8
    private let put: @Sendable (InteractionFrame) async -> DeliveryResult
    private let timing: InteractionDelivery.Timing
    private var queue: [InteractionFrame] = []
    private var task: Task<Void, Never>?
    private var isCancelled = false

    /// Images waiting, including the one sending.
    public var pendingCount: Int { queue.count + (task == nil ? 0 : 1) }
    /// Images dropped for overflow, a discard result, exhausted retries or cancellation.
    public private(set) var droppedCount = 0

    /// `put` uploads one image, for example with `InteractionBatch.frameRequest(for:server:)`,
    /// and returns `.accepted` for HTTP 204, `.retry` for 408, 429 and 5xx, else `.discard`.
    /// Honor Retry-After inside `put`. It must return promptly once its task is cancelled.
    public convenience init(put: @escaping @Sendable (InteractionFrame) async -> DeliveryResult) {
        self.init(timing: .continuous, put: put)
    }

    init(timing: InteractionDelivery.Timing, put: @escaping @Sendable (InteractionFrame) async -> DeliveryResult) {
        self.timing = timing
        self.put = put
    }

    deinit {
        task?.cancel()
    }

    public func enqueue(_ frame: InteractionFrame) {
        guard !isCancelled else { return }
        if pendingCount == Self.capacity, !queue.isEmpty {
            queue.removeFirst()
            droppedCount += 1
        }
        queue.append(frame)
        startIfReady()
    }

    /// Purges waiting images and cancels the active upload. Call it when consent is withdrawn.
    public func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        droppedCount += pendingCount
        queue.removeAll()
        task?.cancel()
        task = nil
    }

    private func startIfReady() {
        guard task == nil, !queue.isEmpty else { return }
        let frame = queue.removeFirst()
        task = Task { [weak self, put, timing] in
            for step in 0... {
                let result = await put(frame)
                guard !Task.isCancelled else { return }
                guard result == .retry, step < 5 else {
                    self?.complete(result)
                    return
                }
                let delay = Int((Double(1_000 << step) * timing.jitterMultiplier()).rounded())
                do {
                    try await timing.sleepUntil(timing.now() + .milliseconds(min(30_000, delay)))
                } catch {
                    return
                }
            }
        }
    }

    private func complete(_ result: DeliveryResult) {
        if result != .accepted { droppedCount += 1 }
        task = nil
        startIfReady()
    }
}
