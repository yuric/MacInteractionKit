import Foundation
import Testing
@testable import MacInteractionKit

@Suite(.timeLimit(.minutes(1))) @MainActor
struct DeliveryTests {
    @Test func sendsInOrderWithOneBatchInFlight() async throws {
        let clock = ManualDeliveryClock()
        let transport = DeliveryTransport(clock: clock)
        let delivery = makeDelivery(clock, transport, batchSize: 2)

        delivery.enqueue(interaction(1))
        delivery.enqueue(interaction(2))
        let first = try await transport.attempts.next()
        #expect(first.sequences == [1, 2])
        #expect(delivery.pendingCount == 2)

        delivery.enqueue(interaction(3))
        delivery.enqueue(interaction(4))
        delivery.enqueue(interaction(5))
        delivery.flush()
        delivery.flush()
        first.finish(.accepted)

        let second = try await transport.attempts.next()
        #expect(second.sequences == [3, 4])
        second.finish(.accepted)

        let third = try await transport.attempts.next()
        #expect(third.sequences == [5])
        third.finish(.accepted)
        try await expectEmpty(delivery)
        #expect(transport.maximumConcurrent == 1)
        #expect(delivery.droppedCount == 0)
    }

    @Test func ageUsesTheOldestQueuedEvent() async throws {
        let clock = ManualDeliveryClock()
        let transport = DeliveryTransport(clock: clock)
        let delivery = makeDelivery(clock, transport, batchSize: 3)

        delivery.enqueue(interaction(1))
        let deadline = try await clock.sleeps.next()
        try #require(clock.origin.duration(to: deadline) == .seconds(10))
        clock.advance(by: .seconds(4))
        delivery.enqueue(interaction(2))
        clock.advance(by: .seconds(6))

        let first = try await transport.attempts.next()
        #expect(first.sequences == [1, 2])
        #expect(first.startedAt == deadline)

        delivery.enqueue(interaction(3))
        clock.advance(by: .seconds(11))
        first.finish(.accepted)

        let second = try await transport.attempts.next()
        #expect(second.sequences == [3])
        #expect(second.startedAt == clock.now)
        second.finish(.accepted)
        try await expectEmpty(delivery)
    }

    @Test func retriesTheSameBatchWithCappedBackoffBeforeLaterEvents() async throws {
        let clock = ManualDeliveryClock(jitter: 1.2)
        let transport = DeliveryTransport(clock: clock)
        let delivery = makeDelivery(clock, transport, batchSize: 1)

        delivery.enqueue(interaction(1))
        var attempt = try await transport.attempts.next()
        #expect(attempt.sequences == [1])
        delivery.enqueue(interaction(2))

        for delay: Duration in [.milliseconds(1200), .milliseconds(2400), .milliseconds(4800),
                                .milliseconds(9600), .seconds(15)] {
            attempt.finish(.retry)
            let deadline = try await clock.sleeps.next()
            try #require(clock.now.duration(to: deadline) == delay)
            delivery.flush()
            clock.advance(by: delay)
            attempt = try await transport.attempts.next()
            #expect(attempt.sequences == [1])
            #expect(attempt.startedAt == deadline)
            #expect(delivery.pendingCount == 2)
        }

        attempt.finish(.retry)
        let following = try await transport.attempts.next()
        #expect(following.sequences == [2])
        #expect(delivery.droppedCount == 1)
        following.finish(.discard)
        try await expectEmpty(delivery)
        #expect(delivery.droppedCount == 2)
        #expect(transport.maximumConcurrent == 1)
    }

    @Test func overflowFavorsDiscardingMovementAndPreservesInFlightEvents() async throws {
        let clock = ManualDeliveryClock()
        let transport = DeliveryTransport(clock: clock)
        let delivery = makeDelivery(clock, transport, batchSize: 2, capacity: 5)

        delivery.enqueue(interaction(1, .movement))
        delivery.enqueue(interaction(2))
        let first = try await transport.attempts.next()
        delivery.enqueue(interaction(3, .movement))
        delivery.enqueue(interaction(4))
        delivery.enqueue(interaction(5))
        delivery.enqueue(interaction(6))
        delivery.enqueue(interaction(7, .movement))
        delivery.enqueue(interaction(8))
        #expect(delivery.pendingCount == 5)
        #expect(delivery.droppedCount == 3)
        #expect(first.sequences == [1, 2])

        delivery.flush()
        first.finish(.accepted)
        let second = try await transport.attempts.next()
        #expect(second.sequences == [5, 6])
        second.finish(.accepted)
        let third = try await transport.attempts.next()
        #expect(third.sequences == [8])
        third.finish(.accepted)
        try await expectEmpty(delivery)
    }

    @Test func aLongOutagePreservesTheHeadAndLaterEventsInOrder() async throws {
        let clock = ManualDeliveryClock(jitter: 1)
        let transport = DeliveryTransport(clock: clock)
        let delivery = makeDelivery(clock, transport, batchSize: 1, retryPolicy: .untilCancelled)
        delivery.enqueue(interaction(1))
        var attempt = try await transport.attempts.next()
        delivery.enqueue(interaction(2))
        for retry in 0..<80 {
            attempt.finish(.retry)
            let deadline = try await clock.sleeps.next()
            let delay = clock.now.duration(to: deadline)
            try #require(delay == .seconds(min(1 << min(retry, 6), 60)))
            clock.advance(by: delay)
            attempt = try await transport.attempts.next()
            #expect(attempt.sequences == [1])
            #expect(delivery.pendingCount == 2)
        }
        attempt.finish(.accepted)
        let following = try await transport.attempts.next()
        #expect(following.sequences == [2])
        following.finish(.accepted)
        try await expectEmpty(delivery)
        #expect(delivery.droppedCount == 0)
        #expect(transport.maximumConcurrent == 1)
    }

    @Test func persistentRetriesStillHonorPermanentFailureAndWithdrawal() async throws {
        let clock = ManualDeliveryClock()
        let transport = DeliveryTransport(clock: clock)
        let delivery = makeDelivery(clock, transport, batchSize: 1, retryPolicy: .untilCancelled)
        delivery.enqueue(interaction(1))
        delivery.enqueue(interaction(2))
        let first = try await transport.attempts.next()
        first.finish(.discard)
        let second = try await transport.attempts.next()
        #expect(second.sequences == [2])
        second.finish(.retry)
        _ = try await clock.sleeps.next()
        delivery.cancel()
        try await clock.cancellations.next()
        #expect(delivery.pendingCount == 0)
        #expect(delivery.droppedCount == 2)
    }

    @Test func cancelPurgesAndSignalsAnInFlightSend() async throws {
        let clock = ManualDeliveryClock()
        let transport = DeliveryTransport(clock: clock)
        let delivery = makeDelivery(clock, transport, batchSize: 1)

        delivery.enqueue(interaction(1))
        let active = try await transport.attempts.next()
        delivery.enqueue(interaction(2))
        delivery.cancel()
        delivery.cancel()
        try await transport.cancellations.next()

        active.finish(.retry)
        delivery.enqueue(interaction(3))
        delivery.flush()
        #expect(delivery.pendingCount == 0)
        #expect(delivery.droppedCount == 2)
    }

    @Test func cancelStopsRetryBackoff() async throws {
        let clock = ManualDeliveryClock()
        let transport = DeliveryTransport(clock: clock)
        let delivery = makeDelivery(clock, transport, batchSize: 1)

        delivery.enqueue(interaction(1))
        let active = try await transport.attempts.next()
        active.finish(.retry)
        _ = try await clock.sleeps.next()
        delivery.cancel()
        try await clock.cancellations.next()
        #expect(delivery.pendingCount == 0)
        #expect(delivery.droppedCount == 1)
    }

    @Test func aSuspendedTransportDoesNotRetainDelivery() async throws {
        let clock = ManualDeliveryClock()
        let transport = DeliveryTransport(clock: clock)
        var delivery: InteractionDelivery? = makeDelivery(clock, transport, batchSize: 1)
        weak let weakDelivery = delivery

        delivery?.enqueue(interaction(1))
        let active = try await transport.attempts.next()
        delivery = nil
        #expect(weakDelivery == nil)
        try await transport.cancellations.next()
        active.finish(.accepted)
    }

    private func makeDelivery(
        _ clock: ManualDeliveryClock,
        _ transport: DeliveryTransport,
        batchSize: Int,
        capacity: Int = 10,
        retryPolicy: InteractionDelivery.RetryPolicy = .limited
    ) -> InteractionDelivery {
        InteractionDelivery(batchSize: batchSize, capacity: capacity, flushInterval: .seconds(10),
                            retryPolicy: retryPolicy, timing: .init(now: { clock.now }, sleepUntil: { try await clock.sleep(until: $0) },
                                          jitterMultiplier: { clock.jitter }), send: { await transport.send($0) })
    }

    private func interaction(_ sequence: Int, _ kind: Interaction.Kind = .pointerDown) -> Interaction {
        Interaction(schema: 1, app: "tester", build: "1", recording: UUID(), sequence: sequence,
                    elapsedMS: 0, section: "board", kind: kind, catalog: nil, controls: nil, role: nil,
                    control: nil, point: nil, viewport: nil, button: nil, keyWindowMS: nil)
    }

    private func expectEmpty(_ delivery: InteractionDelivery) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while delivery.pendingCount != 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(delivery.pendingCount == 0)
    }
}

@MainActor
private final class ManualDeliveryClock {
    let origin = ContinuousClock.now
    let jitter: Double
    let sleeps = DeliveryInbox<ContinuousClock.Instant>()
    let cancellations = DeliveryInbox<Void>()
    private(set) lazy var now = origin
    private var sleepers: [UUID: (ContinuousClock.Instant, CheckedContinuation<Void, any Error>)] = [:]

    init(jitter: Double = 1) {
        self.jitter = jitter
    }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        guard deadline > now else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepers[id] = (deadline, continuation)
                sleeps.append(deadline)
            }
        } onCancel: {
            Task { @MainActor in
                if let sleeper = self.sleepers.removeValue(forKey: id) {
                    sleeper.1.resume(throwing: CancellationError())
                    self.cancellations.append(())
                }
            }
        }
    }

    func advance(by duration: Duration) {
        now += duration
        for (id, sleeper) in sleepers where sleeper.0 <= now {
            sleepers.removeValue(forKey: id)?.1.resume()
        }
    }
}

@MainActor
private final class DeliveryTransport {
    struct Attempt: Sendable {
        let sequences: [Int]
        let startedAt: ContinuousClock.Instant
        let finish: @Sendable (DeliveryResult) -> Void
    }

    let attempts = DeliveryInbox<Attempt>()
    let cancellations = DeliveryInbox<Void>()
    private(set) var maximumConcurrent = 0
    private var running = 0
    private let clock: ManualDeliveryClock

    init(clock: ManualDeliveryClock) {
        self.clock = clock
    }

    func send(_ events: [Interaction]) async -> DeliveryResult {
        running += 1
        maximumConcurrent = max(maximumConcurrent, running)
        defer { running -= 1 }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                attempts.append(Attempt(sequences: events.map(\.sequence), startedAt: clock.now,
                                        finish: { continuation.resume(returning: $0) }))
            }
        } onCancel: {
            Task { @MainActor in self.cancellations.append(()) }
        }
    }
}

@MainActor
private final class DeliveryInbox<Value: Sendable> {
    private var values: [Value] = []
    private var waiter: CheckedContinuation<Value, any Error>?

    func append(_ value: Value) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: value)
        } else {
            values.append(value)
        }
    }

    func next() async throws -> Value {
        try Task.checkCancellation()
        if !values.isEmpty { return values.removeFirst() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter = $0 }
        } onCancel: {
            Task { @MainActor in
                let pending = self.waiter
                self.waiter = nil
                pending?.resume(throwing: CancellationError())
            }
        }
    }
}
