import SwiftUI
import TaskGraph

/// Edits one graph by hand or shares it with workers during a live session.
struct BoardView: View {
  @Binding var board: Board
  @State private var history: [Board] = []
  @State private var session: AgentSession?
  @State private var editing = false
  @State private var newTitle = ""
  @State private var newAssignee: RunnerID?
  @FocusState private var addingTask: Bool
  @State private var errorMessage: String?
  @State private var justSaved = false
  @AppStorage("snapshot") private var snapshot = Data()

  var body: some View {
    VStack(spacing: 0) {
      if let session {
        agentBar(session)
        Divider()
      }
      if let node = board.selectedNode {
        HStack(spacing: 0) {
          VStack(spacing: 0) {
            HStack(spacing: 24) {
              composer
              Spacer(minLength: 0)
              progress
            }
            .padding(20)

            DependencyView(board: board, selection: $board.selection, live: session != nil, edit: edit)

            Text("Select a task to edit it. Drag a prerequisite onto the task that needs it.")
              .foregroundStyle(.secondary)
              .padding(.vertical, 16)
          }
          Divider()
          TaskInspector(board: board, node: node, live: session != nil, edit: edit)
            .frame(width: 270)
        }
      } else {
        VStack(spacing: 16) {
          Image(systemName: "point.3.connected.trianglepath.dotted")
            .font(.system(size: 42, weight: .light))
            .foregroundStyle(.indigo)
          Text("Build a task graph").font(.largeTitle.bold())
          Text("Add tasks, connect them, then complete each one as it becomes ready.")
            .foregroundStyle(.secondary)
          composer.padding(.top, 8)
          if session == nil {
            Button("Load Podcast Example") { replace(with: .podcast) }
              .buttonStyle(.link)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }

      if !board.plan.isEmpty || !history.isEmpty {
        Divider()
        footer
      }
    }
    .frame(minWidth: 940, minHeight: 560)
    .defaultFocus($addingTask, true)
    .onChange(of: board) { justSaved = false }
    .onDisappear { if let session { endSession(session) } }
    .toolbar {
      Button {
        if let session {
          endSession(session)
        } else {
          session = AgentSession(board)
        }
      } label: {
        Label(
          session == nil ? "Run with Agents" : "End Session",
          systemImage: session == nil ? "play.circle" : "stop.circle"
        )
        .labelStyle(.titleAndIcon)
      }
      .keyboardShortcut(.return, modifiers: .command)
      .help(session == nil ? "Open agent controls" : "Stop agents and keep completed work")
      Button(justSaved ? "Saved" : "Save", systemImage: justSaved ? "checkmark" : "square.and.arrow.down") {
        do {
          snapshot = try JSONEncoder().encode(board)
          justSaved = true
        } catch {
          errorMessage = error.localizedDescription
        }
      }
      .keyboardShortcut("s")
      .help("Save this graph and its progress locally")
      .disabled(board.plan.isEmpty)
      Button("Restore", systemImage: "clock.arrow.circlepath") {
        do {
          replace(with: try JSONDecoder().decode(Board.self, from: snapshot))
        } catch {
          errorMessage = error.localizedDescription
        }
      }
      .keyboardShortcut("r")
      .help("Restore the last saved graph and its progress")
      .disabled(snapshot.isEmpty || session != nil)
    }
    .disabled(editing)
    .alert("Cannot Update Graph", isPresented: Binding(
      get: { errorMessage != nil },
      set: { if !$0 { errorMessage = nil } }
    )) {
      Button("OK") {}
    } message: {
      Text(errorMessage ?? "")
    }
  }

  private func agentBar(_ run: AgentSession) -> some View {
    HStack(spacing: 20) {
      ForEach(Board.agents, id: \.self) { agent in
        AgentControls(session: run, agent: agent, plan: board.plan)
        Divider().frame(height: 34)
      }
      Text("Agents take 4 seconds per task. Assign a task to yourself to finish it by hand.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(width: 220, alignment: .leading)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 12)
    .background(.background)
    .task(id: ObjectIdentifier(run)) {
      for await graph in await run.board.snapshots() {
        guard !Task.isCancelled, session === run else { return }
        board.plan = graph
        if let id = board.selection, graph[id] == nil { board.selection = graph.nodes.first?.id }
      }
    }
  }

  private var composer: some View {
    HStack {
      TextField("New task name", text: $newTitle)
        .textFieldStyle(.roundedBorder)
        .frame(minWidth: 140, idealWidth: 180, maxWidth: 240)
        .focused($addingTask)
        .onSubmit(addTask)
      if session != nil {
        AssigneePicker(assignee: $newAssignee).labelsHidden().frame(width: 108)
      }
      Button("Add Task", systemImage: "plus", action: addTask)
        .buttonStyle(.borderedProminent)
        .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    .controlSize(.large)
  }

  private var completed: Int { board.plan.nodes.count { $0.status.isCompleted } }

  private var progress: some View {
    let total = board.plan.count
    let done = completed
    return VStack(alignment: .trailing, spacing: 6) {
      Text(done == total ? "All tasks complete" : "\(done) of \(total) complete")
        .font(.headline.monospacedDigit())
      ProgressView(value: Double(done), total: Double(total))
        .tint(.teal)
        .accessibilityHidden(true)
        .frame(width: 145)
    }
  }

  private var footer: some View {
    HStack(spacing: 12) {
      if session == nil {
        Button("New Graph", systemImage: "doc.badge.plus") {
          newTitle = ""
          replace(with: Board(plan: .init()))
          addingTask = true
        }
        .keyboardShortcut("n")
        .disabled(board.plan.isEmpty)
        if !board.plan.isEmpty {
          Button("Load Example") { replace(with: .podcast) }
        }
      }
      Spacer()
      if !board.plan.isEmpty {
        let ready = board.plan.readyIDs.count
        let waiting = board.plan.nodes.count { $0.status == .pending && !$0.isReady }
        Label("\(ready) ready", systemImage: "circle").foregroundStyle(.indigo)
        Label("\(waiting) waiting", systemImage: "clock").foregroundStyle(.secondary)
        if session != nil {
          let running = board.plan.nodes.count { if case .running = $0.status { true } else { false } }
          Label("\(running) running", systemImage: "play.circle").foregroundStyle(.orange)
        }
      }
      Spacer()
      if session == nil {
        Button("Undo", systemImage: "arrow.uturn.backward") {
          if let previous = history.popLast() { board = previous }
        }
        .keyboardShortcut("z")
        .disabled(history.isEmpty)
        Button("Reset Progress") {
          var next = board
          next.plan.resetProgress()
          replace(with: next)
        }
        .disabled(completed == 0)
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
  }

  private func addTask() {
    let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { return }
    edit(.add(title, assignee: session == nil ? nil : newAssignee))
    newTitle = ""
    addingTask = true
  }

  private func edit(_ change: Board.Edit) {
    if let session {
      editing = true
      Task {
        defer { editing = false }
        do {
          if let id = try await session.apply(change) { board.selection = id }
        } catch { report(error) }
      }
    } else {
      do {
        var next = board
        try next.apply(change)
        replace(with: next)
      } catch { report(error) }
    }
  }

  private func report(_ error: Error) {
    switch error {
    case TaskGraphError.cyclicDependency:
      errorMessage = "That link would make a task depend on itself."
    case TaskGraphError.invalidStatus, TaskGraphError.unknownNode:
      errorMessage = "Another participant already updated this task."
    default:
      errorMessage = error.localizedDescription
    }
  }

  private func endSession(_ run: AgentSession) {
    editing = true
    Task {
      let final = await run.end()
      guard session === run else { return }
      session = nil
      board.plan = final
      if run.original != board { history.append(run.original) }
      editing = false
    }
  }

  private func replace(with next: Board) {
    guard next != board else { return }
    history.append(board)
    board = next
  }
}

#if DEBUG
/// Gives each canvas an editable graph and keeps preview saves separate from the app.
private struct BoardPreview: View {
  @State private var board: Board
  @State private var session: AgentSession?

  init(_ board: Board, runAgents: Bool = false) {
    _board = State(initialValue: board)
    _session = State(initialValue: runAgents ? AgentSession(board) : nil)
  }

  var body: some View {
    BoardView(board: $board, previewSession: session)
      .defaultAppStorage(UserDefaults(suiteName: "TaskGraphBoard.Previews")!)
      .frame(width: 1160, height: 640)
      .onAppear {
        for id in Board.agents { session?.start(id) }
      }
  }
}

private extension BoardView {
  /// Start directly in a live session even when the canvas hides the window toolbar.
  init(board: Binding<Board>, previewSession: AgentSession?) {
    self.init(board: board)
    _session = State(initialValue: previewSession)
  }
}

#Preview("Live agents") {
  BoardPreview(Board(plan: Board.Plan {
    Parallel {
      Step(key: .notes, work: "Review notes", assignee: Board.human)
      Step(key: .audio, work: "Upload mix")
      Step(key: .cover, work: "Upload cover")
    }
    Step(key: .publication, work: "Publish episode")
    Parallel {
      Step(key: .promotion, work: "Email listeners")
      Step(key: .promotion, work: "Share link")
    }
  }), runAgents: true)
}

#Preview("Podcast editor") {
  BoardPreview(.podcast)
}

#Preview("Empty board") {
  BoardPreview(Board(plan: .init()))
}
#endif
