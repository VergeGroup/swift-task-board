import Foundation
import TaskBoard
import TaskGraph
@testable import TaskGraphBoard
import Testing

/// Exercises the edits sent by the canvas and the inspector.
@Suite struct BoardTests {
  @Test func buildFromEmptyAndConsumeAJoin() throws {
    var board = Board(plan: .init())
    #expect(board.selectedNode == nil)
    try board.apply(.add("  \n"))
    #expect(board.plan.isEmpty)
    try board.apply(.add(" Publish "))
    let publish = try #require(board.selection)
    try board.apply(.add("Audio"))
    let audio = try #require(board.selection)
    try board.apply(.add("Artwork"))
    let artwork = try #require(board.selection)
    try board.apply(.setDependencies([audio], for: publish))
    try board.apply(.setDependencies([audio, artwork], for: publish))
    #expect(board.selectedNode?.work == "Publish")
    #expect(board.plan.readyIDs == [audio, artwork])
    #expect(throws: TaskGraphError.unresolvedDependencies(publish)) {
      try board.apply(.finish(publish))
    }
    try board.apply(.finish(audio))
    #expect(board.plan[publish]?.dependencies == [audio, artwork])
    #expect(board.plan.readyIDs == [artwork])
    try board.apply(.finish(artwork))
    #expect(board.plan.readyIDs == [publish])
    try board.apply(.finish(publish))
    #expect(board.plan.nodes.allSatisfy { $0.status.isCompleted })
    #expect(board.plan.count == 3)
    board.plan.resetProgress()
    #expect(board.plan.nodes.allSatisfy { $0.status == .pending })
    #expect(board.plan.readyIDs == [audio, artwork])
  }

  @Test func removingAnEdgeAndDeletingAnIntermediateTask() throws {
    var board = Board(plan: .init())
    try board.apply(.add("A"))
    let a = try #require(board.selection)
    try board.apply(.add("B"))
    let b = try #require(board.selection)
    try board.apply(.add("C"))
    let c = try #require(board.selection)
    try board.apply(.setDependencies([a], for: b))
    try board.apply(.setDependencies([b], for: c))
    let original = board
    #expect(throws: TaskGraphError.cyclicDependency(a)) {
      try board.apply(.setDependencies([c], for: a))
    }
    #expect(board == original)
    try board.apply(.delete(b))
    #expect(board.plan[c]?.dependencies == [a])
    #expect(board.plan.readyIDs == [a])
    try board.apply(.setDependencies([], for: c))
    #expect(board.plan.readyIDs == [a, c])
    try board.apply(.delete(c))
    #expect(board.selectedNode?.id == a)
    try board.apply(.delete(a))
    #expect(board.selectedNode == nil)
    #expect(board.plan.isEmpty)
    #expect(board.plan.readyIDs.isEmpty)
  }

  @Test func editingACompletedBranchReopensOnlyBlockedWork() throws {
    var board = Board(plan: .init())
    try board.apply(.add("First"))
    let first = try #require(board.selection)
    try board.apply(.add("Last"))
    let last = try #require(board.selection)
    try board.apply(.setDependencies([first], for: last))
    try board.apply(.add("Elsewhere"))
    let elsewhere = try #require(board.selection)
    for id in [first, last, elsewhere] { try board.apply(.finish(id)) }

    try board.apply(.add("New prerequisite"))
    let added = try #require(board.selection)
    try board.apply(.setDependencies([elsewhere], for: added))
    #expect(board.plan.readyIDs == [added])
    try board.apply(.setDependencies([added], for: first))
    #expect(board.plan[elsewhere]?.status == .completed(by: Board.human))
    #expect(board.plan[first]?.dependencies == [added])
    #expect(board.plan[last]?.dependencies == [first])
    try board.apply(.rename(first, "Renamed"))
    #expect(board.plan[first]?.work == "Renamed")
    #expect(board.plan[first]?.status == .pending)
    #expect(board.plan[last]?.status == .pending)

    let data = try JSONEncoder().encode(board)
    var restored = try JSONDecoder().decode(Board.self, from: data)
    #expect(restored == board)
    for id in [added, first, last] { try restored.apply(.finish(id)) }
    #expect(restored.plan.nodes.allSatisfy { $0.status.isCompleted })
  }

  @Test func snapshotsFromTheOriginalExampleStillOpen() throws {
    let plan = Board.podcast.plan
    var remaining = plan
    let ready = try #require(remaining.readyIDs.first)
    try remaining.finish(ready)
    // Older snapshots have just the full plan and its working copy.
    let data = try JSONEncoder().encode(["plan": plan, "remaining": remaining])
    var board = try JSONDecoder().decode(Board.self, from: data)
    #expect(board.plan.count == 9)
    #expect(board.selectedNode != nil)
    #expect(board.plan[ready]?.status == .completed(by: Board.human))
    #expect(board.plan.readyIDs == remaining.readyIDs)
    while let id = board.plan.readyIDs.first { try board.apply(.finish(id)) }
    #expect(board.plan.nodes.allSatisfy { $0.status.isCompleted })
  }

  @Test func restoringReleasesInterruptedClaimsAndKeepsReservations() throws {
    var board = Board(plan: .init())
    try board.apply(.add("Task", assignee: "Agent A"))
    let id = try #require(board.selection)
    #expect(board.plan[id]?.canCompleteByHand == false)
    #expect(throws: TaskGraphError.assignedToAnotherRunner(id)) { try board.apply(.finish(id)) }
    let claim = try board.plan.claim(id, by: "Agent A")
    try board.plan.save(claim, work: "Halfway")
    let data = try JSONEncoder().encode(board)
    var restored = try JSONDecoder().decode(Board.self, from: data)
    #expect(restored.plan[id]?.work == "Halfway")
    #expect(restored.plan[id]?.assignee == "Agent A")
    #expect(restored.plan.readyIDs == [id])
    #expect(throws: TaskGraphError.staleClaim(id)) { try restored.plan.finish(claim) }
    try restored.apply(.assign(id, to: Board.human))
    #expect(restored.plan[id]?.canCompleteByHand == true)
    try restored.apply(.finish(id))
    #expect(restored.plan[id]?.status == .completed(by: Board.human))
  }

  @Test(.timeLimit(.minutes(1))) @MainActor func humanCompletionReleasesWorkToOneAgent() async throws {
    let session = AgentSession(Board(plan: .init()))
    let review = try #require(try await session.apply(.add("Review", assignee: Board.human)))
    let publish = try #require(try await session.apply(.add("Publish")))
    _ = try await session.apply(.setDependencies([review], for: publish))
    let updates = await session.board.snapshots()
    for agent in Board.agents { session.start(agent) }
    _ = try await session.apply(.finish(review))

    var worker: RunnerID?
    for await snapshot in updates {
      if case .running(let claim) = snapshot[publish]?.status {
        worker = claim.runnerID
        break
      }
    }
    let final = await session.end()
    let publisher = try #require(worker)
    #expect(Board.agents.contains(publisher))
    #expect(final[review]?.status == .completed(by: Board.human))
    #expect(final.readyIDs == [publish])
    #expect(Board.agents.allSatisfy { !session.isActive($0) })
  }

  @Test func editingACompletedTaskPreservesItsFinisher() throws {
    var board = Board(plan: .init())
    try board.apply(.add("Render"))
    let render = try #require(board.selection)
    let claim = try board.plan.claim(render, by: "Agent B")
    try board.plan.finish(claim)
    try board.apply(.rename(render, "Render cover"))
    #expect(board.plan[render]?.status == .completed(by: "Agent B"))
    #expect(board.plan[render]?.work == "Render cover")
    #expect(board.plan[render]?.assignee == nil)
  }

  @Test func aWideAndDeepPlanScrollsWithoutOverlappingCards() throws {
    let size = CGSize(width: 400, height: 300)
    let plan = Board.Plan {
      Parallel {
        for index in 0..<20 { Step(key: .task, work: "Root \(index)") }
      }
      for index in 0..<10 { Step(key: .task, work: "Next \(index)") }
    }
    let layout = DependencyLayout(plan: plan, viewport: size)
    #expect(layout.size.width > size.width)
    #expect(layout.size.height > size.height)
    #expect(layout.centers.count == plan.count)
    let cards = layout.centers.values.map { center in
      CGRect(
        x: center.x - layout.card.width / 2, y: center.y - layout.card.height / 2,
        width: layout.card.width, height: layout.card.height
      )
    }
    for (index, card) in cards.enumerated() {
      #expect(CGRect(origin: .zero, size: layout.size).contains(card))
      #expect(cards.prefix(index).allSatisfy { !$0.intersects(card) })
    }
  }
}
