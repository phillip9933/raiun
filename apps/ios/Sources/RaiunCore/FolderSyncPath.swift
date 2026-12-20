import Foundation

/// Relative to the original two grants. Never resolve a name supplied by the UI
/// as a path or carry history from a deleted folder into a replacement.
public struct FolderSyncPath: Codable, Equatable, Sendable {
  public struct Step: Codable, Equatable, Sendable {
    public let name: String
    public let localID: Data
    public let remoteID: String

    public static func == (lhs: Step, rhs: Step) -> Bool {
      lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.localID == rhs.localID
        && lhs.remoteID.utf8.elementsEqual(rhs.remoteID.utf8)
    }
  }

  public private(set) var steps: [Step] = []
  public init() {}

  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    let decoded = try values.decode([Step].self, forKey: .steps)
    for step in decoded {
      self = try appending(name: step.name, localID: step.localID, remoteID: step.remoteID)
    }
  }

  public func appending(name: String, localID: Data, remoteID: String) throws -> Self {
    guard steps.count < 64, FolderSyncReview.validLocalEditName(name),
      steps.reduce(name.utf8.count, { $0 + $1.name.utf8.count + 1 }) <= 4096,
      localID.count == 32, !remoteID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      remoteID.utf8.count <= 4096,
      !remoteID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      !steps.contains(where: {
        $0.localID == localID || $0.remoteID.utf8.elementsEqual(remoteID.utf8)
      })
    else { throw FolderSyncReview.Failure.invalidEntry }
    var child = self
    child.steps.append(Step(name: name, localID: localID, remoteID: remoteID))
    return child
  }

  public var parent: Self {
    var result = self
    _ = result.steps.popLast()
    return result
  }

  public func label(relativeTo root: String) -> String {
    ([root] + steps.map(\.name)).joined(separator: " / ")
  }
}
