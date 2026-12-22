import Foundation

/// The stable name of a participant in a graph, including a person or an automated worker.
public struct RunnerID: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByStringLiteral {
  public let rawValue: String

  public init(rawValue: String) {
    self.rawValue = rawValue
  }

  public init(stringLiteral value: String) {
    self.init(rawValue: value)
  }
}

/// Identifies one attempt to perform a task.
///
/// Each successful claim gets a fresh identity, even if the same runner retries the task.
/// Pass the claim back when saving work, finishing, failing, or releasing the task.
public struct TaskClaim: Hashable, Codable, Sendable {
  public let id: UUID
  public let taskID: TaskNodeID
  public let runnerID: RunnerID

  init(taskID: TaskNodeID, runnerID: RunnerID) {
    self.id = UUID()
    self.taskID = taskID
    self.runnerID = runnerID
  }
}

/// The progress of one task, independent of the lifecycle of any Swift task.
public enum TaskStatus: Equatable, Codable, Sendable {
  /// Waiting for prerequisites or for a participant to claim the task.
  case pending
  /// The named participant currently holds the claim.
  case running(TaskClaim)
  /// All work succeeded. Dependents can count this prerequisite as satisfied.
  case completed(by: RunnerID)
  /// An attempt failed. An explicit retry is required before another claim.
  case failed(String)

  /// Whether this task satisfies its dependents' prerequisite.
  public var isCompleted: Bool {
    if case .completed = self { return true }
    return false
  }
}
