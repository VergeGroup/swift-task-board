import Foundation
import TaskGraph

/// Owns unfinished work, its workers and an optional durable store.
///
/// Edges control when work can start. Returning or throwing removes the task
/// and releases its successors. Use Swift concurrency inside one operation
/// when a later step needs a value or requires an earlier step to succeed.
/// Stopping the board preserves interrupted work for restart.
///
/// The graph is authoritative. Its FIFO queue publishes changes independently
/// of the ordered snapshot writer. Use `flush()` to wait for persistence.
///
/// Releasing the board requests cancellation of all workers and resolves
/// outstanding handles. Use `shutdown()` to join workers and confirm the final
/// save. An operation that captures its board can extend the board's lifetime.
public final class TaskBoard: Sendable {
  public typealias Graph = TaskGraph<TaskKey, ExecutableTask>
  public typealias Query = Graph.Query

  let schema: TaskSchema
  let writer: SnapshotWriter?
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
    var observers: [UUID: AsyncStream<Graph>.Continuation] = [:]
    var runtimes: [TaskNodeID: TaskRuntime] = [:]
    var drains: [RunnerID: Task<Void, Never>] = [:]
    var scheduleRequested = false
    var closed = false
    var finalized = false

    /// Recheck these conditions when a queued schedule request reaches the front.
    var canSchedule: Bool {
      enabled && !closed && !registrations.isEmpty && !board.graph.readyIDs.isEmpty
    }
  }

  /// Runs unreserved work that requires no dependencies.
  public static var standardRunner: TaskRunner {
    TaskRunner(id: "board", maxConcurrentTasks: .max)
  }

  /// Creates an empty in-memory board. Pass an empty runner list for manual execution.
  public init(schema: TaskSchema = .empty, runners: [TaskRunner] = [TaskBoard.standardRunner]) {
    self.schema = schema
    self.writer = nil
    self.state = TaskLock(State(
      board: BoardState(), registrations: Registration.initial(runners), enabled: true))
  }

  /// Takes over a plan after its old workers have stopped. Use start() to begin execution.
  /// Completed and failed nodes both satisfy their outgoing edges and leave the plan.
  public init(
    graph: Graph, schema: TaskSchema = .empty, runners: [TaskRunner] = [TaskBoard.standardRunner]
  ) throws {
    let plan = try BoardState(graph: graph, schema: schema)
    self.schema = schema
    self.writer = nil
    self.state = TaskLock(State(
      board: plan, registrations: Registration.initial(runners), enabled: false))
  }

  /// Validates the snapshot structure and decodes only work that can still run.
  public init(
    restoring snapshot: TaskBoardSnapshot, schema: TaskSchema,
    storage: TaskBoardStorage? = nil, schemaMismatchPolicy: SchemaMismatchPolicy,
    runners: [TaskRunner] = [TaskBoard.standardRunner],
    onRestorationFailure: (@Sendable (TaskRestorationFailure) -> Void)? = nil
  ) throws {
    self.schema = schema
    let restored = try BoardState(
      restoring: snapshot, schema: schema, policy: schemaMismatchPolicy,
      onFailure: onRestorationFailure)
    let clean = snapshot.tasks.count == restored.graph.count
    self.writer = storage.map { SnapshotWriter(storage: $0, lastSaved: clean ? snapshot : nil) }
    self.state = TaskLock(State(
      board: restored, registrations: Registration.initial(runners), enabled: false))
  }

  /// Opens a durable board. An absent snapshot creates a new board.
  /// If restoration drops records, the reduced snapshot must save before execution.
  public static func open(
    schema: TaskSchema, storage: TaskBoardStorage, schemaMismatchPolicy: SchemaMismatchPolicy,
    runners: [TaskRunner] = [TaskBoard.standardRunner],
    onRestorationFailure: (@Sendable (TaskRestorationFailure) -> Void)? = nil
  ) async throws -> TaskBoard {
    let snapshot = try await storage.load() ?? TaskBoardSnapshot(version: TaskBoardSnapshot.currentVersion, tasks: [])
    let board = try TaskBoard(
      restoring: snapshot, schema: schema, storage: storage,
      schemaMismatchPolicy: schemaMismatchPolicy, runners: runners,
      onRestorationFailure: onRestorationFailure)
    // Rewrite legacy history and discarded records before starting any workers.
    if board.writer?.isCurrent == false { try await board.flush() }
    board.start()
    return board
  }

  deinit {
    let (runtimes, observers) = state.withLock { ($0.runtimes, $0.observers) }
    for runtime in runtimes.values { runtime.worker?.cancel() }
    for runtime in runtimes.values { runtime.handle?.invalidate() }
    for observer in observers.values { observer.finish() }
  }

  /// The most recent committed unfinished work, including cancellation cleanup.
  public var graph: Graph { state.withLock { $0.board.graph } }

  /// Counts committed pending and running tasks, excluding cancellation cleanup.
  public func count(query: Query = .all) -> Int {
    state.withLock { $0.board }.active(query).count
  }

  /// Whether this key has unfinished work, including newly queued submissions.
  ///
  /// Use this for synchronous admission, such as disabling a button. Unlike `count`,
  /// it does not wait for a commit to include a submission or to exclude a cancelled
  /// handle. A submission stops counting before its handle returns the result.
  public func isRunning(key: TaskKey) -> Bool {
    let (runtimes, board) = state.withLock { ($0.runtimes, $0.board) }
    return runtimes.values.contains { $0.queuedKey == key && !$0.isCancelled }
      || board.active(.key(key)).contains { runtimes[$0]?.isCancelled != true }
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
      state.withLock { state in
        state.board.graph.ids(matching: .all).union(state.runtimes.compactMap { id, runtime in
          runtime.worker == nil ? nil : id
        })
      }
    }
    guard !ids.isEmpty else { return }
    for await update in graphs() {
      if ids.allSatisfy({ update[$0] == nil }) { break }
    }
    // Removed durable nodes can still have an outstanding outcome write.
    let finishing = state.withLock { state in ids.compactMap { state.runtimes[$0]?.worker } }
    for worker in finishing { await worker.value }
  }

  // MARK: Storage

  /// Failed writes pause durable starts until a successful flush.
  public var storageError: (any Error)? { writer?.error }

  /// Exports committed durable work, forwarding the incoming edges of omitted tasks.
  public func snapshot() throws -> TaskBoardSnapshot {
    try state.withLock { $0.board }.snapshot()
  }

  /// Persists all changes through this call and resumes scheduling after a storage failure.
  public func flush() async throws {
    let reply = try await trampoline.perform { [self] in
      guard !state.withLock({ $0.finalized }) else { throw TaskBoardError.closed }
      return enqueueFlush()
    }
    _ = try await reply.wait()
  }

  /// Capture the graph here so a later mutation cannot overtake this flush.
  private func enqueueFlush() -> TaskReply {
    let reply = TaskReply()
    persist(state.withLock { $0.board }, retry: true, reply: reply)
    return reply
  }

  /// Only snapshots cross the queue boundary. An encoding failure has the
  /// same ordering and recovery semantics as a failed storage write.
  func persist(_ next: BoardState, retry: Bool = false, reply: TaskReply? = nil) {
    guard let writer else {
      reply?.finish(.success(()))
      return
    }
    writer.enqueue(Result { try next.snapshot() }, retry: retry, reply: reply) { [weak self] in
      self?.requestSchedule()
    }
  }

  /// Installs a transition made by the graph queue. Release old work outside
  /// the lock since destroying a capture can itself call back into the board.
  func publish(_ next: BoardState, finishing worker: TaskNodeID? = nil) {
    let (previous, observers) = state.withLock { state in
      let previous = state.board
      state.board = next
      if let worker {
        // A stopped task keeps its handle for the next attempt. Work without
        // a caller owns no runtime resources between attempts.
        state.runtimes[worker] = state.runtimes[worker]?.handle.map(TaskRuntime.waiting)
      }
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
    // Direct restoration can drop obsolete records without going through open().
    if writer?.needsInitialSave == true {
      trampoline.enqueue { [self] in
        guard writer?.needsInitialSave == true, !state.withLock({ $0.closed }) else { return }
        persist(state.withLock { $0.board })
      }
    }
    requestSchedule()
  }

  /// Interrupts attempts cooperatively. Unfinished tasks and their handles
  /// stay on this board until a later start, cancellation or shutdown.
  public func stop() async {
    let current = state.withLock { state in
      state.enabled = false
      return state.runtimes.values.compactMap(\.worker)
    }
    for worker in current { worker.cancel() }
    for worker in current { await worker.value }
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
      let (registrations, runtimes) = state.withLock { state in
        let resources = (state.registrations, state.runtimes)
        state.registrations = []
        state.runtimes = [:]
        return resources
      }
      withExtendedLifetime(registrations) {
        for runtime in runtimes.values { runtime.handle?.invalidate() }
      }
      _ = try await enqueueFlush().wait()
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
