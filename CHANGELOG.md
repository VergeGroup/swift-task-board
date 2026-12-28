# Changelog

## 4.0.0 (2026-12-29)

- **Breaking change** — `TaskBoard.Graph` now uses `TaskKey`, as do submission modes and node predicates. String overloads preserve literal root keys for submission, lookup, cancellation and plan construction. Use `.descendants(of:)` to select a subtree excluding its root.
- **Snapshot version 2** — New snapshots preserve component boundaries. Version 1 strings restore as single root keys. Older releases cannot load version 2.

## 3.0.0 (2026-12-25)

- **Toolchain requirement** — The libraries and examples now require Swift 6.4 or later. Minimum OS versions are unchanged.
- **Breaking change** — Replace `TaskBoard.insert` with `board.task` for both closures and value tasks. Await the returned Swift task for admission or execution errors. When graph identity matters, create a `TaskNodeID()` and pass it as `id:`. The lower-level `GraphBoard.insert` and `TaskGraph.insert` remain available.
- **Persistence behavior change** — `assign` and `complete` return when the graph changes. Await `flush()` for durable confirmation. A failed save preserves graph edits and pauses new persistent starts. Retry `flush()` without resubmitting work.
- The board signals cancellation before saving. Await the cancellation handle to confirm persistence. Eligible transient tasks can run during a suspended or failed write.
- With or without storage, `task` with `.cancelExisting` signals earlier same-key submissions before returning. A cancelled closure waiting for its actor skips its body.

## 2.0.0 (2026-12-23)

- **Breaking change** — `TaskBoard` keeps only unfinished work. Success and failure remove the node and checkpoint. Remove the `retention:` argument and replace `TaskBoard.retry(_:)` with retry logic inside the operation. The returned Swift task still delivers the original value or error.
- **Breaking change** — All `TaskBoard` edges wait for termination. Use `try await` inside one operation for steps that require success. `TaskGraph` and `GraphBoard` keep their history and retry APIs.
- Opening a version 1 snapshot removes terminal history. Successors previously blocked by failed work can now run. Review stored plans before upgrading.

## 1.1.0 (2026-12-23)

- **`isRunning(key:)`** answers synchronously and includes closures that have yet to reach the graph.
- **`cancel(key:)` and `cancelAll()`** signal closures on an in-memory board before returning.
- **`TaskBoard(retention: .unfinished)`** removes tasks once they complete or fail. A failed closure no longer retains its captures. The default remains `.all`, which supports `retry`.

## 1.0.0 (2026-12-22)

The first standalone release of Swift Task Board.

- **TaskGraph** describes a dependency graph with a result builder or direct edits. People and automated workers share a `RunnerID` for assignments, claims and completion.
- **TaskBoard** is a lock-backed `Sendable` class. An asynchronous trampoline commits graph changes and storage writes in order while workers run concurrently.
- **Submission** returns a typed Swift `Task` immediately for `board.task` and a committed node ID for `try await board.insert`. Modes and queries control overlap, cancellation and waits.
- **TaskRunner** supplies typed dependencies and limits concurrent work. Unregistering stops new assignments and waits for active attempts and their final writes.
- **Persistence** supports resumable tasks, in-memory closures, versioned schemas, explicit mismatch policies and app-defined snapshot storage.
- **GraphBoard** coordinates external workers on a generic graph. Each newly available task wakes one eligible waiter. Observers receive independent snapshot streams.
- **Examples** include an interactive graph editor, a SwiftUI board preview and a staged migration from ConcurrencyTaskManager.

The libraries require Swift 6.0 or later. The host application owns durable storage and recovery of external side effects.
