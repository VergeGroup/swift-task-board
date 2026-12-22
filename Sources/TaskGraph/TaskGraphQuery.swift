extension TaskGraph {
  /// A reusable selection of nodes for inspection, dependencies and worker filters.
  ///
  /// A dependency edit stores the IDs selected at the time of the edit. A worker
  /// instead evaluates the query as each candidate becomes available.
  public struct Query: Sendable {
    /// Tests one node independently of its position in the graph.
    public let matches: @Sendable (Node) -> Bool

    /// Selects nodes using a fast, synchronous predicate of the supplied node.
    public static func matching(_ predicate: @escaping @Sendable (Node) -> Bool) -> Self {
      Self(matches: predicate)
    }

    /// Selects every node, including retained completions.
    public static var all: Self { .matching { _ in true } }

    /// Selects every occurrence of a key.
    public static func key(_ key: Key) -> Self where Key: Equatable & Sendable {
      .matching { $0.key == key }
    }

    /// Matches the reservation, independent of the current claim. Pass nil for unreserved work.
    public static func assigned(to runner: RunnerID?) -> Self {
      .matching { $0.assignee == runner }
    }

    /// Includes pending work that is still waiting for prerequisites.
    public static var pending: Self { .matching { $0.status == .pending } }

    /// Selects pending work with satisfied prerequisites, including reserved work.
    public static var ready: Self { .matching { $0.isReady } }

    /// Selects work with an active claim.
    public static var running: Self {
      .matching { if case .running = $0.status { true } else { false } }
    }

    /// Selects successful work retained in the graph.
    public static var completed: Self { .matching { $0.status.isCompleted } }

    /// Selects failed work awaiting an explicit retry.
    public static var failed: Self {
      .matching { if case .failed = $0.status { true } else { false } }
    }

    /// Matches at least one of the queries. An empty list matches nothing.
    public static func anyOf(_ queries: Self...) -> Self {
      .matching { node in queries.contains { $0.matches(node) } }
    }

    /// Matches every query. An empty list matches everything.
    public static func allOf(_ queries: Self...) -> Self {
      .matching { node in queries.allSatisfy { $0.matches(node) } }
    }
  }

  /// Adds work depending on all current matches. No matches means no prerequisites.
  @discardableResult
  public mutating func insert(
    key: Key, work: Work, dependsOn query: Query, assignee: RunnerID? = nil
  ) throws -> TaskNodeID {
    try insert(key: key, work: work, dependsOn: ids(matching: query), assignee: assignee)
  }

  /// Replaces prerequisites with current matches other than the target itself.
  ///
  /// A matching descendant would create a cycle and rejects the whole edit.
  public mutating func setDependencies(_ query: Query, for id: TaskNodeID) throws {
    var dependencies = ids(matching: query)
    dependencies.remove(id)
    try setDependencies(dependencies, for: id)
  }
}
