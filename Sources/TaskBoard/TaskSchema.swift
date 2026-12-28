import Foundation
import TaskGraph

/// Serialized state of one task type. Its version is independent of the file format.
public struct EncodedTask: Codable, Sendable, Equatable {
  public let typeID: String
  public let version: Int
  public let payload: Data

  public init(typeID: String, version: Int, payload: Data) {
    self.typeID = typeID
    self.version = version
    self.payload = payload
  }
}

/// How to handle a task whose type, version or payload cannot be decoded.
public enum SchemaMismatchPolicy: Sendable {
  /// Skip the task and pass its prerequisites on to its successors.
  case discard
  /// Stop immediately when a task cannot be restored.
  case preconditionFailure
}

/// Diagnostic for one rejected record. The original payload stays out of logs.
public struct TaskRestorationFailure: Sendable {
  public let taskID: TaskNodeID
  public let typeID: String
  public let version: Int
  public let error: any Error
}

/// Errors raised by a schema or a board operation.
public enum TaskBoardError: Error, Equatable {
  case unregisteredType(String)
  case unsupportedVersion(String, Int)
  /// A queued, running or restored registration already owns this ID.
  case duplicateID(TaskNodeID)
  case invalidConcurrencyLimit
  case unsupportedSnapshotVersion(Int)
  /// A snapshot contains a malformed key for this node.
  case invalidSnapshotKey(TaskNodeID)
  case closed
}

/// The task types and migrations accepted by one board.
///
/// Compose feature schemas in the builder alongside individual task types.
/// A type ID must have one unambiguous decoder.
public struct TaskSchema: Sendable {
  private struct Entry: Sendable {
    let type: ObjectIdentifier
    let decode: @Sendable (EncodedTask) throws -> AnyPersistentTask
  }
  private var entries: [String: Entry] = [:]

  public static let empty = TaskSchema {}

  public init(@Builder _ content: () -> [TaskSchema]) {
    for part in content() {
      entries.merge(part.entries) { _, _ in
        preconditionFailure("Duplicate persistent task type ID")
      }
    }
  }

  /// Registers a custom decoder, for example to migrate older versions of T.
  public init<T: PersistentTask>(
    _ type: T.Type, decode: @escaping @Sendable (EncodedTask) throws -> T
  ) {
    entries[T.typeID] = Entry(type: ObjectIdentifier(type)) { encoded in
      try AnyPersistentTask(decode(encoded))
    }
  }

  /// Decodes one record using the registered type and its version policy.
  public func decode(_ encoded: EncodedTask) throws -> AnyPersistentTask {
    guard let entry = entries[encoded.typeID] else {
      throw TaskBoardError.unregisteredType(encoded.typeID)
    }
    return try entry.decode(encoded)
  }

  func validate(_ task: ExecutableTask) throws {
    guard task.limit > 0 else { throw TaskBoardError.invalidConcurrencyLimit }
    if case .persistent(let value) = task, entries[value.typeID]?.type != task.type {
      throw TaskBoardError.unregisteredType(value.typeID)
    }
  }

  /// Builds a schema from concrete task types and reusable feature schemas.
  @resultBuilder public enum Builder {
    public static func buildExpression<T: PersistentTask>(_ type: T.Type) -> TaskSchema {
      TaskSchema(type) { encoded in
        guard encoded.version == T.version else {
          throw TaskBoardError.unsupportedVersion(encoded.typeID, encoded.version)
        }
        return try JSONDecoder().decode(T.self, from: encoded.payload)
      }
    }

    public static func buildExpression(_ schema: TaskSchema) -> TaskSchema { schema }
    public static func buildBlock(_ schemas: TaskSchema...) -> [TaskSchema] { schemas }
  }
}
