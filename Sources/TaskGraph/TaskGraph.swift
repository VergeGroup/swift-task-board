import Foundation

/// The stable identity of one occurrence of work in a graph.
///
/// Two nodes can have the same key and work while retaining distinct identities.
public struct TaskNodeID: Hashable, Codable, Sendable {
  public let rawValue: UUID

  /// Creates a fresh identity to pass to a board before submitting work.
  public init() {
    rawValue = UUID()
  }
}

/// An edit that cannot be applied to the current graph.
public enum TaskGraphError: Error, Equatable {
  /// The node was removed or belongs to a different graph.
  case unknownNode(TaskNodeID)
  /// The proposed dependencies would make this node wait for itself.
  case cyclicDependency(TaskNodeID)
  /// The node cannot start or finish while a prerequisite remains.
  case unresolvedDependencies(TaskNodeID)
  /// The requested operation is incompatible with the task's current status.
  case invalidStatus(TaskNodeID)
  /// Another participant has been assigned this task.
  case assignedToAnotherRunner(TaskNodeID)
  /// The supplied claim no longer identifies the active attempt.
  case staleClaim(TaskNodeID)
}

/// A value describing work and progress in a directed acyclic graph.
///
/// Advance a disposable copy by finishing nodes by ID. For a shared board,
/// claim a node and finish the claim to retain the node and its edges.
/// Each dependency points to an earlier node and represents completion order.
/// A key groups nodes without imposing any ordering of its own.
public struct TaskGraph<Key, Work> {

  /// A snapshot of an item, its prerequisites, and its execution status.
  public struct Node: Identifiable {
    public let id: TaskNodeID
    public let key: Key
    public fileprivate(set) var work: Work
    public fileprivate(set) var dependencies: Set<TaskNodeID>

    /// The participant to whom the task is reserved. A nil value allows any runner.
    public fileprivate(set) var assignee: RunnerID?

    /// The current attempt or result, independent of any explicit assignment.
    public fileprivate(set) var status: TaskStatus = .pending

    // A retained completion satisfies one edge. Count it once per successor so a
    // wide join never has to scan all predecessors for each task that finishes.
    fileprivate var completedDependencyCount = 0

    /// Whether the task is pending and all of its prerequisites have succeeded.
    public var isReady: Bool {
      status == .pending && completedDependencyCount == dependencies.count
    }
  }

  // Keep prerequisites before dependents for layout, composition and coding.
  // Compact removed IDs in batches so finishing a chain doesn't shift every item.
  private var order: [TaskNodeID] = []
  // Only IDs still occupying a removed slot. Reusing one must append it once
  // after its new prerequisites, even before the next batch compaction.
  private var removedIDs: Set<TaskNodeID> = []
  private var entries: [TaskNodeID: Node] = [:]
  private var successors: [TaskNodeID: Set<TaskNodeID>] = [:]

  /// Pending nodes with no unfinished prerequisites, including those reserved for a runner.
  public private(set) var readyIDs: Set<TaskNodeID> = []

  /// Creates an empty graph.
  public init() {}

  /// All nodes in topological order, including retained completions.
  ///
  /// Nodes stay in insertion order until a dependency edit requires reordering.
  public var nodes: [Node] { order.compactMap { entries[$0] } }

  /// Returns current matches in the same topological order as `nodes`.
  public func nodes(matching query: Query) -> [Node] {
    order.compactMap { id in
      guard let node = entries[id], query.matches(node) else { return nil }
      return node
    }
  }

  /// Resolves a selection to stable node identities.
  public func ids(matching query: Query) -> Set<TaskNodeID> {
    var result: Set<TaskNodeID> = []
    for node in entries.values where query.matches(node) { result.insert(node.id) }
    return result
  }

  /// Counts matches without building an array of nodes.
  public func count(matching query: Query) -> Int {
    entries.values.reduce(into: 0) { if query.matches($1) { $0 += 1 } }
  }

  /// Stops searching as soon as a node matches.
  public func contains(matching query: Query) -> Bool {
    entries.values.contains(where: query.matches)
  }

  /// Groups nodes by dependency depth, preserving their order within each layer.
  ///
  /// Each node sits one layer after its deepest prerequisite. Layers preserve
  /// the shape of the graph across retained completions. Use ``readyIDs`` to
  /// find available work, which can span multiple layers.
  public var layers: [[Node]] {
    var depths: [TaskNodeID: Int] = [:]
    var result: [[Node]] = []
    for id in order {
      guard let node = entries[id] else { continue }
      let depth = (node.dependencies.compactMap { depths[$0] }.max() ?? -1) + 1
      if result.count == depth { result.append([]) }
      result[depth].append(node)
      depths[id] = depth
    }
    return result
  }

  public var count: Int { entries.count }

  public var isEmpty: Bool { entries.isEmpty }

  /// Looks up a node by its stable identity.
  public subscript(id: TaskNodeID) -> Node? { entries[id] }

  /// Adds work that must wait for every specified node to finish.
  ///
  /// Dependencies must already exist. Completed nodes count as satisfied.
  /// Set `assignee` to reserve the task when inserting it.
  /// - Throws: ``TaskGraphError/unknownNode(_:)`` for a missing dependency.
  @discardableResult
  public mutating func insert(
    key: Key, work: Work, dependsOn dependencies: Set<TaskNodeID>, assignee: RunnerID? = nil
  ) throws -> TaskNodeID {
    for id in dependencies where entries[id] == nil {
      throw TaskGraphError.unknownNode(id)
    }
    return append(key: key, work: work, dependencies: dependencies, assignee: assignee)
  }

  /// Appends work whose predecessors have already been resolved by the builder.
  mutating func append(
    key: Key, work: Work, dependencies: Set<TaskNodeID>, assignee: RunnerID?
  ) -> TaskNodeID {
    let id = TaskNodeID()
    append(Node(
      id: id, key: key, work: work, dependencies: dependencies, assignee: assignee,
      completedDependencyCount: completedCount(in: dependencies)
    ))
    return id
  }

  private func completedCount(in dependencies: Set<TaskNodeID>) -> Int {
    dependencies.reduce(into: 0) { count, id in
      if entries[id]?.status.isCompleted == true { count += 1 }
    }
  }

  private mutating func append(_ node: Node) {
    if removedIDs.remove(node.id) != nil { order.removeAll { $0 == node.id } }
    entries[node.id] = node
    order.append(node.id)
    if node.isReady { readyIDs.insert(node.id) }
    for predecessor in node.dependencies {
      successors[predecessor, default: []].insert(node.id)
    }
  }

  /// Replaces a pending payload without changing its identity, key or dependencies.
  public mutating func update(_ id: TaskNodeID, work: Work) throws {
    _ = try pendingNode(id)
    entries[id]?.work = work
  }

  private func pendingNode(_ id: TaskNodeID) throws -> Node {
    guard let node = entries[id] else { throw TaskGraphError.unknownNode(id) }
    guard node.status == .pending else { throw TaskGraphError.invalidStatus(id) }
    return node
  }

  private func editableNode(_ id: TaskNodeID) throws -> Node {
    guard let node = entries[id] else { throw TaskGraphError.unknownNode(id) }
    switch node.status {
    case .pending, .failed: return node
    case .running, .completed: throw TaskGraphError.invalidStatus(id)
    }
  }

  /// The nodes that depend on this node, directly or through other nodes.
  ///
  /// None of these nodes can be a prerequisite of `id`. An absent node has no descendants.
  public func descendants(of id: TaskNodeID) -> Set<TaskNodeID> {
    var result: Set<TaskNodeID> = []
    var stack = [id]
    while let current = stack.popLast() {
      for next in successors[current] ?? [] where result.insert(next).inserted {
        stack.append(next)
      }
    }
    return result
  }

  /// Replaces a pending node's prerequisites without changing its identity or dependents.
  ///
  /// The new prerequisites may include nodes added later. Pass an empty set to
  /// make the node ready. A rejected edit leaves the entire graph unchanged.
  ///
  /// - Throws: ``TaskGraphError/unknownNode(_:)`` if any ID is missing, or
  ///   ``TaskGraphError/cyclicDependency(_:)`` if the node would wait for itself.
  public mutating func setDependencies(
    _ dependencies: Set<TaskNodeID>, for id: TaskNodeID
  ) throws {
    let node = try pendingNode(id)
    guard dependencies != node.dependencies else { return }
    let added = dependencies.subtracting(node.dependencies)
    for predecessor in added where entries[predecessor] == nil {
      throw TaskGraphError.unknownNode(predecessor)
    }
    // Every path runs forward in order. Only a prerequisite at or after the
    // target can introduce a cycle or require a change to the order.
    if !added.isEmpty,
      let last = order.lastIndex(where: added.contains),
      let first = order[...last].firstIndex(of: id)
    {
      let affected = descendants(of: id).union([id])
      guard affected.isDisjoint(with: added) else {
        throw TaskGraphError.cyclicDependency(id)
      }
      // Shift the target and its descendants past the new prerequisites.
      // Keep both groups in their original relative order.
      let range = first...last
      let slice = order[range]
      let before = slice.filter { !affected.contains($0) }
      order.replaceSubrange(range, with: before + slice.filter(affected.contains))
    }
    for predecessor in node.dependencies.subtracting(dependencies) {
      successors[predecessor]?.remove(id)
    }
    for predecessor in added {
      successors[predecessor, default: []].insert(id)
    }
    let completed = completedCount(in: dependencies)
    entries[id]?.dependencies = dependencies
    entries[id]?.completedDependencyCount = completed
    if dependencies.count == completed {
      readyIDs.insert(id)
    } else {
      readyIDs.remove(id)
    }
  }

  /// Removes a ready, pending node by ID and returns the nodes that just became ready.
  ///
  /// This is a structural edit for a disposable copy of a plan. To enforce
  /// assignments and keep completion history, claim the task and finish its claim.
  ///
  /// - Throws: ``TaskGraphError/unresolvedDependencies(_:)`` if the node is still blocked.
  @discardableResult
  public mutating func finish(_ id: TaskNodeID) throws -> Set<TaskNodeID> {
    let node = try pendingNode(id)
    guard node.isReady else { throw TaskGraphError.unresolvedDependencies(id) }
    return remove(node)
  }

  /// Removes pending or failed work, passing its prerequisites on to its successors.
  ///
  /// Cancelling B in A → B → C leaves A → C. The returned IDs became ready
  /// because of this change. Release running work before removing it.
  @discardableResult
  public mutating func cancel(_ id: TaskNodeID) throws -> Set<TaskNodeID> {
    let node = try editableNode(id)
    return remove(node)
  }

  private mutating func remove(_ node: Node) -> Set<TaskNodeID> {
    entries.removeValue(forKey: node.id)
    readyIDs.remove(node.id)
    let next = successors.removeValue(forKey: node.id) ?? []
    for predecessor in node.dependencies {
      successors[predecessor]?.remove(node.id)
      successors[predecessor]?.formUnion(next)
    }
    var released: Set<TaskNodeID> = []
    for id in next {
      entries[id]?.dependencies.remove(node.id)
      for predecessor in node.dependencies {
        let inserted = entries[id]?.dependencies.insert(predecessor).inserted
        if inserted == true && entries[predecessor]?.status.isCompleted == true {
          entries[id]?.completedDependencyCount += 1
        }
      }
      if entries[id]?.isReady == true { released.insert(id) }
    }
    readyIDs.formUnion(released)
    if entries.count <= order.count / 2 {
      order.removeAll { entries[$0] == nil }
      removedIDs.removeAll()
    } else {
      removedIDs.insert(node.id)
    }
    return released
  }
}

// MARK: Claims and progress

extension TaskGraph {
  /// Reserves pending or failed work for a runner, or clears the reservation with nil.
  public mutating func assign(_ id: TaskNodeID, to assignee: RunnerID?) throws {
    _ = try editableNode(id)
    entries[id]?.assignee = assignee
  }

  /// Claims ready work for one attempt by the specified participant.
  ///
  /// A task with an explicit assignment can only be claimed by its assignee.
  /// The claim remains valid until finished, released, failed, or recovered.
  public mutating func claim(_ id: TaskNodeID, by runnerID: RunnerID) throws -> TaskClaim {
    let node = try pendingNode(id)
    guard node.isReady else { throw TaskGraphError.unresolvedDependencies(id) }
    if let assignee = node.assignee, assignee != runnerID {
      throw TaskGraphError.assignedToAnotherRunner(id)
    }
    let claim = TaskClaim(taskID: id, runnerID: runnerID)
    entries[id]?.status = .running(claim)
    readyIDs.remove(id)
    return claim
  }

  private func validate(_ claim: TaskClaim) throws {
    guard entries[claim.taskID]?.status == .running(claim) else {
      throw TaskGraphError.staleClaim(claim.taskID)
    }
  }

  /// Updates the current attempt's payload without satisfying any dependency.
  public mutating func save(_ claim: TaskClaim, work: Work) throws {
    try validate(claim)
    entries[claim.taskID]?.work = work
  }

  /// Completes one attempt and returns the IDs that just became ready.
  ///
  /// The graph retains the completed task, its last saved payload, and its edges.
  @discardableResult
  public mutating func finish(_ claim: TaskClaim) throws -> Set<TaskNodeID> {
    try validate(claim)
    entries[claim.taskID]?.status = .completed(by: claim.runnerID)
    var released: Set<TaskNodeID> = []
    for id in successors[claim.taskID] ?? [] {
      entries[id]?.completedDependencyCount += 1
      if entries[id]?.isReady == true { released.insert(id) }
    }
    readyIDs.formUnion(released)
    return released
  }

  /// Returns work to its prior assignment while keeping the last saved payload.
  public mutating func release(_ claim: TaskClaim) throws {
    try validate(claim)
    makePending(claim.taskID)
  }

  /// Records a failure. The task continues to block its dependents until resolved.
  public mutating func fail(_ claim: TaskClaim, message: String) throws {
    try validate(claim)
    entries[claim.taskID]?.status = .failed(message)
  }

  /// Makes a failed task available for another attempt.
  public mutating func retry(_ id: TaskNodeID) throws {
    guard let node = entries[id] else { throw TaskGraphError.unknownNode(id) }
    guard case .failed = node.status else { throw TaskGraphError.invalidStatus(id) }
    makePending(id)
  }

  // Only running and failed tasks reach this path. Their prerequisites were
  // satisfied before the original claim and cannot change during the attempt.
  private mutating func makePending(_ id: TaskNodeID) {
    entries[id]?.status = .pending
    readyIDs.insert(id)
  }

  /// Releases running attempts after restoring a snapshot whose workers have stopped.
  ///
  /// This invalidates all outstanding claims while preserving assignments, failures,
  /// completed tasks, and the last saved payload of every task.
  public mutating func recoverInterruptedTasks() {
    for id in order {
      if case .running = entries[id]?.status { makePending(id) }
    }
  }

  /// Starts a new run of the retained plan with the same IDs, assignments and payloads.
  ///
  /// All claims become invalid. Nodes previously removed by ID stay removed.
  public mutating func resetProgress() {
    readyIDs.removeAll()
    for id in order {
      entries[id]?.status = .pending
      entries[id]?.completedDependencyCount = 0
      if entries[id]?.isReady == true { readyIDs.insert(id) }
    }
  }
}

extension TaskGraph.Node: Sendable where Key: Sendable, Work: Sendable {}
extension TaskGraph: Sendable where Key: Sendable, Work: Sendable {}
extension TaskGraph.Node: Equatable where Key: Equatable, Work: Equatable {}

extension TaskGraph: Equatable where Key: Equatable, Work: Equatable {
  /// Compares the ordered nodes, including their identities, ignoring storage indexes.
  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.count == rhs.count && lhs.nodes == rhs.nodes
  }
}

// MARK: Snapshots

extension TaskGraph.Node: Codable where Key: Codable, Work: Codable {
  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(TaskNodeID.self, forKey: .id)
    key = try values.decode(Key.self, forKey: .key)
    work = try values.decode(Work.self, forKey: .work)
    dependencies = try values.decode(Set<TaskNodeID>.self, forKey: .dependencies)
    // Snapshots written before claims were introduced contain only the fields above.
    assignee = try values.decodeIfPresent(RunnerID.self, forKey: .assignee)
    status = try values.decodeIfPresent(TaskStatus.self, forKey: .status) ?? .pending
    completedDependencyCount = try values.decodeIfPresent(
      Int.self, forKey: .completedDependencyCount
    ) ?? 0

    switch status {
    case .running(let claim) where claim.taskID != id || (assignee != nil && claim.runnerID != assignee):
      throw DecodingError.dataCorruptedError(
        forKey: .status, in: values, debugDescription: "The claim must match its task and assignment."
      )
    case .completed(let runner) where assignee != nil && runner != assignee:
      throw DecodingError.dataCorruptedError(
        forKey: .status, in: values, debugDescription: "Only the assignee can complete reserved work."
      )
    default:
      break
    }
  }
}

extension TaskGraph: Codable where Key: Codable, Work: Codable {
  // Only the ordered nodes are persisted. Every index is derived from them.
  public func encode(to encoder: Encoder) throws {
    var container = encoder.unkeyedContainer()
    for id in order {
      if let node = entries[id] { try container.encode(node) }
    }
  }

  public init(from decoder: Decoder) throws {
    self.init()
    var container = try decoder.unkeyedContainer()
    while !container.isAtEnd {
      var node = try container.decode(Node.self)
      guard entries[node.id] == nil else {
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Duplicate task ID.")
      }
      guard node.dependencies.allSatisfy({ entries[$0] != nil }) else {
        throw DecodingError.dataCorruptedError(
          in: container, debugDescription: "Each dependency must refer to an earlier node."
        )
      }
      // Standalone node snapshots expose readiness. On graph restore, rebuild
      // this count from the predecessors instead of trusting a cached value.
      node.completedDependencyCount = completedCount(in: node.dependencies)
      if node.status != .pending && node.completedDependencyCount != node.dependencies.count {
        throw DecodingError.dataCorruptedError(
          in: container, debugDescription: "Only pending work may have unfinished prerequisites."
        )
      }
      append(node)
    }
  }
}

extension TaskGraph {
  /// Installs a reserved or restored node identity after its prerequisites.
  /// Board task handles reserve an ID before the asynchronous submission runs.
  package mutating func insert(
    id: TaskNodeID, key: Key, work: Work, dependencies: Set<TaskNodeID>,
    assignee: RunnerID?, status: TaskStatus = .pending
  ) throws {
    guard entries[id] == nil else { throw TaskGraphError.invalidStatus(id) }
    for dependency in dependencies where entries[dependency] == nil {
      throw TaskGraphError.unknownNode(dependency)
    }
    let completed = completedCount(in: dependencies)
    guard status == .pending || completed == dependencies.count else {
      throw TaskGraphError.unresolvedDependencies(id)
    }
    if case .running = status { throw TaskGraphError.invalidStatus(id) }
    if case .completed(let runner) = status, let assignee, assignee != runner {
      throw TaskGraphError.assignedToAnotherRunner(id)
    }
    append(Node(
      id: id, key: key, work: work, dependencies: dependencies,
      assignee: assignee, status: status, completedDependencyCount: completed
    ))
  }
}
