import Common
import Dispatch

final class CompletableFuture<T>: Sendable {
    nonisolated(unsafe) private var value: T?
    private let semaphore = DispatchSemaphore(value: 0)

    func complete(_ t: T) {
        unsafe value = t
        semaphore.signal()
    }

    func blockingGet() -> T {
        semaphore.wait()
        return unsafe value.orDie("semaphore should have been signaled")
    }

    /// nil if the future isn't completed within the timeout
    func blockingGet(timeout: Duration) -> T? {
        let (seconds, attoseconds) = timeout.components
        let deadline = DispatchTime.now() + .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
        return semaphore.wait(timeout: deadline) == .success ? unsafe value : nil
    }
}
