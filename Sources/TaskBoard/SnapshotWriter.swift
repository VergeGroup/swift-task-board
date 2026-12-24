/// Writes snapshots in graph order without holding the graph queue across I/O.
///
/// Only the graph queue submits changes. The writer owns the snapshots until
/// their writes finish, so a suspended save need not keep the board alive.
final class SnapshotWriter: Sendable {
  private struct State: Sendable {
    var pending = 0
    var lastSaved: TaskBoardSnapshot?
    var error: (any Error)?
  }

  private let storage: TaskBoardStorage
  private let queue = AsyncTrampoline()
  private let state: TaskLock<State>

  init(storage: TaskBoardStorage, lastSaved: TaskBoardSnapshot?) {
    self.storage = storage
    self.state = TaskLock(State(lastSaved: lastSaved))
  }

  var error: (any Error)? { state.withLock { $0.error } }

  var needsInitialSave: Bool {
    state.withLock { $0.pending == 0 && $0.error == nil && $0.lastSaved == nil }
  }

  /// A successor must not run from a plan whose removal of its predecessor
  /// has yet to reach storage. Transient work never needs this permission.
  var isCurrent: Bool {
    state.withLock { $0.pending == 0 && $0.error == nil && $0.lastSaved != nil }
  }

  /// A failed write pauses automatic writes. A flush retries the latest graph
  /// at its own FIFO position, including any changes made during the failure.
  func enqueue(
    _ snapshot: Result<TaskBoardSnapshot, Error>, retry: Bool,
    reply: TaskReply?, onReady: @escaping @Sendable () -> Void
  ) {
    state.withLock { $0.pending += 1 }
    queue.enqueue { [self] in
      let (lastSaved, failure) = state.withLock { ($0.lastSaved, $0.error) }
      let outcome: Result<TaskBoardSnapshot, Error>
      do {
        if !retry, let failure { throw failure }
        let next = try snapshot.get()
        if next != lastSaved { try await storage.save(next) }
        outcome = .success(next)
      } catch {
        outcome = .failure(error)
      }
      // Hold the previous error until after unlocking. Its deinit may reenter.
      let ready = withExtendedLifetime(failure) {
        state.withLock { state in
          state.pending -= 1
          switch outcome {
          case .success(let saved):
            state.lastSaved = saved
            state.error = nil
          case .failure(let error):
            state.lastSaved = nil
            state.error = error
          }
          return state.pending == 0 && state.error == nil
        }
      }
      reply?.finish(outcome.map { _ in () })
      if ready { onReady() }
    }
  }
}
