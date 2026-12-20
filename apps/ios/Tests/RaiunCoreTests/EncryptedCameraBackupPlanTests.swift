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
}
