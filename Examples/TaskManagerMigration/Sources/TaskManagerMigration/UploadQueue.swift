import ConcurrencyTaskManager
import TaskBoard
import TaskGraph

/// Routes independent uploads through one owner while a feature moves to a board.
///
/// The old manager belongs exclusively to this queue. The board stays private
/// until every previously accepted upload has returned, including cleanup.
actor UploadQueue {
  typealias Board = TaskBoard<String, String>

  /// Where the caller can observe the outcome of one submission.
  enum Receipt: Sendable {
    case legacy(Task<Void, Error>)
    case queued(TaskNodeID)
  }

  private let manager: TaskManager
  private let board = Board()
  private let upload: @Sendable (String) async throws -> Void
  private var handoff: Task<Board, Never>?

  /// Takes over a feature's manager, including work it already accepted.
  ///
  /// Route all subsequent submissions through this queue. The manager must
  /// have no other producers once the handoff starts.
  init(manager: TaskManager, upload: @escaping @Sendable (String) async throws -> Void) {
    self.manager = manager
    self.upload = upload
  }

  /// Registers each file with exactly one scheduler.
  func submit(_ file: String) async throws -> Receipt {
    if handoff != nil {
      return .queued(try await board.insert(key: "uploads", work: file))
    }
    // No suspension between choosing the manager and registering the upload.
    return .legacy(manager.task(key: "uploads", mode: .concurrent) { [upload] in
      try await upload(file)
    })
  }

  /// Redirects new requests and returns the same handoff to every caller.
  ///
  /// Await its value from outside any managed upload. Termination does not
  /// imply success. Callers keep their original handles to inspect errors.
  func moveToBoard() -> Task<Board, Never> {
    if let handoff { return handoff }
    // Close admission in this actor turn. New requests can queue immediately,
    // but the board is unavailable to workers until the old uploads return.
    let transition = Task { [manager, board] in
      await manager.waitForAll()
      return board
    }
    handoff = transition
    return transition
  }

  /// Runs the new worker until its owning Swift task is cancelled.
  ///
  /// Stopping the worker leaves the queue on the board. Call this method
  /// again after the previous run exits to resume pending uploads.
  func run() async {
    let ready = await moveToBoard().value
    guard !Task.isCancelled else { return }
    await TaskAgent(id: "uploader").run(on: ready) { [upload] node, _ in
      try await upload(node.work)
    }
  }
}
