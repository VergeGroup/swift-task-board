# Moving a feature from ConcurrencyTaskManager

Keep your current `swift-concurrency-task-manager` version. Add [Swift Task Board](../../README.md#installation) alongside it. Existing files can keep `import ConcurrencyTaskManager`. The new package supplies `TaskGraph` and `TaskBoard`, so replacing just the package URL would break existing imports.

This [example package](Package.swift) uses both libraries in the same target. It is the only package here that depends on the manager. The example uses the common API of 3.5.0, 4.0.0 and 4.0.1. Keep older clients on their current API while introducing the board. In particular, 3.1.2 has no `waitForAll()`. For those clients, switch at a clean launch before submitting work, or wait for actual operation completion in the app.

## Switch one feature

[UploadQueue](Sources/TaskManagerMigration/UploadQueue.swift) owns all submissions for one feature. It moves independent uploads to a single board worker. Uploads accepted by the old manager can run concurrently. New uploads can queue during the transition and start only after **all** old operations return.

```swift
let uploads = UploadQueue(manager: existingUploadManager) { file in
  try await client.upload(file)
}
let previous = await uploads.submit("cover.png")

let handoff = await uploads.moveToBoard()
let next = await uploads.submit("audio.m4a")
await uploads.start()
let board = await handoff.value

// Both calls returned Task<Void, Error>. Keep using the same result API.
try await previous.value
try await next.value

// At feature shutdown, stop the worker before handing off or restoring.
try await board.shutdown()
```

1. Give the queue the **same manager** that accepted earlier uploads. Route all producers through this owner, including retries. If the manager is shared, account for unrelated operations too. A long-lived operation can keep the transition waiting indefinitely.
2. Call `moveToBoard()` from the feature owner. The actor changes the destination before it can accept another submission. Repeated calls share the same transition. The old manager waits for a snapshot of registrations. Calling this wait from an old operation would make it wait for itself.
3. Keep the old handles for results and errors. A zero count can still leave cancellation cleanup in progress. `waitForAll()` includes this cleanup and tells you when work has ended. Decide how to handle failures before starting any work that requires an earlier success.
4. Call `start()` to register the runner once the previous work drains. It provides the uploader required by queued tasks. Cancelling the registration during the transition leaves new work pending. Call `start()` again to register the worker. Remove the old dependency once the last feature and any transitive clients no longer need it.

## Check each call site

| Existing behavior | What to check when moving it |
| --- | --- |
| `TaskKey`, `count`, `exists` and queries | Keys group work. Each board insertion gets a distinct `TaskNodeID`. Use stable string keys and `board.count(query:)` for active work. |
| `isRunning(for:)` | Use `board.isRunning(key:)`. Both include work accepted earlier in the same turn. |
| Finished operations | Both release finished work. Read results and errors from the returned handle. Retry recoverable errors inside the operation. |
| Releasing the owner | The manager lets running work finish. The board cancels it. Keep the board alive until the work ends. |
| `.concurrent` | Independent nodes can run together. Choose `maxConcurrentTasks` per runner and task type. A single worker gives no FIFO guarantee. |
| `.waitForExisting` (formerly `.waitInCurrent`) | The manager waits for termination even on failure. The board mode has the same termination rule. Explicit edges in a `TaskBoard` plan follow this rule too. Keep steps that require earlier results in one operation using `try await`. The lower-level `GraphBoard` keeps successors blocked after a failure for explicit retry. |
| `.cancelExisting` (formerly `.dropCurrent`), `cancel(key:)` | Use the corresponding board mode or `board.cancel(key:)`. Await the request’s `.value` to check the write. Cancellation is cooperative and cleanup can overlap replacement. Handle stale results at the effect boundary. |
| `.discardIfBusy` (formerly `.dropIfBusy`) | Use `.discardIfBusy` on the board. A rejected closure throws `CancellationError` through its handle. An awaited `insert` throws at registration. |
| Typed task handles | Both `manager.task` and `board.task` return `Task<Value, Error>` synchronously. Await `.value` for the result or call `.cancel()` for this submission only. A graph read immediately after submission can still show the previous commit. Create a `TaskNodeID()` and pass it as `id:` when you need to address a node. |
| `@LocalTask` | Keep the manager for callers relying on this property wrapper. |

## Recovery

The switch is one-way for this queue. Use `await board.stop()` to pause. Keep the same board and call `board.start()` to resume. Before rolling a feature back to the old manager, stop submissions and all workers, then reconcile unfinished nodes against durable application records. Replaying every upload can repeat external effects.

The released manager has no serializable task queue. In-flight closures cannot become board checkpoints. This example routes each submission once in a live process. For crash recovery, [submit persistent tasks](../../README.md#resume-from-a-checkpoint) and use stable operation IDs with an idempotent service. Retain any existing app-owned queue until its records are reconciled.

## Run the checks

On macOS, run `swift test --package-path Examples/TaskManagerMigration --disable-automatic-resolution` from the repository root. The lockfile pins 4.0.1. [CI](../../.github/workflows/ci.yml) also resolves 4.0.0 and 3.5.0 and runs the same [tests](Tests/TaskManagerMigrationTests/MigrationTests.swift) against each version.
