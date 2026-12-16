/// The host transport's disposition for an entire batch.
public enum DeliveryResult: Sendable {
    case accepted
    case retry
    case discard
}

/// A bounded, in-memory FIFO that passes batches to a host-provided transport.
/// Keep the delivery instance alive for as long as it should send events.
@MainActor
public final class InteractionDelivery {
    private struct QueuedEvent {
        let event: Interaction
        let enqueuedAt: ContinuousClock.Instant
    }

    struct Timing {
        let now: @MainActor () -> ContinuousClock.Instant
        let sleepUntil: @MainActor (ContinuousClock.Instant) async throws -> Void
        let jitterMultiplier: @MainActor () -> Double

        static let continuous = Self(
            now: { ContinuousClock.now },
            sleepUntil: { try await Task.sleep(until: $0, clock: .continuous) },
            jitterMultiplier: { Double.random(in: 0.8...1.2) }
        )
    }

    private static let retryLimit = 5
    private static let maximumRetryDelayMS = 15_000

    private let batchSize: Int
    private let capacity: Int
    private let flushInterval: Duration
    private let timing: Timing
    private let send: @Sendable ([Interaction]) async -> DeliveryResult

    private var queue: [QueuedEvent] = []
    private var inFlightCount = 0
    private var flushRequested = false
    private var isCancelled = false
    private var deliveryTask: Task<Void, Never>?
    private var ageTask: Task<Void, Never>?
    private var ageDeadline: ContinuousClock.Instant?

    /// Events waiting to send, including a batch currently sending or retrying.
    public var pendingCount: Int { queue.count + inFlightCount }

    /// Events dropped locally due to overflow, a discard result, exhausted retries or cancellation.
    public private(set) var droppedCount = 0

    /// Requires positive batch size and capacity and a nonnegative flush interval.
    /// The effective batch size is at most the capacity. Zero flushes as soon as possible.
    /// A retry resends the same batch up to five times. The transport is responsible for
    /// cancellation and for deduplicating an uncertain send if its endpoint supports it.
    public convenience init(
        batchSize: Int = 50,
        capacity: Int = 500,
        flushInterval: Duration = .seconds(10),
        send: @escaping @Sendable ([Interaction]) async -> DeliveryResult
    ) {
        self.init(batchSize: batchSize, capacity: capacity, flushInterval: flushInterval,
                  timing: .continuous, send: send)
    }

    init(
        batchSize: Int,
        capacity: Int,
        flushInterval: Duration,
        timing: Timing,
        send: @escaping @Sendable ([Interaction]) async -> DeliveryResult
    ) {
        precondition(batchSize > 0 && capacity > 0, "Batch size and capacity must be positive")
        precondition(flushInterval >= .zero, "Flush interval must be nonnegative")
        self.batchSize = min(batchSize, capacity)
        self.capacity = capacity
        self.flushInterval = flushInterval
        self.timing = timing
        self.send = send
    }

    deinit {
        ageTask?.cancel()
        deliveryTask?.cancel()
    }

    /// Queues an event for delivery. Overflow favors keeping events other than movement.
    public func enqueue(_ event: Interaction) {
        guard !isCancelled else { return }
        if pendingCount == capacity {
            droppedCount += 1
            if let movement = queue.firstIndex(where: { $0.event.kind == .movement }) {
                queue.remove(at: movement)
            } else if event.kind != .movement && !queue.isEmpty {
                queue.removeFirst()
            } else {
                return
            }
        }
        queue.append(QueuedEvent(event: event, enqueuedAt: timing.now()))
        startIfReady()
    }

    /// Requests a drain of queued events after any active batch and its retries.
    public func flush() {
        guard !isCancelled, !queue.isEmpty else { return }
        flushRequested = true
        startIfReady()
    }

    /// Permanently stops delivery, purges pending events and cancels the transport task.
    /// The transport must cooperate with task cancellation to stop an outstanding send.
    /// Further enqueue and flush calls are ignored.
    public func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        droppedCount += pendingCount
        queue.removeAll()
        inFlightCount = 0
        flushRequested = false
        stopAgeTimer()
        deliveryTask?.cancel()
        deliveryTask = nil
    }

    private func startIfReady() {
        guard deliveryTask == nil, let first = queue.first else { return }
        if flushRequested || queue.count >= batchSize {
            startBatch()
            return
        }

        let deadline = first.enqueuedAt + flushInterval
        if deadline <= timing.now() {
            startBatch()
        } else if ageDeadline != deadline {
            stopAgeTimer()
            ageDeadline = deadline
            ageTask = Task { [weak self, timing] in
                guard !Task.isCancelled else { return }
                do {
                    try await timing.sleepUntil(deadline)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.ageTimerFinished()
            }
        }
    }

    private func ageTimerFinished() {
        ageDeadline = nil
        ageTask = nil
        startIfReady()
    }

    private func stopAgeTimer() {
        ageTask?.cancel()
        ageTask = nil
        ageDeadline = nil
    }

    private func startBatch() {
        stopAgeTimer()
        inFlightCount = min(batchSize, queue.count)
        let events = queue.prefix(inFlightCount).map(\.event)
        queue.removeFirst(inFlightCount)
        if queue.isEmpty { flushRequested = false }

        deliveryTask = Task { [weak self, send, timing] in
            for retries in 0...Self.retryLimit {
                guard !Task.isCancelled else { return }
                let result = await send(events)
                guard !Task.isCancelled else { return }
                guard case .retry = result, retries < Self.retryLimit else {
                    self?.completeBatch(result)
                    return
                }

                let baseMS = 1_000 << retries
                let jitteredMS = Int((Double(baseMS) * timing.jitterMultiplier()).rounded())
                let delay = Duration.milliseconds(min(Self.maximumRetryDelayMS, jitteredMS))
                do {
                    try await timing.sleepUntil(timing.now() + delay)
                } catch {
                    if !Task.isCancelled { self?.completeBatch(.discard) }
                    return
                }
            }
        }
    }

    private func completeBatch(_ result: DeliveryResult) {
        switch result {
        case .accepted: break
        case .discard, .retry: droppedCount += inFlightCount
        }
        inFlightCount = 0
        deliveryTask = nil
        startIfReady()
    }
}
