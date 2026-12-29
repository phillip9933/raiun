import Combine
import Foundation
import RaiunCore
import UIKit

@MainActor
final class AppStore: ObservableObject {
  enum SpaceDiscovery {
    case notChecked
    case loaded
    case failed(String, needsSignIn: Bool = false)
  }

  private var projectionAdmission: AppLockController.Admission?
  private var projectionIsCurrent: Bool {
    projectionAdmission.map { appLock.accepts($0) } ?? false
  }
  @Published private var accountsValue: [SavedAccount] = []
  private(set) var accounts: [SavedAccount] {
    get { projectionIsCurrent ? accountsValue : [] }
    set { accountsValue = newValue }
  }
  @Published private var selectedAccountValue: SavedAccount? = nil
  @Published private(set) var browserSignInRevision = UUID()
  private(set) var selectedAccount: SavedAccount? {
    get { projectionIsCurrent ? selectedAccountValue : nil }
    set {
      if selectedAccountValue != newValue {
        browsingCertificate = nil
        browsingWiFiRoute = nil
        folderSignInFailureValue = nil
        galleryWriter?.cancel()
        galleryWriter = nil
        galleryLoaded = false
        galleryListings = GalleryListings()
        galleryPreferences.detach()
        let file = newValue.flatMap { account -> URL? in
          guard !isUITest, let directory = try? storage.directory() else { return nil }
          return GalleryPreferences.url(directory: directory, accountID: account.id)
        }
        galleryCatalog = file.map { GalleryCatalogFile(preferences: $0) }
        galleryPreferences = GalleryPreferences(
          file: file, storageUnavailable: newValue != nil && !isUITest && file == nil)
      }
      selectedAccountValue = newValue
    }
  }
  @Published private var accountAccentsValue: [String: AccountAccent] = [:]
  private(set) var accountAccents: [String: AccountAccent] {
    get { projectionIsCurrent ? accountAccentsValue : [:] }
    set { accountAccentsValue = newValue }
  }
  @Published private var spacesValue: [CloudSpace] = []
  private(set) var spaces: [CloudSpace] {
    get { projectionIsCurrent ? spacesValue : [] }
    set { spacesValue = newValue }
  }
  @Published private var spaceDiscoveryValue: SpaceDiscovery = .notChecked
  var spaceDiscovery: SpaceDiscovery {
    projectionIsCurrent ? spaceDiscoveryValue : .notChecked
  }
  @Published private var folderSignInFailureValue: String?
  var folderSignInFailure: String? {
    projectionIsCurrent ? folderSignInFailureValue : nil
  }
  @Published private var selectedSpaceValue: CloudSpace? = nil
  private(set) var selectedSpace: CloudSpace? {
    get { projectionIsCurrent ? selectedSpaceValue : nil }
    set {
      if selectedSpaceValue != newValue {
        folderSignInFailureValue = nil
        onlinePreview.browserContextChanged()
      }
      selectedSpaceValue = newValue
    }
  }
  @Published private var itemsValue: [CloudItem] = []
  private(set) var items: [CloudItem] {
    get { projectionIsCurrent ? itemsValue : [] }
    set {
      if let failed = onlinePreview.retryTarget, !newValue.contains(failed.item) {
        onlinePreview.dismissFailure()
      }
      itemsValue = newValue
    }
  }
  @Published private var folderValue: URL? = nil
  private(set) var folder: URL? {
    get { projectionIsCurrent ? folderValue : nil }
    set {
      if folderValue != newValue {
        folderSignInFailureValue = nil
        onlinePreview.browserContextChanged()
      }
      folderValue = newValue
    }
  }
  @Published private var breadcrumbsValue: [(name: String, url: URL, itemID: String)] = []
  private(set) var breadcrumbs: [(name: String, url: URL, itemID: String)] {
    get { projectionIsCurrent ? breadcrumbsValue : [] }
    set { breadcrumbsValue = newValue }
  }
  @Published private var loadingValue: Bool = false
  private(set) var loading: Bool {
    get { projectionIsCurrent ? loadingValue : false }
    set {
      if newValue {
        activeScanBatch?.stop()
        ordinaryFileDownloads.cancel()
      }
      loadingValue = newValue
    }
  }
  @Published private var messageValue: String?
  var message: String? {
    get {
      if projectionIsCurrent { return messageValue }
      return recoveryRequired
        ? "Protected app data could not be opened. Unlock your device and retry recovery." : nil
    }
    set { messageValue = projectionIsCurrent ? newValue : nil }
  }
  @Published private(set) var recoveryRequired = false
  @Published private(set) var recoveryInProgress = false
  let appLock: AppLockController
  static let browsingDisallowsCellularKey = "files-browsing-disallow-cellular"
  private(set) var browsingConnectionRevision = UUID()
  @Published var browsingDisallowsCellular = UserDefaults.standard.bool(
    forKey: AppStore.browsingDisallowsCellularKey
  ) {
    didSet { browsingConnectionRevision = UUID() }
  }
  @Published var browsingCertificate: FileBrowsingClientCertificate? = nil {
    didSet {
      oldValue?.revoke()
      browsingConnectionRevision = UUID()
    }
  }
  let wifiRouteNetwork = WiFiRouteNetwork()
  @Published var browsingWiFiRoute: WiFiServerRoute? = nil {
    didSet {
      routesForegroundFileChanges = false
      if browsingWiFiRoute == nil { wifiRouteNetwork.stop() }
      browsingConnectionRevision = UUID()
    }
  }
  @Published var routesForegroundFileChanges = false {
    didSet { browsingConnectionRevision = UUID() }
  }
  let library: FileLibrary
  #if RAIUN_VAULT_LINKED
    let encryptedSpaceBrowser = EncryptedSpaceBrowser()
  #endif
  let favorites = FavoritesModel()
  let recents = RecentsModel()
  @Published private(set) var galleryPreferences = GalleryPreferences()
  private var galleryWriter: Task<Void, Never>?
  private var galleryCatalog: GalleryCatalogFile?
  private var galleryLoaded = false
  private(set) var galleryListings = GalleryListings()
  @Published private(set) var galleryRevision = UUID()

  func updateGallery(space: CloudSpace, folder: URL, folderID: String, items: [CloudItem]) {
    galleryListings.record(space: space, folder: folder, folderID: folderID, items: items)
    queueGallerySnapshot()
  }

  private func queueGallerySnapshot() {
    galleryWriter?.cancel()
    guard let file = galleryCatalog, let account = selectedAccount,
      !recoveryInProgress, !recoveryRequired, let admission = try? appLock.captureAdmission()
    else { return }
    galleryLoaded = true
    galleryWriter = Task { [weak self] in
      do {
        try await Task.sleep(for: .milliseconds(350))
        guard let self, self.appLock.accepts(admission), self.selectedAccount == account,
          !self.recoveryInProgress, !self.recoveryRequired
        else { return }
        let index = self.galleryListings
        let spaces = self.spaces
        let data = try await self.network {
          try index.snapshot(accountID: account.id, server: account.server, spaces: spaces)
        }
        // Serialize the final atomic write with account removal. A retired
        // encoder must never recreate the removed sign-in's cache.
        guard !Task.isCancelled, self.appLock.accepts(admission), self.selectedAccount == account,
          self.spaces == spaces, !self.recoveryRequired, !self.recoveryInProgress
        else { return }
        try file.save(data)
      } catch {
        // A cache miss leaves browsing and file access unchanged.
      }
    }
  }

  private func indexDisplayedFolder() {
    guard let space = selectedSpace, let folder, let parent = breadcrumbs.last, parent.url == folder
    else { return }
    updateGallery(space: space, folder: folder, folderID: parent.itemID, items: items)
    galleryRevision = UUID()
  }
  let guestInvitations = GuestInvitationCreateController()
  let notificationDismissals = NotificationDismissalController()
  var accountPhotoMutationInProgress = false
  @Published var accountPhotoRevision = UUID()
  let trashPurges = TrashPurgeCoordinator()
  @Published var automaticScheduleRevision = UUID()
  let folderBackupRuns = FolderBackupRunCoordinator()
  @Published var backupCheckScheduleRevision = UUID()
  let backupCheckSchedule = BackupCheckSchedule()
  let ordinaryFileDownloads = OrdinaryFileBatchDownload()
  var activeScanBatch: ScanBatchUpload?
  var activeProjectSpaceCreations: Set<UUID> = []
  var activeProjectSpaceEdits: Set<[Data]> = []
  var activeCloudNoteReplacements: [CloudNoteResourceKey: ScanBatchAdmission] = [:]
  var activeDraftUploads: [UUID: ScanBatchAdmission] = [:]
  let localPreview = LocalPreviewPresenter()
  let onlinePreview = OnlinePreviewModel()
  private let storage = AccountStorage()
  var cloudNoteRecovery = CloudNoteRecovery()
  private var generation = UUID() {
    didSet {
      cloudNoteRecovery.clearAll()
      #if RAIUN_VAULT_LINKED
        encryptedSpaceBrowser.revoke()
      #endif
      onlinePreview.browserContextChanged()
      folderBackupRuns.cancel()
      invalidateSyncRefresh()
      ordinaryFileDownloads.cancel()
      activeScanBatch?.stop()
      for upload in activeDraftUploads.values { upload.revoke() }
      for upload in activeCloudNoteReplacements.values { upload.revoke() }
    }
  }
  private var pickerStartupCleanupCompleted = false
  #if DEBUG
    private var fixturesInstalled = false
    private var refusesAppLockUITestBootstrap = false
    private(set) var appLockUITestFixture: AppLockUITestFixture?
  #endif
  private struct RequestLifetime {
    let cancel: @Sendable () -> Void
    let wait: @Sendable () async -> Void
  }
  private var requestCancellations: [UUID: RequestLifetime] = [:]
  private var restoration: Task<Void, Never>?
  private var preparedAccounts: (values: [SavedAccount], preferredAccountID: String?)?
  private var preferredAccountID: String?
  private var preparedAccents: (values: [String: AccountAccent], failure: String?)?
  private var oauthSessions: [String: OAuthSession] = [:]
  let oauthCoordinator = OAuthCoordinator()
  private(set) var isUITest = false

  init() {
    let access = AppLockController()
    appLock = access
    library = FileLibrary(access: access)
    access.attach(self)
  }

  #if DEBUG
    // DEV-LIMIT(IOS-013): Isolated native-test storage; absent from Release.
    private var testAccounts: (@MainActor () throws -> [SavedAccount])?

    init(
      testLibrary: FileLibrary, testAccounts: (@MainActor () throws -> [SavedAccount])? = nil,
      appLockUITestFixture: AppLockUITestFixture? = nil
    ) {
      library = testLibrary
      appLock = testLibrary.accessController
      self.testAccounts = testAccounts
      self.appLockUITestFixture = appLockUITestFixture
      if testAccounts != nil { isUITest = true }
      appLock.attach(self)
    }

    static func refusingAppLockUITestFixture() -> AppStore {
      let store = AppStore()
      store.refusesAppLockUITestBootstrap = true
      store.isUITest = true
      return store
    }

    func adoptUITest(
      account: SavedAccount, space: CloudSpace?, items: [CloudItem], sampleMode: Bool? = nil,
      discovery: SpaceDiscovery = .loaded
    ) {
      guard !refusesAppLockUITestBootstrap, appLockUITestFixture == nil,
        !AppLockUITestFixture.hasRequest(in: ProcessInfo.processInfo.arguments),
        appLock.adoptHostedFixtureIfFresh()
      else { return }
      guard let admission = try? appLock.captureAdmission() else { return }
      projectionAdmission = nil
      let target = UUID()
      generation = target
      invalidateRecentsAdmission()
      favorites.cancel(clear: true)
      if let sampleMode { isUITest = sampleMode }
      accounts = [account]
      selectedAccount = account
      spaces = space.map { [$0] } ?? []
      spaceDiscoveryValue = discovery
      selectedSpace = space
      folder = space?.davRoot
      breadcrumbs = space.map { [($0.name, $0.davRoot, $0.rootItemID)] } ?? []
      self.items = items
      guard appLock.accepts(admission), generation == target else { return }
      projectionAdmission = admission
      objectWillChange.send()
    }
  #endif

  /// Scene lifetimes may end without cancelling this one process-owned bootstrap.
  @discardableResult
  func startRestorationIfNeeded() -> Task<Void, Never> {
    if let restoration { return restoration }
    let task = Task { @MainActor [self] in await restore() }
    restoration = task
    return task
  }

  func restore() async {
    #if DEBUG
      // DEV-LIMIT(IOS-017): Lock UI fixtures must never use ready-disabled sample adoption.
      guard !refusesAppLockUITestBootstrap else { return }
      if appLockUITestFixture != nil {
        await appLock.bootstrap()
        return
      }
      guard !AppLockUITestFixture.hasRequest(in: ProcessInfo.processInfo.arguments) else { return }
      // DEV-LIMIT(IOS-001): Synthetic accounts exist only in explicit Debug UI tests.
      if ProcessInfo.processInfo.arguments.contains("--ui-testing") {
        guard !fixturesInstalled else { return }
        guard appLock.adoptHostedFixtureIfFresh() else { return }
        isUITest = true
        fixturesInstalled = true
        installUITestFixtures()
        return
      }
    #endif
    await appLock.bootstrap()
  }

  func setAccountAccent(_ accent: AccountAccent?, for account: SavedAccount) throws {
    let admission = try appLock.captureAdmission()
    guard contentIsReady, !isUITest, !recoveryRequired, !recoveryInProgress,
      accounts.contains(account)
    else {
      throw LocalStorageError.unavailable
    }
    try appLock.require(admission)
    try storage.accountAccentStorage().write(accent, for: account.id)
    try appLock.require(admission)
    accountAccents[account.id] = accent
  }

  private func prepareAccountAccents(
    _ accounts: [SavedAccount], preparation: AppLockController.Preparation
  ) throws -> (values: [String: AccountAccent], failure: String?) {
    try appLock.requirePreparation(preparation)
    #if DEBUG
      if testAccounts != nil || appLockUITestFixture != nil { return ([:], nil) }
    #endif
    guard !accounts.isEmpty else { return ([:], nil) }
    var values: [String: AccountAccent] = [:]
    var failure: String?
    do {
      let preferences = try storage.accountAccentStorage()
      for account in accounts {
        try appLock.requirePreparation(preparation)
        do { values[account.id] = try preferences.read(for: account.id) } catch {
          failure = "An account color could not be read. Open Account color to choose it again."
        }
      }
    } catch let error as AppLockAccessError {
      throw error
    } catch {
      failure = "Account colors could not be read. Unlock your device and try again."
    }
    try appLock.requirePreparation(preparation)
    return (values, failure)
  }

  func retryRecovery() async {
    guard !recoveryInProgress else { return }
    recoveryInProgress = true
    defer { recoveryInProgress = false }
    await appLock.retryPreparation()
  }

  /// Close every ordinary admission before joining any asynchronous work.
  func sealForAppLock() -> Task<Void, Never> {
    projectionAdmission = nil
    generation = UUID()
    preparedAccounts = nil
    preferredAccountID = nil
    preparedAccents = nil
    invalidateRecentsAdmission()
    favorites.cancel(clear: true)
    cancelRequests()
    let requests = Array(requestCancellations.values)
    cancelScopedFeatureWork()
    oauthCoordinator.cancel()
    for session in oauthSessions.values { session.invalidate() }
    oauthSessions.removeAll()
    let files = library.sealForAppLock()
    accounts = []
    accountAccents = [:]
    selectedAccount = nil
    spaces = []
    spaceDiscoveryValue = .notChecked
    selectedSpace = nil
    items = []
    folder = nil
    breadcrumbs = []
    loading = false
    message = nil
    return Task { @MainActor [self] in
      for request in requests { await request.wait() }
      await files.wait()
      await drainFavorites()
      await drainRecents()
      await drainScopedFeatureWork()
    }
  }

  func prepareForAppLock(preparation: AppLockController.Preparation) throws {
    try appLock.requirePreparation(preparation)
    let restored: (values: [SavedAccount], preferredAccountID: String?)
    #if DEBUG
      if let testAccounts {
        restored = (try testAccounts(), nil)
      } else {
        restored = try prepareSavedAccounts()
      }
    #else
      restored = try prepareSavedAccounts()
    #endif
    try appLock.requirePreparation(preparation)
    // The sealed UI cannot run the preview's ordinary cleanup action. Retry
    // its retained lease after draining viewers, before publishing any data.
    if onlinePreview.cleanupRequired {
      onlinePreview.retryCleanup()
      try appLock.requirePreparation(preparation)
    }
    guard !onlinePreview.cleanupRequired else { throw AppLockAccessError.recoveryRequired }
    for account in restored.values {
      try library.retryLocalCleanupForAppLock(
        accountID: account.id, preparation: preparation,
        sourceCleanup: { try UploadPickerCopies.shared.retryFailed(accountID: account.id) })
    }
    try library.prepareForAppLock(accounts: restored.values, preparation: preparation)
    preparedAccents = try prepareAccountAccents(restored.values, preparation: preparation)
    try appLock.requirePreparation(preparation)
    preparedAccounts = restored
  }

  private func prepareSavedAccounts() throws -> (
    values: [SavedAccount], preferredAccountID: String?
  ) {
    if !pickerStartupCleanupCompleted {
      try UploadPickerCopies.shared.cleanupAll()
      pickerStartupCleanupCompleted = true
    }
    let receipt = try storage.readWithRemovalReceipt()
    for accountID in receipt.completedRemovalIDs {
      library.forgetRemovedAccount(accountID)
      onlinePreview.forgetRemovedAccount(accountID)
    }
    return (receipt.accounts, receipt.preferredAccountID)
  }

  func publishForAppLock(admission: AppLockController.Admission) throws {
    try appLock.require(admission)
    guard let preparedAccounts else { throw AppLockAccessError.unavailable }
    try library.publishForAppLock(admission: admission)
    try appLock.require(admission)
    projectionAdmission = nil
    generation = UUID()
    accounts = preparedAccounts.values
    preferredAccountID = preparedAccounts.preferredAccountID
    accountAccents = preparedAccents?.values ?? [:]
    selectedAccount = nil
    spaces = []
    spaceDiscoveryValue = .notChecked
    selectedSpace = nil
    items = []
    folder = nil
    breadcrumbs = []
    loading = false
    messageValue = preparedAccents?.failure
    recoveryRequired = false
    try appLock.require(admission)
    #if DEBUG
      if appLockUITestFixture != nil {
        try installAppLockUITestScope(preparedAccounts.values, admission: admission)
      }
    #endif
    self.preparedAccounts = nil
    preparedAccents = nil
    projectionAdmission = admission
    objectWillChange.send()
  }

  #if DEBUG
    private func installAppLockUITestScope(
      _ prepared: [SavedAccount], admission: AppLockController.Admission
    ) throws {
      try appLock.require(admission)
      guard !refusesAppLockUITestBootstrap, appLockUITestFixture != nil, isUITest,
        prepared == [UITestFiles.account],
        prepared[0].server.absoluteString.utf8.elementsEqual(UITestFiles.server.absoluteString.utf8)
      else { throw AppLockAccessError.unavailable }
      let target = generation
      library.selectAccount(UITestFiles.account.id)
      selectedAccount = UITestFiles.account
      spaces = [UITestFiles.space]
      spaceDiscoveryValue = .loaded
      selectedSpace = UITestFiles.space
      folder = UITestFiles.root
      breadcrumbs = [(UITestFiles.space.name, UITestFiles.root, UITestFiles.space.rootItemID)]
      items = UITestFiles.items
      try appLock.require(admission)
      guard generation == target else { throw AppLockAccessError.unavailable }
    }
  #endif

  func browseAfterAppLock(admission: AppLockController.Admission) async {
    guard appLock.accepts(admission), let account = preferredAccount else { return }
    #if DEBUG
      if testAccounts != nil { return }
    #endif
    await selectAccount(account)
  }

  private var preferredAccount: SavedAccount? {
    if let preferredAccountID, let account = accounts.first(where: { $0.id == preferredAccountID })
    {
      return account
    }
    return accounts.first
  }

  var contentIsReady: Bool { projectionIsCurrent }

  func reportAppLockPreparationFailure() {
    recoveryRequired = true
    message = "Protected app data could not be opened. Unlock your device and retry recovery."
  }

  @discardableResult
  func resumeOAuth(url: URL) -> Bool {
    guard contentIsReady else { return false }
    return oauthCoordinator.resume(url: url)
  }

  func connect(server: String, username: String, password: String) async -> Bool {
    guard contentIsReady, !loading, !recoveryRequired, !isUITest else { return false }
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
    defer { if contentIsReady, generation == epoch { loading = false } }
    let account = SavedAccount(
      id: UUID().uuidString, server: url,
      username: username, displayName: username)
    do {
      let client = makeClient(account)
      let discovered = try await network {
        try await client.listSpaces(credential: .basic(username: username, password: password))
      }
      try Task.checkCancellation()
      guard contentIsReady, generation == epoch else { return false }
      try storage.savePassword(password, accountID: account.id)
      do { try storage.write(accounts + [account], preferring: account.id) } catch {
        try storage.removePassword(accountID: account.id)
        throw error
      }
      accounts.append(account)
      library.admit(account.id)
      invalidateRecentsAdmission()
      library.selectAccount(account.id)
      preferredAccountID = account.id
      selectedAccount = account
      spaces = discovered
      spaceDiscoveryValue = .loaded
      items = []
      selectedSpace = nil
      breadcrumbs = []
      folder = nil
      return true
    } catch {
      if contentIsReady, generation == epoch { message = userMessage(error) }
      return false
    }
  }

  func selectAccount(_ account: SavedAccount) async {
    guard contentIsReady, !recoveryRequired, accounts.contains(account) else { return }
    if !isUITest, preferredAccountID != account.id {
      do {
        try storage.preferAccount(account.id)
        preferredAccountID = account.id
      } catch {
        message = String(localized: "Raiun could not remember this account for the next launch.")
      }
    }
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
    spaceDiscoveryValue = .notChecked
    await refreshSpaces()
  }

  func refreshSpaces() async {
    guard contentIsReady, !isUITest, !recoveryRequired, !recoveryInProgress,
      let account = selectedAccount
    else { return }
    guard let admission = try? appLock.captureAdmission() else { return }
    favorites.cancel()
    let epoch = UUID()
    generation = epoch
    loading = true
    defer { if contentIsReady, generation == epoch { loading = false } }
    do {
      let client = makeBrowsingClient(account, admission: admission)
      let credential = try await credential(account)
      try appLock.require(admission)
      guard generation == epoch, selectedAccount == account else { return }
      let result = try await network { try await client.listSpaces(credential: credential) }
      guard appLock.accepts(admission), generation == epoch, selectedAccount == account,
        !Task.isCancelled
      else { return }
      if !galleryLoaded, let file = galleryCatalog {
        let restored = try? await network {
          try GalleryListings.restore(
            file.read(), accountID: account.id, server: account.server,
            spaces: result)
        }
        guard appLock.accepts(admission), generation == epoch, selectedAccount == account,
          !Task.isCancelled
        else { return }
        if !galleryLoaded {
          galleryListings = restored ?? GalleryListings()
          galleryLoaded = true
          galleryRevision = UUID()
        }
      }
      spaces = result
      spaceDiscoveryValue = .loaded
    } catch {
      guard appLock.accepts(admission), generation == epoch, selectedAccount == account,
        !Task.isCancelled, !(error is CancellationError)
      else { return }
      let failure = userMessage(error)
      spaceDiscoveryValue = .failed(failure, needsSignIn: needsNewSignIn(error))
      if !spaces.isEmpty || selectedSpace != nil { message = failure }
    }
  }

  private func needsNewSignIn(_ error: Error) -> Bool {
    if let session = error as? OAuthSessionError { return session != .busy }
    if let cloud = error as? CloudError {
      return cloud == .invalidCredential || cloud == .http(401)
    }
    if let storage = error as? LocalStorageError, case .credentialUnavailable = storage {
      return true
    }
    return false
  }

  func installDiscoveredProjectSpace(_ space: CloudSpace, access: ProjectSpaceCreationAccess) {
    guard projectSpaceCreationIsCurrent(access), space.isProject == true,
      !spaces.contains(where: { $0.id == space.id })
    else { return }
    spaces.append(space)
  }

  func installVerifiedProjectSpaceEdit(
    _ updated: CloudSpace, replacing original: CloudSpace, field: ProjectSpaceEditField
  ) -> Bool {
    func matches(_ space: CloudSpace) -> Bool {
      original.isProject == true && space.isProject == true
        && space.id.utf8.elementsEqual(original.id.utf8)
        && space.rootItemID.utf8.elementsEqual(original.rootItemID.utf8)
        && space.davRoot.absoluteString.utf8.elementsEqual(original.davRoot.absoluteString.utf8)
    }
    let indices = spaces.indices.filter { matches(spaces[$0]) }
    guard contentIsReady, !loading, !recoveryRequired, !recoveryInProgress, matches(updated),
      indices.count == 1, let index = indices.first,
      spaces[index].name.utf8.elementsEqual(original.name.utf8),
      field.value(in: spaces[index]).utf8.elementsEqual(field.value(in: original).utf8)
    else { return false }
    spaces[index] = updated
    if let selectedSpace, matches(selectedSpace),
      selectedSpace.name.utf8.elementsEqual(original.name.utf8),
      field.value(in: selectedSpace).utf8.elementsEqual(field.value(in: original).utf8)
    {
      self.selectedSpace = updated
      if let first = breadcrumbs.first, first.itemID.utf8.elementsEqual(original.rootItemID.utf8),
        first.url.absoluteString.utf8.elementsEqual(original.davRoot.absoluteString.utf8)
      {
        breadcrumbs[0] = (updated.name, first.url, first.itemID)
      }
    }
    return true
  }

  @discardableResult
  func selectSpace(_ space: CloudSpace) async -> Bool {
    guard !Task.isCancelled, contentIsReady, !recoveryRequired, spaces.contains(space) else {
      return false
    }
    selectedSpace = space
    folder = space.davRoot
    breadcrumbs = [(space.name, space.davRoot, space.rootItemID)]
    items = []
    #if DEBUG
      // The ordinary sample has no DAV refresh after leaving the Spaces screen.
      if fixturesInstalled, isUITest, selectedAccount == UITestFiles.account,
        space == UITestFiles.space
      {
        items = UITestFiles.rootItems
        return true
      }
    #endif
    return await refreshFolder()
  }

  func openFolder(_ item: CloudItem) async {
    guard contentIsReady, !recoveryRequired, item.isFolder, items.contains(item) else { return }
    folder = item.url
    breadcrumbs.append((item.name, item.url, item.id))
    await refreshFolder()
  }

  func showSpaceLocations() {
    guard contentIsReady else { return }
    favorites.cancel()
    generation = UUID()
    loading = false
    selectedSpace = nil
    folder = nil
    breadcrumbs = []
    items = []
  }

  func goBack() async {
    guard contentIsReady else { return }
    guard breadcrumbs.count > 1 else {
      showSpaceLocations()
      return
    }
    favorites.cancel()
    breadcrumbs.removeLast()
    folder = breadcrumbs.last?.url
    await refreshFolder()
  }

  func jumpToFolderAncestor(
    at index: Int, generation expected: UUID, scene: AppLockSceneState.ID, sceneRevision: UUID,
    onAccepted: @MainActor () -> Void
  ) async {
    let path = breadcrumbs
    guard !Task.isCancelled, contentIsReady, !recoveryRequired, !recoveryInProgress,
      generation == expected, appLock.ownerSceneRevision(scene) == sceneRevision,
      path.indices.dropLast().contains(index)
    else { return }
    onAccepted()
    breadcrumbs = Array(path.prefix(through: index))
    folder = path[index].url
    items = []
    #if DEBUG
      if isUITest {
        generation = UUID()
        if selectedAccount == UITestFiles.account, selectedSpace == UITestFiles.space,
          folder == UITestFiles.root
        {
          items = UITestFiles.rootItems
        }
        return
      }
    #endif
    await refreshFolder()
  }

  @discardableResult
  func refreshFolder() async -> Bool {
    guard !Task.isCancelled, contentIsReady, let account = selectedAccount,
      let space = selectedSpace
    else {
      return false
    }
    if isUITest { return true }
    guard let admission = try? appLock.captureAdmission() else { return false }
    favorites.cancel()
    let epoch = UUID()
    generation = epoch
    let requestedFolder = folder
    loading = true
    defer { if contentIsReady, generation == epoch { loading = false } }
    do {
      let client = makeBrowsingClient(account, admission: admission)
      let credential = try await credential(account)
      try appLock.require(admission)
      guard generation == epoch, selectedAccount == account, !Task.isCancelled else { return false }
      let result = try await network {
        try await client.children(in: space, folder: requestedFolder, credential: credential)
      }
      guard appLock.accepts(admission), generation == epoch, selectedAccount == account,
        selectedSpace == space, folder == requestedFolder, !Task.isCancelled
      else {
        return false
      }
      items = result
      indexDisplayedFolder()
      folderSignInFailureValue = nil
    } catch {
      guard appLock.accepts(admission), generation == epoch, selectedAccount == account,
        selectedSpace == space, folder == requestedFolder, !Task.isCancelled,
        !(error is CancellationError)
      else { return false }
      if let requestedFolder {
        galleryListings.evict(space: space, folder: requestedFolder)
        queueGallerySnapshot()
      }
      recordFolderReadFailure(error, for: account)
    }
    return true
  }

  func recordFolderReadFailure(_ error: any Error, for account: SavedAccount) {
    guard selectedAccount == account, selectedSpace != nil, !(error is CancellationError) else {
      return
    }
    let failure = userMessage(error)
    if account.oauth != nil, let sessionError = error as? OAuthSessionError {
      switch sessionError {
      case .invalidArchive, .interruptedRefresh, .bindingMismatch, .invalidToken, .invalidated,
        .refreshFailed, .persistenceFailed:
        folderSignInFailureValue = failure
        return
      default: break
      }
    }
    message = failure
  }

  func createFolder(name: String) async {
    guard contentIsReady, !isUITest, !loading, let account = selectedAccount,
      let space = selectedSpace
    else {
      return
    }
    guard let admission = try? appLock.captureAdmission() else { return }
    let epoch = generation
    let requestedFolder = folder
    loading = true
    defer { if contentIsReady, generation == epoch { loading = false } }
    do {
      let base = makeClient(account)
      let parent = requestedFolder ?? space.davRoot
      let target = try base.childURL(name: name, parent: parent, in: space)
      let client = try await ordinaryFileChangeClient(
        account, admission: admission, change: .createFolder, target: target, in: space
      ) { [weak self] in
        self?.generation == epoch && self?.folder == requestedFolder && self?.selectedSpace == space
      }
      let credential = try await credential(account)
      try appLock.require(admission)
      guard generation == epoch, selectedAccount == account else { return }
      try await network {
        try await client.createFolder(
          name: name, in: space, parent: requestedFolder, credential: credential)
      }
      guard contentIsReady, generation == epoch, folder == requestedFolder else { return }
      await refreshFolder()
    } catch { if contentIsReady, generation == epoch { message = userMessage(error) } }
  }

  func remove(_ item: CloudItem) async {
    guard contentIsReady, items.contains(item), !recoveryRequired else { return }
    guard contentIsReady, !isUITest, !loading, let account = selectedAccount,
      let space = selectedSpace
    else {
      return
    }
    guard let admission = try? appLock.captureAdmission() else { return }
    let epoch = generation
    let requestedFolder = folder
    loading = true
    defer { if contentIsReady, generation == epoch { loading = false } }
    do {
      let client: OpenCloudClient
      if item.isFolder {
        // Folder deletion has no bounded subtree preflight, so keep its usual connection.
        client = makeClient(account)
      } else {
        client = try await ordinaryFileChangeClient(
          account, admission: admission, change: .delete, target: item.url, in: space
        ) { [weak self] in
          self?.generation == epoch && self?.folder == requestedFolder
            && self?.selectedSpace == space
            && self?.items.contains(item) == true
        }
      }
      let credential = try await credential(account)
      try appLock.require(admission)
      guard generation == epoch, selectedAccount == account else { return }
      try await network { try await client.delete(item: item, in: space, credential: credential) }
      guard contentIsReady, generation == epoch, folder == requestedFolder else { return }
      await refreshFolder()
    } catch { if contentIsReady, generation == epoch { message = userMessage(error) } }
  }

  func rename(_ item: CloudItem, name: String) async throws {
    struct RenameFailure: LocalizedError {
      let message: String
      var errorDescription: String? { message }
    }
    try Task.checkCancellation()
    guard contentIsReady, !isUITest, !loading, !recoveryRequired, !recoveryInProgress,
      let account = selectedAccount, accounts.contains(account),
      let space = selectedSpace, spaces.contains(space), items.contains(item)
    else {
      throw RenameFailure(
        message: "This item is not available for renaming. Refresh and try again.")
    }
    let epoch = generation
    let requestedFolder = folder
    loading = true
    defer { if contentIsReady, generation == epoch { loading = false } }
    let credential: AccessCredential
    do {
      let destination = try makeClient(account).childURL(
        name: name, parent: item.url.deletingLastPathComponent(), in: space)
      let client = try await ordinaryFileChangeClient(
        account, admission: appLock.captureAdmission(),
        change: .move(to: destination, in: space.davRoot), target: item.url, in: space
      ) { [weak self] in
        self?.generation == epoch && self?.folder == requestedFolder && self?.selectedSpace == space
          && self?.items.contains(item) == true
      }
      credential = try await self.credential(account)
      try Task.checkCancellation()
      guard contentIsReady, generation == epoch, !recoveryRequired, !recoveryInProgress,
        selectedAccount == account, accounts.contains(account), selectedSpace == space,
        folder == requestedFolder, items.contains(item)
      else { throw CancellationError() }
      try await network {
        try await client.rename(item: item, name: name, in: space, credential: credential)
      }
      try Task.checkCancellation()
      guard contentIsReady, generation == epoch, !recoveryRequired, !recoveryInProgress,
        selectedAccount == account, accounts.contains(account), selectedSpace == space,
        folder == requestedFolder
      else { throw CancellationError() }
    } catch is CancellationError { throw CancellationError() } catch {
      throw RenameFailure(message: userMessage(error))
    }

    do {
      let readClient = try makeBrowsingClient(account, admission: appLock.captureAdmission())
      let refreshed = try await network {
        try await readClient.children(in: space, folder: requestedFolder, credential: credential)
      }
      try Task.checkCancellation()
      guard contentIsReady, generation == epoch, !recoveryRequired, !recoveryInProgress,
        selectedAccount == account, accounts.contains(account), selectedSpace == space,
        folder == requestedFolder
      else { throw CancellationError() }
      items = refreshed
      indexDisplayedFolder()
    } catch is CancellationError { throw CancellationError() } catch {
      if contentIsReady, generation == epoch, selectedAccount == account, selectedSpace == space,
        folder == requestedFolder, !recoveryRequired
      {
        message =
          "The item was renamed, but this folder could not be refreshed. Pull down to refresh."
      }
    }
  }

  func removeAccount(_ account: SavedAccount) async {
    guard contentIsReady, !isUITest, !recoveryInProgress, accounts.contains(account),
      let admission = try? appLock.captureAdmission()
    else { return }
    let id = UUID()
    let task = Task { @MainActor [self] in
      await removeAccountTransaction(account, admission: admission, requestID: id)
    }
    requestCancellations[id] = RequestLifetime(
      cancel: { task.cancel() }, wait: { await task.value })
    defer { requestCancellations[id] = nil }
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  private func removeAccountTransaction(
    _ account: SavedAccount, admission: AppLockController.Admission, requestID: UUID
  ) async {
    guard appLock.accepts(admission), !Task.isCancelled,
      !recoveryInProgress, accounts.contains(account)
    else { return }
    invalidateRecentsAdmission()
    recoveryInProgress = true
    defer { recoveryInProgress = false }
    cancelRequests(except: requestID)
    oauthCoordinator.cancel()
    oauthSessions.removeValue(forKey: account.id)?.invalidate()
    generation = UUID()
    selectedAccount = nil
    selectedSpace = nil
    spaces = []
    spaceDiscoveryValue = .notChecked
    items = []
    folder = nil
    breadcrumbs = []
    loading = false
    accounts = []
    recoveryRequired = true
    favorites.cancel(clear: true)
    cancelScopedFeatureWork()
    do {
      await library.cancelAll(accountID: account.id)
      await drainFavorites()
      await drainRecents()
      await drainScopedFeatureWork()
      try appLock.require(admission)
      let remaining = try storage.remove(accountID: account.id)
      accountAccents.removeValue(forKey: account.id)
      library.forgetRemovedAccount(account.id)
      onlinePreview.forgetRemovedAccount(account.id)
      try appLock.require(admission)
      accounts = remaining
      if preferredAccountID == account.id { preferredAccountID = nil }
      try appLock.require(admission)
      recoveryRequired = false
      if let next = preferredAccount { await selectAccount(next) }
    } catch {
      if appLock.accepts(admission) {
        recoveryRequired = true
        message =
          "Account removal could not finish. Unlock your device, then retry account recovery."
      }
    }
  }

  func download(_ item: CloudItem, scene: AppLockSceneState.ID? = nil) async {
    guard contentIsReady, !isUITest, !recoveryRequired, items.contains(item),
      let account = selectedAccount, let space = selectedSpace
    else { return }
    guard let admission = try? appLock.captureAdmission() else { return }
    let epoch = generation
    let sceneRevision = scene.flatMap { appLock.ownerSceneRevision($0) }
    do {
      let authorization = try await credential(account)
      try appLock.require(admission)
      guard generation == epoch, selectedAccount == account, selectedSpace == space else { return }
      let request = try makeClient(account).downloadRequest(
        for: item, in: space, credential: authorization)
      guard !recoveryRequired, selectedAccount == account, selectedSpace == space,
        items.contains(item)
      else { return }
      let browsingDownloader =
        browsingCertificate != nil || browsingDisallowsCellular || browsingWiFiRoute != nil
        ? browsingTransport(account, admission: admission).downloader(
          for: item.url, in: space.davRoot) : nil
      library.download(
        item: item, space: space, account: account, request: request, using: browsingDownloader,
        continuationIsCurrent: { [weak self] in
          guard let self, let scene, let sceneRevision else { return false }
          return self.appLock.ownerSceneRevision(scene) == sceneRevision
            && self.generation == epoch && self.selectedAccount == account
            && self.selectedSpace == space && !self.recoveryRequired
        })
    } catch {
      if appLock.accepts(admission), generation == epoch { message = userMessage(error) }
    }
  }

  func makeClient(_ account: SavedAccount) -> OpenCloudClient {
    OpenCloudClient(
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName))
  }

  func credential(_ account: SavedAccount, refreshOAuth: Bool = true) async throws
    -> AccessCredential
  {
    let expected = generation
    let credential = try await registeredOperation { admission in
      try await self.credentialTransaction(
        account, admission: admission, refreshOAuth: refreshOAuth)
    }
    guard contentIsReady, generation == expected, !recoveryRequired, !recoveryInProgress,
      selectedAccount == account, accounts.contains(account)
    else { throw CancellationError() }
    return credential
  }

  private func credentialTransaction(
    _ account: SavedAccount, admission: AppLockController.Admission, refreshOAuth: Bool
  ) async throws -> AccessCredential {
    try appLock.require(admission)
    guard !isUITest, !recoveryRequired, accounts.contains(account), selectedAccount == account
    else {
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
      let access = appLock
      session = try OAuthSession(
        archive: storage.oauthArchive(account: account), binding: binding,
        prepareForUse: {
          try access.require(admission)
          try storage.beginOAuthUse(account: account)
        },
        persist: {
          try access.require(admission)
          try storage.updateOAuthArchive($0, account: account)
        })
      oauthSessions[account.id] = session
    }
    let token: String
    do {
      if refreshOAuth {
        token = try await session.freshAccessToken()
      } else {
        token = try session.cachedAccessToken()
      }
    } catch OAuthSessionError.busy {
      throw OAuthSessionError.busy
    } catch OAuthSessionError.refreshRequired {
      throw OAuthSessionError.refreshRequired
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      session.invalidate()
      if oauthSessions[account.id] === session { oauthSessions[account.id] = nil }
      throw error
    }
    try appLock.require(admission)
    guard !recoveryRequired, generation == epoch, selectedAccount == account,
      accounts.contains(account)
    else { throw CancellationError() }
    try storage.requireSavedOAuthAccount(account)
    return .bearer(token)
  }

  func connectWithBrowser(
    server: String, administratorClientID: String?,
    presenting: UIViewController, prefersPrivateBrowser: Bool,
    discovery: OIDCDiscovery,
    reauthorizing account: SavedAccount? = nil
  ) async -> Bool {
    do {
      return try await registeredOperation { admission in
        await self.connectWithBrowserTransaction(
          server: server, administratorClientID: administratorClientID,
          presenting: presenting, prefersPrivateBrowser: prefersPrivateBrowser,
          discovery: discovery, admission: admission, reauthorizing: account)
      }
    } catch { return false }
  }

  private func connectWithBrowserTransaction(
    server: String, administratorClientID: String?, presenting: UIViewController,
    prefersPrivateBrowser: Bool, discovery: OIDCDiscovery, admission: AppLockController.Admission,
    reauthorizing existingAccount: SavedAccount?
  ) async -> Bool {
    guard appLock.accepts(admission) else { return false }
    guard contentIsReady, !loading, !recoveryRequired, !isUITest else { return false }
    guard let url = URL(string: server.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      message = "Enter your HTTPS server address."
      return false
    }
    loading = true
    favorites.cancel()
    let epoch = UUID()
    generation = epoch
    defer { if contentIsReady, generation == epoch { loading = false } }
    do {
      let previous = try existingAccount.map { account in
        guard selectedAccount == account, accounts.contains(account) else {
          throw OAuthSessionError.identityNotVerified
        }
        let saved = try account.requiredOAuthBinding()
        guard saved.verifiedServerUserID != nil else {
          throw OAuthSessionError.identityNotVerified
        }
        return saved
      }
      let clientID = previous?.clientID ?? administratorClientID
      let configuration = try await network {
        try await discovery.discover(server: url, administratorClientID: clientID)
      }
      try Task.checkCancellation()
      guard contentIsReady, generation == epoch, !recoveryRequired else {
        throw CancellationError()
      }
      if let previous {
        let discoveredBinding = OAuthSessionBinding(
          accountID: previous.accountID, server: configuration.server,
          issuer: configuration.issuer, clientID: configuration.clientID,
          authorizationEndpoint: configuration.authorizationEndpoint,
          tokenEndpoint: configuration.tokenEndpoint,
          verifiedServerUserID: previous.verifiedServerUserID)
        guard previous == discoveredBinding else { throw OAuthSessionError.identityNotVerified }
      }
      let result = try await oauthCoordinator.signIn(
        configuration: configuration, presenting: presenting,
        prefersPrivateBrowser: prefersPrivateBrowser)
      try Task.checkCancellation()
      guard contentIsReady, generation == epoch, !recoveryRequired else {
        throw CancellationError()
      }
      func binding(verifiedServerUserID: String? = nil) -> OAuthSessionBinding {
        OAuthSessionBinding(
          accountID: result.accountID, server: result.server,
          issuer: result.issuer, clientID: result.clientID,
          authorizationEndpoint: configuration.authorizationEndpoint,
          tokenEndpoint: configuration.tokenEndpoint, verifiedServerUserID: verifiedServerUserID)
      }
      let provisional = SavedAccount(
        id: result.accountID, server: result.server, username: "",
        displayName: result.server.host ?? "OpenCloud", oauth: binding())
      let initialArchive = try OAuthSession.bind(
        archive: result.serializedAuthState, binding: binding())
      let client = makeClient(provisional)
      let profileClient = CurrentProfileClient(server: result.server)
      let credential = AccessCredential.bearer(result.accessToken)
      let (discovered, reportedProfile) = try await network {
        async let spaces = client.listSpaces(credential: credential)
        async let profile = Self.optionalProfile(profileClient, credential: credential)
        return try await (spaces, profile)
      }
      try Task.checkCancellation()
      guard contentIsReady, generation == epoch, !recoveryRequired else {
        throw CancellationError()
      }
      let profile = reportedProfile.flatMap {
        $0.server.absoluteString.utf8.elementsEqual(result.server.absoluteString.utf8) ? $0 : nil
      }
      let account: SavedAccount
      let archive: Data
      if let existingAccount, let previous {
        guard let profile,
          previous.matchesVerifiedIdentity(
            server: profile.server, userID: profile.userID), selectedAccount == existingAccount,
          accounts.contains(existingAccount), appLock.accepts(admission)
        else { throw OAuthSessionError.identityNotVerified }
        account = existingAccount
        archive = try OAuthSession.bind(archive: result.serializedAuthState, binding: previous)
      } else if let profile {
        let validatedBinding = binding(verifiedServerUserID: profile.userID)
        account = SavedAccount(
          id: provisional.id, server: provisional.server, username: "",
          displayName: profile.displayName ?? provisional.displayName, oauth: validatedBinding)
        archive = try OAuthSession.bind(
          archive: result.serializedAuthState, binding: validatedBinding)
      } else {
        account = provisional
        archive = initialArchive
      }
      if existingAccount != nil {
        guard let profile else { throw OAuthSessionError.identityNotVerified }
        oauthSessions.removeValue(forKey: account.id)?.invalidate()
        try storage.saveReauthorizedOAuthArchive(
          archive, account: account, verifiedProfile: profile)
      } else {
        try storage.insertOAuthArchive(archive, account: account)
        do { try storage.write(accounts + [account], preferring: account.id) } catch {
          try storage.removeOAuthArchive(accountID: account.id)
          throw error
        }
        accounts.append(account)
        library.admit(account.id)
        preferredAccountID = account.id
      }
      invalidateRecentsAdmission()
      library.selectAccount(account.id)
      selectedAccount = account
      spaces = discovered
      spaceDiscoveryValue = .loaded
      folderSignInFailureValue = nil
      selectedSpace = nil
      items = []
      breadcrumbs = []
      folder = nil
      // The same SavedAccount can start a different browser sign-in.
      // A route or client identity belongs only to the sign-in that selected it.
      browsingWiFiRoute = nil
      browsingCertificate = nil
      browserSignInRevision = UUID()
      galleryWriter?.cancel()
      galleryListings = GalleryListings()
      galleryLoaded = true
      try? galleryCatalog?.remove()
      return true
    } catch {
      if contentIsReady, generation == epoch, !(error is CancellationError) {
        message = userMessage(error)
      }
      return false
    }
  }

  private nonisolated static func optionalProfile(
    _ client: CurrentProfileClient, credential: AccessCredential
  ) async -> AuthenticatedCurrentProfile? {
    await withTaskGroup(of: Optional<AuthenticatedCurrentProfile>.self) { tasks in
      tasks.addTask { try? await client.read(credential: credential) }
      tasks.addTask {
        try? await Task.sleep(for: .seconds(3))
        return nil
      }
      let result = await tasks.next()
      tasks.cancelAll()
      return result ?? nil
    }
  }

  var contextGeneration: UUID { generation }

  func installSearchLocation(
    _ location: SearchLocation, context: AccountSearchContext,
    preservingFavoritesWork: Bool = false,
    verifiedFolderChildren: [CloudItem]? = nil
  ) throws {
    try Task.checkCancellation()
    guard searchContextIsCurrent(context), location.accountID == context.account.id,
      location.parentItems.contains(location.item),
      verifiedFolderChildren == nil
        || (location.item.isFolder && !location.item.isEncryptedBoundary)
    else { throw AccountSearchError.unavailable }
    if !preservingFavoritesWork { favorites.cancel() }
    cancelRequests()
    generation = UUID()
    loading = false
    spaces.removeAll { $0.id == location.space.id }
    spaces.append(location.space)
    selectedSpace = location.space
    folder = location.parentFolder
    breadcrumbs = location.breadcrumbs.map { ($0.name, $0.url, $0.itemID) }
    if let verifiedFolderChildren {
      folder = location.item.url
      breadcrumbs.append((location.item.name, location.item.url, location.item.id))
      items = verifiedFolderChildren
    } else {
      items = location.parentItems
    }
    indexDisplayedFolder()
  }

  func installWorkflowFolder(
    _ binding: WorkflowFolderBinding, verified: VerifiedWorkflowFolder,
    context: AccountSearchContext
  ) throws {
    try Task.checkCancellation()
    let matching = spaces.filter { $0.id.utf8.elementsEqual(binding.space.id.utf8) }
    guard searchContextIsCurrent(context), !loading,
      let children = verified.children, !verified.breadcrumbs.isEmpty,
      matching.count == 1, let space = matching.first,
      FileVersionsContext.sameSpace(space, binding.space)
    else { throw WorkflowFolderError.unavailable }
    favorites.cancel()
    cancelRequests()
    generation = UUID()
    selectedSpace = space
    folder = binding.folder
    breadcrumbs = verified.breadcrumbs.map { ($0.name, $0.url, $0.itemID) }
    items = children
    indexDisplayedFolder()
  }

  func beginRelocation(generation expected: UUID) throws {
    try Task.checkCancellation()
    guard contentIsReady, generation == expected, !loading else { throw CancellationError() }
    loading = true
  }

  func endRelocation(generation expected: UUID) {
    if generation == expected { loading = false }
  }

  func publishRelocationItems(_ result: [CloudItem], generation expected: UUID) {
    if contentIsReady, generation == expected {
      items = result
      indexDisplayedFolder()
    }
  }

  func network<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value)
    async throws -> Value
  {
    try await registeredOperation { _ in try await operation() }
  }

  func readLocalOCNote(
    _ urls: [URL], access: LocalOCNoteAccess, revision: UUID,
    requireCurrentAttempt: @escaping @Sendable () throws -> Void
  ) async throws -> Data {
    try await registeredOperation { _ in
      try await OCNoteImport.read(
        selection: urls,
        requireCurrentScene: {
          guard self.isLocalOCNoteReadCurrent(access, revision: revision) else {
            throw CancellationError()
          }
        }, requireCurrentAttempt: requireCurrentAttempt)
    }
  }

  func readSavedPhotoDetails(_ scope: SavedPhotoDetailsAccess) async throws
    -> SavedPhotoDetailsMetadata?
  {
    try await registeredOperation { _ in
      guard scope.isCurrent(in: self, records: self.library.offline),
        let bytes = scope.record.item.size
      else { return nil }
      let file = try self.library.previewURL(scope.record)
      let reader = Task.detached(priority: .utility) {
        try SavedPhotoDetailsAccess.readFile(file, expectedLength: bytes)
      }
      let result = try await withTaskCancellationHandler {
        try await reader.value
      } onCancel: {
        reader.cancel()
      }
      try Task.checkCancellation()
      return scope.isCurrent(in: self, records: self.library.offline) ? result : nil
    }
  }

  func exportLocalOCNote(
    bytes: Data, basename: String, selection: [URL], access: LocalOCNoteAccess, revision: UUID,
    requireCurrentAttempt: @escaping @Sendable () throws -> Void
  ) async throws -> String {
    let saved = try await registeredOperation(
      onRetired: { _, _ in OCNoteExportError.publishUncertain },
      { _ in
        try await OCNoteExport.save(
          bytes: bytes, basename: basename, selection: selection,
          requireCurrentScene: {
            guard self.isLocalOCNoteReadCurrent(access, revision: revision) else {
              throw CancellationError()
            }
          }, requireCurrentAttempt: requireCurrentAttempt)
      })
    guard !Task.isCancelled, isLocalOCNoteReadCurrent(access, revision: revision) else {
      throw OCNoteExportError.publishUncertain
    }
    return saved
  }

  /// A completed write may need reconciliation when its result can no longer be published.
  func networkMutation<Receipt: Sendable>(
    _ operation: @escaping @Sendable () async throws -> Receipt,
    onRetired: @MainActor (Receipt) -> any Error
  ) async throws -> Receipt {
    try await registeredOperation(
      onRetired: { receipt, _ in onRetired(receipt) },
      { _ in
        try await operation()
      })
  }

  /// The outer native-auth continuation and inner request stay owned until actual return.
  private func registeredOperation<Value: Sendable>(
    onRetired: @MainActor (Value, any Error) -> any Error = { _, error in error },
    _ operation: @escaping @MainActor @Sendable (AppLockController.Admission) async throws -> Value
  ) async throws -> Value {
    let admission = try appLock.captureAdmission()
    let access = appLock
    let id = UUID()
    let task = Task {
      try access.require(admission)
      return try await operation(admission)
    }
    requestCancellations[id] = RequestLifetime(
      cancel: { task.cancel() }, wait: { _ = try? await task.value })
    defer { requestCancellations[id] = nil }
    let value = try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
    do { try appLock.require(admission) } catch { throw onRetired(value, error) }
    return value
  }

  private func cancelRequests(except excluded: UUID? = nil) {
    for (id, lifetime) in requestCancellations where id != excluded { lifetime.cancel() }
    // Cancelled cooperative or noncooperative work stays joinable until its real terminal return.
  }

  private func cancelScopedFeatureWork() {
    guestInvitations.cancel()
    guestInvitations.management.cancel()
    notificationDismissals.sealPresentation()
    trashPurges.cancelActive()
    folderBackupRuns.cancel()
    ordinaryFileDownloads.cancel()
  }

  private func drainScopedFeatureWork() async {
    #if RAIUN_VAULT_LINKED
      await encryptedSpaceBrowser.drain()
    #endif
    await guestInvitations.drain()
    await notificationDismissals.drain()
    await trashPurges.drain()
    await folderBackupRuns.drain()
    await ordinaryFileDownloads.drain()
  }

  private func userMessage(_ error: Error) -> String {
    if let issue = error as? WiFiRouteNetwork.SetupError, let message = issue.errorDescription {
      return message
    }
    if error as? OrdinaryFileChangeTransport.WriteError == .outcomeUncertain {
      return String(localized: "The server may have saved the change. Refresh before trying again.")
    }
    if error is CancellationError { return "The operation was cancelled." }
    if error is LocalStorageError { return "Unlock your device to access this account." }
    if let cloudError = error as? CloudError { return cloudError.localizedDescription }
    if let discoveryError = error as? OIDCDiscoveryError {
      if discoveryError == .clientIDRequired(dynamicRegistrationAvailable: true) {
        return String(
          localized: """
            Raiun could not register for browser sign-in. In Administrator settings, \
            enter an iOS client ID registered for app.raiun.ios:/oauth.
            """
        )
      }
      if discoveryError == .clientIDRequired(dynamicRegistrationAvailable: false) {
        return String(
          localized:
            "Enter an administrator-provided iOS client ID registered for app.raiun.ios:/oauth."
        )
      }
      return discoveryError.localizedDescription
    }
    if let oauthError = error as? OAuthCoordinatorError { return oauthError.localizedDescription }
    if let sessionError = error as? OAuthSessionError { return sessionError.localizedDescription }
    return
      "The operation could not finish. Check your connection, account and server permissions, then try again."
  }
}
