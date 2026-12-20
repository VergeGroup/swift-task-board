import Foundation
import TaskGraph

/// A resumable value. Use a stable type ID across launches and type renames.
///
/// Keep configuration and checkpoints in the value. Each attempt starts at the
/// beginning of perform with the last explicitly saved value.
public protocol PersistentTask: Codable, Sendable {
  static var typeID: String { get }
  static var version: Int { get }
  /// Maximum simultaneous attempts of this type across keys on one board.
  static var maxConcurrentTasks: Int { get }
  mutating func perform(context: PersistentTaskContext<Self>) async throws
}

extension PersistentTask {
  public static var version: Int { 1 }
  public static var maxConcurrentTasks: Int { .max }
}

/// Work that lives for the lifetime of a board and can capture runtime dependencies.
public protocol TransientTask: Sendable {
  static var maxConcurrentTasks: Int { get }
  func perform(context: TransientTaskContext) async throws
}

extension TransientTask {
  public static var maxConcurrentTasks: Int { .max }
}

/// Identifies a transient attempt without exposing the board's mutable graph.
public struct TransientTaskContext: Sendable {
  public let claim: TaskClaim
  public var taskID: TaskNodeID { claim.taskID }
}

/// A checkpoint writer scoped to one attempt and the original task type.
public struct PersistentTaskContext<Work: PersistentTask>: Sendable {
  public let claim: TaskClaim
  public var taskID: TaskNodeID { claim.taskID }
  fileprivate let write: @Sendable (Work) async throws -> Void

  /// Waits for the configured storage to accept the checkpoint. Transient
  /// runs and boards without storage keep this update in memory.
  public func save(_ task: Work) async throws {
    try await write(task)
  }
}

/// The behavior and concurrency constraint shared by both kinds of work.
private struct Operation: Sendable {
  let type: ObjectIdentifier
  let limit: Int
  let run: @Sendable (TaskClaim, @escaping Checkpoint) async throws -> Void

  init<T: PersistentTask>(_ task: T, persistent: Bool) {
    type = ObjectIdentifier(T.self)
    limit = T.maxConcurrentTasks
    run = { claim, save in
      var current = task
      try await current.perform(context: .init(claim: claim) { updated in
        if persistent {
          try await save(.persistent(AnyPersistentTask(updated)))
        } else {
          try await save(.transient(AnyTransientTask(updated)))
        }
      })
    }
  }

  init<T: TransientTask>(_ task: T) {
    type = ObjectIdentifier(T.self)
    limit = T.maxConcurrentTasks
    run = { claim, _ in try await task.perform(context: .init(claim: claim)) }
  }
}

typealias Checkpoint = @Sendable (ExecutableTask) async throws -> Void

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

/// Erases an operation or opts a resumable task out of durable storage.
public struct AnyTransientTask: TransientTask {
  fileprivate let operation: Operation

  /// Wraps a closure as an in-memory operation.
  public init(_ perform: @escaping @Sendable (TransientTaskContext) async throws -> Void) {
    operation = Operation(ClosureTask(body: perform))
  }

  public init(_ perform: @escaping @Sendable () async throws -> Void) {
    self.init { _ in try await perform() }
  }

  public init<T: TransientTask>(_ task: T) {
    if let erased = task as? Self { self = erased } else { operation = Operation(task) }
  }

  /// The board keeps checkpoints from this task in memory for retries.
  public init<T: PersistentTask>(_ task: T) {
    operation = Operation(task, persistent: false)
  }

  public func perform(context: TransientTaskContext) async throws {
    try await operation.run(context.claim) { _ in }
  }

  private struct ClosureTask: TransientTask {
    let body: @Sendable (TransientTaskContext) async throws -> Void
    func perform(context: TransientTaskContext) async throws { try await body(context) }
  }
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

  var type: ObjectIdentifier { operation.type }
  var limit: Int { operation.limit }
  func run(_ claim: TaskClaim, save: @escaping Checkpoint) async throws {
    try await operation.run(claim, save)
  }
}
