#if canImport(os.lock)
import os.lock

/// Protects a short synchronous state transition on all supported Apple platforms.
typealias TaskLock<State: Sendable> = OSAllocatedUnfairLock<State>
#else
import Synchronization

/// Shares one mutex across the board's commands and cancellation handlers.
/// The lock owns its noncopyable storage for the lifetime of the shared state.
final class TaskLock<State: Sendable>: Sendable {
  private let mutex: Mutex<State>

  init(initialState: State) {
    mutex = Mutex(initialState)
  }

  func withLock<Result: Sendable>(
    _ body: @Sendable (inout State) throws -> Result
  ) rethrows -> Result {
    try mutex.withLock { try body(&$0) }
  }
}
#endif
