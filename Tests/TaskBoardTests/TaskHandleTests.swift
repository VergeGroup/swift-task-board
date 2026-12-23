import TaskBoard
import TaskGraph
import Testing

/// Exercises the caller-facing Swift task through the public API only.
@Suite(.timeLimit(.minutes(1)))
struct TaskHandleTests {
  private enum Failure: Error { case offline }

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
    #expect(board.graph.nodes.first?.status == .completed(by: "board"))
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

  @Test func errorsSurviveErasureAndRetryDoesNotReplaceTheFirstResult() async throws {
    let attempts = Attempts()
    let board = TaskBoard(runners: [.init(id: "local") { attempts }])
    let task = board.task(key: "retry", dependencies: Attempts.self) { attempts in
      guard await attempts.begin() > 1 else { throw Failure.offline }
      return 42
    }
    await #expect(throws: Failure.offline) { try await task.value }
    let node = try #require(board.graph.nodes.first)
    #expect(node.status == .failed("offline"))
    try await board.retry(node.id)
    await board.waitForAll()
    #expect(board.graph[node.id]?.status == .completed(by: "local"))
    #expect(await attempts.count == 2)
    await #expect(throws: Failure.offline) { try await task.value }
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
    #expect(board.graph.count == 1)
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
    #expect(board.graph.count == 1)
    #expect(board.graph.nodes.first?.status.isCompleted == true)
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
    let board = TaskBoard(retention: .unfinished)
    let started = Gate()
    let attempts = Attempts()
    let inserted = try await board.insert(key: "work") {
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
