import CryptoKit
import Foundation
import XCTest

@testable import RaiunCore

final class EncryptedCameraBackupPlanTests: XCTestCase {
  private typealias Plan = EncryptedCameraBackupPlan
  private let activated = Date(timeIntervalSince1970: 1_000)
  private let epoch = UUID()
  private let source = UUID()
  private let activation = UUID()

  private func directory(childID: String = "child", component: String = "a") async throws
    -> (EncryptedDirectory, EncryptedDirectory)
  {
    let account = EncryptedSpaceFixtures.account
    let proof = try await EncryptedSpaceRootProofClient(
      account: account,
      transport: SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
        EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml()),
      ])
    ).fetch(for: EncryptedSpaceFixtures.locator(), credential: FileVersionsFixtures.credential)
    let root = EncryptedDirectory(root: proof)
    let child = EncryptedSpaceFixtures.root.appendingPathComponent(
      String(repeating: component, count: 26))
    func row(_ url: URL, _ id: String) -> String {
      """
      <d:response><d:href>\(FileVersionsFixtures.escape(url.absoluteString))</d:href>
      <d:propstat><d:prop><oc:fileid>\(id)</oc:fileid><d:resourcetype><d:collection/></d:resourcetype>
      </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
      """
    }
    let response = EncryptedSpaceFixtures.response(
      """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      \(row(EncryptedSpaceFixtures.root, "root"))\(row(child, childID))
      </d:multistatus>
      """)
    let entries = try await EncryptedSpaceDirectoryClient(
      account: account, transport: SearchFixtureTransport([response])
    ).children(of: root, credential: FileVersionsFixtures.credential, requireSession: {})
    return (root, try XCTUnwrap(entries.first?.folder))
  }

  private func selection(_ directory: EncryptedDirectory, sourceID: UUID? = nil) throws
    -> Plan.Selection
  {
    try Plan.Selection(
      activationID: activation, activatedAt: activated, sourceID: sourceID ?? source,
      account: EncryptedSpaceFixtures.account, destination: directory)
  }

  private func file(
    _ id: String = "photo", path: [String]? = nil, size: Int64 = 1,
    modified: TimeInterval = 1_001, media: Plan.Media = .photo,
    available: Bool = true, pending: Bool = false, trashed: Bool = false
  ) -> Plan.File {
    Plan.File(
      id: id, path: path ?? [id + ".jpg"], media: media, size: size,
      modified: Date(timeIntervalSince1970: modified), locallyAvailable: available,
      pending: pending, trashed: trashed)
  }

  private func scan(
    _ selection: Plan.Selection, _ files: [Plan.File], elapsed: Int64 = 0,
    process: UUID? = nil
  ) throws -> Plan.Scan {
    try Plan.Scan(
      selection: selection, processEpoch: process ?? epoch, elapsedMilliseconds: elapsed,
      observedAt: Date(timeIntervalSince1970: 1_100), files: files)
  }

  func testRequiresExistingNonRootVaultFolder() async throws {
    let (root, child) = try await directory()
    XCTAssertThrowsError(try selection(root)) {
      XCTAssertEqual($0 as? Plan.Failure, .invalidSelection)
    }
    XCTAssertNoThrow(try selection(child))
  }

  func testSavedSetupRebindsToFreshListingWithoutResettingCutoff() async throws {
    let account = EncryptedSpaceFixtures.account
    let key = SymmetricKey(data: Data(repeating: 0x42, count: 32))
    let proof = Data([1, 2, 3])
    let revision = UUID()
    let (_, child) = try await directory()
    let timestamp = activated.addingTimeInterval(0.123456)
    let setup = try Plan.Setup(
      sourceID: source, profileRevision: revision, activatedAt: timestamp,
      account: account, destination: child, proof: proof)
    let bytes = try setup.seal(accountID: account.id, using: key)
    let restored = try Plan.Setup(opening: bytes, accountID: account.id, using: key)
    XCTAssertEqual(restored, setup)
    let (_, refreshed) = try await directory()
    let choice = try restored.selection(
      profileRevision: revision, account: account, destination: refreshed, proof: proof)
    XCTAssertEqual(choice.activatedAt, timestamp)
    XCTAssertEqual(choice.sourceID, source)
    let files = [file("before", modified: 1_000), file("after")]
    let first = try scan(choice, files)
    let second = try scan(choice, files, elapsed: 10_000)
    XCTAssertEqual(
      try Plan.candidates(previous: first, current: second, selection: choice).map(\.id),
      ["after"])
    let replaced = try Plan.Setup(
      sourceID: source, profileRevision: revision, activatedAt: timestamp,
      account: account, destination: child, proof: proof)
    XCTAssertNotEqual(restored, replaced)
    let changed = try replaced.selection(
      profileRevision: revision, account: account, destination: refreshed, proof: proof)
    XCTAssertThrowsError(try Plan.candidates(previous: first, current: second, selection: changed))
  }

  func testSavedSetupRejectsChangedGrantVaultPathOrResource() async throws {
    let account = EncryptedSpaceFixtures.account
    let proof = Data([1, 2, 3])
    let revision = UUID()
    let (root, child) = try await directory()
    let (_, replacement) = try await directory(childID: "replacement")
    let (_, moved) = try await directory(component: "b")
    XCTAssertThrowsError(
      try Plan.Setup(
        sourceID: source, profileRevision: revision, activatedAt: activated,
        account: account, destination: root, proof: proof))
    let setup = try Plan.Setup(
      sourceID: source, profileRevision: revision, activatedAt: activated,
      account: account, destination: child, proof: proof)
    for destination in [root, replacement, moved] {
      XCTAssertThrowsError(
        try setup.selection(
          profileRevision: revision, account: account, destination: destination, proof: proof))
    }
    for updated in [UUID(), nil] {
      XCTAssertThrowsError(
        try setup.selection(
          profileRevision: updated, account: account, destination: child, proof: proof))
    }
    XCTAssertThrowsError(
      try setup.selection(
        profileRevision: revision, account: account, destination: child, proof: Data([4])))
  }

  private func grant(_ account: CloudAccount, id: UUID? = nil, bookmark: Data = Data([1])) throws
    -> Plan.SourceGrant
  {
    let encoded = try JSONSerialization.data(withJSONObject: [
      "version": 1, "accountID": account.id, "server": account.server.absoluteString,
      "bookmark": bookmark.base64EncodedString(),
    ])
    let folder = try JSONDecoder().decode(FolderBackupSource.self, from: encoded)
    return try folder.cameraGrant(sourceID: id ?? source, account: account)
  }

  func testDirectFolderReopensWithoutAnOrdinaryBackupAndRejectsAnotherGrant() async throws {
    let account = EncryptedSpaceFixtures.account
    let (_, child) = try await directory()
    let key = SymmetricKey(data: Data(repeating: 9, count: 32))
    // Repeated slash characters in Base64 must fit even at the maximum grant size.
    let bookmark = Data(repeating: 0xff, count: FolderBackupSource.maximumBookmarkBytes)
    let encoded = try JSONSerialization.data(withJSONObject: [
      "version": 1, "accountID": account.id, "server": account.server.absoluteString,
      "bookmark": bookmark.base64EncodedString(),
    ])
    let folder = try JSONDecoder().decode(FolderBackupSource.self, from: encoded)
    let picked = try Plan.PickedFolder(folder: folder, name: "Synthetic camera source")
    let grant = try folder.cameraGrant(sourceID: source, account: account)
    let setup = try Plan.Setup(
      grant: grant, folderDigest: Data(repeating: 5, count: 32), activatedAt: activated,
      account: account, destination: child, proof: Data([7]), picked: picked)
    let sealed = try setup.seal(accountID: account.id, using: key)
    XCTAssertNil(sealed.range(of: Data(picked.name.utf8)))
    XCTAssertNil(sealed.range(of: bookmark.prefix(128)))
    let restored = try Plan.Setup(opening: sealed, accountID: account.id, using: key)
    XCTAssertEqual(try restored.pickedFolder(account: account), picked)
    XCTAssertEqual(restored, setup)
    let bound = try restored.selection(
      profileRevision: nil, grant: grant, account: account, destination: child, proof: Data([7]))
    XCTAssertEqual(bound.activatedAt, activated)
    let other = CloudAccount(id: "other", server: account.server, displayName: "Other")
    XCTAssertThrowsError(try restored.pickedFolder(account: other))
    let different = try self.grant(account)
    XCTAssertThrowsError(
      try restored.requireSource(profileRevision: nil, grant: different, account: account))
    XCTAssertThrowsError(
      try Plan.Setup(
        grant: different, folderDigest: Data(repeating: 5, count: 32), activatedAt: activated,
        account: account, destination: child, proof: Data([7]), picked: picked))
    XCTAssertThrowsError(try Plan.PickedFolder(folder: folder, name: "../camera"))
    XCTAssertThrowsError(try Plan.PickedFolder(folder: folder, name: ""))
  }

  func testGrantSurvivesUnrelatedProfileEditsWithoutChangingActivation() async throws {
    let account = EncryptedSpaceFixtures.account
    let key = SymmetricKey(data: Data(repeating: 7, count: 32))
    let proof = Data([8])
    let (_, child) = try await directory()
    let setup = try Plan.Setup(
      grant: grant(account), folderDigest: Data(repeating: 9, count: 32),
      activatedAt: activated, account: account, destination: child, proof: proof)
    let original = try setup.selection(
      profileRevision: UUID(), grant: grant(account), account: account, destination: child,
      proof: proof)
    let bytes = try setup.seal(accountID: account.id, using: key)
    let restored = try Plan.Setup(opening: bytes, accountID: account.id, using: key)
    let current = try restored.selection(
      profileRevision: UUID(), grant: grant(account), account: account, destination: child,
      proof: proof)
    XCTAssertEqual(current.activationID, original.activationID)
    XCTAssertEqual(current.activatedAt, activated)
    XCTAssertEqual(current.sourceID, source)
    let first = try scan(original, [file()])
    let second = try scan(current, [file()], elapsed: 10_000)
    XCTAssertEqual(
      try Plan.candidates(previous: first, current: second, selection: current).count, 1)
  }

  func testGrantRejectsReplacedSourceAccountServerAndMissingEvidence() async throws {
    let account = EncryptedSpaceFixtures.account
    let other = CloudAccount(id: "other", server: account.server, displayName: "Other")
    let server = CloudAccount(
      id: account.id, server: URL(string: "https://other.invalid")!, displayName: "Other")
    let proof = Data([8])
    let (_, child) = try await directory()
    let setup = try Plan.Setup(
      grant: grant(account), folderDigest: Data(repeating: 9, count: 32),
      activatedAt: activated, account: account, destination: child, proof: proof)
    let changed: [Plan.SourceGrant?] = [
      try grant(other), try grant(server), try grant(account, id: UUID()),
      try grant(account, bookmark: Data([1, 0])), nil,
    ]
    for evidence in changed {
      XCTAssertThrowsError(
        try setup.selection(
          profileRevision: UUID(), grant: evidence, account: account, destination: child,
          proof: proof))
    }
    XCTAssertThrowsError(
      try setup.selection(
        profileRevision: nil, grant: grant(account), account: account, destination: child,
        proof: proof))
    XCTAssertThrowsError(
      try setup.selection(
        profileRevision: UUID(), grant: grant(account), account: account, destination: child,
        proof: Data([9])))
    XCTAssertThrowsError(try grant(account, bookmark: Data()))
  }

  func testFolderEvidenceRejectsMovesAndReplacementButAllowsNewChildren() async throws {
    let manager = FileManager.default
    let parent = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let original = parent.appendingPathComponent("original", isDirectory: true)
    let moved = parent.appendingPathComponent("moved", isDirectory: true)
    try manager.createDirectory(at: original, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: parent) }
    let account = EncryptedSpaceFixtures.account
    let (_, child) = try await directory()
    func evidence(_ url: URL) throws -> Data {
      try FolderBackupSource.cameraFolderDigest(url, expected: url)
    }
    let setup = try Plan.Setup(
      grant: grant(account), folderDigest: evidence(original),
      activatedAt: activated, account: account, destination: child, proof: Data([7]))
    try Data([5]).write(to: original.appendingPathComponent("image.jpg"))
    XCTAssertNoThrow(try setup.requireFolder(evidence(original)))
    try manager.moveItem(at: original, to: moved)
    XCTAssertThrowsError(try setup.requireFolder(evidence(moved))) {
      XCTAssertEqual($0 as? Plan.Failure, .changedSource)
    }
    XCTAssertThrowsError(try FolderBackupSource.cameraFolderDigest(moved, expected: original))
    try manager.createDirectory(at: original, withIntermediateDirectories: false)
    XCTAssertThrowsError(try setup.requireFolder(evidence(original)))
  }

  func testLegacySetupCannotUpgradeBySupplyingNewGrant() async throws {
    let account = EncryptedSpaceFixtures.account
    let key = SymmetricKey(data: Data(repeating: 3, count: 32))
    let (_, child) = try await directory()
    let revision = UUID()
    let setup = try Plan.Setup(
      sourceID: source, profileRevision: revision, activatedAt: activated, account: account,
      destination: child, proof: Data([7]))
    let restored = try Plan.Setup(
      opening: setup.seal(accountID: account.id, using: key), accountID: account.id, using: key)
    let current = try grant(account)
    XCTAssertNoThrow(
      try restored.requireSource(profileRevision: revision, grant: current, account: account))
    XCTAssertThrowsError(
      try restored.requireSource(profileRevision: UUID(), grant: current, account: account))
  }

  func testSavedSetupRejectsOtherSignInKeyAndCorruption() async throws {
    let account = EncryptedSpaceFixtures.account
    let key = SymmetricKey(data: Data(repeating: 0x42, count: 32))
    let (_, child) = try await directory()
    let setup = try Plan.Setup(
      sourceID: source, profileRevision: UUID(), activatedAt: activated,
      account: account, destination: child, proof: Data([1]))
    XCTAssertThrowsError(try setup.seal(accountID: "other", using: key))
    var bytes = try setup.seal(accountID: account.id, using: key)
    XCTAssertThrowsError(try Plan.Setup(opening: bytes, accountID: "other", using: key))
    XCTAssertThrowsError(
      try Plan.Setup(
        opening: bytes, accountID: account.id,
        using: SymmetricKey(data: Data(repeating: 0x43, count: 32))))
    bytes[0] ^= 1
    XCTAssertThrowsError(try Plan.Setup(opening: bytes, accountID: account.id, using: key))
    XCTAssertThrowsError(
      try Plan.Setup(
        opening: Data(count: Plan.Setup.maximumStoredBytes + 1), accountID: account.id,
        using: key))
  }

  func testOnlyEligibleDirectChildrenAreReviewed() async throws {
    let (_, child) = try await directory()
    let chosen = try selection(child)
    let files = [
      file(), file("video", media: .video), file("before", modified: 999),
      file("cutoff", modified: 1_000), file("future", modified: 1_101),
      file("empty", size: 0), file("remote", available: false), file("pending", pending: true),
      file("trash", trashed: true), file("other", media: .other),
      file("nested", path: ["sub", "nested.jpg"]), file("bad", path: ["../bad.jpg"]),
      file("marker", path: [".pending-photo.jpg"]), file("trashmark", path: [".trashed-photo.jpg"]),
    ]
    let first = try scan(chosen, files)
    let second = try scan(chosen, files, elapsed: 10_000)
    XCTAssertEqual(
      try Plan.candidates(previous: first, current: second, selection: chosen).map(\.id),
      ["photo", "video"])
  }

  func testSettlingRequiresSameMetadataClockAndProcess() async throws {
    let (_, child) = try await directory()
    let chosen = try selection(child)
    let first = try scan(chosen, [file()])
    for second in [
      try scan(chosen, [file()], elapsed: 9_999),
      try scan(chosen, [file(size: 2)], elapsed: 10_000),
      try scan(chosen, [file(modified: 1_002)], elapsed: 10_000),
      try scan(chosen, [file(path: ["renamed.jpg"])], elapsed: 10_000),
      try scan(chosen, [file()], elapsed: 10_000, process: UUID()),
    ] {
      XCTAssertTrue(
        try Plan.candidates(previous: first, current: second, selection: chosen).isEmpty)
    }
  }

  func testSelectionAndAcceptedIDsAreScoped() async throws {
    let (_, child) = try await directory()
    let chosen = try selection(child)
    let changed = try selection(child, sourceID: UUID())
    let first = try scan(chosen, [file()])
    let second = try scan(chosen, [file()], elapsed: 10_000)
    XCTAssertThrowsError(try Plan.candidates(previous: first, current: second, selection: changed))
    let changedScan = try scan(changed, [file()], elapsed: 10_000)
    XCTAssertTrue(
      try Plan.candidates(previous: first, current: changedScan, selection: changed).isEmpty)
    XCTAssertTrue(
      try Plan.candidates(
        previous: first, current: second, selection: chosen,
        excluding: [Data("photo".utf8)]
      ).isEmpty)
  }

  func testLimitsAndDuplicateProviderIdentitiesFailClosed() async throws {
    let (_, child) = try await directory()
    let chosen = try selection(child)
    let files = (0..<2_049).map { file("file\($0)") }
    XCTAssertThrowsError(try scan(chosen, files)) {
      XCTAssertEqual($0 as? Plan.Failure, .observationLimit)
    }
    XCTAssertThrowsError(try scan(chosen, [file(), file(path: ["different.jpg"])])) {
      XCTAssertEqual($0 as? Plan.Failure, .duplicateIdentity)
    }
    XCTAssertThrowsError(try scan(chosen, [file(), file("other", path: ["photo.jpg"])]))
    let batch = Array(files.prefix(17))
    let first = try scan(chosen, batch)
    let second = try scan(chosen, batch, elapsed: 10_000)
    XCTAssertEqual(
      try Plan.candidates(previous: first, current: second, selection: chosen).count, 16)
  }

  func testCameraInventoryRejectsEquivalentDestinationNamesBeforeReview() async throws {
    let (_, child) = try await directory()
    let chosen = try selection(child)
    let first = file("one", path: ["café.jpg"])
    let equivalents = ["cafe\u{301}.jpg", "CAFÉ.JPG", "ｃａｆé.jpg"]
    let prior = try scan(chosen, [first])
    for name in equivalents {
      let second = file("two", path: [name])
      XCTAssertThrowsError(try scan(chosen, [first, second], elapsed: 10_000)) {
        XCTAssertEqual($0 as? Plan.Failure, .duplicateIdentity)
      }
    }
    let distinct = file("two", path: ["cafe-2.jpg"])
    let current = try scan(chosen, [first, distinct], elapsed: 10_000)
    let pages = try Plan.ReviewPages(previous: prior, current: current, selection: chosen)
    XCTAssertEqual(try pages.files(on: 0, checking: current), [first])
  }

  func testCameraPagesAdvancePastOccupiedBatchAndRecheckExactSource() async throws {
    let (_, child) = try await directory()
    let chosen = try selection(child)
    let files = (0..<33).map { file("image\($0)") }
    let first = try scan(chosen, files)
    let second = try scan(chosen, files, elapsed: 10_000)
    let pages = try Plan.ReviewPages(previous: first, current: second, selection: chosen)
    XCTAssertEqual(pages.count, 3)
    let reordered = try scan(chosen, Array(files.reversed()), elapsed: 11_000)
    let verified = try (0..<3).map { try pages.files(on: $0, checking: reordered) }
    XCTAssertEqual(verified.map(\.count), [16, 16, 1])
    XCTAssertEqual(verified.flatMap { $0 }, files)
    XCTAssertThrowsError(try pages.files(on: Int.max, checking: second))
    XCTAssertThrowsError(try pages.files(on: -1, checking: second))
    var changed = files
    changed[32] = file("image32", size: 5)
    let stale = try scan(chosen, changed, elapsed: 12_000)
    XCTAssertThrowsError(try pages.files(on: 2, checking: stale))
    let missing = try scan(chosen, Array(files.dropLast()), elapsed: 12_000)
    XCTAssertThrowsError(try pages.files(on: 2, checking: missing))
    let other = try scan(selection(child, sourceID: UUID()), files, elapsed: 12_000)
    XCTAssertThrowsError(try pages.files(on: 2, checking: other))
    let restarted = try scan(chosen, files, elapsed: 12_000, process: UUID())
    XCTAssertThrowsError(try pages.files(on: 2, checking: restarted))
    XCTAssertThrowsError(try pages.files(on: 0, checking: first))
  }

  func testCameraPagesRejectRenamedUnicodeSpellingsAndDoNotAdmitLateFiles() async throws {
    let (_, child) = try await directory()
    let chosen = try selection(child)
    let files = [file(path: ["café.jpg"])]
    let previous = try scan(chosen, files)
    let current = try scan(chosen, files + [file("late")], elapsed: 10_001)
    let pages = try Plan.ReviewPages(previous: previous, current: current, selection: chosen)
    XCTAssertEqual(try pages.files(on: 0, checking: current), files)
    let renamed = try scan(chosen, [file(path: ["cafe\u{301}.jpg"])], elapsed: 12_000)
    XCTAssertThrowsError(try pages.files(on: 0, checking: renamed))
  }

  private func photoRow(
    _ id: String, live: Bool = false, created: TimeInterval = 1_010,
    filename: String = "shot.jpg", paired: Bool = true
  ) throws -> PhotoBackupSchedulePage.Asset {
    var resources = [
      PhotoBackupResource(kind: .photo, filename: filename, typeIdentifier: "public.jpeg")
    ]
    if live && paired {
      resources.append(
        PhotoBackupResource(
          kind: .pairedVideo, filename: "shot.mov", typeIdentifier: "public.movie"))
    }
    return .init(
      cursor: try PhotoBackupPageCursor(identifier: id),
      metadata: PhotoBackupAsset(
        identifier: id, media: .photo, livePhoto: live,
        created: Date(timeIntervalSince1970: created), resources: resources))
  }

  private func photoPage(
    _ rows: [PhotoBackupSchedulePage.Asset], setup: Plan.Setup,
    in folder: EncryptedDirectory, access: PhotoBackupAccess = .full, more: Bool = false
  ) throws -> EncryptedPhotoPage {
    try EncryptedPhotoPage(
      rows: rows.sorted { $0.cursor < $1.cursor }, access: access, setup: setup,
      account: EncryptedSpaceFixtures.account, destination: folder, proof: Data([3]),
      observedAt: Date(timeIntervalSince1970: 1_200), moreAssets: more)
  }

  func testScheduleRequiresOptInAndReopensOnlyWithOriginalVaultRoute() async throws {
    let account = EncryptedSpaceFixtures.account
    let (root, folder) = try await directory()
    let (_, replaced) = try await directory(childID: "replacement")
    let proof = Data([3])
    let initial = try Plan.Setup(
      photosAfter: activated, account: account, destination: folder, proof: proof)
    XCTAssertNil(initial.schedule)
    XCTAssertThrowsError(try initial.scheduling(on: [root], proof: proof))
    XCTAssertThrowsError(try initial.scheduling(on: [root, replaced], proof: proof))
    XCTAssertThrowsError(try initial.scheduling(on: [root, folder], proof: Data([4])))
    let enabled = try initial.scheduling(on: [root, folder], proof: proof)
    let page = try photoPage([photoRow("one")], setup: enabled, in: folder, more: true)
    let next = try enabled.advancing(after: page)
    let key = SymmetricKey(data: Data(repeating: 8, count: 32))
    let sealed = try next.seal(accountID: account.id, using: key)
    XCTAssertThrowsError(try Plan.Setup(opening: sealed, accountID: "other", using: key))
    let restored = try Plan.Setup(opening: sealed, accountID: account.id, using: key)
    let schedule = try XCTUnwrap(restored.schedule)
    XCTAssertEqual(schedule, enabled.schedule)
    XCTAssertFalse(schedule.matches(root: root, proof: Data([4])))
    let resolved = try await schedule.resolve(root: root, proof: proof) { _ in [replaced, folder] }
    XCTAssertTrue(resolved.last?.sameVaultLocation(as: folder) == true)
    for children in [[], [replaced], [folder, folder]] {
      do {
        _ = try await schedule.resolve(root: root, proof: proof) { _ in children }
        XCTFail("Missing, replaced or ambiguous destination must stop the schedule")
      } catch Plan.Failure.changedSelection {}
    }
    let disabled = restored.stoppingSchedule()
    XCTAssertNil(disabled.schedule)
    XCTAssertEqual(disabled.photoCursor, restored.photoCursor)
    XCTAssertNotEqual(
      try disabled.scheduling(on: [root, folder], proof: proof).schedule?.consentID,
      schedule.consentID)
    XCTAssertThrowsError(try disabled.advancing(after: page))
    XCTAssertEqual(
      try photoPage([photoRow("one")], setup: disabled, in: folder)
        .items.first?.receipt.storageName, page.items.first?.receipt.storageName)
  }

  func testScheduledFilesStillRequireOriginalGrantAndExcludeLegacyApprovals() async throws {
    let account = EncryptedSpaceFixtures.account
    let (root, folder) = try await directory()
    let proof = Data([3])
    let legacy = try Plan.Setup(
      sourceID: source, profileRevision: UUID(), activatedAt: activated,
      account: account, destination: folder, proof: proof)
    XCTAssertThrowsError(try legacy.scheduling(on: [root, folder], proof: proof))
    let initial = try Plan.Setup(
      grant: grant(account), folderDigest: Data(repeating: 1, count: 32),
      activatedAt: activated, account: account, destination: folder, proof: proof)
    let enabled = try initial.scheduling(on: [root, folder], proof: proof)
    XCTAssertEqual(enabled.stoppingSchedule(), initial)
    XCTAssertThrowsError(
      try enabled.selection(
        profileRevision: UUID(), grant: nil, account: account,
        destination: folder, proof: proof))
  }

  func testPhotosApprovalReopensOnlyAtBoundVaultWithoutFilesGrant() async throws {
    let account = EncryptedSpaceFixtures.account
    let (root, folder) = try await directory()
    let setup = try Plan.Setup(
      photosAfter: activated, account: account, destination: folder, proof: Data([3]))
    let key = SymmetricKey(data: Data(repeating: 2, count: 32))
    let sealed = try setup.seal(accountID: account.id, using: key)
    let restored = try Plan.Setup(opening: sealed, accountID: account.id, using: key)
    XCTAssertTrue(restored.usesPhotos)
    XCTAssertEqual(restored, setup)
    XCTAssertThrowsError(
      try setup.requireSource(profileRevision: UUID(), grant: grant(account), account: account))
    XCTAssertThrowsError(
      try setup.photoSelection(account: account, destination: root, proof: Data([3])))
    XCTAssertThrowsError(
      try setup.photoSelection(account: account, destination: folder, proof: Data([4])))
    let other = try await directory(childID: "replaced")
    XCTAssertThrowsError(try photoPage([], setup: setup, in: other.1))
    let files = try Plan.Setup(
      grant: grant(account), folderDigest: Data(repeating: 1, count: 32),
      activatedAt: activated, account: account, destination: folder, proof: Data([3]))
    XCTAssertFalse(files.usesPhotos)
    XCTAssertThrowsError(try photoPage([], setup: files, in: folder))
  }

  func testPhotoReceiptsSeparateResourcesAndSurviveCursorAndRestart() async throws {
    let account = EncryptedSpaceFixtures.account
    let (_, folder) = try await directory()
    let setup = try Plan.Setup(
      photosAfter: activated, account: account, destination: folder, proof: Data([3]))
    let rows = try [photoRow("live", live: true), photoRow("same-name")]
    let page = try photoPage(rows, setup: setup, in: folder, more: true)
    XCTAssertEqual(page.items.count, 3)
    let receipts = page.items.map { $0.receipt.storageName }
    XCTAssertEqual(Set(receipts).count, 3)
    let next = try setup.advancing(after: page)
    XCTAssertNotNil(next.photoCursor)
    XCTAssertEqual(page.nextReviewCursor, next.photoCursor)
    XCTAssertThrowsError(try next.advancing(after: page))
    let key = SymmetricKey(data: Data(repeating: 5, count: 32))
    let restored = try Plan.Setup(
      opening: next.seal(accountID: account.id, using: key), accountID: account.id, using: key)
    XCTAssertEqual(restored, next)
    let reread = try photoPage(rows, setup: restored, in: folder)
    XCTAssertFalse(reread.hasMore)
    XCTAssertNil(reread.nextReviewCursor)
    XCTAssertNil(try restored.advancing(after: reread).photoCursor)
    XCTAssertEqual(reread.items.map { $0.receipt.storageName }, receipts)
    for item in page.items {
      XCTAssertThrowsError(try item.admit(byteCount: 0))
      XCTAssertThrowsError(try item.admit(byteCount: EncryptedCameraSelection.maximumBytes + 1))
      let larger = try item.admit(byteCount: 512 * 1_024 * 1_024 + 1)
      XCTAssertEqual(larger.file.size, 536_870_913)
      let checked = try item.admit(byteCount: EncryptedCameraSelection.maximumBytes)
      XCTAssertTrue(checked.matchesDestination(folder))
      XCTAssertEqual(setup.uploadID(for: checked.file).storageName, item.receipt.storageName)
      XCTAssertNoThrow(try EncryptedCameraUniqueName(file: checked.file))
    }
  }

  func testPhotosRejectLimitedAccessStaleDatesAndAmbiguousInventory() async throws {
    let (_, folder) = try await directory()
    let setup = try Plan.Setup(
      photosAfter: activated, account: EncryptedSpaceFixtures.account, destination: folder,
      proof: Data([3]))
    let row = try photoRow("a")
    for access in [PhotoBackupAccess.denied, .limited, .notDetermined, .restricted] {
      XCTAssertThrowsError(try photoPage([row], setup: setup, in: folder, access: access))
    }
    for created in [999.0, 1_000, 1_201] {
      XCTAssertThrowsError(
        try photoPage([photoRow("a", created: created)], setup: setup, in: folder))
    }
    XCTAssertThrowsError(try photoPage([row, row], setup: setup, in: folder))
    let mismatch = PhotoBackupSchedulePage.Asset(
      cursor: try PhotoBackupPageCursor(identifier: "b"), metadata: row.metadata)
    XCTAssertThrowsError(try photoPage([mismatch], setup: setup, in: folder))
    let page = try photoPage(
      [
        photoRow("x", live: true, paired: false), photoRow("y", filename: "../other.jpg"),
        photoRow("z", filename: String(repeating: "a", count: 126) + ".jpg"), row,
      ], setup: setup, in: folder)
    XCTAssertEqual(page.skipped, 3)
    XCTAssertEqual(page.items.map(\.label), ["shot.jpg"])
  }

  func testEncryptedPhotoPageBudgetDoesNotSplitLivePhoto() async throws {
    let (_, folder) = try await directory()
    let setup = try Plan.Setup(
      photosAfter: activated, account: EncryptedSpaceFixtures.account, destination: folder,
      proof: Data([3]))
    let rows = try (0..<8).map { try photoRow(String($0)) }.sorted { $0.cursor < $1.cursor }
    let pair = try photoRow(XCTUnwrap(rows.last?.metadata?.identifier), live: true)
    let page = try photoPage(Array(rows.prefix(7)) + [pair], setup: setup, in: folder)
    XCTAssertEqual(page.items.count, 7)
    XCTAssertEqual(try setup.advancing(after: page).photoCursor, rows[6].cursor)
    XCTAssertThrowsError(try photoPage(rows + [photoRow("overflow")], setup: setup, in: folder))
  }
}
