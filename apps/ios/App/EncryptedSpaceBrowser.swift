#if RAIUN_VAULT_LINKED
  import Combine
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
      var offlineAvailable: Bool? = nil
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
      case markdown([MarkdownPreviewBlock])

      static func supports(name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == "txt"
          || MarkdownPreviewBlock.supports(fileName: name)
      }

      static func render(_ text: String, name: String) -> Self {
        // Keep Markdown parsing bounded during presentation. Larger authenticated
        // text within the codec's existing limit remains readable as plain text.
        if text.utf8.count <= 16 * 1_024 && MarkdownPreviewBlock.supports(fileName: name) {
          return .markdown(MarkdownPreviewBlock.render(text))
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
    }

    private struct Session {
      let owner: VaultCodecOwner
      let scope: VaultCodecScope
      let proof: UnlockProof
      var root: EncryptedDirectory { proof.directory }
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

    @Published private var phase: Phase = .closed
    @Published private var password = ""
    @Published private(set) var directoryPageIndex = 0
    @Published private(set) var offlinePageRevision = UUID()
    @Published private(set) var pdfPageIsChanging = false
    @Published private(set) var offlineStatus: OfflineStatus?
    private var admission: Admission?
    private var locatorRows: [UUID: Locator] = [:]
    private var pendingPassword: VaultPasswordBuffer?
    private var passwordProof: UnlockProof?
    private var session: Session?
    private var directories: [EncryptedDirectory] = []
    private var folderRows: [FolderRow] = []
    private var pdfCiphertext: EncryptedFileCiphertext?
    private var operation: Task<Void, Never>?
    private var offlineStatusTask: Task<Void, Never>?
    private var offlineStatusRequest = UUID()
    private var retirement: Task<Void, Never>?

    func state(for id: UUID, in store: AppStore) -> Phase {
      guard let permit = admitted(id, in: store) else { return .closed }
      switch phase {
      case .imagePreview, .pdfPreview:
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

    func loadInventory(_ id: UUID, in store: AppStore) {
      guard let permit = admitted(id, in: store), session == nil, operation == nil else { return }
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
        revoke()
      }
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
      guard admitted(presentation, in: store) != nil, case .password = phase,
        input.utf8.prefix(4_097).count <= 4_096
      else { return }
      password = input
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
        let folder = folderRows.first(where: { $0.row.id == row })?.directory
      else { return }
      move(to: directories + [folder], permit: permit, in: store)
    }

    func up(_ id: UUID, in store: AppStore) {
      guard let permit = admitted(id, in: store), case .directory = phase, directories.count > 1
      else { return }
      move(to: Array(directories.dropLast()), permit: permit, in: store)
    }

    func preview(
      _ row: UUID, presentation: UUID, in store: AppStore, ownerScene: AppLockSceneState.ID? = nil,
      savedCopy: Bool = false
    ) {
      guard let permit = admitted(presentation, in: store), operation == nil,
        case .directory = phase, let active = session,
        let entry = folderRows.first(where: { $0.row.id == row }), entry.row.canPreview,
        let file = entry.file, let directory = directories.last
      else { return }
      let name = entry.row.name
      let retained: EncryptedFileCiphertext?
      if savedCopy {
        guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store) else { return }
        do {
          let (storage, identity) = try offlineAccess(
            file, in: directory, permit: permit, store: store)
          guard let saved = try storage.read(identity) else {
            offlineStatus = .missing
            return
          }
          try requireImage(permit, in: store)
          retained = saved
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
      if let format = VaultStillImage.Format(fileName: name) {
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
      _ file: EncryptedFile, name: String, format: VaultStillImage.Format,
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
            scope: session.scope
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
          let firstPage = try await renderPDFPage(1, from: ciphertext, session: session)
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
      guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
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
            file, in: directory, permit: permit, store: store)
          if remove {
            offlineStatus = try storage.remove(identity) ? .removed : .missing
            setOfflineAvailability(false, for: row, permit: permit, in: store)
            return
          }
          let ciphertext = try await previewCiphertext(
            file, in: directory, retained: nil, permit: permit, store: store, ownerSceneOnly: true)
          try requireImage(permit, in: store)
          try await active.owner.withDecodedContent(
            ciphertext.bytes, expectedPlaintextLength: ciphertext.expectedPlaintextBytes,
            scope: active.scope
          ) { (_: borrowing VaultContentBytes) in
            // Verify the remote vault authentication before keeping the encrypted bytes.
          }
          try requireImage(permit, in: store)
          try storage.save(ciphertext, for: identity)
          offlineStatus = .saved
          setOfflineAvailability(true, for: row, permit: permit, in: store)
        } catch {
          if canUseImage(permit, in: store) { offlineStatus = .unavailable }
        }
      }
    }

    func refreshOfflineAvailability(
      for rowIDs: [UUID], pageIndex: Int, pageRevision: UUID, presentation: UUID,
      ownerScene: AppLockSceneState.ID?, in store: AppStore
    ) async {
      guard !rowIDs.isEmpty, rowIDs.count <= Self.directoryPageSize, !store.isUITest,
        let permit = admitted(presentation, in: store),
        imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
        case .directory = phase, session != nil, pageIndex == directoryPageIndex,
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
          for rowID in rowIDs {
            try Task.checkCancellation()
            try requireImage(permit, in: store)
            guard offlineStatusRequest == request, directoryPageIndex == pageIndex,
              directories.last?.url.absoluteString.utf8.elementsEqual(
                directory.url.absoluteString.utf8) == true
            else { return }
            guard let index = folderRows.firstIndex(where: { $0.row.id == rowID }),
              folderRows[index].row.canPreview,
              let file = folderRows[index].file
            else {
              await Task.yield()
              continue
            }

            let available: Bool?
            do {
              let identity = try EncryptedOfflineFileIdentity(
                file: file, in: directory,
                account: CloudAccount(
                  id: savedAccount.id, server: savedAccount.server,
                  displayName: savedAccount.displayName),
                sessionEpoch: permit.id)
              available = try storage.hasCurrentCopy(identity)
            } catch is CancellationError {
              throw CancellationError()
            } catch {
              available = nil
            }
            try requireImage(permit, in: store)
            guard offlineStatusRequest == request, directoryPageIndex == pageIndex,
              offlinePageRevision == pageRevision
            else { return }
            setOfflineAvailability(available, for: rowID, permit: permit, in: store)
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
      _ available: Bool?, for rowID: UUID, permit: Admission, in store: AppStore
    ) {
      guard canUseImage(permit, in: store), case .directory(_, let nested) = phase,
        let index = folderRows.firstIndex(where: { $0.row.id == rowID }),
        folderRows[index].row.offlineAvailable != available
      else { return }
      folderRows[index].row.offlineAvailable = available
      phase = .directory(folderRows.map(\.row), nested: nested)
    }

    private func offlineAccess(
      _ file: EncryptedFile, in directory: EncryptedDirectory, permit: Admission, store: AppStore
    ) throws -> (OfflineVaultFileStore, EncryptedOfflineFileIdentity) {
      try requireImage(permit, in: store)
      guard !store.isUITest, store.searchContextIsCurrent(permit.context) else {
        throw CancellationError()
      }
      let account = permit.context.account
      let identity = try EncryptedOfflineFileIdentity(
        file: file, in: directory,
        account: CloudAccount(
          id: account.id, server: account.server, displayName: account.displayName),
        sessionEpoch: permit.id)
      let storage = try AccountStorage().offlineVaultFileStore(account: account)
      try requireImage(permit, in: store)
      return (storage, identity)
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
        operation == nil, let active = session, let ciphertext = pdfCiphertext,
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
          try requireImage(permit, in: store)
          let rendered = try await renderPDFPage(number, from: ciphertext, session: active)
          try requireImage(permit, in: store)
          guard rendered.pageCount == page.pageCount else { throw VaultCodecError.invalidContent }
          phase = .pdfPreview(name: name, page: rendered)
        } catch {
          if canUseImage(permit, in: store) {
            pdfCiphertext = nil
            phase = .pdfPreview(name: name, page: nil)
          }
        }
      }
    }

    private func renderPDFPage(
      _ number: Int, from ciphertext: EncryptedFileCiphertext, session: Session
    ) async throws -> VaultPDFPage {
      try await session.owner.withDecodedContent(
        ciphertext.bytes, expectedPlaintextLength: ciphertext.expectedPlaintextBytes,
        scope: session.scope
      ) { (content: borrowing VaultContentBytes) in
        try VaultPDFPage.render(content, pageNumber: number)
      }
    }

    func closePreview(_ id: UUID, in store: AppStore) {
      guard admitted(id, in: store) != nil else { return }
      switch phase {
      case .preview, .imagePreview, .pdfPreview:
        if case .pdfPreview = phase {
          pdfCiphertext = nil
          pdfPageIsChanging = false
          operation?.cancel()
        }
        phase = .directory(folderRows.map(\.row), nested: directories.count > 1)
      default:
        break
      }
    }

    func showDirectoryPage(
      _ index: Int, visibleRowCount: Int, presentation: UUID, in store: AppStore
    ) {
      guard admitted(presentation, in: store) != nil, case .directory = phase else {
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
      for index in folderRows.indices where folderRows[index].row.offlineAvailable != nil {
        folderRows[index].row.offlineAvailable = nil
        changed = true
      }
      if changed, case .directory(_, let nested) = phase {
        phase = .directory(folderRows.map(\.row), nested: nested)
      }
    }

    func revoke(_ id: UUID? = nil) {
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
      offlineStatus = nil
      pdfCiphertext = nil
      pdfPageIsChanging = false
      directories.removeAll()
      folderRows.removeAll()
      let pending = operation
      let pendingOfflineStatus = offlineStatusTask
      pending?.cancel()
      pendingOfflineStatus?.cancel()
      offlineStatusTask = nil
      offlineStatusRequest = UUID()
      directoryPageIndex = 0
      offlinePageRevision = UUID()
      phase = .closed
      let owner = session?.owner
      operation = nil
      session = nil
      retirement = Task { @MainActor in
        await pending?.value
        await pendingOfflineStatus?.value
        await owner?.seal()
        retirement = nil
      }
    }

    func drain() async { await retirement?.value }

    private func move(to route: [EncryptedDirectory], permit: Admission, in store: AppStore) {
      guard operation == nil else { return }
      offlineStatusTask?.cancel()
      offlineStatusTask = nil
      offlineStatusRequest = UUID()
      offlineStatus = nil
      folderRows.removeAll()
      directoryPageIndex = 0
      offlinePageRevision = UUID()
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
      var orderedRows: [(row: FolderRow, order: DirectoryOrder)] = []
      for entry in entries {
        try require(permit, in: store)
        let name = try await active.owner.decodeName(entry.encodedName, scope: active.scope)
        try require(permit, in: store)
        let canPreview =
          entry.file != nil
          && (TextPreview.supports(name: name)
            || (canUseImage(permit, in: store)
              && (VaultStillImage.Format(fileName: name) != nil || Self.isVaultPDF(name))))
        let row = Row(
          id: UUID(), name: name, isFolder: entry.folder != nil,
          estimatedBytes: Self.estimatedBytes(
            ciphertextBytes: entry.ciphertextBytes, isFolder: entry.folder != nil),
          canPreview: canPreview)
        orderedRows.append(
          (
            row: FolderRow(row: row, directory: entry.folder, file: entry.file),
            order: DirectoryOrder(
              isFolder: row.isFolder, name: name, encodedName: entry.encodedName, identity: entry.id
            )
          ))
      }
      orderedRows.sort { $0.order.precedes($1.order) }
      try require(permit, in: store)
      directories = route
      folderRows = orderedRows.map(\.row)
      directoryPageIndex = 0
      offlinePageRevision = UUID()
      phase = .directory(folderRows.map(\.row), nested: route.count > 1)
    }

    private func failBrowse(_ permit: Admission, in store: AppStore) async {
      guard canUse(permit, in: store) else { return }
      await session?.owner.seal()
      guard canUse(permit, in: store) else { return }
      session = nil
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
      if admission?.id == permit.id { operation = nil }
    }

    private func clearPassword() { password.removeAll(keepingCapacity: false) }
  }
#endif
