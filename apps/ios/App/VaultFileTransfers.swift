#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore

  struct VaultPreparedImport: Sendable {
    let slot: EncryptedCameraUploadID
    let receipt: EncryptedCameraUploadReceipt
    let file: URL
    var key: EncryptedCameraUploadID { .submittedImport(receipt.nonce) }
  }

  enum VaultFileActivity: Sendable {
    case receiving(Int64, Int64)
    case saving, copying, creatingFolder, renaming, moving
  }

  struct VaultTransferReview: Sendable {
    enum Mode: Sendable {
      case folder
      case cameraRecovery(UUID?)
      case scanRecovery(UUID)

      var isRecovery: Bool {
        if case .folder = self { return false }
        return true
      }

      func visibleRows(_ rows: [Row]) -> [Row] {
        switch self {
        case .folder, .cameraRecovery(nil): rows
        case .cameraRecovery(let preferred?):
          rows.filter { $0.id == preferred } + rows.filter { $0.id != preferred }
        case .scanRecovery(let id):
          rows.filter { $0.id == id }
        }
      }

      func permits(_ action: Action) -> Bool {
        switch action {
        case .reload: true
        case .verify(let id):
          if case .scanRecovery(let expected) = self { id == expected } else { true }
        case .prepare, .prepareCloud, .send, .discard: !isRecovery
        }
      }
    }

    enum Action: Sendable {
      case reload
      case prepare(URL)
      case prepareCloud(VaultCloudImport)
      case send(UUID)
      case discard(UUID)
      case verify(UUID)
    }
    enum Notice: Sendable { case verified, discarded, failed, uncertain, invalidFile, unavailable }
    struct Row: Identifiable, Sendable {
      let label: String
      let item: VaultCameraRecovery
      let plaintextBytes: Int64
      var id: UUID { item.id }
    }

    var mode: Mode = .folder
    let id = UUID()
    enum Activity: Sendable { case checking, preparing, sending, discarding, verifying }
    var activity: Activity?
    var busy: Bool { activity != nil }
    mutating func begin(_ action: Action) {
      activity =
        switch action {
        case .reload: .checking
        case .prepare, .prepareCloud: .preparing
        case .send: .sending
        case .discard: .discarding
        case .verify: .verifying
        }
    }
    var notice: Notice?
    var ready: Row?
    var pending: [Row] = []
    var incomplete = false
  }

  /// An unlocked review never persists a provider URL or a plaintext name.
  /// A confirmed upload consumes one reservation. Only readback is allowed after that.
  @MainActor
  struct VaultFileTransfers {
    // A second scene must not mistake a live reservation for an interrupted
    // request and remove its ciphertext while URLSession is still using it.
    private struct OpenSlot: Hashable {
      let accountID: String
      let package: String
    }
    private static var openSlots: Set<OpenSlot> = []

    let account: CloudAccount
    let storage: OfflineVaultFileStore
    let directory: EncryptedDirectory
    let proof: Data
    let owner: VaultCodecOwner
    let scope: VaultCodecScope
    let current: @MainActor @Sendable () throws -> Void
    let access: @MainActor @Sendable () async throws -> AccessCredential
    let freshDirectory: @MainActor @Sendable () async throws -> EncryptedDirectory

    private var slot: EncryptedCameraUploadID {
      get throws { try .preparedImport(in: directory, proof: proof) }
    }

    func run(_ action: VaultTransferReview.Action, review: VaultTransferReview) async throws
      -> VaultTransferReview
    {
      try current()
      let key = try OpenSlot(accountID: storage.accountID, package: slot.pendingKey)
      guard Self.openSlots.insert(key).inserted else { throw LocalStorageError.unavailable }
      defer { Self.openSlots.remove(key) }
      guard review.mode.permits(action) else { throw CancellationError() }
      var next = VaultTransferReview(mode: review.mode)
      do {
        switch action {
        case .reload: break
        case .prepare(let url):
          guard review.ready == nil else { throw CancellationError() }
          let source = try VaultImportSource(url: url)
          try await prepare(label: source.label) { file in
            try await source.encrypt(
              to: file, owner: owner, scope: scope, requireCurrent: { try await current() })
          }
        case .prepareCloud(let request):
          guard review.ready == nil else { throw CancellationError() }
          try await prepare(label: request.source.name) { file in
            try await encrypt(request, to: file)
          }
        case .send(let id), .discard(let id):
          guard let ready = review.ready, ready.id == id,
            let stage = try storage.preparedImport(slot), stage.receipt == ready.item.receipt,
            try !storage.hasCameraUpload(stage.key)
          else { throw EncryptedCameraCreateError.reviewRequired }
          if case .discard = action {
            try storage.removePreparedImport(stage)
            next.notice = .discarded
          } else {
            do {
              try await send(stage)
              next.notice = .verified
            } catch {
              try current()
              next.notice =
                (try? storage.hasCameraUpload(stage.key)) == false ? .failed : .uncertain
            }
          }
        case .verify(let id):
          guard let row = review.pending.first(where: { $0.id == id }) else {
            throw EncryptedCameraCreateError.reviewRequired
          }
          let credential = try await access()
          let live = try await freshDirectory()
          try current()
          try await row.item.verify(
            storage: storage, directory: live, account: account,
            credential: credential, requireSession: { try await current() })
          next.notice = .verified
        }
      } catch {
        try current()
        switch action {
        case .verify: next.notice = .uncertain
        case .prepare: next.notice = .invalidFile
        case .prepareCloud: next.notice = .failed
        default: next.notice = .failed
        }
      }
      try current()
      if !review.mode.isRecovery, let stage = try storage.preparedImport(slot) {
        if let reservation = try storage.cameraUpload(stage.key) {
          // A kill between reservation and dispatch cannot turn into a second PUT.
          guard reservation.nonce == stage.receipt.nonce else {
            throw LocalStorageError.unavailable
          }
          if !reservation.verified {
            guard reservation == stage.receipt else { throw LocalStorageError.unavailable }
            try storage.ensureUploadIndexed(reservation, id: stage.key)
          }
          try storage.removePreparedImport(stage)
        } else {
          guard let pending = stage.receipt.pendingOriginal(in: directory) else {
            throw LocalStorageError.unavailable
          }
          let item = VaultCameraRecovery(
            key: stage.key, receipt: stage.receipt,
            encodedName: pending.encodedName, size: pending.size)
          next.ready = try await row(item)
        }
      }
      try current()
      do {
        let pending = try await storage.pendingCameraUploads(in: directory, current: current)
        next.incomplete = pending.incomplete
        for item in pending.items {
          try current()
          do { next.pending.append(try await row(item)) } catch {
            try current()
            try Task.checkCancellation()
            next.incomplete = true
          }
        }
      } catch {
        try current()
        try Task.checkCancellation()
        next.incomplete = true
      }
      try current()
      return next
    }

    private func row(_ item: VaultCameraRecovery) async throws -> VaultTransferReview.Row {
      let label = try await owner.decodeName(item.encodedName, scope: scope)
      try current()
      let plaintextBytes = try RcloneCryptFileFraming.plaintextSize(forCiphertextSize: item.size)
      return .init(label: label, item: item, plaintextBytes: plaintextBytes)
    }

    private func encrypt(_ request: VaultCloudImport, to file: URL) async throws -> Int64 {
      let folder = request.folder.target
      let source = request.source
      guard folder.session.account.id.utf8.elementsEqual(account.id.utf8),
        folder.session.account.server.absoluteString.utf8.elementsEqual(
          account.server.absoluteString.utf8),
        VaultCloudCopy.supports(source.length)
      else { throw CancellationError() }
      let credential = try await access()
      try current()
      let client = OpenCloudClient(account: account)
      return try await VaultPhotoOriginalReader.withSpool(maximumBytes: source.length) { sink in
        var data = try await client.folderSyncDownload(
          name: source.name, expected: source.version, space: folder.space, folder: folder.folder,
          folderID: folder.folderItemID, credential: credential,
          requireCurrent: { try await current() })
        defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
        try current()
        try sink(data)
      } consume: { reader, size in
        try current()
        guard size == source.length else { throw VaultImportSourceError.invalidStage }
        let length = try await owner.encryptFile(
          reader.fileDescriptor, expectedLength: size, to: file, scope: scope)
        try current()
        guard length == (try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: size))
        else { throw VaultImportSourceError.invalidStage }
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
        return size
      }
    }

    private func prepare(label: String, encrypt: @MainActor (URL) async throws -> Int64)
      async throws
    {
      guard try storage.preparedImport(slot) == nil else { throw LocalStorageError.unavailable }
      let proposal = try EncryptedVaultImport(
        label: label, directory: directory, account: account)
      let manager = FileManager.default
      let package = manager.temporaryDirectory.appendingPathComponent(
        "vault-preparation-" + UUID().uuidString, isDirectory: true)
      try manager.createDirectory(
        at: package, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      defer { try? manager.removeItem(at: package) }
      let file = package.appendingPathComponent("content")
      let size = try await encrypt(file)
      try current()
      let receipt = try await proposal.prepare(
        ciphertext: file, plaintextBytes: size,
        encode: { try await owner.encodeName($0, scope: scope) })
      try current()
      try storage.keepPreparedImport(receipt, package: package, slot: slot)
    }

    private func send(_ stage: VaultPreparedImport) async throws {
      let credential = try await access()
      let live = try await freshDirectory()
      try current()
      guard live.sameVaultLocation(as: directory) else {
        throw EncryptedCameraCreateError.reviewRequired
      }
      try await EncryptedVaultImport.submit(
        stage.receipt, in: live, account: account,
        credential: credential, ciphertext: stage.file, requireSession: { try await current() },
        reserve: {
          let latest = try await freshDirectory()
          guard latest.sameVaultLocation(as: live) else {
            throw EncryptedCameraCreateError.reviewRequired
          }
          try await MainActor.run {
            try current()
            guard try storage.preparedImport(slot)?.receipt == stage.receipt else {
              throw EncryptedCameraCreateError.reviewRequired
            }
            try storage.reserveCameraUpload(stage.receipt, id: stage.key)
            try storage.ensureUploadIndexed(stage.receipt, id: stage.key)
          }
        })
      try current()
      try storage.confirmIndexedCameraUpload(stage.receipt, id: stage.key)
    }
  }
#endif
