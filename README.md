# Swift Task Board

Define a dependency graph in Swift and let people and automated workers share it. A worker can upload audio and artwork while a person reviews the show notes. Publishing starts only after all three tasks succeed.

[![CI](https://github.com/VergeGroup/swift-task-board/actions/workflows/ci.yml/badge.svg)](https://github.com/VergeGroup/swift-task-board/actions/workflows/ci.yml)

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

For a quick demo, open [TaskBoardPreview.swift](Sources/TaskBoard/TaskBoardPreview.swift) in the root package's Xcode Canvas. Click **Complete** to finish the review and **Reset** to run it again.

For the full editor, try [TaskGraphBoard](Examples/TaskGraphBoard). Open the example's `Package.swift` in Xcode and choose **Live agents** in the [BoardView preview](Examples/TaskGraphBoard/Sources/TaskGraphBoard/Views/BoardView.swift). After the uploads finish, select **Complete Task** on the review. One agent takes the publication task while the other waits. The example simulates the work locally.

## Installation

Use Swift 6.0 or later. The library targets macOS 13, iOS 16, tvOS 16, watchOS 10 and visionOS 1 or later. The macOS example requires macOS 14. The package has no external dependencies.

```swift
// Package dependencies
.package(url: "https://github.com/VergeGroup/swift-task-board.git", from: "1.0.0")
```

Add the products to your target's dependencies.

```swift
.product(name: "TaskGraph", package: "swift-task-board"),
.product(name: "TaskBoard", package: "swift-task-board")
```

| Product | Use it for |
| --- | --- |
| [TaskGraph](Sources/TaskGraph) | Build, edit, inspect and serialize a graph. This product works independently. |
| [TaskBoard](Sources/TaskBoard) | Share one graph through an actor, watch snapshots and run agents with bounded concurrency. |

### Migrating from ConcurrencyTaskManager

Keep your existing manager and add the board one feature at a time. The [migration guide and tested example](Examples/TaskManagerMigration) show how to queue new uploads while previous operations finish. Review cancellation and failure handling first. A graph dependency requires success, while `.waitForExisting` also proceeds after a failure.

## Run an agent and finish a review

Continue the example above in an asynchronous context. The worker below simulates each operation by printing its name. Replace the print with your own throwing asynchronous operation.

```swift
import TaskBoard

let board = TaskBoard(graph: episode)
let worker = Task {
  let agent = TaskAgent(id: "studio", maxConcurrentTasks: 2)
  await agent.run(on: board) { node, context in
    print(node.work)
  }
}

// In an app, the editor performs this step from the review screen.
let review = try await board.claimNext(for: "editor") { $0.key == "review" }
try await board.finish(review)

for await graph in await board.snapshots() {
  if graph.nodes.allSatisfy({ $0.status.isCompleted }) { break }
}

// Idle agents wait for future insertions until you stop them.
worker.cancel()
await worker.value
```

**Assignments** reserve tasks for a participant before work begins. Use `assignee:` at insertion to prevent another worker from starting the task first. Change a reservation with `board.assign(id, to:)` or pass `nil` to open it to everyone.

**Claims** identify one attempt. A ready task goes to the oldest compatible waiting request. The board records its claim before resuming that worker. Other workers stay suspended. An agent can filter work with `run(on:matching:perform:)`. Use a fast synchronous predicate of the pending node. When multiple tasks are ready, their selection order is unspecified.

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
let board = TaskBoard<String, String>()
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

**Dependencies** wait for every node selected at insertion, even when using `.anyOf`. Completed matches already satisfy their edges. Failed matches block until resolved. An empty selection allows immediate execution. Only the selected IDs are saved. To re-evaluate explicitly, use `try await board.setDependencies(.key("upload"), for: publish)` while publication is pending. This replaces all prerequisites, excludes the target itself and rejects cycles.

**Worker filters** apply to future arrivals too. Use `matching: .key("upload")` with `agent.run(on:matching:perform:)` or `board.claimNext(for:matching:)`. Workers only receive ready work they are eligible to claim. A reservation and an active claim are separate, so `.assigned(to:)` tests the reservation.

Combine `.all`, `.key(_:)`, `.assigned(to:)`, `.pending`, `.ready`, `.running`, `.completed` and `.failed` with `.anyOf` or `.allOf`. Use `.matching { $0.work.hasSuffix(".png") }` for custom conditions. Keep predicates fast and dependent only on the supplied node.

## Save and restore

Inside an agent operation, call `try await context.save(updatedWork)` to update that task's payload in memory. Use value-type payloads to keep snapshots independent. When the key and payload conform to `Codable`, your app can persist the graph with a single writer.

```swift
import Foundation

func save(_ board: TaskBoard<String, String>, to url: URL) async throws {
  let data = try JSONEncoder().encode(await board.snapshot())
  try data.write(to: url, options: .atomic)
}

func restore(from url: URL) throws -> TaskBoard<String, String> {
  let graph = try JSONDecoder().decode(TaskGraph<String, String>.self, from: Data(contentsOf: url))
  return TaskBoard(restoring: graph)
}
```

Once the original workers have stopped, `TaskBoard(restoring:)` returns interrupted work to pending and invalidates old claims. It preserves payloads, assignments, failures and completions. Start new agents and read `node.work` to continue from the last checkpoint. `TaskBoard(graph:)` keeps existing claims valid.

A board coordinates trusted participants within one process. Participant IDs are caller-supplied and snapshots expose active claims. Separate boards do not synchronize through a saved file. External effects may repeat if the process exits before a durable checkpoint. Use stable operation IDs when those effects need deduplication.

## Development

Run `swift test` for the libraries. On macOS, run `swift test --package-path Examples/TaskGraphBoard` for the example or use its [launch script](Examples/TaskGraphBoard/script/build_and_run.sh).

[Release notes](CHANGELOG.md) · [Apache License 2.0](LICENSE)
