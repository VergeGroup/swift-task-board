import Foundation
import TaskBoard
import TaskGraph
import Testing

/// Verifies dependency matching through the public API, including restored work.
@Suite(.timeLimit(.minutes(1)))
struct RunnerDependenciesTests {
  /// A process-local service that cannot be encoded into a task.
  private actor Log {
    let checkpoint = Gate()
    var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
  }

  /// Suspends after saving the first page so the board can interrupt the attempt.
  private struct Upload: PersistentTask {
    static let typeID = "upload"

    struct Dependencies: Sendable {
      let log: Log
      let session: String
    }

    var page = 0

    mutating func perform(context: PersistentTaskContext<Self>) async throws {
      let services = context.dependencies
      await services.log.append("\(context.runnerID.rawValue):\(services.session):\(page)")
      if page == 0 {
        page += 1
        try await context.save(self)
        await services.log.checkpoint.open()
        try await Task.sleep(for: .seconds(60))
      }
    }
  }

  /// Uses the same environment as Upload without registering a schema.
  private struct Refresh: TransientTask {
    typealias Dependencies = Upload.Dependencies

    func perform(context: TransientTaskContext<Self>) async throws {
      await context.dependencies.log.append("refresh:\(context.dependencies.session)")
    }
  }

  /// Has the same shape as Upload.Dependencies but a distinct type identity.
  private struct Other: Sendable {
    let log: Log
    let session: String
  }

  @Test func exactTypesAreResolvedBeforeClaimingAndVoidIsAlwaysAvailable() async throws {
    let log = Log()
    let other = TaskRunner(id: "other") {
      Other(log: log, session: "unrelated")
    }
    #expect(other.dependencies.contains(Void.self))
    #expect(other.dependencies.contains(Other.self))
    #expect(!other.dependencies.contains(Upload.Dependencies.self))

    let board = TaskBoard(runners: [other])
    let refresh = TaskNodeID()
    board.task(id: refresh, key: "refresh", task: Refresh())
    let report = TaskNodeID()
    board.task(id: report, key: "report", dependencies: Log.self) { log in
      await log.append("report")
    }
    let plain = board.task(key: "plain") { context in context.runnerID }
    #expect(try await plain.value == "other")
    #expect(board.graph[refresh]?.status == .pending)
    #expect(board.graph[report]?.status == .pending)
    #expect(await log.entries.isEmpty)

    let runner = TaskRunner(id: "app", maxConcurrentTasks: 2) {
      Upload.Dependencies(log: log, session: "new")
      log
    }
    #expect(runner.dependencies.resolve(Upload.Dependencies.self)?.session == "new")
    #expect(runner.dependencies.resolve(Log.self) === log)
    #expect(board.register(runner))
    await board.waitForAll()
    #expect(board.graph[refresh] == nil)
    #expect(board.graph[report] == nil)
    #expect(await log.entries.sorted() == ["refresh:new", "report"])
  }

  @Test func reservationAndQueryMustBothMatchTheProvidingRunner() async throws {
    let log = Log()
    let dependencies = Upload.Dependencies(log: log, session: "session")
    let board = TaskBoard()
    let id = TaskNodeID()
    board.task(
      id: id, key: "refresh", assignee: "selected", task: AnyTransientTask(Refresh()))
    let selected = TaskRunner(id: "selected") { dependencies }
    board.register(TaskRunner(id: "other") { dependencies })
    board.register(selected, matching: .key("different"))
    try await board.flush()
    #expect(board.graph[id]?.status == .pending)
    #expect(!board.register(selected))
    await board.unregister(selected.id)
    #expect(board.register(selected, matching: .key("refresh")))
    await board.waitForAll()
    #expect(board.graph[id] == nil)
    #expect(await log.entries == ["refresh:session"])
  }

  @Test func explicitPlanWaitsForTheEnvironmentAfterItsPrerequisitesSucceed() async throws {
    let log = Log()
    let plan = TaskBoard.Graph {
      Step(key: "review", work: .transient(AnyTransientTask {}), assignee: "editor")
      Step(key: "publish", work: .transient(AnyTransientTask(dependencies: Log.self) {
        await $0.append("publish")
      }))
    }
    let board = try TaskBoard(graph: plan)
    board.start()
    let ids = plan.nodes.map(\.id)
    try await board.complete(ids[0], by: "editor")
    #expect(board.graph.readyIDs == [ids[1]])
    board.register(TaskRunner(id: "publisher") { log })
    await board.waitForAll()
    #expect(board.graph[ids[1]] == nil)
    #expect(await log.entries == ["publish"])
  }

  @Test func restoredCheckpointUsesTheNextRunnersServices() async throws {
    let storage = TaskBoardStorage.inMemory()
    let schema = TaskSchema { Upload.self }
    let original = try await TaskBoard.open(
      schema: schema, storage: storage, schemaMismatchPolicy: .discard)
    let id = TaskNodeID()
    original.task(id: id, key: "upload", task: Upload())
    try await original.flush()
    #expect(original.graph[id]?.status == .pending)
    let first = Log()
    original.register(TaskRunner(id: "first") {
      Upload.Dependencies(log: first, session: "old-secret")
    })
    await first.checkpoint.wait()
    try await original.shutdown()

    let snapshot = try #require(try await storage.load())
    let record = try #require(snapshot.tasks.first)
    #expect(record.status == .pending)
    #expect(try JSONDecoder().decode(Upload.self, from: record.task.payload).page == 1)
    #expect(!String(decoding: record.task.payload, as: UTF8.self).contains("old-secret"))

    let restored = try await TaskBoard.open(
      schema: schema, storage: storage, schemaMismatchPolicy: .preconditionFailure)
    #expect(restored.graph[id]?.status == .pending)
    let second = Log()
    restored.register(TaskRunner(id: "second") {
      Upload.Dependencies(log: second, session: "new-secret")
    })
    await restored.waitForAll()
    #expect(restored.graph[id] == nil)
    #expect(await first.entries == ["first:old-secret:0"])
    #expect(await second.entries == ["second:new-secret:1"])
    try await restored.shutdown()
  }

  @Test func transientOptOutKeepsRequirementsAndRebindsItsInMemoryCheckpoint() async throws {
    let log = Log()
    let board = TaskBoard()
    let id = TaskNodeID()
    let upload = board.task(id: id, key: "upload", task: AnyTransientTask(Upload()))
    try await board.flush()
    #expect(board.graph[id]?.status == .pending)
    board.register(TaskRunner(id: "worker") {
      Upload.Dependencies(log: log, session: "v1")
    })
    await log.checkpoint.wait()
    await board.stop()
    #expect(try board.snapshot().tasks.isEmpty)
    await board.unregister("worker")
    #expect(board.graph[id]?.status == .pending)
    board.register(TaskRunner(id: "worker") {
      Upload.Dependencies(log: log, session: "v2")
    })
    board.start()
    try await upload.value
    await board.waitForAll()
    #expect(board.graph[id] == nil)
    #expect(await log.entries == ["worker:v1:0", "worker:v2:1"])
    #expect(try board.snapshot().tasks.isEmpty)
  }

  @Test func retainingAGraphAfterUnregisterDoesNotKeepTheRuntimeServiceAlive() async throws {
    let board = TaskBoard(schema: TaskSchema { Upload.self })
    weak var service: Log?
    do {
      let log = Log()
      service = log
      board.register(TaskRunner(id: "local") {
        Upload.Dependencies(log: log, session: "temporary")
      })
    }
    let id = TaskNodeID()
    board.task(id: id, key: "upload", task: Upload())
    await service?.checkpoint.wait()
    await board.stop()
    let retained = board.graph
    #expect(service != nil)
    await board.unregister("local")

    // Publication can precede the final return from the worker's Swift task.
    let deadline = ContinuousClock.now + .seconds(5)
    while service != nil {
      try #require(ContinuousClock.now < deadline)
      await Task.yield()
    }
    #expect(retained[id]?.status == .pending)
    #expect(try board.snapshot().tasks.first?.id == id)
  }
}
