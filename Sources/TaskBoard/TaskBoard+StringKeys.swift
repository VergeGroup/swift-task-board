import TaskGraph

/// String arguments identify a single root component, even when they contain slashes.
extension TaskBoard {
  @discardableResult
  public func task<T: PersistentTask>(
    id: TaskNodeID = TaskNodeID(), key: String, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil, task: T
  ) -> Task<Void, Error> {
    self.task(id: id, key: TaskKey(key), mode: mode, priority: priority, assignee: assignee, task: task)
  }

  @discardableResult
  public func task<T: TransientTask>(
    id: TaskNodeID = TaskNodeID(), key: String, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil, task: T
  ) -> Task<Void, Error> {
    self.task(id: id, key: TaskKey(key), mode: mode, priority: priority, assignee: assignee, task: task)
  }

  @discardableResult
  public func task(
    id: TaskNodeID = TaskNodeID(), key: String, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil, task: AnyTransientTask
  ) -> Task<Void, Error> {
    self.task(id: id, key: TaskKey(key), mode: mode, priority: priority, assignee: assignee, task: task)
  }

  @discardableResult
  public func task<Value: Sendable>(
    id: TaskNodeID = TaskNodeID(), key: String, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil,
    @_inheritActorContext _ operation: @escaping @Sendable @isolated(any) (TaskExecutionContext<Void>) async throws -> Value
  ) -> Task<Value, Error> {
    self.task(id: id, key: TaskKey(key), mode: mode, priority: priority, assignee: assignee, operation)
  }

  @discardableResult
  public func task<Value: Sendable>(
    id: TaskNodeID = TaskNodeID(), key: String, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil,
    @_inheritActorContext _ operation: @escaping @Sendable @isolated(any) () async throws -> Value
  ) -> Task<Value, Error> {
    self.task(id: id, key: TaskKey(key), mode: mode, priority: priority, assignee: assignee, operation)
  }

  @discardableResult
  public func task<D: Sendable, Value: Sendable>(
    id: TaskNodeID = TaskNodeID(), key: String, mode: Mode = .concurrent,
    priority: TaskPriority = .medium, assignee: RunnerID? = nil, dependencies: D.Type,
    @_inheritActorContext _ operation: @escaping @Sendable @isolated(any) (D) async throws -> Value
  ) -> Task<Value, Error> {
    self.task(id: id, key: TaskKey(key), mode: mode, priority: priority, assignee: assignee, dependencies: dependencies, operation)
  }

  public func isRunning(key: String) -> Bool {
    isRunning(key: TaskKey(key))
  }

  @discardableResult
  public func cancel(key: String) -> Task<Void, Error> {
    cancel(key: TaskKey(key))
  }
}

extension TaskGraph.Query where Key == TaskKey {
  /// Matches a literal root key, including any slashes in the string.
  public static func key(_ key: String) -> Self { .key(TaskKey(key)) }
}

extension TaskGraph where Key == TaskKey {
  /// Inserts a root key from a string variable into a typed plan.
  @discardableResult
  public mutating func insert(
    key: String, work: Work, dependsOn dependencies: Set<TaskNodeID>, assignee: RunnerID? = nil
  ) throws -> TaskNodeID {
    try insert(key: TaskKey(key), work: work, dependsOn: dependencies, assignee: assignee)
  }

  @discardableResult
  public mutating func insert(
    key: String, work: Work, dependsOn query: Query, assignee: RunnerID? = nil
  ) throws -> TaskNodeID {
    try insert(key: TaskKey(key), work: work, dependsOn: query, assignee: assignee)
  }
}

extension Step where Key == TaskKey {
  /// Creates a plan step whose key is a single root component.
  public init(key: some StringProtocol, work: Work, assignee: RunnerID? = nil) {
    self.init(key: TaskKey(String(key)), work: work, assignee: assignee)
  }
}
