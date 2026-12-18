import Foundation

/// Runs an action once a burst of calls has settled: each call starts the wait again, so a
/// run of switch flips or clicks does the work once, after the last of them.
@MainActor
public final class Coalescer {
    private let delay: Duration
    private var waiting: Task<Void, Never>?

    public init(delay: Duration) {
        self.delay = delay
    }

    /// Whether an action is waiting to run.
    public var isWaiting: Bool { waiting != nil }

    /// Runs `action` after `delay`, unless another call comes first (then only its action runs).
    public func schedule(_ action: @escaping @MainActor () -> Void) {
        waiting?.cancel()
        let delay = delay
        waiting = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.waiting = nil
            action()
        }
    }

    /// Drops the action waiting, if there is one.
    public func cancel() {
        waiting?.cancel()
        waiting = nil
    }
}
