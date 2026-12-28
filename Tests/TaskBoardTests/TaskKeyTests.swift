import Foundation
import TaskBoard
import TaskGraph
import Testing

/// Verifies key identity and hierarchy without starting a board or a worker.
@Suite struct TaskKeyTests {
  private struct Upload: PersistentTask {
    static let typeID = "recording/upload"
    mutating func perform(context: PersistentTaskContext<Self>) async throws {}
  }

  private struct Transcribe: PersistentTask {
    static let typeID = "recording/transcribe"
    mutating func perform(context: PersistentTaskContext<Self>) async throws {}
  }

  @Test func rootIdentityAndFactories() throws {
    let upload: TaskKey = .type(Upload.self)
    #expect(upload == "recording/upload")
    #expect(upload.parent == nil)
    #expect(upload != .type(Transcribe.self))
    #expect(Set([upload, TaskKey(Upload.typeID)]).count == 1)
    let unique = TaskKey.unique()
    #expect(unique != .unique())
    let data = try JSONEncoder().encode(unique)
    #expect(try JSONDecoder().decode(TaskKey.self, from: data) == unique)
  }

  @Test func hierarchyRespectsComponentBoundaries() {
    let recording: TaskKey = "recording"
    let session = recording.appending("123")
    let upload = session.appending("upload")
    #expect(upload.parent == session)
    #expect(session.parent == recording)
    #expect(recording.parent == nil)
    #expect(upload.isDescendant(of: session))
    #expect(upload.isDescendant(of: recording))
    #expect(!upload.isDescendant(of: upload))
    #expect(!session.isDescendant(of: upload))
    #expect(!upload.isDescendant(of: recording.appending("12")))
    #expect(upload != recording.appending("123/upload"))
    #expect(upload != TaskKey("recording/123/upload"))
    #expect(TaskKey("/") != TaskKey("~1"))
  }

  @Test(arguments: ["", "/", "//", "~", "~1", "a/b", "%2F", "録音🎙️", "\u{301}", "\u{600}"])
  func roundTrip(_ component: String) throws {
    let root = TaskKey(component)
    let child = root.appending(component)
    let data = try JSONEncoder().encode(child)
    let restored = try JSONDecoder().decode(TaskKey.self, from: data)
    #expect(restored == child)
    #expect(restored.parent == root)
    #expect(restored.isDescendant(of: root))
    #expect(root.parent == nil)
  }

  @Test func equivalentUnicodeHasTheSameDescendants() {
    let parent: TaskKey = "café"
    let equivalent: TaskKey = "cafe\u{301}"
    #expect(parent == equivalent)
    #expect(parent.appending("item").isDescendant(of: equivalent))
  }

  @Test func singleStringEncodingIsUnambiguous() throws {
    let key = TaskKey("a/b").appending("~").appending("")
    let data = try JSONEncoder().encode(key)
    #expect(try JSONDecoder().decode(String.self, from: data) == "a~1b/~0/")
    for malformed in ["a~", "a~2", "~/"] {
      let invalid = try JSONEncoder().encode(malformed)
      #expect(throws: DecodingError.self) { try JSONDecoder().decode(TaskKey.self, from: invalid) }
    }
  }

  @Test func querySelectsOnlyDescendantsAcrossRestoration() throws {
    var graph = TaskGraph<TaskKey, String>()
    let root: TaskKey = .type(Upload.self)
    let session = root.appending("42")
    try graph.insert(key: root, work: "root", dependsOn: [])
    let first = try graph.insert(key: session, work: "session", dependsOn: [])
    let second = try graph.insert(key: session.appending("chunk"), work: "chunk", dependsOn: [first])
    try graph.insert(key: .type(Transcribe.self), work: "other", dependsOn: [])
    let restored = try JSONDecoder().decode(TaskGraph<TaskKey, String>.self, from: JSONEncoder().encode(graph))
    #expect(restored.ids(matching: .descendants(of: root)) == [first, second])
    #expect(restored.ids(matching: .allOf(.ready, .descendants(of: root))) == [first])
    #expect(restored.count(matching: .key(.type(Upload.self))) == 1)
  }
}
