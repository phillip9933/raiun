import RaiunCore
import SwiftUI

/// One verified window of a sign-in's browsed listings. Neither the rows nor their
/// server thumbnails can act as an authorization for a subsequent file open.
@MainActor
private final class GalleryAccess {
  let session: AccountSearchContext
  let scene: AppLockSceneState.ID
  let revision: UUID
  let admission: AppLockController.Admission
  private let connectionRevision: UUID
  private var valid = true
  var unavailable = GalleryUnavailableFolders()

  init?(store: AppStore, scene: AppLockSceneState.ID?) {
    guard !store.isUITest, let session = store.searchContext(), let scene,
      let revision = store.appLock.ownerSceneRevision(scene),
      let admission = try? store.appLock.captureAdmission()
    else { return nil }
    self.session = session
    self.scene = scene
    self.revision = revision
    self.admission = admission
    connectionRevision = store.browsingConnectionRevision
  }

  func revoke() { valid = false }

  func current(_ store: AppStore) -> Bool {
    valid && !store.loading && store.searchContextIsCurrent(session)
      && store.browsingConnectionRevision == connectionRevision
      && store.appLock.accepts(admission) && store.appLock.ownerSceneRevision(scene) == revision
  }

  func require(_ store: AppStore) throws {
    try Task.checkCancellation()
    guard current(store) else { throw CancellationError() }
  }

  func ordered(
    _ photos: [GalleryListingPhoto], using order: GalleryOrder, in store: AppStore,
    offlineRevision: UUID, zone: TimeZone
  ) async throws -> GalleryOrder {
    try require(store)
    guard offlineRevision == store.library.offlineRevision else { throw CancellationError() }
    let offline = store.library.offline
    guard !offline.isEmpty else { return GalleryOrder() }
    guard photos.contains(where: order.needsDate) else { return order }
    let accountID = session.account.id
    guard
      let root = try? store.library.offlineInspectionRoot(
        accountID: accountID, admission: admission)
    else { return GalleryOrder() }
    let check: @MainActor @Sendable () throws -> Void = {
      try self.require(store)
      guard store.library.offlineRevision == offlineRevision else { throw CancellationError() }
    }
    let result = try await store.network {
      let reader = Task.detached(priority: .utility) {
        try await GalleryCaptureDates.update(
          order, photos: photos, offline: offline, accountID: accountID,
          root: root, zone: zone, requireCurrent: { try await check() })
      }
      return try await withTaskCancellationHandler {
        try await reader.value
      } onCancel: {
        reader.cancel()
      }
    }
    try check()
    return result
  }

  func authorize(
    _ photos: [GalleryListingPhoto], in store: AppStore,
    refreshedWindow: @MainActor (GalleryPageCheck) async throws -> [GalleryListingPhoto]
  ) async throws -> [GalleryListingPhoto] {
    try require(store)
    guard !photos.isEmpty else { return [] }
    let transport = store.browsingTransport(session.account, admission: admission) {
      try self.require(store)
    }
    let account = store.makeClient(session.account).account
    let credential = try await store.credential(session.account)
    var check = GalleryPageCheck()
    var window = photos
    for _ in 0..<2 {
      let pending = check.pending(in: window)
      if pending.isEmpty { break }
      for photo in pending {
        try require(store)
        do {
          let client = OpenCloudClient(
            account: account, transport: transport.forFolderReads(at: photo.folder))
          let items = try await store.network {
            try await client.galleryChildren(
              at: photo.folder, expectedID: photo.folderID, in: photo.space,
              credential: credential, requireCurrent: { try await self.require(store) })
          }
          try require(store)
          check.record(photo, children: items)
          store.updateGallery(
            space: photo.space, folder: photo.folder, folderID: photo.folderID, items: items)
        } catch {
          try require(store)
          unavailable.record(photo, error: error)
          check.record(photo, children: [])
        }
      }
      try require(store)
      window = try await refreshedWindow(check)
    }
    return check.verified(in: window)
  }

  func thumbnail(_ photo: GalleryListingPhoto, in store: AppStore) async throws -> Data? {
    try require(store)
    let transport = try store.browsingTransport(session.account, admission: admission) {
      try self.require(store)
    }.forThumbnail(for: photo.item, in: photo.space)
    let client = FileThumbnailClient(
      account: store.makeClient(session.account).account, transport: transport)
    let credential = try await store.credential(session.account)
    try require(store)
    let bytes = try await store.network {
      try await client.preview(for: photo.item, in: photo.space, credential: credential) {
        try await self.require(store)
      }
    }
    try require(store)
    return bytes
  }

  func open(_ photo: GalleryListingPhoto, in store: AppStore) async throws -> RecentFileOpenRequest
  {
    try require(store)
    let transport = store.browsingTransport(session.account, admission: admission) {
      try self.require(store)
    }.forFolderReads(at: photo.folder)
    let hydrator = SearchHydrator(
      account: store.makeClient(session.account).account, transport: transport)
    let credential = try await store.credential(session.account)
    try require(store)
    let location = try await store.network {
      try await hydrator.resolveGalleryItem(
        photo.item, in: photo.space, folderID: photo.folderID, credential: credential,
        requireCurrent: { try await self.require(store) })
    }
    try require(store)
    guard photo.isVerified(in: location.parentItems) else { throw CancellationError() }
    try store.installSearchLocation(location, context: session)
    guard let context = store.searchContext(), context.account == session.account else {
      throw CancellationError()
    }
    let request = RecentFileOpenRequest(
      target: FileActionsTarget(
        session: context, space: location.space, folder: location.parentFolder, item: location.item),
      scene: scene, sceneRevision: revision, admission: admission)
    guard request.isCurrent(in: store, scene: scene) else { throw CancellationError() }
    return request
  }
}

struct AccountGalleryView: View {
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.raiunSceneID) private var scene
  @Environment(\.scenePhase) private var phase
  @Environment(\.calendar) private var calendar
  @Environment(\.timeZone) private var zone
  @Environment(\.dynamicTypeSize) private var dynamicType
  @ObservedObject var preferences: GalleryPreferences
  let onOpen: @MainActor (RecentFileOpenRequest) -> Void
  let onBrowse: (@MainActor () -> Void)?
  private var display = BrowserFileDisplayPreferences()
  @StateObject private var thumbnails = BrowserThumbnails()
  @State private var access: GalleryAccess?
  @State private var ready: Request?
  @State private var rechecking: Request?
  @State private var order = GalleryOrder()
  @State private var rows: [GalleryListingPhoto] = []
  @State private var page = 0
  @State private var hasNext = false
  @State private var retry = UUID()
  @State private var failed = false
  @State private var settings = false
  @State private var opening: Task<Void, Never>?
  private static let pageSize = 12

  init(
    preferences: GalleryPreferences, onBrowse: (@MainActor () -> Void)? = nil,
    onOpen: @escaping @MainActor (RecentFileOpenRequest) -> Void
  ) {
    self.preferences = preferences
    self.onBrowse = onBrowse
    self.onOpen = onOpen
  }

  private struct Source: Equatable {
    let mode: GalleryMode
    let selected: Set<Data>
    let videos: Bool
    let hidden: Bool
  }

  private struct Request: Equatable {
    let source: Source
    let generation: UUID
    let catalog: UUID
    let connection: UUID
    let sceneRevision: UUID?
    let page: Int
    let active: Bool
    let retry: UUID
    let offlineRevision: UUID
    let calendar: Calendar

    func sharesPage(with other: Request) -> Bool {
      active && other.active && generation == other.generation && source == other.source
        && connection == other.connection && sceneRevision == other.sceneRevision
        && page == other.page
    }

    func sharesOrder(with other: Request) -> Bool {
      active && other.active && source == other.source && generation == other.generation
        && catalog == other.catalog && connection == other.connection
        && sceneRevision == other.sceneRevision
        && retry == other.retry && offlineRevision == other.offlineRevision
        && calendar == other.calendar
    }
  }

  private var source: Source {
    Source(
      mode: preferences.mode, selected: preferences.selectedIDs, videos: preferences.includeVideos,
      hidden: display.showHidden)
  }

  private var request: Request {
    var local = calendar
    local.timeZone = zone
    return Request(
      source: source, generation: store.contextGeneration, catalog: store.galleryRevision,
      connection: store.browsingConnectionRevision,
      sceneRevision: scene.flatMap { store.appLock.ownerSceneRevision($0) }, page: page,
      active: phase == .active && !settings && !store.loading && store.contentIsReady,
      retry: retry, offlineRevision: library.offlineRevision, calendar: local)
  }

  private var sourceTitle: LocalizedStringKey {
    switch source.mode {
    case .all: "All Spaces"
    case .selected: "Selected Spaces"
    case .current: "Current folder"
    }
  }

  private var emptyGalleryMessage: LocalizedStringKey {
    switch source.mode {
    case .selected
    where !CloudSpace.galleryChoices(store.spaces).contains(where: {
      source.selected.contains($0.gallerySettingsID)
    }):
      "Select at least one Space to show media."
    case .selected:
      "Browse a folder in a selected Space to see its photos here."
    case .current where store.selectedSpace == nil || store.folder == nil:
      "Open a folder in Files or choose another gallery source."
    case .current:
      "No photos in this folder or its browsed subfolders."
    case .all:
      "Browse a folder in Files to see its photos here."
    }
  }

  private func candidates(for lease: GalleryAccess) -> [GalleryListingPhoto] {
    let filter: GallerySource
    switch source.mode {
    case .all: filter = .all
    case .selected: filter = .selected(source.selected)
    case .current:
      guard let space = store.selectedSpace, let folder = store.folder else { return [] }
      filter = .current(space, folder)
    }
    return lease.unavailable.applying(to: store.galleryListings).photos(
      spaces: store.spaces, source: filter, display: display.options, includeVideos: source.videos
    )
  }

  var body: some View {
    ScrollView {
      if request.active, ready == request, let access, access.current(store) {
        if failed {
          if rows.isEmpty {
            ContentUnavailableView {
              Label("No verified items", systemImage: "photo.badge.exclamationmark")
            } description: {
              Text("Some files could not be verified.")
            } actions: {
              retryButton
            }
          } else {
            galleryVerificationFailure
          }
        }
        if rows.isEmpty && !failed {
          ContentUnavailableView {
            Label(sourceTitle, systemImage: "photo.on.rectangle")
          } description: {
            Text(emptyGalleryMessage)
          } actions: {
            Button(
              source.mode == .selected ? LocalizedStringKey("Choose Spaces") : "Gallery settings"
            ) {
              settings = true
            }.accessibilityIdentifier("gallery.empty.settings")
            if let onBrowse {
              Button("Browse folders", action: onBrowse)
            }
          }
        } else if !rows.isEmpty {
          VStack(alignment: .leading, spacing: 4) {
            Text(sourceTitle).font(.subheadline)
            Text("Folders browsed on this phone").font(.caption)
          }
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        galleryGrid(access)
          .disabled(opening != nil)
        HStack {
          if page > 0 {
            Button("Previous page") { page -= 1 }
          }
          Spacer()
          if hasNext {
            Button("Next page") { page += 1 }
          }
        }
        .frame(minHeight: 44)
        .disabled(opening != nil)
      } else if request.active {
        if failed {
          galleryVerificationFailure
        } else {
          ProgressView("Check gallery access")
          if rechecking == request, let access, access.current(store) {
            galleryGrid(access).disabled(true)
          }
        }
      }
    }
    .padding(.horizontal)
    .raiunDockScrollClearance()
    .background { RaiunWallpaperCanvas() }
    .privacySensitive()
    .navigationTitle("Photo gallery")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        Button("Refresh gallery", systemImage: "arrow.clockwise") { retry = UUID() }
        Button("Gallery settings", systemImage: "slider.horizontal.3") { settings = true }
          .accessibilityIdentifier("gallery.settings")
      }
    }
    .sheet(isPresented: $settings) {
      NavigationStack {
        GallerySettingsView(preferences: preferences)
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button("Done") { settings = false }.accessibilityIdentifier("gallery.done")
            }
          }
      }
    }
    .onChange(of: source) { _, _ in page = 0 }
    .onChange(of: request) { _, value in
      if !value.active { invalidate() }
    }
    .task(id: request) { await refresh(request) }
    .onDisappear { invalidate() }
  }

  private var retryButton: some View {
    Button("Retry") { retry = UUID() }
      .accessibilityIdentifier("gallery.retry-verification")
  }

  private var galleryVerificationFailure: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Some files could not be verified.").foregroundStyle(.secondary)
      retryButton
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func invalidate() {
    access?.revoke()
    access = nil
    opening?.cancel()
    opening = nil
    thumbnails.invalidate()
    order = GalleryOrder()
    rows = []
    ready = nil
    rechecking = nil
    failed = false
    hasNext = false
  }

  private func refresh(_ captured: Request) async {
    guard !Task.isCancelled, captured == request else { return }
    let sameSource = ready.map { captured.sharesOrder(with: $0) } == true
    let previous = ready.map { captured.sharesPage(with: $0) } == true ? rows : []
    let priorDates =
      ready?.offlineRevision == captured.offlineRevision
        && ready?.calendar == captured.calendar ? order : GalleryOrder()
    var sort = sameSource ? order : GalleryOrder()
    let excluded = sameSource ? access?.unavailable : nil
    invalidate()
    guard captured.active else { return }
    guard !preferences.unavailable else {
      failed = true
      return
    }
    guard let lease = GalleryAccess(store: store, scene: scene) else {
      failed = true
      return
    }
    if let excluded { lease.unavailable = excluded }
    access = lease
    let all = candidates(for: lease)
    let offset = captured.page * Self.pageSize
    if captured.page > 0 && offset >= all.count {
      page = 0
      return
    }
    do {
      var refreshed = all
      @MainActor func window(_ photos: [GalleryListingPhoto]) async throws -> [GalleryListingPhoto]
      {
        sort = try await lease.ordered(
          photos, using: sort, in: store, offlineRevision: captured.offlineRevision,
          zone: captured.calendar.timeZone)
        try lease.require(store)
        guard captured == request else { throw CancellationError() }
        return sort.window(
          photos, calendar: captured.calendar, offset: offset, limit: Self.pageSize)
      }
      // On refresh, authorize the last visible parents before scanning dates
      // across the catalog. The same proof covers the final ordered window.
      let continuing = GalleryPageCheck.continuing(previous, in: all)
      let first: [GalleryListingPhoto]
      if continuing.isEmpty {
        first = try await window(all)
      } else {
        first = continuing
      }
      let verified = try await lease.authorize(first, in: store) { proof in
        try lease.require(store)
        guard captured == request, access === lease else { throw CancellationError() }
        refreshed = candidates(for: lease)
        if !continuing.isEmpty {
          let eligible = GalleryPageCheck.continuing(continuing, in: refreshed)
          rows = proof.verified(in: eligible)
          order = priorDates
          rechecking = captured
        }
        return try await window(refreshed)
      }
      guard !Task.isCancelled, lease.current(store), captured == request else { return }
      rechecking = nil
      if page > 0 && offset >= refreshed.count {
        page = 0
        return
      }
      order = sort
      rows = verified
      failed =
        !lease.unavailable.isEmpty || verified.count != min(Self.pageSize, refreshed.count - offset)
      hasNext = offset + Self.pageSize < refreshed.count
      ready = captured
    } catch {
      if !Task.isCancelled, captured == request, access === lease, lease.current(store) {
        invalidate()
        failed = true
      }
    }
  }

  private func galleryGrid(_ lease: GalleryAccess) -> some View {
    var local = calendar
    local.timeZone = zone
    let days = GalleryDay.grouped(rows, calendar: local) { photo in
      order.date(for: photo)
    }
    return LazyVGrid(columns: [
      GridItem(.adaptive(minimum: dynamicType.isAccessibilitySize ? 240 : 104))
    ]) {
      ForEach(days) { day in
        Section {
          ForEach(day.photos) { photo in
            tile(photo, access: lease)
          }
        } header: {
          Group {
            if let date = day.date {
              Text(date, format: .dateTime.year().month(.wide).day())
            } else {
              Text("Unknown modification date")
            }
          }
          .font(.headline)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.top, 8)
          .accessibilityAddTraits(.isHeader)
        }
      }
    }
  }

  private func savedRecord(for photo: GalleryListingPhoto, access lease: GalleryAccess)
    -> OfflineRecord?
  {
    let item = photo.item
    return library.offline.first {
      $0.accountID.utf8.elementsEqual(lease.session.account.id.utf8)
        && $0.spaceID.utf8.elementsEqual(photo.space.id.utf8)
        && FileVersionsContext.sameSource($0.item, item)
    }
  }

  private func tile(_ photo: GalleryListingPhoto, access lease: GalleryAccess) -> some View {
    let item = photo.item
    let target = FileActionsTarget(
      session: lease.session, space: photo.space, folder: photo.folder, item: item)
    let saved = savedRecord(for: photo, access: lease)
    let key = BrowserThumbnailKey(target, savedRecordID: saved?.id)
    let video = FolderPhotoTimelineDay.isVideo(item)
    let duration: Duration? = thumbnails.videoDurations[key].map { .seconds($0) }
    let current: @MainActor () -> Bool = {
      lease.current(store) && access === lease && (ready == request || rechecking == request)
        && rows.contains { $0.parentKey == photo.parentKey && photo.isVerified(in: [$0.item]) }
        && (saved.map { library.offline.contains($0) } ?? true)
    }
    return Button {
      guard opening == nil, ready == request, access === lease, lease.current(store) else { return }
      opening = Task {
        defer { if access === lease { opening = nil } }
        do {
          let verified = try await lease.open(photo, in: store)
          onOpen(verified)
        } catch {
          if lease.current(store) {
            failed = true
            rows.removeAll { $0.id == photo.id }
          }
        }
      }
    } label: {
      VStack(alignment: .leading) {
        ZStack {
          Color.clear.aspectRatio(1, contentMode: .fit)
          if let image = thumbnails.images[key] {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
          } else {
            Image(systemName: FolderPhotoTimelineDay.isVideo(item) ? "film" : "photo")
              .font(.largeTitle)
          }
        }
        .overlay(alignment: .bottomLeading) {
          if video { GalleryVideoBadge(duration: duration) }
        }
        Text(verbatim: display.options.name(for: item))
          .font(.subheadline).lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
          .padding(.horizontal, 6)
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: photo.space.destinationLabel(for: photo.folder))
            .lineLimit(dynamicType.isAccessibilitySize ? nil : 1).truncationMode(.head)
          if order.date(for: photo) == nil,
            FolderPhotoTimelineDay.modificationDate(of: item) != nil
          {
            Text("Date modified")
          }
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 6).padding(.bottom, 6)
      }
      .background { RaiunFileTileSurface() }
      .clipShape(.rect(cornerRadius: 8))
    }
    .buttonStyle(.plain)
    .accessibilityLabel(Text(verbatim: item.name))
    .accessibilityValue(Text(verbatim: duration?.formatted(.units(width: .wide)) ?? ""))
    .accessibilityHint(video ? Text("Play video") : Text(verbatim: ""))
    .task(id: key) {
      await thumbnails.load(
        key, current: current,
        readSavedVideoPoster: {
          guard let saved, FolderPhotoTimelineDay.isVideo(item) else { return nil }
          return try await SavedVideoPosterAccess.poster(
            for: saved, in: store, current: current)
        },
        readSaved: {
          guard let saved, !FolderPhotoTimelineDay.isVideo(item) else { return nil }
          return try await SavedPhotoDetailsAccess.thumbnailBytes(
            for: saved, in: store, current: current)
        },
        readCloudVideoPoster: {
          guard video, saved == nil, current() else { return nil }
          let owner = store
          return try await owner.loadCloudVideoPoster(for: target) {
            try await lease.require(owner)
          }
        },
        read: { try await lease.thumbnail(photo, in: store) })
    }
  }
}
