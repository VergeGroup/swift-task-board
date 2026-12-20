import TaskBoard
import TaskGraph
import Testing

/// Verifies that edits and observation work even when the board is otherwise idle.
@Suite struct TaskBoardTests {
  private typealias Board = GraphBoard<String, Int>

  @Test func observersSeeTheSameLatestStateWithoutCompetingForWork() async throws {
    let board = Board()
    var a = await board.snapshots().makeAsyncIterator()
    var b = await board.snapshots().makeAsyncIterator()
    #expect(await a.next()?.isEmpty == true)
    #expect(await b.next()?.isEmpty == true)

    let id = try await board.insert(key: "file", work: 0, assignee: "person")
    let claim = try await board.claim(id, by: "person")
    try await board.save(claim, work: 42)
    let checkpoint = await board.snapshot()
    #expect(await a.next() == checkpoint)
    #expect(await b.next() == checkpoint)
    #expect(checkpoint[id]?.status == .running(claim))

    try await board.finish(claim)
    #expect(await a.next()?[id]?.status == .completed(by: "person"))
    #expect(await b.next()?[id]?.work == 42)
    #expect(await board.waitingCount == 0)
  }

  @Test func editingAnExistingTaskImmediatelyFindsItsWaitingWorker() async throws {
    let board = Board()
    let gate = try await board.insert(key: "gate", work: 0, assignee: "person")
    let item = try await board.insert(key: "art", work: 0, dependsOn: [gate], assignee: "person")
    let request = Task {
      try await board.claimNext(for: "artist") { $0.key == "art" && $0.work == 1 }
    }
    defer { request.cancel() }
    try await waitForWorker(on: board)

    try await board.update(item, work: 1)
    try await board.setDependencies([], for: item)
    #expect(await board.waitingCount == 1)
    try await board.assign(item, to: nil)
    try #require(await board.waitingCount == 0)
    let claim = try await request.value
    #expect(claim.taskID == item)
    #expect(await board.snapshot()[item]?.status == .running(claim))
    try await board.finish(claim)
  }

  @Test func removingABlockerAndChangingAPayloadOfferOnlyNewlyEligibleWork() async throws {
    let board = Board()
    let gate = try await board.insert(key: "gate", work: 0, assignee: "person")
    let blocked = try await board.insert(key: "image", work: 1, dependsOn: [gate])
    let other = try await board.insert(key: "image", work: 0)
    let worker = Task { try await board.claimNext(for: "a") { $0.work == 1 } }
    defer { worker.cancel() }
    try await waitForWorker(on: board)
    try await board.remove(gate)
    try #require(await board.waitingCount == 0)
    let first = try await worker.value
    #expect(first.taskID == blocked)
    let next = Task { try await board.claimNext(for: "b") { $0.work == 1 } }
    defer { next.cancel() }
    try await waitForWorker(on: board)
    try await board.update(other, work: 1)
    try #require(await board.waitingCount == 0)
    let second = try await next.value
    #expect(second.taskID == other)
    try await board.finish(first)
    try await board.finish(second)
  }

  private func waitForWorker(on board: Board) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while await board.waitingCount != 1 {
      try #require(ContinuousClock.now < deadline)
      await Task.yield()
    }
  }
}
