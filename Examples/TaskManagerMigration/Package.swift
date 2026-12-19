// swift-tools-version: 6.0
import PackageDescription

// Only this example resolves the legacy package. Applications keep their own pin.
let package = Package(
  name: "TaskManagerMigration",
  platforms: [.macOS(.v13), .iOS(.v16)],
  dependencies: [
    .package(name: "swift-task-board", path: "../.."),
    .package(
      url: "https://github.com/VergeGroup/swift-concurrency-task-manager.git",
      "3.5.0"..<"5.0.0"
    ),
  ],
  targets: [
    .target(
      name: "TaskManagerMigration",
      dependencies: [
        .product(name: "ConcurrencyTaskManager", package: "swift-concurrency-task-manager"),
        .product(name: "TaskGraph", package: "swift-task-board"),
        .product(name: "TaskBoard", package: "swift-task-board"),
      ]
    ),
    .testTarget(
      name: "TaskManagerMigrationTests",
      dependencies: [
        "TaskManagerMigration",
        .product(name: "ConcurrencyTaskManager", package: "swift-concurrency-task-manager"),
        .product(name: "TaskGraph", package: "swift-task-board"),
        .product(name: "TaskBoard", package: "swift-task-board"),
      ]
    ),
  ]
)
