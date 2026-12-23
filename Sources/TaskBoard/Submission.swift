import TaskGraph

extension TaskBoard {
  /// A registration rule evaluated once against running and pending tasks.
  /// Keep this synchronous and free of side effects. Only the resulting edges
  /// and edits are retained in the graph.
  public struct Mode: Sendable {
    let submit: @Sendable (inout Submission) -> Void

    public init(_ submit: @escaping @Sendable (inout Submission) -> Void) {
      self.submit = submit
    }

    /// Admit independent work, subject to the task type's concurrency limit.
    public static var concurrent: Self { Self { $0.enqueue() } }

    /// Wait for every current operation with this key to terminate.
    public static var waitForExisting: Self {
      Self { context in
        context.waitFor(query: context.sameKey)
        context.enqueue()
      }
    }

    /// Wait for all current matches to terminate, including failed attempts.
    public static func waitForExisting(query: Query) -> Self {
      Self { context in
        context.waitFor(query: query)
        context.enqueue()
      }
    }

    /// Request cancellation of current operations with this key.
    public static var cancelExisting: Self {
      Self { context in
        context.cancel(query: context.sameKey)
        context.enqueue()
      }
    }

    /// Cancel current matches cooperatively. Cleanup may overlap the new operation.
    public static func cancelExisting(query: Query) -> Self {
      Self { context in
        context.cancel(query: query)
        context.enqueue()
      }
    }

    /// Throw CancellationError if this key already has active work.
    public static var discardIfBusy: Self {
      Self { context in
        if context.count(query: context.sameKey) == 0 { context.enqueue() }
      }
    }

    /// Reject the new submission with CancellationError when a match exists.
    public static func discardIfBusy(query: Query) -> Self {
      Self { context in
        if context.count(query: query) == 0 { context.enqueue() }
      }
    }
  }

  /// A snapshot available to custom submission modes. Explicitly enqueue to accept.
  public struct Submission {
    public let key: String
    public var sameKey: Query { .key(key) }
    let state: BoardState
    var dependencies: Set<TaskNodeID> = []
    var cancellations: Set<TaskNodeID> = []
    var accepted = false

    public func count(query: Query) -> Int {
      state.active(query).subtracting(cancellations).count
    }

    public mutating func waitFor(query: Query) {
      dependencies.formUnion(state.active(query).subtracting(cancellations))
    }

    public mutating func cancel(query: Query) {
      cancellations.formUnion(state.active(query))
      dependencies.subtract(cancellations)
    }

    public mutating func enqueue() { accepted = true }
    public mutating func discard() { accepted = false }
  }
}

extension BoardState {
  private static let unfinished = TaskBoard.Query.anyOf(.pending, .running)

  /// A committed task can finish before its handle receives the final reply.
  func activeKey(for id: TaskNodeID) -> String? {
    guard !cancelling.contains(id), let node = graph[id], Self.unfinished.matches(node) else {
      return nil
    }
    return node.key
  }

  func active(_ query: TaskBoard.Query) -> Set<TaskNodeID> {
    graph.ids(matching: .allOf(Self.unfinished, query)).subtracting(cancelling)
  }

  /// Retain running claims through cancellation cleanup. A replacement never
  /// inherits the cancelled worker's identity or concurrency slot.
  mutating func cancel(_ ids: Set<TaskNodeID>) throws {
    for id in ids {
      if case .running = graph[id]?.status {
        cancelling.insert(id)
      } else {
        try remove(id)
      }
    }
  }

  mutating func remove(_ id: TaskNodeID) throws {
    try graph.cancel(id)
    cancelling.remove(id)
    priorities.removeValue(forKey: id)
    waitsForTermination.remove(id)
  }

  /// Completed operations cannot be retried. Release their captures while
  /// retaining the node for history and dependency tracking.
  mutating func finish(_ claim: TaskClaim) throws {
    if retention == .unfinished {
      try graph.release(claim)
      try remove(claim.taskID)
      return
    }
    if case .transient = graph[claim.taskID]?.work {
      try graph.save(claim, work: .transient(AnyTransientTask { context in
        throw TaskGraphError.invalidStatus(context.taskID)
      }))
    }
    try graph.finish(claim)
  }

  /// A failed attempt satisfies a submission wait. Structural dependencies
  /// declared in a graph still require a successful completion.
  mutating func fail(_ claim: TaskClaim, message: String) throws {
    try graph.fail(claim, message: message)
    for id in graph.dependents(of: claim.taskID) where waitsForTermination.contains(id) {
      if let node = graph[id] {
        try graph.setDependencies(node.dependencies.subtracting([claim.taskID]), for: id)
      }
    }
    // Submission modes only create termination waits, so no successor still needs this result.
    if retention == .unfinished { try remove(claim.taskID) }
  }
}
