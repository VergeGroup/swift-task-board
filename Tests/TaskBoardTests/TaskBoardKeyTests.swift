import Foundation
import TaskBoard
import TaskGraph
import Testing

/// Exercises typed and string callers against the same board and durable records.
@Suite(.timeLimit(.minutes(1)))
struct TaskBoardKeyTests {
  private struct Upload: PersistentTask {
    static let typeID = "recording/upload"
    func perform(context: PersistentTaskContext<Self>) async throws {}
  }

  private struct Refresh: TransientTask {
    func perform(context: TransientTaskContext<Self>) async throws {}
  }

  @Test func stringAndTypedSubmissionsShareSynchronousCancellation() async throws {
    let board = TaskBoard(runners: [])
    let name = Upload.typeID
    let first = board.task(key: name) {}
    let nested = board.task(key: TaskKey("recording").appending("upload")) {}
    #expect(board.isRunning(key: .type(Upload.self)))
    let replacement = board.task(key: .type(Upload.self), mode: .cancelExisting) {}
    #expect(first.isCancelled)
    #expect(!nested.isCancelled)
    #expect(board.isRunning(key: name))
    let cancel = board.cancel(key: name)
    #expect(replacement.isCancelled)
    try await cancel.value
    #expect(!board.isRunning(key: name))
    #expect(board.count(query: .descendants(of: "recording")) == 1)
    try await board.cancel(query: .descendants(of: "recording")).value
    #expect(nested.isCancelled)
  }

  @Test @MainActor func stringOverloadsForwardIdentityIsolationAndDependencies() async throws {
    let board = TaskBoard(schema: TaskSchema { Upload.self }, runners: [.init(id: "runner") { 42 }])
    let name = Upload.typeID
    let id = TaskNodeID()
    let result = board.task(id: id, key: name, assignee: "runner") { context in
      MainActor.assertIsolated()
      return context.taskID
    }
    #expect(try await result.value == id)
    let answer = board.task(key: name, dependencies: Int.self) { $0 }
    #expect(try await answer.value == 42)
    try await board.task(key: name, task: Refresh()).value
    try await board.task(key: name, task: AnyTransientTask(Refresh())).value
    try await board.task(key: name, task: Upload()).value
    try await board.task(key: .unique(), task: Refresh()).value
  }

  @Test func standaloneStepsStillInferStringKeys() {
    let name = Upload.typeID
    let step = Step(key: name, work: 1)
    let graph = TaskGraph<String, Int> { step }
    #expect(graph.nodes.first?.key == name)
  }

  @Test func plansAndCustomModesSeeTypedKeys() async throws {
    let name = Upload.typeID
    let work = ExecutableTask.transient(AnyTransientTask {})
    var plan = TaskBoard.Graph { Step(key: name, work: work) }
    let second = try plan.insert(key: name, work: work, dependsOn: .key(name))
    let board = try TaskBoard(graph: plan)
    #expect(board.graph[second]?.key == .type(Upload.self))
    #expect(board.count(query: .key(.type(Upload.self))) == 2)
    let child = TaskKey.type(Upload.self).appending("42")
    let mode = TaskBoard.Mode { submission in
      #expect(submission.key.parent == .type(Upload.self))
      submission.waitFor(query: .key(name))
      submission.enqueue()
    }
    let job = board.task(key: child, mode: mode) {}
    try await board.flush()
    #expect(board.graph.nodes.last?.dependencies.count == 2)
    board.start()
    try await job.value
  }

  @Test func restorationKeepsLiteralAndHierarchicalKeysDistinct() async throws {
    let schema = TaskSchema { Upload.self }
    let board = TaskBoard(schema: schema, runners: [])
    let root = TaskKey.type(Upload.self)
    let child = root.appending("a/b~")
    let literal = "recording/upload/a/b~"
    board.task(key: child, task: Upload())
    board.task(key: literal, task: Upload())
    try await board.flush()
    let data = try JSONEncoder().encode(board.snapshot())
    let snapshot = try JSONDecoder().decode(TaskBoardSnapshot.self, from: data)
    #expect(snapshot.version == 2)
    let restored = try TaskBoard(restoring: snapshot, schema: schema, schemaMismatchPolicy: .discard)
    #expect(restored.isRunning(key: child))
    #expect(restored.count(query: .key(literal)) == 1)
    try await restored.cancel(query: .descendants(of: root)).value
    #expect(!restored.isRunning(key: child))
    #expect(restored.isRunning(key: literal))
  }

  @Test func legacyStringsAreNeverParsedAsPathsOrEscapes() async throws {
    let schema = TaskSchema { Upload.self }
    let name = "recording/42~1~"
    let source = TaskBoard(schema: schema, runners: [])
    let id = TaskNodeID()
    source.task(id: id, key: name, task: Upload())
    try await source.flush()
    let data = try JSONEncoder().encode(source.snapshot())
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    var tasks = try #require(json["tasks"] as? [[String: Any]])
    tasks[0]["key"] = name
    json["tasks"] = tasks

    func snapshot(version: Int) throws -> TaskBoardSnapshot {
      var copy = json
      copy["version"] = version
      return try JSONDecoder().decode(TaskBoardSnapshot.self, from: JSONSerialization.data(withJSONObject: copy))
    }

    let store = TaskBoardStorage.inMemory()
    try await store.save(snapshot(version: 1))
    let board = try await TaskBoard.open(
      schema: schema, storage: store, schemaMismatchPolicy: .discard, runners: [])
    #expect(board.graph[id]?.key == TaskKey(name))
    #expect(board.count(query: .descendants(of: "recording")) == 0)
    try await board.flush()
    let upgraded = try #require(try await store.load())
    #expect(upgraded.version == 2)
    try await board.shutdown()
    let restored = try TaskBoard(restoring: upgraded, schema: schema, schemaMismatchPolicy: .discard)
    #expect(restored.isRunning(key: name))
    try await restored.cancel(key: name).value
    #expect(restored.graph.isEmpty)
    #expect(throws: TaskBoardError.invalidSnapshotKey(id)) {
      try TaskBoard(restoring: snapshot(version: 2), schema: schema, schemaMismatchPolicy: .discard)
    }
  }
}
