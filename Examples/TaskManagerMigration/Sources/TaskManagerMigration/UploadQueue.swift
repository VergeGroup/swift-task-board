import ConcurrencyTaskManager
import TaskBoard

/// Routes independent uploads through one owner while a feature moves to a board.
///
/// The old manager belongs exclusively to this queue. The board stays private
/// until every previously accepted upload has returned, including cleanup.
actor UploadQueue {
  /// The live uploader becomes available to queued work after handoff.
  private struct Uploader: Sendable {
    let upload: @Sendable (String) async throws -> Void
  }

  private let manager: TaskManager
  private let board = TaskBoard(runners: [])
  private let upload: @Sendable (String) async throws -> Void
  private var handoff: Task<TaskBoard, Never>?

  /// Takes over a feature's manager, including work it already accepted.
  ///
  /// Route all subsequent submissions through this queue. The manager must
  /// have no other producers once the handoff starts.
  init(manager: TaskManager, upload: @escaping @Sendable (String) async throws -> Void) {
    self.manager = manager
    self.upload = upload
  }

  /// Both schedulers accept the upload in this actor turn and return the same
  /// kind of handle. A caller can await or cancel it across the handoff.
  func submit(_ file: String) -> Task<Void, Error> {
    if handoff != nil {
      return board.task(key: "uploads", dependencies: Uploader.self) { uploader in
        try await uploader.upload(file)
      }
    }
    return manager.task(key: "uploads", mode: .concurrent) { [upload] in
      try await upload(file)
    }
  }

  /// Redirects new requests and returns the same handoff to every caller.
  ///
  /// Await its value from outside any managed upload. Termination does not
  /// imply success. Callers keep their original handles to inspect errors.
  func moveToBoard() -> Task<TaskBoard, Never> {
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

  /// Waits for the old queue to drain. The board owns the new worker.
  func start() async {
    let ready = await moveToBoard().value
    guard !Task.isCancelled else { return }
    ready.register(TaskRunner(id: "uploader") { Uploader(upload: upload) })
  }
}
