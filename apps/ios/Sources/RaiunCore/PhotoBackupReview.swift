import CryptoKit
import Foundation

/// An explicit snapshot of authorized local asset identifiers, without Photos metadata.
public struct PhotoBackupBaseline: Codable, Equatable, Sendable {
  public static let maximumAssets = 10_000
  public let mediaType: FolderBackupMediaType
  private let hashes: Set<String>

  public init(identifiers: [String], mediaType: FolderBackupMediaType) throws {
    guard identifiers.count <= Self.maximumAssets else { throw PhotoBackupReviewError.limit }
    let values = try identifiers.map(Self.digest)
    guard Set(values).count == values.count else { throw PhotoBackupReviewError.invalidMetadata }
    self.mediaType = mediaType
    hashes = Set(values)
  }

  public func contains(_ identifier: String) throws -> Bool {
    hashes.contains(try Self.digest(identifier))
  }

  public var count: Int { hashes.count }

  func containsDigest(_ digest: String) -> Bool { hashes.contains(digest) }

  static func digest(_ identifier: String) throws -> String {
    guard !identifier.isEmpty, identifier.utf8.count <= 4_096,
      !identifier.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw PhotoBackupReviewError.invalidMetadata }
    let hex = Array("0123456789abcdef".utf8)
    let bytes = SHA256.hash(data: Data(identifier.utf8)).flatMap { byte in
      [hex[Int(byte >> 4)], hex[Int(byte & 0x0f)]]
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  private enum CodingKeys: String, CodingKey { case mediaType, hashes }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    mediaType = try container.decode(FolderBackupMediaType.self, forKey: .mediaType)
    let values = try container.decode(Set<String>.self, forKey: .hashes)
    guard values.count <= Self.maximumAssets,
      values.allSatisfy({
        $0.utf8.count == 64
          && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
      })
    else { throw PhotoBackupReviewError.invalidMetadata }
    hashes = values
  }
}

public enum PhotoBackupAccess: String, Sendable {
  case notDetermined, restricted, denied, limited, full
}
public enum PhotoBackupMedia: Equatable, Sendable { case photo, video }
public enum PhotoBackupResourceKind: String, Sendable { case photo, video, pairedVideo, other }

public struct PhotoBackupResource: Sendable {
  public let kind: PhotoBackupResourceKind
  public let filename: String?
  public let typeIdentifier: String
  public init(kind: PhotoBackupResourceKind, filename: String?, typeIdentifier: String) {
    self.kind = kind
    self.filename = filename
    self.typeIdentifier = typeIdentifier
  }
}

public struct PhotoBackupAsset: Sendable {
  public let identifier: String
  public let media: PhotoBackupMedia
  public let livePhoto: Bool
  public let created: Date?
  public let modified: Date?
  public let resources: [PhotoBackupResource]
  public init(
    identifier: String, media: PhotoBackupMedia, livePhoto: Bool = false, created: Date?,
    modified: Date? = nil,
    resources: [PhotoBackupResource]
  ) {
    self.identifier = identifier
    self.media = media
    self.livePhoto = livePhoto
    self.created = created
    self.modified = modified
    self.resources = resources
  }
}

/// A PhotoKit original has no server destination or upload authority.
public struct PhotoBackupOriginal: Sendable {
  public let assetIdentifier: String
  public let resource: PhotoBackupResource
  public let created: Date?
  public let modified: Date?
}

public enum PhotoBackupReviewError: Error, Equatable, Sendable {
  case permission, limit, invalidMetadata, destinationConflict
}

/// Transient metadata only. Neither Photos body access nor server/upload authority.
public struct PhotoBackupReview: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  public static let maximumAssets = 500
  public static let maximumResourcesPerAsset = 16
  public enum Issue: String, Sendable, Error {
    case missingOriginal, ambiguousOriginal, unsafeMetadata
  }
  public struct Rejected: Sendable {
    public let assetIdentifier: String
    public let issue: Issue
  }
  public struct Candidate: Sendable {
    public let assetIdentifier: String
    public let resource: PhotoBackupResource
    public let created: Date?
    public let modified: Date?
    public let destination: URL
    public let usesUndatedFolder: Bool
    public var original: PhotoBackupOriginal {
      PhotoBackupOriginal(
        assetIdentifier: assetIdentifier, resource: resource, created: created, modified: modified)
    }
    /// PhotoKit exposes no public original resource size in this metadata path.
    public var knownByteCount: Int64? { nil }
  }
  public let id = UUID()
  public let access: PhotoBackupAccess
  public let accountID: String
  public let server: URL
  public let space: CloudSpace
  public let destination: URL
  public let initialBackup: InitialBackup
  public let candidates: [Candidate]
  public let rejected: [Rejected]
  public let examinedAssets: Int
  public var description: String { "PhotoBackupReview(<private metadata>)" }
  public var debugDescription: String { description }

  public static func plan(
    _ assets: [PhotoBackupAsset], access: PhotoBackupAccess, account: CloudAccount,
    space: CloudSpace, destination: URL, dateOrganization: String = "YEAR_MONTH",
    timeZone: TimeZone,
    initialBackup: InitialBackup = .allFiles, baseline: PhotoBackupBaseline? = nil
  ) throws -> Self {
    try Task.checkCancellation()
    guard access == .limited || access == .full else { throw PhotoBackupReviewError.permission }
    guard assets.count <= maximumAssets else { throw PhotoBackupReviewError.limit }
    if initialBackup == .newFilesOnly {
      guard access == .full else { throw PhotoBackupReviewError.permission }
      guard baseline != nil else { throw PhotoBackupReviewError.invalidMetadata }
    }
    guard valid(account.id, maximum: 4_096), valid(space.id, maximum: 4_096),
      valid(space.rootItemID, maximum: 4_096)
    else { throw PhotoBackupReviewError.invalidMetadata }
    let policy = try EndpointPolicy(server: account.server)
    try policy.resource(destination, in: space.davRoot)
    // Validate date rules even for a successful empty authorized inventory.
    _ = try BackupDestinationPlanner.plan(
      destinationPath: "", relativeParent: "", filename: "file", dateOrganization: dateOrganization,
      epochMilliseconds: nil, timeZone: timeZone)
    var identifiers = Set<Data>()
    var files = Set<Data>()
    var folders = Set<Data>()
    var candidates: [Candidate] = []
    var rejected: [Rejected] = []
    for asset in assets.sorted(by: {
      $0.identifier.utf8.lexicographicallyPrecedes($1.identifier.utf8)
    }) {
      try Task.checkCancellation()
      guard asset.resources.count <= maximumResourcesPerAsset else {
        throw PhotoBackupReviewError.limit
      }
      guard valid(asset.identifier, maximum: 4_096),
        identifiers.insert(Data(asset.identifier.utf8)).inserted
      else { throw PhotoBackupReviewError.invalidMetadata }
      if initialBackup == .newFilesOnly, let baseline {
        switch (baseline.mediaType, asset.media) {
        case (.allFiles, _), (.photos, .photo), (.videos, .video): break
        default: throw PhotoBackupReviewError.invalidMetadata
        }
        if try baseline.contains(asset.identifier) { continue }
      }
      let originals: [(PhotoBackupResource, String)]
      do {
        originals = try validatedOriginals(asset)
      } catch let issue as Issue {
        rejected.append(Rejected(assetIdentifier: asset.identifier, issue: issue))
        continue
      }
      let milliseconds: Int64?
      if let date = asset.created {
        guard let value = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded(.down)) else {
          throw PhotoBackupReviewError.invalidMetadata
        }
        milliseconds = value
      } else {
        milliseconds = nil
      }
      for (resource, filename) in originals {
        let path = try BackupDestinationPlanner.plan(
          destinationPath: "", relativeParent: "", filename: filename,
          dateOrganization: dateOrganization, epochMilliseconds: milliseconds, timeZone: timeZone)
        var parent = destination
        for part in path.parentSegments {
          parent = parent.appendingPathComponent(part, isDirectory: false)
          let key = Data(parent.absoluteString.utf8)
          guard !files.contains(key) else { throw PhotoBackupReviewError.destinationConflict }
          folders.insert(key)
        }
        let target = parent.appendingPathComponent(path.filename, isDirectory: false)
        try policy.resource(target, in: space.davRoot, allowRoot: false)
        let key = Data(target.absoluteString.utf8)
        guard !folders.contains(key), files.insert(key).inserted else {
          throw PhotoBackupReviewError.destinationConflict
        }
        candidates.append(
          Candidate(
            assetIdentifier: asset.identifier, resource: resource, created: asset.created,
            modified: asset.modified, destination: target,
            usesUndatedFolder: path.usesUndatedFolder))
      }
    }
    try Task.checkCancellation()
    return Self(
      access: access, accountID: account.id, server: account.server, space: space,
      destination: destination, initialBackup: initialBackup,
      candidates: candidates, rejected: rejected, examinedAssets: assets.count)
  }

  /// Conflicting original names across distinct assets are safe only in the
  /// scheduled path, where each upload receives a separate unique cloud name.
  public static func planScheduledPage(
    _ page: [PhotoBackupSchedulePage.Asset], account: CloudAccount, space: CloudSpace,
    destination: URL, dateOrganization: String, timeZone: TimeZone,
    initialBackup: InitialBackup, baseline: PhotoBackupBaseline?
  ) throws -> ScheduledPhotoBackupReview {
    guard page.count <= PhotoBackupSchedulePage.maximumPageAssets,
      zip(page, page.dropFirst()).allSatisfy({ $0.0.cursor < $0.1.cursor })
    else { throw PhotoBackupReviewError.invalidMetadata }
    let empty = try plan(
      [], access: .full, account: account, space: space, destination: destination,
      dateOrganization: dateOrganization, timeZone: timeZone, initialBackup: initialBackup,
      baseline: baseline)
    var candidates: [Candidate] = []
    var rejected: [Rejected] = []
    var needsReview = false
    var examined = 0
    var last: PhotoBackupPageCursor?
    for entry in page {
      try Task.checkCancellation()
      if let asset = entry.metadata {
        guard try PhotoBackupPageCursor(identifier: asset.identifier) == entry.cursor else {
          throw PhotoBackupReviewError.invalidMetadata
        }
        do {
          let single = try plan(
            [asset], access: .full, account: account, space: space, destination: destination,
            dateOrganization: dateOrganization, timeZone: timeZone, initialBackup: initialBackup,
            baseline: baseline)
          guard
            candidates.count + single.candidates.count
              <= PhotoBackupSchedulePage.maximumPageResources
          else { break }
          candidates.append(contentsOf: single.candidates)
          rejected.append(contentsOf: single.rejected)
        } catch PhotoBackupReviewError.limit,
          PhotoBackupReviewError.invalidMetadata, PhotoBackupReviewError.destinationConflict
        {
          needsReview = true
        }
      } else {
        needsReview = true
      }
      examined += 1
      last = entry.cursor
    }
    let review = Self(
      access: empty.access, accountID: empty.accountID, server: empty.server, space: empty.space,
      destination: empty.destination, initialBackup: empty.initialBackup,
      candidates: candidates, rejected: rejected, examinedAssets: examined)
    return ScheduledPhotoBackupReview(
      review: review, first: page.first?.cursor, last: last,
      needsReview: needsReview || !rejected.isEmpty)
  }

  static func validatedOriginals(_ asset: PhotoBackupAsset) throws -> [(
    PhotoBackupResource, String
  )] {
    guard asset.resources.count <= maximumResourcesPerAsset,
      valid(asset.identifier, maximum: 4_096)
    else { throw PhotoBackupReviewError.invalidMetadata }
    let required: [PhotoBackupResourceKind] =
      asset.media == .video ? [.video] : asset.livePhoto ? [.photo, .pairedVideo] : [.photo]
    guard !asset.livePhoto || asset.media == .photo else {
      throw PhotoBackupReviewError.invalidMetadata
    }
    let groups = required.map { role in asset.resources.filter { $0.kind == role } }
    if groups.contains(where: { $0.isEmpty }) {
      throw Issue.missingOriginal
    }
    if groups.contains(where: { $0.count != 1 }) {
      throw Issue.ambiguousOriginal
    }
    let selected = groups.map { $0[0] }
    let names = selected.compactMap { resource -> String? in
      guard let filename = resource.filename, valid(filename, maximum: 1_024),
        valid(resource.typeIdentifier, maximum: 255),
        (try? BackupPathGrammar.segments(filename, displayRoot: false).count) == 1,
        (try? EndpointPolicy.validateName(filename)) != nil
      else { return nil }
      return filename
    }
    guard names.count == selected.count else {
      throw Issue.unsafeMetadata
    }
    return Array(zip(selected, names))
  }

  private static func valid(_ value: String, maximum: Int) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= maximum
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }
}
