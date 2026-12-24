import Foundation
import RaiunCore

struct FolderPhotoTimelineDay: Identifiable {
  struct Photo: Identifiable {
    let item: CloudItem
    var id: Data { Data(item.id.utf8) }
  }

  let date: Date?
  private(set) var photos: [Photo]
  var id: Date? { date }

  static func grouped(
    _ items: [CloudItem], display: BrowserFileDisplay, calendar: Calendar,
    includeVideos: Bool = false
  ) -> [Self] {
    let eligible = items.compactMap { item -> (photo: Photo, modified: Date?)? in
      guard includes(item, display: display, includeVideos: includeVideos) else { return nil }
      return (Photo(item: item), modificationDate(of: item))
    }
    // Preserve the incoming order for equal timestamps, including unknown dates.
    let ordered = eligible.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    var groups: [Self] = []
    for entry in ordered {
      let day = entry.modified.map { calendar.startOfDay(for: $0) }
      if let last = groups.indices.last, groups[last].date == day {
        groups[last].photos.append(entry.photo)
      } else {
        groups.append(Self(date: day, photos: [entry.photo]))
      }
    }
    return groups
  }

  static func includes(
    _ item: CloudItem, display: BrowserFileDisplay, includeVideos: Bool = false
  ) -> Bool {
    guard !item.isFolder, !item.isEncryptedBoundary, display.includes(item, matching: ""),
      !item.name.lowercased().hasSuffix(".vault"),
      !item.url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".vault") }),
      let mediaType = normalizedMediaType(item)
    else { return false }
    return mediaType.hasPrefix("image/") || (includeVideos && mediaType.hasPrefix("video/"))
  }

  static func isVideo(_ item: CloudItem) -> Bool {
    normalizedMediaType(item)?.hasPrefix("video/") == true
  }

  static func isJPEG(_ item: CloudItem) -> Bool {
    normalizedMediaType(item) == "image/jpeg"
  }

  private static func normalizedMediaType(_ item: CloudItem) -> String? {
    item.listedContentType?.prefix { $0 != ";" }
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  static func modificationDate(of item: CloudItem) -> Date? {
    guard let date = item.modifiedAt, date.timeIntervalSince1970.isFinite,
      date.timeIntervalSince1970 > 0
    else { return nil }
    return date
  }
}

enum GallerySource {
  case all
  case current(CloudSpace, URL)
  case selected(Set<Data>)
}

struct GalleryListingPhoto: Identifiable, Sendable {
  let space: CloudSpace
  let folder: URL
  let folderID: String
  let item: CloudItem

  var id: [Data] {
    [Data(space.id.utf8), Data(space.rootItemID.utf8), Data(folderID.utf8), Data(item.id.utf8)]
  }

  /// Use opaque IDs for ties. Reordering a DAV response or changing a favorite
  /// must not shift an otherwise identical file onto a different page.
  static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
    let left = FolderPhotoTimelineDay.modificationDate(of: lhs.item)
    let right = FolderPhotoTimelineDay.modificationDate(of: rhs.item)
    if left != right { return (left ?? .distantPast) > (right ?? .distantPast) }
    if !lhs.space.id.utf8.elementsEqual(rhs.space.id.utf8) {
      return lhs.space.id.utf8.lexicographicallyPrecedes(rhs.space.id.utf8)
    }
    return lhs.item.id.utf8.lexicographicallyPrecedes(rhs.item.id.utf8)
  }

  var parentKey: [Data] {
    [space.id, space.rootItemID, space.davRoot.absoluteString, folderID, folder.absoluteString].map
    {
      Data($0.utf8)
    }
  }

  /// Accept the same media revision only once in the fresh parent response.
  func isVerified(in items: [CloudItem]) -> Bool {
    let matches = items.filter {
      $0.id.utf8.elementsEqual(item.id.utf8) || $0.name == item.name || $0.url == item.url
    }
    guard matches.count == 1, let current = matches.first,
      !current.isFolder, !current.isEncryptedBoundary,
      let type = item.listedFileType, type == .image || type == .video,
      type == current.listedFileType, current.size == item.size,
      current.name.utf8.elementsEqual(item.name.utf8),
      current.url.absoluteString.utf8.elementsEqual(item.url.absoluteString.utf8),
      let expected = FolderSyncDecision.Remote(resourceID: item.id, etag: item.etag)
    else { return false }
    return FolderSyncDecision.Remote(resourceID: current.id, etag: current.etag) == expected
  }
}

/// A calendar day from a local camera timestamp has no user time-zone conversion.
/// A server modification timestamp, in contrast, is an instant in the local calendar.
struct GalleryDay: Identifiable {
  let date: Date?
  var id: Date? { date }
  private(set) var photos: [GalleryListingPhoto]

  static func cameraDate(_ text: String, in zone: TimeZone) -> Date? {
    let bytes = Array(text.utf8)
    guard bytes.count == 19, bytes[4] == 58, bytes[7] == 58, bytes[10] == 32,
      bytes[13] == 58, bytes[16] == 58,
      bytes.enumerated().allSatisfy({
        [4, 7, 10, 13, 16].contains($0.offset) || (48...57).contains($0.element)
      })
    else { return nil }
    let values = text.split(whereSeparator: { $0 == ":" || $0 == " " }).compactMap { Int($0) }
    guard values.count == 6, values[0] > 0, values[3] < 24, values[4] < 60, values[5] < 60 else {
      return nil
    }
    let parts = DateComponents(year: values[0], month: values[1], day: values[2])
    return localDay(parts, in: zone)
  }

  static func videoDate(_ date: Date, in zone: TimeZone) -> Date? {
    guard date.timeIntervalSince1970.isFinite else { return nil }
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = .gmt
    return localDay(utc.dateComponents([.year, .month, .day], from: date), in: zone)
  }

  private static func localDay(_ parts: DateComponents, in zone: TimeZone) -> Date? {
    var gregorian = Calendar(identifier: .gregorian)
    gregorian.timeZone = zone
    guard let year = parts.year, (1...9999).contains(year), let date = gregorian.date(from: parts),
      gregorian.dateComponents([.year, .month, .day], from: date) == parts
    else { return nil }
    return gregorian.startOfDay(for: date)
  }

  static func grouped(
    _ photos: [GalleryListingPhoto], calendar: Calendar,
    cameraDay: (GalleryListingPhoto) -> Date?
  ) -> [Self] {
    var groups: [Date?: [GalleryListingPhoto]] = [:]
    for photo in photos {
      let day =
        cameraDay(photo)
        ?? FolderPhotoTimelineDay.modificationDate(of: photo.item).map {
          calendar.startOfDay(for: $0)
        }
      groups[day, default: []].append(photo)
    }
    return groups.map {
      Self(date: $0.key, photos: $0.value.sorted(by: GalleryListingPhoto.precedes))
    }.sorted {
      switch ($0.date, $1.date) {
      case (let lhs?, let rhs?): lhs > rhs
      case (.some, nil): true
      default: false
      }
    }
  }
}

/// The enclosing Gallery request owns the account, source, calendar, scene
/// and offline catalog revision. A refreshed parent can still replace a file.
struct GalleryOrder: Sendable {
  private var dates: [[Data]: Date] = [:]
  private var checked: Set<[Data]> = []

  private func version(_ photo: GalleryListingPhoto) -> [Data] {
    let item = photo.item
    return photo.id + [
      Data(photo.space.davRoot.absoluteString.utf8), Data(item.url.absoluteString.utf8),
      Data(item.name.utf8), Data((item.etag ?? "").utf8), Data((item.listedContentType ?? "").utf8),
      Data((item.size.map(String.init) ?? "").utf8),
    ]
  }

  mutating func retain(_ photos: [GalleryListingPhoto]) {
    let versions = Set(photos.map(version))
    checked.formIntersection(versions)
    dates = dates.filter { versions.contains($0.key) }
  }

  func needsDate(_ photo: GalleryListingPhoto) -> Bool { !checked.contains(version(photo)) }

  mutating func record(_ day: Date?, for photo: GalleryListingPhoto) {
    let key = version(photo)
    checked.insert(key)
    dates[key] = day
  }

  func date(for photo: GalleryListingPhoto) -> Date? { dates[version(photo)] }

  func window(
    _ photos: [GalleryListingPhoto], calendar: Calendar, offset: Int, limit: Int
  ) -> [GalleryListingPhoto] {
    guard offset >= 0, limit > 0, offset < photos.count else { return [] }
    let groups = GalleryDay.grouped(photos, calendar: calendar, cameraDay: date(for:))
    return Array(groups.lazy.flatMap(\.photos).dropFirst(offset).prefix(limit))
  }
}

/// A failed request is never proof that a path is empty. A definite denial
/// can free its page slots without erasing any of the browsed listings.
/// Retire this projection on refresh, source change or loss of admission.
struct GalleryUnavailableFolders {
  private var blocked: [[Data]: (CloudSpace, URL)] = [:]
  var isEmpty: Bool { blocked.isEmpty }

  mutating func record(_ photo: GalleryListingPhoto, error: Error) {
    guard let failure = error as? CloudError,
      [.http(403), .http(404), .http(410)].contains(failure)
    else { return }
    blocked[photo.parentKey] = (photo.space, photo.folder)
  }

  func applying(to catalog: GalleryListings) -> GalleryListings {
    var visible = catalog
    for (space, folder) in blocked.values {
      visible.evict(space: space, folder: folder)
    }
    return visible
  }
}

/// Each refresh checks the visible folders first. If edits move other rows into the
/// page, authorize those parents too. Never follow churn through the whole catalog.
struct GalleryPageCheck {
  private var checked: [[Data]: [CloudItem]] = [:]

  mutating func record(_ folder: GalleryListingPhoto, children: [CloudItem]) {
    // Keep the same memory bound as the catalog, including evicted folders.
    let count = checked.values.reduce(0) { $0 + $1.count }
    if count + children.count > GalleryListings.rowLimit {
      // A displaced page can include entirely different folders. Retire
      // previous proof rather than retaining a second catalog of stale items.
      checked = checked.mapValues { _ in [] }
    }
    checked[folder.parentKey] = children.count <= GalleryListings.rowLimit ? children : []
  }

  /// A previous page is an ordering hint only. Keep the current catalog's
  /// labels and require the same parent, file version and byte length.
  static func continuing(
    _ previous: [GalleryListingPhoto], in eligible: [GalleryListingPhoto]
  ) -> [GalleryListingPhoto] {
    guard !previous.isEmpty else { return [] }
    let wanted = Set(previous.map(\.id))
    let matches = Dictionary(grouping: eligible.filter { wanted.contains($0.id) }, by: \.id)
    return previous.compactMap { old in
      guard let candidates = matches[old.id], candidates.count == 1,
        let current = candidates.first, old.parentKey == current.parentKey,
        old.isVerified(in: [current.item])
      else { return nil }
      return current
    }
  }

  func pending(in window: [GalleryListingPhoto]) -> [GalleryListingPhoto] {
    var seen = Set(checked.keys)
    return window.filter { seen.insert($0.parentKey).inserted }
  }

  func verified(in window: [GalleryListingPhoto]) -> [GalleryListingPhoto] {
    window.filter { photo in
      checked[photo.parentKey].map { photo.isVerified(in: $0) } ?? false
    }
  }
}

/// Indexes successful ordinary folder reads for one sign-in. Results still require live access.
struct GalleryListings {
  private static let folderLimit = 64
  fileprivate static let rowLimit = 4_096

  private struct Path: Hashable {
    let host: String
    let port: Int
    let parts: [Data]

    init?(_ url: URL) {
      guard let url = URLComponents(url: url, resolvingAgainstBaseURL: true),
        url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !host.isEmpty,
        url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
        !url.percentEncodedPath.contains("//")
      else { return nil }
      var parts: [Data] = []
      for segment in url.percentEncodedPath.split(separator: "/") {
        guard let name = segment.removingPercentEncoding, Self.isSafe(name) else { return nil }
        parts.append(Data(name.utf8))
      }
      self.host = host
      self.port = url.port ?? 443
      self.parts = parts
    }

    func contains(_ path: Self) -> Bool {
      host == path.host && port == path.port && path.parts.starts(with: parts)
    }

    private static func isSafe(_ name: String) -> Bool {
      var decoded = name
      for _ in 0..<8 {
        guard decoded != ".", decoded != "..", !decoded.contains("/"), !decoded.contains("\\"),
          !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return false }
        guard let next = decoded.removingPercentEncoding, next != decoded else { return true }
        decoded = next
      }
      return false
    }
  }

  private struct SpaceKey: Hashable {
    let id: Data
    let rootID: Data
    let root: Path
    let personal: Bool

    init?(_ space: CloudSpace) {
      let personal = space.isPersonal == true
      guard personal != (space.isProject == true), !space.id.isEmpty, !space.rootItemID.isEmpty,
        let root = Path(space.davRoot), !root.parts.isEmpty,
        !root.parts.contains(where: { GalleryListings.isVault(String(decoding: $0, as: UTF8.self)) }
        )
      else { return nil }
      self.id = Data(space.id.utf8)
      self.rootID = Data(space.rootItemID.utf8)
      self.root = root
      self.personal = personal
    }
  }

  private struct Row {
    let path: Path
    let item: CloudItem
    var id: Data { Data(item.id.utf8) }
    var isOrdinaryFolder: Bool {
      item.isFolder && !item.isEncryptedBoundary && !GalleryListings.isVault(item.name)
    }
  }

  private struct Listing {
    let key: SpaceKey
    let path: Path
    let folder: URL
    let folderID: String
    let rows: [Row]
    var id: Data { Data(folderID.utf8) }
  }

  private var listings: [Listing] = []
  private(set) var revision = UUID()

  mutating func record(space: CloudSpace, folder: URL, folderID: String, items: [CloudItem]) {
    guard let key = SpaceKey(space), let path = Path(folder), key.root.contains(path) else {
      return
    }
    let id = Data(folderID.utf8)
    guard !id.isEmpty, provesFolder(key: key, path: path, id: id),
      path.parts.dropFirst(key.root.parts.count).allSatisfy({
        !Self.isVault(String(decoding: $0, as: UTF8.self))
      }),
      let rows = Self.rows(items, in: path, folderID: id)
    else {
      evict(space: space, folder: folder)
      return
    }

    let children = Dictionary(
      uniqueKeysWithValues: rows.filter(\.isOrdinaryFolder).map {
        ($0.path.parts[path.parts.count], $0.id)
      })
    let oldFolderID = listings.first { $0.key == key && $0.path == path }?.id
    let rejectedChildren = listings.filter {
      $0.key == key && path.contains($0.path) && $0.path.parts.count == path.parts.count + 1
        && children[$0.path.parts[path.parts.count]] != $0.id
    }
    listings.removeAll { listing in
      guard listing.key == key, path.contains(listing.path) else { return false }
      return listing.path == path || (oldFolderID.map { $0 != id } ?? false)
        || children[listing.path.parts[path.parts.count]] == nil
        || rejectedChildren.contains { $0.path.contains(listing.path) }
    }
    revision = UUID()
    listings.append(Listing(key: key, path: path, folder: folder, folderID: folderID, rows: rows))
    while listings.count > Self.folderLimit
      || listings.reduce(0, { $0 + $1.rows.count }) > Self.rowLimit
    {
      // Keep ancestor proofs when there is a choice of listing to discard.
      guard
        let index = listings.firstIndex(where: { entry in
          !listings.contains { child in
            child.key == entry.key && child.path != entry.path && entry.path.contains(child.path)
          }
        })
      else { break }
      listings.remove(at: index)
    }
  }

  private func provesFolder(key: SpaceKey, path: Path, id: Data) -> Bool {
    if path == key.root { return id == key.rootID }
    // A deep link alone cannot establish the identity or visibility of its ancestors.
    guard
      let parent = listings.first(where: {
        $0.key == key && $0.path.parts.count + 1 == path.parts.count && $0.path.contains(path)
      })
    else { return false }
    return parent.rows.contains { $0.path == path && $0.id == id && $0.isOrdinaryFolder }
  }

  mutating func evict(space: CloudSpace, folder: URL) {
    guard let path = Path(folder) else { return }
    let id = Data(space.id.utf8)
    revision = UUID()
    listings.removeAll { $0.key.id == id && path.contains($0.path) }
  }

  func photos(
    spaces: [CloudSpace], source: GallerySource, display: BrowserFileDisplay, includeVideos: Bool
  ) -> [GalleryListingPhoto] {
    let candidates = spaces.compactMap { space in SpaceKey(space).map { (space, $0) } }
    let ids = Dictionary(grouping: spaces, by: { Data($0.id.utf8) })
    let paths = spaces.compactMap { Path($0.davRoot) }
    let rootIDs = Dictionary(grouping: spaces, by: { Data($0.rootItemID.utf8) })
    return candidates.flatMap { space, key -> [GalleryListingPhoto] in
      guard ids[key.id]?.count == 1, rootIDs[key.rootID]?.count == 1,
        paths.filter({ $0.contains(key.root) || key.root.contains($0) }).count == 1,
        let scope = scope(source: source, key: key)
      else { return [] }
      return photos(
        in: space, key: key, scope: scope, display: display, includeVideos: includeVideos)
    }
  }

  private func scope(source: GallerySource, key: SpaceKey) -> Path? {
    switch source {
    case .all: key.root
    case .selected(let ids): ids.contains(key.id) ? key.root : nil
    case .current(let space, let folder):
      SpaceKey(space) == key ? Path(folder).flatMap { key.root.contains($0) ? $0 : nil } : nil
    }
  }

  private func photos(
    in space: CloudSpace, key: SpaceKey, scope: Path, display: BrowserFileDisplay,
    includeVideos: Bool
  ) -> [GalleryListingPhoto] {
    ordinaryRows(in: space, key: key, scope: scope, display: display) { item in
      FolderPhotoTimelineDay.includes(item, display: display, includeVideos: includeVideos)
    }
  }

  func cachedDescendantFiles(
    in space: CloudSpace, below folder: URL, folderID: String, showHidden: Bool
  ) -> [CloudItem] {
    guard let key = SpaceKey(space), let scope = Path(folder),
      listings.contains(where: {
        $0.key == key && $0.path == scope && $0.id == Data(folderID.utf8)
      })
    else { return [] }
    return ordinaryRows(in: space, key: key, scope: scope, display: .init(showHidden: showHidden)) {
      !$0.isFolder && !$0.isEncryptedBoundary
    }.filter {
      Path($0.folder) != scope
    }.map(\.item)
  }

  private func ordinaryRows(
    in space: CloudSpace, key: SpaceKey, scope: Path, display: BrowserFileDisplay,
    includes: (CloudItem) -> Bool
  ) -> [GalleryListingPhoto] {
    let read = listings.filter { $0.key == key }
    let byPath = Dictionary(uniqueKeysWithValues: read.map { ($0.path, $0) })
    var pathsByID: [Data: Set<Path>] = [:]
    for listing in read {
      pathsByID[listing.id, default: []].insert(listing.path)
      for row in listing.rows {
        pathsByID[row.id, default: []].insert(row.path)
      }
    }

    // Only follow direct children proved by the retained parent listing.
    var pending: [(Path, Data)] = [(key.root, key.rootID)]
    var files: [GalleryListingPhoto] = []
    while let (path, id) = pending.popLast() {
      guard pathsByID[id]?.count == 1, let listing = byPath[path], listing.id == id,
        display.showHidden
          || path.parts.dropFirst(key.root.parts.count).allSatisfy({
            display.includes(name: String(decoding: $0, as: UTF8.self))
          }),
        path.contains(scope) || scope.contains(path)
      else { continue }
      for row in listing.rows.reversed()
      where row.isOrdinaryFolder
        && display.includes(row.item, matching: "")
      {
        pending.append((row.path, row.id))
      }
      guard scope.contains(path) else { continue }
      for row in listing.rows
      where pathsByID[row.id]?.count == 1 && !Self.isVault(row.item.name)
        && display.includes(row.item, matching: "") && includes(row.item)
      {
        files.append(
          GalleryListingPhoto(
            space: space, folder: listing.folder, folderID: listing.folderID,
            item: row.item))
      }
    }
    return files
  }

  private static func rows(_ items: [CloudItem], in path: Path, folderID: Data) -> [Row]? {
    guard items.count <= rowLimit else { return nil }
    var names: Set<Data> = []
    var ids: Set<Data> = [folderID]
    var rows: [Row] = []
    for item in items {
      let name = Data(item.name.utf8)
      let id = Data(item.id.utf8)
      guard !id.isEmpty, !name.isEmpty, let child = Path(item.url), path.contains(child),
        child.parts.count == path.parts.count + 1, child.parts.last == name,
        names.insert(name).inserted, ids.insert(id).inserted
      else { return nil }
      rows.append(Row(path: child, item: item))
    }
    return rows
  }

  private static func isVault(_ name: String) -> Bool {
    var decoded = name
    for _ in 0..<8 {
      if decoded.lowercased().hasSuffix(".vault") { return true }
      guard let next = decoded.removingPercentEncoding, next != decoded else { return false }
      decoded = next
    }
    return true
  }
}

extension GalleryListings {
  /// Cache only candidates for a future live check. No permissions, image
  /// bytes, local metadata, credentials or precomputed authorization.
  static let maximumSnapshotBytes = 4 * 1024 * 1024

  private struct Snapshot: Codable {
    let version: Int
    let account: Data
    let server: Data
    let folders: [Folder]

    struct Folder: Codable {
      let spaceID: Data
      let rootID: Data
      let root: URL
      let personal: Bool
      let folder: URL
      let folderID: String
      let entries: [Item]
    }

    struct Item: Codable {
      let id: String
      let name: String
      let url: URL
      let folder: Bool
      let size: Int64?
      let modified: Date?
      let etag: String?
      let type: String?

      init(_ item: CloudItem) {
        id = item.id
        name = item.name
        url = item.url
        folder = item.isFolder
        size = folder ? nil : item.size
        modified = folder ? nil : FolderPhotoTimelineDay.modificationDate(of: item)
        etag = folder ? nil : item.etag
        type = folder ? nil : item.listedContentType?.split(separator: ";").first.map(String.init)
      }

      func candidate() throws -> CloudItem {
        let item = CloudItem(
          id: id, name: name, url: url, isFolder: folder, size: size,
          modifiedAt: modified, etag: etag, listedContentType: type)
        guard !GalleryListings.isVault(name),
          folder || item.listedFileType == .image || item.listedFileType == .video
        else { throw CocoaError(.fileReadCorruptFile) }
        return item
      }
    }
  }

  func snapshot(accountID: String, server: URL, spaces: [CloudSpace]) throws -> Data {
    guard !accountID.isEmpty, let origin = Path(server) else { throw CocoaError(.fileWriteUnknown) }
    // Reuse the normal alias, ancestry and vault checks before projecting.
    let eligible = photos(
      spaces: spaces, source: .all,
      display: BrowserFileDisplay(showHidden: true), includeVideos: true)
    let media = Dictionary(grouping: eligible, by: { Data($0.space.id.utf8) })
    var folders: [Snapshot.Folder] = []
    var remaining = Self.maximumSnapshotBytes
    for space in spaces {
      try Task.checkCancellation()
      guard let key = SpaceKey(space), key.root.host == origin.host, key.root.port == origin.port,
        let files = media[key.id]
      else { continue }
      let parents = Set(files.compactMap { Path($0.folder) })
      let photos = Set(files.map { Data($0.item.id.utf8) })
      let branches = listings.filter { listing in
        listing.key == key && parents.contains(where: listing.path.contains)
      }
      let paths = Set(branches.map(\.path))
      for branch in branches {
        try Task.checkCancellation()
        let entries = branch.rows.compactMap { row -> Snapshot.Item? in
          guard row.isOrdinaryFolder ? paths.contains(row.path) : photos.contains(row.id)
          else { return nil }
          return Snapshot.Item(row.item)
        }
        for item in entries {
          remaining -=
            item.url.absoluteString.utf8.count + item.name.utf8.count + item.id.utf8.count
            + (item.etag?.utf8.count ?? 0) + (item.type?.utf8.count ?? 0)
          guard remaining >= 0 else { throw CocoaError(.fileWriteOutOfSpace) }
        }
        folders.append(
          .init(
            spaceID: key.id, rootID: key.rootID, root: space.davRoot,
            personal: key.personal, folder: branch.folder, folderID: branch.folderID,
            entries: entries))
      }
    }
    let data = try JSONEncoder().encode(
      Snapshot(
        version: 1, account: Data(accountID.utf8),
        server: Data(server.absoluteString.utf8), folders: folders))
    guard data.count <= Self.maximumSnapshotBytes else { throw CocoaError(.fileWriteOutOfSpace) }
    return data
  }

  static func restore(_ data: Data, accountID: String, server: URL, spaces: [CloudSpace]) throws
    -> Self
  {
    guard data.count <= maximumSnapshotBytes, !accountID.isEmpty, let origin = Path(server)
    else { throw CocoaError(.fileReadCorruptFile) }
    let cache = try JSONDecoder().decode(Snapshot.self, from: data)
    guard cache.version == 1, cache.account == Data(accountID.utf8),
      cache.server == Data(server.absoluteString.utf8), cache.folders.count <= folderLimit,
      cache.folders.reduce(0, { $0 + $1.entries.count }) <= rowLimit
    else { throw CocoaError(.fileReadCorruptFile) }
    let current = Dictionary(grouping: spaces, by: { Data($0.id.utf8) })
    var catalog = Self()
    var seen = Set<Path>()
    for folder in cache.folders.sorted(by: {
      $0.folder.pathComponents.count < $1.folder.pathComponents.count
    }) {
      try Task.checkCancellation()
      guard let matches = current[folder.spaceID], matches.count == 1, let space = matches.first,
        let key = SpaceKey(space), key.root.host == origin.host, key.root.port == origin.port,
        key.rootID == folder.rootID, key.personal == folder.personal,
        space.davRoot.absoluteString.utf8.elementsEqual(folder.root.absoluteString.utf8)
      else { continue }
      guard let path = Path(folder.folder), key.root.contains(path), seen.insert(path).inserted
      else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let items = try folder.entries.map { try $0.candidate() }
      catalog.record(space: space, folder: folder.folder, folderID: folder.folderID, items: items)
      guard catalog.listings.last?.path == path else { throw CocoaError(.fileReadCorruptFile) }
    }
    return catalog
  }
}
