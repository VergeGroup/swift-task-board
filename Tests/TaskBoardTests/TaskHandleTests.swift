import TaskBoard
import TaskGraph
import Testing

/// Exercises the caller-facing Swift task through the public API only.
@Suite(.timeLimit(.minutes(1)))
struct TaskHandleTests {
  private enum Failure: Error { case offline }

  /// Fails on demand so the caller can distinguish execution from admission.
  private struct Upload: PersistentTask {
    static let typeID = "upload"
    var fail = false

    func perform(context: PersistentTaskContext<Self>) async throws {
      if fail { throw Failure.offline }
    }
  }

  private struct Refresh: TransientTask {
    func perform(context: TransientTaskContext<Self>) async throws {
      throw Failure.offline
    }
  }

  @Test func valueTasksDeliverTheirOriginalErrors() async throws {
    let board = try await TaskBoard.open(
      schema: TaskSchema { Upload.self }, storage: .inMemory(), schemaMismatchPolicy: .discard)
    let persistent: Task<Void, Error> = board.task(key: "upload", task: Upload(fail: true))
    let transient: Task<Void, Error> = board.task(key: "refresh", task: Refresh())
    let erased: Task<Void, Error> = board.task(key: "erased", task: AnyTransientTask(Refresh()))
    for job in [persistent, transient, erased] {
      await #expect(throws: Failure.offline) { try await job.value }
    }
    #expect(board.graph.isEmpty)
  }

  @Test func duplicateAndInvalidReplacementsLeaveTheFirstHandleIntact() async throws {
    let board = TaskBoard(runners: [])
    let id = TaskNodeID()
    let first = board.task(id: id, key: "work") { context in context.taskID }
    let duplicate = board.task(id: id, key: "work", mode: .cancelExisting) {}
    let invalid = board.task(key: "work", mode: .cancelExisting, task: Upload())
    await #expect(throws: TaskBoardError.duplicateID(id)) { try await duplicate.value }
    await #expect(throws: TaskBoardError.unregisteredType("upload")) { try await invalid.value }
    #expect(!first.isCancelled)
    board.register(.init(id: "worker"))
    #expect(try await first.value == id)
  }

  @Test func aRestoredIDCannotBeReplacedByAccident() async throws {
    let schema = TaskSchema { Upload.self }
    let source = TaskBoard(schema: schema, runners: [])
    let id = TaskNodeID()
    let original = source.task(id: id, key: "upload", task: Upload())
    try await source.flush()
    let board = try TaskBoard(restoring: source.snapshot(), schema: schema, schemaMismatchPolicy: .discard)
    let duplicate = board.task(id: id, key: "upload", mode: .cancelExisting) {}
    await #expect(throws: TaskBoardError.duplicateID(id)) { try await duplicate.value }
    #expect(board.graph[id]?.status == .pending)
    try await source.complete(id, by: "human")
    try await original.value
  }

  @Test func reuseAfterRemovalPreservesGraphOrderAndIndependentCancellation() async throws {
    let board = TaskBoard(runners: [])
    let id = TaskNodeID()
    let old = board.task(id: id, key: "work") {}
    board.task(key: "other") {}
    board.task(key: "other") {}
    try await board.complete(id, by: "editor")
    try await old.value
    let latest = board.task(id: id, key: "work", mode: .waitForExisting(query: .all)) { 42 }
    old.cancel()
    try await board.flush()
    #expect(board.graph.nodes.map(\.key) == ["other", "other", "work"])
    #expect(board.graph[id]?.dependencies.count == 2)
    board.register(.init(id: "worker"))
    #expect(try await latest.value == 42)
  }

  @Test func cancellingTheSwiftTaskRemovesItsDurableRecord() async throws {
    let storage = TaskBoardStorage.inMemory()
    let board = try await TaskBoard.open(
      schema: TaskSchema { Upload.self }, storage: storage, schemaMismatchPolicy: .discard, runners: [])
    let id = TaskNodeID()
    let job = board.task(id: id, key: "file", task: Upload())
    try await board.flush()
    #expect(try await storage.load()?.tasks.first?.id == id)
    job.cancel()
    await #expect(throws: CancellationError.self) { try await job.value }
    #expect(board.graph[id] == nil)
    try await board.flush()
    #expect(try await storage.load()?.tasks.isEmpty == true)
  }

  /// A repeatable operation for retries and cooperative interruptions.
  private actor Attempts {
    private(set) var count = 0
    func begin() -> Int {
      count += 1
      return count
    }
  }

  @Test func valueIsAvailableAfterGraphCompletionAndCanBeReadAgain() async throws {
    let board = TaskBoard()
    let job: Task<Int, Error> = board.task(key: "refresh") { 42 }
    #expect(try await job.value == 42)
    #expect(board.graph.isEmpty)
    #expect(try await job.value == 42)
    let optional = board.task(key: "nothing") { nil as String? }
    #expect(try await optional.value == nil)
    let empty = board.task(key: "empty") {}
    try await empty.value
    #expect(board.count() == 0)
  }

  @Test @MainActor func operationInheritsTheSubmittingActor() async throws {
    let board = TaskBoard()
    var value = 0
    let handle = board.task(key: "increment") {
      MainActor.assertIsolated()
      value += 1
      return value
    }
    #expect(try await handle.value == 1)
    #expect(value == 1)
  }

  @Test func resubmissionDoesNotReplaceTheOriginalError() async throws {
    let attempts = Attempts()
    let board = TaskBoard(runners: [.init(id: "local") { attempts }])
    func submit() -> Task<Int, Error> {
      board.task(key: "send", dependencies: Attempts.self) { attempts in
        guard await attempts.begin() > 1 else { throw Failure.offline }
        return 42
      }
    }
    let original = submit()
    await #expect(throws: Failure.offline) { try await original.value }
    #expect(board.graph.isEmpty)
    #expect(try await submit().value == 42)
    #expect(await attempts.count == 2)
    await #expect(throws: Failure.offline) { try await original.value }
  }

  @Test func cancellationIsScopedToOneRegistrationEvenWhenAKeyIsReused() async throws {
    let board = TaskBoard(runners: [])
    let first = board.task(key: "same") { Issue.record("Cancelled operation ran") }
    let second = board.task(key: "same") { 42 }
    try await board.flush()
    #expect(board.count(query: .key("same")) == 2)
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(board.count(query: .key("same")) == 1)
    board.register(.init(id: "worker"))
    #expect(try await second.value == 42)
    #expect(board.graph.isEmpty)
  }

  @Test func cancellationWaitsForCleanupAndLeavesTheReplacementAlone() async throws {
    let board = TaskBoard()
    let started = Gate()
    let cleaning = Gate()
    let release = Gate()
    let task = board.task(key: "refresh") {
      await started.open()
      do {
        try await Task.sleep(for: .seconds(60))
      } catch {
        await cleaning.open()
        await release.wait()
      }
      return "stale"
    }
    await started.wait()
    task.cancel()
    await cleaning.wait()
    #expect(board.count() == 0)
    #expect(board.graph.count(matching: .running) == 1)
    let replacement = board.task(key: "refresh", mode: .discardIfBusy) { "fresh" }
    #expect(try await replacement.value == "fresh")
    await release.open()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(board.graph.isEmpty)
  }

  @Test func pauseAndResumePreserveTheHandle() async throws {
    let board = TaskBoard()
    let attempts = Attempts()
    let started = Gate()
    let handle = board.task(key: "pause") {
      let number = await attempts.begin()
      if number == 1 {
        await started.open()
        try await Task.sleep(for: .seconds(60))
      }
      return number
    }
    await started.wait()
    await board.stop()
    #expect(board.graph.nodes.first?.status == .pending)
    board.start()
    #expect(try await handle.value == 2)
  }

  @Test func stoppingMixedWorkPreservesOnlyTheOutstandingReplies() async throws {
    let board = TaskBoard()
    let started = Gate()
    let attempts = Attempts()
    let inserted = TaskNodeID()
    board.task(id: inserted, key: "work") {
      if await attempts.begin() == 1 {
        await started.open()
        try await Task.sleep(for: .seconds(60))
      }
    }
    let submitted = Gate()
    let job = board.task(key: "work") {
      await submitted.open()
      try await Task.sleep(for: .seconds(60))
    }
    await started.wait()
    await submitted.wait()
    await board.stop()
    #expect(board.graph.count(matching: .pending) == 2)
    #expect(!job.isCancelled)

    job.cancel()
    await #expect(throws: CancellationError.self) { try await job.value }
    #expect(board.isRunning(key: "work"))
    #expect(board.graph.nodes.map(\.id) == [inserted])

    board.start()
    await board.waitForAll()
    #expect(await attempts.count == 2)
    #expect(!board.isRunning(key: "work"))
    #expect(board.graph.isEmpty)
  }

  @Test func manualCompletionRequiresAVoidResult() async throws {
    let board = TaskBoard(runners: [])
    let manual: Task<Void, Error> = board.task(key: "review", assignee: "editor") {
      Issue.record("Manual review ran a closure")
    }
    let automatic = board.task(key: "calculate", assignee: "editor") { 7 }
    try await board.flush()
    let nodes = board.graph.nodes
    let first = try #require(nodes.first)
    let last = try #require(nodes.last)
    try await board.complete(first.id, by: "editor")
    try await manual.value
    await #expect(throws: TaskGraphError.invalidStatus(last.id)) {
      try await board.complete(last.id, by: "editor")
    }
    board.register(.init(id: "editor"))
    #expect(try await automatic.value == 7)
  }

  @Test func shutdownResolvesWaitingAndRunningHandlesAndRejectsNewOnes() async throws {
    let board = TaskBoard(runners: [.init(id: "runner")])
    let started = Gate()
    let running = board.task(key: "one") {
      await started.open()
      try await Task.sleep(for: .seconds(60))
    }
    await started.wait()
    let waiting = board.task(key: "two") { Issue.record("Unexpected execution") }
    try await board.shutdown()
    await #expect(throws: CancellationError.self) { try await running.value }
    await #expect(throws: CancellationError.self) { try await waiting.value }
    await #expect(throws: TaskBoardError.closed) { try await board.task(key: "late") {}.value }
    await #expect(throws: TaskBoardError.closed) { try await board.cancelAll().value }
    #expect(board.graph.count(matching: .pending) == 2)
  }

  @Test func droppingTheBoardResolvesUnassignedWork() async throws {
    var board: TaskBoard? = TaskBoard(runners: [])
    weak var original: TaskBoard?
    original = board
    let task = try #require(board?.task(key: "pending") { 7 })
    try await board?.flush()
    board = nil
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(original == nil)
  }
}

/// A one-shot signal. Both orders of opening and waiting are supported.
actor Gate {
  private var openAlready = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    guard !openAlready else { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  func open() {
    openAlready = true
    for waiter in waiters { waiter.resume() }
    waiters.removeAll()
  }
}
