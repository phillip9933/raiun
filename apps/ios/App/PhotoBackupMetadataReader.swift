import Foundation
import Photos
import RaiunCore
import UniformTypeIdentifiers

@MainActor
struct PhotoBackupMetadataServices {
  let status: () -> PhotoBackupAccess
  let request: @MainActor () async -> Void
  let fetch: () throws -> [PhotoBackupAsset]

  static var live: Self {
    Self(
      status: { access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) },
      request: {
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
      },
      fetch: {
        let options = PHFetchOptions()
        options.fetchLimit = PhotoBackupReview.maximumAssets + 1
        options.includeHiddenAssets = false
        options.predicate = NSPredicate(
          format: "mediaType == %d OR mediaType == %d",
          PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        let fetched = PHAsset.fetchAssets(with: options)
        guard fetched.count <= PhotoBackupReview.maximumAssets else {
          throw PhotoBackupReviewError.limit
        }
        var assets: [PhotoBackupAsset] = []
        for index in 0..<fetched.count {
          try Task.checkCancellation()
          let asset = fetched.object(at: index)
          let resources = PHAssetResource.assetResources(for: asset)
          guard resources.count <= PhotoBackupReview.maximumResourcesPerAsset else {
            throw PhotoBackupReviewError.limit
          }
          assets.append(PhotoBackupAsset(
            identifier: asset.localIdentifier, media: asset.mediaType == .video ? .video : .photo,
            livePhoto: asset.mediaSubtypes.contains(.photoLive), created: asset.creationDate,
            resources: resources.map {
              let kind: PhotoBackupResourceKind
              switch $0.type {
              case .photo: kind = .photo
              case .video: kind = .video
              case .pairedVideo: kind = .pairedVideo
              default: kind = .other
              }
              return PhotoBackupResource(
                kind: kind, filename: filename($0), typeIdentifier: typeIdentifier($0))
            }))
        }
        return assets
      }
    )
  }

  private static func filename(_ resource: PHAssetResource) -> String? {
    // Earlier Xcode SDKs do not declare the replacement property.
    #if compiler(>=6.4)
      if #available(iOS 27.0, *) { return resource.filename }
    #endif
    return resource.originalFilename
  }

  private static func typeIdentifier(_ resource: PHAssetResource) -> String {
    #if compiler(>=6.2)
      if #available(iOS 26.0, *) { return resource.contentType.identifier }
    #endif
    return resource.uniformTypeIdentifier
  }

  private static func access(_ status: PHAuthorizationStatus) -> PhotoBackupAccess {
    switch status {
    case .authorized: .full
    case .limited: .limited
    case .notDetermined: .notDetermined
    case .restricted: .restricted
    case .denied: .denied
    @unknown default: .denied
    }
  }
}

/// No initializer/startup work. Call only from explicit user review controls.
@MainActor
final class PhotoBackupMetadataReader {
  enum Failure: Error { case unavailable, busy }
  private let services: PhotoBackupMetadataServices
  private var requesting = false
  init(services: PhotoBackupMetadataServices = .live) { self.services = services }

  func statusWithoutPrompt() -> PhotoBackupAccess { services.status() }

  /// The owner supplies its exact account/Space/scene/epoch predicate. Cancellation cannot undo
  /// an OS permission decision; it prevents publishing/using the returned result.
  func requestAuthorizationFromUserAction(current: @MainActor () -> Bool) async throws
    -> PhotoBackupAccess
  {
    try require(current)
    guard !requesting else { throw Failure.busy }
    requesting = true
    defer { requesting = false }
    let status = services.status()
    guard status == .notDetermined else { return status }
    await services.request()
    try require(current)
    return services.status()
  }

  func reviewFromUserAction(
    account: CloudAccount, space: CloudSpace, destination: URL, dateOrganization: String,
    timeZone: TimeZone, current: @MainActor () -> Bool
  ) throws -> PhotoBackupReview {
    try require(current)
    guard !requesting else { throw Failure.busy }
    let access = services.status()
    guard access == .limited || access == .full else { throw PhotoBackupReviewError.permission }
    let assets = try services.fetch()
    try require(current)
    guard services.status() == access else { throw Failure.unavailable }
    let result = try PhotoBackupReview.plan(
      assets, access: access, account: account, space: space, destination: destination,
      dateOrganization: dateOrganization, timeZone: timeZone)
    try require(current)
    guard services.status() == access else { throw Failure.unavailable }
    return result
  }

  private func require(_ current: @MainActor () -> Bool) throws {
    try Task.checkCancellation()
    guard current() else { throw Failure.unavailable }
  }
}
