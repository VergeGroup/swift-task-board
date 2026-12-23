import TaskGraph

extension TaskBoard {
  /// One registration lifetime. Reusing a runner ID creates a new registration
  /// so an old query can never claim work with the previous dependencies.
  final class Registration: Sendable {
    let runner: TaskRunner
    let query: Query

    init(runner: TaskRunner, query: Query) {
      self.runner = runner
      self.query = query
    }

    func attempt(for node: Graph.Node, running: Int) -> Attempt? {
      guard node.assignee == nil || node.assignee == runner.id,
        running < runner.maxConcurrentTasks, query.matches(node)
      else { return nil }
      return node.work.bind(to: runner.dependencies)
    }

    static func initial(_ runners: [TaskRunner]) -> [Registration] {
      precondition(Set(runners.map(\.id)).count == runners.count, "Duplicate runner ID")
      return runners.map { Registration(runner: $0, query: .all) }
    }
  }

  /// Adds an execution environment and reconsiders pending work.
  ///
  /// Returns false if the board is closed or this ID is active or draining.
  /// To replace a runner's dependencies, await unregister before registering again.
  @discardableResult
  public func register(_ runner: TaskRunner, matching query: Query = .all) -> Bool {
    let registered = state.withLock { state in
      guard !state.closed, state.drains[runner.id] == nil,
        !state.registrations.contains(where: { $0.runner.id == runner.id })
      else { return false }
      state.registrations.append(Registration(runner: runner, query: query))
      return true
    }
    if registered { requestSchedule() }
    return registered
  }

  /// Returns nil once the registration and its last attempt are gone.
  public func runnerStatus(_ id: RunnerID) -> TaskRunnerStatus? {
    state.withLock { state in
      if state.drains[id] != nil { return .draining }
      return state.registrations.contains { $0.runner.id == id } ? .active : nil
    }
  }

  /// Stops assignments immediately and waits for this runner's attempts to finish.
  ///
  /// Concurrent callers join the same drain. Cancelling a caller does not interrupt
  /// the worker. Call outside the runner's operations to avoid waiting for yourself.
  public func unregister(_ id: RunnerID) async {
    let (removed, drain) = state.withLock { state -> (Registration?, Task<Void, Never>?) in
      if let drain = state.drains[id] { return (nil, drain) }
      guard let index = state.registrations.firstIndex(where: { $0.runner.id == id }) else {
        return (nil, nil)
      }
      let registration = state.registrations.remove(at: index)
      let current = state.runtimes.compactMap { taskID, runtime -> Task<Void, Never>? in
        guard let worker = runtime.worker, case .running(let claim) = state.board.graph[taskID]?.status,
          claim.runnerID == id else { return nil }
        return worker
      }
      guard !current.isEmpty else { return (registration, nil) }

      // Claim installation and closing eligibility share this lock. Even if the
      // final save is suspended, callers can already observe the draining state.
      let drain = Task.detached { [self] in
        for worker in current { await worker.value }
        self.state.withLock { $0.drains[id] = nil }
      }
      state.drains[id] = drain
      return (registration, drain)
    }
    withExtendedLifetime(removed) {}
    await drain?.value
  }

  /// Coalesces scheduling requests behind already accepted changes. A cancelled
  /// pending task can disappear before a worker ever needs to be created.
  func requestSchedule() {
    let enqueue = state.withLock { state in
      guard !state.scheduleRequested, state.canSchedule else { return false }
      state.scheduleRequested = true
      return true
    }
    if enqueue {
      trampoline.enqueue { [self] in schedule() }
    }
  }

  private func schedule() {
    let (graph, registrations, runtimes) = state.withLock { state in
      state.scheduleRequested = false
      return (state.board.graph, state.canSchedule ? state.registrations : [], state.runtimes)
    }
    guard !registrations.isEmpty else { return }

    var types: [ObjectIdentifier: Int] = [:]
    var counts: [RunnerID: Int] = [:]
    for (id, runtime) in runtimes where runtime.worker != nil {
      guard let node = graph[id], case .running(let claim) = node.status else { continue }
      types[node.work.type, default: 0] += 1
      counts[claim.runnerID, default: 0] += 1
    }
    var claimed = false
    for id in graph.readyIDs {
      guard let node = graph[id], types[node.work.type, default: 0] < node.work.limit else {
        continue
      }
      for registration in registrations {
        let runnerID = registration.runner.id
        // Predicates may synchronously read the board. Never invoke one under
        // the lock. Recheck the exact registration before issuing the claim.
        guard let attempt = registration.attempt(for: node, running: counts[runnerID, default: 0])
        else { continue }
        let started = state.withLock { state in
          guard state.canSchedule, state.runtimes[id]?.isCancelled != true,
            state.registrations.contains(where: { $0 === registration })
          else { return false }
          do {
            let claim = try state.board.graph.claim(id, by: runnerID)
            let worker = makeWorker(attempt, claim: claim, priority: state.board.priorities[id])
            state.runtimes[id] = .running(worker: worker, handle: state.runtimes[id]?.handle)
            return true
          } catch {
            preconditionFailure("Ready task could not be claimed: \(error)")
          }
        }
        guard started else { continue }
        types[node.work.type, default: 0] += 1
        counts[runnerID, default: 0] += 1
        claimed = true
        break
      }
    }
    if claimed {
      let (update, observers) = state.withLock { ($0.board.graph, $0.observers) }
      for observer in observers.values { observer.yield(update) }
    }
  }

  /// The worker runs independently of the writer. Its final command must
  /// complete before a concurrent stop or unregister can return.
  private func makeWorker(
    _ attempt: @escaping Attempt, claim: TaskClaim, priority: TaskPriority?
  ) -> Task<Void, Never> {
    Task.detached(priority: priority) { [weak self] in
      let outcome: Outcome
      do {
        // Cross the claim installation boundary before calling user work.
        let cancelled = self?.state.withLock { $0.runtimes[claim.taskID]?.isCancelled ?? false }
        guard cancelled == false else { throw CancellationError() }
        try Task.checkCancellation()
        let result = try await attempt(claim) { [weak self] updated in
          guard let self else { throw CancellationError() }
          try await self.checkpoint(claim, updated)
        }
        outcome = .success(result)
      } catch {
        outcome = Task.isCancelled ? .interrupted : .failure(error)
      }
      await self?.resolve(claim, outcome)
    }
  }

  /// Preserve the original error for the handle and a description for the graph.
  private enum Outcome: Sendable {
    case success(any Sendable)
    case interrupted
    case failure(any Error)
  }

  private func checkpoint(_ claim: TaskClaim, _ updated: ExecutableTask) async throws {
    try await trampoline.perform { [self] in
      var next = state.withLock { $0.board }
      guard !next.cancelling.contains(claim.taskID) else { throw CancellationError() }
      try next.graph.save(claim, work: updated)
      try await commit(next)
    }
  }

  private func resolve(_ claim: TaskClaim, _ outcome: Outcome) async {
    do {
      try await trampoline.perform { [self] in
        let id = claim.taskID
        var next = state.withLock { $0.board }
        let result: Result<any Sendable, Error>?
        let cancelled = state.withLock { $0.runtimes[id]?.isCancelled == true }
        if next.cancelling.contains(id) || cancelled {
          try next.graph.release(claim)
          try next.remove(id)
          result = .failure(CancellationError())
        } else {
          switch outcome {
          case .success(let value):
            try next.finish(claim)
            result = .success(value)
          case .interrupted:
            try next.graph.release(claim)
            result = nil
          case .failure(let error):
            try next.fail(claim, message: String(describing: error))
            result = .failure(error)
          }
        }
        try await commit(next, finishing: id)
        if let result { finishHandle(id, result) }
      }
    } catch {
      preconditionFailure("Lost worker claim: \(error)")
    }
  }
}
