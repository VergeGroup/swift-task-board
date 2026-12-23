import TaskBoard
import TaskGraph
import Testing

/// Synchronous admission and the lifetime of finished closures.
@Suite(.timeLimit(.minutes(1)))
struct SubmissionStateTests {
  private enum Failure: Error { case offline }

  /// Owns the board that runs closures capturing it, as a view model would.
  private final class Owner: Sendable {
    let board: TaskBoard
    init(retention: TaskBoard.Retention) { board = TaskBoard(retention: retention) }
    func fail() -> Task<Void, Error> { board.task(key: "work") { [self] in try reject() } }
    private func reject() throws { throw Failure.offline }
  }

  @Test func aSubmissionIsRunningBeforeItsCommit() async throws {
    for _ in 0..<200 {
      let board = TaskBoard()
      let gate = Gate()
      let job = board.task(key: "send") { await gate.wait() }
      #expect(board.isRunning(key: "send"))
      #expect(!board.isRunning(key: "other"))
      await gate.open()
      try await job.value
      #expect(!board.isRunning(key: "send"))
    }
  }

  @Test func cancellationFreesTheKeyImmediatelyAndAdmitsAReplacement() async throws {
    for _ in 0..<200 {
      let board = TaskBoard()
      let job = board.task(key: "send") { try await Task.sleep(for: .seconds(60)) }
      board.cancel(key: "send")
      #expect(!board.isRunning(key: "send"))
      let gate = Gate()
      let replacement = board.task(key: "send", mode: .discardIfBusy) {
        await gate.wait()
        return 7
      }
      #expect(board.isRunning(key: "send"))
      await gate.open()
      #expect(try await replacement.value == 7)
      await #expect(throws: CancellationError.self) { try await job.value }
    }
  }

  @Test func cancellingAKeyReachesARunningClosureBeforeReturning() async throws {
    let board = TaskBoard()
    let started = Gate()
    let other = board.task(key: "other") { await started.wait() }
    let job = board.task(key: "send") {
      await started.open()
      try await Task.sleep(for: .seconds(60))
    }
    await started.wait()
    board.cancel(key: "send")
    #expect(job.isCancelled)
    #expect(!other.isCancelled)
    try await other.value
    await #expect(throws: CancellationError.self) { try await job.value }
    await board.waitForAll()
    #expect(board.count() == 0)
  }

  @Test func aRejectedSubmissionLeavesTheOriginalRunning() async throws {
    let board = TaskBoard()
    let gate = Gate()
    let job = board.task(key: "send") { await gate.wait() }
    let rejected = board.task(key: "send", mode: .discardIfBusy) {}
    await #expect(throws: CancellationError.self) { try await rejected.value }
    #expect(board.isRunning(key: "send"))
    await gate.open()
    try await job.value
    #expect(!board.isRunning(key: "send"))
  }

  @Test func unfinishedRetentionReleasesTheOwnerOfAFailedClosure() async throws {
    weak var released: Owner?
    do {
      let owner = Owner(retention: .unfinished)
      released = owner
      await #expect(throws: Failure.offline) { try await owner.fail().value }
      await owner.board.waitForAll()
      #expect(owner.board.graph.nodes.isEmpty)
    }
    // The worker may still be returning from its final command.
    for _ in 0..<1000 where released != nil { try await Task.sleep(for: .milliseconds(1)) }
    #expect(released == nil)
  }

  @Test func unfinishedRetentionKeepsTerminationOrderAcrossFailures() async throws {
    let board = TaskBoard(retention: .unfinished)
    let gate = Gate()
    let first = board.task(key: "save") {
      await gate.wait()
      throw Failure.offline
    }
    let second = board.task(key: "save", mode: .waitForExisting) { 2 }
    let third = board.task(key: "save", mode: .waitForExisting) { 3 }
    try await board.flush()
    #expect(board.graph.count(matching: .pending) == 2)
    await gate.open()
    await #expect(throws: Failure.offline) { try await first.value }
    #expect(try await second.value == 2)
    #expect(try await third.value == 3)
    await board.waitForAll()
    #expect(board.graph.nodes.isEmpty)
  }

  @Test func defaultRetentionKeepsFailedWorkForARetry() async throws {
    let board = TaskBoard()
    let job = board.task(key: "save") { throw Failure.offline }
    await #expect(throws: Failure.offline) { try await job.value }
    let node = try #require(board.graph.nodes.first)
    #expect(node.status == .failed("offline"))
    try await board.retry(node.id)
  }
}
