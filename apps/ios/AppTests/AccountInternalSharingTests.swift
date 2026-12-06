#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class AccountInternalSharingTests: XCTestCase {
    private enum Action: CaseIterable, Sendable { case search, create, revoke }
    private struct Inputs: Sendable {
      let page: RecipientSearchPage
      let recipient: ShareRecipient
      let row: ItemShareRow
    }

    func testSampleAccountRejectsEveryInternalActionBeforeCredentialsAndPreservesFiles()
      async throws
    {
      let inputs = try await verifiedInputs()
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      // This is also the exact account/Space/items used by the paired public-link
      // fixture. Its opt-in must never admit internal sharing or real credentials.
      await assertRefused(store, context: context, inputs: inputs, expected: .sampleAccount)
      assertOriginalBrowser(store)
      XCTAssertTrue(store.sharingContextIsCurrent(context))
    }

    func testDepartedAccountRejectsEveryInternalActionBeforeSampleAdmission() async throws {
      let inputs = try await verifiedInputs()
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      store.adoptUITest(
        account: otherAccount, space: UITestFiles.space, items: [], sampleMode: true)
      await assertRefused(store, context: context, inputs: inputs, expected: .unavailable)
      XCTAssertEqual(store.selectedAccount, otherAccount)
      XCTAssertTrue(store.items.isEmpty)
      assertNoFileEffects(store)
    }

    func testReturningToSameAccountAndFilesDoesNotReviveOldSharingContext() async throws {
      let inputs = try await verifiedInputs()
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      store.adoptUITest(
        account: otherAccount, space: UITestFiles.space, items: [], sampleMode: true)
      await store.selectAccount(otherAccount)
      // Reinstate the original fixture without changing the real selection
      // generation advanced above. Equal account/files cannot revive the receipt.
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items,
        sampleMode: true)
      XCTAssertFalse(store.sharingContextIsCurrent(context))
      await assertRefused(store, context: context, inputs: inputs, expected: .unavailable)
      assertOriginalBrowser(store)
    }

    func testLeavingAndReturningToFolderDoesNotReviveOldSharingContext() async throws {
      let inputs = try await verifiedInputs()
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      await store.goBack()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items,
        sampleMode: true)
      await assertRefused(store, context: context, inputs: inputs, expected: .unavailable)
      assertOriginalBrowser(store)
    }

    func testUnknownAndEncryptedTargetsRefuseAllInternalActions() async throws {
      let inputs = try await verifiedInputs()
      let store = fixture()
      let session = try XCTUnwrap(store.searchContext())
      let unknown = CloudItem(
        id: "absent", name: "Absent.txt",
        url: UITestFiles.root.appendingPathComponent("Absent.txt"),
        isFolder: false, size: 10, modifiedAt: nil, etag: "\"synthetic\"")
      await assertRefused(
        store,
        context: ItemSharingContext(session: session, item: unknown, space: UITestFiles.space),
        inputs: inputs, expected: .unavailable)
      assertOriginalBrowser(store)
      let encrypted = CloudItem(
        id: "vault", name: "Private", url: UITestFiles.root.appendingPathComponent("Private"),
        isFolder: true, size: nil, modifiedAt: nil, etag: nil, isEncryptedBoundary: true)
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [encrypted], sampleMode: true
      )
      let encryptedSession = try XCTUnwrap(store.searchContext())
      await assertRefused(
        store,
        context: ItemSharingContext(
          session: encryptedSession, item: encrypted, space: UITestFiles.space),
        inputs: inputs, expected: .unavailable)
      XCTAssertEqual(store.items, [encrypted])
      assertNoFileEffects(store)
    }

    func testReplacedResourceCannotUseCapturedInternalSharingContext() async throws {
      let inputs = try await verifiedInputs()
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      let replacement = CloudItem(
        id: "replacement", name: target.name, url: target.url, isFolder: false,
        size: target.size, modifiedAt: nil, etag: "\"replacement\"")
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: [replacement],
        sampleMode: true)
      await assertRefused(store, context: context, inputs: inputs, expected: .unavailable)
      XCTAssertEqual(store.items, [replacement])
      assertNoFileEffects(store)
    }

    func testPreCancelledInternalActionsStopBeforeSampleOrCredentialAdmission() async throws {
      let inputs = try await verifiedInputs()
      let store = fixture()
      let context = try XCTUnwrap(store.sharingContext(for: target))
      for action in Action.allCases {
        let operation = Task {
          withUnsafeCurrentTask { $0?.cancel() }
          try await invoke(action, store: store, context: context, inputs: inputs)
        }
        do {
          try await operation.value
          XCTFail("A pre-cancelled internal-sharing action must stop before admission.")
        } catch { XCTAssertTrue(error is CancellationError) }
      }
      assertOriginalBrowser(store)
      XCTAssertTrue(store.sharingContextIsCurrent(context))
    }

    private var target: CloudItem { UITestFiles.items[2] }
    private var otherAccount: SavedAccount {
      SavedAccount(
        id: "22222222-2222-4222-8222-222222222222",
        server: URL(string: "https://other.example.invalid")!, username: "other",
        displayName: "Other")
    }

    private func fixture() -> AppStore {
      let store = AppStore()
      store.adoptUITest(
        account: UITestFiles.account, space: UITestFiles.space, items: UITestFiles.items,
        sampleMode: true)
      return store
    }

    private func invoke(
      _ action: Action, store: AppStore, context: ItemSharingContext, inputs: Inputs
    ) async throws {
      switch action {
      case .search: _ = try await store.searchShareRecipients(query: "Synthetic", context: context)
      case .create:
        _ = try await store.createInternalShare(
          inputs.recipient, permissions: 1, recipientContext: inputs.page.context, context: context)
      case .revoke: _ = try await store.revokeInternalShare(inputs.row, context: context)
      }
    }

    private func assertRefused(
      _ store: AppStore, context: ItemSharingContext, inputs: Inputs, expected: AccountSharingError
    ) async {
      for action in Action.allCases {
        do {
          try await invoke(action, store: store, context: context, inputs: inputs)
          XCTFail("An unadmitted internal-sharing action must stop before external effects.")
        } catch {
          guard let actual = error as? AccountSharingError else {
            XCTFail("Expected an account boundary refusal before credential or request effects.")
            continue
          }
          switch (actual, expected) {
          case (.sampleAccount, .sampleAccount), (.unavailable, .unavailable): break
          default: XCTFail("The account boundary returned the wrong refusal.")
          }
        }
      }
    }

    private func assertOriginalBrowser(_ store: AppStore) {
      XCTAssertEqual(store.selectedAccount, UITestFiles.account)
      XCTAssertEqual(store.selectedSpace, UITestFiles.space)
      XCTAssertEqual(store.folder, UITestFiles.root)
      XCTAssertEqual(store.items, UITestFiles.items)
      assertNoFileEffects(store)
    }

    private func assertNoFileEffects(_ store: AppStore) {
      XCTAssertTrue(store.library.offline.isEmpty)
      XCTAssertTrue(store.library.transfers.isEmpty)
      XCTAssertNil(store.message)
    }

    private func verifiedInputs() async throws -> Inputs {
      let account = CloudAccount(
        id: UITestFiles.account.id, server: UITestFiles.server, displayName: "Synthetic")
      let transport = InternalSharingInputTransport(item: target, space: UITestFiles.space)
      let credential = AccessCredential.bearer("internal-sharing-input-fixture-only")
      let page = try await RecipientSearchClient(account: account, transport: transport).search(
        query: "Synthetic", for: target, in: UITestFiles.space, credential: credential)
      let inspection = try await ItemSharingClient(account: account, transport: transport).inspect(
        target, in: UITestFiles.space, credential: credential)
      return Inputs(
        page: page, recipient: try XCTUnwrap(page.recipients.first),
        row: try XCTUnwrap(inspection.rows.first))
    }
  }

  /// Mints immutable inputs through real clients/parsers. Only this test target
  /// uses the transport; no socket, credential store or action route is available.
  private struct InternalSharingInputTransport: HTTPTransport {
    let item: CloudItem
    let space: CloudSpace

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      try Task.checkCancellation()
      let server = UITestFiles.server
      guard let url = request.url,
        request.value(forHTTPHeaderField: "Authorization")
          == "Bearer internal-sharing-input-fixture-only"
      else { throw CloudError.invalidEndpoint }
      let body: Data
      var status = 200
      switch (request.httpMethod, url.absoluteString) {
      case (
        "GET",
        server.appendingPathComponent("ocs/v1.php/cloud/capabilities").absoluteString
          + "?format=json"
      ):
        body = try ocs(["capabilities": ["files_sharing": ["api_enabled": true]]])
      case ("GET", server.appendingPathComponent("graph/v1.0/me/drives").absoluteString):
        body = try JSONSerialization.data(withJSONObject: [
          "value": [
            [
              "id": space.id, "name": space.name,
              "root": ["id": space.rootItemID, "webDavUrl": space.davRoot.absoluteString],
            ]
          ]
        ])
      case ("PROPFIND", space.davRoot.absoluteString):
        status = 207
        body = Data(
          """
          <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
          <d:response><d:href>\(space.davRoot.absoluteString)</d:href><d:propstat><d:prop>
          <oc:fileid>\(space.rootItemID)</oc:fileid><d:resourcetype><d:collection/></d:resourcetype><v:integrity-id/>
          </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
          <d:response><d:href>\(item.url.absoluteString)</d:href><d:propstat><d:prop>
          <oc:fileid>\(item.id)</oc:fileid><oc:name>Project plan.pdf</oc:name><d:resourcetype/>
          <d:getcontentlength>2400000</d:getcontentlength><d:getetag>&quot;fixture-1&quot;</d:getetag><v:integrity-id/>
          </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
          """.utf8)
      case (
        "GET",
        server.appendingPathComponent("ocs/v2.php/apps/files_sharing/api/v1/shares").absoluteString
          + "?format=json&space=project-plan"
      ):
        body = try ocs([
          [
            "id": "synthetic-grant", "share_type": 0, "share_with": "synthetic-person",
            "item_source": item.id, "item_type": "file", "permissions": 1,
          ]
        ])
      case (
        "GET",
        server.appendingPathComponent("ocs/v2.php/apps/files_sharing/api/v1/sharees").absoluteString
          + "?format=json&itemType=file&search=Synthetic&page=1&perPage=50"
      ):
        body = try ocs([
          "users": [
            [
              "label": "Synthetic Person",
              "value": ["shareWith": "synthetic-person", "shareType": 0],
            ]
          ]
        ])
      default: throw CloudError.invalidEndpoint
      }
      guard body.count <= maximumResponseBytes else { throw CloudError.responseTooLarge }
      return HTTPResponse(status: status, body: body)
    }

    private func ocs(_ value: Any) throws -> Data {
      try JSONSerialization.data(withJSONObject: [
        "ocs": ["meta": ["statuscode": 100], "data": value]
      ])
    }
  }
#endif
