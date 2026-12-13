import XCTest

@testable import RaiunCore

final class FolderSyncDecisionTests: XCTestCase {
  private typealias Decision = FolderSyncDecision
  private typealias Phone = Decision.Observation<Decision.Local>
  private typealias Server = Decision.Observation<Decision.Remote>

  private let phone = Decision.Local(sha256: String(repeating: "a", count: 64))!
  private let edit = Decision.Local(sha256: String(repeating: "b", count: 64))!
  private let server = Decision.Remote(resourceID: "café", etag: "\"one\"")!
  private let revision = Decision.Remote(resourceID: "café", etag: "\"two\"")!
  private var pair: Decision.Baseline { .init(local: phone, remote: server) }

  private func compare(
    _ local: Phone, _ remote: Server, tracked: Bool = true, pending: Bool = false
  ) -> Decision {
    Decision.compare(
      baseline: tracked ? pair : nil, local: local, remote: remote, pendingDownload: pending)
  }

  func testFirstComparisonOnlySuggestsCreatesWithConfirmedAbsence() {
    XCTAssertEqual(compare(.missing, .missing, tracked: false), .unchanged)
    XCTAssertEqual(
      compare(.file(phone), .missing, tracked: false),
      .suggestUpload(source: phone, destination: nil))
    XCTAssertEqual(
      compare(.missing, .file(server), tracked: false),
      .suggestDownload(source: server, preserving: nil))
    XCTAssertEqual(
      compare(.file(phone), .file(server), tracked: false), .conflict(.noCommonBaseline))
  }

  func testEditsRetainTheExactOtherVersion() {
    XCTAssertEqual(compare(.file(phone), .file(server)), .unchanged)
    XCTAssertEqual(
      compare(.file(edit), .file(server)), .suggestUpload(source: edit, destination: server))
    XCTAssertEqual(
      compare(.file(phone), .file(revision)), .suggestDownload(source: revision, preserving: phone))
    XCTAssertEqual(compare(.file(edit), .file(revision)), .conflict(.bothEdited))
  }

  func testResourceIdentifiersAreOpaqueEvenWithEquivalentUnicode() throws {
    for id in ["replacement", "cafe\u{301}"] {
      let replacement = try XCTUnwrap(Decision.Remote(resourceID: id, etag: server.etag))
      for local in [phone, edit] {
        XCTAssertEqual(
          compare(.file(local), .file(replacement)), .conflict(.remoteIdentityChanged))
      }
    }
  }

  func testTrackedCopiesAreNeverAutomaticallyRestoredOrDeleted() {
    for local in [Phone.file(phone), .file(edit), .missing] {
      XCTAssertEqual(compare(local, .missing), .conflict(.previousCopyMissing))
    }
    for remote in [server, revision] {
      XCTAssertEqual(compare(.missing, .file(remote)), .conflict(.previousCopyMissing))
    }
  }

  func testUnverifiedAndOccupiedPathsCannotProduceWork() {
    for tracked in [true, false] {
      for pending in [true, false] {
        for local in [Phone.file(edit), .missing, .nonFile, .unverified] {
          XCTAssertEqual(
            compare(local, .unverified, tracked: tracked, pending: pending), .awaitingVerification)
        }
        for remote in [Server.file(server), .missing, .nonFile, .unverified] {
          XCTAssertEqual(
            compare(.unverified, remote, tracked: tracked, pending: pending), .awaitingVerification)
        }
        XCTAssertEqual(
          compare(.nonFile, .file(server), tracked: tracked, pending: pending), .conflict(.occupied)
        )
        XCTAssertEqual(
          compare(.file(edit), .nonFile, tracked: tracked, pending: pending), .conflict(.occupied))
      }
    }
  }

  func testPartialDownloadsCannotFlowBackToTheServer() {
    for tracked in [true, false] {
      for remote in [Server.file(server), .file(revision), .missing] {
        XCTAssertEqual(
          compare(.file(edit), remote, tracked: tracked, pending: true),
          .conflict(.interruptedDownload))
      }
    }
    XCTAssertEqual(compare(.file(phone), .file(server), pending: true), .unchanged)
    XCTAssertEqual(
      compare(.missing, .file(server), tracked: false, pending: true),
      .suggestDownload(source: server, preserving: nil))
  }

  func testRejectsSizeAndTimeWeakTagsAndMalformedEvidence() {
    for digest in ["16:1733980000", String(repeating: "A", count: 64), "", phone.sha256 + "0"] {
      XCTAssertNil(Decision.Local(sha256: digest))
    }
    for tag in [nil, "", "*", "W/\"one\"", "\"one\", \"two\""] {
      XCTAssertNil(Decision.Remote(resourceID: "resource", etag: tag))
    }
    for id in ["", "   ", "a\nb", String(repeating: "a", count: 4_097)] {
      XCTAssertNil(Decision.Remote(resourceID: id, etag: server.etag))
    }
  }

  private typealias Review = FolderSyncReview

  private func review(
    local: [Review.Entry<Phone>], remote: [Review.Entry<Server>] = [],
    history: [Review.Entry<Review.History>] = [], offerServerCopies: Bool = false,
    serverCopies: [Review.Entry<Decision.Baseline>] = [], offerLocalEdits: Bool = false
  ) throws -> [Review.Entry<Decision>] {
    try Review.compare(
      local: .init(entries: local, complete: true), remote: .init(entries: remote, complete: true),
      history: history, offerServerCopies: offerServerCopies, serverCopies: serverCopies,
      offerLocalEdits: offerLocalEdits)
  }

  @MainActor
  func testVerifiedLocalEditRequiresExplicitOptIn() async throws {
    let name = "report.pdf"
    let history: [Review.Entry<Review.History>] = [
      .init(name: name, value: .init(baseline: pair, pendingDownload: false))
    ]
    let local: [Review.Entry<Phone>] = [.init(name: name, value: .file(edit))]
    let remote: [Review.Entry<Server>] = [.init(name: name, value: .file(server))]
    let pairID = UUID()
    let revision = UUID()
    let now = ContinuousClock.now
    let manual = try XCTUnwrap(review(local: local, remote: remote, history: history).first)
    XCTAssertEqual(manual.value, .suggestUpload(source: edit, destination: server))
    let defaultPreview = FolderSyncPreview(
      pairID: pairID, revision: revision, rows: [manual], now: now)
    XCTAssertThrowsError(
      try defaultPreview.consume(manual, pairID: pairID, revision: revision, now: now)
    ) {
      XCTAssertEqual($0 as? FolderSyncPreview.Failure, .manual)
    }

    let rows = try review(local: local, remote: remote, history: history, offerLocalEdits: true)
    let offered = try XCTUnwrap(rows.first)
    XCTAssertEqual(offered.value, .offerLocalEdit(local: edit, previous: pair))
    let preview = FolderSyncPreview(pairID: pairID, revision: revision, rows: rows, now: now)
    XCTAssertEqual(
      try preview.consume(offered, pairID: pairID, revision: revision, now: now),
      .uploadEdit(local: edit, previous: pair))
    let fresh = FolderSyncPreview(pairID: pairID, revision: revision, rows: rows, now: now)
    XCTAssertNoThrow(try preview.confirm(offered, against: fresh, now: now))
    XCTAssertNil(
      FolderSyncPreview.copy(
        for: .init(name: name, value: .offerLocalEdit(local: phone, previous: pair))))
  }

  func testLocalEditReviewRefusesChangedMissingOrUnverifiedEvidence() throws {
    let name = "report.pdf"
    let tracked = Review.History(baseline: pair, pendingDownload: false)
    let pending = Review.History(baseline: pair, pendingDownload: true)
    let replaced = try XCTUnwrap(Decision.Remote(resourceID: "cafe\u{301}", etag: server.etag))
    let cases: [(Phone, [Review.Entry<Server>], Review.History?, Decision)] = [
      (.file(edit), [.init(name: name, value: .file(revision))], tracked, .conflict(.bothEdited)),
      (
        .file(edit), [.init(name: name, value: .file(replaced))], tracked,
        .conflict(.remoteIdentityChanged)
      ),
      (.file(edit), [], tracked, .conflict(.previousCopyMissing)),
      (.file(edit), [.init(name: name, value: .unverified)], tracked, .awaitingVerification),
      (
        .file(edit), [.init(name: name, value: .file(server))], pending,
        .conflict(.interruptedDownload)
      ),
      (.file(edit), [.init(name: name, value: .file(server))], nil, .conflict(.noCommonBaseline)),
      (.file(phone), [.init(name: name, value: .file(server))], tracked, .unchanged),
    ]
    for (local, remote, history, expected) in cases {
      let rows = try review(
        local: [.init(name: name, value: local)], remote: remote,
        history: history.map { [.init(name: name, value: $0)] } ?? [], offerLocalEdits: true)
      XCTAssertEqual(rows.map(\.value), [expected])
      XCTAssertNil(FolderSyncPreview.copy(for: try XCTUnwrap(rows.first)))
    }
  }

  func testLocalEditReviewRefusesAliasesArtifactsAndServerCopyHistory() throws {
    let name = "report.pdf"
    let local: [Review.Entry<Phone>] = [.init(name: name, value: .file(edit))]
    let remote: [Review.Entry<Server>] = [.init(name: name, value: .file(server))]
    let history: [Review.Entry<Review.History>] = [
      .init(name: name, value: .init(baseline: pair, pendingDownload: false))
    ]

    for occupant in ["REPORT.pdf", ".\(name).icloud"] {
      let rows = try review(
        local: local + [.init(name: occupant, value: .unverified)], remote: remote,
        history: history, offerLocalEdits: true)
      XCTAssertNil(FolderSyncPreview.copy(for: try XCTUnwrap(rows.first { $0.name == name })))
    }
    let withSavedSibling = try review(
      local: local, remote: remote, history: history,
      serverCopies: [.init(name: name, value: pair)], offerLocalEdits: true)
    XCTAssertNil(FolderSyncPreview.copy(for: try XCTUnwrap(withSavedSibling.first)))

    for artifact in [
      "Raiun server copy-1234-report.pdf", ".pending-report.pdf", ".trashed-report.pdf",
    ] {
      let rows = try review(
        local: [.init(name: artifact, value: .file(edit))],
        remote: [.init(name: artifact, value: .file(server))],
        history: [.init(name: artifact, value: .init(baseline: pair, pendingDownload: false))],
        offerLocalEdits: true)
      XCTAssertTrue(rows.isEmpty)
      XCTAssertNil(
        FolderSyncPreview.copy(
          for: .init(name: artifact, value: .offerLocalEdit(local: edit, previous: pair))))
    }
  }

  @MainActor
  func testReviewedLocalEditCannotBeConfirmedAfterTheLocalHashOrRemoteRevisionChanges() async throws
  {
    let name = "report.pdf"
    let history: [Review.Entry<Review.History>] = [
      .init(name: name, value: .init(baseline: pair, pendingDownload: false))
    ]
    let anotherEdit = try XCTUnwrap(Decision.Local(sha256: String(repeating: "c", count: 64)))
    let pairID = UUID()
    let revisionID = UUID()
    let now = ContinuousClock.now
    let reviewedRows = try review(
      local: [.init(name: name, value: .file(edit))],
      remote: [.init(name: name, value: .file(server))], history: history, offerLocalEdits: true)
    let selection = try XCTUnwrap(reviewedRows.first)

    for (local, remote) in [(anotherEdit, server), (edit, revision)] {
      let initial = FolderSyncPreview(
        pairID: pairID, revision: revisionID, rows: reviewedRows, now: now)
      let freshRows = try review(
        local: [.init(name: name, value: .file(local))],
        remote: [.init(name: name, value: .file(remote))], history: history, offerLocalEdits: true)
      let fresh = FolderSyncPreview(pairID: pairID, revision: revisionID, rows: freshRows, now: now)
      _ = try initial.consume(selection, pairID: pairID, revision: revisionID, now: now)
      XCTAssertThrowsError(try initial.confirm(selection, against: fresh, now: now)) {
        XCTAssertEqual($0 as? FolderSyncPreview.Failure, .stale)
      }
    }
  }

  func testConflictCopiesRequireOptInAndKeepTheTwoReviewedVersions() throws {
    let name = "report.pdf"
    let records: [Review.Entry<Review.History>] = [
      .init(name: name, value: .init(baseline: pair, pendingDownload: false))
    ]
    let local: [Review.Entry<Phone>] = [.init(name: name, value: .file(edit))]
    let remote: [Review.Entry<Server>] = [.init(name: name, value: .file(revision))]
    for (history, conflict) in [
      ([], Decision.Conflict.noCommonBaseline), (records, .bothEdited),
    ] {
      XCTAssertEqual(
        try review(local: local, remote: remote, history: history).first?.value,
        .conflict(conflict))
      XCTAssertEqual(
        try review(local: local, remote: remote, history: history, offerServerCopies: true)
          .first?.value,
        .offerServerCopy(
          .init(
            local: edit, remote: revision,
            destinationName: "Raiun server copy-f3d5555331a6b5dc-report.pdf")))
    }
    XCTAssertEqual(
      try review(
        local: [.init(name: name, value: .file(phone))], remote: remote, history: records,
        offerServerCopies: true
      ).first?.value,
      .offerServerCopy(
        .init(
          local: phone, remote: revision,
          destinationName: "Raiun server copy-f3d5555331a6b5dc-report.pdf")))
  }

  func testConflictCopiesRejectInterruptedMissingReplacedUnverifiedAndAliasedOriginals() throws {
    let name = "café.pdf"
    let local: [Review.Entry<Phone>] = [.init(name: name, value: .file(edit))]
    let current: [Review.Entry<Server>] = [.init(name: name, value: .file(revision))]
    let replaced = try XCTUnwrap(Decision.Remote(resourceID: "replacement", etag: revision.etag))
    let tracked: [Review.Entry<Review.History>] = [
      .init(name: name, value: .init(baseline: pair, pendingDownload: false))
    ]
    let pending: [Review.Entry<Review.History>] = [
      .init(name: name, value: .init(baseline: nil, pendingDownload: true))
    ]
    XCTAssertEqual(
      try review(local: local, remote: current, history: pending, offerServerCopies: true)
        .first?.value, .conflict(.interruptedDownload))
    XCTAssertEqual(
      try review(
        local: local, remote: [.init(name: name, value: .file(replaced))],
        history: tracked, offerServerCopies: true
      ).first?.value, .conflict(.remoteIdentityChanged))
    XCTAssertEqual(
      try review(local: local, history: tracked, offerServerCopies: true).first?.value,
      .conflict(.previousCopyMissing))
    XCTAssertEqual(
      try review(
        local: local, remote: [.init(name: name, value: .unverified)],
        offerServerCopies: true
      ).first?.value, .awaitingVerification)
    XCTAssertEqual(
      try review(
        local: local, remote: [.init(name: "cafe\u{301}.pdf", value: .file(revision))],
        offerServerCopies: true
      ).map(\.value), [.conflict(.occupied), .conflict(.occupied)])
  }

  func testConflictCopyNameReservesBothInventoriesAndNeverOffersCopiesOfCopies() throws {
    let original = "report.pdf"
    let destination = "Raiun server copy-f3d5555331a6b5dc-report.pdf"
    let local: [Review.Entry<Phone>] = [.init(name: original, value: .file(edit))]
    let remote: [Review.Entry<Server>] = [.init(name: original, value: .file(revision))]
    for occupied in [destination, destination.uppercased(), ".\(destination).icloud"] {
      let withLocalOccupant = try review(
        local: local + [.init(name: occupied, value: .unverified)], remote: remote,
        offerServerCopies: true)
      let withRemoteOccupant = try review(
        local: local, remote: remote + [.init(name: occupied, value: .unverified)],
        offerServerCopies: true)
      for rows in [withLocalOccupant, withRemoteOccupant] {
        XCTAssertEqual(rows.first { $0.name == original }?.value, .conflict(.noCommonBaseline))
        XCTAssertFalse(rows.contains { $0.name == destination })
      }
    }
    let later = try XCTUnwrap(Decision.Remote(resourceID: revision.resourceID, etag: "\"later\""))
    let laterRows = try review(
      local: local + [.init(name: destination, value: .file(phone))],
      remote: [.init(name: original, value: .file(later))], offerServerCopies: true)
    XCTAssertEqual(laterRows.map(\.name), [original])
    let fresh = try XCTUnwrap(laterRows.first)
    guard case .offerServerCopy(let copy) = fresh.value else {
      return XCTFail("A new remote revision needs a different reviewed destination")
    }
    XCTAssertNotEqual(copy.destinationName, destination)
  }

  func testConflictCopyNameFitsLongUnicodeAndKeepsAnOrdinaryExtension() throws {
    for name in [
      String(repeating: "界", count: 83) + ".png",
      String(repeating: "a", count: 59) + "📄.png",
    ] {
      let review = try review(
        local: [.init(name: name, value: .file(edit))],
        remote: [.init(name: name, value: .file(revision))], offerServerCopies: true)
      guard case .offerServerCopy(let copy)? = review.first?.value else {
        return XCTFail("Expected a legal sibling name for the long filename")
      }
      XCTAssertLessThanOrEqual(copy.destinationName.utf8.count, 255)
      XCTAssertTrue(copy.destinationName.hasSuffix(".png"))
      XCTAssertFalse(copy.destinationName.contains("\u{FFFD}"))
      XCTAssertTrue(Review.validCopyName(copy.destinationName))
    }
  }

  func testReviewUsesExactPerNameHistoryAndKeepsMissingPairsVisible() throws {
    let previous = Review.History(baseline: pair, pendingDownload: false)
    let rows = try review(
      local: [
        .init(name: "local", value: .file(phone)), .init(name: "changed", value: .file(edit)),
      ],
      remote: [
        .init(name: "remote", value: .file(server)), .init(name: "changed", value: .file(server)),
      ],
      history: [.init(name: "changed", value: previous), .init(name: "lost", value: previous)])
    XCTAssertEqual(rows.map(\.name), ["changed", "local", "lost", "remote"])
    XCTAssertEqual(
      rows.map(\.value),
      [
        .suggestUpload(source: edit, destination: server),
        .suggestUpload(source: phone, destination: nil), .conflict(.previousCopyMissing),
        .suggestDownload(source: server, preserving: nil),
      ])
  }

  func testReviewBlocksByteDistinctAliasesOnEitherSide() throws {
    for (first, second) in [("Note", "note"), ("café", "cafe\u{301}"), ("Ａ", "A"), ("ß", "ss")] {
      let rows = try review(
        local: [.init(name: first, value: .file(phone))],
        remote: [.init(name: second, value: .file(server))])
      XCTAssertEqual(rows.map(\.value), [.conflict(.occupied), .conflict(.occupied)])
    }
  }

  func testReviewSkipsTemporaryAndServerCopiesAndBlocksVaults() throws {
    let names = [
      "Raiun server copy-1234-note", ".Trashed-doc", ".pending-photo", "private.VAULT",
      "private2.ｖａｕｌｔ",
    ]
    let rows = try review(local: names.map { .init(name: $0, value: .file(phone)) })
    XCTAssertEqual(rows.map(\.name), ["private.VAULT", "private2.ｖａｕｌｔ"])
    XCTAssertEqual(rows.map(\.value), [.conflict(.occupied), .conflict(.occupied)])
  }

  func testInvalidNamesAndDuplicateEntriesInvalidateTheInventory() {
    for name in [
      " name", "name ", "..", "a/b", "a／b", "℅", "%2f", "%252f", String(repeating: "é", count: 128),
    ] {
      XCTAssertThrowsError(try review(local: [.init(name: name, value: .file(phone))])) {
        XCTAssertEqual($0 as? Review.Failure, .invalidEntry)
      }
    }
    let file = Review.Entry<Phone>(name: "same", value: .file(phone))
    XCTAssertThrowsError(try review(local: [file, file]))
    XCTAssertThrowsError(try review(local: [.init(name: "same", value: .missing)]))
    XCTAssertThrowsError(try review(local: Array(repeating: file, count: 10_001)))
  }

  func testPartialListingsDoNotProveAbsence() {
    for localComplete in [true, false] {
      XCTAssertThrowsError(
        try Review.compare(
          local: .init(
            entries: [.init(name: "phone", value: .file(phone))], complete: localComplete),
          remote: .init(
            entries: [.init(name: "remote", value: .file(server))], complete: !localComplete),
          history: []))
    }
  }
}
