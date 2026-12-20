import TaskBoard
import TaskGraph
import Testing

/// Exercises dependency selection and live worker filters on the same board.
@Suite(.timeLimit(.minutes(1)))
struct TaskBoardQueryTests {
  private typealias Board = GraphBoard<String, Int>

  @Test func allCurrentMatchesMustSucceedButLaterArrivalsDoNotBlock() async throws {
    let board = Board()
    let a = try await board.insert(key: "upload", work: 1)
    let b = try await board.insert(key: "upload", work: 2)
    let first = try await board.claim(a, by: "agent")
    try await board.finish(first)
    let second = try await board.claim(b, by: "agent")
    try await board.fail(second, message: "offline")

    let publish = try await board.insert(
      key: "publish", work: 3, dependsOn: .key("upload"), assignee: "editor"
    )
    let later = try await board.insert(key: "upload", work: 4)
    let snapshot = await board.snapshot()
    #expect(snapshot[publish]?.dependencies == [a, b])
    #expect(snapshot[publish]?.assignee == "editor")
    #expect(snapshot.readyIDs == [later])
    try await board.retry(b)
    let retry = try await board.claim(b, by: "agent")
    try await board.finish(retry)
    #expect(await board.snapshot().readyIDs == [publish, later])
  }

  @Test func waitingClaimSeesOnlyEligibleMatchesAfterAnEdit() async throws {
    let board = Board()
    let request = Task { try await board.claimNext(for: "bot", matching: .key("publish")) }
    defer { request.cancel() }
    let deadline = ContinuousClock.now + .seconds(5)
    while await board.waitingCount == 0 {
      try #require(ContinuousClock.now < deadline)
      await Task.yield()
    }
    try await board.insert(key: "publish", work: 0, assignee: "human")
    try await board.insert(key: "upload", work: 1)
    let id = try await board.insert(key: "publish", work: 2, dependsOn: .key("upload"))
    #expect(await board.waitingCount == 1)
    try await board.setDependencies(.completed, for: id)
    try #require(await board.waitingCount == 0)
    let claim = try await request.value
    #expect(claim.taskID == id)
    try await board.finish(claim)
  }

  @Test func runnerReusesQueryOnNewlyReadyWork() async throws {
    let board = Board()
    let filter = Board.Query.allOf(.key("upload"), .matching { $0.work > 0 })
    let worker = Task {
      await TaskRunner(id: "bot").run(on: board, matching: filter) { node, _ in
        #expect(node.work == 1)
      }
    }
    defer { worker.cancel() }
    let ignored = try await board.insert(key: "upload", work: 0)
    let accepted = try await board.insert(key: "upload", work: 1)
    for await graph in await board.snapshots() {
      if graph[accepted]?.status.isCompleted == true { break }
    }
    worker.cancel()
    await worker.value
    let graph = await board.snapshot()
    #expect(graph[accepted]?.status == .completed(by: "bot"))
    #expect(graph.readyIDs == [ignored])
  }
}
