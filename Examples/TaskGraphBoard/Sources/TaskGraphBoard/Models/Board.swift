import Foundation
import TaskGraph

/// The editor's complete graph, including assignments and progress.
struct Board: Codable, Equatable {
  /// Keys supply icons for the example. Repeated keys do not imply an ordering.
  enum Part: String, Codable, Sendable {
    case task = "checklist"
    case audio = "waveform"
    case cover = "photo"
    case notes = "note.text"
    case publication = "dot.radiowaves.left.and.right"
    case promotion = "paperplane"
  }

  typealias Plan = TaskGraph<Part, String>
  static let human: RunnerID = "You"
  static let agents: [RunnerID] = ["Agent A", "Agent B"]

  /// An action from the canvas or inspector, shared by the editor and the live board.
  enum Edit {
    case add(String, assignee: RunnerID? = nil)
    case rename(TaskNodeID, String)
    case delete(TaskNodeID)
    case setDependencies(Set<TaskNodeID>, for: TaskNodeID)
    case assign(TaskNodeID, to: RunnerID?)
    case finish(TaskNodeID)
    case retry(TaskNodeID)
  }

  var plan: Plan
  var selection: TaskNodeID?

  init(plan: Plan) {
    self.plan = plan
    selection = plan.nodes.first?.id
  }

  var selectedNode: Plan.Node? {
    selection.flatMap { plan[$0] } ?? plan.nodes.first
  }

  /// Old saves contain the original plan and a destructive working copy.
  /// Migrate their completions once and release any interrupted live claims.
  init(from decoder: Decoder) throws {
    enum Keys: CodingKey { case plan, remaining, selection }
    let values = try decoder.container(keyedBy: Keys.self)
    plan = try values.decode(Plan.self, forKey: .plan)
    selection = try values.decodeIfPresent(TaskNodeID.self, forKey: .selection)
    plan.recoverInterruptedTasks()
    if let remaining = try values.decodeIfPresent(Plan.self, forKey: .remaining) {
      for node in plan.nodes where remaining[node.id] == nil {
        try apply(.finish(node.id))
      }
    }
  }

  mutating func apply(_ edit: Edit) throws {
    switch edit {
    case .add(let title, let assignee):
      let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { return }
      selection = try plan.insert(key: .task, work: name, dependsOn: [], assignee: assignee)
    case .rename(let id, let title):
      let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { return }
      try editPlan { try $0.update(id, work: name) }
    case .delete(let id):
      try editPlan { _ = try $0.cancel(id) }
      if selection == id { selection = plan.nodes.first?.id }
    case .setDependencies(let dependencies, let id):
      try editPlan { try $0.setDependencies(dependencies, for: id) }
      selection = id
    case .assign(let id, let assignee):
      try plan.assign(id, to: assignee)
    case .finish(let id):
      let claim = try plan.claim(id, by: Self.human)
      try plan.finish(claim)
    case .retry(let id):
      try plan.retry(id)
    }
  }

  /// Structural edits outside a live session can reopen completed branches.
  /// Replay attempts in dependency order, retaining the original finisher.
  private mutating func editPlan(_ edit: (inout Plan) throws -> Void) throws {
    var next = plan
    next.resetProgress()
    try edit(&next)
    for node in next.nodes where next.readyIDs.contains(node.id) {
      switch plan[node.id]?.status {
      case .completed(let agent):
        let claim = try next.claim(node.id, by: agent)
        try next.finish(claim)
      case .failed(let message):
        let claim = try next.claim(node.id, by: node.assignee ?? Self.human)
        try next.fail(claim, message: message)
      default:
        break
      }
    }
    plan = next
  }
}

extension Board.Plan.Node {
  /// Only open tasks and tasks reserved for the person can be completed by hand.
  var canCompleteByHand: Bool {
    isReady && (assignee == nil || assignee == Board.human)
  }
}
