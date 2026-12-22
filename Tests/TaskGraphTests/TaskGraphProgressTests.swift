import Foundation
import TaskGraph
import Testing

/// Exercises the progress API without a scheduler or a shared board.
@Suite struct TaskGraphProgressTests {
  typealias Graph = TaskGraph<String, Int>

  @Test func retainedCompletionsUnlockOnlyTheLastPrerequisite() throws {
    var graph = Graph {
      Parallel {
        Step(key: "art", work: 1)
        Step(key: "review", work: 2, assignee: "human")
      }
      Step(key: "publish", work: 3)
    }
    let plan = graph
    let nodes = plan.nodes
    let art = nodes[0].id
    let review = nodes[1].id
    let publish = nodes[2].id
    #expect(throws: TaskGraphError.assignedToAnotherRunner(review)) {
      try graph.claim(review, by: "agent")
    }
    #expect(throws: TaskGraphError.unresolvedDependencies(publish)) {
      try graph.claim(publish, by: "agent")
    }
    #expect(graph == plan)

    let first = try graph.claim(art, by: "agent")
    let second = try graph.claim(review, by: "human")
    #expect(graph.readyIDs.isEmpty)
    #expect(graph[art]?.status == .running(first))
    #expect(try graph.finish(second).isEmpty)
    #expect(graph[review]?.status == .completed(by: "human"))
    #expect(graph.readyIDs.isEmpty)
    #expect(try graph.finish(first) == [publish])
    #expect(graph.readyIDs == [publish])
    #expect(graph[publish]?.isReady == true)
    #expect(graph[publish]?.dependencies == [art, review])
    #expect(graph.layers.map { $0.map(\.id) } == plan.layers.map { $0.map(\.id) })

    let last = try graph.claim(publish, by: "agent")
    try graph.finish(last)
    #expect(graph.readyIDs.isEmpty)
    #expect(graph.nodes.allSatisfy { $0.status.isCompleted })
    graph.resetProgress()
    #expect(graph == plan)
    #expect(graph.readyIDs == [art, review])
  }

  @Test func protectedNodesRejectDirectEdits() throws {
    var graph = Graph()
    let id = try graph.insert(key: "a", work: 1, dependsOn: [])
    let claim = try graph.claim(id, by: "agent")
    for completed in [false, true] {
      if completed { try graph.finish(claim) }
      let original = graph
      let error = TaskGraphError.invalidStatus(id)
      #expect(throws: error) { try graph.claim(id, by: "agent") }
      #expect(throws: error) { try graph.assign(id, to: "someoneElse") }
      #expect(throws: error) { try graph.update(id, work: 2) }
      #expect(throws: error) { try graph.setDependencies([], for: id) }
      #expect(throws: error) { try graph.retry(id) }
      #expect(throws: error) { try graph.finish(id) }
      #expect(throws: error) { try graph.cancel(id) }
      #expect(graph == original)
      #expect(graph.readyIDs.isEmpty)
    }
    #expect(throws: TaskGraphError.staleClaim(id)) { try graph.finish(claim) }
  }

  @Test func releaseAndFailurePreserveTheCheckpointButInvalidateTheAttempt() throws {
    var graph = Graph()
    let id = try graph.insert(key: "a", work: 1, dependsOn: [], assignee: "human")
    let next = try graph.insert(key: "b", work: 2, dependsOn: [id])
    let initial = try graph.claim(id, by: "human")
    try graph.save(initial, work: 4)
    try graph.release(initial)
    #expect(graph[id]?.assignee == "human")
    #expect(graph.readyIDs == [id])
    let claim = try graph.claim(id, by: "human")
    #expect(claim.id != initial.id)

    let error = TaskGraphError.staleClaim(id)
    #expect(throws: error) { try graph.save(initial, work: 999) }
    #expect(throws: error) { try graph.release(initial) }
    #expect(throws: error) { try graph.fail(initial, message: "old") }
    #expect(throws: error) { try graph.finish(initial) }
    #expect(graph[id]?.status == .running(claim))
    #expect(graph[id]?.work == 4)

    try graph.fail(claim, message: "interrupted")
    #expect(graph[id]?.status == .failed("interrupted"))
    #expect(graph.readyIDs.isEmpty)
    #expect(throws: TaskGraphError.invalidStatus(id)) { try graph.claim(id, by: "human") }
    try graph.assign(id, to: nil)
    try graph.retry(id)
    #expect(graph.readyIDs == [id])
    #expect(graph[id]?.work == 4)
    let retry = try graph.claim(id, by: "agent")
    #expect(throws: error) { try graph.finish(claim) }
    #expect(try graph.finish(retry) == [next])
    #expect(graph[id]?.assignee == nil)
    #expect(graph[id]?.status == .completed(by: "agent"))
  }

  @Test func restoringInterruptedWorkKeepsHistoryAndAssignments() throws {
    var graph = Graph()
    let done = try graph.insert(key: "a", work: 1, dependsOn: [])
    let interrupted = try graph.insert(key: "b", work: 2, dependsOn: [done], assignee: "human")
    let failed = try graph.insert(key: "c", work: 3, dependsOn: [done])
    let join = try graph.insert(key: "d", work: 4, dependsOn: [interrupted, failed])
    let first = try graph.claim(done, by: "agent")
    try graph.finish(first)
    let second = try graph.claim(interrupted, by: "human")
    try graph.save(second, work: 42)
    let third = try graph.claim(failed, by: "agent")
    try graph.fail(third, message: "network")

    let data = try JSONEncoder().encode(graph)
    var restored = try JSONDecoder().decode(Graph.self, from: data)
    #expect(restored == graph)
    #expect(restored.readyIDs.isEmpty)
    restored.recoverInterruptedTasks()
    #expect(restored.readyIDs == [interrupted])
    #expect(restored[interrupted]?.assignee == "human")
    #expect(restored[interrupted]?.work == 42)
    #expect(restored[failed]?.status == .failed("network"))
    #expect(restored[done]?.status == .completed(by: "agent"))
    let replacement = try restored.claim(interrupted, by: "human")
    #expect(throws: TaskGraphError.staleClaim(interrupted)) { try restored.save(second, work: 0) }
    #expect(try restored.finish(replacement).isEmpty)
    #expect(try restored.cancel(failed) == [join])
  }

  @Test func editingEdgesThroughRetainedNodesCountsEachPrerequisiteOnce() throws {
    var graph = Graph()
    let a = try graph.insert(key: "a", work: 1, dependsOn: [])
    let b = try graph.insert(key: "b", work: 2, dependsOn: [])
    let claim = try graph.claim(a, by: "agent")
    try graph.finish(claim)

    let x = try graph.insert(key: "x", work: 3, dependsOn: [a])
    let y = try graph.insert(key: "y", work: 4, dependsOn: [x, a])
    let z = try graph.insert(key: "z", work: 5, dependsOn: [x])
    #expect(graph.readyIDs == [x, b])
    try graph.setDependencies([a, b], for: x)
    #expect(graph.readyIDs == [b])
    #expect(try graph.cancel(x).isEmpty)
    #expect(graph[y]?.dependencies == [a, b])
    #expect(graph[z]?.dependencies == [a, b])
    try graph.setDependencies([a], for: y)
    #expect(graph.readyIDs == [b, y])
    #expect(try graph.finish(b) == [z])
    #expect(graph.readyIDs == [y, z])
  }

  @Test func embeddingStartsFreshWithoutCarryingClaimsOrSkippingEdges() throws {
    var part = Graph {
      Step(key: "a", work: 1)
      Step(key: "b", work: 2, assignee: "human")
    }
    let claim = try part.claim(part.nodes[0].id, by: "agent")
    try part.finish(claim)
    let graph = Graph {
      Step(key: "before", work: 0)
      part
    }
    let nodes = graph.nodes
    #expect(nodes.allSatisfy { $0.status == .pending })
    #expect(nodes[1].dependencies == [nodes[0].id])
    #expect(nodes[2].dependencies == [nodes[1].id])
    #expect(nodes[2].assignee == "human")
    #expect(graph.readyIDs == [nodes[0].id])
  }

  @Test func legacySnapshotsDecodeAsPendingAndUnassigned() throws {
    let data = Data("""
      [{"id":{"rawValue":"00000000-0000-0000-0000-000000000001"},
        "key":"test","work":1,"dependencies":[]}]
      """.utf8)
    let graph = try JSONDecoder().decode(Graph.self, from: data)
    let node = try #require(graph.nodes.first)
    #expect(node.status == .pending)
    #expect(node.assignee == nil)
    #expect(graph.readyIDs == [node.id])
  }

  @Test func invalidSnapshotsCannotBypassDependenciesOrReservations() throws {
    var graph = Graph {
      Step(key: "a", work: 1)
      Step(key: "b", work: 2, assignee: "human")
    }
    let initial = graph.nodes
    let first = try graph.claim(initial[0].id, by: "agent")
    try graph.finish(first)
    _ = try graph.claim(initial[1].id, by: "human")
    let impossible = [initial[0], graph.nodes[1]]
    let data = try JSONEncoder().encode(impossible)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(Graph.self, from: data) }

    let snapshot = try JSONEncoder().encode(graph)
    var nodes = try #require(JSONSerialization.jsonObject(with: snapshot) as? [[String: Any]])
    nodes[1]["assignee"] = "someoneElse"
    let reassigned = try JSONSerialization.data(withJSONObject: nodes)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(Graph.self, from: reassigned) }

    // A saved count must never bypass the graph's actual prerequisites.
    let pending = try JSONEncoder().encode(initial)
    var stale = try #require(JSONSerialization.jsonObject(with: pending) as? [[String: Any]])
    stale[1]["completedDependencyCount"] = 1
    let restored = try JSONDecoder().decode(Graph.self, from: JSONSerialization.data(withJSONObject: stale))
    #expect(restored.readyIDs == [initial[0].id])
    #expect(restored.nodes == initial)
  }
}
