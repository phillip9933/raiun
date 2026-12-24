import Foundation

/// Graph inventory for a server-declared encrypted Space. The advertised root
/// needs a new server check and authenticated integrity proof before any vault operation.
public struct EncryptedSpaceLocator: Identifiable, Sendable {
  public let accountID: String
  public let server: URL
  public let id: String
  public let name: String
  public let rootItemID: String
  let advertisedRoot: URL
  var projectPresentation: CloudSpacePresentation? = nil
  public internal(set) var isProject = false
}
