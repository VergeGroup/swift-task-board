import Foundation
import TaskGraph
import Testing

/// Verifies that selections work on graph values independently of a board.
@Suite struct TaskGraphQueryTests {
  private typealias Graph = TaskGraph<String, Int>

  @Test func selectionsPreserveOrderAndDistinguishReservationsFromClaims() throws {
    var graph = Graph()
    let first = try graph.insert(key: "upload", work: 1, dependsOn: [])
    let removed = try graph.insert(key: "upload", work: 2, dependsOn: [])
    let review = try graph.insert(key: "review", work: 3, dependsOn: [], assignee: "me")
    let last = try graph.insert(key: "upload", work: 4, dependsOn: [review])
    try graph.cancel(removed)
    let claim = try graph.claim(first, by: "worker")

    let uploads = Graph.Query.key("upload")
    #expect(graph.nodes(matching: uploads).map(\.id) == [first, last])
    #expect(graph.ids(matching: .allOf(uploads, .pending)) == [last])
    #expect(graph.ids(matching: .allOf(.assigned(to: "me"), .ready)) == [review])
    #expect(graph.ids(matching: .allOf(.assigned(to: nil), .running)) == [first])
    #expect(graph.count(matching: .anyOf(uploads, .matching { $0.work > 2 })) == 3)
    #expect(!graph.contains(matching: .failed))
    try graph.fail(claim, message: "offline")
    #expect(graph.ids(matching: .failed) == [first])
    try graph.retry(first)
    let retry = try graph.claim(first, by: "worker")
    try graph.finish(retry)
    #expect(graph.ids(matching: .completed) == [first])
  }

  @Test func onlyResolvedEdgesSurviveSerialization() throws {
    var graph = Graph()
    let a = try graph.insert(key: "upload", work: 1, dependsOn: .all)
    let b = try graph.insert(key: "review", work: 2, dependsOn: .key("missing"))
    let publish = try graph.insert(
      key: "publish", work: 3, dependsOn: .anyOf(.key("upload"), .matching { $0.work == 2 })
    )
    let later = try graph.insert(key: "upload", work: 4, dependsOn: [])
    try graph.update(b, work: 5)
    let data = try JSONEncoder().encode(graph)
    let copy = try JSONDecoder().decode(Graph.self, from: data)
    #expect(copy == graph)
    #expect(copy[publish]?.dependencies == [a, b])
    #expect(copy.readyIDs == [a, b, later])
  }

  @Test func replacingDependenciesExcludesSelfAndRejectsCyclesAtomically() throws {
    var graph = Graph()
    let a = try graph.insert(key: "a", work: 1, dependsOn: [])
    let b = try graph.insert(key: "b", work: 2, dependsOn: [])
    try graph.setDependencies(.all, for: b)
    #expect(graph[b]?.dependencies == [a])
    let before = graph
    #expect(throws: TaskGraphError.cyclicDependency(a)) {
      try graph.setDependencies(.key("b"), for: a)
    }
    #expect(graph == before)
    try graph.setDependencies(.key("missing"), for: b)
    #expect(graph.readyIDs == [a, b])
  }
}
