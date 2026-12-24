import Foundation
import Photos
import RaiunCore

struct PhotoBackupOriginalReader: Sendable {
  /// The caller must keep the account, destination and foreground lease current for this
  /// one explicit preparation. The lease must be safe to query from a Photos callback.
  /// The caller owns the staged file and must recheck its lease before starting an upload.
  func stage(
    _ candidate: PhotoBackupReview.Candidate, expectedAccess: PhotoBackupAccess,
    accountID: String, in staging: UploadStaging, maximumBytes: Int64,
    current: @escaping @Sendable () -> Bool
  ) async throws -> StagedUploadFile {
    try Self.require(expectedAccess, current: current)
    return try await staging.importStream(accountID: accountID, maximumBytes: maximumBytes) {
      sink in
      try await Self.read(
        candidate.original, expectedAccess: expectedAccess, current: current, sink: sink)
    }
  }

  static func read(
    _ candidate: PhotoBackupOriginal, expectedAccess: PhotoBackupAccess,
    current: @escaping @Sendable () -> Bool, sink: @escaping @Sendable (Data) throws -> Void
  ) async throws {
    try require(expectedAccess, current: current)
    let selected = try resolve(candidate)
    try await PhotoBackupResourceRequest.run(current: current, sink: sink) { receive, finish in
      try Self.require(expectedAccess, current: current)
      let options = PHAssetResourceRequestOptions()
      options.isNetworkAccessAllowed = false
      let requestID = PHAssetResourceManager.default().requestData(
        for: selected, options: options, dataReceivedHandler: receive,
        completionHandler: { error in finish(error == nil) })
      return { PHAssetResourceManager.default().cancelDataRequest(requestID) }
    }
    try requireCurrent(candidate, expectedAccess: expectedAccess, current: current)
  }

  static func requireCurrent(
    _ candidate: PhotoBackupOriginal, expectedAccess: PhotoBackupAccess,
    current: @Sendable () -> Bool
  ) throws {
    try require(expectedAccess, current: current)
    _ = try resolve(candidate)
    try require(expectedAccess, current: current)
  }

  private static func resolve(_ candidate: PhotoBackupOriginal) throws -> PHAssetResource {
    let options = PHFetchOptions()
    options.includeHiddenAssets = false
    options.includeAssetSourceTypes = .typeUserLibrary
    options.fetchLimit = 2
    let results = PHAsset.fetchAssets(
      withLocalIdentifiers: [candidate.assetIdentifier], options: options)
    guard results.count == 1 else { throw PhotoBackupResourceReadError.originalUnavailable }
    let asset = results.object(at: 0)
    guard asset.creationDate == candidate.created, asset.modificationDate == candidate.modified
    else { throw PhotoBackupResourceReadError.sourceChanged }
    guard asset.localIdentifier.utf8.elementsEqual(candidate.assetIdentifier.utf8),
      asset.sourceType == .typeUserLibrary, !asset.isHidden,
      let type = originalType(for: candidate.resource.kind, asset: asset),
      let name = candidate.resource.filename
    else {
      throw PhotoBackupResourceReadError.originalUnavailable
    }
    let resources = PHAssetResource.assetResources(for: asset)
    guard resources.count <= PhotoBackupReview.maximumResourcesPerAsset else {
      throw PhotoBackupResourceReadError.originalUnavailable
    }
    let originals = resources.filter { $0.type == type }
    guard originals.count == 1, let original = originals.first,
      original.assetLocalIdentifier.utf8.elementsEqual(candidate.assetIdentifier.utf8),
      PhotoBackupResourceMetadata.filename(original)?.utf8.elementsEqual(name.utf8) == true,
      PhotoBackupResourceMetadata.typeIdentifier(original).utf8.elementsEqual(
        candidate.resource.typeIdentifier.utf8)
    else { throw PhotoBackupResourceReadError.originalUnavailable }
    return original
  }

  private static func originalType(
    for kind: PhotoBackupResourceKind, asset: PHAsset
  ) -> PHAssetResourceType? {
    switch kind {
    case .photo: asset.mediaType == .image ? .photo : nil
    case .video: asset.mediaType == .video ? .video : nil
    case .pairedVideo:
      asset.mediaType == .image && asset.mediaSubtypes.contains(.photoLive) ? .pairedVideo : nil
    case .other: nil
    }
  }

  static func require(
    _ expected: PhotoBackupAccess, current: @Sendable () -> Bool
  ) throws {
    try Task.checkCancellation()
    guard current() else { throw PhotoBackupResourceReadError.scopeChanged }
    let required: PHAuthorizationStatus
    switch expected {
    case .full: required = .authorized
    case .limited: required = .limited
    default: throw PhotoBackupResourceReadError.permissionChanged
    }
    guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == required else {
      throw PhotoBackupResourceReadError.permissionChanged
    }
  }
}
