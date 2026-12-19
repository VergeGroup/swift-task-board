import SwiftUI

/// An editable board shared by a person and two optional workers.
@main
struct TaskGraphBoardApp: App {
  @State private var board = Board(plan: .init())

  var body: some Scene {
    Window("TaskGraph", id: "board") {
      BoardView(board: $board)
    }
    .windowResizability(.contentMinSize)
    .defaultSize(width: 1160, height: 640)
  }
}
