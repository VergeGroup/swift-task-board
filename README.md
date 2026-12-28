# Swift Task Board

Submit Swift tasks by key, control overlapping work and resume from saved checkpoints.

[![CI](https://github.com/VergeGroup/swift-task-board/actions/workflows/ci.yml/badge.svg)](https://github.com/VergeGroup/swift-task-board/actions/workflows/ci.yml)

```swift
import TaskBoard

let board = TaskBoard()
let preview = board.task(key: "preview", mode: .cancelExisting) {
  try await Task.sleep(for: .milliseconds(100))
  return "Rendered"
}
let status = try await preview.value
print(status)
```

## Design principles

**TaskBoard controls when work runs. Swift controls how the work is performed.**

Each task is a self-contained unit of work. To decide where one task ends and another begins, ask **“Can the second operation still run if the first one fails?”**

- **If it needs the first operation’s result or success**, keep both steps in one closure or `perform` method. For example, upload an image and pass the returned URL to the publishing step. With `try await`, an upload error skips publication. Use `async let` or a task group for independent steps within that operation.
- **If it only needs to wait for the first operation to end**, submit separate tasks and [order them on the board](#order-work-across-tasks). A `TaskBoard` edge carries no value or error. A cleanup task can run even if the upload failed.

The task owns its inputs, intermediate values, retry logic and checkpoints. A [runner](#provide-dependencies-with-a-taskrunner) supplies services such as an API client. The board schedules unfinished tasks, enforces concurrency limits and [persists resumable work](#resume-from-a-checkpoint).

## Examples

For a quick demo of `TaskBoard`, open [TaskBoardPreview.swift](Sources/TaskBoard/TaskBoardPreview.swift) in the root package's Xcode Canvas. Click **Drain** while the cover uploads, then **Complete** the review. The current upload finishes and publication waits. Click **Connect** to resume publishing or **Reset** to start over.

The separate [GraphBoard example](#run-a-worker-and-finish-a-review) uses external workers and retains outcomes. A production team can upload audio and artwork while a person reviews the notes. On `GraphBoard`, publishing waits for all three steps to succeed.

```swift
import TaskGraph

let episode = TaskGraph<String, String> {
  Parallel {
    Step(key: "review", work: "Review notes", assignee: "editor")
    Step(key: "audio", work: "Upload mix")
    Step(key: "cover", work: "Upload cover")
  }
  Step(key: "publish", work: "Publish episode")
}
```

![Two agents have finished the uploads. The board is waiting for a person to review the notes.](Examples/TaskGraphBoard/Images/LiveAgents.png)

For the full editor, try [TaskGraphBoard](Examples/TaskGraphBoard). Open the example's `Package.swift` in Xcode and choose **Live agents** in the [BoardView preview](Examples/TaskGraphBoard/Sources/TaskGraphBoard/Views/BoardView.swift). After the uploads finish, select **Complete Task** on the review. One agent takes the publication task while the other waits. The example simulates the work locally.

## Installation

**Upgrading from 3.x?** String overloads still work. Graph nodes and submission predicates now expose `TaskKey`. Version 4 reads existing snapshots, but version 3 cannot read snapshots saved by version 4. See the [4.0.0 changes](CHANGELOG.md#400-2026-12-29).

**Upgrading from 2.x?** Replace `TaskBoard.insert` with `board.task`. Pass a fresh `TaskNodeID()` as `id:` when you need to address the node. See the [3.0.0 changes](CHANGELOG.md#300-2026-12-25) for cancellation and persistence behavior.

**Upgrading from 1.x?** Review the [2.0.0 changes](CHANGELOG.md#200-2026-12-23) before opening a saved board. Tasks previously blocked by a failed predecessor can now run.

Use Swift 6.4 or later. The library targets macOS 13, iOS 16, tvOS 16, watchOS 10 and visionOS 1 or later. The macOS example requires macOS 14. The package has no external dependencies.

```swift
// Package dependencies
.package(url: "https://github.com/VergeGroup/swift-task-board.git", from: "4.0.0")
```

Add the products to your target's dependencies.

```swift
.product(name: "TaskGraph", package: "swift-task-board"),
.product(name: "TaskBoard", package: "swift-task-board")
```

| Product | Use it for |
| --- | --- |
| [TaskGraph](Sources/TaskGraph) | Build, edit, inspect and serialize a graph. This product works independently. |
| [TaskBoard](Sources/TaskBoard) | Submit work to a Sendable board, observe its graph and run tasks with typed dependencies and bounded concurrency. |

Use `TaskBoard` when the board owns execution. Use the lower-level `GraphBoard<Key, Work>` actor to coordinate external workers on a graph of plain values.

## Submit work

Use `board.task` for closures, `PersistentTask`, `TransientTask` and `AnyTransientTask`. It immediately returns a standard Swift task. Await `job.value` for the result or the original registration or execution error.

| Call | Return type |
| --- | --- |
| `board.task(key: "preview") { "Rendered" }` | `Task<String, Error>` |
| `board.task(key: "upload", task: Upload(file: "cover.png"))` | `Task<Void, Error>` |
| `board.task(key: "refresh", task: Refresh())` | `Task<Void, Error>` |
| `board.task(key: "once", task: AnyTransientTask(Upload(file: "cover.png")))` | `Task<Void, Error>` |

The board generates a node ID by default. If you need to address a specific node, create a `TaskNodeID` before submission. Graph edits queue behind the submission, so you can assign or complete the node immediately.

```swift
import TaskBoard
import TaskGraph

let board = TaskBoard(runners: [])
let id = TaskNodeID()
let review = board.task(id: id, key: "review", assignee: "editor") {}
try await board.complete(id, by: "editor")
try await review.value
```

Use a new ID for each submission. An ID still in use fails with `TaskBoardError.duplicateID` before any replacement takes effect. A key can group multiple tasks. To read the generated ID inside a closure, use `board.task(key: "preview") { context in context.taskID }`.

**The graph is the source of truth.** The board applies commands in order. Each mode sees all preceding graph changes, including changes still waiting for storage. A separate queue writes snapshots in order. If a save fails, the graph keeps the new work and cancelled tasks stay cancelled.

Read `board.graph[id]` or `board.count(query: .key("preview"))` synchronously. A newly queued command may still be awaiting commitment. For synchronous admission, such as disabling a button, use `board.isRunning(key: "preview")`. It includes submissions that `task` has just accepted and excludes cancelled handles. Observe changes with `for await graph in board.graphs()`. Each stream starts with the current graph and coalesces updates. The graph contains unfinished work, including cancellation cleanup. A count excludes that cleanup.

Call `job.cancel()` to target that submission, even when other jobs share its key. The job waits for cooperative cleanup before reporting cancellation. The handle keeps the typed result or original error after the node disappears. Use `await board.waitForAll()` to wait for the work accepted through this point in the queue, including cancellation cleanup. Later submissions do not extend the wait.

With or without storage, `task(key: "preview", mode: .cancelExisting) { ... }` signals earlier submissions with the same key before returning. The same timing applies to `cancel(key:)` and `cancelAll()`. Cancelling the replacement cannot undo those signals. A closure waiting to enter its actor checks cancellation there before its body runs. Once the body starts, cancellation is cooperative.

The board evaluates queries and custom modes in queue order. Restored work receives cancellation when the graph changes. Cancellation proceeds independently of storage. To confirm that a cancellation reached storage, use `try await board.cancel(key: "preview").value`.

**Board lifetime.** Releasing the board requests cancellation of running workers and ends outstanding handles with `CancellationError`, including those waiting for a runner. A closure capturing the board or its owner can extend that lifetime. Keep the board with the service or session if its work should survive a screen. Deinitialization leaves saved checkpoints available for restoration. Use `shutdown()` to wait for cleanup and the final write.

**Task lifetime.** Returning or throwing ends the operation and removes its node and checkpoint. Handle recoverable errors and retry inside the closure or `perform`. A backoff sleep keeps the runner slot occupied. On restoration, the saved node ID survives, while the original Swift task belongs to the previous process. Use `GraphBoard` if you need retained outcomes or explicit retries.

| Mode | Behavior at submission |
| --- | --- |
| `.concurrent` | Start when capacity is available. This is the default. |
| `.waitForExisting` | Wait for current matches to terminate, including failures. |
| `.cancelExisting` | Request cancellation of current matches. Cleanup may overlap the new operation. |
| `.discardIfBusy` | Throw `CancellationError` if any match exists. |

The last three modes match the same string key by default. Supply a query to select other work, for example `.waitForExisting(query: .anyOf(.key("audio"), .key("cover")))`. A custom `TaskBoard.Mode` can count, cancel and wait for matches before calling `enqueue()`. The board applies this decision once. Later arrivals do not extend a wait.

Use `assignee:` to reserve work and `try await board.complete(id, by: "editor")` to finish a ready task manually. A closure that returns a non-Void value must run to supply its result. Both people and automated runners use `RunnerID` from `TaskGraph`. The default runner accepts unreserved work with no runtime dependencies. Start with `TaskBoard(runners: [])` to control every assignment yourself.

### Group work with TaskKey

The board uses `TaskKey` for submissions, graph nodes and queries. A key groups work independently of graph edges. String literals and variables still work. Each string creates **one root component**, so `"recording/42"` and `TaskKey("recording").appending("42")` identify different groups.

```swift
import TaskBoard

extension TaskKey {
  static var recording: Self { "recording" }

  static func recording(_ id: String) -> Self {
    recording.appending(id)
  }

  static func upload(_ id: String) -> Self {
    recording(id).appending("upload")
  }
}

let board = TaskBoard(runners: [])
let id = "42"
let job = board.task(key: .upload(id), mode: .discardIfBusy) {}
let busy = board.isRunning(key: .upload(id))
try await board.flush()
let count = board.count(query: .descendants(of: .recording(id)))
try await board.cancel(query: .descendants(of: .recording)).value
```

The example pauses automatic execution with an empty runner list. `.descendants(of:)` selects children at any depth and excludes the supplied key itself. Use `.key(.upload(id))` for an exact match. Use `cancel(key:)` to signal a specific key synchronously. Query cancellation runs in queue order.

`.type(Upload.self)` uses the persistent task's stable `typeID` as a root key. `.unique()` creates a fresh UUID-based key. Keep that value to address the same group again. Keys also work with `TaskGraph<TaskKey, Work>` and `GraphBoard<TaskKey, Work>`.

**Migrating from 3.x** — `TaskBoard.Graph.Node.key` and `TaskBoard.Submission.key` now expose `TaskKey`. Use `TaskKey(name)` to compare with a string variable and `key.description` for display. Replace explicit `TaskGraph<String, ExecutableTask>` plan types with `TaskBoard.Graph`.

### What does a task inherit?

`board.task` returns a Swift task that you can await or cancel. The board runs the operation in a separate worker created with `Task.detached`. The worker still respects the closure's actor isolation.

| Context | Behavior of `board.task` |
| --- | --- |
| Actor isolation | An inline closure can inherit the caller's actor. For example, a closure submitted from `@MainActor` can update UI state directly. Use `@concurrent` to run the closure on the concurrent executor. |
| Priority | The worker starts with the requested `priority:` (default `.medium`). Pass `priority: Task.currentPriority` to use the caller's current priority. |
| Task-local values | The worker does not inherit the caller's `@TaskLocal` bindings. Read values such as a request ID before submission and capture them explicitly. |
| Cancellation | Cancelling the submitting task does not automatically cancel the work. Call `job.cancel()` on the returned handle to cancel that submission. |

`mode: .concurrent` allows submissions to overlap. `@concurrent` controls where the closure runs. You can combine it with any mode, including `.cancelExisting`.

```swift
import TaskBoard

@MainActor
func rankedScores(_ scores: [Int], on board: TaskBoard) async throws -> [Int] {
  let job = board.task(key: "rank", mode: .cancelExisting) { @concurrent in
    scores.sorted(by: >)
  }
  return try await job.value
}
```

For [resumable work](#resume-from-a-checkpoint), store inputs that must survive a restart in the `PersistentTask` value. A [runner](#provide-dependencies-with-a-taskrunner) supplies runtime dependencies for each attempt.

### Order work across tasks

Each edge in a plan submitted to `TaskBoard` means “wait until this task ends.” A successor can run after its predecessors succeed, fail or finish cancellation cleanup. A stopped attempt stays pending and keeps its place. Pass a plan to `try TaskBoard(graph: plan, schema: schema)`, then call `board.start()`. The [interactive preview](Sources/TaskBoard/TaskBoardPreview.swift) demonstrates this path.

When publishing requires a successful upload, express that dependency inside one operation. Swift propagates the error to the caller and skips publication if the upload throws.

```swift
let job = board.task(key: "article") {
  let url = try await uploadImage()
  try await publishArticle(imageURL: url)
}
try await job.value
```

## Provide dependencies with a TaskRunner

A task declares one `Sendable` dependency type. A runner can provide several types. The board keeps work pending until an eligible runner has the exact type and spare capacity. The runner can join after submission or after a restart.

```swift
import TaskBoard

struct Upload: PersistentTask {
  static let typeID = "example.upload"

  struct Dependencies: Sendable {
    let send: @Sendable (String) async throws -> Void
  }

  let file: String

  func perform(context: PersistentTaskContext<Self>) async throws {
    try await context.dependencies.send(file)
  }
}

struct Refresh: TransientTask {
  typealias Dependencies = Upload.Dependencies

  func perform(context: TransientTaskContext<Self>) async throws {
    try await context.dependencies.send("refresh")
  }
}

actor Log {
  func record(_ message: String) { print(message) }
}

let board = TaskBoard(schema: TaskSchema { Upload.self })
let upload = board.task(key: "cover", task: Upload(file: "cover.png"))
// Upload is pending. The default runner only provides Void.
let runner = TaskRunner(id: "studio", maxConcurrentTasks: 2) {
  Upload.Dependencies(send: { print("Sending", $0) })
  Log()
}
board.register(runner)
let refresh = board.task(key: "refresh", task: Refresh())
let report = board.task(key: "report", dependencies: Log.self) { log in
  await log.record("Queued upload and refresh")
}
try await report.value
try await upload.value
try await refresh.value
await board.unregister(runner.id)
```

- Declare a nested `Dependencies` or share a type with `typealias`. Omit it to use `Void`, which every runner provides. Register each type once per runner. Two distinct structs with identical fields are different types.
- The task receives only its requested value and can read `context.runnerID`. The schema decodes the task independently of runner availability. A resumed task binds the current runner's value. The registry and services stay in memory.
- Assignment, the runner's query and the dependency type must all match. The first eligible runner in registration order gets the claim. Use `board.register(runner, matching: .key("cover"))` to restrict a runner. Use per-account boards or explicit reservations when the same dependency type could represent different accounts.
- The runner limits simultaneous attempts on that board. A task type's `maxConcurrentTasks` applies across all keys and runners on that board.
- `await board.unregister(runner.id)` stops new assignments immediately and waits for the runner's current operations and their outcome writes. Success and failure take their usual paths. A pending task can run on another compatible runner. Explicit task cancellation, board stop and shutdown can still interrupt work.
- `board.runnerStatus(runner.id)` returns `.active`, `.draining` or `nil`. Concurrent unregister calls wait for the same drain. Call from outside the runner's own tasks. A long-lived task can delay removal indefinitely. Registration returns `false` for a closed board or an active or draining ID. To change a runner's services, unregister it first.

## Resume from a checkpoint

**Snapshot compatibility** — Version 1 keys load as literal roots, including any `/` or `~`. New snapshots use version 2 and store each key as one encoded string. Earlier releases cannot open version 2 snapshots. Back up existing data before upgrading if you need to roll back.

```swift
import Foundation
import TaskBoard

struct Export: PersistentTask {
  static let typeID = "example.export"
  static let maxConcurrentTasks = 2
  var nextPage = 0

  mutating func perform(context: PersistentTaskContext<Self>) async throws {
    while nextPage < 10 {
      try Task.checkCancellation()
      print("Export page", nextPage)
      nextPage += 1
      try await context.save(self)
    }
  }
}

func openExports(at url: URL) async throws -> TaskBoard {
  try await TaskBoard.open(
    schema: TaskSchema { Export.self },
    storage: .file(at: url),
    schemaMismatchPolicy: .discard,
    onRestorationFailure: { print("Skipped", $0.taskID, $0.error) }
  )
}
```

Open once per destination. For a new export, choose whether the caller needs to wait for storage.

```swift
let export = board.task(key: "export", task: Export())
try await board.flush()  // Confirm storage through this point in the queue.
try await export.value   // Wait for the operation to finish.
```

If the flush fails, retry `flush()` on the same board. Submitting the export again would create a second registration. A flush covers changes through its place in the queue. The export may already have finished by then.

Opening the same file on a later launch automatically starts eligible pending tasks. Each attempt enters `perform` from the beginning with the last saved value. A thrown error ends the task even if it saved progress. Only interrupted work resumes. Deduplicate external effects with stable IDs because a crash can occur between the effect and the save.

- Register every persistent type before submitting it. Keep its ID stable and unique. The default decoder requires an exact version match. Provide `TaskSchema(Export.self) { encoded in ... }` for custom migrations.
- Supply the mismatch policy explicitly. The board validates the full graph structure and decodes the remaining work before scheduling. `.discard` reports incompatible tasks to the optional callback and forwards their prerequisites to successors. `.preconditionFailure` traps on mismatch. Invalid graph structure and file read errors throw.
- Closures, `TransientTask` values and explicit opt-outs such as `AnyTransientTask(Export())` stay in memory. The last form supports in-memory checkpoints. Omitted tasks pass their prerequisites to durable successors. Only use durable work for a prerequisite that must survive a restart.
- `try board.snapshot()` exports a Codable `TaskBoardSnapshot`. Running claims become pending. When opening older snapshots, the board removes completed and failed records before decoding their payloads. **Migration from 1.x** — successors previously blocked by a failure can now run. Review those plans before opening storage and move any success-dependent steps into a single operation. It saves the reduced snapshot before starting workers if any records were dropped. Use `TaskBoardStorage(load:save:)` for custom storage. Use a single board per destination. Storage callbacks can read the live graph and enqueue work. Avoid waiting for a save on that same board inside a storage callback.
- Persistent work starts when the writer catches up with the graph. During a slow or failed write, eligible transient work can still start. A failed write sets `board.storageError` and pauses automatic writes and new persistent starts until a successful `flush()`. The last snapshot on disk may replay completed or cancelled work if the process exits before the next successful write.
- Reserved work, missing runners and storage errors may delay `waitForAll()` indefinitely. Call `await board.stop()` to interrupt workers cooperatively. Unfinished handles remain live across `board.start()`. Call `try await board.shutdown()` before transferring storage ownership. Shutdown cancels outstanding handles and saves unfinished durable work for restoration.

### Migrating from ConcurrencyTaskManager

Keep your existing manager and add the board one feature at a time. The [migration guide and tested example](Examples/TaskManagerMigration) show how to queue new uploads while previous operations finish. Both explicit edges and `.waitForExisting` wait for termination on `TaskBoard`.

If you used `taskDetached` to run work off the caller's actor, use `board.task` with an [`@concurrent` closure](#what-does-a-task-inherit). To keep the old manager's default priority, pass `priority: .userInitiated`.

## Run a worker and finish a review

Use the generic `GraphBoard` when your app provides the worker loop and stores plain data. Continue the episode example in an asynchronous context. The worker below simulates each operation by printing its name. Replace the print with your own throwing asynchronous operation.

```swift
import TaskBoard

let board = GraphBoard(graph: episode)
let worker = Task {
  let runner = TaskRunner(id: "studio", maxConcurrentTasks: 2)
  await runner.run(on: board) { node, context in
    print(node.work)
  }
}

// In an app, the editor performs this step from the review screen.
let review = try await board.claimNext(for: "editor") { $0.key == "review" }
try await board.finish(review)

for await graph in await board.snapshots() {
  if graph.nodes.allSatisfy({ $0.status.isCompleted }) { break }
}

// Idle workers wait for future insertions until you stop them.
worker.cancel()
await worker.value
```

**Assignments** reserve tasks for a participant before work begins. Use `assignee:` at insertion to prevent another worker from starting the task first. Change a reservation with `board.assign(id, to:)` or pass `nil` to open it to everyone.

**Claims** identify one attempt. A ready task goes to the oldest compatible waiting request. The board records its claim before resuming that worker. Other workers stay suspended. A runner can filter work with `run(on:matching:perform:)`. Use a fast synchronous predicate of the pending node. When multiple tasks are ready, their selection order is unspecified.

**Observers** receive the current graph and subsequent snapshots through `board.snapshots()`. Slow observers only receive the latest state. Workers request tasks directly, so a UI update never wakes every worker.

### Outcomes

| Operation | What happens |
| --- | --- |
| Return normally | `completed(by:)` records the finisher and satisfies the task's dependents. |
| Throw while the worker is cancelled | The task becomes pending again with its last checkpoint and reservation. |
| Throw another error | The task becomes failed and blocks dependents. Call `board.retry(id)` to make another attempt. |
| Cancel an idle worker | The board removes its request. |

Cancellation is cooperative. An operation that returns successfully after cancellation still completes its task. Cancel the worker and await its exit before taking over unfinished work. Releasing a claim alone does not stop the previous operation.

## Edit a graph by hand

The builder runs steps in series by default. Combine `Parallel`, `Serial`, conditions, loops and nested graphs to express branches and joins. Inserting a nested graph creates fresh task IDs and starts each task pending. Copy or decode a graph directly to retain its IDs and progress.

```swift
var plan = TaskGraph<String, String>()
let draft = try plan.insert(key: "write", work: "Draft notes", dependsOn: [])
let review = try plan.insert(
  key: "review", work: "Check notes", dependsOn: [draft], assignee: "editor"
)
let attempt = try plan.claim(draft, by: "author")
try plan.finish(attempt)
assert(plan.readyIDs == [review])
```

- `nodes` and `layers` include completed work. Layers describe layout. Each task can begin as soon as its own prerequisites succeed.
- `readyIDs` includes pending tasks with satisfied prerequisites, including reserved tasks. `claim(_:by:)` checks the reservation.
- `setDependencies(_:for:)` replaces incoming edges and rejects cycles. Use `descendants(of:)` to exclude invalid choices in an editor.
- `finish(claim)` checks the attempt and retains the task and its edges. `finish(id)` is a structural edit for a disposable plan. It removes a ready node without checking its assignee.
- `cancel(id)` skips a pending or failed node and passes its prerequisites to its successors. The shared board calls this edit `remove(_:)`.

## Select work with a query

Use the same `TaskGraph<Key, Work>.Query` for graph reads, dependencies and worker filters. The board resolves a dependency query and inserts the node in one actor turn.

```swift
let board = GraphBoard<String, String>()
try await board.insert(key: "upload", work: "cover.png")
try await board.insert(key: "review", work: "Check notes", assignee: "editor")

let publish = try await board.insert(
  key: "publish", work: "Publish episode",
  dependsOn: .anyOf(.key("upload"), .key("review"))
)

// This later upload does not delay publication.
try await board.insert(key: "upload", work: "bonus.png")

let graph = await board.snapshot()
let reviews = graph.nodes(matching: .allOf(.ready, .assigned(to: "editor")))
let uploads = graph.count(matching: .key("upload"))
let needsAttention = graph.contains(matching: .failed)
```

**Dependencies on GraphBoard** wait for every node selected at insertion, even when using `.anyOf`. Completed matches already satisfy their edges. Failed matches block until resolved. An empty selection allows immediate execution. Only the selected IDs are saved. To re-evaluate explicitly, use `try await board.setDependencies(.key("upload"), for: publish)` while publication is pending. This replaces all prerequisites, excludes the target itself and rejects cycles.

**Worker filters** apply to future arrivals too. Use `matching: .key("upload")` with `runner.run(on:matching:perform:)` or `board.claimNext(for:matching:)`. Workers only receive ready work they are eligible to claim. A reservation and an active claim are separate, so `.assigned(to:)` tests the reservation.

Combine `.all`, `.key(_:)`, `.assigned(to:)`, `.pending`, `.ready`, `.running`, `.completed` and `.failed` with `.anyOf` or `.allOf`. Use `.matching { $0.work.hasSuffix(".png") }` for custom conditions. Keep predicates fast and dependent only on the supplied node.

## Save and restore a GraphBoard

Inside a worker operation, call `try await context.save(updatedWork)` to update that task's payload in memory. Use value-type payloads to keep snapshots independent. When the key and payload conform to `Codable`, your app can persist the graph with a single writer.

```swift
import Foundation

func save(_ board: GraphBoard<String, String>, to url: URL) async throws {
  let data = try JSONEncoder().encode(await board.snapshot())
  try data.write(to: url, options: .atomic)
}

func restore(from url: URL) throws -> GraphBoard<String, String> {
  let graph = try JSONDecoder().decode(TaskGraph<String, String>.self, from: Data(contentsOf: url))
  return GraphBoard(restoring: graph)
}
```

Once the original workers have stopped, `GraphBoard(restoring:)` returns interrupted work to pending and invalidates old claims. It preserves payloads, assignments, failures and completions. Start new workers and read `node.work` to continue from the last checkpoint. `GraphBoard(graph:)` keeps existing claims valid.

A board coordinates trusted participants within one process. Participant IDs are caller-supplied and snapshots expose active claims. Separate boards do not synchronize through a saved file. External effects may repeat if the process exits before a durable checkpoint. Use stable operation IDs when those effects need deduplication.

## Development

Run `swift test` for the libraries. On macOS, run `swift test --package-path Examples/TaskGraphBoard` for the example or use its [launch script](Examples/TaskGraphBoard/script/build_and_run.sh).

[Release notes](CHANGELOG.md) · [Apache License 2.0](LICENSE)
