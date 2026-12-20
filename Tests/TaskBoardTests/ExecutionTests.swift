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

  /// A single type limit must cover every key and every eligible agent.
  private struct Limited: TransientTask {
    static let maxConcurrentTasks = 2
    let trace: Trace
    let name: String
    func perform(context: TransientTaskContext) async throws { await trace.hold(name) }
  }

  private func eventually(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await condition()) {
      try #require(ContinuousClock.now < deadline)
      await Task.yield()
    }
  }

  @Test func acrossKeysAndAgents() async throws {
    let trace = Trace()
    let board = TaskBoard(agents: [.init(id: "a"), .init(id: "b"), .init(id: "c")])
    for i in 1...3 {
      try await board.insert(key: "\(i)", task: Limited(trace: trace, name: "\(i)"))
    }
    try await eventually { await trace.waiting.count == 2 }
    #expect(await board.graph.count(matching: .running) == 2)
    #expect(await board.graph.count(matching: .ready) == 1)
    await trace.resume("1")
    try await eventually { await trace.events.contains("3") }
    await trace.resumeAll()
    await board.waitForAll()
    #expect(await board.graph.count(matching: .completed) == 3)
  }

  @Test func submissionOrderSurvivesFailureAndRejectsBusyWork() async throws {
    let trace = Trace()
    let board = TaskBoard()
    let first = try await board.task(key: "upload") {
      await trace.hold("first")
      throw Failure.offline
    }
    try await eventually { await trace.waiting["first"] != nil }
    let next = try await board.task(key: "export", mode: .waitForExisting(query: .key("upload"))) {
      await trace.record("export")
    }
    #expect(await board.graph[next]?.dependencies == [first])
    await #expect(throws: CancellationError.self) {
      try await board.task(key: "export", mode: .discardIfBusy) { Issue.record("duplicate") }
    }
    let later = try await board.task(key: "upload") { await trace.hold("later") }
    try await eventually { await trace.waiting["later"] != nil }
    await trace.resume("first")
    try await eventually { await board.graph[next]?.status.isCompleted == true }
    #expect(await board.graph[later]?.status.isCompleted == false)
    #expect(await board.graph[first]?.status == .failed("offline"))
    await trace.resume("later")
    await board.waitForAll()
    #expect(await trace.events == ["first", "later", "export"])
  }

  @Test func cancellationWaitsForCleanupAndSkipsQueuedWork() async throws {
    let trace = Trace()
    let board = TaskBoard()
    let active = try await board.task(key: "a") {
      await trace.hold("active")
      try Task.checkCancellation()
    }
    try await eventually { await trace.waiting["active"] != nil }
    let pending = try await board.task(key: "a", mode: .waitForExisting) {
      Issue.record("Cancelled before invocation")
    }
    let after = try await board.task(key: "b", mode: .waitForExisting(query: .key("a"))) {
      await trace.record("after")
    }
    try await board.task(key: "a", mode: .cancelExisting) { await trace.record("replacement") }
    try await eventually { await trace.events.contains("replacement") }
    #expect(await board.graph[pending] == nil)
    #expect(await board.graph[after]?.isReady == false)
    await trace.resume("active")
    await board.waitForAll()
    #expect(await board.graph[active] == nil)
    #expect(await trace.events == ["active", "replacement", "after"])
  }

  @Test func explicitGraphRequiresSuccessAndSupportsHumanReview() async throws {
    var graph = TaskBoard.Graph()
    let trace = Trace()
    let draft = try graph.insert(
      key: "draft", work: .transient(AnyTransientTask { throw Failure.offline }), dependsOn: [])
    let publish = try graph.insert(
      key: "publish", work: .transient(AnyTransientTask { await trace.record("published") }),
      dependsOn: [draft])
    let board = try TaskBoard(graph: graph)
    await board.start()
    try await eventually { await board.graph.contains(matching: .failed) }
    #expect(await board.graph[publish]?.isReady == false)
    try await board.assign(draft, to: "editor")
    try await board.retry(draft)
    await #expect(throws: TaskGraphError.assignedToAnotherAgent(draft)) {
      try await board.complete(draft, by: "other")
    }
    try await board.complete(draft, by: "editor")
    await board.waitForAll()
    #expect(await trace.events == ["published"])
  }

  @Test func customModeAndAgentFilterWorkAfterStop() async throws {
    let board = TaskBoard(agents: [])
    let trace = Trace()
    await board.register(.init(id: "bot"), matching: .key("auto"))
    await board.stop()
    let manual = try await board.task(key: "manual") { Issue.record("Should remain pending") }
    let mode = TaskBoard.Mode { submission in
      submission.waitFor(query: .key("manual"))
      submission.enqueue()
    }
    let auto = try await board.task(key: "auto", mode: mode) { await trace.record("auto") }
    await board.start()
    #expect(await board.graph[auto]?.dependencies == [manual])
    try await board.cancel(manual)
    await board.waitForAll()
    #expect(await trace.events == ["auto"])
    try await board.shutdown()
    await #expect(throws: TaskBoardError.closed) { try await board.task(key: "late") {} }
  }
}
