import Foundation
import TaskGraph

/// A hierarchical identifier for grouping work independently of execution order.
///
/// Each initializer argument or appended string contributes one component.
/// For example, `TaskKey("audio/42")` and `TaskKey("audio").appending("42")`
/// identify different groups. Use Codable to preserve the hierarchy.
public struct TaskKey: Hashable, Sendable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
  private let storage: String

  /// Creates a root key from a single component, including any literal slashes.
  public init(_ value: String) {
    storage = Self.escape(value)
  }

  public init(stringLiteral value: String) {
    self.init(value)
  }

  private init(encoded: String) {
    storage = encoded
  }

  /// Uses the task's stable schema identifier as a single root component.
  public static func type<T: PersistentTask>(_ type: T.Type) -> Self {
    Self(type.typeID)
  }

  /// Creates an independent key. Keep the returned value to address it again.
  public static func unique() -> Self {
    Self(UUID().uuidString)
  }

  /// Returns a direct child, preserving empty components.
  public func appending(_ component: String) -> Self {
    Self(encoded: storage + "/" + Self.escape(component))
  }

  /// The immediate ancestor, or nil for a root key.
  public var parent: Self? {
    guard let separator = storage.unicodeScalars.lastIndex(of: "/") else { return nil }
    return Self(encoded: String(storage.unicodeScalars[..<separator]))
  }

  /// Returns true only for strict descendants of the supplied key.
  public func isDescendant(of ancestor: Self) -> Bool {
    // Match the separator even if a leading combining mark joins it in one Character.
    storage.utf8.starts(with: (ancestor.storage + "/").utf8)
  }

  public var description: String { storage }

  // Normalize before comparing byte prefixes so equality and ancestry agree.
  // Escape the two reserved scalars using JSON Pointer's component rules.
  private static func escape(_ component: String) -> String {
    var result = ""
    for scalar in component.precomposedStringWithCanonicalMapping.unicodeScalars {
      switch scalar {
      case "~": result += "~0"
      case "/": result += "~1"
      default: result.unicodeScalars.append(scalar)
      }
    }
    return result
  }

  /// Snapshot records use the same single string as Codable.
  var encodedValue: String { storage }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(encodedValue)
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    let value = try container.decode(String.self)
    guard let key = Self(validating: value) else {
      throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid task key escape.")
    }
    self = key
  }

  init?(validating value: String) {
    var scalars = value.unicodeScalars.makeIterator()
    while let scalar = scalars.next() {
      guard scalar == "~" else { continue }
      switch scalars.next() {
      case "0", "1": break
      default: return nil
      }
    }
    storage = value.precomposedStringWithCanonicalMapping
  }
}

extension TaskGraph.Query where Key == TaskKey {
  /// Selects keys below an ancestor at any depth, excluding the ancestor itself.
  public static func descendants(of ancestor: TaskKey) -> Self {
    .matching { $0.key.isDescendant(of: ancestor) }
  }
}
