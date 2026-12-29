import Combine
import Foundation
import RaiunCore
import Synchronization
import UniformTypeIdentifiers

struct TransferEntry: Codable, Identifiable, Sendable {
  enum Status: String, Codable, Sendable {
    case preparing, uploading, downloading, completed, alreadyPresent, failed, cancelled,
      interrupted

    var isActive: Bool { self == .preparing || self == .uploading || self == .downloading }
  }
  enum Direction: String, Codable, Sendable { case download, upload }
  enum UploadFailure: String, Codable, Sendable { case occupiedDestination }
  let id: String
  let accountID: String
  let item: CloudItem
  let space: CloudSpace
  let startedAt: Date
  var status: Status
  var received: Int64
  var direction: Direction? = nil
  var totalBytes: Int64? = nil
  var uploadFailure: UploadFailure? = nil

  var transferDirection: Direction { direction ?? .download }

  /// Occupied destinations are recorded only when the create-only HEAD stops the PUT.
  var isConfirmedUploadConflict: Bool {
    transferDirection == .upload && uploadFailure == .occupiedDestination
  }

  var canClearHistory: Bool {
    status == .completed || status == .alreadyPresent
      || (status == .cancelled && (transferDirection == .download || isConfirmedUploadConflict))
  }
}

/// Serializes catalog changes on the main actor. Credentials are never queued on disk.
@MainActor
final class FileLibrary: ObservableObject {
  @Published private var visibleTransfers: [TransferEntry] = []
  @Published private var visibleUploadProgress: [String: FileUploadProgress] = [:]
  private(set) var offlineRevision = UUID()
  @Published private var visibleOffline: [OfflineRecord] = [] {
    didSet { offlineRevision = UUID() }
  }
  @Published private var visibleFolderPins: [OfflineFolderPin] = []
  @Published private var visibleMessage: String?
  @Published private var visibleRecoveryAccounts = Set<String>()
  var transfers: [TransferEntry] { accessController.contentIsReady ? visibleTransfers : [] }
  var uploadProgress: [String: FileUploadProgress] {
    accessController.contentIsReady ? visibleUploadProgress : [:]
  }
  var offline: [OfflineRecord] { accessController.contentIsReady ? visibleOffline : [] }
  var offlineFolderPins: [OfflineFolderPin] {
    accessController.contentIsReady ? visibleFolderPins : []
  }
  var pendingLocalRecoveryAccounts: Set<String> {
    accessController.contentIsReady ? visibleRecoveryAccounts : []
  }
  var message: String? {
    get { accessController.contentIsReady ? visibleMessage : nil }
    set { visibleMessage = accessController.contentIsReady ? newValue : nil }
  }
  let accessController: AppLockController
  private var history: [TransferEntry] = [] { didSet { publishProjections() } }
  private var progressValues: [String: FileUploadProgress] = [:] {
    didSet { publishProjections() }
  }
  private var recoveryAccounts = Set<String>()
  private struct ActiveTransfer {
    let accountID: String
    let admission: AppLockController.Admission
    let task: Task<Void, Never>
  }
  private enum UploadCleanup {
    case staged(StagedUploadFile)
    case interrupted(UploadStagingCleanupReceipt)
  }
  private final class UploadBytes {
    var data: Data?
    let maximumBytes: Int64
    let checkAdmission: @Sendable () throws -> Void
    let receipt: GeneratedUploadReceipt?
    let workflowScan: WorkflowScanUpload?

    init(
      data: Data, maximumBytes: Int64, checkAdmission: @escaping @Sendable () throws -> Void,
      receipt: GeneratedUploadReceipt?, workflowScan: WorkflowScanUpload?
    ) {
      self.data = data
      self.maximumBytes = maximumBytes
      self.checkAdmission = checkAdmission
      self.receipt = receipt
      self.workflowScan = workflowScan
    }
  }
  private enum UploadInput {
    case file(URL, validatePickerSource: @MainActor () throws -> Void)
    case generated(UploadBytes)
    case backup(FolderBackupFile, FolderBackupSource, CloudAccount)
    case photoBackup(PhotoBackupReview.Candidate, PhotoBackupAccess, @Sendable () -> Bool)
    case incomingShare(ShareHandoffMetadata, ShareHandoffStore)

    var fileURL: URL? {
      if case .file(let url, _) = self { return url }
      return nil
    }

    var isBackup: Bool {
      switch self {
      case .backup, .photoBackup: true
      default: false
      }
    }

    var generatedReceipt: GeneratedUploadReceipt? {
      if case .generated(let bytes) = self { return bytes.receipt }
      return nil
    }

    var workflowScan: WorkflowScanUpload? {
      if case .generated(let bytes) = self { return bytes.workflowScan }
      return nil
    }

    var checkUploadAdmission: @Sendable () throws -> Void {
      if case .generated(let bytes) = self { return bytes.checkAdmission }
      guard case .photoBackup(_, let access, let current) = self else { return {} }
      return {
        do { try PhotoBackupOriginalReader.require(access, current: current) } catch {
          throw CancellationError()
        }
      }
    }
  }
  private var tasks: [String: ActiveTransfer] = [:]
  private var failedUploadCopies: [String: [String: UploadCleanup]] = [:]
  private var pendingSourceCleanupAccounts = Set<String>()
  private var pendingHistoryAccounts = Set<String>()
  private var pendingDownloadCleanupAccounts = Set<String>()
  private var admittedAccounts = Set<String>()
  private var activeAccountID: String?
  private var restored = false
  private let storageRoot: URL?
  private let uploader: FileUploader
  private let downloader: FileDownloader
  private let transferContinuation: ActiveTransferContinuation

  init(
    access: AppLockController, storageRoot: URL? = nil,
    uploader: FileUploader = FileUploader(), downloader: FileDownloader = FileDownloader(),
    transferContinuation: ActiveTransferContinuation = ActiveTransferContinuation()
  ) {
    accessController = access
    self.storageRoot = storageRoot
    self.uploader = uploader
    self.downloader = downloader
    self.transferContinuation = transferContinuation
  }

  #if DEBUG
    // DEV-LIMIT(IOS-015): Standalone private-root hosted fixtures only.
    convenience init(
      storageRoot: URL, uploader: FileUploader = FileUploader(),
      downloader: FileDownloader = FileDownloader()
    ) {
      self.init(
        access: AppLockController.hostedReadyDisabled(), storageRoot: storageRoot,
        uploader: uploader, downloader: downloader)
    }

    // DEV-LIMIT(IOS-029): One unsaved Offline item for the menu UI test.
    func installOfflineActionsFixture(_ record: OfflineRecord) {
      let arguments = ProcessInfo.processInfo.arguments
      guard arguments.contains("--ui-testing"), arguments.contains("--ui-offline-actions"),
        accessController.contentIsReady, activeAccountID == nil, admittedAccounts.isEmpty,
        visibleOffline.isEmpty
      else { return }
      visibleOffline = [record]
    }

    // DEV-LIMIT(IOS-026): Volatile transfer projections for the Storm UI test.
    func installStormTransferFixture(_ entries: [TransferEntry]) {
      let arguments = ProcessInfo.processInfo.arguments
      guard arguments.contains("--ui-testing"), arguments.contains("--ui-storm-transfers-test")
      else { return }
      let canInstall = accessController.contentIsReady && history.isEmpty && tasks.isEmpty
      NSLog(
        "%@",
        "RAIUN_UI_DOCK_TRANSFER_FIXTURE_V1 install=\(canInstall) ready=\(accessController.contentIsReady) has-history=\(!history.isEmpty) has-tasks=\(!tasks.isEmpty)"
      )
      guard canInstall else { return }
      history = entries
    }
  #endif

  struct Drain {
    fileprivate let tasks: [Task<Void, Never>]
    func wait() async {
      for task in tasks { await task.value }
    }
  }

  /// The controller revokes its epoch first. All accounts stop before any wait.
  func sealForAppLock() -> Drain {
    admittedAccounts.removeAll()
    activeAccountID = nil
    let work = tasks.values.map(\.task)
    for task in work { task.cancel() }
    transferContinuation.endAll()
    progressValues.removeAll()
    visibleOffline = []
    visibleFolderPins = []
    visibleMessage = nil
    publishProjections()
    return Drain(tasks: work)
  }

  func prepareForAppLock(
    accounts: [SavedAccount], preparation: AppLockController.Preparation
  ) throws {
    try accessController.requirePreparation(preparation)
    guard tasks.isEmpty else { throw LocalStorageError.unavailable }
    try restoreLocal(accounts: accounts)
    guard recoveryAccounts.isEmpty else { throw LocalStorageError.unavailable }
  }

  func publishForAppLock(admission: AppLockController.Admission) throws {
    try accessController.require(admission)
    guard recoveryAccounts.isEmpty else { throw LocalStorageError.unavailable }
    publishProjections()
  }

  private func publishProjections() {
    let ready = accessController.contentIsReady
    visibleTransfers = ready ? history : []
    visibleUploadProgress = ready ? progressValues : [:]
    visibleRecoveryAccounts = ready ? recoveryAccounts : []
    if !ready {
      visibleOffline = []
      visibleFolderPins = []
      visibleMessage = nil
    }
  }

  private func root() throws -> URL {
    if let storageRoot { return storageRoot }
    return try FileLibraryDisk.root()
  }

  func localTextDraftDisk() throws -> NewTextDraftStore {
    try NewTextDraftStore(library: root())
  }

  private func catalog() throws -> OfflineCatalog {
    OfflineCatalog(root: try root().appendingPathComponent("Offline", isDirectory: true))
  }

  func restore(accounts: [SavedAccount]) throws {
    try accessController.require(accessController.captureAdmission())
    try restoreLocal(accounts: accounts)
  }

  private func restoreLocal(accounts: [SavedAccount]) throws {
    guard restored || tasks.isEmpty else { throw LocalStorageError.unavailable }
    admittedAccounts = Set(accounts.map(\.id))
    if restored {
      revokeTransfers { !admittedAccounts.contains($0) }
      history.removeAll { !admittedAccounts.contains($0.accountID) }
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
      history = saved.filter { admittedAccounts.contains($0.accountID) }.map { entry in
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
    guard accessController.contentIsReady, !Task.isCancelled else {
      activeAccountID = nil
      visibleOffline = []
      visibleFolderPins = []
      return
    }
    activeAccountID = accountID
    visibleOffline = []
    visibleFolderPins = []
    guard let accountID, isAccountAdmitted(accountID) else { return }
    do {
      let inventory = try catalog().visibleInventory(accountID: accountID)
      visibleOffline = inventory.files
      visibleFolderPins = inventory.folderPins
      if inventory.cleanupPending {
        pendingDownloadCleanupAccounts.insert(accountID)
        refreshLocalRecoveryAccounts()
      }
    } catch {
      message = "Saved files could not be opened. Unlock your device and try again."
    }
  }

  func admit(_ accountID: String) {
    guard accessController.contentIsReady, !Task.isCancelled else { return }
    admittedAccounts.insert(accountID)
  }

  func hasPendingDownloadCleanup(accountID: String) -> Bool {
    accessController.contentIsReady && pendingDownloadCleanupAccounts.contains(accountID)
  }

  enum DownloadPublicationRecovery { case cleanupPending, uncertain }

  @discardableResult
  func download(
    item: CloudItem, space: CloudSpace, account: SavedAccount, request: URLRequest,
    using browsingDownloader: FileDownloader? = nil,
    continuationIsCurrent: (@MainActor @Sendable () -> Bool)? = nil,
    requireCurrent: (@MainActor @Sendable () throws -> Void)? = nil,
    expecting previous: OfflineCatalog.ExistingCopy = .unrestricted,
    onPublicationRecovery: (@MainActor (DownloadPublicationRecovery) -> Void)? = nil,
    onSettled: (@MainActor (TransferEntry.Status) -> Void)? = nil
  ) -> String? {
    guard let admission = try? accessController.captureAdmission(),
      admittedAccounts.contains(account.id), !Task.isCancelled, !item.isFolder,
      let length = item.size, let etag = item.etag
    else { return nil }
    guard !hasPendingDownloadCleanup(accountID: account.id) else {
      message = String(localized: "Retry local cleanup")
      return nil
    }
    guard
      !history.contains(where: {
        $0.accountID == account.id && $0.item.id == item.id && $0.space.id == space.id
          && $0.status == .downloading
      })
    else {
      message = "This file is already downloading."
      return nil
    }
    let record = OfflineRecord(
      accountID: account.id, item: item, spaceID: space.id,
      draftHandoffOrigin: SavedDraftHandoff.origin(for: item, in: space, account: account))
    let entry = TransferEntry(
      id: record.id, accountID: account.id, item: item, space: space,
      startedAt: Date(), status: .downloading, received: 0)
    do {
      try requireCurrent?()
      let catalog = try catalog()
      let staging = try catalog.stagingURL(for: record)
      history.insert(entry, at: 0)
      do { try persistTransfers() } catch {
        history.removeAll { $0.id == entry.id }
        throw error
      }
      tasks[entry.id] = ActiveTransfer(
        accountID: account.id, admission: admission,
        // The transfer owns its library until persistence and cleanup finish.
        // The nested progress callback does not extend that ownership.
        task: Task { [self] in
          var settledStatus = TransferEntry.Status.failed
          defer {
            onSettled?(settledStatus)
            transferContinuation.end(entry.id)
            tasks[entry.id] = nil
            refreshLocalRecoveryAccounts()
          }
          do {
            try requireAdmission(account.id, admission: admission)
            try requireCurrent?()
            _ = try await (browsingDownloader ?? downloader).download(
              request: request, expectedETag: etag,
              expectedLength: length, destination: staging,
              responseAccepted: { [self] in
                try await MainActor.run { try requireCurrent?() }
                try await continueAcceptedDownload(
                  entry.id, accountID: account.id, admission: admission,
                  isCurrent: continuationIsCurrent)
              }
            ) { [weak self] received, _ in
              await self?.updateProgress(id: entry.id, admission: admission, received: received)
            }
            try requireAdmission(account.id, admission: admission)
            try requireCurrent?()
            guard !hasPendingDownloadCleanup(accountID: account.id) else {
              throw OfflineCatalogError.cleanupFailed
            }
            let (_, inventory) = try catalog.publishDownload(
              record, downloadedFile: staging, expecting: previous)
            settledStatus = .completed
            if activeAccountID == account.id {
              visibleOffline = inventory.files
              visibleFolderPins = inventory.folderPins
            }
            finish(id: entry.id, status: .completed)
            if inventory.cleanupPending {
              pendingDownloadCleanupAccounts.insert(account.id)
              onPublicationRecovery?(.cleanupPending)
              message = String(
                localized:
                  "The file was saved offline. Use Retry local cleanup to finish removing the previous copy."
              )
            }
          } catch {
            let catalogError = error as? OfflineCatalogError
            if error as? FileDownloadError == .cleanupFailed
              || catalogError == .cleanupFailed || catalogError == .publicationUncertain
            {
              pendingDownloadCleanupAccounts.insert(account.id)
            }
            // Only this transfer owns this staging destination.
            if FileManager.default.fileExists(atPath: staging.path) {
              do { try FileManager.default.removeItem(at: staging) } catch {
                pendingDownloadCleanupAccounts.insert(account.id)
                message =
                  "A temporary download could not be removed. Unlock your device and retry account recovery."
              }
            }
            settledStatus = Task.isCancelled || error is CancellationError ? .cancelled : .failed
            finish(id: entry.id, status: settledStatus)
            if catalogError == .publicationUncertain {
              onPublicationRecovery?(.uncertain)
              message = String(
                localized:
                  "Raiun could not verify whether the file was saved. Retry local cleanup before downloading again."
              )
            }
          }
        })
      return entry.id
    } catch {
      message = "The download could not be started. Check available storage and unlock your device."
      return nil
    }
  }

  /// The GET is already running. Only its still-active originating scene can
  /// acquire a short assertion; unscoped downloads retain foreground behavior.
  private func continueAcceptedDownload(
    _ id: String, accountID: String, admission: AppLockController.Admission,
    isCurrent: (@MainActor @Sendable () -> Bool)?
  ) throws {
    try requireAdmission(accountID, admission: admission)
    guard accessController.confirmedSettings?.enabled == false, isCurrent?() == true,
      let task = tasks[id]?.task, !task.isCancelled
    else { return }
    try transferContinuation.begin(id) { task.cancel() }
  }

  func pickerUploadDestinationIsOccupied(_ request: URLRequest) async throws -> Bool {
    try await uploader.createDestinationIsOccupied(request)
  }

  /// Enqueues preparation and upload together. The caller retains its source grant or
  /// private picker copy until this transfer stops. The original source is never removed.
  @discardableResult
  func upload(
    source: URL, name: String, destination: URL, space: CloudSpace, account: SavedAccount,
    manualUploadIsCurrent: (@MainActor @Sendable () -> Bool)? = nil,
    using uploader: FileUploader? = nil,
    credential: @escaping @MainActor () async throws -> AccessCredential,
    validatePickerSource: @escaping @MainActor () throws -> Void = {},
    sourceFinished: @escaping @MainActor () throws -> Void = {}
  ) -> String? {
    enqueueUpload(
      source: .file(source, validatePickerSource: validatePickerSource), name: name,
      destination: destination, space: space, account: account,
      contentType: "application/octet-stream", condition: .createOnly,
      credential: credential, sourceFinished: sourceFinished, acknowledged: nil,
      manualUploadIsCurrent: manualUploadIsCurrent, using: uploader)
  }

  /// A comparison owns only its private stage. Preserve the exact recovery
  /// receipt if cleanup fails, just as for a submitted backup.
  func backupSourceDigest(
    accountID: String, stage: @escaping @Sendable (UploadStaging) async throws -> StagedUploadFile,
    expectedLength: Int64, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> String? {
    let admission = try accessController.captureAdmission()
    try requireAdmission(accountID, admission: admission)
    let staging = try UploadStaging(
      root: root().appendingPathComponent("Uploads", isDirectory: true))
    let id = UUID().uuidString
    let file: StagedUploadFile
    do {
      file = try await stage(staging)
    } catch let receipt as UploadStagingCleanupReceipt {
      failedUploadCopies[accountID, default: [:]][id] = .interrupted(receipt)
      refreshLocalRecoveryAccounts()
      throw receipt
    }
    let result: Result<String?, Error>
    do {
      try requireAdmission(accountID, admission: admission)
      guard file.accountID.utf8.elementsEqual(accountID.utf8) else { throw CancellationError() }
      if file.length == expectedLength {
        let digest = try await OpenCloudClient.backupStageDigest(
          file.url, length: file.length, requireCurrent: requireCurrent)
        result = .success(digest)
      } else {
        result = .success(nil)
      }
    } catch {
      result = .failure(error)
    }
    do {
      try staging.discard(file)
    } catch {
      failedUploadCopies[accountID, default: [:]][id] = .staged(file)
      refreshLocalRecoveryAccounts()
      throw error
    }
    try requireAdmission(accountID, admission: admission)
    return try result.get()
  }

  /// Register scheduled work with the same cancellation, account retirement
  /// and history paths as user-initiated transfers. The label stays human-readable.
  func scheduledUpload(
    accountID: String, name: String, destination: URL, space: CloudSpace,
    operation: @escaping @MainActor () async throws -> Int64
  ) async throws {
    let admission = try accessController.captureAdmission()
    try requireAdmission(accountID, admission: admission)
    let id = UUID().uuidString
    let entry = TransferEntry(
      id: id, accountID: accountID,
      item: CloudItem(
        id: id, name: name, url: destination, isFolder: false,
        size: nil, modifiedAt: nil, etag: nil),
      space: space, startedAt: Date(), status: .uploading, received: 0, direction: .upload)
    try persistTransfers(replacing: [entry] + history)
    let task = Task { @MainActor in
      defer {
        tasks[id] = nil
        refreshLocalRecoveryAccounts()
      }
      do {
        try requireAdmission(accountID, admission: admission)
        let size = try await operation()
        try requireAdmission(accountID, admission: admission)
        if let index = history.firstIndex(where: { $0.id == id }) {
          history[index].received = size
          history[index].totalBytes = size
        }
        _ = finish(id: id, status: .completed)
      } catch {
        if let receipt = error as? UploadStagingCleanupReceipt {
          failedUploadCopies[accountID, default: [:]][id] = .interrupted(receipt)
        }
        _ = finish(id: id, status: Task.isCancelled ? .interrupted : .failed)
      }
    }
    tasks[id] = ActiveTransfer(accountID: accountID, admission: admission, task: task)
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    try requireAdmission(accountID, admission: admission)
    guard history.first(where: { $0.id == id })?.status == .completed else {
      throw FolderBackupRunError.fileStopped
    }
  }

  func discardBackupStage(_ prepared: UniqueBackupUpload.Prepared) throws {
    do { try prepared.discard() } catch {
      let file = prepared.file
      failedUploadCopies[file.accountID, default: [:]][UUID().uuidString] = .staged(file)
      refreshLocalRecoveryAccounts()
      throw error
    }
  }

  func uploadBackup(
    _ file: FolderBackupFile, from source: FolderBackupSource, account: SavedAccount,
    destination: URL, space: CloudSpace, networkPolicy: HTTPNetworkPolicy = .standard,
    credential: @escaping @MainActor () async throws -> AccessCredential
  ) -> String? {
    let cloud = CloudAccount(
      id: account.id, server: account.server, displayName: account.displayName)
    guard let name = file.relativePath.last else { return nil }
    return enqueueUpload(
      source: .backup(file, source, cloud), name: name, destination: destination, space: space,
      account: account, contentType: "application/octet-stream", condition: .createOnly,
      networkPolicy: networkPolicy,
      credential: credential, sourceFinished: {}, acknowledged: nil)
  }

  func uploadIncomingShare(
    _ file: ShareHandoffMetadata, from inbox: ShareHandoffStore, account: SavedAccount,
    destination: URL, space: CloudSpace,
    credential: @escaping @MainActor () async throws -> AccessCredential
  ) -> String? {
    enqueueUpload(
      source: .incomingShare(file, inbox), name: file.filename, destination: destination,
      space: space, account: account, contentType: "application/octet-stream",
      condition: .createOnly, credential: credential, sourceFinished: {}, acknowledged: nil)
  }

  func uploadPhotoBackup(
    _ candidate: PhotoBackupReview.Candidate, access: PhotoBackupAccess, account: SavedAccount,
    space: CloudSpace, networkPolicy: HTTPNetworkPolicy = .standard,
    current: @escaping @Sendable () -> Bool,
    beforeSubmit: FileUploadStart? = nil,
    credential: @escaping @MainActor () async throws -> AccessCredential
  ) -> String? {
    let contentType = UTType(candidate.resource.typeIdentifier)?.preferredMIMEType
    return enqueueUpload(
      source: .photoBackup(candidate, access, current),
      name: candidate.destination.lastPathComponent, destination: candidate.destination,
      space: space, account: account, contentType: contentType ?? "application/octet-stream",
      condition: .createOnly, networkPolicy: networkPolicy, credential: credential,
      sourceFinished: {}, acknowledged: nil,
      beforeSubmit: beforeSubmit)
  }

  @discardableResult
  func upload(
    generated data: Data, maximumBytes: Int64, contentType: String,
    name: String, destination: URL, space: CloudSpace, account: SavedAccount,
    condition: UploadCondition = .createOnly,
    checkAdmission: @escaping @Sendable () throws -> Void = {},
    receipt: GeneratedUploadReceipt? = nil,
    beforeSubmit: FileUploadStart? = nil,
    workflowScan: WorkflowScanUpload? = nil,
    credential: @escaping @MainActor () async throws -> AccessCredential,
    acknowledged: (@MainActor () -> Void)? = nil,
    verifyWrite: (@MainActor (AccessCredential) async throws -> Void)? = nil
  ) -> String? {
    guard Int64(data.count) <= maximumBytes, (try? checkAdmission()) != nil else { return nil }
    if let workflowScan {
      guard case .createOnly = condition, beforeSubmit != nil,
        workflowScan.logicalURL.absoluteString.utf8.elementsEqual(destination.absoluteString.utf8)
      else { return nil }
    }
    return enqueueUpload(
      source: .generated(
        UploadBytes(
          data: data, maximumBytes: maximumBytes, checkAdmission: checkAdmission, receipt: receipt,
          workflowScan: workflowScan)),
      name: name, destination: destination, space: space, account: account,
      contentType: contentType, condition: condition, credential: credential, sourceFinished: {},
      acknowledged: acknowledged, beforeSubmit: beforeSubmit, verifyWrite: verifyWrite)
  }

  private func enqueueUpload(
    source: UploadInput, name: String, destination: URL, space: CloudSpace,
    account: SavedAccount, contentType: String, condition: UploadCondition,
    networkPolicy: HTTPNetworkPolicy = .standard,
    credential: @escaping @MainActor () async throws -> AccessCredential,
    sourceFinished: @escaping @MainActor () throws -> Void,
    acknowledged: (@MainActor () -> Void)?,
    manualUploadIsCurrent: (@MainActor @Sendable () -> Bool)? = nil,
    beforeSubmit: FileUploadStart? = nil,
    using uploader: FileUploader? = nil,
    verifyWrite: (@MainActor (AccessCredential) async throws -> Void)? = nil
  ) -> String? {
    guard let admission = try? accessController.captureAdmission(),
      admittedAccounts.contains(account.id), !Task.isCancelled
    else { return nil }
    do {
      let client = OpenCloudClient(
        account: CloudAccount(
          id: account.id, server: account.server,
          displayName: account.displayName), networkPolicy: networkPolicy)
      let checked = try client.childURL(
        name: name, parent: destination.deletingLastPathComponent(), in: space)
      guard checked.absoluteString == destination.absoluteString else {
        throw CloudError.invalidEndpoint
      }
      guard
        !history.contains(where: {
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
      history.insert(entry, at: 0)
      do { try persistTransfers() } catch {
        history.removeAll { $0.id == id }
        throw error
      }
      // The main actor cannot run this task until registration completes; no await precedes it.
      tasks[id] = ActiveTransfer(
        accountID: account.id, admission: admission,
        task: Task {
          defer {
            transferContinuation.end(id)
            tasks[id] = nil
            refreshLocalRecoveryAccounts()
          }
          await runUpload(
            source: source, entry: entry, admission: admission, client: client, staging: staging,
            contentType: contentType,
            condition: condition, credential: credential, sourceFinished: sourceFinished,
            acknowledged: acknowledged, manualUploadIsCurrent: manualUploadIsCurrent,
            beforeSubmit: beforeSubmit, uploader: uploader ?? self.uploader,
            verifyWrite: verifyWrite)
        })
      return id
    } catch {
      message =
        "The upload could not be queued. Check the destination, available storage and device lock."
      return nil
    }
  }

  private func runUpload(
    source: UploadInput, entry: TransferEntry, admission: AppLockController.Admission,
    client: OpenCloudClient, staging: UploadStaging,
    contentType: String, condition: UploadCondition,
    credential: @escaping @MainActor () async throws -> AccessCredential,
    sourceFinished: @escaping @MainActor () throws -> Void,
    acknowledged: (@MainActor () -> Void)?,
    manualUploadIsCurrent: (@MainActor @Sendable () -> Bool)?,
    beforeSubmit: FileUploadStart?,
    uploader: FileUploader,
    verifyWrite: (@MainActor (AccessCredential) async throws -> Void)?
  ) async {
    var prepared: StagedUploadFile?
    var status = TransferEntry.Status.failed
    var uploadFailure: TransferEntry.UploadFailure?
    let submitted = Mutex(false)
    var scopedAccess = false
    var sourceReleased = false
    var sourceCleanupFailed = false
    var cleanupFailed = false
    let checkUploadAdmission = source.checkUploadAdmission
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
      try requireAdmission(entry.accountID, admission: admission)
      guard manualUploadIsCurrent?() != false else { throw CancellationError() }
      let stagingProgress: @Sendable (Int64, Int64) async -> Void = { [weak self] copied, total in
        await self?.preparationProgress(
          id: entry.id, accountID: entry.accountID, admission: admission, copied: copied,
          total: total)
      }
      let file: StagedUploadFile
      switch source {
      case .file(let url, let validatePickerSource):
        try validatePickerSource()
        // Private picker copies need no grant; false does not mean access was denied.
        scopedAccess = url.startAccessingSecurityScopedResource()
        file = try await staging.importFile(
          from: url, accountID: entry.accountID, maximumBytes: .max, progress: stagingProgress)
        prepared = file
        try validatePickerSource()
      case .generated(let bytes):
        guard let data = bytes.data else { throw UploadStagingError.invalidSource }
        file = try await staging.importData(
          data, accountID: entry.accountID, maximumBytes: bytes.maximumBytes,
          checkAdmission: checkUploadAdmission, progress: stagingProgress)
      case .backup(let entry, let source, let account):
        file = try await staging.importBackupFile(entry, from: source, account: account)
      case .photoBackup(let candidate, let access, let current):
        file = try await PhotoBackupOriginalReader().stage(
          candidate, expectedAccess: access, accountID: entry.accountID, in: staging,
          maximumBytes: 8 * 1_024 * 1_024 * 1_024, current: current)
      case .incomingShare(let item, let inbox):
        file = try await staging.importIncomingShare(item, from: inbox, accountID: entry.accountID)
      }
      prepared = file
      releaseSource()
      try requireAdmission(entry.accountID, admission: admission)
      try checkUploadAdmission()
      preparationProgress(
        id: entry.id, accountID: entry.accountID, admission: admission,
        copied: file.length, total: file.length)
      let authorization = try await credential()
      try requireAdmission(entry.accountID, admission: admission)
      try checkUploadAdmission()
      guard let index = history.firstIndex(where: { $0.id == entry.id }) else {
        throw CancellationError()
      }
      history[index].status = .uploading
      progressValues[entry.id] = FileUploadProgress(sent: 0, total: file.length)
      try persistTransfers()
      let start: FileUploadStart?
      if let manualUploadIsCurrent {
        guard manualUploadIsCurrent() else { throw CancellationError() }
        start = { [self] in
          try requireAdmission(entry.accountID, admission: admission)
          guard manualUploadIsCurrent(), let task = tasks[entry.id]?.task, !task.isCancelled
          else { throw CancellationError() }
          try beforeSubmit?()
          if accessController.confirmedSettings?.enabled == false {
            try transferContinuation.begin(entry.id) { task.cancel() }
          }
        }
      } else {
        start = beforeSubmit
      }
      let progress: @Sendable (FileUploadProgress) async -> Void = { [weak self] progress in
        await self?.recordUploadProgress(
          id: entry.id, accountID: entry.accountID, admission: admission, progress: progress)
      }
      let willSubmit: @Sendable () -> Void = { submitted.withLock { $0 = true } }
      if let workflowScan = source.workflowScan {
        guard let start, let beforeSubmit else { throw CancellationError() }
        try await workflowScan.transfer(
          source: file.url, length: file.length, contentType: contentType,
          credential: authorization,
          client: client, uploader: uploader, checkAdmission: checkUploadAdmission,
          requireCurrent: { [self] in
            try checkUploadAdmission()
            try await requireAdmission(entry.accountID, admission: admission)
            try await beforeSubmit()
          }, willSubmit: willSubmit, start: start, progress: progress)
      } else {
        let request = try client.uploadRequest(
          to: entry.item.url, in: entry.space, length: file.length,
          contentType: contentType, condition: condition, credential: authorization)
        _ = try await uploader.upload(
          request: request, source: file.url, checkAdmission: checkUploadAdmission,
          willSubmit: willSubmit, start: start, progress: progress)
      }
      try await verifyWrite?(authorization)
      // A known server acknowledgement takes precedence over later local cancellation or cleanup.
      status = .completed
      try requireAdmission(entry.accountID, admission: admission)
    } catch {
      let mayHaveSubmitted = submitted.withLock { $0 }
      let interrupted = error as? UploadStagingCleanupReceipt
      if let interrupted {
        failedUploadCopies[entry.accountID, default: [:]][entry.id] = .interrupted(interrupted)
        cleanupFailed = true
      }
      if !mayHaveSubmitted, error as? FileUploadError == .destinationOccupied,
        !Task.isCancelled
      {
        status = source.isBackup ? .alreadyPresent : .failed
        if !source.isBackup {
          uploadFailure = .occupiedDestination
          message = String(localized: "A file with this name already exists in the destination.")
        }
      } else if status != .completed {
        let cancelled =
          Task.isCancelled || error is CancellationError
          || interrupted?.wasCancelled == true
        status = cancelled ? .cancelled : .failed
        if mayHaveSubmitted {
          message =
            "The upload stopped. The server may have saved the file. Check the destination before trying again."
        } else if status == .failed {
          message =
            "The upload could not be prepared. Check available storage, your sign-in and the destination."
        }
      }
    }
    releaseSource()
    if let prepared {
      do { try staging.discard(prepared) } catch {
        cleanupFailed = true
        // Preserve the admitted account ID's spelling; staging uses a canonical UUID.
        failedUploadCopies[entry.accountID, default: [:]][entry.id] = .staged(prepared)
      }
    }
    if sourceCleanupFailed { pendingSourceCleanupAccounts.insert(entry.accountID) }
    let historySaved = finish(
      id: entry.id, status: status, uploadFailure: uploadFailure, reportFailure: false)
    if status == .completed && historySaved && accessController.accepts(admission)
      && admittedAccounts.contains(entry.accountID) && !Task.isCancelled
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
    source.generatedReceipt?.settle(
      status: status, occupied: uploadFailure == .occupiedDestination,
      mayHaveWritten: submitted.withLock { $0 })
  }

  /// Retries only finished transfers' known failed leaves. Source owners must retry
  /// their own failed-copy receipts; active sources and other staged uploads stay intact.
  @discardableResult
  func retryLocalCleanup(
    accountID: String, sourceCleanup: @MainActor () throws -> Void = {}
  ) -> Bool {
    guard isAccountAdmitted(accountID), recoveryAccounts.contains(accountID) else { return false }
    return retryOwnedCleanup(accountID: accountID, sourceCleanup: sourceCleanup)
  }

  @discardableResult
  func retryLocalCleanupForAppLock(
    accountID: String, preparation: AppLockController.Preparation,
    sourceCleanup: @MainActor () throws -> Void
  ) throws -> Bool {
    try accessController.requirePreparation(preparation)
    guard !tasks.values.contains(where: { $0.accountID == accountID }) else {
      throw LocalStorageError.unavailable
    }
    return retryOwnedCleanup(accountID: accountID, sourceCleanup: sourceCleanup)
  }

  private func retryOwnedCleanup(
    accountID: String, sourceCleanup: @MainActor () throws -> Void
  ) -> Bool {
    var failed = false
    if pendingDownloadCleanupAccounts.contains(accountID) {
      if tasks.values.contains(where: { $0.accountID == accountID }) {
        failed = true
      } else {
        do {
          let catalog = try catalog()
          try catalog.discardInterruptedDownloads(accountID: accountID)
          let inventory = try catalog.readInventory(accountID: accountID)
          if activeAccountID == accountID {
            visibleOffline = inventory.files
            visibleFolderPins = inventory.folderPins
          }
          pendingDownloadCleanupAccounts.remove(accountID)
        } catch { failed = true }
      }
    }
    if let copies = failedUploadCopies[accountID], !copies.isEmpty {
      do {
        let staging = try UploadStaging(
          root: root().appendingPathComponent("Uploads", isDirectory: true))
        for (transferID, copy) in copies where tasks[transferID] == nil {
          do {
            switch copy {
            case .staged(let file): try staging.discard(file)
            case .interrupted(let receipt): try staging.retryCleanup(receipt)
            }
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
    // Initial local recovery can run before history has been read. Do not replace
    // an unread on-disk ledger merely because a picker receipt needed cleanup.
    if restored || !history.isEmpty || !pendingHistoryAccounts.isEmpty {
      do { try persistTransfers() } catch {
        pendingHistoryAccounts.insert(accountID)
        failed = true
      }
    }
    refreshLocalRecoveryAccounts()
    if failed || recoveryAccounts.contains(accountID) {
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
    recoveryAccounts = Set(finishedCopies.keys)
      .union(pendingSourceCleanupAccounts).union(pendingHistoryAccounts)
      .union(pendingDownloadCleanupAccounts)
    publishProjections()
  }

  private func requireAdmission(
    _ accountID: String, admission: AppLockController.Admission
  ) throws {
    try Task.checkCancellation()
    try accessController.require(admission)
    guard admittedAccounts.contains(accountID) else { throw CancellationError() }
  }

  private func preparationProgress(
    id: String, accountID: String, admission: AppLockController.Admission,
    copied: Int64, total: Int64
  ) {
    guard accessController.accepts(admission), admittedAccounts.contains(accountID),
      tasks[id]?.task.isCancelled == false,
      let index = history.firstIndex(where: { $0.id == id }),
      history[index].status == .preparing
    else { return }
    history[index].received = copied
    history[index].totalBytes = total
  }

  private func recordUploadProgress(
    id: String, accountID: String, admission: AppLockController.Admission,
    progress: FileUploadProgress
  ) {
    guard accessController.accepts(admission), admittedAccounts.contains(accountID),
      tasks[id]?.task.isCancelled == false,
      let entry = history.first(where: { $0.id == id && $0.accountID == accountID }),
      entry.status == .uploading, progress.total == entry.totalBytes,
      progress.sent >= 0, progress.sent <= progress.total,
      let previous = progressValues[id], progress.sent > previous.sent
    else { return }
    progressValues[id] = progress
  }

  /// Registers a transient account lifetime without creating transfer history or
  /// an Offline entry. Cancellation/removal awaits the same task through cleanup.
  /// Accepted tasks finish local bookkeeping even if admission closes before entry.
  @discardableResult
  func enqueueAccountTask(
    accountID: String, onFinished: (@MainActor () -> Void)? = nil,
    operation: @escaping @MainActor () async -> Void
  ) -> String? {
    guard let admission = try? accessController.captureAdmission(),
      admittedAccounts.contains(accountID), !Task.isCancelled
    else { return nil }
    let id = UUID().uuidString
    tasks[id] = ActiveTransfer(
      accountID: accountID, admission: admission,
      task: Task { @MainActor in
        defer {
          onFinished?()
          self.tasks[id] = nil
          self.refreshLocalRecoveryAccounts()
        }
        do { try self.requireAdmission(accountID, admission: admission) } catch { return }
        await operation()
      })
    return id
  }

  func isAccountAdmitted(_ accountID: String) -> Bool {
    accessController.contentIsReady && !Task.isCancelled && admittedAccounts.contains(accountID)
  }

  func waitForAccountTask(_ id: String) async {
    if let task = tasks[id]?.task { await task.value }
  }

  func cancel(_ id: String) { tasks[id]?.task.cancel() }

  func cancelActiveTransfers(
    accountID: String, admission: AppLockController.Admission, reviewed: Set<String>
  ) {
    guard accountID == activeAccountID, isAccountAdmitted(accountID),
      accessController.accepts(admission)
    else { return }
    for entry in history
    where entry.accountID == accountID && reviewed.contains(entry.id) && entry.status.isActive {
      guard tasks[entry.id]?.accountID == accountID else { continue }
      cancel(entry.id)
    }
  }

  struct UploadConflictCancellation {
    fileprivate let accountID: String
    fileprivate let admission: AppLockController.Admission
    fileprivate let records: Set<String>
    var count: Int { records.count }
  }

  func hasCancellableUploadConflicts(accountID: String) -> Bool {
    canCancelUploadConflicts(accountID: accountID)
      && history.contains { isSettledUploadConflict($0, accountID: accountID) }
  }

  func captureUploadConflictCancellation(
    accountID: String, admission: AppLockController.Admission
  ) -> UploadConflictCancellation? {
    guard accessController.accepts(admission), canCancelUploadConflicts(accountID: accountID)
    else { return nil }
    let records = Set(
      history.filter { isSettledUploadConflict($0, accountID: accountID) }.map(\.id))
    guard !records.isEmpty else { return nil }
    return UploadConflictCancellation(accountID: accountID, admission: admission, records: records)
  }

  func cancelUploadConflicts(_ request: UploadConflictCancellation) {
    guard accessController.accepts(request.admission),
      canCancelUploadConflicts(accountID: request.accountID)
    else { return }
    var replacement = history
    var changed = false
    for index in replacement.indices where request.records.contains(replacement[index].id) {
      guard isSettledUploadConflict(replacement[index], accountID: request.accountID)
      else { continue }
      replacement[index].status = .cancelled
      changed = true
    }
    guard changed else { return }
    do { try persistTransfers(replacing: replacement) } catch {
      message = String(
        localized: "Upload conflicts could not be cancelled. Unlock your device and try again.")
    }
  }

  private func canCancelUploadConflicts(accountID: String) -> Bool {
    accountID == activeAccountID && isAccountAdmitted(accountID)
      && !recoveryAccounts.contains(accountID)
  }

  private func isSettledUploadConflict(_ entry: TransferEntry, accountID: String) -> Bool {
    entry.accountID == accountID && entry.status == .failed
      && entry.isConfirmedUploadConflict && tasks[entry.id] == nil
  }

  struct HistoryClear {
    fileprivate let accountID: String
    fileprivate let admission: AppLockController.Admission
    fileprivate let records: Set<String>
    var count: Int { records.count }
  }

  func captureHistoryClear(
    accountID: String, admission: AppLockController.Admission
  ) -> HistoryClear? {
    guard accountID == activeAccountID, isAccountAdmitted(accountID),
      accessController.accepts(admission), !recoveryAccounts.contains(accountID)
    else { return nil }
    let finished = history.filter { $0.accountID == accountID && $0.canClearHistory }
    guard !finished.isEmpty else { return nil }
    return HistoryClear(
      accountID: accountID, admission: admission, records: Set(finished.map(\.id)))
  }

  func clearHistory(
    _ request: HistoryClear, contextIsCurrent: @MainActor () -> Bool
  ) async {
    func canClear() -> Bool {
      !Task.isCancelled && request.accountID == activeAccountID
        && isAccountAdmitted(request.accountID)
        && accessController.accepts(request.admission)
        && !recoveryAccounts.contains(request.accountID) && contextIsCurrent()
    }
    guard canClear() else { return }

    let remaining = history.filter { entry in
      // A stopped upload may have reached the server. Preserve its destination and status.
      entry.accountID != request.accountID || !request.records.contains(entry.id)
        || !entry.canClearHistory
    }
    guard remaining.count != history.count else { return }
    do { try persistTransfers(replacing: remaining) } catch {
      message = String(
        localized: "Transfer history could not be cleared. Unlock your device and try again.")
    }
  }

  /// A transfer can outlive its history row while its transport is settling.
  /// Release only the revoked accounts' shared background time before waiting.
  @discardableResult
  private func revokeTransfers(for revoked: (String) -> Bool) -> [Task<Void, Never>] {
    var cancelled: [Task<Void, Never>] = []
    for (id, work) in tasks where revoked(work.accountID) {
      transferContinuation.end(id)
      progressValues[id] = nil
      work.task.cancel()
      cancelled.append(work.task)
    }
    return cancelled
  }

  func cancelAll(accountID: String) async {
    admittedAccounts.remove(accountID)
    let work = revokeTransfers { $0 == accountID }
    for task in work { await task.value }
    if activeAccountID == accountID { selectAccount(nil) }
  }

  func forgetRemovedAccount(_ accountID: String) {
    for entry in history where entry.accountID == accountID { progressValues[entry.id] = nil }
    history.removeAll { $0.accountID == accountID }
    failedUploadCopies[accountID] = nil
    pendingSourceCleanupAccounts.remove(accountID)
    pendingHistoryAccounts.remove(accountID)
    pendingDownloadCleanupAccounts.remove(accountID)
    refreshLocalRecoveryAccounts()
  }

  func pinOfflineFolder(_ pin: OfflineFolderPin, admission: AppLockController.Admission) throws {
    try requireAdmission(pin.accountID, admission: admission)
    guard activeAccountID == pin.accountID else { throw CancellationError() }
    try catalog().pinFolder(pin)
    selectAccount(pin.accountID)
  }

  func unpinOfflineFolder(_ pin: OfflineFolderPin, admission: AppLockController.Admission) throws {
    try requireAdmission(pin.accountID, admission: admission)
    guard activeAccountID == pin.accountID else { throw CancellationError() }
    try catalog().removeFolderPin(pin)
    selectAccount(pin.accountID)
  }

  func removeOffline(_ record: OfflineRecord) {
    guard record.accountID == activeAccountID, isAccountAdmitted(record.accountID) else {
      return
    }
    do {
      try catalog().remove(record)
      selectAccount(record.accountID)
    } catch { message = "The saved file could not be removed. Unlock your device and try again." }
  }

  /// Confirmation owns exact catalog records, never a filename or a fresh replacement.
  /// Synchronous removal cannot interleave with account/admission changes.
  func removeOffline(
    _ records: Set<OfflineRecord>, accountID: String, admission: AppLockController.Admission
  ) -> OfflineDownloadRemovalResult {
    guard activeAccountID == accountID, isAccountAdmitted(accountID),
      accessController.accepts(admission), records.allSatisfy({ $0.accountID == accountID })
    else { return OfflineDownloadRemovalResult(removed: 0, notRemoved: records.count) }
    var removed = 0
    do {
      let catalog = try catalog()
      let current = Set(try catalog.read(accountID: accountID))
      for record in records where current.contains(record) {
        do {
          try catalog.remove(record)
          removed += 1
        } catch {
          // The catalog retains its pending-deletion receipt if physical cleanup fails.
        }
      }
    } catch {
      // A corrupt or unavailable catalog authorizes no removal.
    }
    selectAccount(accountID)
    let remaining = records.count - removed
    return OfflineDownloadRemovalResult(removed: removed, notRemoved: remaining)
  }

  func previewURL(_ record: OfflineRecord) throws -> URL {
    guard record.accountID == activeAccountID, isAccountAdmitted(record.accountID) else {
      throw LocalStorageError.unavailable
    }
    return try catalog().fileURL(for: record)
  }

  /// Resolves the private catalog location without creating it or invoking recovery.
  func offlineInspectionRoot(accountID: String, admission: AppLockController.Admission) throws
    -> URL
  {
    try requireAdmission(accountID, admission: admission)
    guard activeAccountID?.utf8.elementsEqual(accountID.utf8) == true else {
      throw CancellationError()
    }
    let library =
      try storageRoot
      ?? AccountStorage().directory(createIfMissing: false)
      .appendingPathComponent("Library", isDirectory: true)
    return library.appendingPathComponent("Offline", isDirectory: true)
  }

  private func updateProgress(
    id: String, admission: AppLockController.Admission, received: Int64
  ) {
    guard accessController.accepts(admission), tasks[id]?.task.isCancelled == false,
      let index = history.firstIndex(where: { $0.id == id }),
      history[index].status == .downloading
    else { return }
    history[index].received = received
  }

  @discardableResult
  private func finish(
    id: String, status: TransferEntry.Status, uploadFailure: TransferEntry.UploadFailure? = nil,
    reportFailure: Bool = true
  ) -> Bool {
    progressValues[id] = nil
    guard let index = history.firstIndex(where: { $0.id == id }) else { return true }
    history[index].status = status
    history[index].uploadFailure = uploadFailure
    do {
      try persistTransfers()
      return true
    } catch {
      pendingHistoryAccounts.insert(history[index].accountID)
      refreshLocalRecoveryAccounts()
      if reportFailure {
        message =
          "Transfer history could not be saved. Check available storage and unlock your device."
      }
      return false
    }
  }

  private func persistTransfers(replacing replacement: [TransferEntry]? = nil) throws {
    try JSONEncoder().encode(replacement ?? history).write(
      to: root().appendingPathComponent("transfers.json"),
      options: [.atomic, .completeFileProtection])
    if let replacement { history = replacement }
    pendingHistoryAccounts.removeAll()
    refreshLocalRecoveryAccounts()
  }
}
