// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "TaskGraphBoard",
  platforms: [.macOS(.v14)],
  dependencies: [.package(name: "swift-task-board", path: "../..")],
  targets: [
    .executableTarget(
      name: "TaskGraphBoard",
      dependencies: [
        .product(name: "TaskGraph", package: "swift-task-board"),
        .product(name: "TaskBoard", package: "swift-task-board")
      ]
    ),
    .testTarget(
      name: "TaskGraphBoardTests",
      dependencies: [
        "TaskGraphBoard",
        .product(name: "TaskGraph", package: "swift-task-board"),
        .product(name: "TaskBoard", package: "swift-task-board")
      ]
    )
  ]
)
