# Changelog

## 1.0.0

The first standalone release of Swift Task Board. Build a graph once and let people and concurrent workers advance it together.

- **TaskGraph** defines tasks and dependencies with a result builder or direct edits. It tracks assignments, claims, failures, completions and checkpoints in a Codable value.
- **Queries** select nodes in snapshots, resolve prerequisites at insertion or edit time, and filter incoming work for agents.
- **TaskBoard** coordinates access to a shared graph. Each newly available task wakes one eligible waiter. UIs observe independent snapshot streams.
- **TaskAgent** runs a bounded number of workers, filters tasks, releases interrupted work on cooperative cancellation and leaves failures for explicit retry.
- **TaskGraphBoard** is a macOS example with a dependency editor, two simulated agents, human review, save and restore, and three SwiftUI previews.

The libraries require Swift 6.0 or later. The host application owns durable storage and recovery of external side effects.
