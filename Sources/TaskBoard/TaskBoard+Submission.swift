import TaskGraph

extension TaskBoard {
  /// Registers a task with a known decoder and stores it before execution.
  @discardableResult
  public func insert<T: PersistentTask>(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil, task: T
  ) async throws -> TaskNodeID {
    try await submit(key, mode, priority, assignee, .persistent(AnyPersistentTask(task)))
  }

  /// Registers work for this board's lifetime.
  @discardableResult
  public func insert<T: TransientTask>(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil, task: T
  ) async throws -> TaskNodeID {
    try await insert(
      key: key, mode: mode, priority: priority, assignee: assignee, task: AnyTransientTask(task))
  }

  /// Registers an erased operation with the requirements of its original type.
  @discardableResult
  public func insert(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil, task: AnyTransientTask
  ) async throws -> TaskNodeID {
    try await submit(key, mode, priority, assignee, .transient(task))
  }

  /// Registers a transient operation without a context parameter.
  @discardableResult
  public func insert(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil, operation: @escaping @Sendable () async throws -> Void
  ) async throws -> TaskNodeID {
    try await insert(
      key: key, mode: mode, priority: priority, assignee: assignee, task: AnyTransientTask(operation))
  }

  /// Registers a transient closure that can access its claim.
  @discardableResult
  public func insert(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil,
    operation: @escaping @Sendable (TaskExecutionContext<Void>) async throws -> Void
  ) async throws -> TaskNodeID {
    try await insert(
      key: key, mode: mode, priority: priority, assignee: assignee,
      task: AnyTransientTask(operation))
  }

  /// Registers a closure for a specific dependency type and returns its committed ID.
  @discardableResult
  public func insert<D: Sendable>(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil, dependencies: D.Type,
    operation: @escaping @Sendable (D) async throws -> Void
  ) async throws -> TaskNodeID {
    try await insert(
      key: key, mode: mode, priority: priority, assignee: assignee,
      task: AnyTransientTask(dependencies: dependencies, operation))
  }

  /// Accepts a closure synchronously and returns a handle for this submission.
  ///
  /// Await the handle's value for the result or the original admission, storage
  /// or operation error. Cancelling the handle targets only this submission.
  /// Use `insert` instead when you need a committed graph ID.
  @discardableResult
  public func task<Value: Sendable>(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil,
    @_inheritActorContext _ operation: @escaping @Sendable @isolated(any) () async throws -> Value
  ) -> Task<Value, Error> {
    task(key: key, mode: mode, priority: priority, assignee: assignee, dependencies: Void.self) { _ in
      try await operation()
    }
  }

  /// Queues work immediately and waits for a runner that provides the requested type.
  @discardableResult
  public func task<D: Sendable, Value: Sendable>(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil, dependencies: D.Type,
    @_inheritActorContext _ operation: @escaping @Sendable @isolated(any) (D) async throws -> Value
  ) -> Task<Value, Error> {
    let id = TaskNodeID()
    let reply = TaskReply()
    let task = Task<Value, Error>(priority: priority) { [weak self] in
      try await withTaskCancellationHandler {
        let result = try await reply.wait()
        guard let value = result as? Value else {
          preconditionFailure("The result must belong to the submitted closure.")
        }
        return value
      } onCancel: { [weak self] in
        self?.cancelHandle(id)
      }
    }
    let handle = TaskHandle(
      isCancelled: { task.isCancelled }, cancel: { task.cancel() },
      allowsManualCompletion: Value.self == Void.self, reply: reply)
    let work = AnyTransientTask(returning: Value.self, dependencies: dependencies) { value in
      try await operation(value)
    }
    state.withLock { $0.submissions[id] = (key, handle) }
    // Reserve the position here. Starting a separate task to submit would let
    // consecutive calls with the same key enter the queue out of order.
    trampoline.enqueue { [self] in
      // The graph takes over before the entry goes away, so isRunning sees no gap.
      defer { withExtendedLifetime(state.withLock { $0.submissions.removeValue(forKey: id) }) {} }
      do {
        guard !handle.isCancelled() else { throw CancellationError() }
        try await admit(id, key, mode, priority, assignee, .transient(work))
        state.withLock { $0.handles[id] = handle }
      } catch is CancellationError {
        handle.invalidate()
      } catch {
        reply.finish(.failure(error))
      }
    }
    return task
  }

  /// Runtime-only access to the task awaiting one transient operation.
  struct TaskHandle: Sendable {
    let isCancelled: @Sendable () -> Bool
    let cancel: @Sendable () -> Void
    let allowsManualCompletion: Bool
    let reply: TaskReply

    func invalidate() {
      cancel()
      reply.finish(.failure(CancellationError()))
    }
  }

  private func submit(
    _ key: String, _ mode: Mode, _ priority: TaskPriority, _ assignee: RunnerID?, _ work: ExecutableTask
  ) async throws -> TaskNodeID {
    try schema.validate(work)
    let cancelled = TaskLock(false)
    return try await withTaskCancellationHandler {
      try await trampoline.perform { [self] in
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        let id = TaskNodeID()
        try await admit(id, key, mode, priority, assignee, work)
        return id
      }
    } onCancel: {
      cancelled.withLock { $0 = true }
    }
  }

  /// Runs only on the trampoline. Evaluate the mode once against the most
  /// recent commit, including the outcome of any preceding storage write.
  private func admit(
    _ id: TaskNodeID, _ key: String, _ mode: Mode, _ priority: TaskPriority,
    _ assignee: RunnerID?, _ work: ExecutableTask
  ) async throws {
    var next = try editableState()
    var submission = Submission(key: key, state: next)
    mode.submit(&submission)
    guard submission.accepted else { throw CancellationError() }

    try next.cancel(submission.cancellations)
    try next.graph.insert(
      id: id, key: key, work: work, dependencies: submission.dependencies, assignee: assignee)
    next.priorities[id] = priority
    if !submission.dependencies.isEmpty { next.waitsForTermination.insert(id) }
    try await commit(next)
    notifyCancellation(submission.cancellations)
  }

  // MARK: Cancellation

  /// Queues a cancellation request. Await its value to check the storage write.
  @discardableResult
  public func cancelAll() -> Task<Void, Error> {
    cancelHandles { _ in true }
    return cancel(query: .all)
  }

  /// Cancels the registrations matching the query at this position in the queue.
  /// A running worker may continue cleanup after the request has committed.
  @discardableResult
  public func cancel(query: Query) -> Task<Void, Error> {
    let reply = TaskReply()
    trampoline.enqueue { [self] in
      do {
        var next = try editableState()
        let ids = next.active(query)
        try next.cancel(ids)
        try await commit(next)
        notifyCancellation(ids)
        reply.finish(.success(()))
      } catch {
        reply.finish(.failure(error))
      }
    }
    return Task { _ = try await reply.wait() }
  }

  /// Cancels pending and running operations with this key.
  ///
  /// An in-memory board cancels closures submitted with `task` before this returns.
  @discardableResult
  public func cancel(key: String) -> Task<Void, Error> {
    cancelHandles { $0 == key }
    return cancel(query: .key(key))
  }

  /// Signals closures without waiting for the queue. Only an in-memory board can
  /// do this, because a rejected storage write must leave its operations intact.
  private func cancelHandles(where matches: (String) -> Bool) {
    guard storage == nil else { return }
    let (submissions, handles, workers, graph, closed) = state.withLock {
      ($0.submissions, $0.handles, $0.workers, $0.board.graph, $0.closed)
    }
    guard !closed else { return }
    for submission in submissions.values where matches(submission.key) {
      submission.handle.cancel()
    }
    for (id, handle) in handles {
      guard let node = graph[id], matches(node.key) else { continue }
      switch node.status {
      case .pending, .running: break
      case .completed, .failed: continue
      }
      handle.cancel()
      workers[id]?.cancel()
    }
  }

  /// Queues cancellation of one registration.
  @discardableResult
  public func cancel(_ id: TaskNodeID) -> Task<Void, Error> {
    cancel(query: .matching { $0.id == id })
  }

  /// Every handle belongs to a transient node. Removing it forwards exactly
  /// the same edges as snapshot projection, even while durable writes are paused.
  private func cancelHandle(_ id: TaskNodeID) {
    trampoline.enqueue { [self] in
      guard var next = state.withLock({ $0.handles[id] == nil ? nil : $0.board }),
        !next.cancelling.contains(id)
      else { return }
      do { try next.cancel([id]) }
      catch { preconditionFailure("Lost task handle: \(error)") }
      publish(next)
      notifyCancellation([id])
    }
  }

  /// Notify workers after publication, outside the lock. A worker owns its
  /// reply until cleanup finishes. A pending task can resolve immediately.
  private func notifyCancellation(_ ids: Set<TaskNodeID>) {
    for id in ids {
      let (worker, handle) = state.withLock { ($0.workers[id], $0.handles[id]) }
      handle?.cancel()
      if let worker {
        worker.cancel()
      } else {
        finishHandle(id, .failure(CancellationError()))
      }
    }
  }

  func finishHandle(_ id: TaskNodeID, _ result: Result<any Sendable, Error>) {
    let handle = state.withLock { $0.handles.removeValue(forKey: id) }
    handle?.reply.finish(result)
  }

  // MARK: Graph edits

  private func editableState() throws -> BoardState {
    try state.withLock { state in
      guard !state.closed else { throw TaskBoardError.closed }
      return state.board
    }
  }

  /// Reserves a task for a runner or clears its reservation.
  public func assign(_ id: TaskNodeID, to runner: RunnerID?) async throws {
    try await trampoline.perform { [self] in
      var next = try editableState()
      try next.graph.assign(id, to: runner)
      try await commit(next)
    }
  }

  /// Records a manual completion, checking reservations in the same command.
  /// A closure returning a non-Void result must run to produce that value.
  public func complete(_ id: TaskNodeID, by runner: RunnerID) async throws {
    try await trampoline.perform { [self] in
      var next = try editableState()
      if state.withLock({ $0.handles[id]?.allowsManualCompletion == false }) {
        throw TaskGraphError.invalidStatus(id)
      }
      let claim = try next.graph.claim(id, by: runner)
      try next.finish(claim)
      try await commit(next)
      finishHandle(id, .success(()))
    }
  }

  /// Retries failed work. A handle from the failed attempt retains its original error.
  public func retry(_ id: TaskNodeID) async throws {
    try await trampoline.perform { [self] in
      var next = try editableState()
      try next.graph.retry(id)
      try await commit(next)
    }
  }
}
