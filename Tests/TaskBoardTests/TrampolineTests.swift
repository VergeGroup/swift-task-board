import TaskBoard
import TaskGraph
import Testing

/// Checks ordering at the public submission boundary, including suspended saves.
@Suite(.timeLimit(.minutes(1)))
struct TrampolineTests {
  private enum Failure: Error { case disk }

  private struct Upload: PersistentTask {
    static let typeID = "upload"
    func perform(context: PersistentTaskContext<Self>) async throws {}
  }

  /// Stops a replacement exactly between computing the next snapshot and
  /// acknowledging it. No executor scheduling or wall-clock delays are assumed.
  private actor ReplacementStore {
    let saving = Gate()
    let release = Gate()
    private var rejectNextRemoval: Bool

    init(fail: Bool) { rejectNextRemoval = fail }

    nonisolated var storage: TaskBoardStorage {
      TaskBoardStorage(load: { nil }) { snapshot in
        if snapshot.tasks.isEmpty { try await self.removeLastRecord() }
      }
    }

    private func removeLastRecord() async throws {
      await saving.open()
      await release.wait()
      if rejectNextRemoval {
        rejectNextRemoval = false
        throw Failure.disk
      }
    }
  }

  @Test func persistentHandleReturnsBeforeTheOutcomeWriteFinishes() async throws {
    let store = ReplacementStore(fail: true)
    let board = try await TaskBoard.open(
      schema: TaskSchema { Upload.self }, storage: store.storage, schemaMismatchPolicy: .discard)
    let job = board.task(key: "upload", task: Upload())
    await store.saving.wait()
    try await job.value
    #expect(board.graph.isEmpty)
    await store.release.open()
    await board.waitForAll()
    #expect(board.storageError != nil)
    try await job.value
  }

  @Test func releasingTheBoardCancelsOtherWorkDuringAnOutcomeWrite() async throws {
    let store = ReplacementStore(fail: false)
    var board: TaskBoard? = try await TaskBoard.open(
      schema: TaskSchema { Upload.self }, storage: store.storage, schemaMismatchPolicy: .discard)
    weak var original: TaskBoard?
    original = board
    let started = Gate()
    let stopped = Gate()
    let running = try #require(board?.task(key: "running") {
      await started.open()
      do { try await Task.sleep(for: .seconds(60)) }
      catch is CancellationError { await stopped.open() }
    })
    await started.wait()
    let waiting = try #require(board?.task(key: "waiting", dependencies: String.self) { _ in 42 })
    board?.task(key: "file", task: Upload())
    await store.saving.wait()
    board = nil
    await stopped.wait()
    #expect(original == nil)
    await #expect(throws: CancellationError.self) { try await running.value }
    await #expect(throws: CancellationError.self) { try await waiting.value }
    await store.release.open()
  }

  @Test func modesUseTheNewGraphWhileRemovalIsStillSaving() async throws {
    let store = ReplacementStore(fail: true)
    let board = try await TaskBoard.open(
      schema: TaskSchema { Upload.self }, storage: store.storage,
      schemaMismatchPolicy: .discard, runners: [])
    let original = TaskNodeID()
    board.task(id: original, key: "file", task: Upload())
    let replacement = board.task(key: "file", mode: .cancelExisting) { 0 }
    await store.saving.wait()

    let duplicate = board.task(key: "file", mode: .discardIfBusy) { 1 }
    let successor = TaskNodeID()
    board.task(id: successor, key: "file", mode: .waitForExisting) {}
    await #expect(throws: CancellationError.self) { try await duplicate.value }
    for await graph in board.graphs() where graph[successor] != nil { break }
    #expect(board.graph[original] == nil)
    #expect(try board.snapshot().tasks.isEmpty)
    #expect(board.count() == 2)
    let first = try #require(board.graph.nodes.first)
    #expect(board.graph[successor]?.dependencies == [first.id])
    var updates = board.graphs().makeAsyncIterator()
    #expect(await updates.next()?.nodes.map(\.id) == [first.id, successor])

    // Neither the registration nor execution needs the suspended write.
    board.register(.init(id: "worker"))
    #expect(try await replacement.value == 0)
    await board.waitForAll()
    await store.release.open()
    try await board.flush()
    #expect(board.graph.isEmpty)
  }

  @Test func aFailedRemovalCannotUndoReplacement() async throws {
    let store = ReplacementStore(fail: true)
    let board = try await TaskBoard.open(
      schema: TaskSchema { Upload.self }, storage: store.storage,
      schemaMismatchPolicy: .discard, runners: [])
    board.task(key: "file", task: Upload())
    let original = board.task(key: "file") { 42 }
    let replacement = board.task(key: "file", mode: .cancelExisting) { 0 }
    #expect(original.isCancelled)
    await store.saving.wait()
    await #expect(throws: CancellationError.self) { try await original.value }
    await store.release.open()
    try await board.flush()
    board.register(.init(id: "worker"))
    #expect(try await replacement.value == 0)
  }

  @Test func submissionsAndCancellationStayInOrderDuringAWrite() async throws {
    let store = ReplacementStore(fail: false)
    let board = try await TaskBoard.open(
      schema: TaskSchema { Upload.self }, storage: store.storage,
      schemaMismatchPolicy: .discard, runners: [])
    let original = TaskNodeID()
    board.task(id: original, key: "file", task: Upload())
    let replacement = board.task(key: "file", mode: .cancelExisting) { "replacement" }
    await store.saving.wait()
    let first = board.task(key: "preview") { "first" }
    let cancel = board.cancel(query: .anyOf(.key("preview"), .key("file")))
    let last = board.task(key: "preview", mode: .discardIfBusy) { "last" }
    #expect(board.graph[original] == nil)

    await store.release.open()
    try await cancel.value
    await #expect(throws: CancellationError.self) { try await replacement.value }
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(first.isCancelled)
    #expect(replacement.isCancelled)
    board.register(.init(id: "local"))
    #expect(try await last.value == "last")
    #expect(board.graph.isEmpty)
    #expect(try board.snapshot().tasks.isEmpty)
  }

  @Test func failedCancellationWriteKeepsTheRemovalInMemory() async throws {
    let store = ReplacementStore(fail: true)
    let board = try await TaskBoard.open(
      schema: TaskSchema { Upload.self }, storage: store.storage,
      schemaMismatchPolicy: .discard, runners: [])
    let id = TaskNodeID()
    board.task(id: id, key: "file", task: Upload())
    let cancellation = board.cancel(key: "file")
    await store.saving.wait()
    #expect(board.graph[id] == nil)
    await store.release.open()

    await #expect(throws: Failure.disk) { try await cancellation.value }
    #expect(try board.snapshot().tasks.isEmpty)
    #expect(board.count(query: .key("file")) == 0)
    #expect(board.storageError != nil)
    board.register(.init(id: "local"))
    let transient = board.task(key: "local") { 1 }
    #expect(try await transient.value == 1)
    try await board.flush()
    #expect(board.storageError == nil)
  }

  @Test func aStorageCallbackCanReadAndEnqueueBehindItsOwnWrite() async throws {
    actor Callback {
      weak var board: TaskBoard?
      var queued: Task<Int, Error>?

      func attach(_ board: TaskBoard) { self.board = board }

      func save() {
        guard let board, queued == nil else { return }
        #expect(board.count(query: .key("file")) == 1)
        queued = board.task(key: "audit", mode: .waitForExisting(query: .key("file"))) { 42 }
      }
    }
    let callback = Callback()
    let board = try await TaskBoard.open(
      schema: TaskSchema { Upload.self },
      storage: TaskBoardStorage(load: { nil }, save: { _ in await callback.save() }),
      schemaMismatchPolicy: .discard, runners: [])
    await callback.attach(board)
    let file = TaskNodeID()
    board.task(id: file, key: "file", task: Upload())
    try await board.flush()
    let audit = try #require(await callback.queued)
    try await board.flush()
    #expect(board.graph.nodes.last?.dependencies == [file])
    board.register(.init(id: "worker"))
    #expect(try await audit.value == 42)
  }

  @Test func withdrawingAReplacementCannotUndoSynchronousCancellation() async throws {
    let store = ReplacementStore(fail: false)
    let board = try await TaskBoard.open(
      schema: TaskSchema { Upload.self }, storage: store.storage,
      schemaMismatchPolicy: .discard, runners: [])
    board.task(key: "file", task: Upload())
    let first = board.task(key: "file", mode: .cancelExisting) { 1 }
    await store.saving.wait()
    let cancelled = board.task(key: "file", mode: .cancelExisting) { 2 }
    cancelled.cancel()
    await store.release.open()

    await #expect(throws: CancellationError.self) { try await cancelled.value }
    board.register(.init(id: "worker"))
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(board.graph.isEmpty)
  }

  @Test func synchronousSubmissionsAreEvaluatedInOrder() async throws {
    let board = TaskBoard(runners: [])
    let jobs = (0..<100).map { value in
      board.task(key: "search", mode: .cancelExisting) { value }
    }
    try await board.flush()
    #expect(board.count() == 1)
    board.register(.init(id: "worker"))
    for job in jobs.dropLast() {
      await #expect(throws: CancellationError.self) { try await job.value }
    }
    #expect(try await jobs.last?.value == 99)
  }

  @Test func waitForAllIncludesQueuedSubmissionsAndFastWorkers() async throws {
    let board = TaskBoard(runners: [.init(id: "runner", maxConcurrentTasks: 8)])
    for wave in 1...8 {
      let jobs = (1...16).map { i in board.task(key: "\(wave)-\(i)") { i } }
      await board.waitForAll()
      #expect(board.graph.isEmpty)
      for (index, job) in jobs.enumerated() {
        #expect(try await job.value == index + 1)
      }
      #expect(board.count() == 0)
    }
  }

  @Test func concurrentProducersDoNotLoseCommandsWhenTheQueueBecomesIdle() async throws {
    let board = TaskBoard(runners: [.init(id: "runner", maxConcurrentTasks: 8)])
    let results = try await withThrowingTaskGroup(of: Int.self) { group in
      for i in 1...100 {
        group.addTask {
          let task = board.task(key: "\(i)") { i }
          return try await task.value
        }
      }
      var values: Set<Int> = []
      for try await value in group { values.insert(value) }
      return values
    }
    #expect(results == Set(1...100))
    #expect(board.graph.isEmpty)
  }

  @Test func predicatesCanReadAndEnqueueWithoutRecursingIntoTheCurrentCommit() async throws {
    let board = TaskBoard(runners: [])
    let mode = TaskBoard.Mode { submission in
      #expect(board.graph.isEmpty)
      board.task(key: "second", mode: .waitForExisting(query: .key("first"))) {}
      submission.enqueue()
    }
    let first = board.task(key: "first", mode: mode) {}
    for await update in board.graphs() where update.count == 2 { break }
    let nodes = board.graph.nodes
    #expect(nodes.map(\.key) == ["first", "second"])
    let id = try #require(nodes.first?.id)
    #expect(nodes.last?.dependencies == [id])
    board.register(.init(id: "runner"), matching: .matching { [weak board] node in
      board?.graph[node.id]?.isReady == true
    })
    try await first.value
    await board.waitForAll()
    #expect(board.graph.isEmpty)
  }
}
