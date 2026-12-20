import TaskGraph

/// A runner shares the graph's participant identity with reservations and claims.
public typealias RunnerID = AgentID

/// An immutable execution environment for a board's workers.
///
/// Provide one value per dependency type. The board selects the first eligible
/// runner with capacity and passes only the requested value to the attempt.
/// Every runner also accepts tasks whose dependencies are Void.
public struct TaskRunner: Sendable {
  public let id: RunnerID
  public let maxConcurrentTasks: Int
  public let dependencies: TaskRunnerDependencies

  /// Creates a runner with a positive limit on simultaneous attempts.
  public init(
    id: RunnerID, maxConcurrentTasks: Int = 1,
    @TaskRunnerDependencies.Builder dependencies: () -> TaskRunnerDependencies = { .empty }
  ) {
    precondition(maxConcurrentTasks > 0, "A runner needs at least one worker.")
    self.id = id
    self.maxConcurrentTasks = maxConcurrentTasks
    self.dependencies = dependencies()
  }
}

/// Whether a registered runner can accept new work.
public enum TaskRunnerStatus: Sendable, Equatable {
  /// Accepts compatible tasks while capacity is available.
  case active
  /// Finishes existing attempts without taking new ones.
  case draining
}

/// Values available to tasks on one runner, indexed by their exact Swift types.
///
/// These values live only in the current process. Tasks declare their required
/// type through BoardTask.Dependencies and receive it through their context.
public struct TaskRunnerDependencies: Sendable {
  private var values: [ObjectIdentifier: any Sendable]

  /// The environment for tasks with no runtime requirements.
  public static let empty = Self(values: [ObjectIdentifier(Void.self): ()])

  /// Returns whether this runner provides the given type.
  public func contains<D: Sendable>(_ type: D.Type) -> Bool {
    values[ObjectIdentifier(type)] != nil
  }

  /// Returns the value registered for this exact type, if present.
  public func resolve<D: Sendable>(_ type: D.Type) -> D? {
    guard let value = values[ObjectIdentifier(type)] else { return nil }
    return value as? D
  }

  /// Collects the dependency sets supplied when creating a runner.
  @resultBuilder public enum Builder {
    public static func buildExpression<D: Sendable>(_ value: D) -> TaskRunnerDependencies {
      .init(values: [ObjectIdentifier(D.self): value])
    }

    public static func buildBlock(_ parts: TaskRunnerDependencies...) -> TaskRunnerDependencies {
      var result = TaskRunnerDependencies.empty
      for part in parts {
        result.values.merge(part.values) { _, duplicate in
          preconditionFailure("Duplicate runner dependency type: \(type(of: duplicate))")
        }
      }
      return result
    }
  }
}

/// The previous name of TaskRunner for clients running a GraphBoard worker loop.
@available(*, deprecated, renamed: "TaskRunner")
public typealias TaskAgent = TaskRunner
