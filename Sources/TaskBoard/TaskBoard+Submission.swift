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
    // Check on the original actor after any time spent waiting for it.
    // The worker's earlier check cannot see a replacement during that hop.
    @Sendable func invoke(isolation: isolated (any Actor)?) async throws -> Value {
      try Task.checkCancellation()
      return try await operation()
    }
    let work = AnyTransientTask(returning: Value.self, dependencies: Void.self) { _ in
      try await invoke(isolation: operation.isolation)
    }
    return submitClosure(key, mode, priority, assignee, work)
  }

  /// Queues work immediately and waits for a runner that provides the requested type.
  @discardableResult
  public func task<D: Sendable, Value: Sendable>(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil, dependencies: D.Type,
    @_inheritActorContext _ operation: @escaping @Sendable @isolated(any) (D) async throws -> Value
  ) -> Task<Value, Error> {
    @Sendable func invoke(_ value: D, isolation: isolated (any Actor)?) async throws -> Value {
      try Task.checkCancellation()
      return try await operation(value)
    }
    let work = AnyTransientTask(returning: Value.self, dependencies: dependencies) { value in
      try await invoke(value, isolation: operation.isolation)
    }
    return submitClosure(key, mode, priority, assignee, work)
  }

  private func submitClosure<Value: Sendable>(
    _ key: String, _ mode: Mode, _ priority: TaskPriority, _ assignee: RunnerID?, _ work: AnyTransientTask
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
    let command: AsyncTrampoline.Command = { [self] in
      do {
        guard state.withLock({ $0.runtimes[id]?.shouldAdmit == true }) else {
          throw CancellationError()
        }
        try await admit(id, key, mode, priority, assignee, .transient(work))
        state.withLock { $0.runtimes[id]?.markCommitted() }
      } catch {
        state.withLock { $0.runtimes[id] = nil }
        if error is CancellationError {
          handle.invalidate()
        } else {
          reply.finish(.failure(error))
        }
      }
    }
    // Publish the queued handle and reserve its FIFO position together. A
    // concurrent cancellation must never observe one without the other.
    let signals = state.withLock { state -> [TaskRuntime]? in
      guard !state.closed else { return nil }
      let signals = storage == nil && mode.cancelsSameKey
        ? CancellationTarget.key(key).prepareSignals(in: &state) : []
      state.runtimes[id] = .queued(key: key, handle: handle)
      trampoline.enqueue(command)
      return signals
    }
    if let signals {
      deliverCancellation(signals)
    } else {
      reply.finish(.failure(TaskBoardError.closed))
    }
    return task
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
    try await commit(next)
    notifyCancellation(submission.cancellations)
  }

  // MARK: Cancellation

  /// Cancels all pending and running operations.
  ///
  /// An in-memory board signals closures submitted with `task` before this returns.
  /// Await the value to check the storage write.
  @discardableResult
  public func cancelAll() -> Task<Void, Error> {
    cancel(target: .all)
  }

  /// Cancels pending and running operations with this key.
  ///
  /// An in-memory board signals closures submitted with `task` before this returns.
  @discardableResult
  public func cancel(key: String) -> Task<Void, Error> {
    cancel(target: .key(key))
  }

  /// Cancels the registrations matching the query at this position in the queue.
  /// A running worker may continue cleanup after the request has committed.
  @discardableResult
  public func cancel(query: Query) -> Task<Void, Error> {
    cancel(target: .query(query))
  }

  /// A general query needs committed nodes and may invoke user code. Only
  /// the key and all-task conveniences can match a closure before admission.
  private enum CancellationTarget: Sendable {
    case all
    case key(String)
    case query(Query)

    var query: Query {
      switch self {
      case .all: .all
      case .key(let key): .key(key)
      case .query(let query): query
      }
    }

    /// Reserve cancellations under the lock and deliver the signals after unlocking.
    func prepareSignals(in state: inout State) -> [TaskRuntime] {
      if case .query = self { return [] }
      var signals: [TaskRuntime] = []
      for (id, runtime) in state.runtimes {
        guard runtime.handle != nil,
          let key = runtime.queuedKey ?? state.board.activeKey(for: id)
        else { continue }
        if case .key(let target) = self, target != key { continue }
        state.runtimes[id]?.scheduleCancellation(key: key)
        signals.append(runtime)
      }
      return signals
    }
  }

  private func cancel(target: CancellationTarget) -> Task<Void, Error> {
    let reply = TaskReply()
    let command: AsyncTrampoline.Command = { [self] in
      do {
        var next = try editableState()
        let ids = next.active(target.query)
        try next.cancel(ids)
        try await commit(next)
        notifyCancellation(ids)
        reply.finish(.success(()))
      } catch {
        reply.finish(.failure(error))
      }
    }
    // Durable writes can fail. Defer their signals until the command commits.
    // Never evaluate an application-defined query while holding the board lock.
    let signals = state.withLock { state -> [TaskRuntime] in
      defer { trampoline.enqueue(command) }
      guard storage == nil, !state.closed else { return [] }
      return target.prepareSignals(in: &state)
    }
    deliverCancellation(signals)
    return Task { _ = try await reply.wait() }
  }

  /// User cancellation handlers can enqueue replacements. Reserve the command's
  /// FIFO position and release the board lock before calling them.
  private func deliverCancellation(_ signals: [TaskRuntime]) {
    for runtime in signals {
      runtime.handle?.cancel()
      runtime.worker?.cancel()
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
      guard var next = state.withLock({ $0.runtimes[id]?.handle == nil ? nil : $0.board }),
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
      let runtime = state.withLock { $0.runtimes[id] }
      runtime?.handle?.cancel()
      if let worker = runtime?.worker {
        worker.cancel()
      } else {
        finishHandle(id, .failure(CancellationError()))
      }
    }
  }

  func finishHandle(_ id: TaskNodeID, _ result: Result<any Sendable, Error>) {
    let runtime = state.withLock { $0.runtimes.removeValue(forKey: id) }
    runtime?.handle?.reply.finish(result)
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
      if state.withLock({ $0.runtimes[id]?.handle?.allowsManualCompletion == false }) {
        throw TaskGraphError.invalidStatus(id)
      }
      let claim = try next.graph.claim(id, by: runner)
      try next.finish(claim)
      try await commit(next)
      finishHandle(id, .success(()))
    }
  }
}
