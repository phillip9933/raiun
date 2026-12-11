import Foundation
import Photos
import RaiunCore
import UniformTypeIdentifiers

private func includes(_ media: PhotoBackupMedia, in filter: FolderBackupMediaType) -> Bool {
  return switch filter {
  case .allFiles: true
  case .photos: media == .photo
  case .videos: media == .video
  }
}

struct PhotoBackupDateWindow: Equatable, Sendable {
  let interval: DateInterval

  init?(from firstDay: Date, through lastDay: Date, calendar: Calendar) {
    let start = calendar.startOfDay(for: firstDay)
    let last = calendar.startOfDay(for: lastDay)
    guard start <= last,
      let end = calendar.date(byAdding: .day, value: 1, to: last),
      let limit = calendar.date(byAdding: .day, value: Self.maximumDays, to: start),
      calendar.startOfDay(for: end) <= calendar.startOfDay(for: limit)
    else { return nil }
    interval = DateInterval(start: start, end: calendar.startOfDay(for: end))
  }

  static let maximumDays = 31
}

@MainActor
struct PhotoBackupMetadataServices {
  let status: () -> PhotoBackupAccess
  let request: @MainActor () async -> Void
  let fetch:
    @Sendable (
      PhotoBackupDateWindow, PhotoBackupAccess, FolderBackupMediaType
    ) throws -> [PhotoBackupAsset]

  static var live: Self {
    Self(
      status: { access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) },
      request: {
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
      },
      fetch: { window, access, mediaType in
        try Self.fetch(window, expectedAccess: access, mediaType: mediaType)
      }
    )
  }

  private nonisolated static func fetch(
    _ window: PhotoBackupDateWindow, expectedAccess: PhotoBackupAccess,
    mediaType: FolderBackupMediaType
  ) throws -> [PhotoBackupAsset] {
    try Task.checkCancellation()
    guard expectedAccess == .full || expectedAccess == .limited,
      access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) == expectedAccess
    else { throw PhotoBackupReviewError.permission }
    let options = PHFetchOptions()
    options.fetchLimit = PhotoBackupReview.maximumAssets + 1
    options.includeHiddenAssets = false
    options.includeAssetSourceTypes = .typeUserLibrary
    let datePredicate = NSPredicate(
      format: "creationDate >= %@ AND creationDate < %@",
      window.interval.start as NSDate, window.interval.end as NSDate)
    let fetched: PHFetchResult<PHAsset>
    switch mediaType {
    case .photos:
      options.predicate = datePredicate
      fetched = PHAsset.fetchAssets(with: .image, options: options)
    case .videos:
      options.predicate = datePredicate
      fetched = PHAsset.fetchAssets(with: .video, options: options)
    case .allFiles:
      options.predicate = NSCompoundPredicate(
        andPredicateWithSubpredicates: [
          datePredicate,
          NSPredicate(
            format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue),
        ])
      fetched = PHAsset.fetchAssets(with: options)
    }
    guard fetched.count <= PhotoBackupReview.maximumAssets else {
      throw PhotoBackupReviewError.limit
    }
    var assets: [PhotoBackupAsset] = []
    for index in 0..<fetched.count {
      try Task.checkCancellation()
      let asset = fetched.object(at: index)
      guard let created = asset.creationDate,
        created >= window.interval.start, created < window.interval.end
      else { throw PhotoBackupReviewError.invalidMetadata }
      let media: PhotoBackupMedia
      switch asset.mediaType {
      case .image: media = .photo
      case .video: media = .video
      default: throw PhotoBackupReviewError.invalidMetadata
      }
      guard includes(media, in: mediaType) else { throw PhotoBackupReviewError.invalidMetadata }
      let resources = PHAssetResource.assetResources(for: asset)
      guard resources.count <= PhotoBackupReview.maximumResourcesPerAsset else {
        throw PhotoBackupReviewError.limit
      }
      assets.append(
        PhotoBackupAsset(
          identifier: asset.localIdentifier, media: media,
          livePhoto: asset.mediaSubtypes.contains(.photoLive), created: created,
          modified: asset.modificationDate,
          resources: resources.map {
            let kind: PhotoBackupResourceKind
            switch $0.type {
            case .photo: kind = .photo
            case .video: kind = .video
            case .pairedVideo: kind = .pairedVideo
            default: kind = .other
            }
            return PhotoBackupResource(
              kind: kind, filename: PhotoBackupResourceMetadata.filename($0),
              typeIdentifier: PhotoBackupResourceMetadata.typeIdentifier($0))
          }))
    }
    return assets
  }

  private nonisolated static func access(_ status: PHAuthorizationStatus) -> PhotoBackupAccess {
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

enum PhotoBackupResourceMetadata {
  static func filename(_ resource: PHAssetResource) -> String? {
    #if compiler(>=6.4)
      if #available(iOS 27.0, *) {
        resource.filename
      } else {
        resource.originalFilename
      }
    #else
      resource.originalFilename
    #endif
  }

  static func typeIdentifier(_ resource: PHAssetResource) -> String {
    #if compiler(>=6.2)
      if #available(iOS 26.0, *) {
        resource.contentType.identifier
      } else {
        resource.uniformTypeIdentifier
      }
    #else
      resource.uniformTypeIdentifier
    #endif
  }
}

/// No initializer/startup work. Call only from explicit user review controls.
@MainActor
final class PhotoBackupMetadataReader {
  enum Failure: Error { case unavailable, busy }
  private let services: PhotoBackupMetadataServices
  private var working = false
  init(services: PhotoBackupMetadataServices = .live) { self.services = services }

  func statusWithoutPrompt() -> PhotoBackupAccess { services.status() }

  /// The owner supplies its exact account/Space/scene/epoch predicate. Cancellation cannot undo
  /// an OS permission decision; it prevents publishing/using the returned result.
  func requestAuthorizationFromUserAction(current: @MainActor () -> Bool) async throws
    -> PhotoBackupAccess
  {
    try require(current)
    guard !working else { throw Failure.busy }
    working = true
    defer { working = false }
    let status = services.status()
    guard status == .notDetermined else { return status }
    await services.request()
    try require(current)
    return services.status()
  }

  func reviewFromUserAction(
    account: CloudAccount, space: CloudSpace, destination: URL, window: PhotoBackupDateWindow,
    timeZone: TimeZone, mediaType: FolderBackupMediaType = .allFiles,
    dateOrganization: String = "YEAR_MONTH",
    current: @MainActor () -> Bool
  ) async throws -> PhotoBackupReview {
    try require(current)
    guard !working else { throw Failure.busy }
    let access = services.status()
    guard access == .limited || access == .full else { throw PhotoBackupReviewError.permission }
    working = true
    defer { working = false }
    let fetch = services.fetch
    let task = Task.detached(priority: .utility) {
      let assets = try fetch(window, access, mediaType)
      let selectedAssets = assets.filter { includes($0.media, in: mediaType) }
      return try PhotoBackupReview.plan(
        selectedAssets, access: access, account: account, space: space, destination: destination,
        dateOrganization: dateOrganization, timeZone: timeZone)
    }
    let result = try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
    try require(current)
    guard services.status() == access else { throw Failure.unavailable }
    return result
  }

  private func require(_ current: @MainActor () -> Bool) throws {
    try Task.checkCancellation()
    guard current() else { throw Failure.unavailable }
  }
}
