import Foundation
import XCTest

@testable import RaiunCore

final class EncryptedVaultFolderMutationTests: XCTestCase {
  func testReviewedCreateSendsOneMKCOLAndVerifiesNewEmptyFolder() async throws {
    let fixture = try await FolderMutationFixture()
    let review = try fixture.folderReview()
    let entry = try await fixture.create(review)
    XCTAssertEqual(entry.id, Data("created-folder".utf8))
    XCTAssertNotNil(entry.folder)
    XCTAssertEqual(review.label, "Project")
    XCTAssertEqual(review.name, "Project-" + review.id.uuidString.lowercased())
    let calls = await fixture.server.calls
    XCTAssertEqual(calls, ["PROPFIND", "RESERVE", "PROPFIND", "MKCOL", "PROPFIND", "PROPFIND"])
    let request = await fixture.server.mutation
    XCTAssertEqual(request?.url, fixture.target)
    XCTAssertEqual(request?.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(request?.httpBody)
    XCTAssertNil(request?.value(forHTTPHeaderField: "Destination"))
  }

  func testMoveAndRenameUseExactSourceVersionAndVerifyIdentity() async throws {
    for sameParent in [true, false] {
      for folder in [true, false] {
        let fixture = try await FolderMutationFixture(folder: folder, sameParent: sameParent)
        let review = try fixture.moveReview()
        let entry = try await fixture.move(review)
        let expectedName = folder ? "Notes" : "Notes.md"
        XCTAssertEqual(review.label, expectedName)
        XCTAssertEqual(entry.id, fixture.original.id)
        XCTAssertEqual(entry.folder != nil, folder)
        if !folder { XCTAssertEqual((review.name as NSString).pathExtension, "md") }
        let request = await fixture.server.mutation
        let calls = await fixture.server.calls
        XCTAssertEqual(request?.url, fixture.original.listedURL)
        XCTAssertEqual(request?.value(forHTTPHeaderField: "If-Match"), "\"reviewed\"")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Overwrite"), "F")
        XCTAssertEqual(
          request?.value(forHTTPHeaderField: "Destination"), fixture.target.absoluteString)
        XCTAssertFalse(calls.contains("DELETE"))
        XCTAssertEqual(calls.filter { $0 == "MOVE" }.count, 1)
      }
    }
  }

  func testStaleSourceOrParentAndDecodedAliasesDenyMutation() async throws {
    for scenario: MutationServer.Scenario in [
      .lateVersion, .foreignParent, .decodedAlias, .partial,
    ] {
      let fixture = try await FolderMutationFixture(scenario: scenario)
      do {
        _ = try await fixture.move(fixture.moveReview())
        XCTFail("Unsafe move was accepted: \(scenario)")
      } catch {
        if scenario == .decodedAlias {
          XCTAssertEqual(error as? EncryptedVaultFolderMutationError, .occupied)
        }
      }
      let calls = await fixture.server.calls
      XCTAssertFalse(calls.contains("MOVE"))
      XCTAssertEqual(calls.contains("RESERVE"), scenario == .lateVersion)
    }
  }

  func testLostReplyAndWrongMovedIdentityRequireReviewAndNeverReplay() async throws {
    for scenario: MutationServer.Scenario in [
      .lostReply, .foreignReadbackID, .retainedSource, .differentResponseETag,
    ] {
      let fixture = try await FolderMutationFixture(scenario: scenario)
      let review = try fixture.moveReview()
      for _ in 0..<2 {
        do {
          _ = try await fixture.move(review)
          XCTFail("Move verification accepted \(scenario)")
        } catch let error as EncryptedVaultFolderMutationError {
          XCTAssertEqual(error, .reviewRequired)
        }
      }
      let calls = await fixture.server.calls
      XCTAssertEqual(calls.filter { $0 == "MOVE" }.count, 1)
      XCTAssertEqual(calls.filter { $0 == "RESERVE" }.count, 1)
      XCTAssertFalse(calls.contains("DELETE"))
    }
  }

  func testCreateConflictAndOutcomesWithNoVerifiedFolderNeverReplay() async throws {
    for scenario: MutationServer.Scenario in [
      .decodedAlias, .nonempty, .lostReply, .createConflict,
    ] {
      let fixture = try await FolderMutationFixture(scenario: scenario)
      let review = try fixture.folderReview()
      for attempt in 0..<2 {
        do {
          _ = try await fixture.create(review)
          XCTFail("Folder verification accepted \(scenario)")
        } catch let error as EncryptedVaultFolderMutationError {
          let occupied = scenario == .decodedAlias || (scenario == .createConflict && attempt == 0)
          XCTAssertEqual(error, occupied ? .occupied : .reviewRequired)
        }
      }
      let calls = await fixture.server.calls
      XCTAssertEqual(calls.filter { $0 == "MKCOL" }.count, scenario == .decodedAlias ? 0 : 1)
    }
  }

  func testRejectsOtherVaultDescendantWrongEpochAndWeakSourceValidator() async throws {
    let fixture = try await FolderMutationFixture(folder: true)
    let descendant = try XCTUnwrap(fixture.original.folder)
    let other = try await FolderMutationFixture.root(other: true)
    XCTAssertThrowsError(try fixture.moveReview(destination: descendant))
    XCTAssertThrowsError(try fixture.moveReview(destination: other))
    XCTAssertThrowsError(try fixture.moveReview(epoch: UUID()))
    let weak = try await FolderMutationFixture(tag: "W/\"uncertain\"")
    XCTAssertThrowsError(try weak.moveReview())
  }

  func testNamesRemainPortableAndRepeatMoveReplacesExactSuffix() async throws {
    let fixture = try await FolderMutationFixture()
    for name in ["", "draft.", " report", "CON.txt", "COM²", "bad:name", "bad／path", "../rename"] {
      XCTAssertThrowsError(try fixture.folderReview(name))
    }
    let first = try fixture.moveReview(name: String(repeating: "n", count: 103) + ".md")
    let second = try fixture.moveReview(name: first.name)
    XCTAssertEqual(second.name.utf8.count, first.name.utf8.count)
    XCTAssertNotEqual(first.name, second.name)
    XCTAssertEqual((second.name as NSString).pathExtension, "md")
    XCTAssertFalse(second.name.contains(first.id.uuidString.lowercased()))
    XCTAssertThrowsError(try fixture.folderReview(String(repeating: "語", count: 36)))
  }
}

private struct FolderMutationFixture {
  static let oldLeaf = String(repeating: "d", count: 26)
  static let newLeaf = String(repeating: "c", count: 26)
  static let aliasLeaf = String(repeating: "e", count: 26)
  let credential = FileVersionsFixtures.credential
  let account = EncryptedSpaceFixtures.account
  let epoch = UUID()
  let from: EncryptedDirectory
  let to: EncryptedDirectory
  let original: EncryptedDirectoryEntry
  let target: URL
  let server: MutationServer

  static func root(other: Bool = false) async throws -> EncryptedDirectory {
    let id = other ? "second" : "vault"
    let url =
      other
      ? EncryptedSpaceFixtures.root.deletingLastPathComponent().appendingPathComponent(id)
      : EncryptedSpaceFixtures.root
    let proof = try await EncryptedSpaceRootProofClient(
      account: EncryptedSpaceFixtures.account,
      transport: SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([
          EncryptedSpaceFixtures.drive(id: id, rootID: "root", url: url)
        ]),
        EncryptedSpaceFixtures.response(
          EncryptedSpaceFixtures.xml(href: url.absoluteString, id: "root")),
      ])
    ).fetch(
      for: EncryptedSpaceFixtures.locator(id: id, rootID: "root", url: url),
      credential: FileVersionsFixtures.credential)
    return EncryptedDirectory(root: proof)
  }

  init(
    scenario: MutationServer.Scenario = .accepted, folder: Bool = false, sameParent: Bool = false,
    tag: String = "\"reviewed\""
  ) async throws {
    let root = try await Self.root()
    let sourceRoot = root.url.appendingPathComponent(String(repeating: "a", count: 26))
    let destinationRoot = root.url.appendingPathComponent(String(repeating: "b", count: 26))
    let rootListing = MutationServer.listing(
      root.url, id: "root",
      rows: [
        MutationServer.row(sourceRoot, id: "from", folder: true),
        MutationServer.row(destinationRoot, id: "to", folder: true),
      ])
    let children = try await EncryptedSpaceDirectoryClient(
      account: account, transport: SearchFixtureTransport([rootListing])
    ).children(of: root, credential: credential, sessionEpoch: epoch, requireSession: {})
    from = try XCTUnwrap(children.first?.folder)
    to = sameParent ? from : try XCTUnwrap(children.last?.folder)
    let source = from.url.appendingPathComponent(Self.oldLeaf)
    let sourceListing = MutationServer.listing(
      from.url, id: "from",
      rows: [MutationServer.row(source, id: "original", folder: folder, tag: tag)])
    let listing = try await EncryptedSpaceDirectoryClient(
      account: account, transport: SearchFixtureTransport([sourceListing])
    ).children(of: from, credential: credential, sessionEpoch: epoch, requireSession: {})
    original = try XCTUnwrap(listing.first)
    target = to.url.appendingPathComponent(Self.newLeaf)
    server = MutationServer(
      from: from.url, to: to.url, original: source, target: target,
      folder: folder, scenario: scenario)
  }

  func folderReview(_ name: String = "Project") throws -> EncryptedVaultFolderProposal {
    try EncryptedVaultFolderProposal(parent: to, name: name, sessionEpoch: epoch)
  }

  func moveReview(
    destination: EncryptedDirectory? = nil, name: String? = nil, epoch reviewEpoch: UUID? = nil
  ) throws -> EncryptedVaultMoveProposal {
    try EncryptedVaultMoveProposal(
      source: original, from: from, to: destination ?? to,
      name: name ?? (original.folder == nil ? "Notes.md" : "Notes"),
      sessionEpoch: reviewEpoch ?? epoch)
  }

  func create(_ proposal: EncryptedVaultFolderProposal) async throws -> EncryptedDirectoryEntry {
    try await EncryptedVaultFolderClient(account: account, transport: server).createFolder(
      proposal, credential: credential, sessionEpoch: epoch, encode: { _ in Self.newLeaf },
      decode: { $0 == Self.oldLeaf ? "Original" : proposal.name }, requireSession: {},
      recheckParent: { to }, reserve: { await server.reserve() })
  }

  func move(_ proposal: EncryptedVaultMoveProposal) async throws -> EncryptedDirectoryEntry {
    try await EncryptedVaultFolderClient(account: account, transport: server).move(
      proposal, credential: credential, sessionEpoch: epoch,
      encode: { $0 == "Original" ? Self.oldLeaf : Self.newLeaf },
      decode: { $0 == Self.oldLeaf ? "Original" : proposal.name }, requireSession: {},
      recheckSource: { from }, recheckDestination: { to }, reserve: { await server.reserve() })
  }
}

private actor MutationServer: HTTPTransport {
  enum Scenario {
    case accepted, lateVersion, foreignParent, decodedAlias, partial
    case lostReply, foreignReadbackID, retainedSource, nonempty, createConflict,
      differentResponseETag
  }

  let from: URL
  let to: URL
  let original: URL
  let target: URL
  let folder: Bool
  let scenario: Scenario
  private(set) var calls: [String] = []
  private(set) var mutation: URLRequest?
  private var reserved = false

  init(from: URL, to: URL, original: URL, target: URL, folder: Bool, scenario: Scenario) {
    self.from = from
    self.to = to
    self.original = original
    self.target = target
    self.folder = folder
    self.scenario = scenario
  }

  func reserve() {
    calls.append("RESERVE")
    reserved = true
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    let url = try XCTUnwrap(request.url)
    let method = try XCTUnwrap(request.httpMethod)
    calls.append(method)
    if method == "PROPFIND" { return try list(url) }
    guard reserved, mutation == nil,
      (method == "MOVE" && url == original) || (method == "MKCOL" && url == target)
    else { throw CloudError.invalidResponse }
    mutation = request
    if scenario == .lostReply { throw CloudError.network }
    return HTTPResponse(
      status: scenario == .createConflict ? 405 : 201, body: Data(), url: url,
      etag: scenario == .differentResponseETag ? "\"changed\"" : nil)
  }

  private func list(_ url: URL) throws -> HTTPResponse {
    let move = mutation?.httpMethod == "MOVE"
    let create = mutation?.httpMethod == "MKCOL" && scenario != .createConflict
    let wrote = (create || move) && scenario != .lostReply
    if url == target, create {
      let rows =
        scenario == .nonempty
        ? [
          Self.row(
            url.appendingPathComponent(FolderMutationFixture.aliasLeaf), id: "child", folder: true)
        ] : []
      return Self.listing(url, id: "created-folder", rows: rows)
    }
    guard url == from || url == to else { throw CloudError.invalidResponse }
    var rows: [String] = []
    if url == from && (!move || scenario == .retainedSource || scenario == .lostReply) {
      rows.append(
        Self.row(
          original, id: "original", folder: folder,
          tag: reserved && scenario == .lateVersion ? "\"edited\"" : "\"reviewed\""))
    }
    if url == to, scenario == .decodedAlias {
      rows.append(
        Self.row(
          to.appendingPathComponent(FolderMutationFixture.aliasLeaf), id: "alias", folder: false))
    }
    if url == to, wrote {
      let identity =
        create ? "created-folder" : scenario == .foreignReadbackID ? "other" : "original"
      rows.append(Self.row(target, id: identity, folder: create || folder))
    }
    let id = url == to && scenario == .foreignParent ? "wrong" : url == from ? "from" : "to"
    return Self.listing(url, id: id, rows: rows, partial: url == to && scenario == .partial)
  }

  static func row(_ url: URL, id: String, folder: Bool, tag: String = "\"reviewed\"") -> String {
    """
    <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
    <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype><oc:fileid>\(id)</oc:fileid>
    <d:getcontentlength>100</d:getcontentlength><d:getetag>\(tag)</d:getetag>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }

  static func listing(
    _ parent: URL, id: String, rows: [String], partial: Bool = false
  ) -> HTTPResponse {
    let xml = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
      \(row(parent, id: id, folder: true))\(rows.joined())</d:multistatus>
      """
    return HTTPResponse(
      status: 207, body: Data(xml.utf8), url: parent, link: partial ? "<next>" : nil)
  }
}

extension EncryptedVaultFolderMutationTests {
  func testTrashCreatesOnlyWhenNeededAndVerifiesMovedIdentity() async throws {
    for folder in [false, true] {
      for existing in [false, true] {
        let fixture = try await FolderMutationFixture(folder: folder)
        let root = try await FolderMutationFixture.root()
        let server = TrashServer(fixture, root: root, existing: existing, scenario: .normal)
        let plan = try fixture.trashPlan(root)
        try await fixture.trash(plan, root: root, server: server)
        let writes = await server.writes
        XCTAssertEqual(writes, existing ? ["RESERVE", "MOVE"] : ["RESERVE", "MKCOL", "MOVE"])
        XCTAssertEqual(plan.name, "Original-" + plan.id.uuidString.lowercased())
        let move = await server.move
        XCTAssertEqual(move?.url, fixture.original.listedURL)
        XCTAssertEqual(
          move?.value(forHTTPHeaderField: "Destination"), fixture.target.absoluteString)
        XCTAssertEqual(move?.value(forHTTPHeaderField: "Overwrite"), "F")
        XCTAssertEqual(move?.value(forHTTPHeaderField: "If-Match"), "\"reviewed\"")
      }
    }
  }

  func testTrashRequiresNewReviewAfterLostReplyAndRejectsOccupiedChangedOrReplacedPaths()
    async throws
  {
    for scenario: TrashServer.Scenario in [
      .lostReply, .collision, .changed, .replaced, .partial, .inside, .wrongIdentity,
    ] {
      let fixture = try await FolderMutationFixture()
      let root = try await FolderMutationFixture.root()
      let plan = try fixture.trashPlan(root)
      let server = TrashServer(fixture, root: root, existing: true, scenario: scenario)
      for _ in 0..<2 {
        do {
          try await fixture.trash(plan, root: root, server: server)
          XCTFail("Unexpected success for \(scenario)")
        } catch {}
      }
      let writes = await server.writes
      XCTAssertEqual(
        writes.filter { $0 != "RESERVE" },
        [.lostReply, .wrongIdentity].contains(scenario) ? ["MOVE"] : [], "\(scenario)")
    }
  }

  func testTrashRejectsDifferentVaultAndExpiredReview() async throws {
    let fixture = try await FolderMutationFixture()
    let other = try await FolderMutationFixture.root(other: true)
    XCTAssertThrowsError(try fixture.trashPlan(other))
    let root = try await FolderMutationFixture.root()
    XCTAssertThrowsError(
      try EncryptedVaultTrash(
        entry: fixture.original, label: "Original", parent: fixture.from, root: root,
        sessionEpoch: UUID()))
  }
}

extension FolderMutationFixture {
  func trashPlan(_ root: EncryptedDirectory) throws -> EncryptedVaultTrash {
    try EncryptedVaultTrash(
      entry: original, label: "Original", parent: from, root: root, sessionEpoch: epoch)
  }

  func trash(_ plan: EncryptedVaultTrash, root: EncryptedDirectory, server: TrashServer)
    async throws
  {
    let names = [
      "Original": Self.oldLeaf, plan.name: Self.newLeaf,
      EncryptedVaultTrash.folderName: to.url.lastPathComponent,
      "Source": from.url.lastPathComponent,
    ]
    try await EncryptedVaultFolderClient(account: account, transport: server).moveToTrash(
      plan, credential: credential, sessionEpoch: epoch,
      encode: { name in try XCTUnwrap(names[name]) },
      decode: { encoded in try XCTUnwrap(names.first { $0.value == encoded }?.key) },
      requireSession: {}, recheckSource: { from }, recheckRoot: { root },
      reserve: { await server.reserve() })
  }
}

private actor TrashServer: HTTPTransport {
  enum Scenario {
    case normal, lostReply, collision, changed, replaced, partial, inside, wrongIdentity
  }
  let fixture: FolderMutationFixture
  let root: EncryptedDirectory
  var existing: Bool
  let scenario: Scenario
  var rootReads = 0
  private(set) var writes: [String] = []
  private(set) var move: URLRequest?
  init(_ f: FolderMutationFixture, root: EncryptedDirectory, existing: Bool, scenario: Scenario) {
    fixture = f
    self.root = root
    self.existing = existing
    self.scenario = scenario
  }
  func reserve() { writes.append("RESERVE") }
  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    let url = try XCTUnwrap(request.url)
    let method = try XCTUnwrap(request.httpMethod)
    let f = fixture
    let folder = f.original.folder != nil
    if method != "PROPFIND" {
      writes.append(method)
      if method == "MKCOL", !existing, url == f.to.url {
        existing = true
      } else if method == "MOVE", existing, url == f.original.listedURL {
        move = request
        if scenario == .lostReply { throw CloudError.network }
      } else {
        throw CloudError.invalidResponse
      }
      return HTTPResponse(status: 201, body: Data(), url: url)
    }
    if url == root.url {
      rootReads += 1
      var rows = [MutationServer.row(f.from.url, id: "from", folder: true)]
      if existing {
        let id =
          scenario == .inside ? "from" : scenario == .replaced && rootReads > 1 ? "other" : "to"
        rows =
          (scenario == .inside ? [] : rows) + [MutationServer.row(f.to.url, id: id, folder: true)]
      }
      return MutationServer.listing(url, id: "root", rows: rows, partial: scenario == .partial)
    }
    if url == f.from.url {
      let tag = scenario == .changed ? "\"newer\"" : "\"reviewed\""
      return MutationServer.listing(
        url, id: "from",
        rows: move == nil
          ? [MutationServer.row(f.original.listedURL, id: "original", folder: folder, tag: tag)]
          : [])
    }
    if existing, url == f.to.url {
      let id = scenario == .wrongIdentity || scenario == .collision ? "other" : "original"
      let rows =
        move != nil || scenario == .collision
        ? [MutationServer.row(f.target, id: id, folder: folder)] : []
      return MutationServer.listing(url, id: "to", rows: rows)
    }
    throw CloudError.invalidResponse
  }
}

extension EncryptedVaultFolderMutationTests {
  func testRootItemCanMoveToTrashAndBackWithOneReviewedMoveEachWay() async throws {
    let root = try await FolderMutationFixture.root()
    let epoch = UUID()
    let credential = FileVersionsFixtures.credential
    let account = EncryptedSpaceFixtures.account
    let server = TrashRecoveryServer(root.url)
    let listing = EncryptedSpaceDirectoryClient(account: account, transport: server)
    let client = EncryptedVaultFolderClient(account: account, transport: server)
    func children(_ directory: EncryptedDirectory) async throws -> [EncryptedDirectoryEntry] {
      try await listing.children(
        of: directory, credential: credential, sessionEpoch: epoch, requireCompleteResponse: true,
        requireSession: {})
    }
    let items = try await children(root)
    let entry = try XCTUnwrap(items.first { $0.file != nil })
    let bin = try XCTUnwrap(items.first { $0.folder != nil })
    let trash = try XCTUnwrap(bin.folder)
    XCTAssertThrowsError(
      try EncryptedVaultTrash(
        entry: bin, label: EncryptedVaultTrash.folderName, parent: root, root: root,
        sessionEpoch: epoch))
    let plan = try EncryptedVaultTrash(
      entry: entry, label: "Notes.md", parent: root, root: root, sessionEpoch: epoch)
    let labels = [
      FolderMutationFixture.oldLeaf: "Notes.md", FolderMutationFixture.newLeaf: plan.name,
      TrashRecoveryServer.bin: EncryptedVaultTrash.folderName,
    ]
    try await client.moveToTrash(
      plan, credential: credential, sessionEpoch: epoch,
      encode: { name in try XCTUnwrap(labels.first { $0.value == name }?.key) },
      decode: { try XCTUnwrap(labels[$0]) },
      requireSession: {}, recheckSource: { root }, recheckRoot: { root },
      reserve: { await server.reserve() })
    let trashed = try await children(trash)
    let removed = try XCTUnwrap(trashed.first)
    XCTAssertEqual(removed.id, entry.id)
    let restore = try EncryptedVaultMoveProposal(
      source: removed, from: trash, to: root, name: plan.name, sessionEpoch: epoch)
    let recovered = try await client.move(
      restore, credential: credential, sessionEpoch: epoch,
      encode: { name in
        name == restore.name
          ? FolderMutationFixture.aliasLeaf : try XCTUnwrap(labels.first { $0.value == name }?.key)
      },
      decode: { leaf in
        leaf == FolderMutationFixture.aliasLeaf ? restore.name : try XCTUnwrap(labels[leaf])
      },
      requireSession: {}, recheckSource: { trash }, recheckDestination: { root },
      reserve: { await server.reserve() })
    XCTAssertEqual(recovered.id, entry.id)
    XCTAssertEqual(restore.name, "Notes-" + restore.id.uuidString.lowercased() + ".md")
    let remaining = try await children(trash)
    XCTAssertTrue(remaining.isEmpty)
    let operations = await server.writes
    XCTAssertEqual(operations, ["RESERVE", "MOVE", "RESERVE", "MOVE"])
  }
}

private actor TrashRecoveryServer: HTTPTransport {
  static let bin = String(repeating: "b", count: 26)
  private let root: URL
  private let trash: URL
  private var current: URL
  private(set) var writes: [String] = []
  init(_ root: URL) {
    self.root = root
    trash = root.appendingPathComponent(Self.bin)
    current = root.appendingPathComponent(FolderMutationFixture.oldLeaf)
  }
  func reserve() { writes.append("RESERVE") }
  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    let url = try XCTUnwrap(request.url)
    if request.httpMethod == "PROPFIND" {
      guard url == root || url == trash else { throw CloudError.invalidResponse }
      var rows = url == root ? [MutationServer.row(trash, id: "trash", folder: true)] : []
      if EncryptedRootMetadata.sameCollection(current.deletingLastPathComponent(), url) {
        rows.append(MutationServer.row(current, id: "file", folder: false))
      }
      return MutationServer.listing(url, id: url == root ? "root" : "trash", rows: rows)
    }
    writes.append(try XCTUnwrap(request.httpMethod))
    guard request.httpMethod == "MOVE", url == current,
      request.value(forHTTPHeaderField: "Overwrite") == "F",
      let destination = request.value(forHTTPHeaderField: "Destination"),
      let next = URL(string: destination)
    else { throw CloudError.invalidResponse }
    current = next
    return HTTPResponse(status: 201, body: Data(), url: url)
  }
}

extension EncryptedVaultFolderMutationTests {
  func testRelocationChecksBothDraftFormatsEvenAfterAnOnlineSizeChange() async throws {
    let fixture = try await FolderMutationFixture()
    let entry = fixture.original
    let file = try XCTUnwrap(entry.file)
    let small = try EncryptedOfflineFileIdentity(
      file: file, in: fixture.from, account: fixture.account, sessionEpoch: fixture.epoch)
    let large = try EncryptedOfflineFileIdentity(
      onlineText: file, in: fixture.from, account: fixture.account, sessionEpoch: fixture.epoch)
    XCTAssertEqual(entry.draftCacheName, small.draftTarget.cacheName)
    XCTAssertEqual(entry.draftCacheName, large.draftTarget.cacheName)

    let grown = MutationServer.row(
      entry.listedURL, id: "original", folder: false, tag: "\"updated\""
    ).replacingOccurrences(of: ">100<", with: ">400000<")
    let changed = MutationServer.listing(fixture.from.url, id: "from", rows: [grown])
    let rows = try await EncryptedSpaceDirectoryClient(
      account: fixture.account, transport: SearchFixtureTransport([changed])
    ).children(
      of: fixture.from, credential: fixture.credential, sessionEpoch: fixture.epoch,
      requireSession: {})
    let current = try XCTUnwrap(rows.first)
    XCTAssertNil(current.file)
    XCTAssertEqual(current.draftCacheName, entry.draftCacheName)
    let newer = try EncryptedOfflineFileIdentity(
      onlineText: XCTUnwrap(current.onlineTextFile(named: "notes.md")), in: fixture.from,
      account: fixture.account, sessionEpoch: fixture.epoch)
    XCTAssertEqual(newer.draftTarget.cacheName, entry.draftCacheName)
    XCTAssertFalse(newer.draftTarget.sameRevision(as: small.draftTarget))
  }
}
