import Foundation
import TaskGraph

/// Owns a graph of executable tasks, their workers and an optional durable store.
///
/// Reads return the latest committed graph. Submissions enter a FIFO trampoline
/// synchronously. Only that trampoline writes the graph, even across a suspended
/// save. Runners perform the actual work concurrently outside the trampoline.
public final class TaskBoard: Sendable {
  public typealias Graph = TaskGraph<String, ExecutableTask>
  public typealias Query = Graph.Query

  let schema: TaskSchema
  let storage: TaskBoardStorage?
  let trampoline = AsyncTrampoline()
  let state: TaskLock<State>

  /// The graph and the runtime resources that must agree with its claims.
  ///
  /// The lock protects synchronous readers and runner lifetimes. Commands
  /// compute edits on a copy and release the lock before calling user code.
  struct State: Sendable {
    var board: BoardState
    var registrations: [Registration]
    var enabled: Bool
    var lastSaved = TaskBoardSnapshot(version: 1, tasks: [])
    var storageError: (any Error)?
    var observers: [UUID: AsyncStream<Graph>.Continuation] = [:]
    var workers: [TaskNodeID: Task<Void, Never>] = [:]
    var handles: [TaskNodeID: TaskHandle] = [:]
    /// Closures accepted by the trampoline that have yet to reach the graph.
    var submissions: [TaskNodeID: (key: String, handle: TaskHandle)] = [:]
    /// Submissions cancelled by a later command in the queue. Each must still be
    /// admitted at its own position so its mode can act on earlier work.
    var cancelledSubmissions: Set<TaskNodeID> = []
    var drains: [RunnerID: Task<Void, Never>] = [:]
    var scheduleRequested = false
    var closed = false
    var finalized = false

    /// Whether a closure's result has been given up, even if its command is still queued.
    func isCancelled(_ id: TaskNodeID) -> Bool {
      cancelledSubmissions.contains(id) || handles[id]?.isCancelled() == true
        || submissions[id]?.handle.isCancelled() == true
    }

    /// Recheck these conditions when a queued schedule request reaches the front.
    var canSchedule: Bool {
      enabled && !closed && storageError == nil && !registrations.isEmpty && !board.graph.readyIDs.isEmpty
    }
  }

  /// Runs unreserved work that requires no dependencies.
  public static var standardRunner: TaskRunner {
    TaskRunner(id: "board", maxConcurrentTasks: .max)
  }

  /// Which tasks remain in the graph after their last attempt.
  public enum Retention: Sendable {
    /// Keep completed tasks for history and failed tasks for a retry. A failed
    /// closure keeps its captures, including an owner that holds this board.
    case all
    /// Remove tasks once they complete or fail and release their closures.
    /// Handles still deliver results and errors. Failed tasks cannot be retried.
    case unfinished
  }

  /// Creates an empty in-memory board. Pass an empty runner list for manual execution.
  public init(
    schema: TaskSchema = .empty, runners: [TaskRunner] = [TaskBoard.standardRunner],
    retention: Retention = .all
  ) {
    self.schema = schema
    self.storage = nil
    var board = BoardState()
    board.retention = retention
    self.state = TaskLock(State(
      board: board, registrations: Registration.initial(runners), enabled: true))
  }

  /// Takes over a plan after its old workers have stopped. Use start() to begin execution.
  public init(
    graph: Graph, schema: TaskSchema = .empty, runners: [TaskRunner] = [TaskBoard.standardRunner]
  ) throws {
    for node in graph.nodes { try schema.validate(node.work) }
    self.schema = schema
    self.storage = nil
    self.state = TaskLock(State(
      board: BoardState(graph: graph), registrations: Registration.initial(runners), enabled: false))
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
    let restored = try BoardState(
      restoring: snapshot, schema: schema, policy: schemaMismatchPolicy,
      onFailure: onRestorationFailure)
    self.state = TaskLock(State(
      board: restored, registrations: Registration.initial(runners), enabled: false,
      lastSaved: snapshot))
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
    board.start()
    return board
  }

  deinit {
    let (workers, handles, observers) = state.withLock { ($0.workers, $0.handles, $0.observers) }
    for worker in workers.values { worker.cancel() }
    for handle in handles.values { handle.invalidate() }
    for observer in observers.values { observer.finish() }
  }

  /// The most recent committed graph. Queued commands are not yet visible.
  public var graph: Graph { state.withLock { $0.board.graph } }

  /// Counts committed pending and running tasks, excluding cancellation cleanup.
  public func count(query: Query = .all) -> Int {
    state.withLock { $0.board }.active(query).count
  }

  /// Whether this key has unfinished work, including closures `task` has just accepted.
  ///
  /// Use this for synchronous admission, such as disabling a button. Unlike `count`,
  /// it does not wait for a commit to include a submission or to exclude a cancelled
  /// handle. A closure stops counting before its handle returns the result.
  public func isRunning(key: String) -> Bool {
    let state = state.withLock { $0 }
    return state.submissions.contains { $0.value.key == key && !state.isCancelled($0.key) }
      || state.board.active(.key(key)).contains { !state.isCancelled($0) }
  }

  /// Yields the current graph immediately and coalesces changes for slow readers.
  public func graphs() -> AsyncStream<Graph> {
    let id = UUID()
    let (stream, observer) = AsyncStream<Graph>.makeStream(bufferingPolicy: .bufferingNewest(1))
    observer.onTermination = { [weak self] _ in
      _ = self?.state.withLock { $0.observers.removeValue(forKey: id) }
    }
    let finalized = state.withLock { state in
      // The stream hasn't escaped yet. Buffer the first value before subscribing
      // so an update cannot overtake it. Subsequent yields happen outside the lock.
      observer.yield(state.board.graph)
      if !state.finalized { state.observers[id] = observer }
      return state.finalized
    }
    if finalized { observer.finish() }
    return stream
  }

  /// Waits for work admitted through this point in the command queue, including cleanup.
  ///
  /// Later submissions do not extend the wait. Call outside those operations.
  /// Blocked work or a missing runner may require intervention.
  public func waitForAll() async {
    let ids = await trampoline.barrier { [self] in
      graph.ids(matching: .anyOf(.pending, .running))
    }
    guard !ids.isEmpty else { return }
    for await update in graphs() {
      if ids.allSatisfy({ id in
        switch update[id]?.status {
        case .pending, .running: false
        default: true
        }
      }) { return }
    }
  }

  // MARK: Storage

  /// A failed write of a worker's outcome pauses scheduling until a successful flush.
  public var storageError: (any Error)? { state.withLock { $0.storageError } }

  /// Exports committed durable work, forwarding the incoming edges of omitted tasks.
  public func snapshot() throws -> TaskBoardSnapshot {
    try state.withLock { $0.board }.snapshot()
  }

  /// Persists all changes through this call and resumes scheduling after a storage failure.
  public func flush() async throws {
    try await trampoline.perform { [self] in
      guard !state.withLock({ $0.finalized }) else { throw TaskBoardError.closed }
      try await persist(state.withLock { $0.board }, force: true)
      clearStorageError()
      requestSchedule()
    }
  }

  private func clearStorageError() {
    // An application-defined error can run arbitrary cleanup on release.
    let error = state.withLock { state in
      let previous = state.storageError
      state.storageError = nil
      return previous
    }
    withExtendedLifetime(error) {}
  }

  private func persist(_ next: BoardState, force: Bool = false) async throws {
    guard let storage else { return }
    let snapshot = try next.snapshot()
    let lastSaved = state.withLock { $0.lastSaved }
    guard force || snapshot != lastSaved else { return }
    try await storage.save(snapshot)
    state.withLock { $0.lastSaved = snapshot }
  }

  /// Saves edits before publication. A worker effect has already happened, so
  /// keep its outcome and pause successors if writing that outcome fails.
  func commit(_ next: BoardState, finishing worker: TaskNodeID? = nil) async throws {
    let failure: (any Error)?
    do {
      if let storageError { throw storageError }
      try await persist(next)
      failure = nil
    } catch {
      guard worker != nil else { throw error }
      failure = error
    }
    publish(next, finishing: worker, storageFailure: failure)
  }

  /// Installs a transition made by the trampoline. Release old work outside
  /// the lock since destroying a capture can itself call back into the board.
  func publish(
    _ next: BoardState, finishing worker: TaskNodeID? = nil, storageFailure: (any Error)? = nil
  ) {
    let (previous, observers) = state.withLock { state in
      let previous = state.board
      state.board = next
      if let storageFailure { state.storageError = storageFailure }
      if let worker { state.workers.removeValue(forKey: worker) }
      return (previous, state.observers)
    }
    withExtendedLifetime(previous) {
      for observer in observers.values { observer.yield(next.graph) }
    }
    requestSchedule()
  }

  // MARK: Lifecycle

  /// Starts or resumes scheduling on eligible runners.
  public func start() {
    state.withLock { if !$0.closed { $0.enabled = true } }
    requestSchedule()
  }

  /// Interrupts attempts cooperatively. Unfinished tasks and their handles
  /// stay on this board until a later start, cancellation or shutdown.
  public func stop() async {
    let current = state.withLock { state in
      state.enabled = false
      return state.workers
    }
    for worker in current.values { worker.cancel() }
    for worker in current.values { await worker.value }
  }

  /// Closes admission, waits for cleanup and persists the last checkpoint.
  public func shutdown() async throws {
    // Workers need the trampoline to record their final outcomes. Join them
    // outside the queue, then enqueue the last write behind those outcomes.
    await trampoline.barrier { [self] in state.withLock { $0.closed = true } }
    await stop()
    let drains = state.withLock { $0.drains }
    for drain in drains.values { await drain.value }
    try await trampoline.perform { [self] in
      guard !state.withLock({ $0.finalized }) else { return }
      let (registrations, handles) = state.withLock { state in
        let resources = (state.registrations, state.handles)
        state.registrations = []
        state.handles = [:]
        state.cancelledSubmissions = []
        return resources
      }
      withExtendedLifetime(registrations) {
        for handle in handles.values { handle.invalidate() }
      }
      try await persist(state.withLock { $0.board }, force: true)
      clearStorageError()
      let observers = state.withLock { state in
        state.finalized = true
        let observers = state.observers
        state.observers = [:]
        return observers
      }
      for observer in observers.values { observer.finish() }
    }
  }
}
