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
  func activeKey(for id: TaskNodeID) -> String? {
    cancelling.contains(id) ? nil : graph[id]?.key
  }

  func active(_ query: TaskBoard.Query) -> Set<TaskNodeID> {
    graph.ids(matching: query).subtracting(cancelling)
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

  /// Release the claim and remove its node in the same unpublished edit.
  mutating func finish(_ claim: TaskClaim) throws {
    try graph.release(claim)
    try remove(claim.taskID)
  }

  /// Explicit plan edges require success. Discard only that branch, stopping
  /// at submission waits, which are satisfied by any terminal outcome.
  mutating func fail(_ claim: TaskClaim) throws {
    var blocked = graph.dependents(of: claim.taskID)
    try finish(claim)
    while let id = blocked.popFirst() {
      guard !waitsForTermination.contains(id) else { continue }
      blocked.formUnion(graph.dependents(of: id))
      // A discarded join must not pass unrelated prerequisites to its waiters.
      try graph.setDependencies([], for: id)
      try remove(id)
    }
  }
}
