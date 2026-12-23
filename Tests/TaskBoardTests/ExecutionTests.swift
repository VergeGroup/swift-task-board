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
      try await board.insert(key: "\(i)", task: Limited(name: "\(i)"))
    }
    try await eventually { await trace.waiting.count == 2 }
    #expect(board.graph.count(matching: .running) == 2)
    #expect(board.graph.count(matching: .ready) == 1)
    await trace.resume("1")
    try await eventually { await trace.events.contains("3") }
    await trace.resumeAll()
    await board.waitForAll()
    #expect(await trace.events.sorted() == ["1", "2", "3"])
    #expect(board.graph.isEmpty)
  }

  @Test func submissionOrderSurvivesFailureAndRejectsBusyWork() async throws {
    let trace = Trace()
    let board = TaskBoard()
    let first = try await board.insert(key: "upload") {
      await trace.hold("first")
      throw Failure.offline
    }
    try await eventually { await trace.waiting["first"] != nil }
    let next = try await board.insert(key: "export", mode: .waitForExisting(query: .key("upload"))) {
      await trace.record("export")
    }
    #expect(board.graph[next]?.dependencies == [first])
    await #expect(throws: CancellationError.self) {
      try await board.insert(key: "export", mode: .discardIfBusy) { Issue.record("duplicate") }
    }
    let later = try await board.insert(key: "upload") { await trace.hold("later") }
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
    let active = try await board.insert(key: "a") {
      await trace.hold("active")
      try Task.checkCancellation()
    }
    try await eventually { await trace.waiting["active"] != nil }
    let pending = try await board.insert(key: "a", mode: .waitForExisting) {
      Issue.record("Cancelled before invocation")
    }
    let after = try await board.insert(key: "b", mode: .waitForExisting(query: .key("a"))) {
      await trace.record("after")
    }
    try await board.insert(key: "a", mode: .cancelExisting) { await trace.record("replacement") }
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
    #expect(board.graph[next]?.dependencies == [first])
    #expect(await trace.events.isEmpty)
    await release.open()
    try await interrupt.value
    if stopBoard {
      #expect(board.graph[first]?.status == .pending)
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
    let manual = try await board.insert(key: "manual") { Issue.record("Should remain pending") }
    let mode = TaskBoard.Mode { submission in
      submission.waitFor(query: .key("manual"))
      submission.enqueue()
    }
    let auto = try await board.insert(key: "auto", mode: mode) { await trace.record("auto") }
    board.start()
    #expect(board.graph[auto]?.dependencies == [manual])
    try await board.cancel(manual).value
    await board.waitForAll()
    #expect(await trace.events == ["auto"])
    try await board.shutdown()
    await #expect(throws: TaskBoardError.closed) { try await board.insert(key: "late") {} }
  }

  @Test func drainWaitsForEveryAttemptAndLeavesOtherRunnersAvailable() async throws {
    let trace = Trace()
    let runner = TaskRunner(id: "primary", maxConcurrentTasks: 2) { trace }
    let board = TaskBoard(runners: [runner])
    #expect(board.runnerStatus(runner.id) == .active)
    let first = try await board.insert(key: "one", dependencies: Trace.self) { trace in
      await trace.hold("one")
      try Task.checkCancellation()
    }
    let second = try await board.insert(key: "two", dependencies: Trace.self) { trace in
      await trace.hold("two")
      try Task.checkCancellation()
      throw Failure.offline
    }
    try await eventually { await trace.waiting.count == 2 }
    let queued = try await board.insert(key: "queued", dependencies: Trace.self) { trace in
      await trace.record("queued")
    }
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

    let reserved = try await board.insert(key: "reserved", assignee: runner.id) {}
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
    let id = try await board.insert(key: "send") {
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
    let id = try await board.insert(key: "record", task: Record())
    try await eventually { await trace.waiting["saving"] != nil }
    let drain = Task { await board.unregister("worker") }
    try await eventually { board.runnerStatus("worker") == .draining }
    #expect(board.count(query: .running) == 1)
    await trace.resume("saving")
    await drain.value
    #expect(board.graph[id] == nil)
    #expect(board.runnerStatus("worker") == nil)
  }

  @Test func shutdownJoinsAnOutstandingDrainAndReleasesTheClaim() async throws {
    let board = TaskBoard(runners: [.init(id: "worker")])
    let trace = Trace()
    let id = try await board.insert(key: "long") {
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
