import TaskBoard
import TaskGraph
import Testing

/// Exercises scheduling through the public submission API, without an external worker loop.
@Suite(.timeLimit(.minutes(1)))
struct ExecutionTests {
  private enum Failure: Error { case offline }

  /// Holds individual operations across suspension and records their actual effects.
  private actor Trace {
    var events: [String] = []
    var waiting: [String: CheckedContinuation<Void, Never>] = [:]

    func record(_ event: String) { events.append(event) }
    func hold(_ name: String) async {
      events.append(name)
      await withCheckedContinuation { waiting[name] = $0 }
    }
    func resume(_ name: String) { waiting.removeValue(forKey: name)?.resume() }
    func resumeAll() {
      for waiter in waiting.values { waiter.resume() }
      waiting.removeAll()
    }
  }

  /// A single type limit must cover every key and every eligible runner.
  private struct Limited: TransientTask {
    static let maxConcurrentTasks = 2
    typealias Dependencies = Trace
    let name: String
    func perform(context: TransientTaskContext<Self>) async throws {
      await context.dependencies.hold(name)
    }
  }

  private func eventually(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await condition()) {
      try #require(ContinuousClock.now < deadline)
      await Task.yield()
    }
  }

  @Test func acrossKeysAndRunners() async throws {
    let trace = Trace()
    let board = TaskBoard(runners: [
      TaskRunner(id: "a") { trace },
      TaskRunner(id: "b") { trace },
      TaskRunner(id: "c") { trace },
    ])
    for i in 1...3 {
      board.task(key: "\(i)", task: Limited(name: "\(i)"))
    }
    try await board.flush()
    try await eventually { await trace.waiting.count == 2 }
    #expect(board.graph.count(matching: .running) == 2)
    #expect(board.graph.count(matching: .ready) == 1)
    // Independent submissions can become ready together in any order.
    let running = try #require(await trace.waiting.keys.first)
    await trace.resume(running)
    try await eventually { await trace.events.count == 3 }
    await trace.resumeAll()
    await board.waitForAll()
    #expect(await trace.events.sorted() == ["1", "2", "3"])
    #expect(board.graph.isEmpty)
  }

  @Test func submissionOrderSurvivesFailureAndRejectsBusyWork() async throws {
    let trace = Trace()
    let board = TaskBoard()
    let first = TaskNodeID()
    board.task(id: first, key: "upload") {
      await trace.hold("first")
      throw Failure.offline
    }
    try await eventually { await trace.waiting["first"] != nil }
    let next = TaskNodeID()
    board.task(id: next, key: "export", mode: .waitForExisting(query: .key("upload"))) {
      await trace.record("export")
    }
    try await board.flush()
    #expect(board.graph[next]?.dependencies == [first])
    await #expect(throws: CancellationError.self) {
      try await board.task(key: "export", mode: .discardIfBusy) { Issue.record("duplicate") }.value
    }
    let later = TaskNodeID()
    board.task(id: later, key: "upload") { await trace.hold("later") }
    try await eventually { await trace.waiting["later"] != nil }
    await trace.resume("first")
    try await eventually { board.graph[next] == nil }
    #expect(board.graph[later] != nil)
    #expect(board.graph[first] == nil)
    await trace.resume("later")
    await board.waitForAll()
    #expect(await trace.events == ["first", "later", "export"])
  }

  @Test func cancellationWaitsForCleanupAndSkipsQueuedWork() async throws {
    let trace = Trace()
    let board = TaskBoard()
    let active = TaskNodeID()
    board.task(id: active, key: "a") {
      await trace.hold("active")
      try Task.checkCancellation()
    }
    try await eventually { await trace.waiting["active"] != nil }
    let pending = TaskNodeID()
    board.task(id: pending, key: "a", mode: .waitForExisting) {
      Issue.record("Cancelled before invocation")
    }
    let after = TaskNodeID()
    board.task(id: after, key: "b", mode: .waitForExisting(query: .key("a"))) {
      await trace.record("after")
    }
    board.task(key: "a", mode: .cancelExisting) { await trace.record("replacement") }
    try await eventually { await trace.events.contains("replacement") }
    #expect(board.graph[pending] == nil)
    #expect(board.graph[after]?.isReady == false)
    await trace.resume("active")
    await board.waitForAll()
    #expect(board.graph[active] == nil)
    #expect(await trace.events == ["active", "replacement", "after"])
  }

  @Test func aFailedPredecessorReleasesOnlyItsOwnEdge() async throws {
    let trace = Trace()
    var plan = TaskBoard.Graph()
    let first = try plan.insert(
      key: "first", work: .transient(AnyTransientTask { throw Failure.offline }), dependsOn: [])
    let gate = try plan.insert(
      key: "gate", work: .transient(AnyTransientTask {}), dependsOn: [], assignee: "editor")
    let join = try plan.insert(
      key: "join", work: .transient(AnyTransientTask { await trace.record("join") }),
      dependsOn: [first, gate])
    let last = try plan.insert(
      key: "last", work: .transient(AnyTransientTask { await trace.record("last") }),
      dependsOn: [first, join])
    let board = try TaskBoard(graph: plan)
    let waiter = board.task(key: "waiter", mode: .waitForExisting(query: .key("first"))) { 42 }
    board.start()
    #expect(try await waiter.value == 42)
    #expect(board.graph[first] == nil)
    #expect(board.graph[join]?.dependencies == [gate])
    #expect(board.graph[last]?.dependencies == [join])
    #expect(await trace.events.isEmpty)

    try await board.complete(gate, by: "editor")
    await board.waitForAll()
    #expect(await trace.events == ["join", "last"])
    #expect(board.graph.isEmpty)
  }

  @Test(arguments: [false, true])
  func onlyTerminalCancellationReleasesTheNextStep(stopBoard: Bool) async throws {
    let started = Gate()
    let cleaning = Gate()
    let release = Gate()
    let trace = Trace()
    var plan = TaskBoard.Graph()
    let first = try plan.insert(key: "first", work: .transient(AnyTransientTask {
      await started.open()
      do {
        try await Task.sleep(for: .seconds(60))
      } catch {
        await cleaning.open()
        await release.wait()
        throw error
      }
    }), dependsOn: [])
    let next = try plan.insert(
      key: "next", work: .transient(AnyTransientTask { await trace.record("next") }),
      dependsOn: [first])
    let board = try TaskBoard(graph: plan)
    board.start()
    await started.wait()
    let interrupt = Task {
      if stopBoard { await board.stop() }
      else { try await board.cancel(first).value }
    }
    await cleaning.wait()
    try await board.flush()
    #expect(board.graph[next]?.dependencies == [first])
    #expect(await trace.events.isEmpty)
    await release.open()
    try await interrupt.value
    if stopBoard {
      #expect(board.graph[first]?.status == .pending)
      try await board.flush()
    #expect(board.graph[next]?.dependencies == [first])
      try await board.complete(first, by: "editor")
      board.start()
    }
    await board.waitForAll()
    #expect(await trace.events == ["next"])
    #expect(board.graph.isEmpty)
  }

  @Test func manualSuccessRemovesThePrerequisiteAndStartsItsSuccessor() async throws {
    var graph = TaskBoard.Graph()
    let trace = Trace()
    let draft = try graph.insert(
      key: "draft", work: .transient(AnyTransientTask {}), dependsOn: [], assignee: "editor")
    try graph.insert(
      key: "publish", work: .transient(AnyTransientTask { await trace.record("published") }),
      dependsOn: [draft])
    let board = try TaskBoard(graph: graph)
    board.start()
    await #expect(throws: TaskGraphError.assignedToAnotherRunner(draft)) {
      try await board.complete(draft, by: "other")
    }
    try await board.complete(draft, by: "editor")
    await board.waitForAll()
    #expect(await trace.events == ["published"])
    #expect(board.graph.isEmpty)
  }

  @Test func customModeAndRunnerFilterWorkAfterStop() async throws {
    let board = TaskBoard(runners: [])
    let trace = Trace()
    board.register(.init(id: "bot"), matching: .key("auto"))
    await board.stop()
    let manual = TaskNodeID()
    board.task(id: manual, key: "manual") { Issue.record("Should remain pending") }
    let mode = TaskBoard.Mode { submission in
      submission.waitFor(query: .key("manual"))
      submission.enqueue()
    }
    let auto = TaskNodeID()
    board.task(id: auto, key: "auto", mode: mode) { await trace.record("auto") }
    board.start()
    try await board.flush()
    #expect(board.graph[auto]?.dependencies == [manual])
    try await board.cancel(manual).value
    await board.waitForAll()
    #expect(await trace.events == ["auto"])
    try await board.shutdown()
    await #expect(throws: TaskBoardError.closed) { try await board.task(key: "late") {}.value }
  }

  @Test func drainWaitsForEveryAttemptAndLeavesOtherRunnersAvailable() async throws {
    let trace = Trace()
    let runner = TaskRunner(id: "primary", maxConcurrentTasks: 2) { trace }
    let board = TaskBoard(runners: [runner])
    #expect(board.runnerStatus(runner.id) == .active)
    let first = TaskNodeID()
    board.task(id: first, key: "one", dependencies: Trace.self) { trace in
      await trace.hold("one")
      try Task.checkCancellation()
    }
    let second = TaskNodeID()
    board.task(id: second, key: "two", dependencies: Trace.self) { trace in
      await trace.hold("two")
      try Task.checkCancellation()
      throw Failure.offline
    }
    try await eventually { await trace.waiting.count == 2 }
    let queued = TaskNodeID()
    board.task(id: queued, key: "queued", dependencies: Trace.self) { trace in
      await trace.record("queued")
    }
    try await board.flush()
    #expect(board.graph[queued]?.status == .pending)

    let drain = Task { await board.unregister(runner.id) }
    try await eventually { board.runnerStatus(runner.id) == .draining }
    #expect(!board.register(.init(id: runner.id)))
    let joined = Task {
      await board.unregister(runner.id)
      #expect(board.graph[second] == nil)
    }
    drain.cancel()
    await trace.resume("one")
    try await eventually { board.graph[first] == nil }
    #expect(board.graph[queued]?.status == .pending)
    #expect(board.runnerStatus(runner.id) == .draining)
    #expect(board.count(query: .running) == 1)

    let reserved = TaskNodeID()
    board.task(id: reserved, key: "reserved", assignee: runner.id) {}
    board.register(TaskRunner(id: "secondary") { trace })
    try await eventually { board.graph[queued] == nil }
    #expect(board.graph[reserved]?.status == .pending)
    await trace.resume("two")
    await drain.value
    await joined.value
    #expect(board.runnerStatus(runner.id) == nil)
    #expect(board.graph[second] == nil)
    #expect(board.graph[reserved]?.status == .pending)
    #expect(board.register(runner))
    await board.waitForAll()
    #expect(board.graph[reserved] == nil)
    #expect(await trace.events.sorted() == ["one", "queued", "two"])
  }

  @Test func explicitCancellationStillWaitsForWorkerCleanupDuringDrain() async throws {
    let board = TaskBoard(runners: [.init(id: "worker")])
    let trace = Trace()
    let id = TaskNodeID()
    board.task(id: id, key: "send") {
      await trace.hold("sending")
      #expect(Task.isCancelled)
      try Task.checkCancellation()
    }
    try await eventually { await trace.waiting["sending"] != nil }
    let drain = Task { await board.unregister("worker") }
    try await eventually { board.runnerStatus("worker") == .draining }
    try await board.cancel(id).value
    #expect(board.runnerStatus("worker") == .draining)
    await trace.resume("sending")
    await drain.value
    #expect(board.graph[id] == nil)
    #expect(board.runnerStatus("worker") == nil)
  }

  @Test func drainIncludesTheFinalStorageWrite() async throws {
    struct Record: PersistentTask {
      static let typeID = "record"
      func perform(context: PersistentTaskContext<Self>) async throws {}
    }

    let trace = Trace()
    let storage = TaskBoardStorage(load: { nil }) { snapshot in
      if snapshot.tasks.isEmpty {
        await trace.hold("saving")
      }
    }
    let board = try await TaskBoard.open(
      schema: TaskSchema { Record.self }, storage: storage, schemaMismatchPolicy: .discard,
      runners: [.init(id: "worker")])
    let id = TaskNodeID()
    board.task(id: id, key: "record", task: Record())
    try await eventually { await trace.waiting["saving"] != nil }
    let drain = Task { await board.unregister("worker") }
    try await eventually { board.runnerStatus("worker") == .draining }
    #expect(board.graph[id] == nil)
    await trace.resume("saving")
    await drain.value
    #expect(board.graph[id] == nil)
    #expect(board.runnerStatus("worker") == nil)
  }

  @Test func shutdownJoinsAnOutstandingDrainAndReleasesTheClaim() async throws {
    let board = TaskBoard(runners: [.init(id: "worker")])
    let trace = Trace()
    let id = TaskNodeID()
    board.task(id: id, key: "long") {
      await trace.record("started")
      try await Task.sleep(for: .seconds(60))
    }
    try await eventually { await trace.events == ["started"] }
    let drain = Task { await board.unregister("worker") }
    try await eventually { board.runnerStatus("worker") == .draining }
    try await board.shutdown()
    #expect(board.runnerStatus("worker") == nil)
    #expect(board.graph[id]?.status == .pending)
    await drain.value
  }

  @Test func unregisterIsIdempotentAndShutdownClosesRunnerAdmission() async throws {
    let board = TaskBoard()
    let runner = TaskBoard.standardRunner
    await board.unregister(runner.id)
    await board.unregister(runner.id)
    #expect(board.runnerStatus(runner.id) == nil)
    #expect(board.register(runner))
    try await board.shutdown()
    #expect(board.runnerStatus(runner.id) == nil)
    #expect(!board.register(runner))
  }
}
