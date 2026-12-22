import Foundation
import TaskGraph

/// A shared graph that hands each available task to one eligible worker.
///
/// Create one board for all participants in a process. Workers request work
/// with ``claimNext(for:matching:)``. A UI can observe ``snapshots()`` and claim
/// particular tasks by ID. A board stays open when all current work is done.
public actor GraphBoard<Key: Sendable, Work: Sendable> {
  public typealias Graph = TaskGraph<Key, Work>
  public typealias Node = Graph.Node
  public typealias Query = Graph.Query

  private var graph: Graph
  private var observers: [UUID: AsyncStream<Graph>.Continuation] = [:]
  private var waiters: [Waiter] = []

  /// Creates a board from a plan or the current state of a graph.
  ///
  /// Existing claims stay valid. Use ``init(restoring:)`` after the workers
  /// that owned those claims have gone away.
  public init(graph: Graph = .init()) {
    self.graph = graph
  }

  /// Resumes a saved graph, making interrupted work available under fresh claims.
  ///
  /// Only restore when the previous board and its workers are no longer active.
  public init(restoring graph: Graph) {
    self.graph = graph
    self.graph.recoverInterruptedTasks()
  }

  deinit {
    for observer in observers.values { observer.finish() }
  }

  /// Returns the current graph, including reservations, checkpoints and completions.
  public func snapshot() -> Graph { graph }

  /// Observes the current graph followed by changes. Slow readers receive the latest state.
  ///
  /// Each call creates an independent subscription. Workers do not subscribe.
  public func snapshots() -> AsyncStream<Graph> {
    let id = UUID()
    let (stream, observer) = AsyncStream<Graph>.makeStream(bufferingPolicy: .bufferingNewest(1))
    observer.onTermination = { [weak self] _ in
      Task { await self?.removeObserver(id) }
    }
    observers[id] = observer
    observer.yield(graph)
    return stream
  }

  private func removeObserver(_ id: UUID) {
    observers.removeValue(forKey: id)
  }

  private func publish() {
    for observer in observers.values { observer.yield(graph) }
  }

  // MARK: Editing

  /// Adds work, optionally reserving it before any worker can claim it.
  @discardableResult
  public func insert(
    key: Key, work: Work, dependsOn dependencies: Set<TaskNodeID> = [], assignee: RunnerID? = nil
  ) throws -> TaskNodeID {
    let id = try graph.insert(key: key, work: work, dependsOn: dependencies, assignee: assignee)
    offerAndPublish(id)
    return id
  }

  /// Resolves prerequisites and inserts the task in the same actor turn.
  ///
  /// Later matches do not extend the wait. If nothing matches, the new task
  /// can be claimed immediately.
  @discardableResult
  public func insert(
    key: Key, work: Work, dependsOn query: Query, assignee: RunnerID? = nil
  ) throws -> TaskNodeID {
    let id = try graph.insert(key: key, work: work, dependsOn: query, assignee: assignee)
    offerAndPublish(id)
    return id
  }

  /// Reserves work for a person or runner. Pass `nil` to open it to everyone.
  public func assign(_ id: TaskNodeID, to assignee: RunnerID?) throws {
    try graph.assign(id, to: assignee)
    offerAndPublish(id)
  }

  /// Replaces pending work and checks whether it now matches a waiting worker.
  public func update(_ id: TaskNodeID, work: Work) throws {
    try graph.update(id, work: work)
    offerAndPublish(id)
  }

  /// Replaces the prerequisites of pending work.
  public func setDependencies(_ dependencies: Set<TaskNodeID>, for id: TaskNodeID) throws {
    try graph.setDependencies(dependencies, for: id)
    offerAndPublish(id)
  }

  /// Replaces prerequisites with current matches except the target, rejecting cycles.
  public func setDependencies(_ query: Query, for id: TaskNodeID) throws {
    try graph.setDependencies(query, for: id)
    offerAndPublish(id)
  }

  /// Removes a task and passes its prerequisites to its successors.
  public func remove(_ id: TaskNodeID) throws {
    let ready = try graph.cancel(id)
    for next in ready { offer(next) }
    publish()
  }

  // MARK: Execution

  /// Claims a specific ready task for a person or a runner without waiting.
  public func claim(_ id: TaskNodeID, by runnerID: RunnerID) throws -> TaskClaim {
    let claim = try graph.claim(id, by: runnerID)
    publish()
    return claim
  }

  /// Waits for a compatible task and claims it before resuming the caller.
  ///
  /// Empty boards accept requests. Each newly available task goes to the oldest
  /// eligible waiter. Keep the predicate fast, synchronous and dependent only on
  /// the supplied pending node. Task order among multiple ready nodes is unspecified.
  ///
  /// Cancellation while waiting throws `CancellationError`. Once this call
  /// returns, the caller owns the claim and must finish, fail or release it.
  public func claimNext(
    for runnerID: RunnerID, matching matches: @escaping @Sendable (Node) -> Bool = { _ in true }
  ) async throws -> TaskClaim {
    try await nextAssignment(for: runnerID, matching: matches).claim
  }

  /// Waits for a ready, eligible node matching the query, including future arrivals.
  public func claimNext(for runnerID: RunnerID, matching query: Query) async throws -> TaskClaim {
    try await claimNext(for: runnerID, matching: query.matches)
  }

  /// Saves a checkpoint in the graph without releasing this claim.
  public func save(_ claim: TaskClaim, work: Work) throws {
    try graph.save(claim, work: work)
    publish()
  }

  /// Records success and offers only the successors that have just become ready.
  public func finish(_ claim: TaskClaim) throws {
    let ready = try graph.finish(claim)
    for next in ready { offer(next) }
    publish()
  }

  /// Returns unfinished work to the board, preserving its reservation and last checkpoint.
  public func release(_ claim: TaskClaim) throws {
    try graph.release(claim)
    offerAndPublish(claim.taskID)
  }

  /// Records a failure. Dependents wait until the task is retried and completed.
  public func fail(_ claim: TaskClaim, message: String) throws {
    try graph.fail(claim, message: message)
    publish()
  }

  /// Makes failed work available for another attempt.
  public func retry(_ id: TaskNodeID) throws {
    try graph.retry(id)
    offerAndPublish(id)
  }

  // MARK: Matching

  /// A claim and the node captured during the same actor turn.
  struct Assignment: Sendable {
    let claim: TaskClaim
    let node: Node
  }

  /// One outstanding request per idle worker, including multiple workers of one runner.
  private struct Waiter {
    let id: UUID
    let runnerID: RunnerID
    let matches: @Sendable (Node) -> Bool
    let continuation: CheckedContinuation<Assignment, Error>

    func accepts(_ node: Node) -> Bool {
      (node.assignee == nil || node.assignee == runnerID) && matches(node)
    }
  }

  /// The number of idle workers with an outstanding request.
  public var waitingCount: Int { waiters.count }

  func nextAssignment(
    for runnerID: RunnerID, matching matches: @escaping @Sendable (Node) -> Bool
  ) async throws -> Assignment {
    let requestID = UUID()
    let assignment: Assignment = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        // Registration and the initial lookup must be atomic with respect to
        // both cancellation and graph edits. No other waiter can use these nodes.
        guard !Task.isCancelled else {
          continuation.resume(throwing: CancellationError())
          return
        }
        let waiter = Waiter(
          id: requestID, runnerID: runnerID, matches: matches, continuation: continuation)
        if let id = graph.readyIDs.first(where: { graph[$0].map(waiter.accepts) == true }) {
          deliver(id, to: waiter)
          publish()
        } else {
          waiters.append(waiter)
        }
      }
    } onCancel: {
      Task { await self.cancelRequest(requestID) }
    }

    // The offer may have won the race with cancelRequest. Return the task
    // to the next waiter before reporting cancellation to this one.
    if Task.isCancelled {
      try release(assignment.claim)
      throw CancellationError()
    }
    return assignment
  }

  private func cancelRequest(_ id: UUID) {
    guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
    waiters.remove(at: index).continuation.resume(throwing: CancellationError())
  }

  /// Publish the updated graph after any immediate handoff to a waiting worker.
  private func offerAndPublish(_ id: TaskNodeID) {
    offer(id)
    publish()
  }

  /// Match just this changed node. Unrelated requests stay suspended.
  private func offer(_ id: TaskNodeID) {
    guard !waiters.isEmpty, let node = graph[id], node.isReady,
      let index = waiters.firstIndex(where: { $0.accepts(node) })
    else { return }
    deliver(id, to: waiters.remove(at: index))
  }

  private func deliver(_ id: TaskNodeID, to waiter: Waiter) {
    do {
      let claim = try graph.claim(id, by: waiter.runnerID)
      guard let node = graph[id] else { preconditionFailure("A claim must retain its node") }
      waiter.continuation.resume(returning: Assignment(claim: claim, node: node))
    } catch {
      waiter.continuation.resume(throwing: error)
    }
  }
}
