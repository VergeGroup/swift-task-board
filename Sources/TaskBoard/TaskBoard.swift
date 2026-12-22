import Foundation
import TaskGraph

/// Owns a graph of executable tasks, their workers and an optional durable store.
///
/// Submit operations with a mode, or start from an explicit dependency graph.
/// All edits pass through the board. Read `graph` for the live state and use
/// `snapshot()` to export the durable records.
public actor TaskBoard {
  public typealias Graph = TaskGraph<String, ExecutableTask>
  public typealias Query = Graph.Query

  private let schema: TaskSchema
  private let storage: TaskBoardStorage?
  private var state: BoardState
  private var lastSaved = TaskBoardSnapshot(version: 1, tasks: [])
  private var observers: [UUID: AsyncStream<Graph>.Continuation] = [:]
  private var workers: [TaskNodeID: Task<Void, Never>] = [:]
  private var enabled = false
  private var closed = false
  private var finalized = false

  /// An active registration, in the order runners were added.
  private struct Registration {
    let runner: TaskRunner
    let query: Query

    /// Bind the environment before claiming, so an incompatible runner
    /// cannot change the task's status or consume a concurrency slot.
    func attempt(for node: Graph.Node, running: Int) -> Attempt? {
      guard node.assignee == nil || node.assignee == runner.id,
        running < runner.maxConcurrentTasks, query.matches(node)
      else { return nil }
      return node.work.bind(to: runner.dependencies)
    }

    static func initial(_ runners: [TaskRunner]) -> [Self] {
      precondition(Set(runners.map(\.id)).count == runners.count, "Duplicate runner ID")
      return runners.map { Registration(runner: $0, query: .all) }
    }
  }
  private var registrations: [Registration]
  private var drains: [RunnerID: Task<Void, Never>] = [:]

  /// A failed write of a worker's outcome pauses scheduling until a successful flush.
  public private(set) var storageError: (any Error)?

  // Actor isolation alone permits reentry while storage is suspended. Transfer
  // admission directly to the next writer so no two changes share a baseline.
  private var writing = false
  private var writers: [CheckedContinuation<Void, Never>] = []

  private func acquire() async {
    if writing {
      await withCheckedContinuation { writers.append($0) }
    } else {
      writing = true
    }
  }

  private func unlock() {
    if !writers.isEmpty {
      writers.removeFirst().resume()
    } else {
      writing = false
      schedule()
    }
  }

  /// Runs unreserved work that requires no dependencies.
  public static var standardRunner: TaskRunner {
    TaskRunner(id: "board", maxConcurrentTasks: .max)
  }

  /// Creates an empty in-memory board. Pass an empty runner list for manual execution.
  public init(schema: TaskSchema = .empty, runners: [TaskRunner] = [TaskBoard.standardRunner]) {
    self.schema = schema
    self.storage = nil
    self.state = BoardState()
    self.registrations = Registration.initial(runners)
    enabled = true
  }

  /// Takes over a plan after its old workers have stopped. Use start() to begin execution.
  public init(
    graph: Graph, schema: TaskSchema = .empty, runners: [TaskRunner] = [TaskBoard.standardRunner]
  ) throws {
    for node in graph.nodes { try schema.validate(node.work) }
    self.schema = schema
    self.storage = nil
    self.state = BoardState(graph: graph)
    self.registrations = Registration.initial(runners)
  }

  /// Validates the entire snapshot before a worker can start.
  public init(
    restoring snapshot: TaskBoardSnapshot, schema: TaskSchema,
    storage: TaskBoardStorage? = nil, schemaMismatchPolicy: SchemaMismatchPolicy,
    runners: [TaskRunner] = [TaskBoard.standardRunner],
    onRestorationFailure: (@Sendable (TaskRestorationFailure) -> Void)? = nil
  ) throws {
    self.schema = schema
    self.storage = storage
    self.lastSaved = snapshot
    self.state = try BoardState(
      restoring: snapshot, schema: schema, policy: schemaMismatchPolicy,
      onFailure: onRestorationFailure)
    self.registrations = Registration.initial(runners)
  }

  /// Opens a durable board. An absent snapshot creates a new board. Load errors propagate.
  public static func open(
    schema: TaskSchema, storage: TaskBoardStorage, schemaMismatchPolicy: SchemaMismatchPolicy,
    runners: [TaskRunner] = [TaskBoard.standardRunner],
    onRestorationFailure: (@Sendable (TaskRestorationFailure) -> Void)? = nil
  ) async throws -> TaskBoard {
    let snapshot = try await storage.load() ?? TaskBoardSnapshot(version: 1, tasks: [])
    let board = try TaskBoard(
      restoring: snapshot, schema: schema, storage: storage,
      schemaMismatchPolicy: schemaMismatchPolicy, runners: runners,
      onRestorationFailure: onRestorationFailure)
    await board.start()
    return board
  }

  deinit {
    for worker in workers.values { worker.cancel() }
    for observer in observers.values { observer.finish() }
  }

  public var graph: Graph { state.graph }

  /// Yields the current graph immediately and coalesces changes for slow readers.
  public func graphs() -> AsyncStream<Graph> {
    let id = UUID()
    let (stream, observer) = AsyncStream<Graph>.makeStream(bufferingPolicy: .bufferingNewest(1))
    observer.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
    observer.yield(graph)
    if finalized { observer.finish() } else { observers[id] = observer }
    return stream
  }

  private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
  private func publish() {
    for observer in observers.values { observer.yield(graph) }
  }

  /// Exports durable work, omitting transient tasks and forwarding their incoming edges.
  public func snapshot() throws -> TaskBoardSnapshot { try state.snapshot() }

  /// Persists all current changes and resumes scheduling after a storage failure.
  public func flush() async throws {
    await acquire()
    defer { unlock() }
    guard !finalized else { throw TaskBoardError.closed }
    try await persist(state, force: true)
    storageError = nil
  }

  private func persist(_ next: BoardState, force: Bool = false) async throws {
    guard let storage else { return }
    let snapshot = try next.snapshot()
    guard force || snapshot != lastSaved else { return }
    try await storage.save(snapshot)
    lastSaved = snapshot
  }

  /// Saves before making changes visible or cancelling previous attempts.
  private func commit(_ next: BoardState) async throws {
    if let storageError { throw storageError }
    try await persist(next)
    let cancelled = next.cancelling.subtracting(state.cancelling)
    state = next
    for id in cancelled { workers[id]?.cancel() }
    publish()
  }

  // MARK: Submission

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

  /// Registers a closure as transient work. Inspect its outcome on the graph.
  @discardableResult
  public func task(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil, _ operation: @escaping @Sendable () async throws -> Void
  ) async throws -> TaskNodeID {
    try await insert(
      key: key, mode: mode, priority: priority, assignee: assignee,
      task: AnyTransientTask(operation))
  }

  /// Runs a transient closure when a runner provides this exact dependency type.
  @discardableResult
  public func task<D: Sendable>(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil, dependencies: D.Type,
    _ operation: @escaping @Sendable (D) async throws -> Void
  ) async throws -> TaskNodeID {
    try await insert(
      key: key, mode: mode, priority: priority, assignee: assignee,
      task: AnyTransientTask(dependencies: dependencies, operation))
  }

  /// Registers a transient operation without a context parameter.
  @discardableResult
  public func insert(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: RunnerID? = nil, operation: @escaping @Sendable () async throws -> Void
  ) async throws -> TaskNodeID {
    try await task(key: key, mode: mode, priority: priority, assignee: assignee, operation)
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

  private func submit(
    _ key: String, _ mode: Mode, _ priority: TaskPriority, _ assignee: RunnerID?, _ task: ExecutableTask
  ) async throws -> TaskNodeID {
    try schema.validate(task)
    await acquire()
    defer { unlock() }
    try Task.checkCancellation()
    guard !closed else { throw TaskBoardError.closed }
    var submission = Submission(key: key, state: state)
    mode.submit(&submission)
    guard submission.accepted else { throw CancellationError() }

    var next = state
    try next.cancel(submission.cancellations)
    let id = try next.graph.insert(
      key: key, work: task, dependsOn: submission.dependencies, assignee: assignee)
    next.priorities[id] = priority
    if !submission.dependencies.isEmpty { next.waitsForTermination.insert(id) }
    try await commit(next)
    return id
  }

  /// Counts pending and running tasks, excluding attempts already being cancelled.
  public func count(query: Query = .all) -> Int { state.active(query).count }

  /// Cancels all current registrations. Running work cooperates with cancellation.
  public func cancelAll() async throws { try await cancel(query: .all) }

  /// Cancels matching pending or running operations at the time of admission.
  public func cancel(query: Query) async throws {
    try await edit { state in try state.cancel(state.active(query)) }
  }

  public func cancel(key: String) async throws { try await cancel(query: .key(key)) }

  public func cancel(_ id: TaskNodeID) async throws {
    try await cancel(query: .matching { $0.id == id })
  }

  /// Waits for a snapshot of active registrations, including cancellation cleanup.
  /// Call outside those operations. Blocked or reserved work may require intervention.
  public func waitForAll() async {
    let ids = graph.ids(matching: .anyOf(.pending, .running))
    for await update in graphs() {
      if ids.allSatisfy({ id in
        switch update[id]?.status {
        case .pending, .running: false
        default: true
        }
      }) { return }
    }
  }

  private func edit(_ change: (inout BoardState) throws -> Void) async throws {
    await acquire()
    defer { unlock() }
    guard !closed else { throw TaskBoardError.closed }
    var next = state
    try change(&next)
    try await commit(next)
  }

  public func assign(_ id: TaskNodeID, to runner: RunnerID?) async throws {
    try await edit { try $0.graph.assign(id, to: runner) }
  }

  /// Records a manual completion in one transaction, including the reservation check.
  public func complete(_ id: TaskNodeID, by runner: RunnerID) async throws {
    try await edit {
      let claim = try $0.graph.claim(id, by: runner)
      try $0.finish(claim)
    }
  }

  public func retry(_ id: TaskNodeID) async throws {
    try await edit { try $0.graph.retry(id) }
  }

  // MARK: Worker lifecycle

  /// Adds an execution environment and reconsiders pending work.
  ///
  /// Returns false if the board is closed or this ID is active or draining.
  /// To replace a runner's dependencies, await unregister before registering again.
  @discardableResult
  public func register(_ runner: TaskRunner, matching query: Query = .all) -> Bool {
    guard !closed, runnerStatus(runner.id) == nil else { return false }
    registrations.append(Registration(runner: runner, query: query))
    schedule()
    return true
  }

  /// Returns nil once the registration and its last attempt are gone.
  public func runnerStatus(_ id: RunnerID) -> TaskRunnerStatus? {
    if drains[id] != nil { return .draining }
    return registrations.contains { $0.runner.id == id } ? .active : nil
  }

  /// Stops new assignments and waits for this runner's attempts to finish normally.
  ///
  /// Concurrent callers join the same drain. Cancelling the caller does not
  /// interrupt a worker. Call from outside the runner's own operations, since
  /// they must return before this method can finish.
  public func unregister(_ id: RunnerID) async {
    if let drain = drains[id] {
      await drain.value
      return
    }
    guard let index = registrations.firstIndex(where: { $0.runner.id == id }) else { return }
    registrations.remove(at: index)
    let current = workers.compactMap { taskID, worker -> Task<Void, Never>? in
      guard case .running(let claim) = graph[taskID]?.status, claim.runnerID == id else { return nil }
      return worker
    }
    guard !current.isEmpty else { return }

    // Remove eligibility and reserve the ID in the same actor turn. Only this
    // drain clears it, so a late waiter cannot remove a subsequent registration.
    let drain = Task {
      for worker in current { await worker.value }
      drains[id] = nil
    }
    drains[id] = drain
    await drain.value
  }

  public func start() {
    enabled = true
    schedule()
  }

  /// Cancels workers and waits for them to release unfinished claims.
  public func stop() async {
    enabled = false
    let current = Array(workers.values)
    for worker in current { worker.cancel() }
    for worker in current { await worker.value }
  }

  /// Closes admission, waits for cleanup and persists the last checkpoint.
  public func shutdown() async throws {
    if finalized { return }
    closed = true
    await stop()
    registrations.removeAll()
    for drain in Array(drains.values) { await drain.value }
    await acquire()
    defer { unlock() }
    if finalized { return }
    try await persist(state, force: true)
    storageError = nil
    finalized = true
    for observer in observers.values { observer.finish() }
    observers.removeAll()
  }

  private func schedule() {
    guard enabled, !closed, !writing, storageError == nil,
      !registrations.isEmpty, !graph.readyIDs.isEmpty else { return }

    var types: [ObjectIdentifier: Int] = [:]
    var counts: [RunnerID: Int] = [:]
    for id in workers.keys {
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
        guard let attempt = registration.attempt(for: node, running: counts[runnerID, default: 0])
        else { continue }
        do {
          let claim = try state.graph.claim(id, by: runnerID)
          types[node.work.type, default: 0] += 1
          counts[runnerID, default: 0] += 1
          claimed = true
          launch(attempt, claim: claim, priority: state.priorities[id])
        } catch {
          preconditionFailure("Ready task could not be claimed: \(error)")
        }
        break
      }
    }
    if claimed { publish() }
  }

  private func launch(_ attempt: @escaping Attempt, claim: TaskClaim, priority: TaskPriority?) {
    workers[claim.taskID] = Task.detached(priority: priority) { [weak self] in
      let outcome: Outcome
      do {
        try Task.checkCancellation()
        try await attempt(claim) { [weak self] updated in
          guard let self else { throw CancellationError() }
          try await self.checkpoint(claim, updated)
        }
        outcome = .success
      } catch {
        outcome = Task.isCancelled ? .interrupted : .failure(String(describing: error))
      }
      // Commit cleanup independently of the worker's cancellation flag.
      await Task { [weak self] in await self?.resolve(claim, outcome) }.value
    }
  }

  private enum Outcome: Sendable {
    case success, interrupted, failure(String)
  }

  private func checkpoint(_ claim: TaskClaim, _ updated: ExecutableTask) async throws {
    await acquire()
    defer { unlock() }
    guard !state.cancelling.contains(claim.taskID) else { throw CancellationError() }
    var next = state
    try next.graph.save(claim, work: updated)
    try await commit(next)
  }

  private func resolve(_ claim: TaskClaim, _ outcome: Outcome) async {
    await acquire()
    defer { unlock() }
    let id = claim.taskID
    defer { workers.removeValue(forKey: id) }
    var next = state
    do {
      if next.cancelling.contains(id) {
        try next.graph.release(claim)
        try next.remove(id)
      } else {
        switch outcome {
        case .success: try next.finish(claim)
        case .interrupted: try next.graph.release(claim)
        case .failure(let message): try next.fail(claim, message: message)
        }
      }
    } catch {
      preconditionFailure("Lost worker claim: \(error)")
    }

    do {
      try await commit(next)
    } catch {
      // The effect already ran. Keep the outcome and pause rather than rerunning
      // it or starting successors from a state that is not yet durable.
      state = next
      storageError = error
      publish()
    }
  }
}
