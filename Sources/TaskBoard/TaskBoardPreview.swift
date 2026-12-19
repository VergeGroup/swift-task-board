#if DEBUG && canImport(SwiftUI)
import SwiftUI
import TaskGraph

/// One person and one agent share a board. Publishing needs both branches.
private struct TaskBoardPreview: View {
  private static let plan = TaskGraph<String, String> {
    Parallel {
      Step(key: "review", work: "Review notes", assignee: "You")
      Step(key: "cover", work: "Upload cover")
    }
    Step(key: "publish", work: "Publish episode")
  }

  @State private var board = TaskBoard(graph: plan)
  @State private var graph = plan

  var body: some View {
    VStack(spacing: 12) {
      HStack {
        Text("Task Board").font(.headline)
        Spacer()
        Button("Reset") { board = TaskBoard(graph: Self.plan) }
      }
      Divider()
      ForEach(graph.nodes) { node in
        HStack {
          Text(node.work)
          Spacer()
          switch node.status {
          case .pending where node.isReady && node.assignee == "You":
            Button("Complete") {
              Task { [board] in
                guard let claim = try? await board.claim(node.id, by: "You") else { return }
                try? await board.finish(claim)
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
    .task(id: ObjectIdentifier(board)) { [board] in
      for await snapshot in await board.snapshots() { graph = snapshot }
    }
    .task(id: ObjectIdentifier(board)) { [board] in
      await TaskAgent(id: "Agent").run(on: board) { _, _ in
        try await Task.sleep(for: .seconds(2))
      }
    }
  }
}

#Preview("Task Board") {
  TaskBoardPreview()
}
#endif
