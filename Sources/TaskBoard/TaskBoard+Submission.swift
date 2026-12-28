import TaskGraph

extension TaskBoard {
  /// Submits resumable work and returns a Swift task for this process.
  ///
  /// Pass a fresh ID to address the graph node. Await the task's value for
  /// admission or execution errors and `flush()` for durable confirmation.
  /// Restoring a snapshot creates a new attempt without the original handle.
  @discardableResult
  public func task<T: PersistentTask>(
    id: TaskNodeID = TaskNodeID(), key: TaskKey, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil, task: T
  ) -> Task<Void, Error> {
    submit(id, key, mode, priority, assignee, .persistent(AnyPersistentTask(task)))
  }

  /// Submits a transient value for the lifetime of this board.
  @discardableResult
  public func task<T: TransientTask>(
    id: TaskNodeID = TaskNodeID(), key: TaskKey, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil, task: T
  ) -> Task<Void, Error> {
    submit(id, key, mode, priority, assignee, .transient(AnyTransientTask(task)))
  }

  /// Submits erased work with its original dependencies and concurrency limit.
  @discardableResult
  public func task(
    id: TaskNodeID = TaskNodeID(), key: TaskKey, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil, task: AnyTransientTask
  ) -> Task<Void, Error> {
    submit(id, key, mode, priority, assignee, .transient(task))
  }

  /// Submits a closure that can inspect its task ID and runner.
  @discardableResult
  public func task<Value: Sendable>(
    id: TaskNodeID = TaskNodeID(), key: TaskKey, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil,
    @_inheritActorContext _ operation: @escaping @Sendable @isolated(any) (TaskExecutionContext<Void>) async throws -> Value
  ) -> Task<Value, Error> {
    let work = AnyTransientTask(returning: Value.self) { context in
      try await Self.invoke(operation, context, isolation: operation.isolation)
    }
    return submit(id, key, mode, priority, assignee, .transient(work))
  }

  /// Accepts a closure synchronously and returns a handle for this submission.
  ///
  /// Await the handle's value for the result or the original admission
  /// or operation error. Cancelling the handle targets only this submission.
  /// Pass `id:` to identify this submission in the graph.
  @discardableResult
  public func task<Value: Sendable>(
    id: TaskNodeID = TaskNodeID(), key: TaskKey, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil,
    @_inheritActorContext _ operation: @escaping @Sendable @isolated(any) () async throws -> Value
  ) -> Task<Value, Error> {
    let work = AnyTransientTask(returning: Value.self, dependencies: Void.self) { _ in
      try await Self.invoke(operation, isolation: operation.isolation)
    }
    return submit(id, key, mode, priority, assignee, .transient(work))
  }

  /// Queues work immediately and waits for a runner that provides the requested type.
  @discardableResult
  public func task<D: Sendable, Value: Sendable>(
    id: TaskNodeID = TaskNodeID(), key: TaskKey, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil, dependencies: D.Type,
    @_inheritActorContext _ operation: @escaping @Sendable @isolated(any) (D) async throws -> Value
  ) -> Task<Value, Error> {
    let work = AnyTransientTask(returning: Value.self, dependencies: dependencies) { value in
      try await Self.invoke(operation, value, isolation: operation.isolation)
    }
    return submit(id, key, mode, priority, assignee, .transient(work))
  }

  /// Check on the original actor after any time spent waiting for it.
  /// The worker's earlier check cannot see a replacement during that hop.
  private static func invoke<Value: Sendable>(
    _ operation: @Sendable @isolated(any) () async throws -> Value,
    isolation: isolated (any Actor)?
  ) async throws -> Value {
    try Task.checkCancellation()
    return try await operation()
  }

  /// Context and dependency closures share the same actor entry point.
  private static func invoke<Input: Sendable, Value: Sendable>(
    _ operation: @Sendable @isolated(any) (Input) async throws -> Value,
    _ input: Input, isolation: isolated (any Actor)?
  ) async throws -> Value {
    try Task.checkCancellation()
    return try await operation(input)
  }

  /// Validate before reserving cancellation. A rejected replacement must
  /// leave the original registration and its handle untouched.
  private func submit<Value: Sendable>(
    _ id: TaskNodeID, _ key: TaskKey, _ mode: Mode, _ priority: TaskPriority,
    _ assignee: RunnerID?, _ work: ExecutableTask
  ) -> Task<Value, Error> {
    do { try schema.validate(work) }
    catch { return Task { throw error } }
    let reply = TaskReply()
    let task = Task<Value, Error>(priority: priority) { [weak self] in
      try await withTaskCancellationHandler {
        let result = try await reply.wait()
        guard let value = result as? Value else {
          preconditionFailure("The result must belong to the submitted task.")
        }
        return value
      } onCancel: { [weak self] in
        self?.cancelHandle(id, reply: reply)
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
        try admit(id, key, mode, priority, assignee, work)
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
    let reservation = state.withLock { state -> Result<[TaskRuntime], TaskBoardError> in
      guard !state.closed else { return .failure(.closed) }
      guard state.runtimes[id] == nil, state.board.graph[id] == nil else {
        return .failure(.duplicateID(id))
      }
      let signals = mode.cancelsSameKey
        ? CancellationTarget.key(key).prepareSignals(in: &state) : []
      state.runtimes[id] = .queued(key: key, handle: handle)
      trampoline.enqueue(command)
      return .success(signals)
    }
    switch reservation {
    case .success(let signals): deliverCancellation(signals)
    case .failure(let error): reply.finish(.failure(error))
    }
    return task
  }

  /// Evaluate the mode once against the latest graph, including unsaved edits.
  private func admit(
    _ id: TaskNodeID, _ key: TaskKey, _ mode: Mode, _ priority: TaskPriority,
    _ assignee: RunnerID?, _ work: ExecutableTask
  ) throws {
    var next = try editableState()
    var submission = Submission(key: key, state: next)
    mode.submit(&submission)
    guard submission.accepted else { throw CancellationError() }

    try next.cancel(submission.cancellations)
    try next.graph.insert(
      id: id, key: key, work: work, dependencies: submission.dependencies, assignee: assignee)
    next.priorities[id] = priority
    publish(next)
    notifyCancellation(submission.cancellations)
    if work.isPersistent || !submission.cancellations.isEmpty { persist(next) }
  }

  // MARK: Cancellation

  /// Cancels all pending and running operations.
  ///
  /// Signals work submitted with `task` before returning, even during a save.
  /// Await the value to check the storage write.
  @discardableResult
  public func cancelAll() -> Task<Void, Error> {
    cancel(target: .all)
  }

  /// Cancels pending and running operations with this key.
  ///
  /// Signals work submitted with `task` before returning, even during a save.
  @discardableResult
  public func cancel(key: TaskKey) -> Task<Void, Error> {
    cancel(target: .key(key))
  }

  /// Cancels the registrations matching the query at this position in the queue.
  /// A running worker may continue cleanup after the request has committed.
  @discardableResult
  public func cancel(query: Query) -> Task<Void, Error> {
    cancel(target: .query(query))
  }

  /// A general query needs committed nodes and may invoke user code. Only
  /// the key and all-task conveniences can match a task before admission.
  private enum CancellationTarget: Sendable {
    case all
    case key(TaskKey)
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
        state.runtimes[id]?.scheduleCancellation()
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
        publish(next)
        notifyCancellation(ids)
        persist(next, reply: reply)
      } catch {
        reply.finish(.failure(error))
      }
    }
    // Never evaluate an application-defined query while holding the board lock.
    let signals = state.withLock { state -> [TaskRuntime] in
      defer { trampoline.enqueue(command) }
      guard !state.closed else { return [] }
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

  /// A late cancellation belongs to this handle only. The caller may have
  /// already reused its node ID for another registration.
  private func cancelHandle(_ id: TaskNodeID, reply: TaskReply) {
    trampoline.enqueue { [self] in
      guard var next = state.withLock({ $0.runtimes[id]?.handle?.reply === reply ? $0.board : nil }),
        !next.cancelling.contains(id)
      else { return }
      let durable = next.graph[id]?.work.isPersistent == true
      do { try next.cancel([id]) }
      catch { preconditionFailure("Lost task handle: \(error)") }
      publish(next)
      notifyCancellation([id])
      if durable { persist(next) }
    }
  }

  /// Notify workers after publication, outside the lock. A worker owns its
  /// reply until cleanup finishes. A pending task can resolve immediately.
  private func notifyCancellation(_ ids: Set<TaskNodeID>) {
    for id in ids {
      // A restored node may have had no runtime. Its former ID could
      // already be queued for a new submission after graph publication.
      let runtime = state.withLock { $0.runtimes[id] }
      guard runtime?.queuedKey == nil else { continue }
      runtime?.handle?.cancel()
      if let worker = runtime?.worker {
        worker.cancel()
      } else {
        finishHandle(id, .failure(CancellationError()))
      }
    }
  }

  func finishHandle(_ id: TaskNodeID, _ result: Result<any Sendable, Error>) {
    let runtime = state.withLock { state -> TaskRuntime? in
      guard state.runtimes[id]?.queuedKey == nil else { return nil }
      return state.runtimes.removeValue(forKey: id)
    }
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
      publish(next)
      persist(next)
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
      publish(next)
      finishHandle(id, .success(()))
      persist(next)
    }
  }
}
