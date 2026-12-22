#if canImport(os.lock)
import os.lock

/// Protects short synchronous transitions on all supported Apple platforms.
typealias TaskLock<State: Sendable> = OSAllocatedUnfairLock<State>

extension OSAllocatedUnfairLock where State: Sendable {
  /// Matches the standard library mutex's value initializer.
  init(_ state: State) {
    self.init(initialState: state)
  }
}
#else
import Synchronization

/// Each owner stores the standard library mutex directly with its concrete state.
typealias TaskLock<State: Sendable> = Mutex<State>
#endif
