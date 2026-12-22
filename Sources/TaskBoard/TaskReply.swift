/// Delivers a command or worker outcome to a single caller-facing Swift task.
///
/// The trampoline can finish before the task starts waiting. Keep the result
/// only until the continuation arrives and always resume outside the lock.
final class TaskReply: Sendable {
  /// Workers and command acknowledgements share the board's erased result type.
  typealias Value = any Sendable

  private enum State: Sendable {
    case empty
    case waiting(CheckedContinuation<Value, Error>)
    case buffered(Result<Value, Error>)
    case delivered
  }

  private let state = TaskLock(State.empty)

  func wait() async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
      let buffered = state.withLock { state -> Result<Value, Error>? in
        switch state {
        case .empty:
          state = .waiting(continuation)
          return nil
        case .buffered(let result):
          state = .delivered
          return result
        case .waiting, .delivered:
          preconditionFailure("A reply has only one receiving task.")
        }
      }
      if let buffered { continuation.resume(with: buffered) }
    }
  }

  func finish(_ result: Result<Value, Error>) {
    let waiter = state.withLock { state -> CheckedContinuation<Value, Error>? in
      switch state {
      case .empty:
        state = .buffered(result)
        return nil
      case .waiting(let continuation):
        state = .delivered
        return continuation
      case .buffered, .delivered:
        preconditionFailure("A reply can only be delivered once.")
      }
    }
    waiter?.resume(with: result)
  }
}
