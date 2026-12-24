import Foundation
import TaskGraph

/// The runtime requirements shared by persistent and transient tasks.
public protocol BoardTask: Sendable {
  /// The exact value a runner must provide. Omit it for independent work.
  associatedtype Dependencies: Sendable = Void

  /// Maximum simultaneous attempts of this type across keys and runners on one board.
  static var maxConcurrentTasks: Int { get }
}

extension BoardTask {
  public static var maxConcurrentTasks: Int { .max }
}

/// A resumable value. Use a stable type ID across launches and type renames.
///
/// Keep configuration and checkpoints in the value. Each attempt starts at the
/// beginning of perform with the last explicitly saved value and fresh dependencies.
public protocol PersistentTask: BoardTask, Codable {
  static var typeID: String { get }
  static var version: Int { get }
  mutating func perform(context: PersistentTaskContext<Self>) async throws
}

extension PersistentTask {
  public static var version: Int { 1 }
}

/// Work that lives for the lifetime of a board and can capture runtime dependencies.
public protocol TransientTask: BoardTask {
  func perform(context: TransientTaskContext<Self>) async throws
}

/// The typed context of one transient attempt.
public typealias TransientTaskContext<Work: TransientTask> = TaskExecutionContext<Work.Dependencies>

/// A claim and the one dependency set selected for this execution.
public struct TaskExecutionContext<Dependencies: Sendable>: Sendable {
  public let claim: TaskClaim
  public let dependencies: Dependencies
  public var taskID: TaskNodeID { claim.taskID }
  public var runnerID: RunnerID { claim.runnerID }
}

/// A checkpoint writer scoped to one attempt and the original task type.
public struct PersistentTaskContext<Work: PersistentTask>: Sendable {
  public let claim: TaskClaim
  public let dependencies: Work.Dependencies
  public var taskID: TaskNodeID { claim.taskID }
  public var runnerID: RunnerID { claim.runnerID }
  fileprivate let write: @Sendable (Work) async throws -> Void

  /// Waits for the configured storage to accept the checkpoint. Transient
  /// runs and boards without storage keep this update in memory.
  public func save(_ task: Work) async throws {
    try await write(task)
  }
}

typealias Checkpoint = @Sendable (ExecutableTask) async throws -> Void

/// A runner produces a value only for the current submission. The graph never
/// retains the result or a reference to the task waiting for it.
typealias Attempt = @Sendable (TaskClaim, @escaping Checkpoint) async throws -> any Sendable

/// Retains the concrete task's requirements through erasure. Bind on each
/// attempt so neither the graph nor a checkpoint retains runner dependencies.
private struct Operation: Sendable {
  let type: ObjectIdentifier
  let limit: Int
  let bind: @Sendable (TaskRunnerDependencies) -> Attempt?

  init<T: BoardTask>(
    _ type: T.Type,
    perform: @escaping @Sendable (TaskExecutionContext<T.Dependencies>, @escaping Checkpoint) async throws -> any Sendable
  ) {
    self.type = ObjectIdentifier(type)
    limit = T.maxConcurrentTasks
    bind = { @Sendable environment -> Attempt? in
      guard let dependencies = environment.resolve(T.Dependencies.self) else { return nil }
      return { @Sendable claim, save in
        try await perform(.init(claim: claim, dependencies: dependencies), save)
      }
    }
  }

  init<T: PersistentTask>(_ task: T, persistent: Bool) {
    self.init(T.self) { context, save in
      var current = task
      try await current.perform(context: .init(
        claim: context.claim, dependencies: context.dependencies
      ) { updated in
        if persistent {
          try await save(.persistent(AnyPersistentTask(updated)))
        } else {
          try await save(.transient(AnyTransientTask(updated)))
        }
      })
      return ()
    }
  }

  init<T: TransientTask>(_ task: T) {
    self.init(T.self) { context, _ in try await task.perform(context: context) }
  }
}

/// Retains a concrete task's checkpoint type after heterogeneous registration.
public struct AnyPersistentTask: Sendable {
  public let value: any PersistentTask
  fileprivate let operation: Operation
  public let typeID: String
  private let encodeValue: @Sendable () throws -> EncodedTask

  public init<T: PersistentTask>(_ task: T) {
    value = task
    operation = Operation(task, persistent: true)
    typeID = T.typeID
    encodeValue = {
      try EncodedTask(typeID: T.typeID, version: T.version, payload: JSONEncoder().encode(task))
    }
  }

  public func encode() throws -> EncodedTask { try encodeValue() }
}

/// Erases a task while preserving its runner requirements and concurrency limit.
///
/// An erased value can represent different dependency types. Pass it directly
/// to the board, which resolves those requirements for each attempt.
public struct AnyTransientTask: Sendable {
  fileprivate let operation: Operation

  /// Wraps a closure as an in-memory operation.
  public init(_ perform: @escaping @Sendable (TaskExecutionContext<Void>) async throws -> Void) {
    self.init(returning: Void.self, perform)
  }

  init<Value: Sendable>(
    returning: Value.Type,
    _ perform: @escaping @Sendable (TaskExecutionContext<Void>) async throws -> Value
  ) {
    operation = Operation(ClosureTask<Void>.self) { context, _ in try await perform(context) }
  }

  public init(_ perform: @escaping @Sendable () async throws -> Void) {
    self.init { _ in try await perform() }
  }

  /// Waits for a runner providing the requested value before invoking the closure.
  public init<D: Sendable>(
    dependencies: D.Type, _ perform: @escaping @Sendable (D) async throws -> Void
  ) {
    self.init(returning: Void.self, dependencies: dependencies, perform)
  }

  init<D: Sendable, Value: Sendable>(
    returning: Value.Type, dependencies: D.Type, _ perform: @escaping @Sendable (D) async throws -> Value
  ) {
    operation = Operation(ClosureTask<D>.self) { context, _ in
      try await perform(context.dependencies)
    }
  }

  public init<T: TransientTask>(_ task: T) {
    operation = Operation(task)
  }

  /// The board keeps checkpoints from this task in memory for retries.
  public init<T: PersistentTask>(_ task: T) {
    operation = Operation(task, persistent: false)
  }

  /// Supplies the dependency identity for a closure that has no concrete work type.
  private struct ClosureTask<Dependencies: Sendable>: BoardTask {}
}

/// An executable value in a board graph. Only persistent values enter storage.
public enum ExecutableTask: Sendable {
  case persistent(AnyPersistentTask)
  case transient(AnyTransientTask)

  private var operation: Operation {
    switch self {
    case .persistent(let task): task.operation
    case .transient(let task): task.operation
    }
  }

  var isPersistent: Bool {
    if case .persistent = self { return true }
    return false
  }

  var type: ObjectIdentifier { operation.type }
  var limit: Int { operation.limit }
  func bind(to dependencies: TaskRunnerDependencies) -> Attempt? {
    operation.bind(dependencies)
  }
}
