#if RAIUN_VAULT_LINKED
  import Combine
  import CryptoKit
  import Foundation
  import LocalAuthentication
  import RaiunCore
  import Security
  import UIKit

  // DEV-LIMIT(IOS-020): Native browsing requires an explicitly linked VaultBridge.
  @MainActor
  final class EncryptedSpaceBrowser: ObservableObject {
    struct Presentation: Identifiable, Sendable {
      let id: UUID
      let isFolderInventory: Bool
      var offlineOnly = false
    }

    struct FolderParent: Sendable {
      let space: CloudSpace
      let url: URL
      let id: String
    }

    struct Row: Identifiable {
      // Local presentation identity. It exposes neither a DAV URL nor an encoded name.
      let id: UUID
      let name: String
      let isFolder: Bool
      var estimatedBytes: Int64? = nil
      var canPreview = false
      var canSnapshot = false
      var canCopy = false
      var canRelocate = false
      var canExport = false
      var offlineAvailable: Bool? = nil
      var draftAvailable = false
      var canEditLargeText = false
      var onlineTextDraftAvailable = false
      var individualDownload = false
      var inSnapshot = false
      var hasSavedCopy: Bool { offlineAvailable == true || inSnapshot }
    }

    struct DirectoryPage {
      let rows: [Row]
      let index: Int
      let total: Int

      var hasPrevious: Bool { index > 0 }
      var hasNext: Bool { (index + 1) * EncryptedSpaceBrowser.directoryPageSize < total }
      var firstItem: Int { total == 0 ? 0 : index * EncryptedSpaceBrowser.directoryPageSize + 1 }
      var lastItem: Int { min((index + 1) * EncryptedSpaceBrowser.directoryPageSize, total) }
    }

    nonisolated static let directoryPageSize = 128

    static func directoryPage(_ rows: [Row], index: Int) -> DirectoryPage {
      let lastIndex = max(0, (rows.count - 1) / directoryPageSize)
      let safeIndex = min(max(index, 0), lastIndex)
      let start = safeIndex * directoryPageSize
      return DirectoryPage(
        rows: Array(rows.dropFirst(start).prefix(directoryPageSize)), index: safeIndex,
        total: rows.count)
    }

    struct DirectoryOrder {
      let isFolder: Bool
      let name: String
      let encodedName: String
      let identity: Data

      func precedes(_ other: Self) -> Bool {
        if isFolder != other.isFolder { return isFolder }
        let folded = name.compare(
          other.name, options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        if folded != .orderedSame { return folded == .orderedAscending }
        if !name.utf8.elementsEqual(other.name.utf8) {
          return name.utf8.lexicographicallyPrecedes(other.name.utf8)
        }
        if !encodedName.utf8.elementsEqual(other.encodedName.utf8) {
          return encodedName.utf8.lexicographicallyPrecedes(other.encodedName.utf8)
        }
        return identity.lexicographicallyPrecedes(other.identity)
      }
    }

    static func estimatedBytes(ciphertextBytes: Int64?, isFolder: Bool) -> Int64? {
      guard !isFolder, let ciphertextBytes else { return nil }
      return try? RcloneCryptFileFraming.plaintextSize(forCiphertextSize: ciphertextBytes)
    }

    enum TextPreview {
      case plain(String)
      case markdown([String])

      static func supports(name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == "txt"
          || MarkdownPreviewBlock.supports(fileName: name)
      }

      static func render(_ text: String, name: String) -> Self {
        if MarkdownPreviewBlock.supports(fileName: name),
          let pages = VaultMarkdownPreviewPages.pages(for: text)
        {
          return .markdown(pages)
        }
        return .plain(text)
      }
    }

    enum Phase {
      case closed, loading
      case inventory([Row])
      case password(space: String, rejected: Bool)
      case directory([Row], nested: Bool)
      case preview(name: String, content: TextPreview?)
      case editing
      case savedSnapshot(VaultSnapshotListing)
      case offlinePassword(Date, rejected: Bool, failed: Bool)
      case offlineFailure, noOfflineSnapshot
      case cameraBackupReview, vaultTransfers
      case documentScan
      case imagePreview(name: String, image: VaultStillImage?)
      case pdfPreview(name: String, page: VaultPDFPage?)
      case unavailable
    }

    private struct Admission: Sendable {
      let id: UUID
      let context: AccountSearchContext
      let lock: AppLockController.Admission
      let folderParent: FolderParent?
      let imageScene: ImageScene?
      var offlineOnly = false
    }

    private struct ImageScene: Sendable {
      let id: AppLockSceneState.ID
      let revision: UUID
    }

    private enum Locator: Sendable {
      case space(EncryptedSpaceLocator)
      case folder(EncryptedFolderLocator)

      var name: String {
        switch self {
        case .space(let locator): locator.name
        case .folder(let locator): locator.target.lastPathComponent
        }
      }
    }

    private struct UnlockProof {
      let locator: Locator
      let name: String
      let spaceID: String
      let rootID: String
      let rootURL: URL
      let opaqueProof: Data
      let directory: EncryptedDirectory
    }

    private struct FolderRow {
      var row: Row
      let directory: EncryptedDirectory?
      let file: EncryptedFile?
      let entry: EncryptedDirectoryEntry
    }

    private struct Session {
      let owner: VaultCodecOwner
      let scope: VaultCodecScope
      let proof: UnlockProof
      var root: EncryptedDirectory { proof.directory }
      var reader: VaultSnapshotReader { .init(owner: owner, scope: scope) }
    }

    enum BiometricAction: Equatable {
      case unavailable, enroll, unlock, forget
    }

    enum OfflineStatus: Equatable {
      case saving, saved, missing, removed, unavailable
    }

    private struct PendingBiometricPrompt {
      let request: VaultBiometricPromptGate.Request
      let authentication: BiometricKeychainRead
    }

    // The synchronization boundary is the OS-managed LAContext. The worker only
    // uses it for one SecItemCopyMatching, and the main actor can invalidate it.
    private final class BiometricKeychainRead: @unchecked Sendable {
      private let context: LAContext

      init() {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        context.touchIDAuthenticationAllowableReuseDuration = 0
        self.context = context
      }

      func read(_ scope: VaultBiometricKeychain.Scope) throws -> VaultBiometricKeychain.Credential {
        try VaultBiometricKeychain().read(for: scope, context: context)
      }

      func cancel() { context.invalidate() }
    }

    @Published private var biometricStatus: VaultBiometricKeychain.EnrollmentStatus = .unknown
    @Published private(set) var biometricMessage: String?
    private let biometricGate = VaultBiometricPromptGate()
    private var biometricPrompt: PendingBiometricPrompt?

    @Published private(set) var cameraReview: VaultCameraBackupReview?
    @Published private(set) var exportResult: VaultFileExport.Outcome?
    @Published private(set) var fileActivity: VaultFileActivity?
    @Published private(set) var transferReview: VaultTransferReview?
    @Published private(set) var locationChange: VaultLocationChange?
    @Published private(set) var locationResult: VaultLocationChange.Outcome?
    @Published private(set) var copySelection: CopySelection?
    @Published private(set) var copyResult: CopyResult?
    private var directoryNames: [String] = []
    @Published private(set) var vaultScan: VaultScanState?
    private var scanRefreshPending = false
    @Published private var textEditor: VaultTextEditorSession?
    @Published private var phase: Phase = .closed
    @Published private var password = ""
    @Published private(set) var directoryPageIndex = 0
    @Published private(set) var offlinePageRevision = UUID()
    @Published private(set) var pdfPageIsChanging = false
    @Published private(set) var offlineStatus: OfflineStatus?
    @Published private(set) var snapshot: EncryptedFolderSnapshot?
    private var snapshotListing: VaultSnapshotListing?
    @Published private(set) var snapshotReady = false
    @Published private(set) var snapshotProgress: (saved: Int, total: Int)?
    @Published private(set) var snapshotMessage: SnapshotMessage?
    private var admission: Admission?
    private var locatorRows: [UUID: Locator] = [:]
    private var pendingPassword: VaultPasswordBuffer?
    private var passwordProof: UnlockProof?
    private var session: Session?
    private var offlineApproval: EncryptedFolderSnapshot.OfflineApproval?
    private var offlineReader: VaultSnapshotReader?
    private var currentReader: VaultSnapshotReader? { session?.reader ?? offlineReader }
    private var directories: [EncryptedDirectory] = []
    private var folderRows: [FolderRow] = []
    private var pdfCiphertext: EncryptedFileCiphertext?
    private var cameraContinuation = VaultCameraContinuation()
    @Published private(set) var cameraAutomation = VaultCameraAutomation()
    private var scheduledCameraLoop: Task<Void, Never>?
    private var scheduledCameraWork: Task<Void, Never>?
    private var folderSharesID: UUID?
    private var rootRenameID: UUID?
    private var rootCreationID: UUID?
    private var operation: Task<Void, Never>?
    private var offlineStatusTask: Task<Void, Never>?
    private var offlineStatusRequest = UUID()
    private var retirement: Task<Void, Never>?

    func state(for id: UUID, in store: AppStore) -> Phase {
      guard let permit = admitted(id, in: store) else { return .closed }
      if (permit.offlineOnly || snapshotListing != nil || copySelection != nil
        || locationChange != nil)
        && !canUseImage(permit, in: store)
      {
        return .closed
      }
      switch phase {
      case .imagePreview, .pdfPreview, .editing, .cameraBackupReview, .vaultTransfers,
        .documentScan, .savedSnapshot:
        guard canUseImage(permit, in: store) else { return .closed }
      default:
        break
      }
      return phase
    }

    func imageIsCurrent(
      _ id: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) -> Bool {
      guard let ownerScene, let permit = admitted(id, in: store),
        permit.imageScene?.id == ownerScene
      else { return false }
      return canUseImage(permit, in: store)
    }

    func memberContext(_ id: UUID, in store: AppStore) -> SpaceMembersContext? {
      guard let permit = admitted(id, in: store), !permit.offlineOnly, !store.isUITest,
        canUseImage(permit, in: store), case .directory(_, nested: false) = phase,
        operation == nil, locationChange == nil, copySelection == nil,
        let proof = session?.proof, case .space(let locator) = proof.locator, locator.isProject,
        snapshotProgress == nil
      else { return nil }
      let vault = EncryptedSpaceMembership(
        locator: locator, verifiedProof: proof.opaqueProof, session: id)
      return SpaceMembersContext(session: permit.context, space: vault.space, vault: vault)
    }

    func canManageMembers(_ vault: EncryptedSpaceMembership, in store: AppStore) -> Bool {
      guard let proof = session?.proof, case .space(let locator) = proof.locator,
        vault.matches(locator, proof: proof.opaqueProof)
      else { return false }
      return memberContext(vault.session, in: store) != nil
    }

    func folderRootRenameSetup(
      _ id: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) -> VaultRootRenameSetup? {
      guard let context = unlockedFolderRootContext(id, scene: ownerScene, in: store) else {
        return nil
      }
      return VaultRootRenameSetup(locator: context.locator)
    }

    private func unlockedFolderRootContext(
      _ id: UUID, scene: AppLockSceneState.ID?, in store: AppStore
    ) -> (permit: Admission, active: Session, locator: EncryptedFolderLocator)? {
      guard !store.isUITest, let permit = admitted(id, in: store), !permit.offlineOnly,
        imageIsCurrent(id, ownerScene: scene, in: store), operation == nil,
        UIApplication.shared.isProtectedDataAvailable,
        UIApplication.shared.applicationState == .active,
        case .directory(_, nested: false) = phase, locationChange == nil,
        copySelection == nil, snapshotProgress == nil, let active = session,
        case .folder(let locator) = active.proof.locator
      else { return nil }
      return (permit, active, locator)
    }

    func renameFolderRoot(
      _ review: EncryptedFolderRootRename, presentation: UUID,
      ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) async throws {
      guard let context = unlockedFolderRootContext(presentation, scene: ownerScene, in: store),
        review.matches(context.locator), rootRenameID == nil, folderSharesID == nil
      else { throw EncryptedFolderRootRenameError.unavailable }
      let attempt = UUID()
      rootRenameID = attempt
      defer { if rootRenameID == attempt { rootRenameID = nil } }
      let requireCurrent: @MainActor @Sendable () throws -> Void = { [weak self, weak store] in
        guard let self, let store, self.rootRenameID == attempt,
          let current = self.unlockedFolderRootContext(presentation, scene: ownerScene, in: store),
          review.matches(current.locator),
          current.active.proof.opaqueProof == context.active.proof.opaqueProof
        else { throw CancellationError() }
      }
      let checkStorage: @MainActor @Sendable () throws -> Void = {
        try requireCurrent()
        try self.requireNoFolderRootRenameDependents(context.active.scope, permit: context.permit)
      }
      try checkStorage()
      let account = snapshotAccount(context.permit)
      let credential = try await store.credential(context.permit.context.account)
      try requireCurrent()
      do {
        try await EncryptedFolderRootRenameClient(account: account).rename(
          review, verifiedProof: context.active.proof.opaqueProof, credential: credential,
          requireCurrent: { try await requireCurrent() },
          beforeDispatch: { try await checkStorage() })
      } catch EncryptedFolderRootRenameError.outcomeUncertain {
        await closeRenamedRoot(context.permit, in: store)
        throw EncryptedFolderRootRenameError.outcomeUncertain
      }
      await closeRenamedRoot(context.permit, in: store)
    }

    private func requireNoFolderRootRenameDependents(
      _ scope: VaultCodecScope, permit: Admission
    ) throws {
      do {
        guard let key = biometricScope(scope, account: permit.context.account),
          VaultBiometricKeychain().status(for: key) == .absent
        else { throw EncryptedFolderRootRenameError.unavailable }
        let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
        try storage.requireNoRootRenameDependents()
      } catch {
        throw EncryptedFolderRootRenameError.unavailable
      }
    }

    private func closeRenamedRoot(_ permit: Admission, in store: AppStore) async {
      guard admission?.id == permit.id else { return }
      if !canUse(permit, in: store) {
        revoke(permit.id)
        return
      }
      phase = .loading
      await failBrowse(permit, in: store)
      loadInventory(permit.id, in: store)
    }

    func folderSharingSetup(
      _ id: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) -> VaultFolderSharingSetup? {
      guard let context = unlockedFolderRootContext(id, scene: ownerScene, in: store),
        rootRenameID == nil
      else { return nil }
      return VaultFolderSharingSetup(locator: context.locator)
    }

    func withFolderShares<Value: Sendable>(
      _ setup: VaultFolderSharingSetup, presentation: UUID, ownerScene: AppLockSceneState.ID?,
      in store: AppStore,
      _ use: @MainActor (
        EncryptedFolderSharingClient, AccessCredential, @escaping @Sendable () async throws -> Void
      ) async throws -> Value
    ) async throws -> Value {
      guard let context = unlockedFolderRootContext(presentation, scene: ownerScene, in: store),
        setup.locator.hasSameLocation(as: context.locator), folderSharesID == nil,
        rootRenameID == nil
      else { throw CancellationError() }
      let attempt = UUID()
      folderSharesID = attempt
      defer { if folderSharesID == attempt { folderSharesID = nil } }
      let proof = context.active.proof.opaqueProof
      let requireCurrent: @MainActor @Sendable () throws -> Void = { [weak self, weak store] in
        guard let self, let store, self.folderSharesID == attempt,
          let current = self.unlockedFolderRootContext(presentation, scene: ownerScene, in: store),
          setup.locator.hasSameLocation(as: current.locator),
          current.active.proof.opaqueProof == proof
        else { throw CancellationError() }
      }
      let credential = try await store.credential(context.permit.context.account)
      try requireCurrent()
      let client = EncryptedFolderSharingClient(
        account: snapshotAccount(context.permit), locator: context.locator, verifiedProof: proof)
      let result = try await use(client, credential, { try await requireCurrent() })
      try requireCurrent()
      return result
    }

    func rowForDetails(
      _ rowID: UUID, presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) -> Row? {
      guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        session != nil, case .directory = phase,
        let entry = folderRows.first(where: { $0.row.id == rowID })
      else { return nil }
      return entry.row
    }

    func enteredPassword(for id: UUID, in store: AppStore) -> String {
      admitted(id, in: store) == nil ? "" : password
    }

    func start(
      in store: AppStore, folderParent: FolderParent? = nil, ownerScene: AppLockSceneState.ID? = nil
    ) -> Presentation? {
      guard admission == nil, retirement == nil, !store.isUITest,
        let lock = try? store.appLock.captureAdmission(), let context = store.searchContext()
      else { return nil }
      let imageScene = ownerScene.flatMap { scene in
        store.appLock.ownerSceneRevision(scene).map { ImageScene(id: scene, revision: $0) }
      }
      let permit = Admission(
        id: UUID(), context: context, lock: lock, folderParent: folderParent, imageScene: imageScene
      )
      admission = permit
      loadInventory(permit.id, in: store)
      return Presentation(id: permit.id, isFolderInventory: folderParent != nil)
    }

    func rootCreationSetup(
      _ presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) -> VaultRootCreationSetup? {
      guard let permit = admitted(presentation, in: store), let ownerScene,
        ownerScene == permit.imageScene?.id, canUseImage(permit, in: store),
        case .inventory = phase, operation == nil, !permit.offlineOnly, !store.isUITest
      else { return nil }
      let destination: EncryptedRootCreationProposal.Destination
      if let parent = permit.folderParent {
        destination = .folder(space: parent.space, parent: parent.url, parentID: parent.id)
      } else {
        destination = .space
      }
      return VaultRootCreationSetup(
        accountName: permit.context.account.displayName,
        server: permit.context.account.server, destination: destination)
    }

    func createRoot(
      _ proposal: EncryptedRootCreationProposal, password: VaultPasswordBuffer,
      presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) async throws {
      guard let permit = admitted(presentation, in: store),
        let setup = rootCreationSetup(presentation, ownerScene: ownerScene, in: store),
        proposal.matches(setup.destination), rootCreationID == nil
      else { throw CancellationError() }
      let creation = UUID()
      rootCreationID = creation
      defer { if rootCreationID == creation { rootCreationID = nil } }
      let requireCurrent: @MainActor @Sendable () throws -> Void = { [weak self, weak store] in
        guard let self, let store, self.rootCreationID == creation,
          self.rootCreationSetup(presentation, ownerScene: ownerScene, in: store) != nil
        else { throw CancellationError() }
      }
      let account = CloudAccount(
        id: permit.context.account.id, server: permit.context.account.server,
        displayName: permit.context.account.displayName)
      try requireCurrent()
      let scope = VaultCodecScope(
        accountID: account.id, server: account.server, spaceID: "", rootID: "", epoch: creation)
      let codec = VaultCodecOwner(scope: scope)
      let proof = try await codec.makeIntegrityProof(password: password.take(), scope: scope)
      try requireCurrent()
      let credential = try await store.credential(permit.context.account)
      try requireCurrent()
      try await EncryptedRootCreationClient(account: account).create(
        proposal, proof: proof, credential: credential
      ) { try await requireCurrent() }
    }

    func loadInventory(_ id: UUID, in store: AppStore) {
      guard let permit = admitted(id, in: store), !permit.offlineOnly, session == nil,
        operation == nil
      else { return }
      clearPassword()
      directoryPageIndex = 0
      passwordProof = nil
      biometricStatus = .unknown
      biometricMessage = nil
      locatorRows.removeAll()
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let locators: [Locator]
          if let parent = permit.folderParent {
            let folders = try await store.encryptedFolders(parent, context: permit.context) {
              try require(permit, in: store)
            }
            locators = folders.map(Locator.folder)
          } else {
            let spaces = try await store.encryptedSpaces(context: permit.context) {
              try require(permit, in: store)
            }
            locators = spaces.map(Locator.space)
          }
          try require(permit, in: store)
          let rows = locators.map { locator in
            let row = Row(id: UUID(), name: locator.name, isFolder: true)
            locatorRows[row.id] = locator
            return row
          }
          phase = .inventory(rows)
        } catch {
          if canUse(permit, in: store) { phase = .unavailable }
        }
      }
    }

    func prepare(_ row: UUID, presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), session == nil, operation == nil,
        case .inventory = phase, let locator = locatorRows[row]
      else { return }
      locatorRows.removeAll()
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let proof = try await freshProof(for: locator, permit: permit, in: store)
          try require(permit, in: store)
          showPasswordForm(proof, permit: permit)
        } catch {
          if canUse(permit, in: store) { phase = .unavailable }
        }
      }
    }

    private func freshProof(
      for locator: Locator, permit: Admission, in store: AppStore
    ) async throws -> UnlockProof {
      switch locator {
      case .space(let selected):
        let current = try await store.encryptedSpaceProof(selected, context: permit.context) {
          try require(permit, in: store)
        }
        return UnlockProof(
          locator: locator, name: current.locator.name, spaceID: current.locator.id,
          rootID: current.locator.rootItemID, rootURL: current.verifiedRootURL,
          opaqueProof: current.opaqueProof, directory: EncryptedDirectory(root: current))
      case .folder(let selected):
        let current = try await store.encryptedFolderProof(selected, context: permit.context) {
          try require(permit, in: store)
        }
        return UnlockProof(
          locator: locator, name: locator.name, spaceID: current.locator.space.id,
          rootID: current.locator.targetID, rootURL: current.locator.target,
          opaqueProof: current.opaqueProof, directory: EncryptedDirectory(root: current))
      }
    }

    private func codecScope(proof: UnlockProof, permit: Admission) -> VaultCodecScope {
      let account = permit.context.account
      return VaultCodecScope(
        accountID: account.id, server: account.server, spaceID: proof.spaceID,
        rootID: proof.rootID, epoch: permit.id, rootURL: proof.rootURL)
    }

    private func makeSession(proof: UnlockProof, permit: Admission) -> Session {
      let scope = codecScope(proof: proof, permit: permit)
      return Session(owner: VaultCodecOwner(scope: scope), scope: scope, proof: proof)
    }

    private func biometricScope(
      _ scope: VaultCodecScope, account: SavedAccount
    ) -> VaultBiometricKeychain.Scope? {
      guard let frame = scope.biometricBinding else { return nil }
      return .init(
        accountKey: VaultBiometricKeychain.accountKey(forLocalAccountID: account.id),
        canonicalScopeFrame: frame)
    }

    private func showPasswordForm(
      _ proof: UnlockProof, permit: Admission, rejected: Bool = false
    ) {
      let scope = biometricScope(
        codecScope(proof: proof, permit: permit), account: permit.context.account)
      biometricStatus = scope.map { VaultBiometricKeychain().status(for: $0) } ?? .unknown
      passwordProof = proof
      phase = .password(space: proof.name, rejected: rejected)
    }

    func biometricAction(_ id: UUID, in store: AppStore) -> BiometricAction {
      guard let permit = admitted(id, in: store), operation == nil, canUseImage(permit, in: store),
        UIApplication.shared.isProtectedDataAvailable,
        UIApplication.shared.applicationState == .active
      else { return .unavailable }
      switch phase {
      case .password:
        return biometricStatus == .enrolled ? .unlock : .unavailable
      case .directory(_, nested: false):
        guard let active = session,
          biometricScope(active.scope, account: permit.context.account) != nil
        else { return .unavailable }
        if biometricStatus == .enrolled { return .forget }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil),
          biometricStatus == .absent
        else { return .unavailable }
        context.invalidate()
        return .enroll
      default:
        return .unavailable
      }
    }

    func keepsBiometricAttemptCovered(_ presentation: UUID, owner: AppLockSceneState.ID?) -> Bool {
      guard let pending = biometricPrompt, pending.request.presentationID == presentation,
        pending.request.ownerScene == owner, session == nil, passwordProof == nil
      else { return false }
      return biometricGate.isPending(pending.request)
    }

    func biometricSceneChanged(
      _ state: AppLockSceneState.Activation, in scene: AppLockSceneState.ID
    ) {
      if let pending = biometricPrompt {
        let biometricState: VaultBiometricPromptGate.SceneState
        switch state {
        case .active: biometricState = .active
        case .inactive: biometricState = .inactive
        case .background: biometricState = .background
        }
        biometricGate.sceneChanged(biometricState, in: scene)
        if keepsBiometricAttemptCovered(pending.request.presentationID, owner: scene) { return }
        revoke(pending.request.presentationID)
      } else if state != .active {
        if let owner = admission?.imageScene?.id, owner != scene { return }
        revoke(leavingForeground: true)
      }
    }

    func sceneDisconnected(_ scene: AppLockSceneState.ID?) {
      // A detached unrelated window must not retire a still-active owner.
      // Missing identity or a pending authentication remains fail-closed.
      if biometricPrompt == nil, let owner = admission?.imageScene?.id,
        let scene, owner != scene
      {
        return
      }
      revoke()
    }

    func enrollBiometrics(_ id: UUID, in store: AppStore) {
      guard biometricAction(id, in: store) == .enroll,
        let permit = admitted(id, in: store), let active = session,
        let keyScope = biometricScope(active.scope, account: permit.context.account)
      else { return }
      biometricMessage = nil
      operation = Task { @MainActor in
        defer { finish(permit) }
        var wrapping = Data(count: VaultCodecOwner.biometricWrappingKeyBytes)
        defer { wrapping.resetBytes(in: 0..<wrapping.count) }
        do {
          try requireImage(permit, in: store)
          let status = wrapping.withUnsafeMutableBytes { bytes in
            guard let pointer = bytes.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, pointer)
          }
          guard status == errSecSuccess else { throw VaultBiometricKeychain.Failure.unavailable }
          let proof = try await freshProof(for: active.proof.locator, permit: permit, in: store)
          try requireImage(permit, in: store)
          guard codecScope(proof: proof, permit: permit) == active.scope else {
            throw CancellationError()
          }
          let sealed = try await active.owner.sealBiometricKey(
            wrappingKey: Array(wrapping), proof: proof.opaqueProof, scope: active.scope)
          try requireImage(permit, in: store)
          var credential = VaultBiometricKeychain.Credential(
            wrappingKey: wrapping, sealedEnvelope: sealed)
          wrapping = Data()
          defer { credential.wipeWrappingKey() }
          try VaultBiometricKeychain().enroll(&credential, for: keyScope)
          biometricStatus = .enrolled
        } catch {
          if canUseImage(permit, in: store) {
            biometricMessage = String(localized: "Biometric unlock could not be enabled.")
          }
        }
      }
    }

    func forgetBiometrics(_ id: UUID, in store: AppStore) {
      guard let permit = admitted(id, in: store), operation == nil, canUseImage(permit, in: store)
      else { return }
      let scope: VaultCodecScope?
      if let active = session {
        scope = active.scope
      } else if let proof = passwordProof {
        scope = codecScope(proof: proof, permit: permit)
      } else {
        scope = nil
      }
      guard let scope, let keyScope = biometricScope(scope, account: permit.context.account)
      else { return }
      do {
        try VaultBiometricKeychain().forget(keyScope)
        biometricStatus = .absent
        biometricMessage = nil
      } catch {
        biometricMessage = String(localized: "The saved biometric unlock could not be cleared.")
      }
    }

    func unlockWithBiometrics(_ id: UUID, in store: AppStore) {
      guard biometricAction(id, in: store) == .unlock, let permit = admitted(id, in: store),
        let origin = permit.imageScene?.id, let proof = passwordProof, session == nil,
        directories.isEmpty, folderRows.isEmpty,
        let keyScope = biometricScope(
          codecScope(proof: proof, permit: permit), account: permit.context.account),
        let request = biometricGate.begin(
          presentationID: id, ownerScene: origin, ownerState: .active)
      else { return }
      let locator = proof.locator
      clearPassword()
      passwordProof = nil
      biometricMessage = nil
      phase = .loading
      let authentication = BiometricKeychainRead()
      biometricPrompt = PendingBiometricPrompt(request: request, authentication: authentication)
      operation = Task { @MainActor in
        defer {
          finish(permit)
          biometricGate.cancel(request)
          if biometricPrompt?.request == request { biometricPrompt = nil }
          authentication.cancel()
        }
        do {
          try requireImage(permit, in: store)
          guard biometricGate.isPending(request), UIApplication.shared.applicationState == .active,
            UIApplication.shared.isProtectedDataAvailable
          else { throw CancellationError() }
          var credential = try await readBiometricCredential(using: authentication, scope: keyScope)
          defer { credential.wipeWrappingKey() }
          try require(permit, in: store)
          guard let sceneRevision = store.appLock.ownerSceneRevision(origin),
            UIApplication.shared.applicationState == .active,
            UIApplication.shared.isProtectedDataAvailable,
            biometricGate.consume(
              request, presentationID: id, ownerScene: origin, ownerIsActive: true,
              perform: { true }) == true
          else { throw CancellationError() }
          biometricPrompt = nil
          let resumed = Admission(
            id: id, context: permit.context, lock: permit.lock, folderParent: permit.folderParent,
            imageScene: ImageScene(id: origin, revision: sceneRevision))
          admission = resumed
          let active = makeSession(proof: proof, permit: resumed)
          guard active.scope.biometricBinding == keyScope.canonicalScopeFrame else {
            throw CancellationError()
          }
          session = active
          var wrapping = credential.takeWrappingKey()
          defer { wrapping.resetBytes(in: 0..<wrapping.count) }
          try await active.owner.openBiometricKey(
            credential.sealedEnvelope, wrappingKey: Array(wrapping), proof: proof.opaqueProof,
            scope: active.scope)
          wrapping.resetBytes(in: 0..<wrapping.count)
          try requireImage(resumed, in: store)

          // Keep the authenticated handle private until a new live read proves
          // the exact same root and token again. No wrapping key spans that read.
          let current = try await freshProof(for: locator, permit: resumed, in: store)
          try requireImage(resumed, in: store)
          guard codecScope(proof: current, permit: resumed) == active.scope,
            current.opaqueProof == proof.opaqueProof
          else { throw CancellationError() }
          session = Session(owner: active.owner, scope: active.scope, proof: current)
          try await browse([current.directory], permit: resumed, in: store)
        } catch {
          biometricPrompt = nil
          let owner = session?.owner
          session = nil
          await owner?.seal()
          guard canUse(permit, in: store), store.appLock.sceneIsActive(origin),
            UIApplication.shared.applicationState == .active
          else {
            revoke(permit.id)
            return
          }
          biometricMessage = String(
            localized: "Biometric unlock did not complete. Use the vault password.")
          do {
            let current = try await freshProof(for: locator, permit: permit, in: store)
            try require(permit, in: store)
            if let revision = store.appLock.ownerSceneRevision(origin) {
              admission = Admission(
                id: id, context: permit.context, lock: permit.lock,
                folderParent: permit.folderParent,
                imageScene: ImageScene(id: origin, revision: revision))
            }
            showPasswordForm(current, permit: permit)
          } catch {
            if canUse(permit, in: store) { phase = .unavailable }
          }
        }
      }
    }

    private func readBiometricCredential(
      using authentication: BiometricKeychainRead, scope: VaultBiometricKeychain.Scope
    ) async throws -> VaultBiometricKeychain.Credential {
      let worker = Task.detached(priority: .userInitiated) {
        try Task.checkCancellation()
        return try authentication.read(scope)
      }
      defer { authentication.cancel() }
      return try await withTaskCancellationHandler {
        try await worker.value
      } onCancel: {
        authentication.cancel()
        worker.cancel()
      }
    }

    func editPassword(_ input: String, presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store),
        input.utf8.prefix(4_097).count <= 4_096
      else { return }
      switch phase {
      case .password where !permit.offlineOnly: password = input
      case .offlinePassword where permit.offlineOnly && canUseImage(permit, in: store):
        password = input
      default: return
      }
    }

    func unlock(_ id: UUID, in store: AppStore) {
      guard let permit = admitted(id, in: store), case .password = phase, operation == nil,
        let proof = passwordProof, !password.isEmpty
      else { return }
      // Take the SwiftUI text before any suspension. This transient buffer has
      // no path to an account credential, network client, or persistent store.
      let input = VaultPasswordBuffer(password)
      pendingPassword = input
      clearPassword()
      passwordProof = nil
      let active = makeSession(proof: proof, permit: permit)
      session = active
      phase = .loading
      operation = Task { @MainActor in
        defer {
          input.wipe()
          finish(permit)
        }
        do {
          try require(permit, in: store)
          let bytes = input.take()
          pendingPassword = nil
          try await active.owner.unlock(
            password: bytes, proof: proof.opaqueProof, scope: active.scope)
          try require(permit, in: store)
          try await browse([active.root], permit: permit, in: store)
        } catch VaultCodecError.wrongPasswordOrProof {
          await active.owner.seal()
          if canUse(permit, in: store) {
            session = nil
            showPasswordForm(proof, permit: permit, rejected: true)
          }
        } catch {
          await failBrowse(permit, in: store)
        }
      }
    }

    func enter(_ row: UUID, presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), case .directory = phase,
        operation == nil, copySelection?.review == nil, canBrowseLocation,
        let item = folderRows.first(where: { $0.row.id == row }), let folder = item.directory,
        locationChange?.permits(folder) != false
      else { return }
      directoryNames.append(item.row.name)
      move(to: directories + [folder], permit: permit, in: store)
    }

    func up(_ id: UUID, in store: AppStore) {
      guard let permit = admitted(id, in: store), case .directory = phase, directories.count > 1,
        operation == nil, copySelection?.review == nil, canBrowseLocation
      else { return }
      directoryNames = Array(directoryNames.dropLast())
      move(to: Array(directories.dropLast()), permit: permit, in: store)
    }

    func preview(
      _ row: UUID, presentation: UUID, in store: AppStore, ownerScene: AppLockSceneState.ID? = nil,
      savedCopy: Bool = false
    ) {
      guard locationChange == nil, let permit = admitted(presentation, in: store), operation == nil,
        case .directory = phase, let active = session,
        let entry = folderRows.first(where: { $0.row.id == row }), entry.row.canPreview,
        let file = entry.file, let directory = directories.last
      else { return }
      let name = entry.row.name
      let retained: EncryptedFileCiphertext?
      if savedCopy {
        guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store) else { return }
        do {
          let saved = try snapshot?.content(
            file, in: directory, account: snapshotAccount(permit), sessionEpoch: permit.id)
          if let saved {
            retained = saved
          } else {
            let (storage, identity) = try offlineAccess(
              file, in: directory, named: name, permit: permit, store: store)
            retained = try storage.read(identity)
          }
          guard retained != nil else {
            offlineStatus = .missing
            return
          }
          try requireImage(permit, in: store)
        } catch {
          if canUseImage(permit, in: store) { offlineStatus = .unavailable }
          return
        }
      } else {
        retained = nil
      }
      offlineStatus = nil
      if Self.isVaultPDF(name) {
        guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store) else { return }
        previewPDF(
          file, name: name, directory: directory, session: active, retained: retained,
          permit: permit, in: store)
        return
      }
      if let format = EncryptedStillImageFormat(fileName: name) {
        guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store) else { return }
        previewImage(
          file, name: name, format: format, directory: directory, session: active,
          retained: retained, permit: permit, in: store)
        return
      }
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let ciphertext = try await previewCiphertext(
            file, in: directory, retained: retained, permit: permit, store: store,
            ownerSceneOnly: savedCopy)
          try requirePreview(permit, in: store, ownerSceneOnly: savedCopy)
          let text = try await active.owner.withDecodedContent(
            ciphertext.bytes, expectedPlaintextLength: ciphertext.expectedPlaintextBytes,
            scope: active.scope
          ) { (content: borrowing VaultContentBytes) in
            try content.plainText()
          }
          try requirePreview(permit, in: store, ownerSceneOnly: savedCopy)
          let content = TextPreview.render(text, name: name)
          try requirePreview(permit, in: store, ownerSceneOnly: savedCopy)
          phase = .preview(name: name, content: content)
        } catch {
          if (try? requirePreview(permit, in: store, ownerSceneOnly: savedCopy)) != nil {
            phase = .preview(name: name, content: nil)
          }
        }
      }
    }

    private func previewImage(
      _ file: EncryptedFile, name: String, format: EncryptedStillImageFormat,
      directory: EncryptedDirectory, session: Session, retained: EncryptedFileCiphertext?,
      permit: Admission, in store: AppStore
    ) {
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let ciphertext = try await previewCiphertext(
            file, in: directory, retained: retained, permit: permit, store: store,
            ownerSceneOnly: true)
          try requireImage(permit, in: store)
          let image = try await session.owner.withDecodedContent(
            ciphertext.bytes, expectedPlaintextLength: ciphertext.expectedPlaintextBytes,
            scope: session.scope, media: true
          ) { (content: borrowing VaultContentBytes) in
            try VaultStillImage.render(content, format: format)
          }
          try requireImage(permit, in: store)
          phase = .imagePreview(name: name, image: image)
        } catch {
          if canUseImage(permit, in: store) { phase = .imagePreview(name: name, image: nil) }
        }
      }
    }

    private static func isVaultPDF(_ name: String) -> Bool {
      (name as NSString).pathExtension.lowercased() == "pdf"
    }

    private func previewPDF(
      _ file: EncryptedFile, name: String, directory: EncryptedDirectory, session: Session,
      retained: EncryptedFileCiphertext?, permit: Admission, in store: AppStore
    ) {
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let ciphertext = try await previewCiphertext(
            file, in: directory, retained: retained, permit: permit, store: store,
            ownerSceneOnly: true)
          try requireImage(permit, in: store)
          let firstPage = try await renderPDFPage(1, from: ciphertext, session: session.reader)
          try requireImage(permit, in: store)
          pdfCiphertext = ciphertext
          phase = .pdfPreview(name: name, page: firstPage)
        } catch {
          if canUseImage(permit, in: store) { phase = .pdfPreview(name: name, page: nil) }
        }
      }
    }

    func manageOfflineCopy(
      of row: UUID, remove: Bool, presentation: UUID, ownerScene: AppLockSceneState.ID?,
      in store: AppStore
    ) {
      guard locationChange == nil, imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), operation == nil,
        case .directory = phase, let active = session, let directory = directories.last,
        let entry = folderRows.first(where: { $0.row.id == row }), entry.row.canPreview,
        let file = entry.file
      else { return }
      offlineStatus = remove ? nil : .saving
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let (storage, identity) = try offlineAccess(
            file, in: directory, named: entry.row.name, permit: permit, store: store)
          if remove {
            offlineStatus = try storage.remove(identity) ? .removed : .missing
            setOfflineAvailability(
              false, for: row, individualDownload: false, permit: permit, in: store)
            return
          }
          let ciphertext = try await previewCiphertext(
            file, in: directory, retained: nil, permit: permit, store: store, ownerSceneOnly: true)
          try requireImage(permit, in: store)
          try await active.owner.withDecodedContent(
            ciphertext.bytes, expectedPlaintextLength: ciphertext.expectedPlaintextBytes,
            scope: active.scope, media: Self.supportsMedia(entry.row.name)
          ) { (_: borrowing VaultContentBytes) in
            // Verify the remote vault authentication before keeping the encrypted bytes.
          }
          try requireImage(permit, in: store)
          try storage.save(ciphertext, for: identity)
          offlineStatus = .saved
          setOfflineAvailability(
            true, for: row, individualDownload: true, permit: permit, in: store)
        } catch {
          if canUseImage(permit, in: store) { offlineStatus = .unavailable }
        }
      }
    }

    func refreshOfflineAvailability(
      for rowIDs: [UUID], pageIndex: Int, pageRevision: UUID, presentation: UUID,
      ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) async {
      guard rowIDs.count <= Self.directoryPageSize, !store.isUITest, copySelection == nil,
        locationChange == nil,
        let permit = admitted(presentation, in: store),
        imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        case .directory = phase, let active = session, pageIndex == directoryPageIndex,
        pageRevision == offlinePageRevision,
        let directory = directories.last
      else { return }
      offlineStatusTask?.cancel()
      let request = UUID()
      offlineStatusRequest = request

      let task = Task { @MainActor in
        defer {
          if offlineStatusRequest == request { offlineStatusTask = nil }
        }
        do {
          try requireImage(permit, in: store)
          let savedAccount = permit.context.account
          let storage = try AccountStorage().offlineVaultFileStore(account: savedAccount)
          loadSnapshot(storage, active: active, permit: permit)
          for rowID in rowIDs {
            try Task.checkCancellation()
            try requireImage(permit, in: store)
            guard offlineStatusRequest == request, offlinePageRevision == pageRevision,
              directoryPageIndex == pageIndex, case .directory = phase
            else { return }
            guard let index = folderRows.firstIndex(where: { $0.row.id == rowID }),
              folderRows[index].row.canPreview
                || TextPreview.supports(name: folderRows[index].row.name),
              let file = folderRows[index].file
                ?? folderRows[index].entry.onlineTextFile(
                  named: folderRows[index].row.name)
            else {
              await Task.yield()
              continue
            }

            let available: Bool?
            var draftAvailable = false
            var onlineTextDraftAvailable = false
            var inSnapshot = false
            var individualDownload = false
            do {
              let account = snapshotAccount(permit)
              let name = folderRows[index].row.name
              if TextPreview.supports(name: name), !store.isUITest {
                let target = try EncryptedOfflineFileIdentity(
                  onlineText: file, in: directory, account: account, sessionEpoch: permit.id)
                onlineTextDraftAvailable =
                  try storage.hasDraft(target.draftTarget, format: .onlineText)
              }
              inSnapshot =
                try snapshot?.contains(
                  file, in: directory, account: account, sessionEpoch: permit.id) == true
              let identity = try Self.offlineIdentity(
                file, in: directory, named: name, account: account, epoch: permit.id)
              if TextPreview.supports(name: name) {
                draftAvailable = (try? storage.hasDraft(identity.draftTarget)) == true
              }
              individualDownload = try storage.hasIndividualDownload(identity)
              available = individualDownload ? try await storage.hasCurrentCopy(identity) : false
            } catch is CancellationError {
              throw CancellationError()
            } catch {
              available = nil
            }
            try requireImage(permit, in: store)
            guard offlineStatusRequest == request, directoryPageIndex == pageIndex,
              offlinePageRevision == pageRevision
            else { return }
            setOfflineAvailability(
              available, for: rowID, draftAvailable: draftAvailable, inSnapshot: inSnapshot,
              onlineTextDraftAvailable: onlineTextDraftAvailable,
              individualDownload: individualDownload,
              permit: permit, in: store)
            await Task.yield()
          }
        } catch is CancellationError {
          return
        } catch {
          // An unavailable device-only key or local store is unknown, not cloud-only.
        }
      }
      offlineStatusTask = task
      await withTaskCancellationHandler {
        await task.value
      } onCancel: {
        task.cancel()
      }
    }

    private func setOfflineAvailability(
      _ available: Bool?, for rowID: UUID, draftAvailable: Bool? = nil, inSnapshot: Bool? = nil,
      onlineTextDraftAvailable: Bool? = nil, individualDownload: Bool? = nil,
      permit: Admission, in store: AppStore
    ) {
      guard canUseImage(permit, in: store), case .directory(_, let nested) = phase,
        let index = folderRows.firstIndex(where: { $0.row.id == rowID }),
        folderRows[index].row.offlineAvailable != available
          || individualDownload.map({ $0 != folderRows[index].row.individualDownload }) == true
          || inSnapshot.map({ $0 != folderRows[index].row.inSnapshot }) == true
          || draftAvailable.map({ $0 != folderRows[index].row.draftAvailable }) == true
          || onlineTextDraftAvailable.map({ $0 != folderRows[index].row.onlineTextDraftAvailable })
            == true
      else { return }
      folderRows[index].row.offlineAvailable = available
      if let draftAvailable { folderRows[index].row.draftAvailable = draftAvailable }
      if let onlineTextDraftAvailable {
        folderRows[index].row.onlineTextDraftAvailable = onlineTextDraftAvailable
      }
      if let inSnapshot { folderRows[index].row.inSnapshot = inSnapshot }
      if let individualDownload { folderRows[index].row.individualDownload = individualDownload }
      phase = .directory(folderRows.map(\.row), nested: nested)
    }

    private func offlineAccess(
      _ file: EncryptedFile, in directory: EncryptedDirectory, named name: String? = nil,
      permit: Admission, store: AppStore
    ) throws -> (OfflineVaultFileStore, EncryptedOfflineFileIdentity) {
      try requireImage(permit, in: store)
      guard !store.isUITest, store.searchContextIsCurrent(permit.context) else {
        throw CancellationError()
      }
      let account = permit.context.account
      let identity = try Self.offlineIdentity(
        file, in: directory, named: name, account: snapshotAccount(permit), epoch: permit.id)
      let storage = try AccountStorage().offlineVaultFileStore(account: account)
      try requireImage(permit, in: store)
      return (storage, identity)
    }

    private static func offlineIdentity(
      _ file: EncryptedFile, in directory: EncryptedDirectory, named name: String?,
      account: CloudAccount, epoch: UUID
    ) throws -> EncryptedOfflineFileIdentity {
      if let name, supportsMedia(name) {
        return try EncryptedOfflineFileIdentity(
          media: file, named: name, in: directory, account: account, sessionEpoch: epoch)
      }
      return try EncryptedOfflineFileIdentity(
        file: file, in: directory, account: account, sessionEpoch: epoch)
    }

    private func previewCiphertext(
      _ file: EncryptedFile, in directory: EncryptedDirectory, retained: EncryptedFileCiphertext?,
      permit: Admission, store: AppStore, ownerSceneOnly: Bool = false
    ) async throws -> EncryptedFileCiphertext {
      if let retained {
        try requireImage(permit, in: store)
        return retained
      }
      return try await store.encryptedFileCiphertext(
        file, in: directory, context: permit.context, sessionEpoch: permit.id
      ) {
        try self.requirePreview(permit, in: store, ownerSceneOnly: ownerSceneOnly)
      }
    }

    private func requirePreview(
      _ permit: Admission, in store: AppStore, ownerSceneOnly: Bool
    ) throws {
      if ownerSceneOnly {
        try requireImage(permit, in: store)
      } else {
        try require(permit, in: store)
      }
    }

    func showPDFPage(
      _ number: Int, presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard let permit = admitted(presentation, in: store),
        imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        operation == nil, let active = currentReader, let ciphertext = pdfCiphertext,
        case .pdfPreview(let name, let page?) = phase, number != page.pageNumber,
        (1...page.pageCount).contains(number)
      else { return }
      pdfPageIsChanging = true
      operation = Task { @MainActor in
        defer {
          if admission?.id == permit.id { pdfPageIsChanging = false }
          finish(permit)
        }
        do {
          try requireReader(permit, in: store)
          let rendered = try await renderPDFPage(number, from: ciphertext, session: active)
          try requireReader(permit, in: store)
          guard rendered.pageCount == page.pageCount else { throw VaultCodecError.invalidContent }
          phase = .pdfPreview(name: name, page: rendered)
        } catch {
          // Back cancels an in-flight page render after returning to the listing.
          guard !Task.isCancelled else { return }
          if permit.offlineOnly, (try? requireReader(permit, in: store)) == nil {
            revoke(permit.id)
            return
          }
          if canUseImage(permit, in: store) {
            pdfCiphertext = nil
            phase = .pdfPreview(name: name, page: nil)
          }
        }
      }
    }

    private func renderPDFPage(
      _ number: Int, from ciphertext: EncryptedFileCiphertext, session: VaultSnapshotReader
    ) async throws -> VaultPDFPage {
      try await session.owner.withDecodedContent(
        ciphertext.bytes, expectedPlaintextLength: ciphertext.expectedPlaintextBytes,
        scope: session.scope, media: true
      ) { (content: borrowing VaultContentBytes) in
        try VaultPDFPage.render(content, pageNumber: number)
      }
    }

    func closePreview(_ id: UUID, in store: AppStore) {
      guard let permit = admitted(id, in: store) else { return }
      switch phase {
      case .preview, .imagePreview, .pdfPreview:
        if case .pdfPreview = phase {
          pdfCiphertext = nil
          pdfPageIsChanging = false
          operation?.cancel()
        }
        if let snapshotListing {
          guard (try? requireReader(permit, in: store)) != nil else {
            revoke(permit.id)
            return
          }
          phase = .savedSnapshot(snapshotListing)
          return
        }
        phase = .directory(folderRows.map(\.row), nested: directories.count > 1)
      default:
        break
      }
    }

    func showDirectoryPage(
      _ index: Int, visibleRowCount: Int, presentation: UUID, in store: AppStore
    ) {
      guard snapshotProgress == nil, admitted(presentation, in: store) != nil,
        case .directory = phase
      else {
        return
      }
      let lastIndex = max(0, (visibleRowCount - 1) / Self.directoryPageSize)
      let nextIndex = min(max(index, 0), lastIndex)
      guard directoryPageIndex != nextIndex else { return }
      directoryPageIndex = nextIndex
      offlinePageRevision = UUID()
      offlineStatusTask?.cancel()
      offlineStatusTask = nil
      offlineStatusRequest = UUID()
      clearOfflineAvailability()
    }

    func resetDirectoryPage(_ presentation: UUID, in store: AppStore) {
      guard admitted(presentation, in: store) != nil else { return }
      offlineStatusTask?.cancel()
      offlineStatusTask = nil
      offlineStatusRequest = UUID()
      clearOfflineAvailability()
      directoryPageIndex = 0
      offlinePageRevision = UUID()
    }

    private func clearOfflineAvailability() {
      var changed = false
      for index in folderRows.indices
      where folderRows[index].row.offlineAvailable != nil || folderRows[index].row.draftAvailable
        || folderRows[index].row.inSnapshot || folderRows[index].row.individualDownload
        || folderRows[index].row.onlineTextDraftAvailable
      {
        folderRows[index].row.individualDownload = false
        folderRows[index].row.inSnapshot = false
        folderRows[index].row.offlineAvailable = nil
        folderRows[index].row.draftAvailable = false
        folderRows[index].row.onlineTextDraftAvailable = false
        changed = true
      }
      if changed, case .directory(_, let nested) = phase {
        phase = .directory(folderRows.map(\.row), nested: nested)
      }
    }

    func revoke(_ id: UUID? = nil, leavingForeground: Bool = false) {
      // A later protected-data loss, sign-out or explicit lock must still
      // cancel the transfer even after the presentation was cleared.
      if id == nil && !leavingForeground { cameraContinuation.cancel() }
      guard let active = admission, id == nil || id == active.id else { return }
      // Revoke before cancellation, actor hops, or any asynchronous draining.
      admission = nil
      if let biometricPrompt {
        biometricGate.cancel(biometricPrompt.request)
        biometricPrompt.authentication.cancel()
      }
      biometricPrompt = nil
      biometricStatus = .unknown
      biometricMessage = nil
      pendingPassword?.wipe()
      pendingPassword = nil
      clearPassword()
      locatorRows.removeAll()
      passwordProof = nil
      resetSnapshot()
      offlineStatus = nil
      pdfCiphertext = nil
      textEditor = nil
      cameraReview = nil
      vaultScan = nil
      scanRefreshPending = false
      pdfPageIsChanging = false
      directoryNames.removeAll()
      exportResult = nil
      fileActivity = nil
      transferReview = nil
      locationChange = nil
      locationResult = nil
      copySelection = nil
      copyResult = nil
      directories.removeAll()
      folderRows.removeAll()
      let pending = operation
      let pendingOfflineStatus = offlineStatusTask
      let scheduled = scheduledCameraWork
      scheduledCameraLoop?.cancel()
      scheduledCameraLoop = nil
      scheduledCameraWork = nil
      cameraAutomation = VaultCameraAutomation()
      let finishingUpload = leavingForeground && cameraContinuation.leaveForeground()
      if !finishingUpload { scheduled?.cancel() }
      // A simultaneous browser request never inherits the camera assertion.
      if scheduled != nil { pending?.cancel() }
      if !finishingUpload {
        cameraContinuation.cancel()
        pending?.cancel()
      }
      pendingOfflineStatus?.cancel()
      offlineStatusTask = nil
      offlineStatusRequest = UUID()
      directoryPageIndex = 0
      offlinePageRevision = UUID()
      phase = .closed
      let owner = currentReader?.owner
      offlineReader = nil
      offlineApproval = nil
      operation = nil
      session = nil
      retirement = Task { @MainActor in
        if finishingUpload { await owner?.seal() }
        await pending?.value
        await scheduled?.value
        await pendingOfflineStatus?.value
        if !finishingUpload { await owner?.seal() }
        retirement = nil
      }
    }

    func drain() async { await retirement?.value }

    private func move(to route: [EncryptedDirectory], permit: Admission, in store: AppStore) {
      guard operation == nil else { return }
      copyResult = nil
      locationResult = nil
      offlineStatusTask?.cancel()
      offlineStatusTask = nil
      offlineStatusRequest = UUID()
      offlineStatus = nil
      if snapshotReady { snapshotMessage = nil }
      folderRows.removeAll()
      directoryPageIndex = 0
      offlinePageRevision = UUID()
      exportResult = nil
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          try await browse(route, permit: permit, in: store)
        } catch {
          await failBrowse(permit, in: store)
        }
      }
    }

    private func browse(
      _ route: [EncryptedDirectory], permit: Admission, in store: AppStore
    ) async throws {
      try require(permit, in: store)
      guard let directory = route.last, let active = session else { throw CancellationError() }
      let entries = try await store.encryptedSpaceChildren(
        directory, context: permit.context, sessionEpoch: permit.id
      ) {
        try self.require(permit, in: store)
      }
      let rows = try await directoryRows(entries, active: active, permit: permit, in: store)
      try require(permit, in: store)
      directories = route
      folderRows = rows
      directoryPageIndex = 0
      offlinePageRevision = UUID()
      phase = .directory(folderRows.map(\.row), nested: route.count > 1)
      startAutomaticCamera(permit, in: store)
    }

    private func directoryRows(
      _ entries: [EncryptedDirectoryEntry], active: Session, permit: Admission, in store: AppStore
    ) async throws -> [FolderRow] {
      var orderedRows: [(row: FolderRow, order: DirectoryOrder)] = []
      for entry in entries {
        try require(permit, in: store)
        let name = try await active.owner.decodeName(entry.encodedName, scope: active.scope)
        try require(permit, in: store)
        let media = canUseImage(permit, in: store) ? entry.onlineMediaFile(named: name) : nil
        let canPreviewText = entry.file != nil && TextPreview.supports(name: name)
        let transferable = entry.onlineTransfer != nil && canUseImage(permit, in: store)
        let row = Row(
          id: UUID(), name: name, isFolder: entry.folder != nil,
          estimatedBytes: Self.estimatedBytes(
            ciphertextBytes: entry.ciphertextBytes, isFolder: entry.folder != nil),
          canPreview: canPreviewText || media != nil,
          canSnapshot: canPreviewText || media != nil,
          canCopy: transferable,
          canRelocate: entry.strongETag != nil && canUseImage(permit, in: store),
          canExport: transferable && OCNoteExport.VaultDestination.supports(name),
          canEditLargeText: entry.hasLargeOnlineText(named: name)
        )
        orderedRows.append(
          (
            row: FolderRow(
              row: row, directory: entry.folder, file: entry.file ?? media,
              entry: entry),
            order: DirectoryOrder(
              isFolder: row.isFolder, name: name, encodedName: entry.encodedName, identity: entry.id
            )
          ))
      }
      orderedRows.sort { $0.order.precedes($1.order) }
      try require(permit, in: store)
      return orderedRows.map(\.row)
    }

    private func failBrowse(_ permit: Admission, in store: AppStore) async {
      guard canUse(permit, in: store) else { return }
      if let run = cameraAutomation.runID { cancelAutomaticCamera(run, status: .paused) }
      await session?.owner.seal()
      guard canUse(permit, in: store) else { return }
      session = nil
      resetSnapshot()
      directoryNames.removeAll()
      exportResult = nil
      fileActivity = nil
      transferReview = nil
      locationChange = nil
      locationResult = nil
      copySelection = nil
      copyResult = nil
      directories.removeAll()
      folderRows.removeAll()
      directoryPageIndex = 0
      phase = .unavailable
    }

    private func admitted(_ id: UUID, in store: AppStore) -> Admission? {
      guard let permit = admission, permit.id == id, canUse(permit, in: store) else { return nil }
      return permit
    }

    private func canUse(_ permit: Admission, in store: AppStore) -> Bool {
      !Task.isCancelled && admission?.id == permit.id && store.appLock.accepts(permit.lock)
        && store.searchContextIsCurrent(permit.context)
    }

    private func canUseImage(_ permit: Admission, in store: AppStore) -> Bool {
      guard canUse(permit, in: store), let scene = permit.imageScene else { return false }
      return store.appLock.ownerSceneRevision(scene.id) == scene.revision
    }

    private func requireImage(_ permit: Admission, in store: AppStore) throws {
      guard canUseImage(permit, in: store) else { throw CancellationError() }
    }

    private func require(_ permit: Admission, in store: AppStore) throws {
      guard canUse(permit, in: store) else { throw CancellationError() }
    }

    private func finish(_ permit: Admission) {
      if admission?.id == permit.id {
        if fileActivity != nil { fileActivity = nil }
        operation = nil
      }
    }

    private func clearPassword() { password.removeAll(keepingCapacity: false) }
  }
  extension EncryptedSpaceBrowser {
    func editor(_ id: UUID, in store: AppStore) -> VaultTextEditorSession? {
      guard let permit = admitted(id, in: store), canUseImage(permit, in: store),
        case .editing = phase
      else { return nil }
      return textEditor
    }

    func editSavedText(
      _ row: UUID, presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), operation == nil, let reader = currentReader
      else { return }
      let name: String
      let location: VaultTextEditorSession.Source
      switch phase {
      case .directory:
        guard let directory = directories.last,
          let entry = folderRows.first(where: { $0.row.id == row }),
          let file = entry.file, entry.row.hasSavedCopy || entry.row.draftAvailable
        else { return }
        name = entry.row.name
        location = .listed(file, directory)
      case .savedSnapshot(let listing):
        guard let entry = listing.rows.first(where: { $0.id == row }),
          entry.entry.supportsDraft, listing.generation == snapshot?.generation
        else { return }
        name = entry.name
        location = .snapshot(entry.entry)
      default: return
      }
      guard TextPreview.supports(name: name) else { return }
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let (storage, target) = try draftAccess(location, permit: permit, in: store)
          let saved = try storage.draft(target)
          let source: EncryptedFileCiphertext
          let originalDigest: Data
          if let saved {
            source = saved.ciphertext
            originalDigest = saved.originalDigest
          } else {
            switch location {
            case .snapshot(let entry):
              guard let snapshot else { throw LocalStorageError.unavailable }
              source = try snapshot.content(for: entry)
            case .listed(let file, let directory):
              let (_, identity) = try offlineAccess(
                file, in: directory, permit: permit, store: store)
              guard let retained = try snapshot?.content(for: identity) ?? storage.read(identity)
              else { throw LocalStorageError.unavailable }
              source = retained
            }
            originalDigest = Data(SHA256.hash(data: source.bytes))
          }
          let text = try await reader.owner.withDecodedContent(
            source.bytes, expectedPlaintextLength: source.expectedPlaintextBytes,
            scope: reader.scope
          ) { (content: borrowing VaultContentBytes) in
            try content.editorBytes()
          }
          let (_, current) = try draftAccess(location, permit: permit, in: store)
          guard current.sameRevision(as: target), try storage.draft(current)?.id == saved?.id,
            let editor = VaultTextEditorSession(
              rowID: row, name: name, location: location, identity: target,
              originalDigest: originalDigest, bytes: text, saved: saved)
          else { throw EncryptedVaultDraftEnvelope.Error.changed }
          textEditor = editor
          phase = .editing
        } catch {
          guard canUseImage(permit, in: store) else { return }
          if permit.offlineOnly, (try? requireReader(permit, in: store)) == nil {
            revoke(permit.id)
            return
          }
          textEditor = nil
          phase = .preview(name: name, content: nil)
        }
      }
    }

    func canEditOnlineText(_ row: Row, in store: AppStore) -> Bool {
      (row.canEditLargeText || row.onlineTextDraftAvailable)
        && !store.isUITest && store.browsingWiFiRoute == nil && store.browsingCertificate == nil
        && !store.browsingDisallowsCellular
    }

    func editOnlineText(
      _ row: UUID, presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), !permit.offlineOnly, operation == nil,
        let active = session, case .directory = phase, let directory = directories.last,
        let selected = folderRows.first(where: { $0.row.id == row }),
        canEditOnlineText(selected.row, in: store),
        let captured = selected.entry.onlineTextFile(named: selected.row.name)
      else { return }
      let name = selected.row.name
      let route = directories
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          try VaultOnlineTextMemory.requireCapacity()
          let (storage, target) = try draftAccess(
            .listed(captured, directory), permit: permit, in: store, format: .onlineText)
          let current = try await recheckWriteRoute(
            route, session: active, permit: permit, in: store)
          let children = try await store.encryptedSpaceChildren(
            current, context: permit.context, sessionEpoch: permit.id, requireCompleteResponse: true
          ) { try self.requireImage(permit, in: store) }
          let candidates = children.filter { $0.id == captured.id }
          let encoded = try await active.owner.encodeName(name, scope: active.scope)
          guard candidates.count == 1, let file = candidates[0].onlineTextFile(named: name),
            file.hasEncodedName(encoded)
          else { throw EncryptedSpaceProofError.staleLocator }
          let location = VaultTextEditorSession.Source.listed(file, current)
          let (_, freshTarget) = try draftAccess(
            location, permit: permit, in: store, format: .onlineText)
          guard target.sameRevision(as: freshTarget) else {
            throw EncryptedVaultDraftEnvelope.Error.changed
          }
          let saved = try storage.draft(freshTarget, format: .onlineText)
          let source: EncryptedFileCiphertext
          let digest: Data
          if let saved {
            source = saved.ciphertext
            digest = saved.originalDigest
          } else {
            guard candidates[0].hasLargeOnlineText(named: name) else {
              throw EncryptedVaultDraftEnvelope.Error.changed
            }
            source = try await previewCiphertext(
              file, in: current, retained: nil, permit: permit, store: store, ownerSceneOnly: true)
            digest = Data(SHA256.hash(data: source.bytes))
          }
          let text = try await active.owner.withDecodedContent(
            source.bytes, expectedPlaintextLength: source.expectedPlaintextBytes,
            scope: active.scope, media: true
          ) { (content: borrowing VaultContentBytes) in try content.editorBytes() }
          try requireImage(permit, in: store)
          guard canEditOnlineText(selected.row, in: store),
            try storage.draft(freshTarget, format: .onlineText)?.id == saved?.id,
            let editor = VaultTextEditorSession(
              rowID: row, name: name, location: location, identity: freshTarget,
              originalDigest: digest, bytes: text, saved: saved, format: .onlineText)
          else { throw EncryptedVaultDraftEnvelope.Error.changed }
          textEditor = editor
          phase = .editing
        } catch {
          guard canUseImage(permit, in: store) else { return }
          textEditor = nil
          phase = .preview(name: name, content: nil)
        }
      }
    }

    /// A snapshot can authorize only the local encrypted draft. Never reconstruct
    /// a DAV path or attach a live write handle from its stored file names.
    private func draftAccess(
      _ source: VaultTextEditorSession.Source, permit: Admission, in store: AppStore,
      format: EncryptedVaultDraftEnvelope.Format = .offline
    ) throws -> (OfflineVaultFileStore, EncryptedDraftTarget) {
      try requireReader(permit, in: store)
      switch source {
      case .listed(let file, let directory):
        guard session != nil, !permit.offlineOnly else { throw CancellationError() }
        if format == .onlineText {
          try requireImage(permit, in: store)
          guard !store.isUITest, store.browsingWiFiRoute == nil, store.browsingCertificate == nil,
            !store.browsingDisallowsCellular
          else { throw CancellationError() }
          let identity = try EncryptedOfflineFileIdentity(
            onlineText: file, in: directory, account: snapshotAccount(permit),
            sessionEpoch: permit.id)
          let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
          return (storage, identity.draftTarget)
        }
        let (storage, identity) = try offlineAccess(
          file, in: directory, permit: permit, store: store)
        return (storage, identity.draftTarget)
      case .snapshot(let entry):
        guard format == .offline else { throw CancellationError() }
        let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
        guard let snapshot, snapshotListing?.generation == snapshot.generation,
          let current = try storage.snapshot(in: snapshot.scope),
          current.generation == snapshot.generation
        else { throw EncryptedFolderSnapshot.Failure.changed }
        return (storage, try current.draftTarget(for: entry))
      }
    }

    func changeEditorText(
      _ text: String, page: UUID, session id: UUID, presentation: UUID, in store: AppStore
    ) -> Bool {
      guard var edit = editor(presentation, in: store), edit.id == id,
        edit.replaceText(text, on: page)
      else { return false }
      textEditor = edit
      return true
    }

    func moveEditor(
      to page: Int, from token: UUID, session id: UUID, presentation: UUID, in store: AppStore
    ) {
      guard var edit = editor(presentation, in: store), edit.id == id,
        edit.move(to: page, from: token)
      else { return }
      textEditor = edit
    }

    private func markDraft(
      _ available: Bool, rowID: UUID, format: EncryptedVaultDraftEnvelope.Format
    ) {
      guard let index = folderRows.firstIndex(where: { $0.row.id == rowID }) else { return }
      switch format {
      case .offline: folderRows[index].row.draftAvailable = available
      case .onlineText: folderRows[index].row.onlineTextDraftAvailable = available
      }
    }

    func closeEditor(
      _ id: UUID, discarding revision: UUID? = nil, presentation: UUID, in store: AppStore
    ) {
      guard let permit = admitted(presentation, in: store), operation == nil,
        let edit = editor(presentation, in: store), edit.id == id,
        edit.canClose(discarding: revision)
      else { return }
      textEditor = nil
      if edit.isSnapshot {
        guard let snapshotListing, (try? requireReader(permit, in: store)) != nil else {
          revoke(permit.id)
          return
        }
        phase = .savedSnapshot(snapshotListing)
      } else if edit.status == .applied || edit.status == .appliedDraftRetained
        || edit.status == .reviewRequired || edit.saveAsResult?.needsFolderRefresh == true
        || scanRefreshPending
      {
        scanRefreshPending = false
        move(to: directories, permit: permit, in: store)
      } else {
        phase = .directory(folderRows.map(\.row), nested: directories.count > 1)
      }
    }

    func saveTextDraft(
      _ id: UUID, closing revision: UUID? = nil, presentation: UUID, in store: AppStore
    ) {
      guard let permit = admitted(presentation, in: store), operation == nil,
        var edit = editor(presentation, in: store), edit.id == id, edit.canSave(closing: revision),
        let active = currentReader
      else { return }
      do {
        if edit.isOnlineText { try VaultOnlineTextMemory.requireCapacity() }
      } catch {
        updateEditorAfterFailure(id, presentation: presentation, in: store)
        return
      }
      edit.busy = true
      textEditor = edit
      let bytes = edit.bytes
      let format = edit.format
      let sourceRevision = edit.source.revision
      let savedRevision = edit.saved?.id
      operation = Task { @MainActor in
        var closeAfterSave = false
        defer {
          // A review after an uncertain cloud save may need to start a new
          // listing. Release this operation before returning to the folder.
          finish(permit)
          if closeAfterSave { closeEditor(id, presentation: presentation, in: store) }
        }
        do {
          let ciphertext = try await VaultTextCiphertextStage.seal(
            bytes, using: active.owner, scope: active.scope, format: format)
          try requireImage(permit, in: store)
          guard var current = editor(presentation, in: store), current.id == id, current.busy,
            current.source.revision == sourceRevision, current.saved?.id == savedRevision
          else { throw EncryptedVaultDraftEnvelope.Error.changed }
          let (storage, identity) = try draftAccess(
            current.location, permit: permit, in: store, format: format)
          guard identity.sameRevision(as: current.identity) else {
            throw EncryptedVaultDraftEnvelope.Error.changed
          }
          let saved = try storage.saveDraft(
            ciphertext, for: identity, originalDigest: current.originalDigest,
            replacing: current.saved?.id, format: format)
          markDraft(true, rowID: current.rowID, format: format)
          current.didSave(saved)
          current.busy = false
          textEditor = current
          closeAfterSave = revision != nil
        } catch {
          updateEditorAfterFailure(id, presentation: presentation, in: store)
        }
      }
    }

    func discardTextDraft(_ id: UUID, revision: UUID, presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), operation == nil,
        let edit = editor(presentation, in: store), edit.id == id,
        let saved = edit.saved, saved.id == revision, !edit.busy, !edit.hasEdits
      else { return }
      do {
        if edit.isOnlineText { try VaultOnlineTextMemory.requireCapacity() }
        let (storage, identity) = try draftAccess(
          edit.location, permit: permit, in: store, format: edit.format)
        guard identity.sameRevision(as: edit.identity) else {
          throw EncryptedVaultDraftEnvelope.Error.changed
        }
        try storage.discardDraft(saved.id, for: identity, format: edit.format)
        markDraft(false, rowID: edit.rowID, format: edit.format)
        closeEditor(id, presentation: presentation, in: store)
      } catch {
        updateEditorAfterFailure(id, presentation: presentation, in: store)
      }
    }

    func applyTextDraft(_ id: UUID, revision: UUID, presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), operation == nil,
        var edit = editor(presentation, in: store), edit.id == id, edit.canApply,
        case .listed(let file, _) = edit.location, !permit.offlineOnly,
        let saved = edit.saved, saved.id == revision, let active = session
      else { return }
      let route = directories
      let checked = edit
      edit.busy = true
      textEditor = edit
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          try requireImage(permit, in: store)
          if checked.isOnlineText { try VaultOnlineTextMemory.requireCapacity() }
          let encoded = try await active.owner.encodeName(checked.name, scope: active.scope)
          guard file.hasEncodedName(encoded) else {
            throw EncryptedSpaceProofError.staleLocator
          }
          let directory = try await recheckWriteRoute(
            route, session: active, permit: permit, in: store)
          try requireImage(permit, in: store)
          let (storage, identity) = try draftAccess(
            .listed(file, directory), permit: permit, in: store, format: checked.format)
          guard let persisted = try storage.draft(identity, format: checked.format),
            persisted.id == saved.id, persisted.matches(identity)
          else { throw EncryptedVaultDraftEnvelope.Error.changed }
          try await store.replaceEncryptedText(
            file, in: directory, context: permit.context, sessionEpoch: permit.id,
            originalDigest: persisted.originalDigest, ciphertext: persisted.ciphertext.bytes,
            format: checked.format
          ) {
            try self.requireImage(permit, in: store)
            guard self.textEditor?.id == id else { throw CancellationError() }
          }
          try requireImage(permit, in: store)
          do {
            try storage.discardDraft(persisted.id, for: identity, format: checked.format)
            if var current = editor(presentation, in: store), current.id == id {
              markDraft(false, rowID: current.rowID, format: checked.format)
              current.saved = nil
              current.status = .applied
              current.busy = false
              textEditor = current
            }
          } catch {
            updateEditorAfterFailure(
              id, presentation: presentation, status: .appliedDraftRetained, in: store)
          }
        } catch {
          updateEditorAfterFailure(
            id, presentation: presentation, status: .reviewRequired, in: store)
        }
      }
    }

    func prepareTextSaveAs(
      _ id: UUID, presentation: UUID, in store: AppStore
    ) -> VaultTextSaveAsReview? {
      guard !store.isUITest, let permit = admitted(presentation, in: store), !permit.offlineOnly,
        operation == nil, session != nil, var edit = editor(presentation, in: store),
        edit.id == id, edit.canSaveAs, case .listed(let file, let directory) = edit.location,
        let saved = edit.saved
      else { return nil }
      do {
        let account = try store.folderBackupsAccount(permit.context)
        let target = try EncryptedVaultDraftSibling(
          original: file, label: edit.name, in: directory, account: account,
          draftRevision: saved.id, sessionEpoch: permit.id)
        let (storage, identity) = try draftAccess(edit.location, permit: permit, in: store)
        guard identity.sameRevision(as: edit.identity) else {
          throw EncryptedVaultDraftEnvelope.Error.changed
        }
        if try storage.hasCameraUpload(target.receiptID) {
          edit.saveAsResult = .reviewRequired
          textEditor = edit
          return nil
        }
        return VaultTextSaveAsReview(
          editorID: id, sourceRevision: edit.source.revision, target: target)
      } catch {
        edit.saveAsResult = .failed
        textEditor = edit
        return nil
      }
    }

    func saveTextAs(_ approved: VaultTextSaveAsReview, presentation: UUID, in store: AppStore) {
      guard !store.isUITest, let permit = admitted(presentation, in: store), !permit.offlineOnly,
        operation == nil, let active = session, var edit = editor(presentation, in: store),
        edit.id == approved.editorID, edit.canSaveAs,
        edit.source.revision == approved.sourceRevision,
        edit.saved?.id == approved.target.draftRevision,
        case .listed(_, let directory) = edit.location,
        approved.target.matchesDestination(directory)
      else { return }
      let route = directories
      edit.busy = true
      edit.saveAsResult = nil
      textEditor = edit
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let account = try store.folderBackupsAccount(permit.context)
          let parent = try await recheckWriteRoute(
            route, session: active, permit: permit, in: store)
          guard approved.target.matchesDestination(parent) else {
            throw EncryptedSpaceProofError.staleLocator
          }
          let persisted = try currentTextSaveAsDraft(approved, permit: permit, in: store)
          let client = EncryptedVaultDraftCreateClient(account: account)
          try await VaultTextDraftSaveAs.withStagedCiphertext(persisted.ciphertext) { file in
            try self.requireTextSaveAs(approved, permit: permit, in: store)
            let access = try await store.credential(permit.context.account)
            try await client.create(
              approved.target, in: parent, ciphertext: persisted.ciphertext, file: file,
              credential: access,
              encode: { try await active.owner.encodeName($0, scope: active.scope) },
              requireSession: {
                try await self.requireTextSaveAs(approved, permit: permit, in: store)
              },
              requireDraft: {
                try await self.checkTextSaveAsDraft(
                  approved, matching: persisted, permit: permit, in: store)
              },
              reserve: {
                try await self.reserveTextSaveAs(
                  approved, matching: persisted, permit: permit, in: store)
              })
          }
          let current = try textSaveAsEditor(approved, permit: permit, in: store)
          let (storage, _) = try draftAccess(current.location, permit: permit, in: store)
          try storage.verifyCameraUpload(approved.target.receipt, id: approved.target.receiptID)
          finishTextSaveAs(approved, result: .saved, presentation: presentation, in: store)
        } catch {
          guard canUseImage(permit, in: store) else { return }
          let storage = try? AccountStorage().offlineVaultFileStore(account: permit.context.account)
          let reservation = try? storage?.hasCameraUpload(approved.target.receiptID)
          finishTextSaveAs(
            approved, result: reservation == false ? .failed : .reviewRequired,
            presentation: presentation, in: store)
        }
      }
    }

    private func textSaveAsEditor(
      _ approved: VaultTextSaveAsReview, permit: Admission, in store: AppStore
    ) throws -> VaultTextEditorSession {
      try requireImage(permit, in: store)
      guard !permit.offlineOnly, session != nil, let edit = editor(permit.id, in: store),
        edit.id == approved.editorID, edit.busy, !edit.hasEdits,
        edit.source.revision == approved.sourceRevision,
        edit.saved?.id == approved.target.draftRevision,
        case .listed(_, let directory) = edit.location,
        approved.target.matchesDestination(directory)
      else { throw CancellationError() }
      return edit
    }

    private func requireTextSaveAs(
      _ approved: VaultTextSaveAsReview, permit: Admission, in store: AppStore
    ) throws {
      _ = try textSaveAsEditor(approved, permit: permit, in: store)
    }

    private func currentTextSaveAsDraft(
      _ approved: VaultTextSaveAsReview, permit: Admission, in store: AppStore
    ) throws -> EncryptedVaultDraftEnvelope.Draft {
      let edit = try textSaveAsEditor(approved, permit: permit, in: store)
      let (storage, identity) = try draftAccess(edit.location, permit: permit, in: store)
      guard identity.sameRevision(as: edit.identity), let draft = try storage.draft(identity),
        draft.id == approved.target.draftRevision,
        draft.ciphertext.bytes == edit.saved?.ciphertext.bytes
      else { throw EncryptedVaultDraftEnvelope.Error.changed }
      return draft
    }

    private func checkTextSaveAsDraft(
      _ approved: VaultTextSaveAsReview, matching persisted: EncryptedVaultDraftEnvelope.Draft,
      permit: Admission, in store: AppStore
    ) throws {
      let checked = try currentTextSaveAsDraft(approved, permit: permit, in: store)
      guard checked.id == persisted.id, checked.ciphertext.bytes == persisted.ciphertext.bytes
      else {
        throw EncryptedVaultDraftEnvelope.Error.changed
      }
    }

    private func reserveTextSaveAs(
      _ approved: VaultTextSaveAsReview, matching persisted: EncryptedVaultDraftEnvelope.Draft,
      permit: Admission, in store: AppStore
    ) throws {
      try checkTextSaveAsDraft(approved, matching: persisted, permit: permit, in: store)
      let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
      try storage.reserveCameraUpload(approved.target.receipt, id: approved.target.receiptID)
    }

    private func finishTextSaveAs(
      _ approved: VaultTextSaveAsReview, result: VaultTextSaveAsResult,
      presentation: UUID, in store: AppStore
    ) {
      guard var edit = editor(presentation, in: store), edit.id == approved.editorID else { return }
      edit.saveAsResult = result
      edit.busy = false
      textEditor = edit
    }

    private func updateEditorAfterFailure(
      _ id: UUID, presentation: UUID, status: VaultTextEditorSession.Status? = nil,
      in store: AppStore
    ) {
      if let permit = admission, permit.id == presentation, permit.offlineOnly,
        (try? requireReader(permit, in: store)) == nil
      {
        revoke(permit.id)
        return
      }
      guard var edit = editor(presentation, in: store), edit.id == id else { return }
      if let status {
        edit.status = status
        edit.busy = false
      } else {
        edit.didFailLocalChange()
      }
      textEditor = edit
    }

    private func recheckWriteRoute(
      _ route: [EncryptedDirectory], session active: Session, permit: Admission, in store: AppStore
    ) async throws -> EncryptedDirectory {
      try requireImage(permit, in: store)
      let proof = try await freshProof(for: active.proof.locator, permit: permit, in: store)
      try requireImage(permit, in: store)
      guard proof.opaqueProof == active.proof.opaqueProof, let root = route.first,
        proof.directory.sameVaultLocation(as: root)
      else { throw EncryptedSpaceProofError.staleLocator }
      var current = proof.directory
      for expected in route.dropFirst() {
        let children = try await store.encryptedSpaceChildren(
          current, context: permit.context, sessionEpoch: permit.id, requireCompleteResponse: true
        ) {
          try self.requireImage(permit, in: store)
        }
        guard
          let next = children.compactMap(\.folder).first(where: {
            $0.sameVaultLocation(as: expected)
          })
        else { throw EncryptedSpaceProofError.staleLocator }
        current = next
      }
      try requireImage(permit, in: store)
      return current
    }
  }
  extension EncryptedSpaceBrowser {
    struct VaultCameraBackupReview: Sendable {
      enum Result: Sendable {
        case idle, saving, checking, uploaded, uploadFailed, folderSelectionFailed
        case photosPermission, photosLimit
        case photos(EncryptedPhotoPage, [EncryptedPhotoPage.Item])
        case uploading(String)
        case backupFinished(Int)
        case backupStopped(Int)
        case candidates(
          [String], occupied: Int, page: Int, pages: EncryptedCameraBackupPlan.ReviewPages,
          clock: ContinuousClock.Instant)
        case failed
      }
      var id = UUID()
      struct Source: Identifiable, Sendable {
        let id: UUID
        let name: String
        let source: FolderBackupSource
        let picked: EncryptedCameraBackupPlan.PickedFolder?
        let pendingDigest: Data?

        init(_ profile: FolderBackupProfile) {
          id = profile.id
          name = profile.name
          source = profile.source
          picked = nil
          pendingDigest = nil
        }

        init(id: UUID, picked: EncryptedCameraBackupPlan.PickedFolder, pendingDigest: Data? = nil) {
          self.id = id
          name = picked.name
          source = picked.folder
          self.picked = picked
          self.pendingDigest = pendingDigest
        }
      }
      var sources: [Source]
      let profileRevision: UUID?
      var profilesUnavailable = false
      var saved: EncryptedCameraBackupPlan.Setup?
      var selection: EncryptedCameraBackupPlan.Selection?
      var sourceID: UUID?
      var result: Result = .idle
      var uploadable: [EncryptedCameraBackupPlan.File] = []
      var uniqueCandidates: [EncryptedCameraBackupPlan.File] = []
      struct PhotoBrowsing: Sendable {
        enum Move { case first, previous, next }

        private(set) var cursors: [PhotoBackupPageCursor?] = [nil]
        private var next: PhotoBackupPageCursor?
        var hasPrevious: Bool { cursors.count > 1 }
        var hasNext: Bool { next != nil }

        func requested(_ move: Move) -> [PhotoBackupPageCursor?]? {
          switch move {
          case .first: [nil]
          case .previous: hasPrevious ? Array(cursors.dropLast()) : nil
          case .next: next.map { cursors + [$0] }
          }
        }

        mutating func loaded(_ requested: [PhotoBackupPageCursor?], page: EncryptedPhotoPage) {
          cursors = requested
          next = page.nextReviewCursor
        }
      }

      var photoBrowsing = PhotoBrowsing()
      var skippedPhotos = 0
      var photosSelected: Bool {
        saved?.usesPhotos == true && selection?.sourceID == saved?.sourceID
          && sourceID == saved?.sourceID
      }
      var reservedCount = 0
      var uploadedCount = 0

      enum Submission: Equatable, Sendable {
        case none, notStarted
        case unverified(UUID?)

        var needsVerification: Bool {
          if case .unverified = self { return true }
          return false
        }
        var receipt: UUID? {
          guard case .unverified(let receipt) = self else { return nil }
          return receipt
        }
      }

      var submission: Submission = .none

      // Manual continuation is temporary. A saved schedule has separate explicit consent.
      var finishCurrentUpload = false
      private(set) var watchID: UUID?

      mutating func beginWatching() -> Bool {
        guard !busy, let saved, saved.canPrepareUpload, let selection,
          selection.sourceID == saved.sourceID, sourceID == saved.sourceID
        else { return false }
        id = UUID()
        watchID = UUID()
        uploadedCount = 0
        submission = .none
        result = .idle
        return true
      }

      mutating func endWatching(_ token: UUID) -> Bool {
        guard watchID == token else { return false }
        watchID = nil
        id = UUID()
        switch result {
        case .checking, .uploading:
          result = .backupStopped(uploadedCount)
        default: break
        }
        return true
      }

      var busy: Bool {
        if watchID != nil { return true }
        switch result {
        case .saving, .checking, .uploading: return true
        default: return false
        }
      }

      var checksSavedSource: Bool {
        switch result {
        case .checking, .uploading: true
        default: false
        }
      }

      mutating func comparisonFailed(_ error: any Error) {
        let folderError = error as? FolderBackupSourceError
        if error as? EncryptedCameraBackupPlan.Failure == .changedSource
          || folderError == .sourceChanged || folderError == .stale
        {
          selection = nil
          sourceID = nil
          sources.removeAll { $0.picked != nil }
        }
        result = .failed
      }
    }

    func openCameraBackupReview(
      _ presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard locationChange == nil, imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), case .directory(_, true) = phase,
        let directory = directories.last, let active = session, operation == nil,
        cameraAutomation.status != .uploading
      else { return }
      if let run = cameraAutomation.runID { cancelAutomaticCamera(run, status: .idle) }
      do {
        let saved = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
          .cameraSetup()
        cameraReview = try cameraSetupReview(
          saved, destination: directory, active: active, permit: permit, in: store)
      } catch {
        cameraReview = VaultCameraBackupReview(sources: [], profileRevision: nil, result: .failed)
      }
      phase = .cameraBackupReview
    }

    private func cameraSetupReview(
      _ saved: EncryptedCameraBackupPlan.Setup?, destination directory: EncryptedDirectory,
      active: Session, permit: Admission, in store: AppStore
    ) throws -> VaultCameraBackupReview {
      let account = try store.folderBackupsAccount(permit.context)
      // Profile-backed sources are optional. A damaged ordinary backup list
      // must not prevent the user from forgetting a dedicated camera grant.
      let profiles = try? store.folderBackupProfiles(session: permit.context)
      var review = VaultCameraBackupReview(
        sources: profiles?.profiles.map(VaultCameraBackupReview.Source.init) ?? [],
        profileRevision: profiles?.revision, profilesUnavailable: profiles == nil, saved: saved)
      if let saved, let picked = try saved.pickedFolder(account: account) {
        guard !review.sources.contains(where: { $0.id == saved.sourceID }) else {
          throw EncryptedCameraBackupPlan.Failure.duplicateIdentity
        }
        review.sources.append(.init(id: saved.sourceID, picked: picked))
      }
      if let saved, saved.usesPhotos {
        review.selection = try? saved.photoSelection(
          account: account, destination: directory, proof: active.proof.opaqueProof)
        review.sourceID = review.selection?.sourceID
      } else if let saved, let profile = review.sources.first(where: { $0.id == saved.sourceID }) {
        // Rebinding a preference does not open Files. Check the resolved
        // directory again inside each user-requested coordinated scan.
        review.selection = try? saved.selection(
          profileRevision: profiles?.revision,
          grant: profile.source.cameraGrant(sourceID: profile.id, account: account),
          account: account, destination: directory,
          proof: active.proof.opaqueProof)
        review.sourceID = review.selection?.sourceID
        if review.selection == nil { review.sources.removeAll { $0.picked != nil } }
      }
      return review
    }

    // A scheduled pass uses the same review, source checks, and journal as a
    // manual pass. Its task and verified destination are independent of browsing.
    private var cameraWork: Task<Void, Never>? {
      get { cameraAutomation.runID == nil ? operation : scheduledCameraWork }
      set {
        if cameraAutomation.runID == nil {
          operation = newValue
        } else {
          scheduledCameraWork = newValue
        }
      }
    }

    private var cameraRoute: [EncryptedDirectory] {
      cameraAutomation.runID == nil ? directories : cameraAutomation.route
    }

    private func allowsCameraWork(_ watch: UUID?) -> Bool {
      guard cameraWork == nil else { return false }
      if cameraAutomation.runID != nil {
        return watch != nil && cameraReview?.watchID == watch && automaticCameraIsCurrent
      }
      if case .cameraBackupReview = phase { return true }
      return false
    }

    private var automaticCameraIsCurrent: Bool {
      cameraAutomation.admits(
        cameraReview?.saved, active: UIApplication.shared.applicationState == .active,
        protected: UIApplication.shared.isProtectedDataAvailable)
    }

    private func finishCameraWork(_ permit: Admission, run: UUID?) {
      if let run {
        if cameraAutomation.runID == run { scheduledCameraWork = nil }
      } else {
        finish(permit)
      }
    }

    func setAutomaticCamera(
      _ enabled: Bool, presentation: UUID, reviewID: UUID, in store: AppStore
    ) {
      guard !store.isUITest, let permit = admitted(presentation, in: store),
        canUseImage(permit, in: store), case .cameraBackupReview = phase, operation == nil,
        let active = session, var review = cameraReview, review.id == reviewID,
        !review.busy, let saved = review.saved, enabled != (saved.schedule != nil)
      else { return }
      do {
        let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
        let updated: EncryptedCameraBackupPlan.Setup
        if enabled {
          guard review.selection?.sourceID == saved.sourceID, review.sourceID == saved.sourceID,
            UIApplication.shared.applicationState == .active,
            UIApplication.shared.isProtectedDataAvailable
          else { throw CancellationError() }
          _ = try requireCameraSetup(review, permit: permit, in: store)
          updated = try saved.scheduling(on: directories, proof: active.proof.opaqueProof)
        } else {
          // Revocation never requires Photos or Files permission.
          updated = saved.stoppingSchedule()
        }
        try storage.replaceCameraSetup(saved, with: updated)
        review.id = UUID()
        review.saved = updated
        cameraAutomation = VaultCameraAutomation()
        review.result = .idle
        review.uniqueCandidates = []
        review.uploadable = []
      } catch {
        review.result = .failed
      }
      cameraReview = review
    }

    func pauseAutomaticCamera(_ presentation: UUID, in store: AppStore) {
      guard admitted(presentation, in: store) != nil, let run = cameraAutomation.runID else {
        return
      }
      cancelAutomaticCamera(run, status: .paused)
    }

    private func cancelAutomaticCamera(_ run: UUID, status: VaultCameraAutomation.Status) {
      guard cameraAutomation.runID == run else { return }
      cameraAutomation.end(run, status: status)
      scheduledCameraLoop?.cancel()
      scheduledCameraLoop = nil
      scheduledCameraWork?.cancel()
      scheduledCameraWork = nil
      cameraContinuation.cancel()
      cameraContinuation = VaultCameraContinuation()
      cameraReview = nil
    }

    private func startAutomaticCamera(_ permit: Admission, in store: AppStore) {
      guard !permit.offlineOnly, !store.isUITest, canUseImage(permit, in: store),
        let active = session, case .directory = phase, cameraReview == nil,
        UIApplication.shared.applicationState == .active,
        UIApplication.shared.isProtectedDataAvailable,
        cameraAutomation.status == .idle,
        let setup = try? AccountStorage().offlineVaultFileStore(account: permit.context.account)
          .cameraSetup(), let schedule = setup.schedule,
        schedule.matches(root: active.root, proof: active.proof.opaqueProof),
        let run = cameraAutomation.start(schedule.consentID)
      else { return }
      // A manual review may still be draining its final encrypted upload.
      let previous = operation
      scheduledCameraLoop = Task { @MainActor in
        defer { cancelAutomaticCamera(run, status: .needsReview) }
        await previous?.value
        guard !Task.isCancelled, cameraAutomation.runID == run else { return }
        do {
          let require: @MainActor @Sendable () throws -> Void = {
            try self.requireImage(permit, in: store)
            guard self.cameraAutomation.runID == run,
              UIApplication.shared.applicationState == .active,
              UIApplication.shared.isProtectedDataAvailable,
              try AccountStorage().offlineVaultFileStore(account: permit.context.account)
                .cameraSetup() == setup
            else { throw CancellationError() }
          }
          try require()
          let route = try await schedule.resolve(
            root: active.root, proof: active.proof.opaqueProof
          ) { parent in
            try await store.encryptedSpaceChildren(
              parent, context: permit.context, sessionEpoch: permit.id,
              requireCompleteResponse: true, require: require
            ).compactMap(\.folder)
          }
          try require()
          guard let destination = route.last else { return }
          var review = try cameraSetupReview(
            setup, destination: destination, active: active, permit: permit, in: store)
          guard review.beginWatching(), let token = review.watchID else { return }
          try cameraAutomation.bind(route, run: run)
          review.finishCurrentUpload = true
          cameraReview = review
          await runCameraWatch(token, presentation: permit.id, in: store)
        } catch {
          // The deferred transition stops this run. Never retry an uncertain write.
          return
        }
      }
    }

    func pickCameraFolder(
      _ url: URL, presentation: UUID, reviewID: UUID, ownerScene: AppLockSceneState.ID?,
      in store: AppStore
    ) {
      guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), case .cameraBackupReview = phase,
        var review = cameraReview, review.id == reviewID, operation == nil, !review.busy
      else { return }
      review.id = UUID()
      review.result = .saving
      cameraReview = review
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let account = try store.folderBackupsAccount(permit.context)
          let (picked, digest) = try await store.network {
            let (folder, original) = try FolderBackupSource.captureCameraFolder(
              url, account: account)
            let picked = try EncryptedCameraBackupPlan.PickedFolder(
              folder: folder, name: url.lastPathComponent)
            return (picked, original)
          }
          try requireImage(permit, in: store)
          guard cameraReview?.id == review.id else { return }
          // Keep at most one pending choice. Saving or replacing it is a separate action.
          let savedID = review.saved?.sourceID
          review.sources.removeAll { $0.picked != nil && $0.id != savedID }
          let id = UUID()
          review.sources.append(.init(id: id, picked: picked, pendingDigest: digest))
          review.sourceID = id
          review.result = .idle
          cameraReview = review
        } catch {
          if canUseImage(permit, in: store), cameraReview?.id == review.id {
            cameraReview?.result = .folderSelectionFailed
          }
        }
      }
    }

    func selectCameraSource(
      _ id: UUID, presentation: UUID, reviewID: UUID, in store: AppStore
    ) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        var review = cameraReview, review.id == reviewID, !review.busy,
        case .cameraBackupReview = phase,
        operation == nil,
        review.sources.contains(where: { $0.id == id })
      else { return }
      review.id = UUID()
      review.sourceID = id
      review.result = .idle
      review.skippedPhotos = 0
      cameraReview = review
    }

    func saveCameraSetup(_ presentation: UUID, reviewID: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        let active = session, var review = cameraReview, review.id == reviewID,
        case .cameraBackupReview = phase, operation == nil, !review.busy,
        let sourceID = review.sourceID,
        review.selection?.sourceID != sourceID,
        let profile = review.sources.first(where: { $0.id == sourceID }),
        profile.picked != nil || review.profileRevision != nil
      else { return }
      let route = directories
      review.result = .saving
      cameraReview = review
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let directory = try await recheckWriteRoute(
            route, session: active, permit: permit, in: store)
          _ = try await store.encryptedSpaceChildren(
            directory, context: permit.context, sessionEpoch: permit.id,
            requireCompleteResponse: true
          ) { try self.requireImage(permit, in: store) }
          let account = try store.folderBackupsAccount(permit.context)
          let storage = try requireCameraSetup(review, permit: permit, in: store)
          let grant = try profile.source.cameraGrant(sourceID: profile.id, account: account)
          let folderDigest = try await store.network {
            try profile.source.cameraFolderDigest(account: account)
          }
          _ = try requireCameraSetup(review, permit: permit, in: store)
          guard profile.picked == nil || profile.pendingDigest == folderDigest else {
            throw EncryptedCameraBackupPlan.Failure.changedSource
          }
          let setup = try EncryptedCameraBackupPlan.Setup(
            grant: grant, folderDigest: folderDigest, activatedAt: .now,
            account: account, destination: directory, proof: active.proof.opaqueProof,
            picked: profile.picked)
          let selection = try setup.selection(
            profileRevision: review.profileRevision, grant: grant, account: account,
            destination: directory,
            proof: active.proof.opaqueProof)
          try storage.replaceCameraSetup(review.saved, with: setup)
          cameraAutomation = VaultCameraAutomation()
          review.id = UUID()
          review.sources.removeAll { $0.picked != nil && $0.id != sourceID }
          review.saved = setup
          review.selection = selection
          review.result = .idle
          cameraReview = review
        } catch {
          if canUseImage(permit, in: store), cameraReview?.id == reviewID {
            cameraReview?.result = .failed
          }
        }
      }
    }

    func forgetCameraSetup(_ presentation: UUID, reviewID: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        var review = cameraReview, review.id == reviewID, !review.busy, let saved = review.saved,
        case .cameraBackupReview = phase, operation == nil
      else { return }
      do {
        let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
        try storage.replaceCameraSetup(saved, with: nil)
        review.id = UUID()
        review.sources.removeAll { $0.picked != nil }
        review.saved = nil
        cameraAutomation = VaultCameraAutomation()
        review.selection = nil
        review.sourceID = nil
        review.result = .idle
      } catch {
        review.result = .failed
      }
      cameraReview = review
    }

    private func requireCameraSetup(
      _ review: VaultCameraBackupReview, permit: Admission, in store: AppStore
    ) throws -> OfflineVaultFileStore {
      try requireImage(permit, in: store)
      guard cameraReview?.id == review.id,
        cameraAutomation.runID == nil || automaticCameraIsCurrent
      else { throw FolderBackupProfileError.changed }
      if review.photosSelected {
        guard PhotoBackupMetadataServices.live.status() == .full else {
          throw PhotoBackupReviewError.permission
        }
      } else if let source = review.sources.first(where: { $0.id == review.sourceID }),
        let picked = source.picked
      {
        if review.checksSavedSource {
          let account = try store.folderBackupsAccount(permit.context)
          guard let saved = review.saved, saved.sourceID == source.id,
            try saved.pickedFolder(account: account) == picked
          else { throw EncryptedCameraBackupPlan.Failure.changedSource }
        }
      } else if review.checksSavedSource {
        let current = try store.folderBackupProfiles(session: permit.context)
        guard let saved = review.saved,
          let profile = current.profiles.first(where: { $0.id == saved.sourceID })
        else { throw EncryptedCameraBackupPlan.Failure.changedSource }
        let account = try store.folderBackupsAccount(permit.context)
        try saved.requireSource(
          profileRevision: current.revision,
          grant: profile.source.cameraGrant(sourceID: profile.id, account: account),
          account: account)
      } else {
        // A new approval must still refer to exactly the list presented at setup.
        let current = try store.folderBackupProfiles(session: permit.context)
        guard current.revision == review.profileRevision else {
          throw FolderBackupProfileError.changed
        }
      }
      let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
      guard try storage.cameraSetup() == review.saved else {
        throw EncryptedCameraBackupPlan.Failure.changedSelection
      }
      return storage
    }

    func savePhotosSetup(_ presentation: UUID, reviewID: UUID, in store: AppStore) {
      guard !store.isUITest, let permit = admitted(presentation, in: store),
        canUseImage(permit, in: store), let active = session, var review = cameraReview,
        case .cameraBackupReview = phase, review.id == reviewID, !review.busy, operation == nil
      else { return }
      let route = directories
      review.result = .saving
      cameraReview = review
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let reader = PhotoBackupMetadataReader()
          guard
            try await reader.requestAuthorizationFromUserAction(current: {
              self.canUseImage(permit, in: store) && self.cameraReview?.id == reviewID
            }) == .full
          else { throw PhotoBackupReviewError.permission }
          let directory = try await recheckWriteRoute(
            route, session: active, permit: permit, in: store)
          try requireImage(permit, in: store)
          guard cameraReview?.id == reviewID else { return }
          guard reader.statusWithoutPrompt() == .full else {
            throw PhotoBackupReviewError.permission
          }
          let account = try store.folderBackupsAccount(permit.context)
          let setup = try EncryptedCameraBackupPlan.Setup(
            photosAfter: .now, account: account,
            destination: directory, proof: active.proof.opaqueProof)
          review.selection = try setup.photoSelection(
            account: account, destination: directory,
            proof: active.proof.opaqueProof)
          let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
          try storage.replaceCameraSetup(review.saved, with: setup)
          cameraAutomation = VaultCameraAutomation()
          review.sources.removeAll { $0.picked != nil }
          review.id = UUID()
          review.sourceID = setup.sourceID
          review.photoBrowsing = .init()
          review.saved = setup
          review.result = .idle
          cameraReview = review
        } catch {
          if canUseImage(permit, in: store), cameraReview?.id == reviewID {
            cameraReview?.result =
              error as? PhotoBackupReviewError == .permission ? .photosPermission : .failed
          }
        }
      }
    }

    func reviewPhotos(
      _ presentation: UUID, reviewID: UUID, in store: AppStore,
      move: VaultCameraBackupReview.PhotoBrowsing.Move, watchID: UUID? = nil
    ) {
      guard !store.isUITest, let permit = admitted(presentation, in: store),
        canUseImage(permit, in: store), let active = session, var review = cameraReview,
        allowsCameraWork(watchID), review.id == reviewID,
        review.watchID == watchID, review.photosSelected, let saved = review.saved
      else { return }
      guard let requested = review.photoBrowsing.requested(move) else { return }
      let cursor = watchID == nil ? (requested.last ?? nil) : saved.photoCursor
      let route = cameraRoute
      review.id = UUID()
      review.result = .checking
      review.uploadedCount = 0
      review.skippedPhotos = 0
      cameraReview = review
      let run = cameraAutomation.runID
      cameraWork = Task { @MainActor in
        defer { finishCameraWork(permit, run: run) }
        do {
          let storage = try requireCameraSetup(review, permit: permit, in: store)
          let account = try store.folderBackupsAccount(permit.context)
          let directory = try await recheckWriteRoute(
            route, session: active, permit: permit, in: store)
          _ = try requireCameraSetup(review, permit: permit, in: store)
          let rows = try await store.network {
            try PhotoBackupMetadataServices.encryptedPage(saved, after: cursor)
          }
          _ = try requireCameraSetup(review, permit: permit, in: store)
          let page = try EncryptedPhotoPage(
            rows: rows.assets, access: .full, setup: saved, account: account,
            destination: directory, proof: active.proof.opaqueProof, observedAt: .now,
            moreAssets: rows.hasMore)
          var pending = try page.items.filter { try !storage.hasCameraUpload($0.receipt) }
          if !pending.isEmpty {
            try await Task.sleep(for: .milliseconds(EncryptedCameraBackupPlan.settleMilliseconds))
            _ = try requireCameraSetup(review, permit: permit, in: store)
            let observed = pending
            try await store.network {
              for item in observed {
                try VaultPhotoOriginalReader.requireCurrent(
                  item.original, current: { !Task.isCancelled })
              }
            }
            _ = try requireCameraSetup(review, permit: permit, in: store)
            pending = try observed.filter { try !storage.hasCameraUpload($0.receipt) }
          }
          review.reservedCount = page.items.count - pending.count
          review.skippedPhotos = page.skipped
          review.result = .photos(page, pending)
          if watchID == nil {
            review.photoBrowsing.loaded(requested, page: page)
          } else if pending.isEmpty {
            try advancePhotos(page, review: &review, permit: permit, in: store)
          }
          cameraReview = review
        } catch {
          if canUseImage(permit, in: store), cameraReview?.id == review.id {
            switch error {
            case PhotoBackupReviewError.permission, PhotoBackupResourceReadError.permissionChanged:
              cameraReview?.result = .photosPermission
            case PhotoBackupReviewError.limit: cameraReview?.result = .photosLimit
            default: cameraReview?.result = .failed
            }
          }
        }
      }
    }

    private func advancePhotos(
      _ page: EncryptedPhotoPage, review: inout VaultCameraBackupReview,
      permit: Admission, in store: AppStore
    ) throws {
      guard let setup = review.saved else { throw CancellationError() }
      let storage = try requireCameraSetup(review, permit: permit, in: store)
      let next = try setup.advancing(after: page)
      if next != setup {
        try storage.replaceCameraSetup(setup, with: next)
        review.saved = next
      }
    }

    private func startPhotoDelivery(
      _ presentation: UUID, reviewID: UUID, in store: AppStore, watchID: UUID?
    ) {
      guard !store.isUITest, let permit = admitted(presentation, in: store),
        canUseImage(permit, in: store), let active = session, var review = cameraReview,
        allowsCameraWork(watchID), review.id == reviewID,
        review.watchID == watchID, review.photosSelected,
        case .photos(let page, let pending) = review.result, let first = pending.first
      else { return }
      let route = cameraRoute
      review.id = UUID()
      review.result = .uploading(first.label)
      review.uploadedCount = 0
      review.submission = .notStarted
      cameraReview = review
      let run = cameraAutomation.runID
      cameraWork = Task { @MainActor in
        defer { finishCameraWork(permit, run: run) }
        do {
          let account = try store.folderBackupsAccount(permit.context)
          let client = EncryptedCameraCreateClient(account: account)
          for item in pending {
            try requireCameraUploadSource(review, permit: permit, in: store)
            cameraReview?.result = .uploading(item.label)
            cameraReview?.submission = .notStarted
            do {
              try await deliverPhoto(
                item, route: route, review: review,
                client: client, session: active, permit: permit, in: store)
              try requireCameraUploadSource(review, permit: permit, in: store)
              review.uploadedCount = cameraReview?.uploadedCount ?? review.uploadedCount
            } catch UploadStagingError.sizeLimit, PhotoBackupResourceReadError.originalUnavailable {
              // An unavailable original need not strand the rest of the page.
              // After reservation, however, the outcome requires review.
              let storage = try requireCameraSetup(review, permit: permit, in: store)
              guard try !storage.hasCameraUpload(item.receipt) else {
                throw EncryptedCameraCreateError.reviewRequired
              }
              review.skippedPhotos += 1
              cameraReview?.skippedPhotos = review.skippedPhotos
            }
          }
          try requireCameraUploadSource(review, permit: permit, in: store)
          if watchID != nil {
            try advancePhotos(page, review: &review, permit: permit, in: store)
          }
          review.result = .backupFinished(review.uploadedCount)
          review.submission = .none
          cameraReview = review
        } catch {
          if canUseImage(permit, in: store), cameraReview?.id == review.id {
            cameraReview?.result = .backupStopped(
              cameraReview?.uploadedCount ?? review.uploadedCount)
          }
        }
      }
    }

    private func deliverPhoto(
      _ item: EncryptedPhotoPage.Item, route: [EncryptedDirectory],
      review: VaultCameraBackupReview, client: EncryptedCameraCreateClient,
      session active: Session, permit: Admission, in store: AppStore
    ) async throws {
      let storage = try requireCameraSetup(review, permit: permit, in: store)
      guard try !storage.hasCameraUpload(item.receipt) else {
        throw EncryptedCameraCreateError.reviewRequired
      }
      let requireSession: @Sendable () async throws -> Void = {
        try await self.requireCameraUpload(review, permit: permit, in: store)
      }
      let requireOriginal: @Sendable () async throws -> Void = {
        try await self.requireCameraUploadSource(review, permit: permit, in: store)
        try VaultPhotoOriginalReader.requireCurrent(item.original, current: { !Task.isCancelled })
      }
      try await VaultCameraCiphertext.withPhotoStage(
        item: item, owner: active.owner, scope: active.scope,
        requireCurrent: { try self.requireCameraUploadSource(review, permit: permit, in: store) },
        deliver: { checked, stage in
          let unique = try EncryptedCameraUniqueName(file: checked.file)
          let access = try await store.credential(permit.context.account)
          let destination = try await recheckWriteRoute(
            route, session: active, permit: permit, in: store)
          let assertion = cameraContinuation
          defer { assertion.finish() }
          let submitted = try await client.createUnique(
            checked, name: unique, in: destination, stage: stage,
            credential: access,
            encode: { try await active.owner.encodeName($0, scope: active.scope) },
            requireSession: requireSession, requireOriginal: requireOriginal,
            reserve: { receipt in
              try self.reserveCameraDelivery(
                receipt, id: item.receipt, assertion: assertion,
                review: review, permit: permit, in: store)
            })
          try requireCameraUploadSource(review, permit: permit, in: store)
          try storage.confirmIndexedCameraUpload(submitted, id: item.receipt)
          recordCameraVerification()
        })
    }

    func setCameraContinuation(
      _ enabled: Bool, presentation: UUID, reviewID: UUID, in store: AppStore
    ) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        case .cameraBackupReview = phase, operation == nil,
        cameraReview?.id == reviewID, cameraReview?.busy == false
      else { return }
      cameraReview?.finishCurrentUpload = enabled
    }

    func beginCameraWatch(_ presentation: UUID, reviewID: UUID, in store: AppStore) {
      guard !store.isUITest, let permit = admitted(presentation, in: store),
        canUseImage(permit, in: store), case .cameraBackupReview = phase, operation == nil,
        var review = cameraReview, review.id == reviewID, review.beginWatching()
      else { return }
      cameraReview = review
    }

    func endCameraWatch(_ token: UUID) {
      guard var review = cameraReview, review.endWatching(token) else { return }
      cameraWork?.cancel()
      cameraReview = review
    }

    func runCameraWatch(_ token: UUID, presentation: UUID, in store: AppStore) async {
      defer { endCameraWatch(token) }
      guard let permit = admitted(presentation, in: store) else { return }
      while canUseImage(permit, in: store), let review = cameraReview, review.watchID == token {
        let run = cameraAutomation.runID
        if let run { cameraAutomation.update(.checking, run: run) }
        compareCameraSource(presentation, reviewID: review.id, in: store, watchID: token)
        guard let check = cameraWork else { return }
        await check.value
        guard canUseImage(permit, in: store), let ready = cameraReview, ready.watchID == token
        else { return }
        let needsDelivery: Bool
        switch ready.result {
        case .candidates: needsDelivery = !ready.uniqueCandidates.isEmpty
        case .photos(_, let items): needsDelivery = !items.isEmpty
        default: return
        }
        if needsDelivery {
          if let run { cameraAutomation.update(.uploading, run: run) }
          startCameraDelivery(
            file: nil, presentation: presentation, reviewID: ready.id, in: store, watchID: token)
          guard let delivery = cameraWork else { return }
          await delivery.value
          guard cameraReview?.watchID == token, case .backupFinished? = cameraReview?.result
          else { return }
        }
        if let run {
          cameraAutomation.update(.waiting(cameraReview?.uploadedCount ?? 0), run: run)
        }
        do { try await Task.sleep(for: .seconds(900)) } catch { return }
      }
    }

    func compareCameraSource(
      _ presentation: UUID, reviewID: UUID, in store: AppStore, page: Int? = nil,
      watchID: UUID? = nil
    ) {
      if cameraReview?.photosSelected == true {
        reviewPhotos(
          presentation, reviewID: reviewID, in: store, move: .first, watchID: watchID)
        return
      }
      guard cameraReview?.watchID == watchID, let permit = admitted(presentation, in: store),
        canUseImage(permit, in: store),
        let active = session, var review = cameraReview, let selection = review.selection,
        allowsCameraWork(watchID),
        review.id == reviewID, review.sourceID == selection.sourceID,
        review.saved != nil,
        let profile = review.sources.first(where: { $0.id == selection.sourceID })
      else { return }
      let id = review.id
      let route = cameraRoute
      let retained: EncryptedCameraBackupPlan.ReviewPages?
      let clock: ContinuousClock.Instant
      if let page {
        guard case .candidates(_, _, let index, let pages, let start) = review.result,
          (0..<pages.count).contains(page), abs(page - index) == 1
        else { return }
        retained = pages
        clock = start
      } else {
        retained = nil
        clock = .now
      }
      review.result = .checking
      review.uploadedCount = 0
      cameraReview = review
      let run = cameraAutomation.runID
      cameraWork = Task { @MainActor in
        defer { finishCameraWork(permit, run: run) }
        do {
          let account = try store.folderBackupsAccount(permit.context)
          _ = try requireCameraSetup(review, permit: permit, in: store)
          _ = try await recheckWriteRoute(route, session: active, permit: permit, in: store)
          let process = retained?.processEpoch ?? UUID()
          var prior: EncryptedCameraBackupPlan.Scan?
          if retained == nil {
            prior = try await cameraScan(
              profile.source, review: review, account: account, process: process, clock: clock,
              permit: permit, in: store)
            try await Task.sleep(for: .seconds(10))
          }
          let checked = try await recheckWriteRoute(
            route, session: active, permit: permit, in: store)
          let destination = try await store.encryptedSpaceChildren(
            checked, context: permit.context, sessionEpoch: permit.id, requireCompleteResponse: true
          ) { try self.requireImage(permit, in: store) }
          // A slow destination listing can outlive the source files it was
          // requested for. Make the last observation after the network wait.
          let current = try await cameraScan(
            profile.source, review: review, account: account, process: process, clock: clock,
            permit: permit, in: store)
          let pages: EncryptedCameraBackupPlan.ReviewPages
          if let retained {
            pages = retained
          } else if let prior {
            pages = try EncryptedCameraBackupPlan.ReviewPages(
              previous: prior, current: current, selection: selection)
          } else {
            throw EncryptedCameraBackupPlan.Failure.invalidScan
          }
          var currentPage = page ?? 0
          // Automatic scans look beyond previously uploaded pages. Manual review
          // still displays exactly the requested page and its skipped counts.
          var occupiedNames = Set(destination.map { Data($0.encodedName.lowercased().utf8) })
          var names: [String] = []
          var uploadable: [EncryptedCameraBackupPlan.File] = []
          var uniqueCandidates: [EncryptedCameraBackupPlan.File] = []
          var reservedCount = 0
          var occupied = 0
          let storage = try requireCameraSetup(review, permit: permit, in: store)
          let canCreate = EncryptedCameraCreateClient(account: account).canCreate(in: checked)
          while true {
            try requireImage(permit, in: store)
            for file in try pages.files(on: currentPage, checking: current) {
              guard let name = file.path.first else { continue }
              let encoded = try await active.owner.encodeName(name, scope: active.scope)
              try requireImage(permit, in: store)
              if occupiedNames.insert(Data(encoded.lowercased().utf8)).inserted {
                if let saved = review.saved, try storage.hasCameraUpload(saved.uploadID(for: file))
                {
                  reservedCount += 1
                  continue
                }
                names.append(name)
                if review.saved?.canPrepareUpload == true {
                  if canCreate, (1...EncryptedCameraSelection.maximumBytes).contains(file.size),
                    encoded.utf8.count <= 255
                  {
                    uploadable.append(file)
                  }
                  if (try? EncryptedCameraUniqueName(file: file)) != nil {
                    uniqueCandidates.append(file)
                  }
                }
              } else {
                occupied += 1
              }
            }
            if watchID == nil || !uniqueCandidates.isEmpty || currentPage + 1 >= pages.count {
              break
            }
            names.removeAll()
            uploadable.removeAll()
            currentPage += 1
            await Task.yield()
          }
          _ = try requireCameraSetup(review, permit: permit, in: store)
          cameraReview?.id = UUID()
          cameraReview?.uploadable = uploadable
          cameraReview?.uniqueCandidates = uniqueCandidates
          cameraReview?.reservedCount = reservedCount
          cameraReview?.result = .candidates(
            names, occupied: occupied, page: currentPage, pages: pages, clock: clock)
        } catch {
          if canUseImage(permit, in: store), cameraReview?.id == id {
            cameraReview?.comparisonFailed(error)
          }
        }
      }
    }

    func uploadCameraFile(
      _ file: EncryptedCameraBackupPlan.File, presentation: UUID, reviewID: UUID, in store: AppStore
    ) {
      startCameraDelivery(file: file, presentation: presentation, reviewID: reviewID, in: store)
    }

    func backUpCameraPage(_ presentation: UUID, reviewID: UUID, in store: AppStore) {
      startCameraDelivery(file: nil, presentation: presentation, reviewID: reviewID, in: store)
    }

    func cancelCameraDelivery(_ presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        case .uploading? = cameraReview?.result, let review = cameraReview, review.watchID == nil
      else { return }
      cameraWork?.cancel()
      cameraReview?.id = UUID()
      cameraReview?.result = .backupStopped(review.uploadedCount)
    }

    private func startCameraDelivery(
      file: EncryptedCameraBackupPlan.File?, presentation: UUID, reviewID: UUID, in store: AppStore,
      watchID: UUID? = nil
    ) {
      if file == nil && cameraReview?.photosSelected == true {
        startPhotoDelivery(presentation, reviewID: reviewID, in: store, watchID: watchID)
        return
      }
      guard cameraReview?.watchID == watchID, !store.isUITest,
        let permit = admitted(presentation, in: store),
        canUseImage(permit, in: store),
        let active = session, var review = cameraReview, review.id == reviewID,
        allowsCameraWork(watchID),
        case .candidates(_, _, let page, let pages, let clock) = review.result,
        let saved = review.saved, saved.canPrepareUpload,
        let source = review.sources.first(where: { $0.id == review.sourceID }),
        let directory = cameraRoute.last,
        let account = try? store.folderBackupsAccount(permit.context)
      else { return }
      let client = EncryptedCameraCreateClient(account: account)
      let files: [EncryptedCameraBackupPlan.File]
      if let file {
        guard review.uploadable.contains(file), client.canCreate(in: directory) else { return }
        files = [file]
      } else {
        guard !review.uniqueCandidates.isEmpty else { return }
        files = review.uniqueCandidates
      }
      let admission = CameraDelivery(
        page: page, pages: pages, clock: clock, route: cameraRoute,
        account: account, source: source.source, setup: saved,
        profileRevision: review.profileRevision)
      guard let label = files.first?.path.first else { return }
      review.result = .uploading(label)
      review.uploadable = []
      review.uniqueCandidates = []
      review.uploadedCount = 0
      review.submission = .notStarted
      cameraReview = review
      let confirmedReview = review
      let run = cameraAutomation.runID
      cameraWork = Task { @MainActor in
        defer { finishCameraWork(permit, run: run) }
        do {
          for candidate in files {
            try requireCameraUpload(confirmedReview, permit: permit, in: store)
            guard let label = candidate.path.first else { throw CancellationError() }
            cameraReview?.result = .uploading(label)
            cameraReview?.submission = .notStarted
            let unique = file == nil ? try EncryptedCameraUniqueName(file: candidate) : nil
            try await deliverCameraFile(
              candidate, unique: unique, admission: admission, review: confirmedReview,
              client: client, session: active, permit: permit, in: store)
          }
          try requireCameraUpload(confirmedReview, permit: permit, in: store)
          let count = cameraReview?.uploadedCount ?? 0
          cameraReview?.result = file == nil ? .backupFinished(count) : .uploaded
        } catch {
          if canUseImage(permit, in: store), cameraReview?.id == reviewID {
            let count = cameraReview?.uploadedCount ?? 0
            cameraReview?.result = file == nil ? .backupStopped(count) : .uploadFailed
          }
        }
      }
    }

    private struct CameraDelivery: Sendable {
      let page: Int
      let pages: EncryptedCameraBackupPlan.ReviewPages
      let clock: ContinuousClock.Instant
      let route: [EncryptedDirectory]
      let account: CloudAccount
      let source: FolderBackupSource
      let setup: EncryptedCameraBackupPlan.Setup
      let profileRevision: UUID?

      nonisolated func openOriginal(_ checked: EncryptedCameraSelection) throws -> FileHandle {
        try source.openEncryptedCameraOriginal(
          checked, account: account, setup: setup, profileRevision: profileRevision)
      }
    }

    private func deliverCameraFile(
      _ file: EncryptedCameraBackupPlan.File, unique: EncryptedCameraUniqueName?,
      admission job: CameraDelivery, review: VaultCameraBackupReview,
      client: EncryptedCameraCreateClient, session active: Session, permit: Admission,
      in store: AppStore
    ) async throws {
      let current = try await cameraScan(
        job.source, review: review, account: job.account, process: job.pages.processEpoch,
        clock: job.clock, permit: permit, in: store)
      let checked = try job.pages.confirm(file.id, on: job.page, checking: current)
      guard checked.file == file, let name = checked.file.path.first else {
        throw EncryptedCameraBackupPlan.Failure.changedSelection
      }
      let storage = try requireCameraSetup(review, permit: permit, in: store)
      let receiptID = job.setup.uploadID(for: file)
      if unique != nil, try storage.hasCameraUpload(receiptID) {
        throw EncryptedCameraCreateError.reviewRequired
      }
      let before = try await recheckWriteRoute(
        job.route, session: active, permit: permit, in: store)
      guard checked.matchesDestination(before), unique != nil || client.canCreate(in: before) else {
        throw EncryptedCameraCreateError.unsupportedDestination
      }
      let original = try await store.network { try job.openOriginal(checked) }
      defer { try? original.close() }
      let requireSession: @Sendable () async throws -> Void = {
        try await self.requireCameraUpload(review, permit: permit, in: store)
      }
      let requireOriginal: @Sendable () async throws -> Void = {
        try await self.requireCameraUploadSource(review, permit: permit, in: store)
        let fresh = try job.openOriginal(checked)
        try fresh.close()
      }
      try await VaultCameraCiphertext.withStage(
        for: checked, original: original, owner: active.owner, scope: active.scope,
        requireCurrent: { try self.requireCameraUploadSource(review, permit: permit, in: store) },
        deliver: { stage in
          try original.close()
          let access = try await store.credential(permit.context.account)
          let destination = try await recheckWriteRoute(
            job.route, session: active, permit: permit, in: store)
          if let unique {
            let assertion = cameraContinuation
            defer { assertion.finish() }
            let submitted = try await client.createUnique(
              checked, name: unique, in: destination, stage: stage, credential: access,
              encode: { try await active.owner.encodeName($0, scope: active.scope) },
              requireSession: requireSession, requireOriginal: requireOriginal,
              reserve: { receipt in
                try self.reserveCameraDelivery(
                  receipt, id: receiptID, assertion: assertion, review: review, permit: permit,
                  in: store)
              })
            try requireCameraUploadSource(review, permit: permit, in: store)
            try storage.confirmIndexedCameraUpload(submitted, id: receiptID)
          } else {
            let encoded = try await active.owner.encodeName(name, scope: active.scope)
            try await client.create(
              checked, in: destination, encodedName: encoded, stage: stage, credential: access,
              requireSession: requireSession, requireOriginal: requireOriginal,
              start: {
                try self.requireCameraUpload(review, permit: permit, in: store)
                self.cameraReview?.submission = .unverified(nil)
              })
          }
          try requireCameraUpload(review, permit: permit, in: store)
          recordCameraVerification()
        })
    }

    private func recordCameraVerification() {
      guard var review = cameraReview else { return }
      review.uploadedCount += 1
      review.submission = .none
      cameraReview = review
    }

    private func reserveCameraDelivery(
      _ receipt: EncryptedCameraUploadReceipt, id: EncryptedCameraUploadID,
      assertion: VaultCameraContinuation, review: VaultCameraBackupReview, permit: Admission,
      in store: AppStore
    ) throws {
      guard assertion === cameraContinuation else { throw CancellationError() }
      try requireCameraUpload(review, permit: permit, in: store)
      let storage = try requireCameraSetup(review, permit: permit, in: store)
      if review.finishCurrentUpload, let pending = cameraWork {
        try assertion.begin(
          eligible: { [weak store] in
            guard let store else { return false }
            return store.appLock.accepts(permit.lock)
              && store.searchContextIsCurrent(permit.context)
              && store.appLock.confirmedSettings?.enabled == false
              && !store.appLock.settingsChangeInProgress
              && UIApplication.shared.isProtectedDataAvailable
          }, cancel: { pending.cancel() })
      }
      // Stay on the main actor from the final check through reservation and task start.
      try requireCameraUpload(review, permit: permit, in: store)
      try storage.reserveCameraUpload(receipt, id: id)
      cameraReview?.submission = .unverified(receipt.nonce)
      try storage.ensureUploadIndexed(receipt, id: id)
    }

    private func requireCameraUpload(
      _ review: VaultCameraBackupReview, permit: Admission, in store: AppStore
    ) throws {
      try requireImage(permit, in: store)
      if review.photosSelected {
        guard PhotoBackupMetadataServices.live.status() == .full else {
          throw PhotoBackupReviewError.permission
        }
      }
      guard cameraAutomation.runID == nil || automaticCameraIsCurrent,
        cameraReview?.id == review.id, case .uploading? = cameraReview?.result
      else {
        throw CancellationError()
      }
    }

    private func requireCameraUploadSource(
      _ review: VaultCameraBackupReview, permit: Admission, in store: AppStore
    ) throws {
      try requireCameraUpload(review, permit: permit, in: store)
      _ = try requireCameraSetup(review, permit: permit, in: store)
    }

    private func cameraScan(
      _ source: FolderBackupSource, review: VaultCameraBackupReview, account: CloudAccount,
      process: UUID, clock: ContinuousClock.Instant, permit: Admission, in store: AppStore
    ) async throws -> EncryptedCameraBackupPlan.Scan {
      _ = try requireCameraSetup(review, permit: permit, in: store)
      guard let selection = review.selection, let saved = review.saved else {
        throw FolderBackupProfileError.changed
      }
      let revision = review.profileRevision
      let files = try await store.network {
        try source.encryptedCameraObservations(
          account: account, setup: saved, profileRevision: revision)
      }
      _ = try requireCameraSetup(review, permit: permit, in: store)
      let elapsed = clock.duration(to: .now).components
      return try EncryptedCameraBackupPlan.Scan(
        selection: selection, processEpoch: process,
        elapsedMilliseconds: elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000,
        observedAt: .now, files: files)
    }

    func closeCameraReview(_ presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), case .cameraBackupReview = phase else {
        return
      }
      let refresh: Bool
      switch cameraReview?.result {
      case .uploaded?, .uploadFailed?, .backupFinished?, .backupStopped?: refresh = true
      default: refresh = false
      }
      cameraReview = nil
      if refresh, operation == nil, canUseImage(permit, in: store) {
        move(to: directories, permit: permit, in: store)
        return
      }
      operation?.cancel()
      phase = .directory(folderRows.map(\.row), nested: directories.count > 1)
      startAutomaticCamera(permit, in: store)
    }
  }

  extension EncryptedSpaceBrowser {
    private func downloadProgress(
      for permit: Admission, in store: AppStore, then next: VaultFileActivity
    ) -> @Sendable (Int64, Int64) async throws -> Void {
      { received, total in
        try await MainActor.run {
          try self.requireImage(permit, in: store)
          guard case .loading = self.phase, total > 0 else { throw CancellationError() }
          self.fileActivity = received < total ? .receiving(received, total) : next
        }
      }
    }

    func exportVaultFile(
      _ row: UUID, to target: VaultFileExport.Destination, presentation: UUID,
      ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard !store.isUITest, imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), !permit.offlineOnly, let active = session,
        case .directory = phase, operation == nil, locationChange == nil, copySelection == nil,
        snapshotProgress == nil, let directory = directories.last,
        let item = folderRows.first(where: { $0.row.id == row }), item.row.canExport,
        let download = try? EncryptedVaultDownload(
          entry: item.entry, in: directory, sessionEpoch: permit.id)
      else { return }
      let route = directories
      let source = item.entry
      guard let expectedETag = source.strongETag else { return }
      if case .cloud(let destination) = target {
        guard store.allowsVaultCloudCopy, destination.folder.scope.scene == ownerScene,
          store.scanDestinationIsCurrent(destination.folder.target, choice: destination.folder)
        else { return }
      }
      let label = item.row.name
      fileActivity = .saving
      phase = .loading
      copyResult = nil
      locationResult = nil
      exportResult = nil
      operation = Task { @MainActor in
        defer { finish(permit) }
        let outcome: VaultFileExport.Outcome
        do {
          let account = try store.folderBackupsAccount(permit.context)
          let credential = try await store.credential(permit.context.account)
          _ = try await recheckWriteRoute(route, session: active, permit: permit, in: store)
          let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
          let destination = try storage.vaultDownloadDirectory()
          try await VaultFileExport.save(
            download, name: label, to: target,
            directory: destination, proof: active.proof.opaqueProof,
            account: account, credential: credential, owner: active.owner, scope: active.scope,
            requireSession: {
              try await MainActor.run {
                try self.requireImage(permit, in: store)
                if case .cloud(let destination) = target {
                  guard store.allowsVaultCloudCopy, destination.folder.scope.scene == ownerScene,
                    store.scanDestinationIsCurrent(
                      destination.folder.target, choice: destination.folder)
                  else { throw CancellationError() }
                }
              }
            },
            progress: downloadProgress(for: permit, in: store, then: .saving),
            recheck: {
              let current = try await self.recheckWriteRoute(
                route, session: active, permit: permit, in: store)
              let entries = try await store.encryptedSpaceChildren(
                current, context: permit.context,
                sessionEpoch: permit.id, requireCompleteResponse: true
              ) {
                try self.requireImage(permit, in: store)
              }
              guard
                entries.contains(where: { candidate in
                  candidate.id == source.id && candidate.folder == nil
                    && candidate.encodedName.utf8.elementsEqual(source.encodedName.utf8)
                    && candidate.ciphertextBytes == source.ciphertextBytes
                    && candidate.strongETag?.utf8.elementsEqual(expectedETag.utf8) == true
                })
              else { throw EncryptedSpaceProofError.staleLocator }
            })
          switch target {
          case .files: outcome = .saved
          case .cloud: outcome = .cloudCopy
          }
        } catch OCNoteExportError.destinationExists {
          outcome = .occupied
        } catch OCNoteExportError.publishUncertain {
          outcome = .uncertain
        } catch OCNoteExportError.cleanupFailed {
          outcome = .uncertain
        } catch {
          outcome = .failed
        }
        guard canUseImage(permit, in: store) else { return }
        exportResult = outcome
        phase = .directory(folderRows.map(\.row), nested: directories.count > 1)
      }
    }
  }

  extension EncryptedSpaceBrowser {
    func openVaultTransfers(
      _ presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard !store.isUITest, imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), !permit.offlineOnly, session != nil,
        operation == nil, locationChange == nil, copySelection == nil, snapshotProgress == nil
      else { return }
      let mode: VaultTransferReview.Mode
      switch phase {
      case .directory:
        mode = .folder
      case .cameraBackupReview:
        guard let cameraReview, !cameraReview.busy else { return }
        mode = .cameraRecovery(cameraReview.submission.receipt)
      case .documentScan:
        guard let scan = vaultScan, scan.status == .reviewRequired,
          let receipt = scan.recoveryReceipt
        else { return }
        mode = .scanRecovery(receipt)
      default: return
      }
      let review = VaultTransferReview(mode: mode)
      transferReview = review
      phase = .vaultTransfers
      vaultTransfer(.reload, reviewID: review.id, presentation: presentation, in: store)
    }

    func closeVaultTransfers(_ presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        case .vaultTransfers = phase, let review = transferReview, operation == nil
      else { return }
      fileActivity = nil
      transferReview = nil
      switch review.mode {
      case .folder:
        move(to: directories, permit: permit, in: store)
      case .cameraRecovery:
        phase = .cameraBackupReview
      case .scanRecovery:
        phase = .documentScan
      }
    }

    func vaultTransfer(
      _ action: VaultTransferReview.Action, reviewID: UUID, presentation: UUID, in store: AppStore
    ) {
      guard !store.isUITest, let permit = admitted(presentation, in: store), !permit.offlineOnly,
        canUseImage(permit, in: store), let active = session, case .vaultTransfers = phase,
        let review = transferReview, review.id == reviewID, !review.busy,
        review.mode.permits(action), let directory = directories.last, operation == nil
      else { return }
      let route = directories
      transferReview?.begin(action)
      operation = Task { @MainActor in
        defer { finish(permit) }
        let current: @MainActor @Sendable () throws -> Void = {
          try self.requireImage(permit, in: store)
          guard self.transferReview?.id == reviewID, case .vaultTransfers = self.phase else {
            throw CancellationError()
          }
          if case .prepareCloud(let request) = action {
            guard store.allowsVaultCloudCopy, request.folder.scope.scene == permit.imageScene?.id,
              store.scanDestinationIsCurrent(request.folder.target, choice: request.folder)
            else { throw CancellationError() }
          }
        }
        do {
          try current()
          let controller = VaultFileTransfers(
            account: try store.folderBackupsAccount(permit.context),
            storage: try AccountStorage().offlineVaultFileStore(account: permit.context.account),
            directory: directory, proof: active.proof.opaqueProof,
            owner: active.owner, scope: active.scope, current: current,
            access: {
              try current()
              return try await store.credential(permit.context.account)
            },
            freshDirectory: {
              try current()
              return try await self.recheckWriteRoute(
                route, session: active, permit: permit, in: store)
            })
          let next = try await controller.run(action, review: review)
          try current()
          if case .verify(let id) = action, next.notice == .verified {
            switch review.mode {
            case .scanRecovery(let expected) where expected == id:
              vaultScan?.status = .saved
            case .cameraRecovery(let preferred?) where preferred == id:
              if let count = cameraReview?.uploadedCount {
                cameraReview?.uploadedCount = count + 1
                cameraReview?.submission = .none
                cameraReview?.result = .backupFinished(count + 1)
              }
            default: break
            }
          }
          transferReview = next
        } catch {
          guard canUseImage(permit, in: store), transferReview?.id == reviewID else { return }
          var failed = VaultTransferReview(mode: review.mode)
          failed.notice = .unavailable
          transferReview = failed
        }
      }
    }
  }

  extension EncryptedSpaceBrowser {
    var canBrowseLocation: Bool { locationChange?.browsing ?? true }

    func canEnterDestination(_ row: UUID, selection: UUID) -> Bool {
      guard let change = locationChange, change.id == selection,
        let folder = folderRows.first(where: { $0.row.id == row })?.directory
      else { return false }
      return change.permits(folder)
    }

    var canReviewLocation: Bool {
      guard let current = directories.last else { return false }
      return locationChange?.canReview(in: current) == true
    }

    func canTrash(_ row: Row) -> Bool {
      guard row.canRelocate, !row.draftAvailable, !row.onlineTextDraftAvailable, session != nil,
        locationChange == nil,
        copySelection == nil, snapshotProgress == nil
      else { return false }
      let trash = EncryptedVaultTrash.folderName
      return directoryNames.first != trash && !(directoryNames.isEmpty && row.name == trash)
    }

    func startLocationChange(
      _ kind: VaultLocationChange.Kind, row: UUID? = nil, presentation: UUID,
      ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard !store.isUITest, imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), !permit.offlineOnly,
        case .directory = phase, operation == nil, session != nil, copySelection == nil,
        locationChange == nil, !directories.isEmpty, snapshotProgress == nil
      else { return }
      let selected = folderRows.first { $0.row.id == row }
      guard kind == .newFolder ? row == nil : selected?.row.canRelocate == true,
        selected?.row.draftAvailable != true, selected?.row.onlineTextDraftAvailable != true
      else { return }
      if kind == .trash {
        guard let selected, canTrash(selected.row) else { return }
      }
      resetDirectoryPage(presentation, in: store)
      exportResult = nil
      locationResult = nil
      copyResult = nil
      locationChange = VaultLocationChange(
        kind: kind, original: selected?.row.name ?? "",
        entry: selected?.entry, sourceRoute: directories, path: copyPath)
      if kind == .trash, let current = directories.last {
        locationChange?.prepare(in: current, epoch: permit.id)
      }
    }

    func editLocation(_ text: String, id: UUID, presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        case .directory = phase, operation == nil, locationChange?.id == id
      else { return }
      locationChange?.edit(text)
    }

    func cancelLocationChange(_ id: UUID, presentation: UUID, in store: AppStore) {
      guard locationChange?.id == id, operation == nil else { return }
      locationChange = nil
      resetDirectoryPage(presentation, in: store)
    }

    func reviewLocationChange(_ id: UUID, presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        !permit.offlineOnly, case .directory = phase, operation == nil,
        locationChange?.id == id, let destination = directories.last
      else { return }
      locationChange?.prepare(in: destination, epoch: permit.id)
    }

    func applyLocationChange(_ id: UUID, presentation: UUID, in store: AppStore) {
      guard !store.isUITest, let permit = admitted(presentation, in: store),
        canUseImage(permit, in: store), !permit.offlineOnly, case .directory = phase,
        let active = session, operation == nil, let change = locationChange,
        let review = change.review, review.id == id, let current = directories.last,
        review.accepts(current)
      else { return }
      let route = directories
      locationChange = nil
      fileActivity =
        switch change.kind {
        case .newFolder: .creatingFolder
        case .rename: .renaming
        case .move, .trash: .moving
        }
      phase = .loading
      offlineStatusTask?.cancel()
      offlineStatusRequest = UUID()
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let account = try store.folderBackupsAccount(permit.context)
          let access = try await store.credential(permit.context.account)
          try requireImage(permit, in: store)
          let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
          try await review.submit(
            account: account, credential: access, epoch: permit.id,
            owner: active.owner, scope: active.scope,
            requireSession: { try await self.requireImage(permit, in: store) },
            recheckRoot: {
              try await self.recheckWriteRoute(
                [active.root], session: active, permit: permit, in: store)
            },
            recheckSource: {
              try await self.recheckWriteRoute(
                change.sourceRoute, session: active, permit: permit, in: store)
            },
            recheckDestination: {
              try await self.recheckWriteRoute(route, session: active, permit: permit, in: store)
            },
            reserve: {
              try await MainActor.run {
                try self.requireImage(permit, in: store)
                if let entry = change.entry, entry.folder == nil,
                  try storage.hasAnyDraft(for: entry)
                {
                  throw VaultLocationChange.Blocker.savedDraft
                }
                try storage.reserveCameraUpload(
                  review.receipt, id: review.receiptID, createIfNeeded: true)
              }
            })
          try requireImage(permit, in: store)
          try storage.verifyCameraUpload(review.receipt, id: review.receiptID)
          locationResult = change.kind == .trash ? .trashed : .saved
        } catch {
          guard canUseImage(permit, in: store) else { return }
          let storage = try? AccountStorage().offlineVaultFileStore(account: permit.context.account)
          let reserved = try? storage?.hasCameraUpload(review.receiptID)
          if error is VaultLocationChange.Blocker {
            locationResult = .draftBlocked
          } else if reserved != false {
            locationResult = .uncertain
          } else if (error as? EncryptedVaultFolderMutationError) == .occupied {
            locationResult = .occupied
          } else {
            locationResult = .failed
          }
        }
        do {
          try await browse(route, permit: permit, in: store)
        } catch {
          await failBrowse(permit, in: store)
        }
      }
    }
  }
  extension EncryptedSpaceBrowser {
    struct CopySelection {
      let id = UUID()
      let name: String
      let file: EncryptedVaultDownload
      let source: [EncryptedDirectory]
      var review: CopyReview?
    }

    struct CopyReview {
      let id = UUID()
      let target: EncryptedVaultCopy
    }

    enum CopyResult { case saved, failed, unconfirmed }

    var copyPath: String { "/" + directoryNames.joined(separator: "/") }

    func selectCopy(
      _ row: UUID, presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard !store.isUITest, imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), !permit.offlineOnly,
        case .directory = phase, session != nil, operation == nil, copySelection == nil,
        locationChange == nil,
        let item = folderRows.first(where: { $0.row.id == row }),
        let file = item.entry.onlineTransfer, item.row.canCopy
      else { return }
      resetDirectoryPage(presentation, in: store)
      copyResult = nil
      exportResult = nil
      locationResult = nil
      copySelection = CopySelection(name: item.row.name, file: file, source: directories)
    }

    func cancelCopy(_ id: UUID, presentation: UUID, in store: AppStore) {
      guard copySelection?.id == id, operation == nil else { return }
      copySelection = nil
      resetDirectoryPage(presentation, in: store)
    }

    func reviewCopy(_ id: UUID, presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        !permit.offlineOnly, case .directory = phase, operation == nil,
        let selection = copySelection, selection.id == id, selection.review == nil,
        let from = selection.source.last, let to = directories.last
      else { return }
      do {
        let target = try EncryptedVaultCopy(
          original: selection.file, label: selection.name, from: from, to: to,
          account: store.folderBackupsAccount(permit.context), sessionEpoch: permit.id,
          operationID: selection.id)
        copySelection?.review = CopyReview(target: target)
      } catch {
        cancelCopy(id, presentation: presentation, in: store)
        copyResult = .failed
      }
    }

    func applyCopy(_ reviewID: UUID, presentation: UUID, in store: AppStore) {
      guard !store.isUITest, let permit = admitted(presentation, in: store),
        canUseImage(permit, in: store), !permit.offlineOnly, case .directory = phase,
        let active = session, operation == nil, let selection = copySelection,
        let review = selection.review, review.id == reviewID, let current = directories.last,
        review.target.matchesDestination(current)
      else { return }
      let route = directories
      copySelection = nil
      fileActivity = .copying
      phase = .loading
      offlineStatusTask?.cancel()
      offlineStatusRequest = UUID()
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let account = try store.folderBackupsAccount(permit.context)
          let from = try await recheckWriteRoute(
            selection.source, session: active, permit: permit, in: store)
          guard review.target.matchesSource(from) else { throw CancellationError() }
          let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
          let transfer = try VaultDownloadLease(
            directory: storage.vaultDownloadDirectory(),
            key: selection.file.checkpointKey(proof: active.proof.opaqueProof))
          defer { transfer.release() }
          let stage = transfer.result
          let credential = try await store.credential(permit.context.account)
          try await selection.file.receive(
            to: stage, checkpoint: transfer.checkpoint, account: account, credential: credential,
            progress: downloadProgress(for: permit, in: store, then: .copying),
            requireSession: { try await self.requireImage(permit, in: store) })
          defer { try? FileManager.default.removeItem(at: stage) }
          try requireImage(permit, in: store)
          let access = try await store.credential(permit.context.account)
          let to = try await recheckWriteRoute(
            route, session: active, permit: permit, in: store)
          let receipt = try await EncryptedVaultCopyClient(account: account).copy(
            review.target, in: to, ciphertext: stage, credential: access,
            authenticate: { url, size in
              let reader = try await VaultFileExport.authenticatedReader(
                url, length: size, owner: active.owner, scope: active.scope)
              try reader.close()
            },
            encode: { try await active.owner.encodeName($0, scope: active.scope) },
            requireSession: { try await self.requireImage(permit, in: store) },
            recheckOriginal: {
              try await self.recheckWriteRoute(
                selection.source, session: active, permit: permit, in: store)
            },
            reserve: { reservation in
              let parent = try await self.recheckWriteRoute(
                route, session: active, permit: permit, in: store)
              guard review.target.matchesDestination(parent) else { throw CancellationError() }
              try await self.reserveCopy(review, receipt: reservation, permit: permit, in: store)
            })
          try requireImage(permit, in: store)
          try storage.confirmIndexedCameraUpload(receipt, id: review.target.receiptID)
          copyResult = .saved
        } catch {
          guard canUseImage(permit, in: store) else { return }
          let storage = try? AccountStorage().offlineVaultFileStore(account: permit.context.account)
          let reserved = try? storage?.hasCameraUpload(review.target.receiptID)
          copyResult = reserved == false ? .failed : .unconfirmed
        }
        do {
          try await browse(route, permit: permit, in: store)
        } catch {
          await failBrowse(permit, in: store)
        }
      }
    }

    private func reserveCopy(
      _ review: CopyReview, receipt: EncryptedCameraUploadReceipt, permit: Admission,
      in store: AppStore
    ) throws {
      try requireImage(permit, in: store)
      guard !permit.offlineOnly, case .loading = phase, let destination = directories.last,
        review.target.matchesDestination(destination)
      else { throw CancellationError() }
      let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
      try storage.reserveCameraUpload(
        receipt, id: review.target.receiptID, createIfNeeded: true)
      try storage.ensureUploadIndexed(receipt, id: review.target.receiptID)
    }
  }
  extension EncryptedSpaceBrowser {
    struct VaultScanState {
      enum Failure: Equatable {
        case preflight, limit, encoding, stopped

        init(_ error: any Error) {
          switch error as? ScanEncodingError {
          case .pixelBudget, .outputTooLarge, .imageTooLarge: self = .limit
          case .pageUnavailable, .unsupportedImage, .encoding: self = .encoding
          default: self = .preflight
          }
        }
      }

      enum Status: Equatable {
        case capturing, uploading, stopping, saved
        case failed(Failure)
        case reviewRequired

        var canReviewCapture: Bool {
          switch self {
          case .capturing, .failed: true
          default: false
          }
        }

        var dropsCapture: Bool { self == .saved || self == .reviewRequired }

        static func failed(_ error: any Error, reservationExists: Bool?) -> Self {
          reservationExists == false ? .failed(.init(error)) : .reviewRequired
        }

        static func stopped(reserved: Bool) -> Self {
          reserved ? .reviewRequired : .failed(.stopped)
        }
      }

      let id = UUID()
      let directory: EncryptedDirectory
      let returnsToEditor: Bool
      var status: Status = .capturing
      var recoveryReceipt: UUID?
    }

    func canOpenVaultScan(
      _ presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) -> Bool {
      guard !store.isUITest, imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), !permit.offlineOnly,
        session != nil, operation == nil, copySelection == nil, locationChange == nil,
        biometricPrompt == nil,
        !directories.isEmpty
      else { return false }
      switch phase {
      case .directory: return true
      case .editing:
        // A system camera prompt can retire the unlocked scene.
        return textEditor?.busy == false && textEditor?.isSnapshot == false
          && textEditor?.hasEdits == false
      default: return false
      }
    }

    func openVaultScan(
      _ presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard canOpenVaultScan(presentation, ownerScene: ownerScene, in: store),
        let directory = directories.last
      else { return }
      let returnsToEditor: Bool
      if case .editing = phase { returnsToEditor = true } else { returnsToEditor = false }
      vaultScan = VaultScanState(directory: directory, returnsToEditor: returnsToEditor)
      phase = .documentScan
    }

    func reviewVaultScan(
      label: String, format: ScanFormat, scanID: UUID, presentation: UUID, in store: AppStore
    ) -> VaultScanReview? {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        case .documentScan = phase, let scan = vaultScan, scan.id == scanID,
        scan.status.canReviewCapture, operation == nil,
        let account = try? store.folderBackupsAccount(permit.context),
        let target = try? EncryptedVaultScanProposal(
          label: label, captureID: scanID, directory: scan.directory, account: account)
      else { return nil }
      return VaultScanReview(target: target, format: format)
    }

    func uploadVaultScan(
      _ approved: VaultScanReview, capture: VaultScanCapture, presentation: UUID, in store: AppStore
    ) {
      guard !store.isUITest, let permit = admitted(presentation, in: store),
        canUseImage(permit, in: store), !permit.offlineOnly,
        case .documentScan = phase, let scan = vaultScan,
        scan.id == approved.target.captureID, scan.status.canReviewCapture, operation == nil,
        let active = session, approved.target.matchesDestination(scan.directory),
        let account = try? store.folderBackupsAccount(permit.context)
      else { return }
      let route = directories
      vaultScan?.status = .uploading
      operation = Task { @MainActor in
        defer {
          if vaultScan?.id == scan.id, vaultScan?.status == .stopping {
            vaultScan?.status = .stopped(reserved: vaultScan?.recoveryReceipt != nil)
          }
          finish(permit)
        }
        do {
          let parent = try await recheckWriteRoute(
            route, session: active, permit: permit, in: store)
          guard approved.target.matchesDestination(parent) else {
            throw EncryptedSpaceProofError.staleLocator
          }
          var encoded = try await ScanEncoder.encode(
            format: approved.format, pageCount: capture.pageCount,
            maximumBytes: EncryptedVaultScanProposal.maximumPlaintextBytes, pageAt: capture.pageAt,
            checkAdmission: { try self.requireVaultScanUpload(approved, permit: permit, in: store) }
          )
          let receipt = try await VaultScanCiphertext.withStage(
            &encoded, owner: active.owner, scope: active.scope,
            requireCurrent: {
              try self.requireVaultScanUpload(approved, permit: permit, in: store)
            },
            deliver: { file, count in
              let access = try await store.credential(permit.context.account)
              let destination = try await self.recheckWriteRoute(
                route, session: active, permit: permit, in: store)
              return try await EncryptedVaultScanCreateClient(account: account).create(
                approved.target, in: destination, ciphertext: file, plaintextBytes: count,
                credential: access,
                encode: { try await active.owner.encodeName($0, scope: active.scope) },
                requireSession: {
                  try await self.requireVaultScanUpload(approved, permit: permit, in: store)
                },
                reserve: {
                  try self.reserveVaultScan(approved, receipt: $0, permit: permit, in: store)
                })
            })
          try requireVaultScanUpload(approved, permit: permit, in: store)
          let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
          try storage.confirmIndexedCameraUpload(receipt, id: approved.target.receiptID)
          vaultScan?.status = .saved
        } catch {
          if canUseImage(permit, in: store), vaultScan?.id == scan.id {
            let storage = try? AccountStorage().offlineVaultFileStore(
              account: permit.context.account)
            let reserved = try? storage?.hasCameraUpload(approved.target.receiptID)
            let failure = VaultScanState.Status.failed(error, reservationExists: reserved)
            if failure == .reviewRequired { vaultScan?.recoveryReceipt = approved.target.nonce }
            vaultScan?.status = failure
          }
        }
      }
    }

    private func requireVaultScanUpload(
      _ approved: VaultScanReview, permit: Admission, in store: AppStore
    ) throws {
      try requireImage(permit, in: store)
      guard !permit.offlineOnly, session != nil, case .documentScan = phase,
        let scan = vaultScan, scan.id == approved.target.captureID, scan.status == .uploading,
        approved.target.matchesDestination(scan.directory)
      else { throw CancellationError() }
    }

    private func reserveVaultScan(
      _ approved: VaultScanReview, receipt: EncryptedCameraUploadReceipt,
      permit: Admission, in store: AppStore
    ) throws {
      try requireVaultScanUpload(approved, permit: permit, in: store)
      let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
      try storage.reserveCameraUpload(
        receipt, id: approved.target.receiptID, createIfNeeded: true)
      vaultScan?.recoveryReceipt = receipt.nonce
      try storage.ensureUploadIndexed(receipt, id: approved.target.receiptID)
      scanRefreshPending = true
    }

    func stopVaultScan(_ presentation: UUID, scanID: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        case .documentScan = phase, let scan = vaultScan, scan.id == scanID,
        scan.status == .uploading
      else { return }
      // The transport cannot submit after this state change. A reservation that
      // already exists still requires verification, even after cancellation.
      vaultScan?.status = .stopping
      operation?.cancel()
    }

    func closeVaultScan(_ presentation: UUID, scanID: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        case .documentScan = phase, let scan = vaultScan, scan.id == scanID
      else { return }
      guard scan.status != .stopping, scan.status != .uploading else { return }
      vaultScan = nil
      if scan.returnsToEditor && textEditor != nil {
        operation?.cancel()
        phase = .editing
      } else if scanRefreshPending && operation == nil {
        scanRefreshPending = false
        move(to: directories, permit: permit, in: store)
      } else {
        operation?.cancel()
        phase = .directory(folderRows.map(\.row), nested: directories.count > 1)
      }
    }
  }

  extension EncryptedSpaceBrowser {
    enum SnapshotMessage {
      case saved, removed, empty, unsupported, tooLarge, failed, removalFailed, unavailable
      case enabled, anotherEnabled, enableFailed
    }

    func cancelSnapshot(_ presentation: UUID, in store: AppStore) {
      guard admitted(presentation, in: store) != nil, snapshotProgress != nil else { return }
      operation?.cancel()
    }

    private func resetSnapshot() {
      snapshot = nil
      snapshotListing = nil
      snapshotReady = false
      snapshotProgress = nil
      snapshotMessage = nil
    }

    private func snapshotAccount(_ permit: Admission) -> CloudAccount {
      let account = permit.context.account
      return CloudAccount(id: account.id, server: account.server, displayName: account.displayName)
    }

    private func loadSnapshot(
      _ storage: OfflineVaultFileStore, active: Session, permit: Admission
    ) {
      guard !snapshotReady else { return }
      do {
        let scope = try EncryptedFolderSnapshot.Scope(
          root: active.root, proof: active.proof.opaqueProof, account: snapshotAccount(permit))
        snapshot = try storage.snapshot(in: scope)
        snapshotReady = true
        snapshotMessage = nil
      } catch {
        snapshotMessage = .unavailable
      }
    }

    func manageSnapshot(
      remove: Bool, only row: UUID? = nil, expected: UUID?, page: UUID, presentation: UUID,
      ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard locationChange == nil, imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), operation == nil,
        let active = session, case .directory = phase, snapshotReady,
        snapshot?.generation == expected, offlinePageRevision == page,
        !remove || expected != nil
      else { return }
      let selected: EncryptedFile?
      if let row {
        guard !remove, let entry = folderRows.first(where: { $0.row.id == row }),
          entry.row.canSnapshot, let file = entry.file
        else { return }
        selected = file
      } else {
        selected = nil
      }
      let route = directories
      snapshotMessage = nil
      snapshotProgress = (0, 0)
      operation = Task { @MainActor in
        defer {
          if admission?.id == permit.id { snapshotProgress = nil }
          finish(permit)
        }
        do {
          try requireImage(permit, in: store)
          let scope = try EncryptedFolderSnapshot.Scope(
            root: active.root, proof: active.proof.opaqueProof, account: snapshotAccount(permit))
          let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
          let staged =
            remove ? nil : try storage.beginSnapshotMembers(in: scope, expected: expected)
          var published = false
          defer {
            if let staged { storage.finishSnapshotMembers(staged, in: scope, published: published) }
          }
          let next: EncryptedFolderSnapshot?
          let refreshed: [FolderRow]?
          if let staged {
            let capture = try await captureSnapshot(
              route, only: selected, active: active, permit: permit, staged: staged, in: store)
            next = capture.snapshot
            refreshed = try await directoryRows(
              capture.entries, active: active, permit: permit, in: store)
          } else {
            next = nil
            refreshed = nil
          }
          try requireImage(permit, in: store)
          guard page == offlinePageRevision, case .directory = phase else {
            throw CancellationError()
          }
          try storage.replaceSnapshot(in: scope, expected: expected, with: next, staged: staged)
          published = true
          if let refreshed {
            folderRows = refreshed
            phase = .directory(refreshed.map(\.row), nested: route.count > 1)
          }
          snapshot = next
          snapshotMessage = remove ? .removed : .saved
          resetDirectoryPage(presentation, in: store)
        } catch {
          guard canUseImage(permit, in: store) else { return }
          switch error as? EncryptedFolderSnapshot.Failure {
          case .empty: snapshotMessage = .empty
          case .unsupported: snapshotMessage = .unsupported
          case .tooLarge: snapshotMessage = .tooLarge
          default: snapshotMessage = remove ? .removalFailed : .failed
          }
        }
      }
    }

    private func captureSnapshot(
      _ route: [EncryptedDirectory], only file: EncryptedFile?, active: Session, permit: Admission,
      staged: OfflineVaultFileStore.SnapshotMembers, in store: AppStore
    ) async throws -> (snapshot: EncryptedFolderSnapshot, entries: [EncryptedDirectoryEntry]) {
      guard let selected = route.last else { throw CancellationError() }
      var finalEntries: [EncryptedDirectoryEntry]?
      let snapshot = try await EncryptedFolderSnapshot.capture(
        root: active.root, proof: active.proof.opaqueProof, account: snapshotAccount(permit),
        epoch: permit.id, only: file, generation: staged.generation,
        requireAccess: { try self.requireImage(permit, in: store) },
        resolve: {
          try await self.recheckWriteRoute(route, session: active, permit: permit, in: store)
        },
        list: { directory in
          let entries = try await store.encryptedSpaceChildren(
            directory, context: permit.context, sessionEpoch: permit.id,
            requireCompleteResponse: true
          ) { try self.requireImage(permit, in: store) }
          if directory.sameVaultLocation(as: selected) { finalEntries = entries }
          return entries
        },
        decodeName: { entry in
          let name = try await active.owner.decodeName(entry.encodedName, scope: active.scope)
          try self.requireImage(permit, in: store)
          guard
            entry.folder != nil || TextPreview.supports(name: name) || Self.supportsMedia(name)
          else { throw EncryptedFolderSnapshot.Failure.unsupported }
          return name
        },
        readAuthenticated: { file, directory in
          let ciphertext = try await self.previewCiphertext(
            file, in: directory, retained: nil, permit: permit, store: store, ownerSceneOnly: true)
          try self.requireImage(permit, in: store)
          try await active.owner.withDecodedContent(
            ciphertext.bytes, expectedPlaintextLength: ciphertext.expectedPlaintextBytes,
            scope: active.scope,
            media: ciphertext.expectedPlaintextBytes
              > EncryptedOfflineFileEnvelope.maximumPlaintextBytes
          ) { (_: borrowing VaultContentBytes) in
            // The codec authenticates every block before the snapshot can be published.
          }
          return ciphertext
        }, writeMember: { try staged.write($0, bytes: $1) }, readMember: staged.read,
        progress: { self.snapshotProgress = ($0, $1) })
      guard let finalEntries else { throw EncryptedFolderSnapshot.Failure.changed }
      return (snapshot, finalEntries)
    }

    func browseSnapshot(
      _ presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), let active = session, let snapshot,
        case .directory = phase, operation == nil
      else { return }
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let listing = try await VaultSnapshotListing(
            snapshot: snapshot, requireAccess: { try self.requireImage(permit, in: store) },
            decode: { try await active.owner.decodeName($0, scope: active.scope) })
          try requireImage(permit, in: store)
          snapshotListing = listing
          phase = .savedSnapshot(listing)
        } catch {
          guard canUseImage(permit, in: store) else { return }
          snapshotMessage = .unavailable
          phase = .directory(folderRows.map(\.row), nested: directories.count > 1)
        }
      }
    }

    func closeSnapshot(_ presentation: UUID, in store: AppStore) {
      guard let permit = admitted(presentation, in: store), canUseImage(permit, in: store),
        !permit.offlineOnly, case .savedSnapshot = phase, operation == nil
      else { return }
      snapshotListing = nil
      phase = .directory(folderRows.map(\.row), nested: directories.count > 1)
    }

    /// Snapshot entries never become DAV handles or cloud destinations.
    func previewSnapshot(
      _ id: UUID, presentation: UUID, ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) {
      guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), operation == nil,
        let active = currentReader,
        let snapshot, case .savedSnapshot(let listing) = phase,
        listing.generation == snapshot.generation,
        let row = listing.rows.first(where: { $0.id == id })
      else { return }
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          try requireReader(permit, in: store)
          let ciphertext = try snapshot.content(for: row.entry)
          if Self.isVaultPDF(row.name) {
            let first = try await renderPDFPage(1, from: ciphertext, session: active)
            try requireReader(permit, in: store)
            pdfCiphertext = ciphertext
            phase = .pdfPreview(name: row.name, page: first)
          } else if let format = EncryptedStillImageFormat(fileName: row.name) {
            let image = try await active.owner.withDecodedContent(
              ciphertext.bytes, expectedPlaintextLength: ciphertext.expectedPlaintextBytes,
              scope: active.scope, media: true
            ) { (content: borrowing VaultContentBytes) in
              try VaultStillImage.render(content, format: format)
            }
            try requireReader(permit, in: store)
            phase = .imagePreview(name: row.name, image: image)
          } else {
            let text = try await active.owner.withDecodedContent(
              ciphertext.bytes, expectedPlaintextLength: ciphertext.expectedPlaintextBytes,
              scope: active.scope
            ) { (content: borrowing VaultContentBytes) in
              try content.plainText()
            }
            try requireReader(permit, in: store)
            phase = .preview(name: row.name, content: TextPreview.render(text, name: row.name))
          }
        } catch {
          if permit.offlineOnly, (try? requireReader(permit, in: store)) == nil {
            revoke(permit.id)
            return
          }
          guard canUseImage(permit, in: store) else { return }
          if Self.isVaultPDF(row.name) {
            phase = .pdfPreview(name: row.name, page: nil)
          } else if TextPreview.supports(name: row.name) {
            phase = .preview(name: row.name, content: nil)
          } else {
            phase = .imagePreview(name: row.name, image: nil)
          }
        }
      }
    }

    private static func supportsMedia(_ name: String) -> Bool {
      EncryptedStillImageFormat(fileName: name) != nil || isVaultPDF(name)
    }
  }
  extension EncryptedSpaceBrowser {
    /// This presentation cannot enter an online inventory or construct a writable session.
    func startOffline(in store: AppStore, ownerScene: AppLockSceneState.ID) -> Presentation? {
      guard admission == nil, retirement == nil, !store.isUITest,
        let lock = try? store.appLock.captureAdmission(), let context = store.searchContext(),
        let revision = store.appLock.ownerSceneRevision(ownerScene)
      else { return nil }
      let permit = Admission(
        id: UUID(), context: context, lock: lock, folderParent: nil,
        imageScene: ImageScene(id: ownerScene, revision: revision), offlineOnly: true)
      admission = permit
      do {
        try requireImage(permit, in: store)
        let storage = try AccountStorage().offlineVaultFileStore(account: context.account)
        let approval = try storage.offlineApproval(for: snapshotAccount(permit))
        try requireImage(permit, in: store)
        offlineApproval = approval
        if let approval {
          phase = .offlinePassword(approval.savedAt, rejected: false, failed: false)
        } else {
          phase = .noOfflineSnapshot
        }
      } catch {
        phase = .offlineFailure
      }
      return Presentation(id: permit.id, isFolderInventory: false, offlineOnly: true)
    }

    func allowOfflineUnlock(
      _ presentation: UUID, generation: UUID, page: UUID, ownerScene: AppLockSceneState.ID?,
      in store: AppStore
    ) {
      guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        let permit = admitted(presentation, in: store), !permit.offlineOnly, operation == nil,
        let active = session, let snapshot, snapshot.generation == generation,
        case .directory = phase, offlinePageRevision == page
      else { return }
      snapshotMessage = nil
      snapshotProgress = (0, 0)
      operation = Task { @MainActor in
        defer {
          if admission?.id == permit.id { snapshotProgress = nil }
          finish(permit)
        }
        do {
          let root = try await recheckWriteRoute(
            [active.root], session: active, permit: permit, in: store)
          try requireImage(permit, in: store)
          guard page == offlinePageRevision, case .directory = phase,
            self.snapshot?.generation == generation
          else { throw CancellationError() }
          let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
          let account = snapshotAccount(permit)
          if let saved = try storage.offlineApproval(for: account) {
            snapshotMessage =
              saved.scope == snapshot.scope && saved.generation == generation
              ? .enabled : .anotherEnabled
            return
          }
          try requireImage(permit, in: store)
          _ = try storage.enableOfflineSnapshot(
            snapshot, root: root, proof: active.proof.opaqueProof, account: account)
          snapshotMessage = .enabled
        } catch {
          if canUseImage(permit, in: store) { snapshotMessage = .enableFailed }
        }
      }
    }

    func disableOfflineUnlock(_ id: UUID, in store: AppStore) {
      guard let permit = admitted(id, in: store), permit.offlineOnly,
        canUseImage(permit, in: store),
        let approval = offlineApproval, operation == nil, offlineReader == nil,
        case .offlinePassword = phase
      else { return }
      clearPassword()
      do {
        let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
        try storage.disableOfflineSnapshot(approval, account: snapshotAccount(permit))
        offlineApproval = nil
        phase = .noOfflineSnapshot
      } catch {
        phase = .offlinePassword(approval.savedAt, rejected: false, failed: true)
      }
    }

    private func requireReader(_ permit: Admission, in store: AppStore) throws {
      try requireImage(permit, in: store)
      guard permit.offlineOnly else { return }
      let storage = try AccountStorage().offlineVaultFileStore(account: permit.context.account)
      guard let approval = offlineApproval,
        try storage.offlineApproval(for: snapshotAccount(permit)) == approval
      else { throw CancellationError() }
    }

    func unlockOffline(_ id: UUID, in store: AppStore) {
      guard let permit = admitted(id, in: store), permit.offlineOnly,
        canUseImage(permit, in: store),
        let approval = offlineApproval, case .offlinePassword = phase, operation == nil,
        session == nil, offlineReader == nil, !password.isEmpty,
        let reader = try? VaultSnapshotReader(
          approval: approval, account: snapshotAccount(permit), epoch: permit.id)
      else { return }
      let input = VaultPasswordBuffer(password)
      pendingPassword = input
      clearPassword()
      offlineReader = reader
      phase = .loading
      operation = Task { @MainActor in
        defer {
          if admission?.id == permit.id { pendingPassword = nil }
          finish(permit)
        }
        do {
          let (saved, listing) = try await reader.open(
            password: input, requireAccess: { try self.requireImage(permit, in: store) },
            requireCurrent: { try self.requireReader(permit, in: store) },
            load: {
              let storage = try AccountStorage().offlineVaultFileStore(
                account: permit.context.account)
              return try storage.openOfflineSnapshot(
                approval, account: self.snapshotAccount(permit))
            })
          try requireReader(permit, in: store)
          snapshot = saved
          snapshotListing = listing
          phase = .savedSnapshot(listing)
        } catch {
          await reader.owner.seal()
          guard canUseImage(permit, in: store) else { return }
          offlineReader = nil
          if (error as? VaultCodecError) == .wrongPasswordOrProof {
            phase = .offlinePassword(approval.savedAt, rejected: true, failed: false)
          } else {
            phase = .offlineFailure
          }
        }
      }
    }
  }
#endif
