import TaskBoard
import TaskGraph
import Testing

/// Observes individual requests rather than inferring delivery from the graph alone.
@Suite struct TaskBoardContentionTests {
  private typealias Board = GraphBoard<String, Int>

  /// Collects replies so a missing resume fails a bounded wait instead of hanging the suite.
  private actor Replies {
    var claims: [RunnerID: TaskClaim] = [:]
    var cancelled: Set<RunnerID> = []
    var count: Int { claims.count + cancelled.count }

    func answered(_ agent: RunnerID) -> Bool { claims[agent] != nil || cancelled.contains(agent) }

    func request(_ agent: RunnerID, on board: Board, key: String? = nil) async {
      do {
        let claim = try await board.claimNext(for: agent, matching: { key == nil || $0.key == key })
        #expect(claim.runnerID == agent)
        claims[agent] = claim
      } catch is CancellationError {
        cancelled.insert(agent)
      } catch {
        Issue.record("Unexpected claim error for \(agent): \(error)")
      }
    }
  }

  private func eventually(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await condition()) {
      guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
      await Task.yield()
    }
    return true
  }

  @Test func oneTaskResumesOnlyOneOfOneHundredWaiters() async throws {
    let board = Board(graph: .init())
    let replies = Replies()
    let waiters = (0..<100).map { i in
      Task { await replies.request(RunnerID(rawValue: "agent-\(i)"), on: board) }
    }
    defer { for waiter in waiters { waiter.cancel() } }

    try #require(await eventually { await board.waitingCount == 100 })
    let id = try await board.insert(key: "shared", work: 1)
    try #require(await eventually { await replies.count == 1 })
    let winner = try #require(await replies.claims.values.first)
    #expect(winner.taskID == id)
    #expect(await board.waitingCount == 99)
    try await board.finish(winner)

    for waiter in waiters { waiter.cancel() }
    try #require(await eventually { await replies.count == 100 })
    #expect(await replies.claims.count == 1)
    #expect(await replies.cancelled.count == 99)
    #expect(await board.waitingCount == 0)
  }

  @Test func oldestCompatibleRequestWinsWithoutWakingEarlierIncompatibleWaiter() async throws {
    let board = Board(graph: .init())
    let replies = Replies()
    let writer = Task { await replies.request("writer", on: board, key: "text") }
    defer { writer.cancel() }
    try #require(await eventually { await board.waitingCount == 1 })
    let illustrator = Task { await replies.request("illustrator", on: board, key: "image") }
    defer { illustrator.cancel() }
    try #require(await eventually { await board.waitingCount == 2 })
    let generalist = Task { await replies.request("generalist", on: board) }
    defer { generalist.cancel() }
    try #require(await eventually { await board.waitingCount == 3 })

    let image = try await board.insert(key: "image", work: 1)
    try #require(await eventually { await replies.count == 1 })
    #expect(await replies.claims["illustrator"]?.taskID == image)
    #expect(await board.waitingCount == 2)

    writer.cancel()
    try #require(await eventually { await replies.cancelled.contains("writer") })
    #expect(await board.waitingCount == 1)
    let text = try await board.insert(key: "text", work: 2)
    try #require(await eventually { await replies.count == 3 })
    #expect(await replies.claims["generalist"]?.taskID == text)
    #expect(await board.waitingCount == 0)
    for claim in await replies.claims.values { try await board.finish(claim) }
  }

  @Test func cancellationBeforeRegistrationLeavesReadyWorkUnclaimed() async throws {
    let board = Board(graph: .init())
    let replies = Replies()
    let id = try await board.insert(key: "work", work: 1)
    let request = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      await replies.request("cancelled", on: board)
    }
    defer { request.cancel() }

    try #require(await eventually { await replies.count == 1 })
    #expect(await replies.cancelled.contains("cancelled"))
    #expect(await board.waitingCount == 0)
    #expect(await board.snapshot().readyIDs == [id])
  }

  @Test func cancellationRacingDeliveryNeverLosesAClaim() async throws {
    for i in 0..<100 {
      let board = Board(graph: .init())
      let replies = Replies()
      let first = Task { await replies.request("first", on: board) }
      defer { first.cancel() }
      try #require(await eventually { await board.waitingCount == 1 })
      let backup = Task { await replies.request("backup", on: board) }
      defer { backup.cancel() }
      try #require(await eventually { await board.waitingCount == 2 })

      async let insertion = board.insert(key: "work", work: i)
      first.cancel()
      let id = try await insertion
      try #require(await eventually { await replies.answered("first") })

      // Either cancellation removed the first request or its caller owns a valid claim.
      if let claim = await replies.claims["first"] {
        #expect(claim.taskID == id)
        #expect(await board.waitingCount == 1)
        try await board.release(claim)
      }
      try #require(await eventually { await replies.count == 2 })
      let claimed = try #require(await replies.claims["backup"])
      #expect(claimed.taskID == id)
      try await board.finish(claimed)
      #expect(await board.waitingCount == 0)
      #expect(await board.snapshot()[id]?.status == .completed(by: "backup"))
    }
  }
}
