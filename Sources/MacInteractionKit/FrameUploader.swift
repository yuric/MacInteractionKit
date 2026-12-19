/// Uploads screenshot bytes one at a time beside the ordered event queue, never inside
/// it. At most eight images wait, including the one sending. A full queue drops its oldest.
@MainActor
final class FrameUploader {
    enum Result: Sendable { case done, retry, drop }

    static let capacity = 8
    private let put: @Sendable (InteractionFrame) async -> Result
    private let timing: InteractionDelivery.Timing
    private var queue: [InteractionFrame] = []
    private var task: Task<Void, Never>?
    private var isCancelled = false

    var pendingCount: Int { queue.count + (task == nil ? 0 : 1) }
    private(set) var droppedCount = 0

    init(timing: InteractionDelivery.Timing = .continuous, put: @escaping @Sendable (InteractionFrame) async -> Result) {
        self.timing = timing
        self.put = put
    }

    deinit {
        task?.cancel()
    }

    func enqueue(_ frame: InteractionFrame) {
        guard !isCancelled else { return }
        if pendingCount == Self.capacity, !queue.isEmpty {
            queue.removeFirst()
            droppedCount += 1
        }
        queue.append(frame)
        startIfReady()
    }

    /// Purges waiting images and cancels the active upload, like InteractionDelivery.cancel().
    func cancel() {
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
            // A newer image is worth more than an old one, so retries are limited.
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

    private func complete(_ result: Result) {
        if result != .done { droppedCount += 1 }
        task = nil
        startIfReady()
    }
}
