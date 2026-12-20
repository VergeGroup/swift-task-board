import Foundation
import TaskBoard
import TaskGraph
import Testing

/// Runs the public runner loop against a live board, including human intervention.
@Suite struct TaskRunnerTests {
  private typealias Graph = TaskGraph<String, Int>
  private typealias Board = GraphBoard<String, Int>

  /// Waits for a visible change without relying on scheduling delays.
  private func wait(
    _ board: Board, until condition: (Graph) -> Bool
  ) async throws -> Graph {
    let deadline = ContinuousClock.now + .seconds(5)
    while true {
      let snapshot = await board.snapshot()
      if condition(snapshot) { return snapshot }
      try #require(ContinuousClock.now < deadline, "Timed out waiting for board change")
      await Task.yield()
    }
  }

  @Test func humanReviewBlocksOnlyItsOwnSuccessors() async throws {
    let plan = Graph {
      Parallel {
        Serial {
          Step(key: "draft", work: 0)
          Step(key: "review", work: 1, assignee: "reviewer")
        }
        Step(key: "figure", work: 2)
      }
      Step(key: "publish", work: 3)
    }
    let board = Board(graph: plan)
    let ids = plan.nodes.map(\.id)
    let run = Task {
      await TaskRunner(id: "writer").run(on: board) { node, _ in
        #expect(node.key != "review")
      }
    }
    defer { run.cancel() }

    let waiting = try await wait(board) {
      $0[ids[0]]?.status.isCompleted == true && $0[ids[2]]?.status.isCompleted == true
    }
    #expect(waiting.readyIDs == [ids[1]])
    #expect(waiting[ids[3]]?.status == .pending)
    let review = try await board.claim(ids[1], by: "reviewer")
    try await board.finish(review)
    let finished = try await wait(board) { $0.nodes.allSatisfy { $0.status.isCompleted } }
    #expect(finished[ids[1]]?.status == .completed(by: "reviewer"))
    #expect(finished[ids[3]]?.status == .completed(by: "writer"))
    #expect(finished[ids[3]]?.dependencies == [ids[1], ids[2]])

    // The runner also serves additions after the entire initial plan finishes.
    let extra = try await board.insert(key: "send", work: 4, dependsOn: [ids[3]])
    _ = try await wait(board) { $0[extra]?.status == .completed(by: "writer") }
    run.cancel()
    await run.value
  }

  @Test func capacityLimitsOutstandingWorkAndCancellationReleasesCheckpoints() async throws {
    let board = Board()
    let run = Task {
      await TaskRunner(id: "art", maxConcurrentTasks: 2).run(
        on: board, matching: { $0.key == "image" }
      ) { node, context in
        #expect(node.status == .running(context.claim))
        try await context.save(node.work + 1)
        try await Task.sleep(for: .seconds(60))
      }
    }
    defer { run.cancel() }
    let text = try await board.insert(key: "text", work: 0)
    for _ in 0..<6 { try await board.insert(key: "image", work: 0) }
    let active = try await wait(board) { $0.nodes.filter { $0.work == 1 }.count == 2 }
    #expect(active.readyIDs.count == 5)
    #expect(active.readyIDs.contains(text))

    run.cancel()
    await run.value
    let released = await board.snapshot()
    #expect(released.readyIDs.count == 7)
    #expect(released.nodes.filter { $0.work == 1 }.count == 2)
    #expect(released.nodes.allSatisfy { $0.status == .pending })
  }

  @Test func failuresWaitForExplicitRetryAndOtherWorkContinues() async throws {
    struct Interruption: Error {}
    let board = Board()
    let initial = try await board.insert(key: "import", work: 0)
    let dependent = try await board.insert(key: "publish", work: 2, dependsOn: [initial])
    let run = Task {
      await TaskRunner(id: "worker").run(on: board) { node, context in
        if node.work == 0 {
          try await context.save(1)
          throw Interruption()
        }
      }
    }
    defer { run.cancel() }

    _ = try await wait(board) {
      if case .failed = $0[initial]?.status { return true }
      return false
    }
    let other = try await board.insert(key: "independent", work: 3)
    let failed = try await wait(board) { $0[other]?.status.isCompleted == true }
    #expect(failed[initial]?.work == 1)
    #expect(failed[dependent]?.status == .pending)
    #expect(failed.readyIDs.isEmpty)
    try await board.retry(initial)
    _ = try await wait(board) { $0[dependent]?.status.isCompleted == true }
    run.cancel()
    await run.value
  }

  /// Counts invocations separately from graph state so a duplicate side effect
  /// would be visible even if a second completion were rejected as stale.
  private actor Attempts {
    private var counts: [TaskNodeID: Int] = [:]

    func record(_ id: TaskNodeID) { counts[id, default: 0] += 1 }
    func count(for id: TaskNodeID) -> Int { counts[id] ?? 0 }
  }

  @Test func manyWorkersShareAWideFanOutAndJoinWithoutRepeatingWork() async throws {
    let plan = Graph {
      Step(key: "gate", work: 0, assignee: "human")
      Parallel {
        for i in 0..<512 { Step(key: "item", work: i) }
      }
      Step(key: "join", work: 0)
    }
    let gate = try #require(plan.nodes.first?.id)
    let join = try #require(plan.nodes.last?.id)
    let board = Board(graph: plan)
    let attempts = Attempts()
    let workers = (0..<8).map { index in
      Task {
        let runner = TaskRunner(id: RunnerID(rawValue: "worker-\(index)"), maxConcurrentTasks: 2)
        await runner.run(on: board) { node, _ in
          await attempts.record(node.id)
        }
      }
    }
    defer { for worker in workers { worker.cancel() } }

    let deadline = ContinuousClock.now + .seconds(5)
    while await board.waitingCount != 16 {
      try #require(ContinuousClock.now < deadline)
      await Task.yield()
    }
    let start = try await board.claim(gate, by: "human")
    try await board.finish(start)
    let done = try await wait(board) { $0[join]?.status.isCompleted == true }
    for worker in workers { worker.cancel() }
    for worker in workers { await worker.value }
    #expect(await board.waitingCount == 0)
    for node in done.nodes {
      #expect(node.status.isCompleted)
      #expect(await attempts.count(for: node.id) == (node.id == gate ? 0 : 1))
    }
  }

  @Test func restorePreservesHumanAssignmentAndRejectsStaleCompletion() async throws {
    let original = Board()
    let a = try await original.insert(key: "write", work: 0)
    let b = try await original.insert(key: "review", work: 1, dependsOn: [a], assignee: "reviewer")
    let c = try await original.insert(key: "publish", work: 2, dependsOn: [b])
    let draft = try await original.claim(a, by: "writer")
    try await original.finish(draft)
    let old = try await original.claim(b, by: "reviewer")
    try await original.save(old, work: 4)
    let data = try JSONEncoder().encode(await original.snapshot())

    let restored = Board(restoring: try JSONDecoder().decode(Graph.self, from: data))
    let snapshot = await restored.snapshot()
    #expect(snapshot.readyIDs == [b])
    #expect(snapshot[b]?.assignee == "reviewer")
    #expect(snapshot[b]?.work == 4)
    #expect(snapshot[a]?.status == .completed(by: "writer"))
    let current = try await restored.claim(b, by: "reviewer")
    #expect(current != old)
    await #expect(throws: TaskGraphError.staleClaim(b)) { try await restored.finish(old) }
    try await restored.finish(current)
    #expect(await restored.snapshot().readyIDs == [c])
  }
}
