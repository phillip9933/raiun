import Combine
import Foundation
import RaiunCore

struct TransferEntry: Codable, Identifiable, Sendable {
  enum Status: String, Codable, Sendable {
    case preparing, uploading, downloading, completed, alreadyPresent, failed, cancelled, interrupted

    var isActive: Bool { self == .preparing || self == .uploading || self == .downloading }
  }
  enum Direction: String, Codable, Sendable { case download, upload }
  let id: String
  let accountID: String
  let item: CloudItem
  let space: CloudSpace
  let startedAt: Date
  var status: Status
  var received: Int64
  var direction: Direction? = nil
  var totalBytes: Int64? = nil

  var transferDirection: Direction { direction ?? .download }
}

/// Serializes catalog changes on the main actor. Credentials are never queued on disk.
@MainActor
final class FileLibrary: ObservableObject {
  @Published private(set) var transfers: [TransferEntry] = []
  @Published private(set) var uploadProgress: [String: FileUploadProgress] = [:]
  @Published private(set) var offline: [OfflineRecord] = []
  @Published var message: String?
  @Published private(set) var pendingLocalRecoveryAccounts = Set<String>()
  private struct ActiveTransfer {
    let accountID: String
    let task: Task<Void, Never>
  }
  private final class UploadBytes {
    var data: Data?
    let maximumBytes: Int64

    init(data: Data, maximumBytes: Int64) {
      self.data = data
      self.maximumBytes = maximumBytes
    }
  }
  private enum UploadInput {
    case file(URL)
    case generated(UploadBytes)
    case backup(FolderBackupFile, FolderBackupSource, CloudAccount)

    var fileURL: URL? {
      if case .file(let url) = self { return url }
      return nil
    }
  }
  private var tasks: [String: ActiveTransfer] = [:]
  private var failedUploadCopies: [String: [String: StagedUploadFile]] = [:]
  private var pendingSourceCleanupAccounts = Set<String>()
  private var pendingHistoryAccounts = Set<String>()
  private var admittedAccounts = Set<String>()
  private var activeAccountID: String?
  private var restored = false
  private let storageRoot: URL?
  private let uploader: FileUploader

  init(storageRoot: URL? = nil, uploader: FileUploader = FileUploader()) {
    self.storageRoot = storageRoot
    self.uploader = uploader
  }

  private func root() throws -> URL {
    if let storageRoot { return storageRoot }
    return try FileLibraryDisk.root()
  }

  private func catalog() throws -> OfflineCatalog {
    OfflineCatalog(root: try root().appendingPathComponent("Offline", isDirectory: true))
  }

  func restore(accounts: [SavedAccount]) throws {
    guard restored || tasks.isEmpty else { throw LocalStorageError.unavailable }
    admittedAccounts = Set(accounts.map(\.id))
    if restored {
      for work in tasks.values where !admittedAccounts.contains(work.accountID) {
        work.task.cancel()
      }
      transfers.removeAll { !admittedAccounts.contains($0.accountID) }
      if let activeAccountID, !admittedAccounts.contains(activeAccountID) { selectAccount(nil) }
      try persistTransfers()
      return
    }
    let file = try root().appendingPathComponent("transfers.json")
    if FileManager.default.fileExists(atPath: file.path) {
      let saved = try JSONDecoder().decode([TransferEntry].self, from: Data(contentsOf: file))
      guard Set(saved.map(\.id)).count == saved.count,
        saved.allSatisfy({ UUID(uuidString: $0.id) != nil && UUID(uuidString: $0.accountID) != nil }
        )
      else {
        throw LocalStorageError.unavailable
      }
      transfers = saved.filter { admittedAccounts.contains($0.accountID) }.map { entry in
        var entry = entry
        if entry.status.isActive { entry.status = .interrupted }
        return entry
      }
      try persistTransfers()
    }
    for account in accounts {
      try catalog().discardInterruptedDownloads(accountID: account.id)
      try FileLibraryDisk.cleanupUploads(accountID: account.id, root: root())
      try FileLibraryDisk.cleanupPreviews(accountID: account.id, root: root())
    }
    restored = true
  }

  func selectAccount(_ accountID: String?) {
    activeAccountID = accountID
    offline = []
    guard let accountID, admittedAccounts.contains(accountID) else { return }
    do { offline = try catalog().read(accountID: accountID) } catch {
      message = "Saved files could not be opened. Unlock your device and try again."
    }
  }

  func admit(_ accountID: String) { admittedAccounts.insert(accountID) }

  func download(item: CloudItem, space: CloudSpace, account: SavedAccount, request: URLRequest) {
    guard admittedAccounts.contains(account.id), !item.isFolder,
      let length = item.size, let etag = item.etag
    else { return }
    guard
      !transfers.contains(where: {
        $0.accountID == account.id && $0.item.id == item.id && $0.space.id == space.id
          && $0.status == .downloading
      })
    else {
      message = "This file is already downloading."
      return
    }
    let record = OfflineRecord(accountID: account.id, item: item, spaceID: space.id)
    let entry = TransferEntry(
      id: record.id, accountID: account.id, item: item, space: space,
      startedAt: Date(), status: .downloading, received: 0)
    do {
      let catalog = try catalog()
      let staging = try catalog.stagingURL(for: record)
      transfers.insert(entry, at: 0)
      do { try persistTransfers() } catch {
        transfers.removeAll { $0.id == entry.id }
        throw error
      }
      tasks[entry.id] = ActiveTransfer(
        accountID: account.id,
        // The transfer owns its library until persistence and cleanup finish.
        // The nested progress callback does not extend that ownership.
        task: Task { [self] in
          defer { tasks[entry.id] = nil }
          do {
            _ = try await FileDownloader().download(
              request: request, expectedETag: etag,
              expectedLength: length, destination: staging
            ) { [weak self] received, _ in
              await self?.updateProgress(id: entry.id, received: received)
            }
            try Task.checkCancellation()
            guard admittedAccounts.contains(account.id) else { throw CancellationError() }
            _ = try catalog.commit(record, downloadedFile: staging)
            finish(id: entry.id, status: .completed)
            if activeAccountID == account.id { selectAccount(account.id) }
          } catch {
            // Only this transfer owns this staging destination.
            if FileManager.default.fileExists(atPath: staging.path) {
              do { try FileManager.default.removeItem(at: staging) } catch {
                message =
                  "A temporary download could not be removed. Unlock your device and retry account recovery."
              }
            }
            finish(
              id: entry.id,
              status: Task.isCancelled || error is CancellationError ? .cancelled : .failed)
          }
        })
    } catch {
      message = "The download could not be started. Check available storage and unlock your device."
    }
  }

  /// Enqueues preparation and upload together. The caller retains its source grant or
  /// private picker copy until this transfer stops. The original source is never removed.
  @discardableResult
  func upload(
    source: URL, name: String, destination: URL, space: CloudSpace, account: SavedAccount,
    credential: @escaping @MainActor () async throws -> AccessCredential,
    sourceFinished: @escaping @MainActor () throws -> Void = {}
  ) -> String? {
    enqueueUpload(
      source: .file(source), name: name, destination: destination, space: space, account: account,
      contentType: "application/octet-stream", condition: .createOnly,
      credential: credential, sourceFinished: sourceFinished, acknowledged: nil)
  }

  func uploadBackup(
    _ file: FolderBackupFile, from source: FolderBackupSource, account: SavedAccount,
    destination: URL, space: CloudSpace,
    credential: @escaping @MainActor () async throws -> AccessCredential
  ) -> String? {
    let cloud = CloudAccount(id: account.id, server: account.server, displayName: account.displayName)
    guard let name = file.relativePath.last else { return nil }
    return enqueueUpload(
      source: .backup(file, source, cloud), name: name, destination: destination, space: space,
      account: account, contentType: "application/octet-stream", condition: .createOnly,
      credential: credential, sourceFinished: {}, acknowledged: nil)
  }

  @discardableResult
  func upload(
    generated data: Data, maximumBytes: Int64, contentType: String,
    name: String, destination: URL, space: CloudSpace, account: SavedAccount,
    condition: UploadCondition = .createOnly,
    credential: @escaping @MainActor () async throws -> AccessCredential,
    acknowledged: (@MainActor () -> Void)? = nil
  ) -> String? {
    guard Int64(data.count) <= maximumBytes else { return nil }
    return enqueueUpload(
      source: .generated(UploadBytes(data: data, maximumBytes: maximumBytes)),
      name: name, destination: destination, space: space, account: account,
      contentType: contentType, condition: condition, credential: credential, sourceFinished: {},
      acknowledged: acknowledged)
  }

  private func enqueueUpload(
    source: UploadInput, name: String, destination: URL, space: CloudSpace,
    account: SavedAccount, contentType: String, condition: UploadCondition,
    credential: @escaping @MainActor () async throws -> AccessCredential,
    sourceFinished: @escaping @MainActor () throws -> Void,
    acknowledged: (@MainActor () -> Void)?
  ) -> String? {
    guard admittedAccounts.contains(account.id) else { return nil }
    do {
      let client = OpenCloudClient(
        account: CloudAccount(
          id: account.id, server: account.server,
          displayName: account.displayName))
      let checked = try client.childURL(
        name: name, parent: destination.deletingLastPathComponent(), in: space)
      guard checked.absoluteString == destination.absoluteString else {
        throw CloudError.invalidEndpoint
      }
      guard
        !transfers.contains(where: {
          $0.accountID == account.id && $0.transferDirection == .upload
            && $0.item.url == destination && $0.status.isActive
        })
      else {
        message = "This destination already has an upload in progress."
        return nil
      }
      let staging = try UploadStaging(
        root: root().appendingPathComponent("Uploads", isDirectory: true))
      let id = UUID().uuidString
      let item = CloudItem(
        id: id, name: name, url: destination, isFolder: false,
        size: nil, modifiedAt: nil, etag: nil)
      let entry = TransferEntry(
        id: id, accountID: account.id, item: item, space: space,
        startedAt: Date(), status: .preparing, received: 0, direction: .upload)
      transfers.insert(entry, at: 0)
      do { try persistTransfers() } catch {
        transfers.removeAll { $0.id == id }
        throw error
      }
      // The main actor cannot run this task until registration completes; no await precedes it.
      tasks[id] = ActiveTransfer(
        accountID: account.id,
        task: Task {
          defer {
            tasks[id] = nil
            refreshLocalRecoveryAccounts()
          }
          await runUpload(
            source: source, entry: entry, client: client, staging: staging,
            contentType: contentType,
            condition: condition, credential: credential, sourceFinished: sourceFinished,
            acknowledged: acknowledged)
        })
      return id
    } catch {
      message =
        "The upload could not be queued. Check the destination, available storage and device lock."
      return nil
    }
  }

  private func runUpload(
    source: UploadInput, entry: TransferEntry, client: OpenCloudClient, staging: UploadStaging,
    contentType: String, condition: UploadCondition,
    credential: @escaping @MainActor () async throws -> AccessCredential,
    sourceFinished: @escaping @MainActor () throws -> Void,
    acknowledged: (@MainActor () -> Void)?
  ) async {
    var prepared: StagedUploadFile?
    var status = TransferEntry.Status.failed
    var submitted = false
    var scopedAccess = false
    var sourceReleased = false
    var sourceCleanupFailed = false
    func releaseSource() {
      guard !sourceReleased else { return }
      sourceReleased = true
      if scopedAccess, let file = source.fileURL {
        file.stopAccessingSecurityScopedResource()
        scopedAccess = false
      }
      if case .generated(let bytes) = source { bytes.data = nil }
      do { try sourceFinished() } catch { sourceCleanupFailed = true }
    }
    do {
      try requireAdmission(entry.accountID)
      let progress: @Sendable (Int64, Int64) async -> Void = { [weak self] copied, total in
        await self?.preparationProgress(
          id: entry.id, accountID: entry.accountID, copied: copied, total: total)
      }
      let file: StagedUploadFile
      switch source {
      case .file(let url):
        // Private picker copies need no grant; false does not mean access was denied.
        scopedAccess = url.startAccessingSecurityScopedResource()
        file = try await staging.importFile(
          from: url, accountID: entry.accountID, maximumBytes: .max, progress: progress)
      case .generated(let bytes):
        guard let data = bytes.data else { throw UploadStagingError.invalidSource }
        file = try await staging.importData(
          data, accountID: entry.accountID, maximumBytes: bytes.maximumBytes, progress: progress)
      case .backup(let entry, let source, let account):
        file = try await staging.importBackupFile(entry, from: source, account: account)
      }
      prepared = file
      releaseSource()
      try requireAdmission(entry.accountID)
      preparationProgress(
        id: entry.id, accountID: entry.accountID, copied: file.length, total: file.length)
      let authorization = try await credential()
      try requireAdmission(entry.accountID)
      let request = try client.uploadRequest(
        to: entry.item.url, in: entry.space, length: file.length,
        contentType: contentType, condition: condition, credential: authorization)
      guard let index = transfers.firstIndex(where: { $0.id == entry.id }) else {
        throw CancellationError()
      }
      transfers[index].status = .uploading
      uploadProgress[entry.id] = FileUploadProgress(sent: 0, total: file.length)
      try persistTransfers()
      submitted = true
      _ = try await uploader.upload(request: request, source: file.url) { [weak self] progress in
        await self?.recordUploadProgress(
          id: entry.id, accountID: entry.accountID, progress: progress)
      }
      // A known server acknowledgement takes precedence over later local cancellation or cleanup.
      status = .completed
      try requireAdmission(entry.accountID)
    } catch {
      if case .backup = source, submitted, error as? CloudError == .preconditionRequired {
        // FileUploader reports this only after an occupied create-only preflight.
        status = .alreadyPresent
      } else if status != .completed {
        status = Task.isCancelled || error is CancellationError ? .cancelled : .failed
        if submitted {
          message =
            "The upload stopped. The server may have saved the file. Check the destination before trying again."
        } else if status == .failed {
          message =
            "The upload could not be prepared. Check available storage, your sign-in and the destination."
        }
      }
    }
    releaseSource()
    var cleanupFailed = false
    if let prepared {
      do { try staging.discard(prepared) } catch {
        cleanupFailed = true
        // Preserve the admitted account ID's spelling; staging uses a canonical UUID.
        failedUploadCopies[entry.accountID, default: [:]][entry.id] = prepared
      }
    }
    if sourceCleanupFailed { pendingSourceCleanupAccounts.insert(entry.accountID) }
    let historySaved = finish(id: entry.id, status: status, reportFailure: false)
    if status == .completed && historySaved && admittedAccounts.contains(entry.accountID)
      && !Task.isCancelled
    {
      acknowledged?()
    }
    if !historySaved { pendingHistoryAccounts.insert(entry.accountID) }
    if cleanupFailed || sourceCleanupFailed || !historySaved {
      var issues: [String] = []
      if cleanupFailed { issues.append("The private upload copy could not be removed.") }
      if sourceCleanupFailed { issues.append("The imported source copy could not be released.") }
      if !historySaved { issues.append("Transfer history could not be saved.") }
      message =
        (status == .completed
          ? "Upload complete. " : "Upload stopped; check the destination before trying again. ")
        + issues.joined(separator: " ")
        + " Unlock your device, then choose Retry local cleanup in Transfers."
    }
  }

  /// Retries only finished transfers' known failed leaves. Source owners must retry
  /// their own failed-copy receipts; active sources and other staged uploads stay intact.
  @discardableResult
  func retryLocalCleanup(
    accountID: String, sourceCleanup: @MainActor () throws -> Void = {}
  ) -> Bool {
    guard admittedAccounts.contains(accountID), pendingLocalRecoveryAccounts.contains(accountID)
    else { return false }
    var failed = false
    if let copies = failedUploadCopies[accountID], !copies.isEmpty {
      do {
        let staging = try UploadStaging(
          root: root().appendingPathComponent("Uploads", isDirectory: true))
        for (transferID, file) in copies where tasks[transferID] == nil {
          do {
            try staging.discard(file)
            failedUploadCopies[accountID]?[transferID] = nil
          } catch { failed = true }
        }
        if failedUploadCopies[accountID]?.isEmpty == true { failedUploadCopies[accountID] = nil }
      } catch { failed = true }
    }
    do {
      try sourceCleanup()
      pendingSourceCleanupAccounts.remove(accountID)
    } catch {
      pendingSourceCleanupAccounts.insert(accountID)
      failed = true
    }
    do { try persistTransfers() } catch {
      pendingHistoryAccounts.insert(accountID)
      failed = true
    }
    refreshLocalRecoveryAccounts()
    if failed || pendingLocalRecoveryAccounts.contains(accountID) {
      message =
        "Local cleanup could not finish. Unlock your device and choose Retry local cleanup again."
      return false
    }
    message = "Local cleanup finished."
    return true
  }

  private func refreshLocalRecoveryAccounts() {
    let finishedCopies = failedUploadCopies.filter { _, copies in
      copies.contains { transferID, _ in tasks[transferID] == nil }
    }
    pendingLocalRecoveryAccounts = Set(finishedCopies.keys)
      .union(pendingSourceCleanupAccounts).union(pendingHistoryAccounts)
  }

  private func requireAdmission(_ accountID: String) throws {
    try Task.checkCancellation()
    guard admittedAccounts.contains(accountID) else { throw CancellationError() }
  }

  private func preparationProgress(id: String, accountID: String, copied: Int64, total: Int64) {
    guard admittedAccounts.contains(accountID),
      let index = transfers.firstIndex(where: { $0.id == id }),
      transfers[index].status == .preparing
    else { return }
    transfers[index].received = copied
    transfers[index].totalBytes = total
  }

  private func recordUploadProgress(id: String, accountID: String, progress: FileUploadProgress) {
    guard admittedAccounts.contains(accountID), tasks[id]?.task.isCancelled == false,
      let entry = transfers.first(where: { $0.id == id && $0.accountID == accountID }),
      entry.status == .uploading, progress.total == entry.totalBytes,
      progress.sent >= 0, progress.sent <= progress.total,
      let previous = uploadProgress[id], progress.sent > previous.sent
    else { return }
    uploadProgress[id] = progress
  }

  /// Registers a transient account lifetime without creating transfer history or
  /// an Offline entry. Cancellation/removal awaits the same task through cleanup.
  @discardableResult
  func enqueueAccountTask(
    accountID: String, operation: @escaping @MainActor () async -> Void
  ) -> String? {
    guard admittedAccounts.contains(accountID), !Task.isCancelled else { return nil }
    let id = UUID().uuidString
    tasks[id] = ActiveTransfer(
      accountID: accountID,
      task: Task { @MainActor in
        defer { self.tasks[id] = nil }
        await operation()
      })
    return id
  }

  func isAccountAdmitted(_ accountID: String) -> Bool { admittedAccounts.contains(accountID) }

  func waitForAccountTask(_ id: String) async {
    if let task = tasks[id]?.task { await task.value }
  }

  func cancel(_ id: String) { tasks[id]?.task.cancel() }

  func cancelAll(accountID: String) async {
    admittedAccounts.remove(accountID)
    for entry in transfers where entry.accountID == accountID { uploadProgress[entry.id] = nil }
    let work = tasks.values.filter { $0.accountID == accountID }.map(\.task)
    for task in work { task.cancel() }
    for task in work { await task.value }
    if activeAccountID == accountID { selectAccount(nil) }
  }

  func forgetRemovedAccount(_ accountID: String) {
    for entry in transfers where entry.accountID == accountID { uploadProgress[entry.id] = nil }
    transfers.removeAll { $0.accountID == accountID }
    failedUploadCopies[accountID] = nil
    pendingSourceCleanupAccounts.remove(accountID)
    pendingHistoryAccounts.remove(accountID)
    refreshLocalRecoveryAccounts()
  }

  func removeOffline(_ record: OfflineRecord) {
    guard record.accountID == activeAccountID, admittedAccounts.contains(record.accountID) else {
      return
    }
    do {
      try catalog().remove(record)
      selectAccount(record.accountID)
    } catch { message = "The saved file could not be removed. Unlock your device and try again." }
  }

  func previewURL(_ record: OfflineRecord) throws -> URL {
    guard record.accountID == activeAccountID, admittedAccounts.contains(record.accountID) else {
      throw LocalStorageError.unavailable
    }
    return try catalog().fileURL(for: record)
  }

  private func updateProgress(id: String, received: Int64) {
    guard let index = transfers.firstIndex(where: { $0.id == id }),
      transfers[index].status == .downloading
    else { return }
    transfers[index].received = received
  }

  @discardableResult
  private func finish(id: String, status: TransferEntry.Status, reportFailure: Bool = true) -> Bool
  {
    uploadProgress[id] = nil
    guard let index = transfers.firstIndex(where: { $0.id == id }) else { return true }
    transfers[index].status = status
    do {
      try persistTransfers()
      return true
    } catch {
      if reportFailure {
        message =
          "Transfer history could not be saved. Check available storage and unlock your device."
      }
      return false
    }
  }

  private func persistTransfers() throws {
    try JSONEncoder().encode(transfers).write(
      to: root().appendingPathComponent("transfers.json"),
      options: [.atomic, .completeFileProtection])
    pendingHistoryAccounts.removeAll()
    refreshLocalRecoveryAccounts()
  }
}
