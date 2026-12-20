import TaskGraph

/// The execution of a single task on a board.
///
/// Use ``save(_:)`` to update the task's payload while retaining the claim.
/// Returning normally from the runner's operation completes the task.
public struct TaskContext<Key: Sendable, Work: Sendable>: Sendable {
  public let claim: TaskClaim
  fileprivate let board: GraphBoard<Key, Work>

  /// Records work so another attempt can continue from this checkpoint.
  ///
  /// A snapshot taken after this call includes the updated payload. The
  /// application decides when and where to persist the graph.
  public func save(_ work: Work) async throws {
    try await board.save(claim, work: work)
  }

  /// Handle an operation's outcome separately from errors validating its claim.
  fileprivate func execute(
    _ node: TaskGraph<Key, Work>.Node,
    perform: @Sendable (TaskGraph<Key, Work>.Node, Self) async throws -> Void
  ) async throws {
    do {
      try Task.checkCancellation()
      try await perform(node, self)
    } catch {
      if Task.isCancelled {
        try await board.release(claim)
      } else {
        try await board.fail(claim, message: String(describing: error))
      }
      return
    }
    try await board.finish(claim)
  }
}

extension TaskRunner {
  /// Performs matching work as it becomes ready, respecting reservations.
  public func run<Key, Work>(
    on board: GraphBoard<Key, Work>,
    matching query: TaskGraph<Key, Work>.Query,
    perform: @escaping @Sendable (TaskGraph<Key, Work>.Node, TaskContext<Key, Work>) async throws -> Void
  ) async {
    await run(on: board, matching: query.matches, perform: perform)
  }

  /// Performs eligible tasks until the caller cancels this run.
  ///
  /// The board applies reservations before testing `matches`. A successful
  /// return completes the claim, even if cancellation was requested during
  /// the operation. Throw on cancellation to release unfinished work.
  /// Other errors leave the task failed until someone explicitly retries it.
  public func run<Key, Work>(
    on board: GraphBoard<Key, Work>,
    matching matches: @escaping @Sendable (TaskGraph<Key, Work>.Node) -> Bool = { _ in true },
    perform: @escaping @Sendable (TaskGraph<Key, Work>.Node, TaskContext<Key, Work>) async throws -> Void
  ) async {
    @Sendable func worker() async {
      while !Task.isCancelled {
        do {
          let assignment = try await board.nextAssignment(for: id, matching: matches)
          let context = TaskContext(claim: assignment.claim, board: board)
          try await context.execute(assignment.node, perform: perform)
        } catch is CancellationError {
          return
        } catch TaskGraphError.staleClaim {
          // Another participant already resolved or revoked this attempt.
          continue
        } catch {
          assertionFailure("Unexpected task board transition: \(error)")
          return
        }
      }
    }

    await withTaskGroup(of: Void.self) { workers in
      for _ in 0..<maxConcurrentTasks {
        guard workers.addTaskUnlessCancelled(operation: worker) else { break }
      }
    }
  }
}
