#if RAIUN_VAULT_LINKED
  import Combine
  import Foundation
  import RaiunCore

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

    private enum Locator {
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
      let name: String
      let spaceID: String
      let rootID: String
      let opaqueProof: Data
      let directory: EncryptedDirectory
    }

    private struct FolderRow {
      let row: Row
      let directory: EncryptedDirectory?
      let file: EncryptedFile?
    }

    private struct Session {
      let owner: VaultCodecOwner
      let scope: VaultCodecScope
      let root: EncryptedDirectory
    }

    @Published private var phase: Phase = .closed
    @Published private var password = ""
    @Published private(set) var directoryPageIndex = 0
    private var admission: Admission?
    private var locatorRows: [UUID: Locator] = [:]
    private var pendingPassword: VaultPasswordBuffer?
    private var passwordProof: UnlockProof?
    private var session: Session?
    private var directories: [EncryptedDirectory] = []
    private var folderRows: [FolderRow] = []
    private var operation: Task<Void, Never>?
    private var retirement: Task<Void, Never>?

    func state(for id: UUID, in store: AppStore) -> Phase {
      guard let permit = admitted(id, in: store) else { return .closed }
      if case .imagePreview = phase, !canUseImage(permit, in: store) { return .closed }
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
          let proof: UnlockProof
          switch locator {
          case .space(let selected):
            let current = try await store.encryptedSpaceProof(selected, context: permit.context) {
              try require(permit, in: store)
            }
            proof = UnlockProof(
              name: current.locator.name, spaceID: current.locator.id,
              rootID: current.locator.rootItemID, opaqueProof: current.opaqueProof,
              directory: EncryptedDirectory(root: current))
          case .folder(let selected):
            let current = try await store.encryptedFolderProof(selected, context: permit.context) {
              try require(permit, in: store)
            }
            proof = UnlockProof(
              name: locator.name, spaceID: current.locator.space.id,
              rootID: current.locator.targetID, opaqueProof: current.opaqueProof,
              directory: EncryptedDirectory(root: current))
          }
          try require(permit, in: store)
          passwordProof = proof
          phase = .password(space: proof.name, rejected: false)
        } catch {
          if canUse(permit, in: store) { phase = .unavailable }
        }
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
      let account = permit.context.account
      let scope = VaultCodecScope(
        accountID: account.id, server: account.server, spaceID: proof.spaceID,
        rootID: proof.rootID, epoch: permit.id)
      let active = Session(
        owner: VaultCodecOwner(scope: scope), scope: scope, root: proof.directory)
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
            passwordProof = proof
            phase = .password(space: proof.name, rejected: true)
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
      _ row: UUID, presentation: UUID, in store: AppStore, ownerScene: AppLockSceneState.ID? = nil
    ) {
      guard let permit = admitted(presentation, in: store), operation == nil,
        case .directory = phase, let active = session,
        let entry = folderRows.first(where: { $0.row.id == row }), entry.row.canPreview,
        let file = entry.file
      else { return }
      let name = entry.row.name
      if let format = VaultStillImage.Format(fileName: name) {
        guard imageIsCurrent(presentation, ownerScene: ownerScene, in: store),
          let directory = directories.last
        else { return }
        previewImage(
          file, name: name, format: format, directory: directory, session: active,
          permit: permit, in: store)
        return
      }
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let ciphertext = try await store.encryptedFileCiphertext(
            file, in: active.root, context: permit.context, sessionEpoch: permit.id
          ) { try self.require(permit, in: store) }
          try require(permit, in: store)
          let text = try await active.owner.withDecodedContent(
            ciphertext.bytes, expectedPlaintextLength: ciphertext.expectedPlaintextBytes,
            scope: active.scope
          ) { (content: borrowing VaultContentBytes) in
            try content.plainText()
          }
          try require(permit, in: store)
          let content = TextPreview.render(text, name: name)
          try require(permit, in: store)
          phase = .preview(name: name, content: content)
        } catch {
          if canUse(permit, in: store) { phase = .preview(name: name, content: nil) }
        }
      }
    }

    private func previewImage(
      _ file: EncryptedFile, name: String, format: VaultStillImage.Format,
      directory: EncryptedDirectory, session: Session, permit: Admission, in store: AppStore
    ) {
      phase = .loading
      operation = Task { @MainActor in
        defer { finish(permit) }
        do {
          let ciphertext = try await store.encryptedFileCiphertext(
            file, in: directory, context: permit.context, sessionEpoch: permit.id
          ) { try self.requireImage(permit, in: store) }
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

    func closePreview(_ id: UUID, in store: AppStore) {
      guard admitted(id, in: store) != nil else { return }
      switch phase {
      case .preview, .imagePreview:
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
      directoryPageIndex = min(max(index, 0), lastIndex)
    }

    func resetDirectoryPage(_ presentation: UUID, in store: AppStore) {
      guard admitted(presentation, in: store) != nil else { return }
      directoryPageIndex = 0
    }

    func revoke(_ id: UUID? = nil) {
      guard let active = admission, id == nil || id == active.id else { return }
      // Revoke before cancellation, actor hops, or any asynchronous draining.
      admission = nil
      pendingPassword?.wipe()
      pendingPassword = nil
      clearPassword()
      locatorRows.removeAll()
      passwordProof = nil
      directories.removeAll()
      folderRows.removeAll()
      directoryPageIndex = 0
      phase = .closed
      let pending = operation
      let owner = session?.owner
      operation = nil
      session = nil
      pending?.cancel()
      retirement = Task { @MainActor in
        await pending?.value
        await owner?.seal()
        retirement = nil
      }
    }

    func drain() async { await retirement?.value }

    private func move(to route: [EncryptedDirectory], permit: Admission, in store: AppStore) {
      guard operation == nil else { return }
      folderRows.removeAll()
      directoryPageIndex = 0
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
            || (canUseImage(permit, in: store) && VaultStillImage.Format(fileName: name) != nil))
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
