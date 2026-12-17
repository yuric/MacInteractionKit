import Foundation

/// Encodes the hosted wire format behind the host's own transport and session checks.
/// Give each serial InteractionDelivery queue its own sender. A retry must resubmit
/// the same logical batch. Only unacknowledged chunks are sent again.
public actor HostedBatchSender {
    public enum Response: Sendable {
        case accepted, retry, discard
        /// The collector rejected the entire payload before writing any events.
        /// Use only for batch validation or size errors (HTTP 400 or 413).
        case invalidBatch
    }

    private struct BatchID: Equatable {
        let recording: UUID
        let sequence: Int
    }

    private struct PendingBatch {
        let id: BatchID
        var groups: [ArraySlice<Data>]
        var discardedEvent: Bool
    }

    private let post: @Sendable (Data) async throws -> Response
    private var pending: PendingBatch?

    /// Number of individually rejected events, excluding transient failures.
    public private(set) var rejectedEventCount = 0

    public init(post: @escaping @Sendable (Data) async throws -> Response) {
        self.post = post
    }

    public func send(_ events: [Interaction]) async -> DeliveryResult {
        guard !Task.isCancelled, let first = events.first else { return .discard }
        let id = BatchID(recording: first.recording, sequence: first.sequence)
        var batch: PendingBatch
        if let pending, pending.id == id {
            batch = pending
        } else {
            let bodies = ConnectedBodies(events)
            batch = PendingBatch(id: id, groups: bodies.groups.reversed(), discardedEvent: bodies.discardedEvent)
            rejectedEventCount += events.count - bodies.groups.reduce(0) { $0 + $1.count }
        }
        pending = nil

        while let rows = batch.groups.last {
            guard !Task.isCancelled else { return .discard }
            let result: Response
            do {
                result = try await post(ConnectedBodies.body(rows))
            } catch {
                guard !Task.isCancelled else { return .discard }
                pending = batch
                return .retry
            }
            guard !Task.isCancelled else { return .discard }
            switch result {
            case .retry:
                pending = batch
                return .retry
            case .discard:
                return .discard
            case .accepted:
                batch.groups.removeLast()
            case .invalidBatch:
                batch.groups.removeLast()
                if rows.count == 1 {
                    rejectedEventCount += 1
                    batch.discardedEvent = true
                } else {
                    // Split only the rejected portion. Pop the earlier half first.
                    let half = rows.count / 2
                    batch.groups.append(rows.dropFirst(half))
                    batch.groups.append(rows.prefix(half))
                }
            }
        }
        return batch.discardedEvent ? .discard : .accepted
    }
}
