import Combine
import Foundation
import RaiunCore

struct OnlinePreviewTarget {
  let id = UUID()
  let session: AccountSearchContext
  let item: CloudItem
  let space: CloudSpace
  let folder: URL?
}

enum OnlinePreviewError: Equatable, Sendable, LocalizedError {
  case unavailable, sampleAccount, busy
  var errorDescription: String? {
    switch self {
    case .unavailable: "This file or account changed. Refresh Files and try again."
    case .sampleAccount: "These are sample files. Preview needs a connected server."
    case .busy: "Close the current preview or finish temporary file cleanup first."
    }
  }
}

@MainActor
struct OnlinePreviewServices {
  let files: PreviewFiles
  let authorization: @MainActor () async throws -> AccessCredential
  let checkedRequest:
    @MainActor (CloudItem, CloudSpace, AccessCredential) async throws -> URLRequest
  let downloader: FileDownloader
  let presenter: LocalPreviewPresenter
}

/// Owns one whole account task, including the viewer's actual dismissal. Temporary
/// bytes never enter OfflineCatalog or transfer history. Failed cleanup retains
/// the exact lease and blocks another preview until explicitly retried.
@MainActor
final class OnlinePreviewModel: ObservableObject {
  @Published private(set) var busy = false
  @Published private(set) var preparing = false
  @Published private(set) var received: Int64 = 0
  @Published private(set) var length: Int64 = 0
  @Published private(set) var failure: String?
  @Published private(set) var cleanupRequired = false
  private(set) var accountID: String?
  private(set) var name = ""
  private(set) var retryTarget: OnlinePreviewTarget?
  private var ticket: UUID?
  private var operationID: String?
  private weak var library: FileLibrary?
  private var lifetime: LocalPreviewLifetime?
  private var presenter: LocalPreviewPresenter?
  private var accepted = false
  private var invalidated = false

  private enum OwnedFile {
    case reserved(PreviewReservation)
    case prepared(PreparedPreviewFile)
    // A reserve failure can leave a newly created UUID directory before it can
    // return its opaque lease. No viewer/writer has started in this phase.
    case interruptedReservation(String)
    var accountID: String {
      switch self {
      case .reserved(let file): file.accountID
      case .prepared(let file): file.accountID
      case .interruptedReservation(let accountID): accountID
      }
    }
    func discard(using files: PreviewFiles) throws {
      switch self {
      case .reserved(let file): try files.discard(file)
      case .prepared(let file): try files.discard(file)
      case .interruptedReservation(let accountID):
        for _ in 0..<128 {
          if !(try files.cleanupOrphans(accountID: accountID)).more { return }
        }
        throw PreviewFilesError.storage
      }
    }
  }
  private var failedCleanup: (files: PreviewFiles, owned: OwnedFile)?

  #if DEBUG
    // DEV-LIMIT(IOS-013): Hosted service dependencies only; no Release injection.
    private(set) var testServices: OnlinePreviewServices?
    func installTestServices(_ services: OnlinePreviewServices) { testServices = services }
  #endif

  func start(
    target: OnlinePreviewTarget, library: FileLibrary, admission: UUID, canRetry: Bool = false,
    current: @escaping @MainActor () -> Bool,
    accountCurrent: @escaping @MainActor () -> Bool,
    services: @escaping @MainActor () throws -> OnlinePreviewServices,
    onPresented: @escaping @MainActor (LocalPreviewReceipt) -> Void
  ) throws {
    try Task.checkCancellation()
    guard !busy, failedCleanup == nil else { throw OnlinePreviewError.busy }
    guard current() else { throw OnlinePreviewError.unavailable }
    try Self.validate(target.item)
    self.library = library
    ticket = target.id
    accountID = target.session.account.id
    name = target.item.name
    length = target.item.size!
    received = 0
    retryTarget = nil
    failure = nil
    accepted = false
    invalidated = false
    busy = true
    preparing = true
    // MainActor cannot execute the task body before this synchronous registration.
    guard
      let id = library.enqueueAccountTask(
        accountID: target.session.account.id,
        onFinished: { self.finish(ticket: target.id) },
        operation: {
          await self.run(
            target: target, admission: admission, canRetry: canRetry, current: current,
            accountCurrent: accountCurrent,
            services: services, onPresented: onPresented)
        })
    else {
      finish(ticket: target.id)
      throw OnlinePreviewError.unavailable
    }
    operationID = id
  }

  private func finish(ticket: UUID) {
    guard self.ticket == ticket else { return }
    operationID = nil
    lifetime = nil
    presenter = nil
    self.ticket = nil
    // Keep admission closed to another preview through every earlier publication.
    preparing = false
    busy = false
  }

  func report(_ error: Error, accountID: String?) {
    guard !busy, !cleanupRequired else { return }
    self.accountID = accountID
    retryTarget = nil
    failure = Self.message(error)
  }

  func dismissFailure() {
    guard !cleanupRequired else { return }
    retryTarget = nil
    if failure != nil { failure = nil }
  }

  func browserContextChanged() {
    dismissFailure()
    if busy && !accepted { cancel() }
  }

  func drain() async {
    cancel()
    if let operationID, let library { await library.waitForAccountTask(operationID) }
  }

  /// An obsolete UI handoff must never cancel a later unrelated preview.
  func cancel(targetID: UUID) {
    if ticket == targetID { cancel() }
  }

  func cancel() {
    invalidated = true
    if let operationID { library?.cancel(operationID) }
    if let lifetime { presenter?.dismiss(lifetime) }
  }

  func hasFailedCleanup(accountID: String) -> Bool {
    failedCleanup?.owned.accountID == accountID
  }

  /// Ordinary and historical previews share this owner. Keep admission and
  /// the bounded sweep synchronous so a new viewer cannot take a lease midway.
  func clearUnusedPreviews(accountID: String, files: PreviewFiles) throws -> PreviewCleanupResult {
    guard !busy else { throw OnlinePreviewError.busy }
    if hasFailedCleanup(accountID: accountID) {
      retryCleanup()
      guard !hasFailedCleanup(accountID: accountID) else { throw PreviewFilesError.storage }
    }
    return try files.cleanupOrphans(accountID: accountID, maximumSessions: 32)
  }

  func retryCleanup() {
    guard !busy, let failedCleanup else { return }
    do {
      try failedCleanup.owned.discard(using: failedCleanup.files)
      self.failedCleanup = nil
      cleanupRequired = false
      failure = nil
    } catch {
      failure = "The temporary preview could not be removed. Unlock your device and retry cleanup."
    }
  }

  /// Only after the durable account journal has successfully removed its bytes.
  func forgetRemovedAccount(_ accountID: String) {
    if failedCleanup?.owned.accountID == accountID {
      failedCleanup = nil
      cleanupRequired = false
      failure = nil
    }
  }

  private func run(
    target: OnlinePreviewTarget, admission: UUID, canRetry: Bool,
    current: @escaping @MainActor () -> Bool,
    accountCurrent: @escaping @MainActor () -> Bool,
    services factory: @MainActor () throws -> OnlinePreviewServices,
    onPresented: @escaping @MainActor (LocalPreviewReceipt) -> Void
  ) async {
    var services: OnlinePreviewServices?
    var owned: OwnedFile?
    var presentedLifetime: LocalPreviewLifetime?
    do {
      try require(target, current: current)
      let dependency = try factory()
      services = dependency
      let authorization = try await dependency.authorization()
      try require(target, current: current)
      let request = try await dependency.checkedRequest(target.item, target.space, authorization)
      try require(target, current: current)
      owned = .interruptedReservation(target.session.account.id)
      let reservation = try dependency.files.reserve(
        accountID: target.session.account.id, name: target.item.name, expectedLength: length)
      owned = .reserved(reservation)
      _ = try await dependency.downloader.download(
        request: request, expectedETag: target.item.etag!, expectedLength: reservation.length,
        destination: reservation.destination,
        progress: { [weak self] received, _ in
          await self?.progress(received, ticket: target.id)
        })
      try require(target, current: current)
      let prepared = try dependency.files.finish(reservation)
      owned = .prepared(prepared)
      let record = OfflineRecord(
        accountID: target.session.account.id, item: target.item, spaceID: target.space.id)
      presenter = dependency.presenter
      let handle = try dependency.presenter.present(
        record: record, account: target.session.account, admission: admission,
        current: {
          self.ticket == target.id && !self.invalidated && accountCurrent()
            && self.library?.isAccountAdmitted(target.session.account.id) == true
            && (self.accepted || current())
        },
        fileURL: {
          guard accountCurrent(), !self.invalidated else { throw OnlinePreviewError.unavailable }
          return try dependency.files.fileURL(for: prepared)
        },
        onPresented: { receipt in
          guard self.ticket == target.id, !self.invalidated else { return }
          self.accepted = true
          self.preparing = false
          onPresented(receipt)
        })
      // Capture the exact returned lifetime even if cancellation happened inside
      // a synchronous presentation callback. The handler then runs immediately.
      presentedLifetime = handle
      lifetime = handle
      let owner = dependency.presenter
      await withTaskCancellationHandler {
        await handle.waitUntilFinished()
      } onCancel: {
        Task { @MainActor in owner.dismiss(handle) }
      }
    } catch {
      if !(error is CancellationError), !invalidated, current() {
        retryTarget = canRetry ? target : nil
        failure = Self.message(error)
      }
    }
    if let presentedLifetime, !presentedLifetime.isFinished, let services {
      services.presenter.dismiss(presentedLifetime)
      await presentedLifetime.waitUntilFinished()
    }
    if let owned, let services {
      do { try owned.discard(using: services.files) } catch {
        retryTarget = nil
        failedCleanup = (services.files, owned)
        cleanupRequired = true
        failure =
          "The temporary preview could not be removed. Unlock your device and retry cleanup."
      }
    }
  }

  private func require(_ target: OnlinePreviewTarget, current: @MainActor () -> Bool) throws {
    try Task.checkCancellation()
    guard ticket == target.id, !invalidated, current(),
      library?.isAccountAdmitted(target.session.account.id) == true
    else { throw OnlinePreviewError.unavailable }
  }

  private func progress(_ value: Int64, ticket: UUID) {
    guard self.ticket == ticket, !invalidated else { return }
    received = value
  }

  static func validate(_ item: CloudItem) throws {
    guard !item.isFolder, !item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
    guard let length = item.size, length >= 0 else { throw CloudError.invalidResponse }
    guard length <= PreviewFiles.maximumBytes else { throw PreviewFilesError.sizeLimit }
    // Cheap pre-credential admission; checkedDownloadRequest repeats authoritative
    // item/ancestor/version checks and FileDownloader validates the final response.
    guard let tag = item.etag, tag.first == "\"", tag.last == "\"", tag.utf8.count >= 2,
      tag.dropFirst().dropLast().unicodeScalars.allSatisfy({
        $0.value == 0x21 || (0x23...0x7e).contains($0.value) || (0x80...0xff).contains($0.value)
      })
    else { throw CloudError.preconditionRequired }
  }

  private static func message(_ error: Error) -> String {
    if let error = error as? OnlinePreviewError { return error.localizedDescription }
    if error is FileVersionContentError {
      return
        "This version no longer matches the checked history. Refresh Version history and try again."
    }
    if let error = error as? PreviewFilesError { return error.localizedDescription }
    if let error = error as? LocalPreviewError { return error.localizedDescription }
    if let error = error as? FileDownloadError { return error.localizedDescription }
    if let error = error as? CloudError { return error.localizedDescription }
    return "The preview could not be prepared. Check your connection, sign-in and device lock."
  }
}
