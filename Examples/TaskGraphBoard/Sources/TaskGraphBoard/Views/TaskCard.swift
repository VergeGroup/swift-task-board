import SwiftUI
import TaskGraph

/// A draggable task with separate controls for selection and completion.
struct TaskCard: View {
  let node: Board.Plan.Node
  let live: Bool
  let selected: Bool
  let select: () -> Void
  let edit: (Board.Edit) -> Void

  @State private var targeted = false
  @State private var hovering = false

  private var tint: Color {
    switch node.status {
    case .completed: .teal
    case .running: .orange
    case .failed: .red
    case .pending: node.isReady ? .indigo : .secondary
    }
  }

  private var status: String {
    switch node.status {
    case .completed(let agent): "Done · \(agent.rawValue)"
    case .running(let claim): claim.runnerID.rawValue
    case .failed: "Failed"
    case .pending:
      if let assignee = node.assignee { assignee.rawValue }
      else { node.isReady ? "Ready" : "Waiting" }
    }
  }

  private var symbol: String {
    switch node.status {
    case .completed: "checkmark.circle.fill"
    case .running: "play.circle.fill"
    case .failed: "exclamationmark.triangle"
    case .pending: node.isReady ? "person.fill" : "clock"
    }
  }

  var body: some View {
    let outline = RoundedRectangle(cornerRadius: 12)
    Button(action: select) {
      VStack(alignment: .leading, spacing: 8) {
        Label(status, systemImage: node.key.rawValue)
          .font(.callout.weight(.medium))
          .lineLimit(1)
          .padding(.trailing, 16)
          .foregroundStyle(.secondary, tint)
        Text(node.work).font(.headline).lineLimit(2)
      }
      .padding(14)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(tint.opacity(node.isReady ? 0.09 : 0.05), in: outline)
      .overlay {
        outline.strokeBorder(
          targeted || selected ? Color.accentColor : tint.opacity(0.42),
          lineWidth: targeted ? 3 : selected ? 2 : 1
        )
      }
      .contentShape(outline)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .help(node.work)
    .draggable(TaskLink(source: node.id))
    .dropDestination(for: TaskLink.self) { links, _ in
      guard let link = links.first, link.source != node.id, !live || node.status == .pending else { return false }
      edit(.setDependencies(node.dependencies.union([link.source]), for: node.id))
      return true
    } isTargeted: { targeted = $0 }
    .overlay(alignment: .topTrailing) {
      if node.canCompleteByHand {
        Button {
          edit(.finish(node.id))
        } label: {
          Image(systemName: hovering ? "checkmark.circle.fill" : "circle")
            .font(.title2)
            .foregroundStyle(tint)
            .padding(9)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Complete \(node.work)")
        .help("Complete \(node.work)")
      } else {
        Image(systemName: symbol)
          .font(.title2)
          .foregroundStyle(tint)
          .padding(9)
          .accessibilityHidden(true)
          .allowsHitTesting(false)
      }
    }
    .contextMenu {
      Button("Complete Task", systemImage: "checkmark.circle") { edit(.finish(node.id)) }
        .disabled(!node.canCompleteByHand)
      Button("Delete Task", systemImage: "trash", role: .destructive) { edit(.delete(node.id)) }
        .disabled(live && node.status != .pending)
    }
  }
}

/// Dragging transfers only the identity of the prerequisite.
private struct TaskLink: Transferable, Codable {
  let source: TaskNodeID

  static var transferRepresentation: some TransferRepresentation {
    CodableRepresentation(contentType: .json)
  }
}
