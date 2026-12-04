import Combine
import Foundation
import RaiunCore

/// Immutable metadata selection, not a prepared request, credential or durable content grant.
struct FileVersionPreviewSelection {
  let context: FileVersionsContext
  let listing: FileVersionListing
  let version: RemoteFileVersion
  let target: OnlinePreviewTarget
  var id: UUID { target.id }

  @MainActor
  init(
    context: FileVersionsContext, listing: FileVersionListing, version: RemoteFileVersion
  ) throws {
    let matches = listing.versions.filter { $0.id.utf8.elementsEqual(version.id.utf8) }
    guard context.accepts(listing), matches.count == 1, let matched = matches.first,
      Self.sameVersion(matched, version)
    else { throw FileVersionContentError.staleSelection }
    let historical = Self.item(context.item, version: version)
    try OnlinePreviewModel.validate(historical)
    self.context = context
    self.listing = listing
    self.version = version
    target = OnlinePreviewTarget(
      session: context.session, item: historical, space: context.space, folder: context.folder)
  }

  @MainActor
  static func eligible(_ version: RemoteFileVersion, item: CloudItem) -> Bool {
    (try? OnlinePreviewModel.validate(Self.item(item, version: version))) != nil
  }

  static func sameVersion(_ lhs: RemoteFileVersion, _ rhs: RemoteFileVersion) -> Bool {
    lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.size == rhs.size
      && lhs.modifiedAt == rhs.modifiedAt
      && lhs.etag.map({ Data($0.utf8) }) == rhs.etag.map({ Data($0.utf8) })
  }

  private static func item(_ item: CloudItem, version: RemoteFileVersion) -> CloudItem {
    CloudItem(
      id: item.id, name: item.name, url: item.url, isFolder: item.isFolder,
      size: version.size, modifiedAt: version.modifiedAt, etag: version.etag,
      permissions: item.permissions, isEncryptedBoundary: item.isEncryptedBoundary)
  }
}

/// One native-sheet dismissal consumes one selection. It cannot replay on a later dismissal.
@MainActor
final class FileVersionPreviewHandoff: ObservableObject {
  private var pending: FileVersionPreviewSelection?
  private var ticket: UUID?
  private var cancellation: (() -> Void)?
  private var observation: AnyCancellable?

  @discardableResult
  func stage(
    _ selection: FileVersionPreviewSelection, store: AppStore, active: Bool
  ) throws -> UUID {
    try Task.checkCancellation()
    guard active, !store.isUITest, store.fileVersionsContextIsCurrent(selection.context) else {
      throw OnlinePreviewError.unavailable
    }
    guard !store.onlinePreview.busy, !store.onlinePreview.cleanupRequired else {
      throw OnlinePreviewError.busy
    }
    // A fresh operation identity prevents re-staging the same metadata from reviving old work.
    let staged = try FileVersionPreviewSelection(
      context: selection.context, listing: selection.listing, version: selection.version)
    invalidate()
    pending = staged
    ticket = staged.id
    cancellation = { store.onlinePreview.cancel(targetID: staged.id) }
    observation = store.objectWillChange.sink { [weak self] _ in self?.invalidate() }
    return staged.id
  }

  func current(_ id: UUID) -> Bool { ticket == id }

  func consume(store: AppStore, active: Bool) -> FileVersionPreviewSelection? {
    guard let selection = pending else { return nil }
    pending = nil
    guard active, current(selection.id), !store.isUITest,
      store.fileVersionsContextIsCurrent(selection.context)
    else {
      invalidate()
      return nil
    }
    return selection
  }

  func invalidatePending() {
    if pending != nil { invalidate() }
  }

  func invalidate() {
    pending = nil
    ticket = nil
    observation?.cancel()
    observation = nil
    let cancel = cancellation
    cancellation = nil
    cancel?()
  }
}
