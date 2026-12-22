/// Accepts commands synchronously and executes them in FIFO order across suspension.
///
/// Only the transition from idle to draining starts a task. A command can enqueue
/// more work, but must never wait for a later command on this same trampoline.
final class AsyncTrampoline: Sendable {
  typealias Command = @Sendable () async -> Void

  private struct State: Sendable {
    var pending: [Command] = []
    var draining = false
  }

  private let state = TaskLock(initialState: State())

  func enqueue(_ command: @escaping Command) {
    let start = state.withLock { state in
      state.pending.append(command)
      guard !state.draining else { return false }
      state.draining = true
      return true
    }
    if start {
      Task.detached { await self.drain() }
    }
  }

  /// Suspends the caller until its own command has finished.
  func perform<Value: Sendable>(
    _ command: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
      enqueue {
        do { continuation.resume(returning: try await command()) }
        catch { continuation.resume(throwing: error) }
      }
    }
  }

  /// Marks a boundary in the queue for a wait or shutdown. Return the captured
  /// state to the caller so it can wait without holding up later commands.
  func barrier<Value: Sendable>(_ action: @escaping @Sendable () -> Value) async -> Value {
    await withCheckedContinuation { continuation in
      enqueue { continuation.resume(returning: action()) }
    }
  }

  private func drain() async {
    // Take a batch in constant time. Release each command's captures as soon as
    // it completes, even if a later command suspends for a long storage write.
    while var batch = takeBatch() {
      batch.reverse()
      while let command = batch.popLast() { await command() }
    }
  }

  private func takeBatch() -> [Command]? {
    state.withLock { state in
      // Checking for work and returning ownership must be atomic with enqueue.
      guard !state.pending.isEmpty else {
        state.draining = false
        return nil
      }
      let batch = state.pending
      state.pending = []
      return batch
    }
  }
}
