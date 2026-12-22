import ConcurrencyTaskManager
import TaskBoard
import TaskGraph
@testable import TaskManagerMigration
import Testing

/// Exercises the released manager and the local board in the same client.
@Suite(.timeLimit(.minutes(1)))
struct MigrationTests {
  /// A one-shot gate that can hold an operation in cleanup after cancellation.
  private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
      guard !isOpen else { return }
      await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
      isOpen = true
      for waiter in waiters { waiter.resume() }
      waiters.removeAll()
    }
  }

  /// Records the effects of both schedulers independently of their bookkeeping.
  private actor Log {
    private(set) var files: [String] = []
    func record(_ file: String) { files.append(file) }
  }

  @Test func cancellingOrReplacingLegacyWorkLeavesBoardClaimsAlone() async throws {
    let manager = TaskManager()
    let board = GraphBoard<String, Int>()
    let id = try await board.insert(key: "refresh", work: 1)
    let claim = try await board.claim(id, by: "agent")

    let started = Gate()
    let cleanup = Gate()
    let first = manager.task(key: "refresh", mode: .concurrent) {
      await started.open()
      await cleanup.wait()
    }
    await started.wait()
    let duplicate = manager.task(key: "refresh", mode: .discardIfBusy) {
      Issue.record("The duplicate operation ran")
    }
    await #expect(throws: CancellationError.self) { try await duplicate.value }
    #expect(manager.count(query: .key("refresh")) == 1)
    let replacement = manager.task(key: "refresh", mode: .cancelExisting) { 42 }
    #expect(try await replacement.value == 42)
    // The cancelled operation is still cleaning up even though its key is free.
    #expect(manager.count(query: .key("refresh")) == 0)
    manager.cancelAll()
    await cleanup.open()
    await manager.waitForAll()
    await #expect(throws: CancellationError.self) { try await first.value }

    #expect(await board.snapshot()[id]?.status == .running(claim))
    try await board.finish(claim)
  }

  @Test func failureHasDifferentConsequencesForWaitsAndDependencies() async throws {
    struct Offline: Error {}
    let manager = TaskManager()
    let gate = Gate()
    let failed = manager.task(key: "save", mode: .concurrent) { () -> Void in
      await gate.wait()
      throw Offline()
    }
    let next = manager.task(key: "save", mode: .waitForExisting) { 2 }
    #expect(manager.count(query: .key("save")) == 2)
    await gate.open()
    await #expect(throws: Offline.self) { try await failed.value }
    #expect(try await next.value == 2)

    let board = GraphBoard<String, Int>()
    let save = try await board.insert(key: "save", work: 1)
    let publish = try await board.insert(key: "publish", work: 2, dependsOn: [save])
    let first = try await board.claim(save, by: "writer")
    try await board.fail(first, message: "offline")
    #expect(await board.snapshot().readyIDs.isEmpty)
    try await board.retry(save)
    let retry = try await board.claim(save, by: "writer")
    try await board.finish(retry)
    #expect(await board.snapshot().readyIDs == [publish])
  }

  @Test func handoffIncludesWorkQueuedBeforeAdoptingTheBoard() async throws {
    let manager = TaskManager()
    let gate = Gate()
    let log = Log()
    let first = manager.task(key: "uploads", mode: .concurrent) {
      await gate.wait()
      await log.record("first")
    }
    let second = manager.task(key: "uploads", mode: .waitForExisting) {
      await log.record("second")
      return 42
    }

    let queue = UploadQueue(manager: manager) { file in await log.record(file) }
    let handoff = await queue.moveToBoard()
    let third = await queue.submit("third")
    await gate.open()
    let board = await handoff.value
    #expect(await log.files == ["first", "second"])
    try await board.flush()
    #expect(board.graph.count(matching: .pending) == 1)
    try await first.value
    #expect(try await second.value == 42)
    await queue.start()
    try await third.value
    #expect(await log.files == ["first", "second", "third"])
    try await board.shutdown()
  }

  @Test(arguments: [false, true])
  func arrivalsDuringCleanupSurviveTheSwitch(stopWorker: Bool) async throws {
    let started = Gate()
    let cleaning = Gate()
    let cleanup = Gate()
    let log = Log()
    let queue = UploadQueue(manager: TaskManager()) { file in
      if file == "old" {
        await started.open()
        try? await Task.sleep(for: .seconds(10))
        #expect(Task.isCancelled)
        await cleaning.open()
        await cleanup.wait()
        await log.record("cleanup")
        throw CancellationError()
      }
      await log.record(file)
    }
    let old = await queue.submit("old")
    await started.wait()
    old.cancel()
    await cleaning.wait()

    let handoff = await queue.moveToBoard()
    let registration = Task { await queue.start() }
    #expect(await queue.moveToBoard() == handoff)
    let next = await queue.submit("new")
    #expect(await log.files.isEmpty)
    if stopWorker { registration.cancel() }
    await cleanup.open()
    await #expect(throws: CancellationError.self) { try await old.value }
    let board = await handoff.value
    await registration.value
    if stopWorker {
      try await board.flush()
      #expect(board.graph.count(matching: .pending) == 1)
      await queue.start()
    }
    try await next.value
    #expect(board.graph.count(matching: .completed) == 1)
    #expect(await log.files == ["cleanup", "new"])
    #expect(board.graph.count == 1)
    try await board.shutdown()
  }

  @Test func submissionsRacingTheSwitchAreNeitherLostNorReplayed() async throws {
    let log = Log()
    let queue = UploadQueue(manager: TaskManager()) { file in await log.record(file) }
    let files = (0..<128).map { "file-\($0)" }
    let handles = await withTaskGroup(of: Task<Void, Error>.self) { group in
      for (index, file) in files.enumerated() {
        group.addTask {
          if index == files.count / 2 { _ = await queue.moveToBoard() }
          return await queue.submit(file)
        }
      }
      var handles: [Task<Void, Error>] = []
      for await handle in group { handles.append(handle) }
      return handles
    }
    let board = await queue.moveToBoard().value
    try await board.flush()
    let legacyCount = await log.files.count
    #expect(board.graph.count(matching: .pending) == files.count - legacyCount)
    await queue.start()
    for handle in handles { try await handle.value }
    try await board.shutdown()
    #expect(await log.files.sorted() == files.sorted())
  }

  @Test func theSameHandleAPIExposesCancellationAndOriginalErrorsAcrossHandoff() async throws {
    enum Failure: Error { case offline }
    let queue = UploadQueue(manager: TaskManager()) { file in
      if file == "skipped" { Issue.record("Cancelled upload ran") }
      throw Failure.offline
    }
    let before = await queue.submit("old")
    let handoff = await queue.moveToBoard()
    let skipped = await queue.submit("skipped")
    skipped.cancel()
    let after = await queue.submit("new")
    await queue.start()
    await #expect(throws: Failure.offline) { try await before.value }
    await #expect(throws: CancellationError.self) { try await skipped.value }
    await #expect(throws: Failure.offline) { try await after.value }
    let board = await handoff.value
    #expect(board.graph.count(matching: .failed) == 1)
    try await board.shutdown()
  }
}
