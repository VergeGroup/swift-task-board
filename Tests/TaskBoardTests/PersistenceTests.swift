import Foundation
import TaskBoard
import TaskGraph
import Testing

/// Tests app-owned storage, migrations and crash recovery without private board APIs.
@Suite(.timeLimit(.minutes(1)))
struct PersistenceTests {
  private enum Failure: Error { case offline, disk }

  /// Throws after saving a checkpoint unless migration supplied a later offset.
  private struct Transfer: PersistentTask {
    static let typeID = "transfer"
    var offset = 0
    mutating func perform(context: PersistentTaskContext<Self>) async throws {
      if offset == 0 {
        offset = 4
        try await context.save(self)
        throw Failure.offline
      }
      #expect(offset == 4)
      offset = 10
      try await context.save(self)
    }
  }

  private struct Publish: PersistentTask {
    static let typeID = "publish"
    func perform(context: PersistentTaskContext<Self>) async throws {}
  }

  private struct Interrupted: PersistentTask {
    static let typeID = "interrupted"
    var started = false
    mutating func perform(context: PersistentTaskContext<Self>) async throws {
      if started { return }
      started = true
      try await context.save(self)
      try await Task.sleep(for: .seconds(60))
    }
  }

  @Test func throwingAfterACheckpointRemovesTheFileRecord() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let schema = TaskSchema { Transfer.self }
    let board = try await TaskBoard.open(
      schema: schema, storage: .file(at: file), schemaMismatchPolicy: .discard)
    board.task(key: "upload", task: Transfer())
    await board.waitForAll()
    #expect(board.graph.isEmpty)
    #expect(try await TaskBoardStorage.file(at: file).load()?.tasks.isEmpty == true)
    try await board.shutdown()

    let restored = try await TaskBoard.open(
      schema: .empty, storage: .file(at: file), schemaMismatchPolicy: .preconditionFailure)
    #expect(restored.graph.isEmpty)
    try await restored.shutdown()
  }

  @Test func stopReleasesAnInterruptedWorkerAndRestoreUsesTheSavedValue() async throws {
    let schema = TaskSchema { Interrupted.self }
    let storage = TaskBoardStorage.inMemory()
    let board = try await TaskBoard.open(
      schema: schema, storage: storage, schemaMismatchPolicy: .discard)
    let id = TaskNodeID()
    board.task(id: id, key: "save", task: Interrupted())
    for await graph in board.graphs() {
      if case .persistent(let task) = graph[id]?.work,
        (task.value as? Interrupted)?.started == true { break }
    }
    let saved = try #require(try await storage.load())
    #expect(saved.tasks.first?.status == .pending)
    try await board.shutdown()
    let restored = try await TaskBoard.open(
      schema: schema, storage: storage, schemaMismatchPolicy: .discard)
    await restored.waitForAll()
    #expect(restored.graph[id] == nil)
    #expect(try await storage.load()?.tasks.isEmpty == true)
  }

  /// Simulates the version 1 wire format while using public APIs for the board.
  @Test func openingLegacyHistoryReleasesSuccessorsOfBothTerminalStates() async throws {
    let schema = TaskSchema { Publish.self }
    var plan = TaskBoard.Graph()
    let work = ExecutableTask.persistent(AnyPersistentTask(Publish()))
    let done = try plan.insert(key: "done", work: work, dependsOn: [])
    let failed = try plan.insert(key: "failed", work: work, dependsOn: [])
    let successor = try plan.insert(key: "successor", work: work, dependsOn: [failed])
    let descendant = try plan.insert(key: "descendant", work: work, dependsOn: [successor])
    let ready = try plan.insert(key: "ready", work: work, dependsOn: [done])
    let source = try TaskBoard(graph: plan, schema: schema)
    let cleanup = TaskNodeID()
    source.task(
      id: cleanup, key: "cleanup", mode: .waitForExisting(query: .key("successor")), task: Publish())

    try await source.flush()
    // Older writers stored terminal nodes and their original payloads.
    let data = try JSONEncoder().encode(source.snapshot())
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    json["version"] = 1
    var tasks = try #require(json["tasks"] as? [[String: Any]])
    for index in tasks.indices {
      // Older boards used false for explicit edges and true for submission waits.
      tasks[index]["waitsForTermination"] = (tasks[index]["key"] as? String) == "cleanup"
      let status: TaskStatus
      switch tasks[index]["key"] as? String {
      case "done": status = .completed(by: "old")
      case "failed": status = .failed("offline")
      default: continue
      }
      tasks[index]["status"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(status))
      var task = try #require(tasks[index]["task"] as? [String: Any])
      task["typeID"] = "removed-type"
      tasks[index]["task"] = task
    }
    json["tasks"] = tasks
    let legacy = try JSONDecoder().decode(
      TaskBoardSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
    let store = TaskBoardStorage.inMemory()
    try await store.save(legacy)
    let board = try await TaskBoard.open(
      schema: schema, storage: store, schemaMismatchPolicy: .preconditionFailure, runners: [])
    #expect(board.graph.readyIDs == [ready, successor])
    #expect(board.graph.count == 4)
    #expect(board.graph[descendant]?.dependencies == [successor])
    #expect(board.graph[cleanup]?.dependencies == [successor])
    #expect(try await store.load() == board.snapshot())
    #expect(try board.snapshot().tasks.allSatisfy(\.waitsForTermination))
    try await board.complete(successor, by: "editor")
    #expect(board.graph.readyIDs == [ready, descendant, cleanup])
  }

  @Test func startingADirectRestorationPersistsDroppedRecordsBeforeRunning() async throws {
    let schema = TaskSchema {
      Transfer.self
      Publish.self
    }
    let source = TaskBoard(schema: schema, runners: [])
    source.task(key: "obsolete", task: Transfer())
    let retained = TaskNodeID()
    source.task(id: retained, key: "current", task: Publish())
    try await source.flush()
    let store = Store()
    let board = try TaskBoard(
      restoring: source.snapshot(), schema: TaskSchema { Publish.self },
      storage: TaskBoardStorage(load: { nil }, save: { try await store.save($0) }),
      schemaMismatchPolicy: .discard)
    board.start()
    await board.waitForAll()
    #expect(await store.snapshots.map { $0.tasks.map(\.id) } == [[retained], []])
  }

  @Test func importingAGraphReleasesTerminalEdgesAndResumesInterruptedWork() throws {
    var plan = TaskBoard.Graph()
    let work = ExecutableTask.transient(AnyTransientTask {})
    let done = try plan.insert(key: "done", work: work, dependsOn: [])
    let failed = try plan.insert(key: "failed", work: work, dependsOn: [])
    let successor = try plan.insert(key: "successor", work: work, dependsOn: [failed])
    let interrupted = try plan.insert(key: "resume", work: work, dependsOn: [done])
    let doneClaim = try plan.claim(done, by: "old")
    try plan.finish(doneClaim)
    let failedClaim = try plan.claim(failed, by: "old")
    try plan.fail(failedClaim, message: "offline")
    _ = try plan.claim(interrupted, by: "old")

    let board = try TaskBoard(graph: plan)
    #expect(board.graph.nodes.map(\.id) == [successor, interrupted])
    #expect(board.graph.readyIDs == [successor, interrupted])
    #expect(plan.count == 4)
  }

  @Test func discardedAndTransientNodesForwardIncomingEdges() async throws {
    let feature = TaskSchema { Publish.self }
    let schema = TaskSchema {
      feature
      Transfer.self
    }
    let board = TaskBoard(schema: schema, runners: [])
    let a = TaskNodeID()
    board.task(id: a, key: "a", task: Publish())
    let b = TaskNodeID()
    board.task(id: b, key: "b", mode: .waitForExisting(query: .key("a"))) {}
    let c = TaskNodeID()
    board.task(
      id: c, key: "c", mode: .waitForExisting(query: .key("b")), task: Transfer())
    let d = TaskNodeID()
    board.task(
      id: d, key: "d", mode: .waitForExisting(query: .key("c")), assignee: "me", task: Publish())
    try await board.flush()
    let snapshot = try board.snapshot()
    #expect(snapshot.tasks.map(\.id) == [a, c, d])
    #expect(snapshot.tasks[1].dependencies == [a])
    #expect(board.graph[b] != nil)

    let diagnostics = AsyncStream.makeStream(of: TaskRestorationFailure.self)
    let restored = try TaskBoard(
      restoring: snapshot, schema: feature, schemaMismatchPolicy: .discard
    ) { failure in diagnostics.continuation.yield(failure) }
    diagnostics.continuation.finish()
    var failures: [TaskNodeID] = []
    for await failure in diagnostics.stream { failures.append(failure.taskID) }
    #expect(failures == [c])
    #expect(restored.graph[d]?.dependencies == [a])
    #expect(restored.graph[d]?.assignee == "me")
    #expect(restored.graph.readyIDs == [a])
    restored.start()
    for await graph in restored.graphs() {
      if graph[d]?.isReady == true { break }
    }
    try await restored.complete(d, by: "me")
  }

  @Test func migrationDecodesEveryRecordBeforeStart() async throws {
    let board = TaskBoard(schema: TaskSchema { Transfer.self }, runners: [])
    let id = TaskNodeID()
    board.task(id: id, key: "upload", task: Transfer())
    try await board.flush()
    let snapshot = try board.snapshot()
    let migrated = TaskSchema(Transfer.self) { encoded in
      #expect(encoded.version == 1)
      return Transfer(offset: 4)
    }
    let restored = try TaskBoard(
      restoring: snapshot, schema: migrated, schemaMismatchPolicy: .preconditionFailure)
    let migratedTask = try #require(try restored.snapshot().tasks.first)
    #expect(try JSONDecoder().decode(Transfer.self, from: migratedTask.task.payload).offset == 4)
    restored.start()
    await restored.waitForAll()
    #expect(restored.graph[id] == nil)
  }

  @Test func unregisteredTaskIsRejectedButExplicitOptOutRunsWithoutStorage() async throws {
    let board = TaskBoard()
    await #expect(throws: TaskBoardError.unregisteredType("transfer")) {
      try await board.task(key: "upload", task: Transfer()).value
    }
    #expect(board.graph.isEmpty)
    let id = TaskNodeID()
    board.task(id: id, key: "upload", task: AnyTransientTask(Transfer()))
    await board.waitForAll()
    #expect(board.graph[id] == nil)
    #expect(try board.snapshot().tasks.isEmpty)
  }

  /// Detects overlapping writes and allows one chosen write to fail.
  private actor Store {
    var snapshots: [TaskBoardSnapshot] = []
    var writing = false
    var failOnWrite: Int?
    init(failOnWrite: Int? = nil) { self.failOnWrite = failOnWrite }
    func save(_ snapshot: TaskBoardSnapshot) async throws {
      #expect(!writing)
      writing = true
      defer { writing = false }
      await Task.yield()
      if snapshots.count + 1 == failOnWrite {
        failOnWrite = nil
        throw Failure.disk
      }
      snapshots.append(snapshot)
    }
  }

  @Test func concurrentRegistrationsUseOneOrderedWriter() async throws {
    let store = Store()
    let board = try await TaskBoard.open(
      schema: TaskSchema { Publish.self },
      storage: TaskBoardStorage(load: { nil }, save: { try await store.save($0) }),
      schemaMismatchPolicy: .discard, runners: [])
    await withTaskGroup(of: Void.self) { group in
      for i in 1...24 {
        group.addTask { board.task(key: "\(i)", task: Publish()) }
      }
      await group.waitForAll()
    }
    board.task(key: "transient") {}
    try await board.flush()
    #expect(await store.snapshots.map { $0.tasks.count } == Array(1...24))
  }

  @Test func retryingTheSaveRunsTheOriginalRegistrationOnce() async throws {
    actor Log {
      var attempts: [TaskNodeID] = []
      func record(_ id: TaskNodeID) { attempts.append(id) }
    }
    struct Receipt: PersistentTask {
      typealias Dependencies = Log
      static let typeID = "receipt"
      func perform(context: PersistentTaskContext<Self>) async throws {
        await context.dependencies.record(context.taskID)
      }
    }
    let log = Log()
    let saving = Gate()
    let resume = Gate()
    let store = Store(failOnWrite: 1)
    let board = try await TaskBoard.open(
      schema: TaskSchema { Receipt.self },
      storage: TaskBoardStorage(load: { nil }) { snapshot in
        await saving.open()
        await resume.wait()
        try await store.save(snapshot)
      },
      schemaMismatchPolicy: .discard, runners: [.init(id: "runner") { log }])
    let id = TaskNodeID()
    board.task(id: id, key: "receipt", task: Receipt())
    await saving.wait()
    #expect(board.graph[id]?.status == .pending)
    let transient = board.task(key: "refresh") { 1 }
    #expect(try await transient.value == 1)
    #expect(await log.attempts.isEmpty)
    await resume.open()
    try await board.flush()
    await board.waitForAll()
    #expect(await log.attempts == [id])
    #expect(await store.snapshots.map { $0.tasks.map(\.id) } == [[id], []])
    #expect(board.storageError == nil)
  }

  @Test func rejectedSaveKeepsTheRegisteredIDAndDefersExecution() async throws {
    let board = try await TaskBoard.open(
      schema: TaskSchema { Publish.self },
      storage: TaskBoardStorage(load: { nil }, save: { _ in throw Failure.disk }),
      schemaMismatchPolicy: .discard)
    let id = TaskNodeID()
    board.task(id: id, key: "publish", task: Publish())
    await #expect(throws: Failure.disk) { try await board.flush() }
    #expect(board.graph[id]?.status == .pending)
    #expect(board.storageError != nil)
    #expect(try board.snapshot().tasks.map(\.id) == [id])
  }

  @Test func finalSaveFailureCanFlushAnEmptyBoardWithoutReplayingWork() async throws {
    let store = Store(failOnWrite: 2)
    let board = try await TaskBoard.open(
      schema: TaskSchema { Publish.self },
      storage: TaskBoardStorage(load: { nil }, save: { try await store.save($0) }),
      schemaMismatchPolicy: .discard)
    board.task(key: "post", task: Publish())
    await board.waitForAll()
    #expect(board.storageError != nil)
    #expect(board.graph.isEmpty)
    #expect(try board.snapshot().tasks.isEmpty)
    #expect(await store.snapshots.last?.tasks.count == 1)
    try await board.flush()
    #expect(board.storageError == nil)
    #expect(await store.snapshots.map { $0.tasks.count } == [1, 0])
  }

  @Test func completionSaveFailurePausesSuccessorsUntilFlush() async throws {
    let store = Store(failOnWrite: 3)
    let board = try await TaskBoard.open(
      schema: TaskSchema { Publish.self },
      storage: TaskBoardStorage(load: { nil }, save: { try await store.save($0) }),
      schemaMismatchPolicy: .discard)
    await board.stop()
    let a = TaskNodeID()
    board.task(id: a, key: "a", task: Publish())
    let b = TaskNodeID()
    board.task(id: b, key: "a", mode: .waitForExisting, task: Publish())
    try await board.flush()
    board.start()
    for await graph in board.graphs() {
      if graph[a] == nil { break }
    }
    // The graph can advance before the storage callback reports failure.
    await board.unregister(TaskBoard.standardRunner.id)
    #expect(board.storageError != nil)
    #expect(board.graph[b]?.status == .pending)
    board.register(TaskBoard.standardRunner)
    try await board.flush()
    await board.waitForAll()
    #expect(board.graph[b] == nil)
    #expect(board.storageError == nil)
  }

  @Test func failedSaveKeepsTheReplacementAndRetiresTheOldClaim() async throws {
    let store = Store(failOnWrite: 3)
    let board = try await TaskBoard.open(
      schema: TaskSchema { Interrupted.self },
      storage: TaskBoardStorage(load: { nil }, save: { try await store.save($0) }),
      schemaMismatchPolicy: .discard)
    let id = TaskNodeID()
    board.task(id: id, key: "a", task: Interrupted())
    for await graph in board.graphs() {
      if case .persistent(let task) = graph[id]?.work,
        (task.value as? Interrupted)?.started == true { break }
    }
    let newID = TaskNodeID()
    board.task(
      id: newID, key: "a", mode: .cancelExisting, assignee: "editor", task: Interrupted())
    for await graph in board.graphs() where graph[id] == nil { break }
    await board.unregister(TaskBoard.standardRunner.id)
    #expect(board.storageError != nil)
    #expect(board.graph.nodes.map(\.id) == [newID])
    #expect(try board.snapshot().tasks.map(\.id) == [newID])
    #expect(await store.snapshots.last?.tasks.first?.id == id)
    try await board.shutdown()
    #expect(try board.snapshot() == (await store.snapshots.last))
    await #expect(throws: TaskBoardError.closed) { try await board.flush() }
    var iterator = board.graphs().makeAsyncIterator()
    #expect(await iterator.next()?[newID]?.status == .pending)
    #expect(await iterator.next() == nil)
  }

  @Test func restoredSubmissionAdvancesEvenWhenPredecessorFails() async throws {
    let schema = TaskSchema {
      Transfer.self
      Publish.self
    }
    let board = TaskBoard(schema: schema, runners: [])
    let first = TaskNodeID()
    board.task(id: first, key: "send", task: Transfer())
    let second = TaskNodeID()
    board.task(
      id: second, key: "send", mode: .waitForExisting, assignee: "editor", task: Publish())
    try await board.flush()
    let restored = try TaskBoard(
      restoring: board.snapshot(), schema: schema, schemaMismatchPolicy: .discard)
    restored.start()
    for await graph in restored.graphs() where graph[first] == nil { break }
    #expect(restored.graph.readyIDs == [second])
    try await restored.complete(second, by: "editor")
    #expect(try restored.snapshot().tasks.isEmpty)
  }
}
