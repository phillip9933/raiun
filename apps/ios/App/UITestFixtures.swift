#if DEBUG
  import Foundation
  import RaiunCore

  // DEV-LIMIT(IOS-001): One fixed dataset for ordinary synthetic UI journeys.
  enum UITestFiles {
    static let server = URL(string: "https://cloud.example.invalid")!
    static let root = server.appendingPathComponent("dav/spaces/personal", isDirectory: true)
    static let account = SavedAccount(
      id: "11111111-1111-4111-8111-111111111111",
      server: server, username: "alex", displayName: "Alex Morgan")
    static let space = CloudSpace(
      id: "personal", name: "Personal", davRoot: root, rootItemID: "root", isPersonal: true)
    static let items = [
      CloudItem(
        id: "documents", name: "Documents", url: root.appendingPathComponent("Documents/"),
        isFolder: true,
        size: nil, modifiedAt: nil, etag: nil),
      CloudItem(
        id: "photos", name: "Photos", url: root.appendingPathComponent("Photos/"), isFolder: true,
        size: nil, modifiedAt: nil, etag: nil),
      CloudItem(
        id: "project-plan", name: "Project plan.pdf",
        url: root.appendingPathComponent("Project plan.pdf"), isFolder: false,
        size: 2_400_000, modifiedAt: detailsFixtureModifiedDate, etag: "\"fixture-1\"",
        listedContentType: "application/pdf"),
      CloudItem(
        id: "travel-photo", name: "Autumn in Kyoto.jpg",
        url: root.appendingPathComponent("Autumn in Kyoto.jpg"), isFolder: false,
        size: 5_100_000, modifiedAt: nil, etag: "\"fixture-2\"", listedContentType: "image/jpeg"),
      CloudItem(
        id: "notes", name: "Meeting notes – November.txt",
        url: root.appendingPathComponent("Meeting notes.txt"), isFolder: false,
        size: 8_600, modifiedAt: nil, etag: "\"fixture-3\""),
    ]

    private static var detailsFixtureModifiedDate: Date? {
      guard ProcessInfo.processInfo.arguments.contains("--ui-details-file-display-test")
      else { return nil }
      return Date(timeIntervalSince1970: 1_700_000_000)
    }

    static var rootItems: [CloudItem] {
      ProcessInfo.processInfo.arguments.contains("--ui-dock-underlap-test")
        ? dockUnderlapItems : items
    }

    // DEV-LIMIT(IOS-028): enough synthetic items to scroll the dock test past several screens.
    static var dockUnderlapItems: [CloudItem] {
      items
        + (0..<24).map { index in
          let number = String(format: "%02d", index)
          let label = "Underlap item \(number).txt"
          return CloudItem(
            id: "dock-underlap-\(number)", name: label, url: root.appendingPathComponent(label),
            isFolder: false, size: Int64(1_000 + index), modifiedAt: nil,
            etag: "\"underlap-\(number)\"")
        }
    }

    static func recentOpenServices() throws -> RecentsServices {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "raiun-ui-recents-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let cloud = CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName)
      let item = items[2]
      let store = try RecentFilesStore(root: root)
      let record = OfflineRecord(accountID: account.id, item: item, spaceID: space.id)
      try store.record(account: cloud, record: record, presentedAt: .now)
      let location = SearchLocation.fixtureAtSpaceRoot(
        accountID: account.id, space: space, items: items, selected: item)
      return RecentsServices(
        disk: try RecentsDisk(root: root), authorization: { .bearer("fixture-only") },
        resolve: { locator, _ in
          guard locator.accountID == cloud.id, locator.server == cloud.server,
            locator.spaceID == location.space.id, locator.resourceID == item.id,
            locator.url == item.url
          else { throw AccountRecentsError.unavailable }
          return location
        })
    }
  }

  // DEV-LIMIT(IOS-010): A fixed read-only listing; no service or cache override.
  enum FavoritesLayoutUITestFixture {
    @MainActor
    static func enabled(in store: AppStore, context: AccountSearchContext) -> Bool {
      let arguments = ProcessInfo.processInfo.arguments
      return store.isUITest && arguments.contains("--ui-testing")
        && arguments.contains("--ui-favorites-layout-test")
        && context.account == UITestFiles.account
    }

    static func listing() throws -> FavoritesListing {
      let locators = UITestFiles.items.filter { !$0.isFolder }.map { item in
        FavoriteLocator.layoutFixture(
          accountID: UITestFiles.account.id, space: UITestFiles.space, item: item)
      }
      return try FavoritesListing(
        locators: locators, fetchedAt: Date(timeIntervalSince1970: 1_767_225_600))
    }
  }

  extension AppStore {
    // DEV-LIMIT(IOS-001): No saved-account restoration, network or Keychain use.
    func installUITestFixtures() {
      let arguments = ProcessInfo.processInfo.arguments
      let verifiedSignIn = arguments.contains("--ui-space-verified-sign-in-required")
      if verifiedSignIn || arguments.contains("--ui-space-sign-in-required") {
        var account = UITestFiles.account
        if verifiedSignIn {
          account.oauth = OAuthSessionBinding(
            accountID: account.id, server: account.server, issuer: "https://id.example.invalid",
            clientID: "test-ios-client",
            authorizationEndpoint: URL(string: "https://id.example.invalid/authorize")!,
            tokenEndpoint: URL(string: "https://id.example.invalid/token")!,
            verifiedServerUserID: "sample-profile-id")
        }
        adoptUITest(
          account: account, space: nil, items: [],
          discovery: .failed(
            OAuthSessionError.invalidArchive.localizedDescription, needsSignIn: true))
        return
      }
      if ProcessInfo.processInfo.arguments.contains("--ui-space-discovery-failure") {
        adoptUITest(
          account: UITestFiles.account, space: nil, items: [],
          discovery: .failed(CloudError.invalidResponse.localizedDescription))
        return
      }
      let items = UITestFiles.rootItems
      adoptUITest(account: UITestFiles.account, space: UITestFiles.space, items: items)
      if arguments.contains("--ui-offline-actions"), selectedAccount == UITestFiles.account,
        let plan = items.first(where: { $0.id == "project-plan" })
      {
        library.installOfflineActionsFixture(
          OfflineRecord(
            id: "offline-project-plan", accountID: UITestFiles.account.id,
            item: plan, spaceID: UITestFiles.space.id,
            savedAt: Date(timeIntervalSince1970: 1_767_225_600)))
      }
      if arguments.contains("--ui-recents-open-test"),
        let services = try? UITestFiles.recentOpenServices()
      {
        recents.installTestServices(services, sampleAccount: UITestFiles.account)
      }
      guard ProcessInfo.processInfo.arguments.contains("--ui-storm-transfers-test") else { return }
      let local = TransferEntry(
        id: "storm-local", accountID: UITestFiles.account.id, item: UITestFiles.items[2],
        space: UITestFiles.space, startedAt: .distantPast, status: .downloading,
        received: 600_000)
      let other = TransferEntry(
        id: "storm-other", accountID: "storm-other-account", item: UITestFiles.items[3],
        space: UITestFiles.space, startedAt: .distantPast, status: .downloading,
        received: 10)
      library.installStormTransferFixture([local, other])
    }
  }
#endif
