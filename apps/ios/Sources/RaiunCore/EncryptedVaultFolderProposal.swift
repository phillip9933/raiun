import CryptoKit
import Foundation

public enum EncryptedVaultFolderMutationError: Error, Equatable, Sendable {
  case invalidName, occupied, reviewRequired
}

/// Review the generated name before creating a folder in the unlocked vault.
public struct EncryptedVaultFolderProposal: Sendable {
  public let id: UUID
  public let label: String
  public let name: String
  public let receipt: EncryptedCameraUploadReceipt
  public let receiptID: EncryptedCameraUploadID
  let parent: EncryptedDirectory
  let sessionEpoch: UUID
  let attempt = VaultMutationAttempt()

  public init(parent: EncryptedDirectory, name: String, sessionEpoch: UUID) throws {
    let nonce = UUID()
    id = nonce
    label = name
    self.name = try VaultMutationName.unique(name, nonce: nonce, preserveExtension: false)
    self.parent = parent
    self.sessionEpoch = sessionEpoch
    receipt = EncryptedCameraUploadReceipt(nonce: nonce)
    receiptID = VaultMutationName.receiptID(nonce, domain: "raiun-vault-folder-create-v1")
  }

  init(trashIn root: EncryptedDirectory, sessionEpoch: UUID) {
    let nonce = UUID()
    id = nonce
    label = EncryptedVaultTrash.folderName
    name = label
    parent = root
    self.sessionEpoch = sessionEpoch
    receipt = EncryptedCameraUploadReceipt(nonce: nonce)
    receiptID = VaultMutationName.receiptID(nonce, domain: "raiun-vault-trash-folder-v1")
  }

  public func matchesDestination(_ directory: EncryptedDirectory) -> Bool {
    parent.sameVaultLocation(as: directory)
  }
}

/// Review the generated name and the exact original version before moving it.
public struct EncryptedVaultMoveProposal: Sendable {
  public let id: UUID
  public let label: String
  public let name: String
  public let receipt: EncryptedCameraUploadReceipt
  public let receiptID: EncryptedCameraUploadID
  let original: EncryptedDirectoryEntry
  let source: EncryptedDirectory
  let destination: EncryptedDirectory
  let sessionEpoch: UUID
  let sourceETag: String
  let attempt = VaultMutationAttempt()

  public init(
    source: EncryptedDirectoryEntry, from parent: EncryptedDirectory,
    to destination: EncryptedDirectory, name: String, sessionEpoch: UUID
  ) throws {
    try self.init(
      source: source, from: parent, to: destination, name: name,
      sessionEpoch: sessionEpoch, nonce: UUID())
  }

  init(
    source: EncryptedDirectoryEntry, from parent: EncryptedDirectory,
    to destination: EncryptedDirectory, name: String, sessionEpoch: UUID, nonce: UUID
  ) throws {
    guard source.sessionEpoch == sessionEpoch, source.listedParent.sameVaultLocation(as: parent),
      parent.scope.hasSameIdentity(as: destination.scope),
      Self.routesAgree(parent, destination), !destination.lineage.contains(source.id),
      let sourceETag = source.strongETag, sourceETag.utf8.count <= 1_024
    else { throw EncryptedVaultFolderMutationError.reviewRequired }
    let direct = parent.url.appendingPathComponent(source.encodedName, isDirectory: false)
    let exact = direct.absoluteString.utf8.elementsEqual(source.listedURL.absoluteString.utf8)
    guard
      exact
        || (source.folder != nil && EncryptedRootMetadata.sameCollection(direct, source.listedURL))
    else { throw EncryptedVaultFolderMutationError.reviewRequired }
    if let folder = source.folder {
      guard Self.routesAgree(folder, destination),
        destination.lineage.count < EncryptedSpaceDirectoryClient.maximumDepth
      else { throw EncryptedVaultFolderMutationError.reviewRequired }
    }
    id = nonce
    label = name
    self.name = try VaultMutationName.unique(
      name, nonce: nonce, preserveExtension: source.folder == nil, replaceExistingSuffix: true)
    original = source
    self.source = parent
    self.destination = destination
    self.sessionEpoch = sessionEpoch
    self.sourceETag = sourceETag
    receipt = EncryptedCameraUploadReceipt(nonce: nonce)
    receiptID = VaultMutationName.receiptID(nonce, domain: "raiun-vault-move-v1")
  }

  public func matchesSource(_ directory: EncryptedDirectory) -> Bool {
    source.sameVaultLocation(as: directory)
  }

  public func matchesDestination(_ directory: EncryptedDirectory) -> Bool {
    destination.sameVaultLocation(as: directory)
  }

  func matchesOriginal(_ entry: EncryptedDirectoryEntry) -> Bool {
    entry.id == original.id && entry.sessionEpoch == sessionEpoch
      && entry.listedParent.sameVaultLocation(as: source)
      && entry.listedURL.absoluteString.utf8.elementsEqual(original.listedURL.absoluteString.utf8)
      && (entry.folder != nil) == (original.folder != nil)
      && entry.ciphertextBytes == original.ciphertextBytes
      && entry.strongETag?.utf8.elementsEqual(sourceETag.utf8) == true
  }

  private static func routesAgree(_ source: EncryptedDirectory, _ destination: EncryptedDirectory)
    -> Bool
  {
    let left = source.url.cloudPathSegments.map { Data($0.utf8) }
    let right = destination.url.cloudPathSegments.map { Data($0.utf8) }
    let rootDepth = left.count - source.lineage.count + 1
    let sharedPath = zip(left, right).prefix(while: { $0.0 == $0.1 }).count
    let sharedLineage = zip(source.lineage, destination.lineage).prefix(while: { $0.0 == $0.1 })
      .count
    return rootDepth >= 1 && rootDepth == right.count - destination.lineage.count + 1
      && sharedPath - rootDepth + 1 == sharedLineage
      && Set(source.lineage).intersection(destination.lineage).count == sharedLineage
  }
}

actor VaultMutationAttempt {
  private var consumed = false

  func checkUnused() throws {
    guard !consumed else { throw EncryptedVaultFolderMutationError.reviewRequired }
  }

  func consume() throws {
    try checkUnused()
    consumed = true
  }
}

enum VaultMutationName {
  static func unique(
    _ label: String, nonce: UUID, preserveExtension: Bool, replaceExistingSuffix: Bool = false
  ) throws -> String {
    let suffix = "-" + nonce.uuidString.lowercased()
    let normalized = label.precomposedStringWithCompatibilityMapping
    for spelling in [label, normalized] {
      guard spelling == spelling.trimmingCharacters(in: .whitespacesAndNewlines),
        !spelling.hasSuffix("."), !spelling.contains(where: { "<>:\"|?*".contains($0) }),
        (try? EndpointPolicy.validateName(spelling)) != nil, !isReserved(spelling)
      else { throw EncryptedVaultFolderMutationError.invalidName }
    }
    let extensionName = preserveExtension ? (label as NSString).pathExtension : ""
    let stem = extensionName.isEmpty ? label : (label as NSString).deletingPathExtension
    let base = replaceExistingSuffix ? withoutExactNonce(stem) : stem
    let proposed = base + suffix + (extensionName.isEmpty ? "" : "." + extensionName)
    // The padded rclone filename and base32 encoding must fit a 255-byte leaf.
    guard proposed.utf8.count <= 143 else { throw EncryptedVaultFolderMutationError.invalidName }
    return proposed
  }

  private static func withoutExactNonce(_ stem: String) -> String {
    let suffix = stem.suffix(37)
    let nonce = String(suffix.dropFirst())
    guard stem.count > 37, suffix.first == "-", let uuid = UUID(uuidString: nonce),
      uuid.uuidString.lowercased() == nonce
    else { return stem }
    return String(stem.dropLast(37))
  }

  private static func isReserved(_ name: String) -> Bool {
    let stem = name.prefix(while: { $0 != "." })
      .trimmingCharacters(in: .whitespaces).uppercased()
    if ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(stem) { return true }
    guard stem.count == 4, let digit = stem.last else { return false }
    return (stem.hasPrefix("COM") || stem.hasPrefix("LPT")) && "123456789¹²³".contains(digit)
  }

  static func receiptID(_ nonce: UUID, domain: String) -> EncryptedCameraUploadID {
    EncryptedCameraUploadID(digest: Data(SHA256.hash(data: Data("\(domain)/\(nonce)".utf8))))
  }
}
