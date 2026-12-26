import CryptoKit
import Darwin
import Foundation

public struct NewTextDraftRecovery: Codable, Sendable {
  public struct Summary: Codable, Sendable, Identifiable {
    public let id: UUID
    public let revision: UUID
    public let origin: NewTextDraftOrigin
    public let kind: NewTextDraftKind
    public let basename: String
    fileprivate let base: Base?
  }

  fileprivate struct Base: Codable, Equatable, Sendable {
    let id: UUID
    let revision: UUID
    let publicationGeneration: UUID?

    init(_ draft: NewTextDraftSummary) {
      id = draft.id
      revision = draft.revision
      publicationGeneration = draft.publicationGeneration
    }
  }

  public let summary: Summary
  public let body: Data
}

public struct NewTextDraftRecoveryInventory: Sendable {
  public let available: [NewTextDraftRecovery.Summary]
  public let outdated: [NewTextDraftRecovery.Summary]
  public let unreadableCount: Int
}

extension NewTextDraftStore {
  static let recoveryDirectoryName = "recovery-v1"
  private static let maximumRecoveryBytes = TextEditorDocument.maximumBytes + 24 * 1_024

  /// Recovery is sealed separately from the publishable saved revision. A caller must admit
  /// the current account and scene and supply its unlocked device key for each operation.
  public func checkpoint(
    _ id: UUID, expectedCheckpoint: UUID?, account: CloudAccount, origin: NewTextDraftOrigin,
    kind: NewTextDraftKind, basename: String, body: Data, base: NewTextDraftSummary?,
    key: SymmetricKey
  ) throws -> NewTextDraftRecovery.Summary {
    let directory = try recoveryDirectory(account)
    if let base {
      guard let current = try load(base.id, account: account, kind: kind)?.summary,
        NewTextDraftRecovery.Base(current) == NewTextDraftRecovery.Base(base),
        current.origin.matchesLocation(origin)
      else { throw TextDraftError.changed }
    }
    let previous = try readRecovery(id, in: directory, account: account, key: key)
    let baseIdentity = base.map(NewTextDraftRecovery.Base.init)
    guard previous?.summary.revision == expectedCheckpoint else { throw TextDraftError.changed }
    if let previous {
      guard previous.summary.base == baseIdentity, previous.summary.kind == kind,
        previous.summary.origin.matchesLocation(origin)
      else { throw TextDraftError.changed }
    }
    if previous == nil, try entryNames(in: directory).count >= Self.maximumRecords {
      throw NewTextDraftError.inventoryLimit
    }
    let summary = NewTextDraftRecovery.Summary(
      id: id, revision: UUID(), origin: origin, kind: kind, basename: basename,
      base: baseIdentity)
    let snapshot = NewTextDraftRecovery(summary: summary, body: body)
    try storeRecovery(snapshot, account: account, key: key, in: directory)
    return summary
  }

  private func storeRecovery(
    _ snapshot: NewTextDraftRecovery, account: CloudAccount, key: SymmetricKey, in directory: URL
  ) throws {
    let id = snapshot.summary.id
    try validateRecovery(snapshot, account: account)
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let sealed = try AES.GCM.seal(
      encoder.encode(snapshot), using: key, authenticating: recoveryBinding(id, account: account))
    guard let bytes = sealed.combined, bytes.count <= Self.maximumRecoveryBytes else {
      throw TextDraftError.invalidRecord
    }
    try disk.createDirectory(try accountDirectory(account))
    try disk.createDirectory(directory)
    try disk.write(bytes, to: recoveryFile(id, in: directory))
  }

  /// Explicitly detach only an outdated checkpoint. Never make it the new base
  /// of the original draft, even if that draft subsequently reappears.
  public func recoverSeparately(
    _ summary: NewTextDraftRecovery.Summary, account: CloudAccount, key: SymmetricKey
  ) throws -> NewTextDraftRecovery {
    let original = try checkedRecovery(summary, account: account, key: key)
    do {
      _ = try recoveryBase(original.summary, account: account)
    } catch TextDraftError.changed {
      let copy = NewTextDraftRecovery(
        summary: .init(
          id: original.summary.id, revision: UUID(), origin: original.summary.origin,
          kind: original.summary.kind, basename: original.summary.basename, base: nil),
        body: original.body)
      try storeRecovery(copy, account: account, key: key, in: recoveryDirectory(account))
      return copy
    }
    throw TextDraftError.changed
  }

  public func listRecovery(account: CloudAccount, key: SymmetricKey?) throws
    -> NewTextDraftRecoveryInventory
  {
    let directory = try recoveryDirectory(account)
    let names = try entryNames(in: directory)
    guard let key else {
      return NewTextDraftRecoveryInventory(
        available: [], outdated: [], unreadableCount: names.count)
    }
    var available: [NewTextDraftRecovery.Summary] = []
    var outdated: [NewTextDraftRecovery.Summary] = []
    var unreadable = 0
    for name in names.sorted() {
      guard let id = UUID(uuidString: String(name.dropLast(6))),
        name == recoveryFile(id, in: directory).lastPathComponent
      else {
        unreadable += 1
        continue
      }
      do {
        if let snapshot = try readRecovery(id, in: directory, account: account, key: key) {
          do {
            _ = try recoveryBase(snapshot.summary, account: account)
            available.append(snapshot.summary)
          } catch TextDraftError.changed {
            outdated.append(snapshot.summary)
          }
        } else {
          unreadable += 1
        }
      } catch TextDraftError.invalidRecord {
        unreadable += 1
      }
    }
    return NewTextDraftRecoveryInventory(
      available: available, outdated: outdated, unreadableCount: unreadable)
  }

  public func openRecovery(
    _ summary: NewTextDraftRecovery.Summary, account: CloudAccount, key: SymmetricKey
  ) throws -> (NewTextDraftRecovery, SavedNewTextDraft?) {
    let snapshot = try checkedRecovery(summary, account: account, key: key)
    return (snapshot, try recoveryBase(snapshot.summary, account: account))
  }

  /// Discard requires the exact reviewed checkpoint, even when its base is outdated.
  public func discardRecovery(
    _ summary: NewTextDraftRecovery.Summary, account: CloudAccount, key: SymmetricKey
  ) throws {
    _ = try checkedRecovery(summary, account: account, key: key)
    try disk.remove(recoveryFile(summary.id, in: recoveryDirectory(account)))
  }

  private func recoveryBase(
    _ summary: NewTextDraftRecovery.Summary, account: CloudAccount
  ) throws -> SavedNewTextDraft? {
    guard let base = summary.base else { return nil }
    guard let current = try load(base.id, account: account, kind: summary.kind),
      NewTextDraftRecovery.Base(current.summary) == base,
      current.summary.origin.matchesLocation(summary.origin)
    else { throw TextDraftError.changed }
    return current
  }

  private func checkedRecovery(
    _ summary: NewTextDraftRecovery.Summary, account: CloudAccount, key: SymmetricKey
  ) throws -> NewTextDraftRecovery {
    guard
      let snapshot = try readRecovery(
        summary.id, in: recoveryDirectory(account), account: account, key: key),
      snapshot.summary.revision == summary.revision
    else { throw TextDraftError.changed }
    return snapshot
  }

  private func recoveryDirectory(_ account: CloudAccount) throws -> URL {
    try accountDirectory(account).appendingPathComponent(
      Self.recoveryDirectoryName, isDirectory: true)
  }

  private func recoveryFile(_ id: UUID, in directory: URL) -> URL {
    directory.appendingPathComponent(id.uuidString.lowercased() + ".draft", isDirectory: false)
  }

  private func recoveryBinding(_ id: UUID, account: CloudAccount) -> Data {
    Data(
      "raiun:new-text-draft-recovery:v1:\(account.id):\(id.uuidString):\(account.server.absoluteString)"
        .utf8)
  }

  private func readRecovery(
    _ id: UUID, in directory: URL, account: CloudAccount, key: SymmetricKey
  ) throws -> NewTextDraftRecovery? {
    guard try disk.exists(directory, isDirectory: true) else { return nil }
    let path = recoveryFile(id, in: directory)
    guard try disk.exists(path, isDirectory: false) else { return nil }
    let descriptor = Darwin.open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else { throw TextDraftError.localStorage }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard Darwin.fstat(descriptor, &info) == 0 else { throw TextDraftError.localStorage }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
      (1...Int64(Self.maximumRecoveryBytes)).contains(info.st_size)
    else { throw TextDraftError.invalidRecord }
    let bytes = try readExactly(Int(info.st_size), from: handle)
    do {
      let clear = try AES.GCM.open(
        AES.GCM.SealedBox(combined: bytes), using: key,
        authenticating: recoveryBinding(id, account: account))
      let snapshot = try PropertyListDecoder().decode(NewTextDraftRecovery.self, from: clear)
      guard snapshot.summary.id == id else { throw TextDraftError.invalidRecord }
      try validateRecovery(snapshot, account: account)
      return snapshot
    } catch { throw TextDraftError.invalidRecord }
  }

  private func validateRecovery(_ recovery: NewTextDraftRecovery, account: CloudAccount) throws {
    try recovery.summary.origin.validate(for: account)
    // Keep unfinished names and source bytes even if they cannot yet be used for a normal Save.
    guard recovery.summary.basename.utf8.count <= 255,
      recovery.body.count <= TextEditorDocument.maximumBytes,
      String(validating: recovery.body, as: UTF8.self) != nil
    else { throw TextDraftError.invalidRecord }
  }
}
