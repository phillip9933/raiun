import Foundation

/// One ordinary path in a single account and folder pair. The caller must
/// bind both inventories and the last verified pair to that exact path.
/// These suggestions never authorize a write or propagate a deletion.
public enum FolderSyncDecision: Equatable, Sendable {
  public struct Local: Equatable, Sendable {
    public let sha256: String

    public let size: Int64?

    // A live provider identity is required for unattended edits. Receipts
    // compare content and never persist this transient Files identifier.
    private(set) var providerIdentity: Data?

    func identified(by identity: Data) -> Self {
      var copy = self
      copy.providerIdentity = identity
      return copy
    }

    // Receipts from previous comparisons contain only the content digest.
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.sha256 == rhs.sha256 }

    public init?(sha256: String, size: Int64? = nil) {
      if let size, size < 0 { return nil }
      self.size = size
      guard sha256.utf8.count == 64,
        sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { return nil }
      self.sha256 = sha256
    }
  }

  public struct Remote: Equatable, Sendable {
    public let resourceID: String
    public let etag: String

    public let size: Int64?

    public init?(resourceID: String, etag: String?, size: Int64? = nil) {
      if let size, size < 0 { return nil }
      self.size = size
      guard resourceID.utf8.count <= 4_096,
        !resourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        !resourceID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
        let tag = try? OpenCloudClient.strongETag(etag)
      else { return nil }
      self.resourceID = resourceID
      self.etag = tag
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.resourceID.utf8.elementsEqual(rhs.resourceID.utf8)
        && lhs.etag.utf8.elementsEqual(rhs.etag.utf8)
    }
  }

  public struct Baseline: Equatable, Sendable {
    public let local: Local
    public let remote: Remote

    public init(local: Local, remote: Remote) {
      self.local = local
      self.remote = remote
    }
  }

  public struct ServerCopy: Equatable, Sendable {
    public let local: Local
    public let remote: Remote
    public let destinationName: String
    public let previousDownload: Local?

    init(local: Local, remote: Remote, destinationName: String, previousDownload: Local? = nil) {
      self.local = local
      self.remote = remote
      self.destinationName = destinationName
      self.previousDownload = previousDownload
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.local == rhs.local && lhs.remote == rhs.remote
        && lhs.previousDownload == rhs.previousDownload
        && lhs.destinationName.utf8.elementsEqual(rhs.destinationName.utf8)
    }
  }

  public enum Observation<Version: Sendable>: Sendable {
    case file(Version)
    /// Only a complete inventory of the bound parent can establish absence.
    case missing
    case nonFile
    case unverified
  }

  public enum Conflict: Equatable, Sendable {
    case occupied, noCommonBaseline, previousCopyMissing, remoteIdentityChanged, bothEdited
    case interruptedDownload
  }

  case matchingFolder
  case missingOnDevice, missingInCloud
  case unchanged
  case awaitingVerification
  case conflict(Conflict)
  /// Only an explicit restore can recreate a missing, previously verified local file.
  case offerDeviceRestore(Baseline)
  case offerCloudRestore(Baseline)
  case offerCloudRecoveryCopy(Baseline)
  case cloudRecoveryCopyRecorded(name: String, confirmed: Bool)
  /// Review a changed device copy against the last verified server version.
  case offerLocalEdit(local: Local, previous: Baseline)
  /// Save this exact server version beside both unchanged originals.
  case offerServerCopy(ServerCopy)
  case serverCopySaved
  /// A nil destination requires a create-only operation.
  case suggestUpload(source: Local, destination: Remote?)
  /// Keep a changed server file beside the local version when one exists.
  case suggestDownload(source: Remote, preserving: Local?)

  public static func compare(
    baseline: Baseline?, local: Observation<Local>, remote: Observation<Remote>,
    pendingDownload: Bool
  ) -> Self {
    switch (local, remote) {
    case (.unverified, _), (_, .unverified):
      return .awaitingVerification
    case (.nonFile, _), (_, .nonFile):
      return .conflict(.occupied)
    case (.missing, .missing):
      return baseline == nil ? .unchanged : .conflict(.previousCopyMissing)
    case (.missing, .file(let server)):
      guard baseline == nil else { return .conflict(.previousCopyMissing) }
      return .suggestDownload(source: server, preserving: nil)
    case (.file(let phone), .missing):
      guard !pendingDownload else { return .conflict(.interruptedDownload) }
      guard baseline == nil else { return .conflict(.previousCopyMissing) }
      return .suggestUpload(source: phone, destination: nil)
    case (.file(let phone), .file(let server)):
      if baseline == Baseline(local: phone, remote: server) { return .unchanged }
      // A partial download must never become an upload or a new baseline.
      guard !pendingDownload else { return .conflict(.interruptedDownload) }
      guard let baseline else { return .conflict(.noCommonBaseline) }
      guard baseline.remote.resourceID.utf8.elementsEqual(server.resourceID.utf8) else {
        return .conflict(.remoteIdentityChanged)
      }
      if baseline.local == phone { return .suggestDownload(source: server, preserving: phone) }
      guard baseline.remote == server else { return .conflict(.bothEdited) }
      return .suggestUpload(source: phone, destination: server)
    }
  }
}
