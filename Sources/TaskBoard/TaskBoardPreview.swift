#if DEBUG && canImport(SwiftUI)
import SwiftUI
import TaskGraph

/// One person and one agent share a board. Publishing needs both branches.
private struct TaskBoardPreview: View {
  private static let plan = TaskBoard.Graph {
    Parallel {
      Step(key: "Review notes", work: .transient(AnyTransientTask {}), assignee: "You")
      Step(key: "Upload cover", work: simulatedWork)
    }
    Step(key: "Publish episode", work: simulatedWork)
  }

  private static let simulatedWork = ExecutableTask.transient(AnyTransientTask {
    try await Task.sleep(for: .seconds(2))
  })

  @State private var session = UUID()
  @State private var board: TaskBoard?
  @State private var failure: String?
  @State private var graph = plan

  var body: some View {
    VStack(spacing: 12) {
      HStack {
        Text("Task Board").font(.headline)
        Spacer()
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
            Text(node.isReady ? "Ready" : "Waiting").foregroundStyle(.secondary)
          case .running(let claim):
            Label(claim.agentID.rawValue, systemImage: "play.fill").foregroundStyle(.orange)
          case .completed(let agent):
            Label(agent.rawValue, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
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
        let current = try TaskBoard(graph: Self.plan, agents: [.init(id: "Agent")])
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
