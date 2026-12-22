#if DEBUG && canImport(SwiftUI)
import SwiftUI
import TaskGraph

/// Drain the studio during the upload. Publishing waits for a runner and a review.
private struct TaskBoardPreview: View {
  /// Only a connected studio can upload the cover or publish the episode.
  private struct Studio: Sendable {
    let delay: Duration
  }

  private static let runner = TaskRunner(id: "Studio") { Studio(delay: .seconds(2)) }
  private static let simulatedWork = ExecutableTask.transient(
    AnyTransientTask(dependencies: Studio.self) { studio in
      try await Task.sleep(for: studio.delay)
    }
  )

  private static let plan = TaskBoard.Graph {
    Parallel {
      Step(key: "Review notes", work: .transient(AnyTransientTask {}), assignee: "You")
      Step(key: "Upload cover", work: simulatedWork)
    }
    Step(key: "Publish episode", work: simulatedWork)
  }

  @State private var session = UUID()
  @State private var board: TaskBoard?
  @State private var runnerStatus: TaskRunnerStatus?
  @State private var failure: String?
  @State private var graph = plan

  var body: some View {
    VStack(spacing: 12) {
      HStack {
        Text("Task Board").font(.headline)
        Spacer()
        if let board {
          switch runnerStatus {
          case .active:
            Button("Drain") {
              runnerStatus = .draining
              Task {
                await board.unregister(Self.runner.id)
                if self.board === board { runnerStatus = nil }
              }
            }
          case .draining:
            Text("Draining…").foregroundStyle(.secondary)
          case nil:
            Button("Connect") {
              Task {
                if await board.register(Self.runner), self.board === board {
                  runnerStatus = .active
                }
              }
            }
          }
        }
        Button("Reset") { session = UUID() }
      }
      if let failure { Text(failure).foregroundStyle(.red) }
      Divider()
      ForEach(graph.nodes) { node in
        HStack {
          Text(node.key)
          Spacer()
          switch node.status {
          case .pending where node.isReady && node.assignee == "You":
            Button("Complete") {
              Task { [board] in
                do { try await board?.complete(node.id, by: "You") }
                catch { failure = String(describing: error) }
              }
            }
          case .pending:
            Text(node.isReady ? "Waiting for runner" : "Waiting").foregroundStyle(.secondary)
          case .running(let claim):
            Label(claim.runnerID.rawValue, systemImage: "play.fill").foregroundStyle(.orange)
          case .completed(let participant):
            Label(participant.rawValue, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
          case .failed:
            Text("Failed").foregroundStyle(.red)
          }
        }
      }
    }
    .padding()
    .frame(maxWidth: 360)
    .task(id: session) {
      do {
        failure = nil
        let current = try TaskBoard(graph: Self.plan, runners: [Self.runner])
        runnerStatus = .active
        board = current
        await current.start()
        for await update in await current.graphs() {
          if Task.isCancelled { break }
          graph = update
        }
        try await current.shutdown()
      } catch {
        failure = String(describing: error)
      }
    }
  }
}

#Preview("Task Board") {
  TaskBoardPreview()
}
#endif
