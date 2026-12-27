import Foundation
import RaiunCore
import Synchronization

/// The operation owns this receipt until the exact transfer and its cleanup settle.
@MainActor
final class GeneratedUploadReceipt {
  private(set) var result: ScanBatchUpload.Outcome = .notSent
  private(set) var failedBeforeSubmission = false

  func settle(status: TransferEntry.Status, occupied: Bool, mayHaveWritten: Bool) {
    failedBeforeSubmission = status == .failed && !occupied && !mayHaveWritten
    if status == .completed {
      result = .uploaded
    } else if occupied {
      result = .occupied
    } else {
      result = mayHaveWritten ? .unknown : .notSent
    }
  }
}

final class ScanBatchAdmission: Sendable {
  private let revoked = Mutex(false)

  func revoke() { revoked.withLock { $0 = true } }

  func require() throws {
    try Task.checkCancellation()
    guard !revoked.withLock({ $0 }) else { throw CancellationError() }
  }
}

struct ScanBatchTarget {
  let name: String
  let url: URL

  static func review(
    baseName: String, count: Int, childURL: (String) throws -> URL
  ) throws -> [Self] {
    let base = baseName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !base.isEmpty, base != ".", base != "..",
      (1...ScanEncoder.maximumPageCount).contains(count)
    else { throw CloudError.invalidName }
    var paths: Set<Data> = []
    return try (1...count).map { number in
      let ordinal = number < 10 ? "0" + String(number) : String(number)
      let name = base + " " + ordinal + ".jpg"
      guard name.utf8.count <= 255 else { throw CloudError.invalidName }
      let url = try childURL(name)
      guard paths.insert(Data(url.absoluteString.utf8)).inserted else {
        throw CloudError.invalidName
      }
      return Self(name: name, url: url)
    }
  }
}

struct ScanBatchReview {
  let baseName: String
  let targets: [ScanBatchTarget]
  fileprivate let destinationID: UUID
  fileprivate let admission: AppLockController.Admission
}

/// A foreground retry keeps the reviewed names and the original destination admission.
struct ScanBatchRetry {
  let review: ScanBatchReview
  let pages: [Data]

  fileprivate init?(review: ScanBatchReview, remaining: [Data]) {
    guard !remaining.isEmpty, remaining.count <= review.targets.count else { return nil }
    self.review = ScanBatchReview(
      baseName: review.baseName, targets: Array(review.targets.suffix(remaining.count)),
      destinationID: review.destinationID, admission: review.admission)
    pages = remaining
  }
}

@MainActor
final class ScanBatchUpload {
  enum Outcome: Equatable {
    case uploaded, occupied, notSent, unknown
  }

  let lease = ScanBatchAdmission()
  let ownerScene: AppLockSceneState.ID?
  private let library: FileLibrary
  private var pages: [Data]
  private(set) var retryPages: [Data] = []
  private var activeID: String?

  init(pages: [Data], library: FileLibrary, ownerScene: AppLockSceneState.ID? = nil) {
    self.pages = pages
    self.library = library
    self.ownerScene = ownerScene
  }

  func stop() {
    lease.revoke()
    retryPages.removeAll()
    pages.removeAll()
    if let activeID { library.cancel(activeID) }
  }

  func run(
    targets: [ScanBatchTarget],
    enqueue: (Data, ScanBatchTarget, GeneratedUploadReceipt) -> String?,
    didSettle: ([Outcome]) -> Void
  ) async {
    defer { pages.removeAll() }
    guard pages.count == targets.count else { return }
    var outcomes: [Outcome] = []
    for target in targets {
      guard (try? lease.require()) != nil, !pages.isEmpty else { break }
      let page = pages.removeFirst()
      let receipt = GeneratedUploadReceipt()
      guard let id = enqueue(page, target, receipt) else { break }
      activeID = id
      let library = library
      await withTaskCancellationHandler {
        await library.waitForAccountTask(id)
      } onCancel: { [lease] in
        lease.revoke()
        Task { @MainActor in library.cancel(id) }
      }
      activeID = nil
      let outcome = receipt.result
      outcomes.append(outcome)
      didSettle(outcomes)
      if receipt.failedBeforeSubmission, (try? lease.require()) != nil {
        retryPages = [page] + pages
      }
      guard outcome == .uploaded else { break }
    }
  }
}

extension AppStore {
  func reviewScanBatch(
    baseName: String, count: Int, destination: OrdinaryFolderDestination,
    choice: ChosenScanDestination? = nil
  ) throws -> ScanBatchReview {
    guard scanDestinationIsCurrent(destination, choice: choice) else { throw CancellationError() }
    let admission = try appLock.captureAdmission()
    let client = makeClient(destination.session.account)
    let targets = try ScanBatchTarget.review(baseName: baseName, count: count) { name in
      if let workflow = try workflowScanUpload(choice, destination: destination, name: name) {
        return workflow.logicalURL
      }
      return try client.childURL(name: name, parent: destination.folder, in: destination.space)
    }
    return ScanBatchReview(
      baseName: baseName.trimmingCharacters(in: .whitespacesAndNewlines), targets: targets,
      destinationID: destination.id, admission: admission)
  }

  func beginScanBatch(
    _ review: ScanBatchReview, pages: [Data], destination: OrdinaryFolderDestination,
    ownerScene: AppLockSceneState.ID, choice: ChosenScanDestination? = nil
  ) throws -> ScanBatchUpload {
    guard activeScanBatch == nil, review.destinationID == destination.id,
      pages.count == review.targets.count,
      appLock.accepts(review.admission), scanDestinationIsCurrent(destination, choice: choice),
      choice == nil || choice?.scope.scene == ownerScene
    else { throw CancellationError() }
    let operation = ScanBatchUpload(pages: pages, library: library, ownerScene: ownerScene)
    activeScanBatch = operation
    return operation
  }

  func uploadScanBatch(
    _ review: ScanBatchReview, destination: OrdinaryFolderDestination,
    operation: ScanBatchUpload, choice: ChosenScanDestination? = nil,
    didSettle: ([ScanBatchUpload.Outcome]) -> Void
  ) async -> ScanBatchRetry? {
    guard activeScanBatch === operation else { return nil }
    defer { activeScanBatch = nil }
    let account = destination.session.account
    let client = makeClient(account)
    let lease = operation.lease
    let admission = review.admission
    await operation.run(
      targets: review.targets,
      enqueue: { page, target, receipt in
        guard appLock.accepts(admission), scanDestinationIsCurrent(destination, choice: choice),
          choice == nil || choice?.scope.scene == operation.ownerScene,
          !library.pendingLocalRecoveryAccounts.contains(account.id)
        else { return nil }
        let workflow: WorkflowScanUpload?
        do {
          workflow = try workflowScanUpload(choice, destination: destination, name: target.name)
        } catch { return nil }
        return library.upload(
          generated: page, maximumBytes: Int64(ScanEncoder.maximumJPEGPageBytes),
          contentType: ScanFormat.jpeg.mimeType, name: target.name,
          destination: target.url, space: destination.space, account: account,
          checkAdmission: { try lease.require() }, receipt: receipt,
          beforeSubmit: scanDestinationBeforeSubmit(destination, choice: choice),
          workflowScan: workflow,
          credential: { [weak self] in
            guard let self else { throw CancellationError() }
            if let choice {
              try lease.require()
              let credential = try await self.scanDestinationCredential(for: choice, client: client)
              try lease.require()
              return credential
            }
            return try await self.scanBatchCredential(
              destination: destination, client: client, admission: admission, lease: lease)
          })
      }, didSettle: didSettle)
    guard let owner = operation.ownerScene, activeScanBatch === operation,
      appLock.accepts(admission), scanDestinationIsCurrent(destination, choice: choice),
      choice == nil || choice?.scope.scene == owner,
      !library.pendingLocalRecoveryAccounts.contains(account.id),
      (try? lease.require()) != nil
    else { return nil }
    return ScanBatchRetry(review: review, remaining: operation.retryPages)
  }

  private func scanBatchCredential(
    destination: OrdinaryFolderDestination, client: OpenCloudClient,
    admission: AppLockController.Admission, lease: ScanBatchAdmission
  ) async throws -> AccessCredential {
    func requireCurrent() throws {
      try lease.require()
      try appLock.require(admission)
      guard folderDestinationIsCurrent(destination) else { throw CancellationError() }
    }

    try requireCurrent()
    let authorization = try await credential(destination.session.account)
    try requireCurrent()
    let (folder, id, space) = (destination.folder, destination.folderItemID, destination.space)
    try await network {
      try lease.require()
      try await client.checkOrdinaryUploadFolder(
        folder, expectedID: id, in: space, credential: authorization)
    }
    try requireCurrent()
    return authorization
  }
}
