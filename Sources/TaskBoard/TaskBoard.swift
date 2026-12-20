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

  /// An agent selects eligible work. Per-type limits apply across all agents.
  private struct Registration {
    let agent: TaskAgent
    let query: Query
  }
  private var agents: [Registration] = []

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

  /// The default board executes unreserved work automatically.
  public static var standardAgent: TaskAgent {
    TaskAgent(id: "board", maxConcurrentTasks: .max)
  }

  /// Creates an empty in-memory board. Pass an empty agent list for manual execution.
  public init(schema: TaskSchema = .empty, agents: [TaskAgent] = [TaskBoard.standardAgent]) {
    self.schema = schema
    self.storage = nil
    self.state = BoardState()
    self.agents = agents.map { Registration(agent: $0, query: .all) }
    enabled = true
  }

  /// Takes over a plan after its old workers have stopped. Use start() to begin execution.
  public init(
    graph: Graph, schema: TaskSchema = .empty, agents: [TaskAgent] = [TaskBoard.standardAgent]
  ) throws {
    for node in graph.nodes { try schema.validate(node.work) }
    self.schema = schema
    self.storage = nil
    self.state = BoardState(graph: graph)
    self.agents = agents.map { Registration(agent: $0, query: .all) }
  }

  /// Validates the entire snapshot before a worker can start.
  public init(
    restoring snapshot: TaskBoardSnapshot, schema: TaskSchema,
    storage: TaskBoardStorage? = nil, schemaMismatchPolicy: SchemaMismatchPolicy,
    agents: [TaskAgent] = [TaskBoard.standardAgent],
    onRestorationFailure: (@Sendable (TaskRestorationFailure) -> Void)? = nil
  ) throws {
    self.schema = schema
    self.storage = storage
    self.lastSaved = snapshot
    self.state = try BoardState(
      restoring: snapshot, schema: schema, policy: schemaMismatchPolicy,
      onFailure: onRestorationFailure)
    self.agents = agents.map { Registration(agent: $0, query: .all) }
  }

  /// Opens a durable board. An absent snapshot creates a new board. Load errors propagate.
  public static func open(
    schema: TaskSchema, storage: TaskBoardStorage, schemaMismatchPolicy: SchemaMismatchPolicy,
    agents: [TaskAgent] = [TaskBoard.standardAgent],
    onRestorationFailure: (@Sendable (TaskRestorationFailure) -> Void)? = nil
  ) async throws -> TaskBoard {
    let snapshot = try await storage.load() ?? TaskBoardSnapshot(version: 1, tasks: [])
    let board = try TaskBoard(
      restoring: snapshot, schema: schema, storage: storage,
      schemaMismatchPolicy: schemaMismatchPolicy, agents: agents,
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
    assignee: AgentID? = nil, task: T
  ) async throws -> TaskNodeID {
    try await submit(key, mode, priority, assignee, .persistent(AnyPersistentTask(task)))
  }

  /// Registers work for this board's lifetime.
  @discardableResult
  public func insert<T: TransientTask>(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: AgentID? = nil, task: T
  ) async throws -> TaskNodeID {
    try await submit(key, mode, priority, assignee, .transient(AnyTransientTask(task)))
  }

  /// Registers a closure as transient work. Inspect its outcome on the graph.
  @discardableResult
  public func task(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: AgentID? = nil, _ operation: @escaping @Sendable () async throws -> Void
  ) async throws -> TaskNodeID {
    try await insert(
      key: key, mode: mode, priority: priority, assignee: assignee,
      task: AnyTransientTask(operation))
  }

  /// Registers a transient operation without a context parameter.
  @discardableResult
  public func insert(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: AgentID? = nil, operation: @escaping @Sendable () async throws -> Void
  ) async throws -> TaskNodeID {
    try await task(key: key, mode: mode, priority: priority, assignee: assignee, operation)
  }

  /// Registers a transient closure that can access its claim.
  @discardableResult
  public func insert(
    key: String, mode: Mode = .concurrent, priority: TaskPriority = .medium,
    assignee: AgentID? = nil, operation: @escaping @Sendable (TransientTaskContext) async throws -> Void
  ) async throws -> TaskNodeID {
    try await insert(
      key: key, mode: mode, priority: priority, assignee: assignee,
      task: AnyTransientTask(operation))
  }

  private func submit(
    _ key: String, _ mode: Mode, _ priority: TaskPriority, _ assignee: AgentID?, _ task: ExecutableTask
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

  public func assign(_ id: TaskNodeID, to agent: AgentID?) async throws {
    try await edit { try $0.graph.assign(id, to: agent) }
  }

  /// Records a manual completion in one transaction, including the reservation check.
  public func complete(_ id: TaskNodeID, by agent: AgentID) async throws {
    try await edit {
      let claim = try $0.graph.claim(id, by: agent)
      try $0.finish(claim)
    }
  }

  public func retry(_ id: TaskNodeID) async throws {
    try await edit { try $0.graph.retry(id) }
  }

  // MARK: Worker lifecycle

  /// Registers or replaces an agent's selection for future assignments.
  public func register(_ agent: TaskAgent, matching query: Query = .all) {
    agents.removeAll { $0.agent.id == agent.id }
    agents.append(Registration(agent: agent, query: query))
    schedule()
  }

  /// Stops new assignments to this agent. Existing attempts finish normally.
  public func unregister(_ id: AgentID) {
    agents.removeAll { $0.agent.id == id }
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
      !agents.isEmpty, !graph.readyIDs.isEmpty else { return }

    var types: [ObjectIdentifier: Int] = [:]
    var counts: [AgentID: Int] = [:]
    for id in workers.keys {
      guard let node = graph[id], case .running(let claim) = node.status else { continue }
      types[node.work.type, default: 0] += 1
      counts[claim.agentID, default: 0] += 1
    }
    var claimed = false
    for id in graph.readyIDs {
      guard let node = graph[id], types[node.work.type, default: 0] < node.work.limit,
        let registration = agents.first(where: {
          (node.assignee == nil || node.assignee == $0.agent.id)
            && counts[$0.agent.id, default: 0] < $0.agent.maxConcurrentTasks
            && $0.query.matches(node)
        }) else { continue }
      let agent = registration.agent.id
      do {
        let claim = try state.graph.claim(id, by: agent)
        types[node.work.type, default: 0] += 1
        counts[agent, default: 0] += 1
        claimed = true
        launch(node.work, claim: claim, priority: state.priorities[id])
      } catch {
        preconditionFailure("Ready task could not be claimed: \(error)")
      }
    }
    if claimed { publish() }
  }

  private func launch(_ task: ExecutableTask, claim: TaskClaim, priority: TaskPriority?) {
    workers[claim.taskID] = Task.detached(priority: priority) { [weak self] in
      let outcome: Outcome
      do {
        try Task.checkCancellation()
        try await task.run(claim) { [weak self] updated in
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
