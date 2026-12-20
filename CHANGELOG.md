# Changelog

## Unreleased

- **Breaking change** — Rename the generic `TaskBoard<Key, Work>` to `GraphBoard<Key, Work>`. The module name and graph APIs stay the same.
- **TaskRunner** provides typed runtime dependencies. Tasks wait for a matching runner. Unregistering drains active attempts without cancelling them. The old `TaskAgent` name remains a deprecated alias for graph clients.
- **Development API changes** — Use `runners:` and `standardRunner` for board setup and `TransientTaskContext<Self>` in transient tasks. Pass `AnyTransientTask` directly to `insert`. This wrapper preserves each task’s runtime requirements and no longer conforms to `TransientTask`.
- **TaskBoard** owns workers and supports keyed submission modes, queries, reservations and per-type concurrency limits.
- **Persistence** adds resumable tasks, transient closures, versioned schemas, explicit mismatch policies and app-defined storage.
- The SwiftUI preview and TaskManager migration example now use board-owned execution.

## 1.0.0

The first standalone release of Swift Task Board. Build a graph once and let people and concurrent workers advance it together.

- **TaskGraph** defines tasks and dependencies with a result builder or direct edits. It tracks assignments, claims, failures, completions and checkpoints in a Codable value.
- **Queries** select nodes in snapshots, resolve prerequisites at insertion or edit time, and filter incoming work for agents.
- **TaskBoard** coordinates access to a shared graph. Each newly available task wakes one eligible waiter. UIs observe independent snapshot streams.
- **TaskAgent** runs a bounded number of workers, filters tasks, releases interrupted work on cooperative cancellation and leaves failures for explicit retry.
- **TaskGraphBoard** is a macOS example with a dependency editor, two simulated agents, human review, save and restore, and three SwiftUI previews.

The libraries require Swift 6.0 or later. The host application owns durable storage and recovery of external side effects.
