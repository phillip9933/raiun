import Combine
import Foundation
import RaiunCore
import UIKit

@MainActor
final class AppStore: ObservableObject {
  @Published private(set) var accounts: [SavedAccount] = []
  @Published private(set) var selectedAccount: SavedAccount?
  @Published private(set) var accountAccents: [String: AccountAccent] = [:]
  @Published private(set) var spaces: [CloudSpace] = []
  @Published private(set) var selectedSpace: CloudSpace?
  @Published private(set) var items: [CloudItem] = []
  @Published private(set) var folder: URL?
  @Published private(set) var breadcrumbs: [(name: String, url: URL)] = []
  @Published private(set) var loading = false
  @Published var message: String?
  @Published private(set) var recoveryRequired = false
  @Published private(set) var recoveryInProgress = false
  let library: FileLibrary
  let favorites = FavoritesModel()
  let recents = RecentsModel()
  let guestInvitations = GuestInvitationCreateController()
  let notificationDismissals = NotificationDismissalController()
  let trashPurges = TrashPurgeCoordinator()
  let folderBackupRuns = FolderBackupRunCoordinator()
  let localPreview = LocalPreviewPresenter()
  let onlinePreview = OnlinePreviewModel()
  private let storage = AccountStorage()
  private var generation = UUID() {
    didSet { onlinePreview.browserContextChanged() }
  }
  private var didRestore = false
  private var pickerStartupCleanupCompleted = false
  private var requestCancellations: [UUID: @Sendable () -> Void] = [:]
  private var oauthSessions: [String: OAuthSession] = [:]
  let oauthCoordinator = OAuthCoordinator()
  private(set) var isUITest = false

  init() { library = FileLibrary() }

  #if DEBUG
    // DEV-LIMIT(IOS-013): Isolated native-test storage; absent from Release.
    init(testLibrary: FileLibrary) { library = testLibrary }

    func adoptUITest(
      account: SavedAccount, space: CloudSpace, items: [CloudItem], sampleMode: Bool? = nil
    ) {
      invalidateRecentsAdmission()
      favorites.cancel(clear: true)
      if let sampleMode { isUITest = sampleMode }
      accounts = [account]
      selectedAccount = account
      spaces = [space]
      selectedSpace = space
      folder = space.davRoot
      breadcrumbs = [(space.name, space.davRoot)]
      self.items = items
    }
  #endif

  func restore() async {
    guard !didRestore else { return }
    didRestore = true
    await drainRecents()
    #if DEBUG
      // DEV-LIMIT(IOS-001): Synthetic accounts exist only in explicit Debug UI tests.
      if ProcessInfo.processInfo.arguments.contains("--ui-testing") {
        isUITest = true
        installUITestFixtures()
        return
      }
    #endif
    do {
      if !pickerStartupCleanupCompleted {
        try UploadPickerCopies.shared.cleanupAll()
        pickerStartupCleanupCompleted = true
      }
      accounts = try storage.read()
      try library.restore(accounts: accounts)
      loadAccountAccents()
      if let first = accounts.first { await selectAccount(first) }
    } catch {
      invalidateRecentsAdmission()
      recoveryRequired = true
      message = "Saved accounts could not be opened. Unlock your device and try again."
    }
  }

  func setAccountAccent(_ accent: AccountAccent?, for account: SavedAccount) throws {
    guard !isUITest, !recoveryRequired, !recoveryInProgress, accounts.contains(account) else {
      throw LocalStorageError.unavailable
    }
    try storage.accountAccentStorage().write(accent, for: account.id)
    accountAccents[account.id] = accent
  }

  private func loadAccountAccents() {
    accountAccents = [:]
    guard !accounts.isEmpty else { return }
    do {
      let preferences = try storage.accountAccentStorage()
      for account in accounts {
        do { accountAccents[account.id] = try preferences.read(for: account.id) } catch {
          message = "An account color could not be read. Open Account color to choose it again."
        }
      }
    } catch {
      message = "Account colors could not be read. Unlock your device and try again."
    }
  }

  func retryRecovery() async {
    guard !recoveryInProgress else { return }
    recoveryInProgress = true
    defer { recoveryInProgress = false }
    didRestore = false
    recoveryRequired = false
    await restore()
  }

  func connect(server: String, username: String, password: String) async -> Bool {
    guard !loading, !recoveryRequired, !isUITest else { return false }
    guard let url = URL(string: server.trimmingCharacters(in: .whitespacesAndNewlines)),
      url.scheme?.lowercased() == "https", url.host != nil, url.user == nil,
      url.password == nil, url.query == nil, url.fragment == nil,
      !username.isEmpty, !password.isEmpty
    else {
      message = "Enter an HTTPS server address, username and app password."
      return false
    }
    loading = true
    favorites.cancel()
    let epoch = UUID()
    generation = epoch
    defer { if generation == epoch { loading = false } }
    let account = SavedAccount(
      id: UUID().uuidString, server: url,
      username: username, displayName: username)
    do {
      let client = makeClient(account)
      let discovered = try await network {
        try await client.listSpaces(credential: .basic(username: username, password: password))
      }
      try Task.checkCancellation()
      guard generation == epoch else { return false }
      try storage.savePassword(password, accountID: account.id)
      do { try storage.write(accounts + [account]) } catch {
        try storage.removePassword(accountID: account.id)
        throw error
      }
      accounts.append(account)
      library.admit(account.id)
      invalidateRecentsAdmission()
      library.selectAccount(account.id)
      selectedAccount = account
      spaces = discovered
      items = []
      selectedSpace = nil
      breadcrumbs = []
      folder = nil
      return true
    } catch {
      if generation == epoch { message = userMessage(error) }
      return false
    }
  }

  func selectAccount(_ account: SavedAccount) async {
    guard !recoveryRequired, accounts.contains(account) else { return }
    if !recentsAccountMatchesSelected(account) { invalidateRecentsAdmission() }
    favorites.cancel(clear: true)
    cancelRequests()
    oauthCoordinator.cancel()
    generation = UUID()
    selectedAccount = account
    library.selectAccount(account.id)
    selectedSpace = nil
    folder = nil
    breadcrumbs = []
    items = []
    spaces = []
    await refreshSpaces()
  }

  func refreshSpaces() async {
    guard !isUITest, let account = selectedAccount else { return }
    favorites.cancel()
    let epoch = UUID()
    generation = epoch
    loading = true
    defer { if generation == epoch { loading = false } }
    do {
      let client = makeClient(account)
      let credential = try await credential(account)
      let result = try await network { try await client.listSpaces(credential: credential) }
      guard generation == epoch else { return }
      spaces = result
    } catch { if generation == epoch { message = userMessage(error) } }
  }

  func selectSpace(_ space: CloudSpace) async {
    guard !recoveryRequired, spaces.contains(space) else { return }
    selectedSpace = space
    folder = space.davRoot
    breadcrumbs = [(space.name, space.davRoot)]
    items = []
    await refreshFolder()
  }

  func openFolder(_ item: CloudItem) async {
    guard !recoveryRequired, item.isFolder, items.contains(item) else { return }
    folder = item.url
    breadcrumbs.append((item.name, item.url))
    await refreshFolder()
  }

  func goBack() async {
    favorites.cancel()
    guard breadcrumbs.count > 1 else {
      generation = UUID()
      loading = false
      selectedSpace = nil
      folder = nil
      breadcrumbs = []
      items = []
      return
    }
    breadcrumbs.removeLast()
    folder = breadcrumbs.last?.url
    await refreshFolder()
  }

  func refreshFolder() async {
    guard !isUITest, let account = selectedAccount, let space = selectedSpace else { return }
    favorites.cancel()
    let epoch = UUID()
    generation = epoch
    let requestedFolder = folder
    loading = true
    defer { if generation == epoch { loading = false } }
    do {
      let client = makeClient(account)
      let credential = try await credential(account)
      let result = try await network {
        try await client.children(in: space, folder: requestedFolder, credential: credential)
      }
      guard generation == epoch, selectedSpace?.id == space.id, folder == requestedFolder else {
        return
      }
      items = result
    } catch { if generation == epoch { message = userMessage(error) } }
  }

  func createFolder(name: String) async {
    guard !isUITest, !loading, let account = selectedAccount, let space = selectedSpace else {
      return
    }
    let epoch = generation
    let requestedFolder = folder
    loading = true
    defer { if generation == epoch { loading = false } }
    do {
      let client = makeClient(account)
      let credential = try await credential(account)
      try await network {
        try await client.createFolder(
          name: name, in: space, parent: requestedFolder, credential: credential)
      }
      guard generation == epoch, folder == requestedFolder else { return }
      await refreshFolder()
    } catch { if generation == epoch { message = userMessage(error) } }
  }

  func remove(_ item: CloudItem) async {
    guard items.contains(item), !recoveryRequired else { return }
    guard !isUITest, !loading, let account = selectedAccount, let space = selectedSpace else {
      return
    }
    let epoch = generation
    let requestedFolder = folder
    loading = true
    defer { if generation == epoch { loading = false } }
    do {
      let client = makeClient(account)
      let credential = try await credential(account)
      try await network { try await client.delete(item: item, in: space, credential: credential) }
      guard generation == epoch, folder == requestedFolder else { return }
      await refreshFolder()
    } catch { if generation == epoch { message = userMessage(error) } }
  }

  func rename(_ item: CloudItem, name: String) async throws {
    struct RenameFailure: LocalizedError {
      let message: String
      var errorDescription: String? { message }
    }
    try Task.checkCancellation()
    guard !isUITest, !loading, !recoveryRequired, !recoveryInProgress,
      let account = selectedAccount, accounts.contains(account),
      let space = selectedSpace, spaces.contains(space), items.contains(item)
    else {
      throw RenameFailure(
        message: "This item is not available for renaming. Refresh and try again.")
    }
    let epoch = generation
    let requestedFolder = folder
    loading = true
    defer { if generation == epoch { loading = false } }
    let client = makeClient(account)
    let credential: AccessCredential
    do {
      _ = try client.childURL(name: name, parent: item.url.deletingLastPathComponent(), in: space)
      credential = try await self.credential(account)
      try Task.checkCancellation()
      guard generation == epoch, !recoveryRequired, !recoveryInProgress,
        selectedAccount == account, accounts.contains(account), selectedSpace == space,
        folder == requestedFolder, items.contains(item)
      else { throw CancellationError() }
      try await network {
        try await client.rename(item: item, name: name, in: space, credential: credential)
      }
      try Task.checkCancellation()
      guard generation == epoch, !recoveryRequired, !recoveryInProgress,
        selectedAccount == account, accounts.contains(account), selectedSpace == space,
        folder == requestedFolder
      else { throw CancellationError() }
    } catch is CancellationError { throw CancellationError() } catch {
      throw RenameFailure(message: userMessage(error))
    }

    do {
      let refreshed = try await network {
        try await client.children(in: space, folder: requestedFolder, credential: credential)
      }
      try Task.checkCancellation()
      guard generation == epoch, !recoveryRequired, !recoveryInProgress,
        selectedAccount == account, accounts.contains(account), selectedSpace == space,
        folder == requestedFolder
      else { throw CancellationError() }
      items = refreshed
    } catch is CancellationError { throw CancellationError() } catch {
      if generation == epoch, selectedAccount == account, selectedSpace == space,
        folder == requestedFolder, !recoveryRequired
      {
        message =
          "The item was renamed, but this folder could not be refreshed. Pull down to refresh."
      }
    }
  }

  func removeAccount(_ account: SavedAccount) async {
    guard !isUITest, !recoveryInProgress, accounts.contains(account) else { return }
    invalidateRecentsAdmission()
    recoveryInProgress = true
    defer { recoveryInProgress = false }
    cancelRequests()
    oauthCoordinator.cancel()
    oauthSessions.removeValue(forKey: account.id)?.invalidate()
    generation = UUID()
    selectedAccount = nil
    selectedSpace = nil
    spaces = []
    items = []
    folder = nil
    breadcrumbs = []
    loading = false
    accounts = []
    recoveryRequired = true
    favorites.cancel(clear: true)
    await library.cancelAll(accountID: account.id)
    do {
      await drainFavorites()
      await drainRecents()
      accounts = try storage.remove(accountID: account.id)
      accountAccents.removeValue(forKey: account.id)
      library.forgetRemovedAccount(account.id)
      onlinePreview.forgetRemovedAccount(account.id)
      recoveryRequired = false
      if let first = accounts.first { await selectAccount(first) }
    } catch {
      recoveryRequired = true
      message = "Account removal could not finish. Unlock your device, then retry account recovery."
    }
  }

  func download(_ item: CloudItem) async {
    guard !isUITest, !recoveryRequired, items.contains(item),
      let account = selectedAccount, let space = selectedSpace
    else { return }
    do {
      let request = try makeClient(account).downloadRequest(
        for: item, in: space, credential: try await credential(account))
      guard !recoveryRequired, selectedAccount == account, selectedSpace == space,
        items.contains(item)
      else { return }
      library.download(item: item, space: space, account: account, request: request)
    } catch { message = userMessage(error) }
  }

  func makeClient(_ account: SavedAccount) -> OpenCloudClient {
    OpenCloudClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
  }

  func credential(_ account: SavedAccount) async throws -> AccessCredential {
    guard !recoveryRequired, accounts.contains(account), selectedAccount == account else {
      throw LocalStorageError.credentialUnavailable
    }
    guard account.oauth != nil else {
      return .basic(
        username: account.username, password: try storage.password(accountID: account.id))
    }
    let binding = try account.requiredOAuthBinding()
    let epoch = generation
    let session: OAuthSession
    if let existing = oauthSessions[account.id] {
      session = existing
    } else {
      let storage = storage
      session = try OAuthSession(
        archive: storage.oauthArchive(account: account), binding: binding,
        prepareForUse: { try storage.beginOAuthUse(account: account) },
        persist: { try storage.updateOAuthArchive($0, account: account) })
      oauthSessions[account.id] = session
    }
    let token: String
    do {
      token = try await session.freshAccessToken()
    } catch OAuthSessionError.busy {
      throw OAuthSessionError.busy
    } catch {
      session.invalidate()
      oauthSessions[account.id] = nil
      throw error
    }
    guard !recoveryRequired, generation == epoch, selectedAccount == account,
      accounts.contains(account)
    else { throw CancellationError() }
    return .bearer(token)
  }

  func connectWithBrowser(
    server: String, administratorClientID: String?,
    presenting: UIViewController
  ) async -> Bool {
    guard !loading, !recoveryRequired, !isUITest else { return false }
    guard let url = URL(string: server.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      message = "Enter your HTTPS server address."
      return false
    }
    loading = true
    favorites.cancel()
    let epoch = UUID()
    generation = epoch
    defer { if generation == epoch { loading = false } }
    do {
      let configuration = try await network {
        try await OIDCDiscovery().discover(
          server: url, administratorClientID: administratorClientID)
      }
      try Task.checkCancellation()
      guard generation == epoch, !recoveryRequired else { throw CancellationError() }
      let result = try await oauthCoordinator.signIn(
        configuration: configuration, presenting: presenting)
      try Task.checkCancellation()
      guard generation == epoch, !recoveryRequired else { throw CancellationError() }
      let binding = OAuthSessionBinding(
        accountID: result.accountID, server: result.server,
        issuer: result.issuer, clientID: result.clientID,
        authorizationEndpoint: configuration.authorizationEndpoint,
        tokenEndpoint: configuration.tokenEndpoint)
      let account = SavedAccount(
        id: result.accountID, server: result.server, username: "",
        displayName: result.server.host ?? "OpenCloud", oauth: binding)
      let archive = try OAuthSession.bind(archive: result.serializedAuthState, binding: binding)
      let client = makeClient(account)
      let discovered = try await network {
        try await client.listSpaces(credential: .bearer(result.accessToken))
      }
      try Task.checkCancellation()
      guard generation == epoch, !recoveryRequired else { throw CancellationError() }
      try storage.insertOAuthArchive(archive, account: account)
      do { try storage.write(accounts + [account]) } catch {
        try storage.removeOAuthArchive(accountID: account.id)
        throw error
      }
      accounts.append(account)
      library.admit(account.id)
      invalidateRecentsAdmission()
      library.selectAccount(account.id)
      selectedAccount = account
      spaces = discovered
      selectedSpace = nil
      items = []
      breadcrumbs = []
      folder = nil
      return true
    } catch {
      if generation == epoch, !(error is CancellationError) { message = userMessage(error) }
      return false
    }
  }

  var contextGeneration: UUID { generation }

  func installSearchLocation(
    _ location: SearchLocation, context: AccountSearchContext, preservingFavoritesWork: Bool = false
  ) throws {
    try Task.checkCancellation()
    guard searchContextIsCurrent(context), location.accountID == context.account.id,
      location.parentItems.contains(location.item)
    else { throw AccountSearchError.unavailable }
    if !preservingFavoritesWork { favorites.cancel() }
    cancelRequests()
    generation = UUID()
    loading = false
    spaces.removeAll { $0.id == location.space.id }
    spaces.append(location.space)
    selectedSpace = location.space
    folder = location.parentFolder
    breadcrumbs = location.breadcrumbs.map { ($0.name, $0.url) }
    items = location.parentItems
  }

  func beginRelocation(generation expected: UUID) throws {
    try Task.checkCancellation()
    guard generation == expected, !loading else { throw CancellationError() }
    loading = true
  }

  func endRelocation(generation expected: UUID) {
    if generation == expected { loading = false }
  }

  func publishRelocationItems(_ result: [CloudItem], generation expected: UUID) {
    if generation == expected { items = result }
  }

  func network<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value)
    async throws -> Value
  {
    let id = UUID()
    let task = Task { try await operation() }
    requestCancellations[id] = { task.cancel() }
    defer { requestCancellations[id] = nil }
    return try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
  }

  private func cancelRequests() {
    for cancel in requestCancellations.values { cancel() }
    requestCancellations.removeAll()
  }

  private func userMessage(_ error: Error) -> String {
    if error is CancellationError { return "The operation was cancelled." }
    if error is LocalStorageError { return "Unlock your device to access this account." }
    if let cloudError = error as? CloudError { return cloudError.localizedDescription }
    if let discoveryError = error as? OIDCDiscoveryError {
      return discoveryError.localizedDescription
    }
    if let oauthError = error as? OAuthCoordinatorError { return oauthError.localizedDescription }
    if let sessionError = error as? OAuthSessionError { return sessionError.localizedDescription }
    return
      "The operation could not finish. Check your connection, account and server permissions, then try again."
  }
}
