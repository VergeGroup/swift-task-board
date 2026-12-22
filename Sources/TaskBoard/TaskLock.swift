#if canImport(os.lock)
import os.lock

/// Protects a short synchronous state transition on all supported Apple platforms.
typealias TaskLock<State: Sendable> = OSAllocatedUnfairLock<State>
#else
import Synchronization

/// The Swift standard library provides the same locking contract on Linux and Windows.
typealias TaskLock<State: Sendable> = Mutex<State>

extension Mutex where Value: Sendable {
  init(initialState: Value) {
    self.init(initialState)
  }
}
#endif
