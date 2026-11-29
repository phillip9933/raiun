import Combine
import Foundation
import RaiunCore

enum FavoritesProvenance: Equatable { case unknown, saved, checked }
enum FavoritesPhase: Equatable { case idle, loading, refreshing, changing, locating }

enum AccountFavoritesError: LocalizedError {
  case unavailable, sampleAccount, refreshAfterChange
  var errorDescription: String? {
    switch self {
    case .unavailable: "This account or folder changed. Close Favorites and open it again."
    case .sampleAccount: "These are sample files. Favorites needs a connected server."
    case .refreshAfterChange:
      "The server accepted the change, but Favorites could not be refreshed. Refresh to check the saved list."
    }
  }
}

@MainActor
final class FavoritesModel: ObservableObject {
  @Published private(set) var listing: FavoritesListing?
  @Published private(set) var provenance = FavoritesProvenance.unknown
  @Published private(set) var phase = FavoritesPhase.idle
  @Published private(set) var failure: String?
  private(set) var context: AccountSearchContext?
  private var revision = UUID()
  private var work: Task<Bool, Never>?
  private var workID: UUID?
  var disk: FavoritesDisk?

  #if DEBUG
    // DEV-LIMIT(IOS-010): Hosted tests supply isolated synthetic services only.
    private(set) var testServices: FavoritesServices?
    func installTestServices(_ services: FavoritesServices) { testServices = services }
  #endif

  var busy: Bool { phase != .idle }

  func membership(item: CloudItem, space: CloudSpace, account: SavedAccount) -> Bool? {
    guard provenance == .checked, context?.account == account, let listing else { return nil }
    return listing.keys.contains(FavoriteKey(spaceID: space.id, resourceID: item.id))
  }

  func contains(_ locator: FavoriteLocator) -> Bool {
    listing?.rows.contains {
      $0.id == FavoriteKey(spaceID: locator.space.id, resourceID: locator.resourceID)
        && $0.locator.accountID.utf8.elementsEqual(locator.accountID.utf8)
        && $0.locator.url.absoluteString.utf8.elementsEqual(locator.url.absoluteString.utf8)
    } == true
  }

  func isCurrent(_ ticket: UUID, context: AccountSearchContext) -> Bool {
    revision == ticket && self.context?.account == context.account
      && self.context?.generation == context.generation
  }

  func publish(_ listing: FavoritesListing, provenance: FavoritesProvenance) {
    self.listing = listing
    self.provenance = provenance
  }

  func markSaved() { provenance = listing == nil ? .unknown : .saved }

  func cancel(clear: Bool = false) {
    let wasBusy = busy
    revision = UUID()
    work?.cancel()
    phase = .idle
    failure = nil
    if wasBusy { markSaved() }
    if clear {
      context = nil
      listing = nil
      provenance = .unknown
    }
  }

  func drain() async {
    cancel(clear: true)
    let ticket = revision
    let previous = work
    _ = await previous?.value
    if revision == ticket {
      work = nil
      workID = nil
    }
  }

  /// Own credential, network and disk work together. Replacement work first waits
  /// for its cancelled predecessor, including an already admitted cache write.
  func run(
    context: AccountSearchContext, phase: FavoritesPhase,
    current: @escaping @MainActor () -> Bool,
    operation: @escaping @MainActor (UUID) async throws -> Bool
  ) async -> Bool {
    guard !Task.isCancelled else { return false }
    if self.context?.account != context.account { cancel(clear: true) }
    self.context = context
    let ticket = UUID()
    revision = ticket
    let previous = work
    previous?.cancel()
    self.phase = phase
    failure = nil
    let task = Task { @MainActor in
      _ = await previous?.value
      defer { if self.revision == ticket { self.phase = .idle } }
      guard !Task.isCancelled, self.isCurrent(ticket, context: context), current() else {
        return false
      }
      do { return try await operation(ticket) } catch is CancellationError { return false } catch {
        guard !Task.isCancelled, self.isCurrent(ticket, context: context), current() else {
          return false
        }
        self.markSaved()
        self.failure = Self.message(error)
        return false
      }
    }
    work = task
    workID = ticket
    let result = await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    if workID == ticket {
      work = nil
      workID = nil
    }
    return result
  }

  static func message(_ error: Error) -> String {
    if let error = error as? AccountFavoritesError { return error.localizedDescription }
    if let error = error as? FavoriteInventoryError {
      switch error {
      case .incompleteResponse:
        return "The server did not return a complete Favorites list. Refresh to try again."
      case .unsupportedLocation:
        return "One or more Favorites locations cannot be checked. Browse to them from their Space."
      }
    }
    if let error = error as? FavoriteInventoryStoreError { return error.localizedDescription }
    if let error = error as? FavoritesError { return error.localizedDescription }
    if let error = error as? CloudError { return error.localizedDescription }
    if error is SearchError { return "This server does not support loading Favorites." }
    if error is SearchHydrationError {
      return "This location changed. Refresh Favorites or browse to it from its Space."
    }
    if error is LocalStorageError { return "Unlock your device to access this account." }
    if let error = error as? OAuthSessionError { return error.localizedDescription }
    return "Favorites could not finish. Check your connection and sign-in, then try again."
  }
}
