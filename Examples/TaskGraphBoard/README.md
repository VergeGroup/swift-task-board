# TaskGraphBoard

Build a graph, complete tasks by hand or share the work with two simulated agents. This macOS 14+ SwiftUI app uses the package's **TaskGraph** and **TaskBoard** products. The editor starts with no agents running.

Run `./script/build_and_run.sh` from this directory or open `Package.swift` in Xcode. Use `./script/build_and_run.sh --verify` to check that the app launches and `swift test` to run the board tests.

## Preview in Xcode

Open this example's `Package.swift`, then open [BoardView.swift](Sources/TaskGraphBoard/Views/BoardView.swift) and show the Canvas. Choose **Live agents** in live mode. Two agents start automatically and wait for you to complete **Review notes** before one can publish. **Podcast editor** and **Empty board** let you edit a graph by hand. Preview saves are separate from the app's saved graph.

## Build and finish a graph

1. Enter **Publish** and press Return. Add **Upload audio** and **Upload cover** the same way.
2. Select **Publish**. In **Depends on**, check both uploads. The arrows point from each prerequisite to the task that needs it. You can also drag each upload onto **Publish**.
3. Click the circle on **Upload audio**. **Publish** waits for the cover. Finish **Upload cover** and **Publish** becomes ready.
4. Select **Publish** and choose **Complete Task**. All three cards remain visible. **Reset Progress** lets you run through the same plan again.

Use **New Graph** (⌘N) to start over or load the [podcast example](Sources/TaskGraphBoard/Models/Podcast.swift) to explore parallel branches and a three-way join.

## Work with agents

1. Choose **Load Podcast Example** on the empty canvas. Select **Review notes** and set **Assign to** to **You**. You can reserve a task before its prerequisites finish.
2. Choose **Run with Agents** (⌘Return). Start Agent A and Agent B. Each requests one eligible task at a time and simulates four seconds of work. No uploads or other external actions take place.
3. Leave **Review notes** open until the two upload branches finish. Both agents wait. Select **Review notes** and click **Complete Task**. One agent takes **Publish episode**. After publishing, both agents can work on the two promotion tasks.
4. Once both agents are waiting, add one task assigned to **Anyone**. Watch one agent claim it while the other stays idle. **Stop** releases an unfinished task so an eligible agent can claim it. Explicit assignments survive a stop.
5. Choose **End Session** (⌘Return) to stop both workers and keep the edits and progress. **Undo** now rolls back that entire session.

You can also start on an empty board. During a session, choose **You** beside the new task field to reserve a task while you edit its dependencies. Change the assignee to **Anyone** when it can be picked up. Only pending tasks can be edited during a session.

## Change the plan

- Select a card and use the pencil to rename it. Check or uncheck prerequisites to add or remove links. Tasks that already depend on the selection are unavailable because they would create a cycle.
- **Delete Task** passes prerequisites on to the deleted task's dependents. Deleting B from A → B → C leaves A → C. To break the chain instead, uncheck B on C first.
- Outside a live session, adding an unfinished prerequisite to a completed task reopens it and any completed work that depends on it. Independent branches keep their progress.

## Save and resume

**Save** (⌘S) stores the graph, assignments, progress and selection locally, including during a session. Outside a session, **Restore** (⌘R) retrieves the latest explicit save, even after relaunching into an empty board. Interrupted tasks return to pending. Completed tasks retain the name of the person or agent who finished them. **Undo** (⌘Z) rolls back one board change, including a deletion, reset or restore.

[Board](Sources/TaskGraphBoard/Models/Board.swift) keeps the full graph, including completed tasks and their edges. [AgentSession](Sources/TaskGraphBoard/Models/AgentSession.swift) shares it through a single `GraphBoard`. The UI subscribes to snapshots. Workers request tasks directly through `TaskRunner`.
