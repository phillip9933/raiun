#if RAIUN_VAULT_LINKED
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class VaultTextEditorSessionTests: XCTestCase {
    func testCloseNeedsCurrentWholeDocumentConfirmation() async throws {
      var edit = try await editor()
      XCTAssertTrue(edit.canClose(discarding: nil))
      XCTAssertTrue(edit.replaceText("draft", on: edit.source.pageID))
      let requested = edit.source.revision
      XCTAssertFalse(edit.canClose(discarding: nil))
      XCTAssertTrue(edit.canClose(discarding: requested))
      XCTAssertTrue(edit.canSave(closing: requested))
      edit.busy = true
      XCTAssertFalse(edit.canClose(discarding: requested))
      XCTAssertFalse(edit.canSave(closing: requested))
      XCTAssertFalse(edit.replaceText("stale", on: edit.source.pageID))
      edit.didFailLocalChange()
      XCTAssertTrue(edit.localSaveFailed)
      XCTAssertTrue(edit.hasEdits)
      XCTAssertEqual(edit.bytes, Data("draft".utf8))
      XCTAssertFalse(edit.canClose(discarding: nil))
      XCTAssertTrue(edit.replaceText("newer", on: edit.source.pageID))
      XCTAssertFalse(edit.canClose(discarding: requested))
      XCTAssertFalse(edit.canSave(closing: requested))
      XCTAssertTrue(edit.replaceText("", on: edit.source.pageID))
      XCTAssertFalse(edit.canSave(closing: edit.source.revision))
      XCTAssertTrue(edit.canClose(discarding: edit.source.revision))
    }

    func testSaveBeforeCloseAndReopenPreserveOriginalAfterRepin() async throws {
      var edit = try await editor()
      XCTAssertTrue(edit.replaceText("b", on: edit.source.pageID))
      let confirmation = edit.source.revision
      let saved = try draft(edit)
      edit.didSave(saved)
      XCTAssertTrue(edit.canClose(discarding: nil))
      XCTAssertFalse(edit.canClose(discarding: confirmation))
      XCTAssertFalse(edit.canSave(closing: confirmation))
      let restored = try await editor(saved: saved)
      XCTAssertEqual(restored.status, .draftSaved)
      XCTAssertTrue(restored.canApply)
      var changed = try await editor(tag: "v2", saved: saved)
      XCTAssertEqual(changed.status, .baseChanged)
      XCTAssertFalse(changed.canApply)
      XCTAssertTrue(changed.replaceText("c", on: changed.source.pageID))
      let next = try draft(changed)
      changed.didSave(next)
      XCTAssertEqual(changed.status, .baseChanged)
      XCTAssertFalse(changed.canApply)
      XCTAssertTrue(next.matches(edit.identity))
      XCTAssertEqual(next.originalDigest, saved.originalDigest)
    }

    func testLocalFailureCannotReenableCloudWrite() async throws {
      var edit = try await editor()
      edit.didSave(try draft(edit))
      edit.status = .reviewRequired
      XCTAssertTrue(edit.replaceText("x", on: edit.source.pageID))
      edit.didFailLocalChange()
      XCTAssertTrue(edit.localSaveFailed)
      XCTAssertEqual(edit.status, .reviewRequired)
      edit.didSave(try draft(edit))
      XCTAssertFalse(edit.localSaveFailed)
      XCTAssertFalse(edit.canApply)
      XCTAssertEqual(edit.status, .reviewRequired)
      edit.status = .appliedDraftRetained
      edit.didFailLocalChange()
      XCTAssertFalse(edit.canEdit)
      XCTAssertFalse(edit.canApply)
      XCTAssertEqual(edit.status, .appliedDraftRetained)
    }

    private func draft(_ edit: VaultTextEditorSession) throws -> EncryptedVaultDraftEnvelope.Draft {
      // Use the one-byte web fixture for envelope shape. These tests exercise
      // editor state, not decryption or publication.
      let bytes = try XCTUnwrap(
        Data(
          base64Encoded:
            "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgAlU4bLsueJe1FZKue3sKTlQ=="))
      return try EncryptedVaultDraftEnvelope.draft(
        EncryptedVaultDraftEnvelope.ciphertext(bytes, expectedPlaintextBytes: 1),
        for: edit.identity, originalDigest: edit.originalDigest, previous: edit.saved)
    }

    private func editor(tag: String = "v1", saved: EncryptedVaultDraftEnvelope.Draft? = nil)
      async throws -> VaultTextEditorSession
    {
      let server = try XCTUnwrap(URL(string: "https://editor.invalid"))
      let account = CloudAccount(id: "fixture", server: server, displayName: "Example")
      let root = server.appendingPathComponent("dav/spaces/encrypted")
      let epoch = UUID()
      let credential = AccessCredential.bearer("synthetic")
      let drive = """
        {"value":[{"id":"vault","name":"Test","root":{"id":"root","webDavUrl":"\(root.absoluteString)"},
        "@libre.graph.contentType":"application/vnd.opencloud.vault"}]}
        """
      let marker =
        "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"
      func listing(_ contents: String) -> HTTPResponse {
        let body = """
          <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
          <d:response><d:href>\(root.absoluteString)</d:href><d:propstat><d:prop>
          <d:resourcetype><d:collection/></d:resourcetype><oc:fileid>root</oc:fileid>
          <v:integrity-id>\(marker)</v:integrity-id></d:prop><d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat></d:response>\(contents)</d:multistatus>
          """
        return HTTPResponse(status: 207, body: Data(body.utf8))
      }
      let fileXML = """
        <d:response><d:href>\(root.absoluteString)/9cmn80lns8obm4t3koceogil20</d:href>
        <d:propstat><d:prop><oc:fileid>file-id</oc:fileid><d:resourcetype/>
        <d:getcontentlength>49</d:getcontentlength><d:getetag>&quot;\(tag)&quot;</d:getetag>
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
      let transport = EditorTransport([
        HTTPResponse(status: 200, body: Data(drive.utf8)), listing(""), listing(fileXML),
      ])
      let locator = EncryptedSpaceLocator(
        accountID: account.id, server: server, id: "vault",
        name: "Test", rootItemID: "root", advertisedRoot: root)
      let proof = try await EncryptedSpaceRootProofClient(account: account, transport: transport)
        .fetch(for: locator, credential: credential)
      let directory = EncryptedDirectory(root: proof)
      let rows = try await EncryptedSpaceDirectoryClient(account: account, transport: transport)
        .children(of: directory, credential: credential, sessionEpoch: epoch, requireSession: {})
      let file = try XCTUnwrap(rows.first?.file)
      let identity = try EncryptedOfflineFileIdentity(
        file: file, in: directory, account: account, sessionEpoch: epoch)
      return try XCTUnwrap(
        VaultTextEditorSession(
          rowID: UUID(), name: "fixture.md", file: file, directory: directory, identity: identity,
          originalDigest: saved?.originalDigest ?? Data(repeating: 1, count: 32),
          bytes: Data((saved == nil ? "a" : "b").utf8), saved: saved))
    }
  }

  private actor EditorTransport: HTTPTransport {
    private var replies: [HTTPResponse]
    init(_ replies: [HTTPResponse]) { self.replies = replies }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      guard !replies.isEmpty else { throw CancellationError() }
      return replies.removeFirst()
    }
  }
#endif
