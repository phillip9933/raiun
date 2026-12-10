import Foundation

public enum TextEditorError: Error, Equatable, Sendable {
  case notEditable, invalidSize, oversized, invalidVersion, versionMismatch, lengthMismatch
  case malformedUTF8, binaryContent
}

/// An in-memory text value, not download verification or permission to save a file.
/// The caller must supply bytes from the exact version-checked download and retain
/// account, item and lifecycle admission separately. No newline normalization occurs.
public struct TextEditorDocument: Sendable {
  public static let maximumBytes = 256 * 1_024

  public let item: CloudItem
  public let baseETag: String
  /// The editable body excludes the leading UTF-8 encoding mark, if present.
  public let text: String
  public let hasUTF8BOM: Bool
  public let encodedBytes: Data
  private let originalBytes: Data

  /// String equality is linguistic; a save decision must compare opaque UTF-8 bytes.
  public var hasChanges: Bool { encodedBytes != originalBytes }

  public static func validateEligibility(for item: CloudItem, mimeType: String? = nil) throws {
    _ = try validateSource(item)
    let suffix = (item.name as NSString).pathExtension.lowercased()
    guard mimeType?.hasPrefix("text/") == true || supportsTextExtension(suffix)
    else { throw TextEditorError.notEditable }
  }

  private static let textExtensions: Set<String> = [
    "txt", "md", "markdown", "json", "xml", "yaml", "yml", "csv", "log", "ini", "conf",
  ]

  static func supportsTextExtension(_ suffix: String) -> Bool {
    textExtensions.contains(suffix)
  }

  /// Response Content-Type can identify an extensionless text file after this preflight.
  static func validateSource(_ item: CloudItem) throws -> String {
    guard !item.isFolder, !item.isEncryptedBoundary else { throw TextEditorError.notEditable }
    guard let size = item.size, size >= 0 else { throw TextEditorError.invalidSize }
    guard size <= Int64(maximumBytes) else { throw TextEditorError.oversized }
    return try checkedVersion(item.etag)
  }

  public init(item: CloudItem, bytes: Data, verifiedETag: String, mimeType: String? = nil) throws {
    try Self.validateEligibility(for: item, mimeType: mimeType)
    let baseETag = try Self.checkedVersion(item.etag)
    _ = try Self.checkedVersion(verifiedETag)
    guard baseETag.utf8.elementsEqual(verifiedETag.utf8) else {
      throw TextEditorError.versionMismatch
    }
    guard bytes.count <= Self.maximumBytes else { throw TextEditorError.oversized }
    guard item.size == Int64(bytes.count) else { throw TextEditorError.lengthMismatch }
    let hasBOM = bytes.starts(with: Self.utf8BOM)
    let body = hasBOM ? Data(bytes.dropFirst(Self.utf8BOM.count)) : bytes
    guard let text = String(validating: body, as: UTF8.self) else {
      throw TextEditorError.malformedUTF8
    }
    try Self.validateText(text)
    // Verify lossless decoding as well as strict syntax, including an interior BOM.
    guard Data(text.utf8) == body else { throw TextEditorError.malformedUTF8 }
    self.item = item
    self.baseETag = baseETag
    self.text = text
    hasUTF8BOM = hasBOM
    encodedBytes = bytes
    originalBytes = bytes
  }

  public func replacingText(_ text: String) throws -> TextEditorDocument {
    let prefixBytes = hasUTF8BOM ? Self.utf8BOM.count : 0
    guard text.utf8.count <= Self.maximumBytes - prefixBytes else {
      throw TextEditorError.oversized
    }
    try Self.validateText(text)
    var bytes = hasUTF8BOM ? Self.utf8BOM : Data()
    bytes.append(contentsOf: text.utf8)
    return TextEditorDocument(source: self, text: text, bytes: bytes)
  }

  private init(source: TextEditorDocument, text: String, bytes: Data) {
    item = source.item
    baseETag = source.baseETag
    self.text = text
    hasUTF8BOM = source.hasUTF8BOM
    encodedBytes = bytes
    originalBytes = source.originalBytes
  }

  private static let utf8BOM = Data([0xef, 0xbb, 0xbf])

  private static func checkedVersion(_ version: String?) throws -> String {
    do { return try OpenCloudClient.strongETag(version) } catch {
      throw TextEditorError.invalidVersion
    }
  }

  static func validateText(_ text: String) throws {
    // Unlike Android's decoder alone, refuse binary C0/DEL controls. Tab, LF and
    // CR remain valid; printable Unicode and its original scalar sequence remain intact.
    guard
      !text.unicodeScalars.contains(where: {
        $0.value == 0x7f || ($0.value < 0x20 && ![0x09, 0x0a, 0x0d].contains($0.value))
      })
    else { throw TextEditorError.binaryContent }
  }
}
