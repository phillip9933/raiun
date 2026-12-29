import FileProvider
import Foundation

#if !DEBUG || !targetEnvironment(simulator)
  #error("Verify Files delivery with synthetic data in a Debug simulator first.")
#endif

enum FilesDomain {
  static let group = "group.app.raiun.ios.files"
  static let name = "Raiun Copies"
  static let prefix = "raiun.copies."

  static func storage() throws -> FilesSnapshot {
    guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    else { throw CocoaError(.fileReadNoPermission) }
    return FilesSnapshot(root: root)
  }

  static func identifier(_ id: UUID) -> NSFileProviderDomainIdentifier {
    NSFileProviderDomainIdentifier(rawValue: prefix + id.uuidString)
  }

  static func uuid(_ identifier: NSFileProviderDomainIdentifier) -> UUID? {
    let suffix = identifier.rawValue.dropFirst(prefix.count)
    guard let id = UUID(uuidString: String(suffix)), Self.identifier(id) == identifier
    else { return nil }
    return id
  }
}
