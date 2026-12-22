import SwiftUI
import TaskGraph

/// Human and agent reservations use the same identities in both editor modes.
struct AssigneePicker: View {
  @Binding var assignee: RunnerID?

  var body: some View {
    Picker("Assign to", selection: $assignee) {
      Text("Anyone").tag(nil as RunnerID?)
      Text("You").tag(Optional(Board.human))
      ForEach(Board.agents, id: \.self) { agent in
        Text(agent.rawValue).tag(Optional(agent))
      }
    }
  }
}

/// Displays a worker's current claim separately from its request for more work.
struct AgentControls: View {
  let session: AgentSession
  let agent: RunnerID
  let plan: Board.Plan
  @State private var stopping = false

  var body: some View {
    let active = session.isActive(agent)
    let current = plan.nodes.first { node in
      if case .running(let claim) = node.status { return claim.runnerID == agent }
      return false
    }
    HStack(spacing: 12) {
      Image(systemName: "cpu")
        .font(.title2)
        .foregroundStyle(active ? Color.indigo : .secondary)
      VStack(alignment: .leading, spacing: 3) {
        Text(agent.rawValue).font(.headline)
        Text(current?.work ?? (active ? "Waiting for work" : "Stopped"))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer()
      Button(active ? "Stop" : "Start", systemImage: active ? "stop.fill" : "play.fill") {
        if active {
          stopping = true
          Task {
            await session.stop(agent)
            stopping = false
          }
        } else {
          session.start(agent)
        }
      }
      .disabled(stopping)
      .accessibilityLabel("\(active ? "Stop" : "Start") \(agent.rawValue)")
      .help(active ? "Release the current task and stop" : "Request one eligible task at a time")
    }
    .frame(maxWidth: .infinity)
  }
}
