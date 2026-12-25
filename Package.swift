// swift-tools-version: 6.4

import PackageDescription

let package = Package(
  name: "swift-task-board",
  platforms: [
    .macOS(.v13),
    .iOS(.v16),
    .tvOS(.v16),
    .watchOS(.v10),
    .visionOS(.v1),
  ],
  products: [
    .library(name: "TaskGraph", targets: ["TaskGraph"]),
    .library(name: "TaskBoard", targets: ["TaskBoard"]),
  ],
  targets: [
    .target(name: "TaskGraph"),
    .target(name: "TaskBoard", dependencies: ["TaskGraph"]),
    .testTarget(name: "TaskGraphTests", dependencies: ["TaskGraph"]),
    .testTarget(name: "TaskBoardTests", dependencies: ["TaskBoard", "TaskGraph"]),
  ],
  swiftLanguageModes: [.v6]
)
