import Foundation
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

  @Test(arguments: [false, true])
  func aCancellationHandlerCanSubmitAReplacement(cancelsAll: Bool) async throws {
    let board = TaskBoard()
    let started = Gate()
    let job = board.task(key: "send") {
      try await withTaskCancellationHandler {
        await started.open()
        try await Task.sleep(for: .seconds(60))
      } onCancel: {
        // No runner provides a String, so the replacement stays pending.
        board.task(key: "send", dependencies: String.self) { _ in }
      }
    }
    await started.wait()
    try await (cancelsAll ? board.cancelAll() : board.cancel(key: "send")).value
    await #expect(throws: CancellationError.self) { try await job.value }
    #expect(board.count(query: .key("send")) == 1)
    #expect(board.isRunning(key: "send"))
    try await board.cancelAll().value
  }

  /// Board cancellation preserves the earlier mode. It must not reinstate a
  /// mode that the caller already withdrew by cancelling the handle directly.
  @Test(arguments: [false, true])
  func cancellingAQueuedSubmissionKeepsTheEffectsOfItsMode(callerWithdrewFirst: Bool) async throws {
    let board = TaskBoard(runners: [])
    let old = board.task(key: "old") { 42 }
    // Hold the trampoline until both commands are queued behind it.
    let gate = DispatchSemaphore(value: 0)
    let blocker = board.task(key: "block", mode: .init { submission in
      gate.wait()
      submission.enqueue()
    }) {}
    let new = board.task(key: "new", mode: .cancelExisting(query: .key("old"))) {
      Issue.record("Cancelled operation ran")
    }
    if callerWithdrewFirst { new.cancel() }
    let cancellation = board.cancel(key: "new")
    #expect(new.isCancelled)
    #expect(!board.isRunning(key: "new"))
    gate.signal()
    try await cancellation.value
    #expect(board.count(query: .key("old")) == (callerWithdrewFirst ? 1 : 0))
    #expect(board.count(query: .key("new")) == 0)
    board.register(.init(id: "late"))
    try await blocker.value
    if callerWithdrewFirst {
      #expect(try await old.value == 42)
    } else {
      await #expect(throws: CancellationError.self) { try await old.value }
    }
    await #expect(throws: CancellationError.self) { try await new.value }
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
