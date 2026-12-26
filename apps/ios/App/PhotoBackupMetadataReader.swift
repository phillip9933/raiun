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
  let captureBaseline: @Sendable (FolderBackupMediaType) throws -> PhotoBackupBaseline
  let fetchNew: @Sendable (PhotoBackupBaseline, FolderBackupMediaType) throws -> [PhotoBackupAsset]
  let fetchScheduledPage:
    @Sendable (
      PhotoBackupDateWindow?, PhotoBackupBaseline?, FolderBackupMediaType, PhotoBackupPageCursor?
    ) throws -> [PhotoBackupSchedulePage.Asset]

  init(
    status: @escaping () -> PhotoBackupAccess,
    request: @escaping @MainActor () async -> Void,
    fetch: @escaping @Sendable (PhotoBackupDateWindow, PhotoBackupAccess, FolderBackupMediaType)
      throws
      -> [PhotoBackupAsset],
    captureBaseline: @escaping @Sendable (FolderBackupMediaType) throws -> PhotoBackupBaseline = {
      _ in throw PhotoBackupReviewError.permission
    },
    fetchNew: @escaping @Sendable (PhotoBackupBaseline, FolderBackupMediaType) throws
      -> [PhotoBackupAsset] = { _, _ in throw PhotoBackupReviewError.permission },
    fetchScheduledPage: @escaping @Sendable (
      PhotoBackupDateWindow?, PhotoBackupBaseline?, FolderBackupMediaType, PhotoBackupPageCursor?
    ) throws -> [PhotoBackupSchedulePage.Asset] = { _, _, _, _ in
      throw PhotoBackupReviewError.permission
    }
  ) {
    self.status = status
    self.request = request
    self.fetch = fetch
    self.captureBaseline = captureBaseline
    self.fetchNew = fetchNew
    self.fetchScheduledPage = fetchScheduledPage
  }

  static var live: Self {
    Self(
      status: { access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) },
      request: {
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
      },
      fetch: { window, access, mediaType in
        try Self.fetch(window, expectedAccess: access, mediaType: mediaType)
      },
      captureBaseline: { mediaType in
        try Self.captureBaseline(mediaType: mediaType)
      },
      fetchNew: { baseline, mediaType in
        try Self.fetchNew(baseline: baseline, mediaType: mediaType)
      },
      fetchScheduledPage: { window, baseline, mediaType, cursor in
        try Self.fetchScheduled(window, baseline: baseline, mediaType: mediaType, after: cursor)
          .assets
      }
    )
  }

  private nonisolated static func fetch(
    _ window: PhotoBackupDateWindow, expectedAccess: PhotoBackupAccess,
    mediaType: FolderBackupMediaType
  ) throws -> [PhotoBackupAsset] {
    try fetchAssets(window, expectedAccess: expectedAccess, mediaType: mediaType, baseline: nil)
  }

  fileprivate nonisolated static func captureBaseline(mediaType: FolderBackupMediaType) throws
    -> PhotoBackupBaseline
  {
    try Task.checkCancellation()
    guard access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) == .full else {
      throw PhotoBackupReviewError.permission
    }
    let options = PHFetchOptions()
    options.fetchLimit = PhotoBackupBaseline.maximumAssets + 1
    options.includeHiddenAssets = false
    options.includeAssetSourceTypes = .typeUserLibrary
    let fetched: PHFetchResult<PHAsset>
    switch mediaType {
    case .photos: fetched = PHAsset.fetchAssets(with: .image, options: options)
    case .videos: fetched = PHAsset.fetchAssets(with: .video, options: options)
    case .allFiles: fetched = PHAsset.fetchAssets(with: matchingMedia(options))
    }
    guard fetched.count <= PhotoBackupBaseline.maximumAssets else {
      throw PhotoBackupReviewError.limit
    }
    var identifiers: [String] = []
    for index in 0..<fetched.count {
      try Task.checkCancellation()
      identifiers.append(fetched.object(at: index).localIdentifier)
    }
    guard access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) == .full else {
      throw PhotoBackupReviewError.permission
    }
    return try PhotoBackupBaseline(identifiers: identifiers, mediaType: mediaType)
  }

  private nonisolated static func matchingMedia(_ options: PHFetchOptions) -> PHFetchOptions {
    options.predicate = NSPredicate(
      format: "mediaType == %d OR mediaType == %d",
      PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
    return options
  }

  fileprivate nonisolated static func fetchNew(
    baseline: PhotoBackupBaseline, mediaType: FolderBackupMediaType
  ) throws -> [PhotoBackupAsset] {
    guard baseline.mediaType == mediaType else { throw PhotoBackupReviewError.invalidMetadata }
    return try fetchAssets(nil, expectedAccess: .full, mediaType: mediaType, baseline: baseline)
  }

  private nonisolated static func fetchAssets(
    _ window: PhotoBackupDateWindow?, expectedAccess: PhotoBackupAccess,
    mediaType: FolderBackupMediaType, baseline: PhotoBackupBaseline?
  ) throws -> [PhotoBackupAsset] {
    try Task.checkCancellation()
    guard expectedAccess == .full || expectedAccess == .limited,
      access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) == expectedAccess
    else { throw PhotoBackupReviewError.permission }
    let limit = (baseline?.count ?? 0) + PhotoBackupReview.maximumAssets + 1
    let fetched = inventory(window, mediaType: mediaType, limit: limit)
    guard fetched.count < limit else {
      throw PhotoBackupReviewError.limit
    }
    var assets: [PhotoBackupAsset] = []
    for index in 0..<fetched.count {
      try Task.checkCancellation()
      let asset = fetched.object(at: index)
      if let baseline, try baseline.contains(asset.localIdentifier) { continue }
      guard assets.count < PhotoBackupReview.maximumAssets else {
        throw PhotoBackupReviewError.limit
      }
      assets.append(try metadata(asset, within: window, mediaType: mediaType))
    }
    guard access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) == expectedAccess else {
      throw PhotoBackupReviewError.permission
    }
    return assets
  }

  nonisolated static func encryptedPage(
    _ setup: EncryptedCameraBackupPlan.Setup, after cursor: PhotoBackupPageCursor?
  ) throws
    -> (assets: [PhotoBackupSchedulePage.Asset], hasMore: Bool)
  {
    guard setup.usesPhotos else { throw EncryptedCameraBackupPlan.Failure.changedSource }
    return try fetchScheduled(
      nil, baseline: nil, mediaType: .allFiles,
      after: cursor, capturedAfter: setup.activatedAt)
  }

  private nonisolated static func fetchScheduled(
    _ window: PhotoBackupDateWindow?, baseline: PhotoBackupBaseline?,
    mediaType: FolderBackupMediaType, after cursor: PhotoBackupPageCursor?,
    capturedAfter cutoff: Date? = nil
  ) throws -> (assets: [PhotoBackupSchedulePage.Asset], hasMore: Bool) {
    try requireFullAccess()
    let fetched = inventory(
      window, mediaType: mediaType, limit: PhotoBackupSchedulePage.maximumInventoryAssets + 1,
      capturedAfter: cutoff)
    let batch = try PhotoBackupSchedulePage.window(
      count: fetched.count, after: cursor, baseline: baseline
    ) { index in
      if index.isMultiple(of: 64) { try requireFullAccess() }
      return fetched.object(at: index).localIdentifier
    }
    let page = try batch.rows.map { row in
      try requireFullAccess()
      let asset = fetched.object(at: row.index)
      guard try PhotoBackupPageCursor(identifier: asset.localIdentifier) == row.cursor else {
        throw PhotoBackupReviewError.invalidMetadata
      }
      guard asset.sourceType == .typeUserLibrary, !asset.isHidden else {
        return PhotoBackupSchedulePage.Asset(cursor: row.cursor, metadata: nil)
      }
      do {
        return PhotoBackupSchedulePage.Asset(
          cursor: row.cursor, metadata: try metadata(asset, within: window, mediaType: mediaType))
      } catch PhotoBackupReviewError.invalidMetadata, PhotoBackupReviewError.limit {
        return PhotoBackupSchedulePage.Asset(cursor: row.cursor, metadata: nil)
      }
    }
    try requireFullAccess()
    return (page, batch.hasMore)
  }

  private nonisolated static func requireFullAccess() throws {
    try Task.checkCancellation()
    guard access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) == .full else {
      throw PhotoBackupReviewError.permission
    }
  }

  private nonisolated static func inventory(
    _ window: PhotoBackupDateWindow?, mediaType: FolderBackupMediaType, limit: Int,
    capturedAfter cutoff: Date? = nil
  ) -> PHFetchResult<PHAsset> {
    let options = PHFetchOptions()
    options.fetchLimit = limit
    options.includeHiddenAssets = false
    options.includeAssetSourceTypes = .typeUserLibrary
    let datePredicate =
      cutoff.map {
        NSPredicate(format: "creationDate > %@", $0 as NSDate)
      }
      ?? window.map {
        NSPredicate(
          format: "creationDate >= %@ AND creationDate < %@",
          $0.interval.start as NSDate, $0.interval.end as NSDate)
      }
    switch mediaType {
    case .photos:
      options.predicate = datePredicate
      return PHAsset.fetchAssets(with: .image, options: options)
    case .videos:
      options.predicate = datePredicate
      return PHAsset.fetchAssets(with: .video, options: options)
    case .allFiles:
      if let datePredicate {
        let media = NSPredicate(
          format: "mediaType == %d OR mediaType == %d",
          PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
          datePredicate, media,
        ])
        return PHAsset.fetchAssets(with: options)
      } else {
        return PHAsset.fetchAssets(with: matchingMedia(options))
      }
    }
  }

  private nonisolated static func metadata(
    _ asset: PHAsset, within window: PhotoBackupDateWindow?, mediaType: FolderBackupMediaType
  ) throws -> PhotoBackupAsset {
    let created = asset.creationDate
    if let window {
      guard let created, created >= window.interval.start, created < window.interval.end
      else { throw PhotoBackupReviewError.invalidMetadata }
    }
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
    return PhotoBackupAsset(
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
      })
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

/// Read local assets only during a review or a separately authorized scheduled check.
@MainActor
final class PhotoBackupMetadataReader {
  enum Failure: Error { case unavailable, busy }
  private let services: PhotoBackupMetadataServices
  private var working = false
  init(services: PhotoBackupMetadataServices = .live) { self.services = services }

  func statusWithoutPrompt() -> PhotoBackupAccess { services.status() }

  /// Capture only after an explicit setup action. Limited access cannot establish a stable baseline.
  func captureBaselineFromUserAction(
    mediaType: FolderBackupMediaType, current: @MainActor () -> Bool
  ) async throws -> PhotoBackupBaseline {
    try require(current)
    guard !working else { throw Failure.busy }
    guard services.status() == .full else { throw PhotoBackupReviewError.permission }
    working = true
    defer { working = false }
    let capture = services.captureBaseline
    let task = Task.detached(priority: .utility) {
      try capture(mediaType)
    }
    let result = try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
    try require(current)
    guard services.status() == .full else { throw PhotoBackupReviewError.permission }
    return result
  }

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

  /// Scheduled work uses a bounded page of the already authorized saved scope.
  func reviewScheduledPage(
    _ setup: PhotoBackupSetup, account: CloudAccount, space: CloudSpace, destination: URL,
    after cursor: PhotoBackupPageCursor?, current: @MainActor () -> Bool
  ) async throws -> ScheduledPhotoBackupReview {
    try require(current)
    guard !working else { throw Failure.busy }
    guard services.status() == .full, let zone = TimeZone(identifier: setup.timeZoneIdentifier)
    else { throw PhotoBackupReviewError.permission }
    let window: PhotoBackupDateWindow?
    if setup.initialBackup == .newFilesOnly {
      guard setup.baseline?.mediaType == setup.mediaType else {
        throw PhotoBackupReviewError.invalidMetadata
      }
      window = nil
    } else {
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = zone
      guard
        let savedWindow = PhotoBackupDateWindow(
          from: setup.from, through: setup.through, calendar: calendar)
      else { throw PhotoBackupReviewError.invalidMetadata }
      window = savedWindow
    }
    working = true
    defer { working = false }
    let fetch = services.fetchScheduledPage
    let task = Task.detached(priority: .utility) {
      let rows = try fetch(window, setup.baseline, setup.mediaType, cursor)
      for asset in rows.compactMap(\.metadata) {
        guard includes(asset.media, in: setup.mediaType) else {
          throw PhotoBackupReviewError.invalidMetadata
        }
        if let window {
          guard let created = asset.created, created >= window.interval.start,
            created < window.interval.end
          else { throw PhotoBackupReviewError.invalidMetadata }
        }
      }
      return try PhotoBackupReview.planScheduledPage(
        rows, account: account, space: space, destination: destination,
        dateOrganization: setup.dateOrganization, timeZone: zone,
        initialBackup: setup.initialBackup, baseline: setup.baseline)
    }
    let result = try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
    try require(current)
    guard services.status() == .full else { throw PhotoBackupReviewError.permission }
    return result
  }

  func reviewFromUserAction(
    account: CloudAccount, space: CloudSpace, destination: URL, window: PhotoBackupDateWindow,
    timeZone: TimeZone, mediaType: FolderBackupMediaType = .allFiles,
    dateOrganization: String = "YEAR_MONTH", initialBackup: InitialBackup = .allFiles,
    baseline: PhotoBackupBaseline? = nil,
    current: @MainActor () -> Bool
  ) async throws -> PhotoBackupReview {
    try require(current)
    guard !working else { throw Failure.busy }
    let access = services.status()
    guard access == .limited || access == .full else { throw PhotoBackupReviewError.permission }
    if initialBackup == .newFilesOnly {
      guard access == .full, baseline?.mediaType == mediaType else {
        throw PhotoBackupReviewError.permission
      }
    }
    working = true
    defer { working = false }
    let fetch = services.fetch
    let fetchNew = services.fetchNew
    let task = Task.detached(priority: .utility) {
      let assets: [PhotoBackupAsset]
      if initialBackup == .newFilesOnly, let baseline {
        assets = try fetchNew(baseline, mediaType)
      } else {
        assets = try fetch(window, access, mediaType)
      }
      let selectedAssets = assets.filter { includes($0.media, in: mediaType) }
      return try PhotoBackupReview.plan(
        selectedAssets, access: access, account: account, space: space, destination: destination,
        dateOrganization: dateOrganization, timeZone: timeZone,
        initialBackup: initialBackup, baseline: baseline)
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
