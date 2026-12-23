import Foundation
import TaskGraph

/// A versioned, portable representation of the durable part of a board.
///
/// Records contain only unfinished work, in topological order. A running
/// attempt is stored as pending so restoration never reuses a previous claim.
public struct TaskBoardSnapshot: Codable, Sendable, Equatable {
  public let version: Int
  public let tasks: [Record]

  /// One saved checkpoint and the prerequisites that still describe its plan.
  public struct Record: Codable, Sendable, Identifiable, Equatable {
    public let id: TaskNodeID
    public let key: String
    public let task: EncodedTask
    public let dependencies: Set<TaskNodeID>
    public let waitsForTermination: Bool
    public let assignee: RunnerID?
    public let status: TaskStatus
    public let priority: UInt8
  }
}

/// Loads and atomically replaces a board's durable state.
///
/// Return nil only for absent data. Throw if the data cannot be read or written.
/// A board serializes writes. Give each board its own destination and avoid
/// awaiting mutations of that board inside these closures.
public struct TaskBoardStorage: Sendable {
  public let load: @Sendable () async throws -> TaskBoardSnapshot?
  public let save: @Sendable (TaskBoardSnapshot) async throws -> Void

  public init(
    load: @escaping @Sendable () async throws -> TaskBoardSnapshot?,
    save: @escaping @Sendable (TaskBoardSnapshot) async throws -> Void
  ) {
    self.load = load
    self.save = save
  }

  /// Reads and atomically writes JSON in an existing directory.
  public static func file(at url: URL) -> Self {
    Self {
      do {
        return try JSONDecoder().decode(TaskBoardSnapshot.self, from: Data(contentsOf: url))
      } catch CocoaError.fileReadNoSuchFile {
        return nil
      }
    } save: { snapshot in
      try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }
  }

  /// Shares a snapshot across boards opened successively with this storage.
  public static func inMemory() -> Self {
    actor Memory {
      var value: TaskBoardSnapshot?
      func write(_ snapshot: TaskBoardSnapshot) { value = snapshot }
    }
    let memory = Memory()
    return Self(load: { await memory.value }, save: { await memory.write($0) })
  }
}

/// Carries incoming edges through omitted vertices in a single topological pass.
private struct Projection {
  private var skipped: [TaskNodeID: Set<TaskNodeID>] = [:]
  private var failed: Set<TaskNodeID> = []

  /// Older snapshots and standalone plans can contain history. A completed
  /// edge is satisfied. A failed edge rules out successors that require success.
  mutating func unfinished(
    _ id: TaskNodeID, status: TaskStatus, dependencies: Set<TaskNodeID>, waitsForTermination: Bool
  ) -> Set<TaskNodeID>? {
    switch status {
    case .completed:
      break
    case .failed:
      failed.insert(id)
    case .pending, .running:
      if waitsForTermination || failed.isDisjoint(with: dependencies) {
        return resolve(dependencies)
      }
      failed.insert(id)
    }
    omit(id, inheriting: [])
    return nil
  }

  func resolve(_ dependencies: Set<TaskNodeID>) -> Set<TaskNodeID> {
    var result: Set<TaskNodeID> = []
    for id in dependencies {
      if let inherited = skipped[id] { result.formUnion(inherited) }
      else { result.insert(id) }
    }
    return result
  }

  mutating func omit(_ id: TaskNodeID, inheriting dependencies: Set<TaskNodeID>) {
    skipped[id] = dependencies
  }
}

/// Board-owned metadata that accompanies an execution graph through a commit.
struct BoardState: Sendable {
  var graph = TaskBoard.Graph()
  var priorities: [TaskNodeID: TaskPriority] = [:]
  var waitsForTermination: Set<TaskNodeID> = []
  var cancelling: Set<TaskNodeID> = []

  func snapshot() throws -> TaskBoardSnapshot {
    var projection = Projection()
    var tasks: [TaskBoardSnapshot.Record] = []
    for node in graph.nodes {
      let dependencies = projection.resolve(node.dependencies)
      guard case .persistent(let task) = node.work, !cancelling.contains(node.id) else {
        projection.omit(node.id, inheriting: dependencies)
        continue
      }
      tasks.append(.init(
        id: node.id, key: node.key, task: try task.encode(), dependencies: dependencies,
        waitsForTermination: waitsForTermination.contains(node.id),
        assignee: node.assignee, status: .pending,
        priority: priorities[node.id, default: .medium].rawValue
      ))
    }
    return TaskBoardSnapshot(version: 1, tasks: tasks)
  }

  init() {}

  /// Import only the remaining plan and invalidate claims from its previous owner.
  init(graph plan: TaskBoard.Graph, schema: TaskSchema) throws {
    var projection = Projection()
    for node in plan.nodes {
      guard let dependencies = projection.unfinished(
        node.id, status: node.status, dependencies: node.dependencies, waitsForTermination: false
      ) else { continue }
      try schema.validate(node.work)
      try graph.insert(
        id: node.id, key: node.key, work: node.work, dependencies: dependencies,
        assignee: node.assignee)
    }
  }

  init(
    restoring snapshot: TaskBoardSnapshot, schema: TaskSchema, policy: SchemaMismatchPolicy,
    onFailure: (@Sendable (TaskRestorationFailure) -> Void)?
  ) throws {
    guard snapshot.version == 1 else {
      throw TaskBoardError.unsupportedSnapshotVersion(snapshot.version)
    }
    // Validate structure before applying a policy that may discard unknown types.
    var checked = TaskGraph<String, EncodedTask>()
    for item in snapshot.tasks {
      try checked.insert(
        id: item.id, key: item.key, work: item.task, dependencies: item.dependencies,
        assignee: item.assignee, status: item.status)
    }
    var projection = Projection()
    for item in snapshot.tasks {
      guard let dependencies = projection.unfinished(
        item.id, status: item.status, dependencies: item.dependencies,
        waitsForTermination: item.waitsForTermination
      ) else { continue }
      let task: ExecutableTask
      do {
        task = .persistent(try schema.decode(item.task))
        try schema.validate(task)
      } catch {
        onFailure?(.init(
          taskID: item.id, typeID: item.task.typeID, version: item.task.version, error: error))
        switch policy {
        case .discard:
          projection.omit(item.id, inheriting: dependencies)
          continue
        case .preconditionFailure:
          preconditionFailure("Cannot restore task \(item.id) of type \(item.task.typeID): \(error)")
        }
      }
      try graph.insert(
        id: item.id, key: item.key, work: task, dependencies: dependencies,
        assignee: item.assignee)
      priorities[item.id] = TaskPriority(rawValue: item.priority)
      if item.waitsForTermination { waitsForTermination.insert(item.id) }
    }
  }
}
