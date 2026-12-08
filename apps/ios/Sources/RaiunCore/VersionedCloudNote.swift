import Foundation

/// Opaque note bytes and the version they were read from. This value is not permission to write.
public struct VersionedCloudNote: Sendable {
  public static let maximumBytes = TextEditorDocument.maximumBytes
  public static let contentType = "application/octet-stream"

  public let item: CloudItem
  public let baseETag: String
  public let encodedBytes: Data
  private let sourceBytes: Data

  public var hasChanges: Bool { encodedBytes != sourceBytes }

  /// The caller must supply bytes from the exact version-checked download.
  public init(item: CloudItem, bytes: Data, verifiedETag: String) throws {
    let version = try Self.sourceVersion(item)
    guard let verified = try? OpenCloudClient.strongETag(verifiedETag) else {
      throw TextEditorError.invalidVersion
    }
    guard version.utf8.elementsEqual(verified.utf8) else {
      throw TextEditorError.versionMismatch
    }
    guard item.size == Int64(bytes.count) else { throw TextEditorError.lengthMismatch }
    _ = try Self.decode(bytes)
    self.item = item
    baseETag = version
    encodedBytes = bytes
    sourceBytes = bytes
  }

  /// Supply a snapshot from the admitted note renderer. That renderer owns schema validation.
  public func replacingSnapshot(_ bytes: Data) throws -> Self {
    _ = try Self.decode(bytes)
    return Self(source: self, bytes: bytes)
  }

  private init(source: Self, bytes: Data) {
    item = source.item
    baseETag = source.baseETag
    encodedBytes = bytes
    sourceBytes = source.sourceBytes
  }

  static func sourceVersion(_ item: CloudItem) throws -> String {
    guard hasNoteExtension(item.name), hasNoteExtension(item.url.lastPathComponent) else {
      throw TextEditorError.notEditable
    }
    return try TextEditorDocument.validateSource(item)
  }

  static func hasNoteExtension(_ name: String) -> Bool {
    (name as NSString).pathExtension.lowercased() == "ocnote"
  }

  static func decode(_ bytes: Data) throws -> String {
    guard bytes.count <= maximumBytes else { throw TextEditorError.oversized }
    guard !bytes.starts(with: [0xef, 0xbb, 0xbf]),
      let text = String(validating: bytes, as: UTF8.self), Data(text.utf8) == bytes
    else { throw TextEditorError.malformedUTF8 }
    try TextEditorDocument.validateText(text)
    return text
  }
}
