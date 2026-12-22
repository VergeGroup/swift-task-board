import Foundation
import TaskBoard
import TaskGraph

/// Owns the demo's workers until the editor takes back the final snapshot.
@MainActor @Observable
final class AgentSession {
  let original: Board
  let board: GraphBoard<Board.Part, String>
  private var workers: [RunnerID: Task<Void, Never>] = [:]

  init(_ original: Board) {
    self.original = original
    board = GraphBoard(graph: original.plan)
  }

  func isActive(_ id: RunnerID) -> Bool { workers[id] != nil }

  /// Simulates one operation per worker. All work acquisition and completion
  /// goes through the same board as a person's edits.
  func start(_ id: RunnerID) {
    guard workers[id] == nil else { return }
    workers[id] = Task { [board] in
      await TaskRunner(id: id, maxConcurrentTasks: 1).run(on: board) { _, _ in
        try await Task.sleep(for: .seconds(4))
      }
    }
  }

  func stop(_ id: RunnerID) async {
    guard let worker = workers[id] else { return }
    worker.cancel()
    await worker.value
    workers[id] = nil
  }

  /// Wait for cancellations to release claims before returning control to the editor.
  func end() async -> Board.Plan {
    for worker in workers.values { worker.cancel() }
    for worker in workers.values { await worker.value }
    workers.removeAll()
    return await board.snapshot()
  }

  /// Sends edits through the board so each operation checks the latest state.
  /// Returns the newly selected task, if the edit changes selection.
  func apply(_ edit: Board.Edit) async throws -> TaskNodeID? {
    switch edit {
    case .add(let title, let assignee):
      return try await board.insert(key: .task, work: title, assignee: assignee)
    case .rename(let id, let title):
      try await board.update(id, work: title)
    case .delete(let id):
      try await board.remove(id)
    case .setDependencies(let dependencies, let id):
      try await board.setDependencies(dependencies, for: id)
      return id
    case .assign(let id, let assignee):
      try await board.assign(id, to: assignee)
    case .finish(let id):
      let claim = try await board.claim(id, by: Board.human)
      try await board.finish(claim)
    case .retry(let id):
      try await board.retry(id)
    }
    return nil
  }
}
