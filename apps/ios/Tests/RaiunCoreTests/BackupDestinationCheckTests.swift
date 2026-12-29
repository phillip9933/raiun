import Foundation
import XCTest

@testable import RaiunCore

final class BackupDestinationCheckTests: XCTestCase {
  private let fixture = BackupDestinationFixture()

  func testCompleteDateFolderListingsDistinguishAbsenceFromExactOccupancy() async throws {
    let missingYear = BackupDestinationTransport(fixture.baseProof + [fixture.baseInventory()])
    let yearResult = try await fixture.check(missingYear)
    XCTAssertEqual(yearResult, .missing)
    let yearRequests = await missingYear.requests
    XCTAssertEqual(yearRequests.count, 4)
    XCTAssertEqual(yearRequests.last?.url, fixture.base)

    let missingFile = BackupDestinationTransport(fixture.pathProof + [fixture.monthInventory()])
    let fileResult = try await fixture.check(missingFile)
    XCTAssertEqual(fileResult, .missing)

    let occupied = BackupDestinationTransport(fixture.occupiedProof)
    let occupiedResult = try await fixture.check(occupied)
    guard case .occupied(let item) = occupiedResult else {
      return XCTFail("An existing file must count as occupied without comparing contents")
    }
    XCTAssertEqual(item.id, "photo")
    let requests = await occupied.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"] + Array(repeating: "PROPFIND", count: 5))
  }

  func testAutomaticParentAdmitsOnlyTheCompleteExistingPath() async throws {
    let missingLeaf = BackupDestinationTransport(fixture.pathProof + [fixture.monthInventory()])
    let vacant = try await fixture.automaticParent(missingLeaf)
    XCTAssertEqual(vacant?.id, "month")
    XCTAssertEqual(vacant?.original, .missing)
    let completeRequests = await missingLeaf.requests
    XCTAssertEqual(completeRequests.last?.url, fixture.month)
    XCTAssertEqual(completeRequests.last?.value(forHTTPHeaderField: "Depth"), "1")

    let occupiedLeaf = BackupDestinationTransport(fixture.occupiedProof)
    let occupied = try await fixture.automaticParent(occupiedLeaf)
    XCTAssertEqual(occupied?.id, "month")
    guard case .occupied(let original) = try XCTUnwrap(occupied).original else {
      return XCTFail("An existing original must remain visible to the backup policy")
    }
    XCTAssertEqual(original.id, "photo")

    let missingYear = BackupDestinationTransport(fixture.baseProof + [fixture.baseInventory()])
    let year = try await fixture.automaticParent(missingYear)
    XCTAssertNil(year)
    let yearRequests = await missingYear.requests
    XCTAssertEqual(yearRequests.count, 4)
    XCTAssertEqual(yearRequests.last?.url, fixture.base)

    let emptyYear = fixture.xml([fixture.collection(fixture.year, id: "year")])
    let missingMonth = BackupDestinationTransport(Array(fixture.pathProof.dropLast()) + [emptyYear])
    let month = try await fixture.automaticParent(missingMonth)
    XCTAssertNil(month)
    let monthRequests = await missingMonth.requests
    XCTAssertEqual(monthRequests.count, 5)
    XCTAssertEqual(monthRequests.last?.url, fixture.year)

    let truncated = fixture.baseInventory()
    let page = HTTPResponse(status: 207, body: truncated.body, link: "<next>; rel=next")
    let incomplete = BackupDestinationTransport(fixture.baseProof + [page])
    do {
      _ = try await fixture.automaticParent(incomplete)
      XCTFail("Incomplete data must fail instead of admitting or silently skipping a parent")
    } catch let error as CloudError {
      XCTAssertEqual(error, .invalidResponse)
    }
  }

  func testJournaledAncestorsAreCheckedWithFolderCreationOff() async throws {
    let full = BackupDestinationTransport(fixture.occupiedProof)
    let expectedYear = AutomaticBackupFolder(url: fixture.year, id: "year")
    let expectedMonth = AutomaticBackupFolder(url: fixture.month, id: "month")
    let result = try await fixture.scheduledParent(
      full, allowCreation: false, expected: [expectedYear, expectedMonth])
    guard case .ready(let id, .occupied(let original)) = result else {
      return XCTFail("The verified path did not admit its original")
    }
    XCTAssertEqual(id, "month")
    XCTAssertEqual(original.id, "photo")
    let checked = await full.folderEvents
    XCTAssertEqual(
      checked,
      [
        .checked(fixture.year, fixture.baseFolder, "year"),
        .checked(fixture.month, expectedYear, "month"),
      ])

    let missing = BackupDestinationTransport(fixture.baseProof + [fixture.baseInventory()])
    let resultWithoutConsent = try await fixture.scheduledParent(missing, allowCreation: false)
    XCTAssertEqual(resultWithoutConsent, .missing)
    let missingEvents = await missing.folderEvents
    XCTAssertEqual(missingEvents, [.checked(fixture.year, fixture.baseFolder, nil)])

    for allowCreation in [false, true] {
      for before in [
        fixture.baseInventory(),
        fixture.baseInventory([fixture.collection(fixture.year, id: "replaced-year")]),
      ] {
        let transport = BackupDestinationTransport(fixture.baseProof + [before])
        do {
          _ = try await fixture.scheduledParent(
            transport, allowCreation: allowCreation, expected: [expectedYear])
          XCTFail("A missing or changed verified ancestor was admitted")
        } catch {
          XCTAssertEqual(error as? CloudError, .preconditionRequired)
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])
      }
    }
  }

  func testScheduledFolderCreationReservesThenMakesOnlyOneVerifiedCollection() async throws {
    let folder = AutomaticBackupFolder(url: fixture.year, id: "created-year")
    let before = fixture.baseProof + [fixture.baseInventory()]
    let after =
      fixture.baseProof + [
        fixture.baseInventory([fixture.collection(folder.url, id: folder.id)]),
        fixture.xml([fixture.collection(folder.url, id: folder.id)]),
      ]
    let transport = BackupDestinationTransport(before + [fixture.created] + after)
    let result = try await fixture.scheduledParent(transport, allowCreation: true)
    XCTAssertEqual(result, .created(folder))
    let events = await transport.folderEvents
    XCTAssertEqual(
      events,
      [
        .checked(folder.url, fixture.baseFolder, nil),
        .reserved(folder.url, fixture.baseFolder, before.count),
        .confirmed(fixture.baseFolder, folder),
      ])
    let requests = await transport.requests
    XCTAssertEqual(requests.count, before.count + 1 + after.count)
    XCTAssertEqual(requests[before.count].httpMethod, "MKCOL")
    XCTAssertEqual(requests[before.count].url, folder.url)
    XCTAssertEqual(requests[before.count].value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(requests[before.count].value(forHTTPHeaderField: "If-Match"))
    XCTAssertEqual(requests.last?.url, folder.url)
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "1")
    XCTAssertFalse(requests.contains { $0.httpMethod == "PUT" || $0.url == fixture.month })
  }

  func testScheduledNestedCreationRechecksParentAndStopsBeforeFile() async throws {
    let year = AutomaticBackupFolder(url: fixture.year, id: "year")
    let month = AutomaticBackupFolder(url: fixture.month, id: "month")
    let yearSelf = fixture.collection(year.url, id: year.id)
    let monthSelf = fixture.collection(month.url, id: month.id)
    let routeToYear = Array(fixture.pathProof.dropLast())
    let before = routeToYear + [fixture.xml([yearSelf])]
    let after = routeToYear + [fixture.xml([yearSelf, monthSelf]), fixture.xml([monthSelf])]
    let transport = BackupDestinationTransport(before + [fixture.created] + after)
    let result = try await fixture.scheduledParent(
      transport, allowCreation: true, expected: [year])
    XCTAssertEqual(result, .created(month))
    let events = await transport.folderEvents
    XCTAssertEqual(
      events,
      [
        .checked(year.url, fixture.baseFolder, year.id), .checked(month.url, year, nil),
        .reserved(month.url, year, before.count), .checked(year.url, fixture.baseFolder, year.id),
        .confirmed(year, month),
      ])
    let requests = await transport.requests
    XCTAssertEqual(requests.filter { $0.httpMethod == "MKCOL" }.map(\.url), [month.url])
    XCTAssertFalse(requests.contains { $0.httpMethod == "PUT" || $0.url == fixture.file })
  }

  func testRootLevelCreationPinsDAVIdentityWhenTheProfileUsesAGraphAlias() async throws {
    let id = "storage$space"
    let liveID = "\(id)!space"
    let root = fixture.server.appendingPathComponent("dav/spaces/" + id)
    let selected = CloudSpace(
      id: id, name: "Personal", davRoot: root, rootItemID: id, isPersonal: true)
    let folder = AutomaticBackupFolder(url: root.appendingPathComponent("2026"), id: "year")
    let destination = folder.url.appendingPathComponent("picture.jpg")
    let graph =
      #"{"value":[{"id":"\#(id)","name":"Personal","driveType":"personal","root":{"id":"\#(id)","webDavUrl":"\#(root)"}}]}"#
    let graphResponse = HTTPResponse(status: 200, body: Data(graph.utf8))
    let liveSelf = fixture.xml([fixture.collection(root, id: liveID)])
    let before = [graphResponse, liveSelf, liveSelf, liveSelf]
    let folderSelf = fixture.collection(folder.url, id: folder.id)
    for freshID in [liveID, id] {
      let freshSelf = fixture.xml([fixture.collection(root, id: freshID)])
      let after = [
        graphResponse, freshSelf, freshSelf,
        fixture.xml([fixture.collection(root, id: freshID), folderSelf]),
        fixture.xml([folderSelf]),
      ]
      let transport = BackupDestinationTransport(before + [fixture.created] + after)
      do {
        let result = try await fixture.scheduledParent(
          transport, allowCreation: true, destination: destination,
          base: root.appendingPathComponent("", isDirectory: true), baseID: id,
          space: selected)
        XCTAssertEqual(freshID, liveID)
        XCTAssertEqual(result, .created(folder))
      } catch {
        XCTAssertNotEqual(freshID, liveID)
        XCTAssertEqual(error as? VerifiedFolderCreationError, .outcomeUncertain)
      }
      let events = await transport.folderEvents
      let parent = AutomaticBackupFolder(url: root, id: liveID)
      XCTAssertEqual(events.first, .checked(folder.url, parent, nil))
      XCTAssertEqual(events.dropFirst().first, .reserved(folder.url, parent, before.count))
      XCTAssertEqual(
        events.count, freshID == liveID ? 3 : 2)
    }
  }

  func testScheduledFolderCreationRefusesIncompleteListingsAliasesAndReservationFailure()
    async throws
  {
    let empty = fixture.baseInventory()
    let previous = fixture.baseProof
    for listing in [
      HTTPResponse(status: 207, body: empty.body, link: "<next>; rel=next"),
      fixture.baseInventory([
        fixture.collection(fixture.year, id: "year"),
        fixture.collection(fixture.base.appendingPathComponent("Other"), id: "year"),
      ]),
      fixture.baseInventory([fixture.file(at: fixture.year)]),
    ] {
      let transport = BackupDestinationTransport(previous + [listing])
      do {
        _ = try await fixture.scheduledParent(transport, allowCreation: true)
        XCTFail("An incomplete or ambiguous listing was allowed")
      } catch { XCTAssertTrue(error is CloudError) }
      let requests = await transport.requests
      XCTAssertFalse(requests.contains { $0.httpMethod == "MKCOL" })
    }

    let transport = BackupDestinationTransport(previous + [empty])
    do {
      _ = try await fixture.scheduledParent(transport, allowCreation: true, rejectReservation: true)
      XCTFail("A failed reservation still allowed collection creation")
    } catch {
      XCTAssertEqual(error as? CloudError, .preconditionRequired)
    }
    let requests = await transport.requests
    XCTAssertFalse(requests.contains { $0.httpMethod == "MKCOL" })
  }

  func testScheduledFolderCreationDoesNotConfirmOrRetryAmbiguousOutcomes() async throws {
    let sibling = fixture.base.appendingPathComponent("Other")
    let before =
      fixture.baseProof + [
        fixture.baseInventory([fixture.collection(sibling, id: "old-neighbor")])
      ]
    let after =
      fixture.baseProof + [
        fixture.baseInventory([fixture.collection(fixture.year, id: "new-year")])
      ]
    let emptyYear = fixture.xml([fixture.collection(fixture.year, id: "new-year")])
    let wrongParent =
      fixture.baseProof + [
        fixture.xml([
          fixture.collection(fixture.base, id: "replacement"),
          fixture.collection(fixture.year, id: "new-year"),
        ])
      ]
    let reusedID = fixture.baseInventory([fixture.collection(fixture.year, id: "old-neighbor")])
    let changedChild = fixture.xml([fixture.collection(fixture.year, id: "different-child")])
    let populatedChild = fixture.xml([
      fixture.collection(fixture.year, id: "new-year"),
      fixture.file(at: fixture.year.appendingPathComponent("unexpected.txt")),
    ])
    let partialChild = HTTPResponse(status: 207, body: emptyYear.body, link: "<next>; rel=next")
    let scenarios: [[HTTPResponse]] = [
      [],
      [HTTPResponse(status: 412, body: Data())],
      [HTTPResponse(status: 201, body: Data(), url: sibling)],
      [fixture.created] + wrongParent,
      [fixture.created] + fixture.baseProof + [reusedID],
      [fixture.created] + after + [changedChild],
      [fixture.created] + after + [populatedChild],
      [fixture.created] + after + [partialChild],
    ]
    for responses in scenarios {
      let transport = BackupDestinationTransport(before + responses)
      do {
        _ = try await fixture.scheduledParent(transport, allowCreation: true)
        XCTFail("An ambiguous collection was reported as verified")
      } catch {
        XCTAssertEqual(error as? VerifiedFolderCreationError, .outcomeUncertain)
      }
      let requests = await transport.requests
      let events = await transport.folderEvents
      XCTAssertEqual(requests.filter { $0.httpMethod == "MKCOL" }.count, 1)
      XCTAssertFalse(requests.contains { $0.httpMethod == "PUT" })
      XCTAssertEqual(
        events,
        [
          .checked(fixture.year, fixture.baseFolder, nil),
          .reserved(fixture.year, fixture.baseFolder, before.count),
        ])
    }

    let revoked = BackupDestinationTransport(
      before + [fixture.created] + after + [emptyYear], revokeAfter: before.count + 1)
    do {
      _ = try await fixture.scheduledParent(revoked, allowCreation: true)
      XCTFail("Lost authority after MKCOL was reported as confirmed")
    } catch {
      XCTAssertEqual(error as? VerifiedFolderCreationError, .outcomeUncertain)
    }
    let revokedRequests = await revoked.requests
    let revokedEvents = await revoked.folderEvents
    XCTAssertEqual(revokedRequests.count, before.count + 1)
    XCTAssertEqual(revokedRequests.last?.httpMethod, "MKCOL")
    XCTAssertEqual(
      revokedEvents,
      [
        .checked(fixture.year, fixture.baseFolder, nil),
        .reserved(fixture.year, fixture.baseFolder, before.count),
      ])
  }

  func testUnverifiedOrAmbiguousDestinationCannotProveAbsence() async throws {
    let empty = fixture.monthInventory()
    for response in [
      HTTPResponse(status: 403, body: Data()),
      HTTPResponse(status: 404, body: Data()),
      HTTPResponse(status: 207, body: empty.body, link: "<next>; rel=next"),
      HTTPResponse(status: 207, body: empty.body, contentRange: "items 0-0/2"),
      fixture.xml([fixture.collection(fixture.month, id: "replacement")]),
      fixture.xml([]),
      fixture.monthInventory([fixture.file(named: "PICTURE.JPG")]),
      fixture.monthInventory([
        fixture.file(), fixture.file(named: "PICTURE.JPG", id: "second"),
      ]),
      fixture.monthInventory([fixture.file(marker: "vault-marker")]),
      fixture.monthInventory([fixture.file(status: "403 Forbidden")]),
      fixture.monthInventory([fixture.file(includeMarker: false)]),
    ] {
      let transport = BackupDestinationTransport(fixture.pathProof + [response])
      do {
        _ = try await fixture.check(transport)
        XCTFail("An uncertain listing must reject the backup preflight")
      } catch {
        XCTAssertFalse(error is CancellationError)
      }
      let count = await transport.requests.count
      XCTAssertEqual(count, 6)
    }
    let blocked = BackupDestinationTransport(
      fixture.baseProof + [fixture.baseInventory([fixture.file(at: fixture.year)])])
    do {
      _ = try await fixture.check(blocked)
      XCTFail("A file cannot be traversed as a date folder")
    } catch { XCTAssertEqual(error as? CloudError, .preconditionRequired) }
    let escaped = BackupDestinationTransport([])
    do {
      _ = try await fixture.check(
        escaped, destination: fixture.root.appendingPathComponent("photo"))
      XCTFail("A sibling outside the selected backup folder cannot be checked")
    } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
    let escapedRequests = await escaped.requests
    XCTAssertTrue(escapedRequests.isEmpty)
  }

  func testIdenticalRequiresFullConditionalStreamAndFreshFolderAndFileIdentity() async throws {
    let bytes = Data(repeating: 41, count: 128 * 1024 + 1)
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try bytes.write(to: stage, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: stage) }
    for (serverBytes, expected) in [
      (bytes, true), (Data(repeating: 42, count: bytes.count), false),
    ] {
      let transport = BackupDestinationTransport(
        fixture.occupiedProof + [fixture.content(serverBytes)] + fixture.occupiedProof
          + [fixture.xml([fixture.file()])])
      let matches = try await fixture.compare(transport, stage: stage)
      XCTAssertEqual(matches, expected)
      let requests = await transport.requests
      let fileRead = try XCTUnwrap(
        requests.first { $0.httpMethod == "GET" && $0.url == fixture.file })
      XCTAssertEqual(fileRead.value(forHTTPHeaderField: "If-Match"), fixture.etag)
      XCTAssertEqual(fileRead.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
      XCTAssertEqual(requests.last?.url, fixture.file)
      XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "0")
    }
  }

  func testSameLengthSourceChangeDuringConditionalDownloadStopsIdenticalSkip() async throws {
    let bytes = Data(repeating: 41, count: Int(fixture.length))
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try bytes.write(to: stage, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: stage) }
    let transport = BackupDestinationTransport(
      fixture.occupiedProof + [fixture.content(bytes)], replaceSource: stage)
    do {
      _ = try await fixture.compare(transport, stage: stage)
      XCTFail("A matching first read must not hide a new local version")
    } catch {
      XCTAssertEqual(error as? FileUploadError, .sourceChanged)
    }
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 7)
  }

  func testSameBytesDoNotPassAfterParentReplacementOrVersionChange() async throws {
    let bytes = Data(repeating: 41, count: 128 * 1024 + 1)
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try bytes.write(to: stage, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: stage) }
    let replacement =
      fixture.baseProof + [
        fixture.baseInventory([fixture.collection(fixture.year, id: "year")]),
        fixture.xml([
          fixture.collection(fixture.year, id: "year"),
          fixture.collection(fixture.month, id: "replacement"),
        ]),
        fixture.xml([fixture.collection(fixture.month, id: "replacement"), fixture.file()]),
      ]
    for after in [
      replacement,
      fixture.pathProof + [fixture.monthInventory([fixture.file(etag: #""v2""#)])],
      fixture.occupiedProof + [fixture.xml([fixture.file(id: "replacement")])],
    ] {
      let transport = BackupDestinationTransport(
        fixture.occupiedProof + [fixture.content(bytes)] + after)
      do {
        _ = try await fixture.compare(transport, stage: stage)
        XCTFail("Matching bytes on a replaced destination must not count as identical")
      } catch {
        XCTAssertFalse(error is CancellationError)
      }
    }
    let revoked = BackupDestinationTransport(
      fixture.occupiedProof + [fixture.content(bytes)], revokeAfter: 7)
    do {
      _ = try await fixture.compare(revoked, stage: stage)
      XCTFail("Revocation during the file read must stop comparison")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await revoked.requests
    XCTAssertEqual(requests.count, 7)
  }

  func testUniqueBackupKeepsCandidatePrivateUntilConditionalPUTAndVerifiesContents() async throws {
    let bytes = Data(repeating: 41, count: Int(fixture.length))
    let staged = try fixture.staged(bytes)
    defer { try? FileManager.default.removeItem(at: staged.url) }
    let path = fixture.uniqueDestination
    let occupied = fixture.uniqueInventory(true)
    for matching in [true, false] {
      let returned = matching ? bytes : Data(repeating: 42, count: bytes.count)
      let transport = BackupDestinationTransport(
        fixture.uniqueInventory(false) + fixture.uniqueInventory(false) + occupied + occupied
          + [fixture.content(returned)] + occupied + [fixture.xml([fixture.file(at: path)])],
        acknowledgement: .init(url: path, status: 201, receivedBytes: 0, etag: fixture.etag))
      do {
        let revision = try await fixture.submitUnique(transport, staged: staged)
        XCTAssertTrue(matching)
        XCTAssertEqual(revision.resourceID, "photo")
        XCTAssertEqual(revision.etag, fixture.etag)
      } catch let failure as CloudError {
        XCTAssertFalse(matching)
        XCTAssertEqual(failure, .preconditionRequired)
      }
      let requests = await transport.requests
      let reservations = await transport.reservations
      XCTAssertEqual(reservations, [8])
      XCTAssertEqual(requests.filter { $0.httpMethod == "PUT" }.count, 1)
      XCTAssertFalse(requests.prefix(8).contains { $0.url == path })
      XCTAssertFalse(requests.contains { $0.httpMethod == "HEAD" || $0.httpMethod == "MKCOL" })
      XCTAssertEqual(requests[8].url, path)
      XCTAssertEqual(requests[8].value(forHTTPHeaderField: "If-None-Match"), "*")
      XCTAssertNil(requests[8].value(forHTTPHeaderField: "If-Match"))
      let readback = try XCTUnwrap(requests.first { $0.httpMethod == "GET" && $0.url == path })
      XCTAssertEqual(readback.value(forHTTPHeaderField: "If-Match"), fixture.etag)
      XCTAssertFalse(requests.contains { $0.allowsCellularAccess })
    }
  }

  func testUniqueBackupRefusesConflictBeforeReservationAndNeverRetriesAfterUncertainPUT()
    async throws
  {
    let bytes = Data(repeating: 41, count: Int(fixture.length))
    let staged = try fixture.staged(bytes)
    defer { try? FileManager.default.removeItem(at: staged.url) }
    let path = fixture.uniqueDestination
    let conflict = BackupDestinationTransport(fixture.uniqueInventory(true))
    do {
      _ = try await fixture.submitUnique(conflict, staged: staged)
      XCTFail("An occupied name must stop before reservation")
    } catch let error as FileUploadError {
      XCTAssertEqual(error, .destinationOccupied)
    }
    let conflicts = await conflict.reservations
    XCTAssertTrue(conflicts.isEmpty)

    for response in [
      nil, FileUploadResponse(url: path, status: 201, receivedBytes: 0),
      FileUploadResponse(url: path, status: 302, receivedBytes: 0),
    ] {
      let transport = BackupDestinationTransport(
        fixture.uniqueInventory(false) + fixture.uniqueInventory(false), acknowledgement: response)
      do {
        _ = try await fixture.submitUnique(transport, staged: staged)
        XCTFail("An uncertain PUT must require review")
      } catch {}
      let requests = await transport.requests
      let reservations = await transport.reservations
      XCTAssertEqual(reservations, [8])
      XCTAssertEqual(requests.count, 9)
      XCTAssertEqual(requests.last?.httpMethod, "PUT")
    }
  }

  func testUniqueBackupRequiresCanonicalRandomSuffixBeforeOptionalExtension() throws {
    let nonce = "3c0d02bf-c43d-4811-9e91-fa5875db7b2b"
    for name in ["file-\(nonce)", "file.old-\(nonce)", "file.old-\(nonce).my-ext"] {
      XCTAssertNoThrow(try OpenCloudClient.validateUniqueBackupName(name))
    }
    let invalid = ["file", "file-\(nonce.uppercased()).txt", "file-\(nonce).vault", "-\(nonce)"]
    for name in invalid {
      XCTAssertThrowsError(try OpenCloudClient.validateUniqueBackupName(name))
    }
  }

  func testExportCanRequireNoNamedPlaintextStageEvenWithNativeTransport() {
    let privateCopy = OpenCloudClient.UploadBuffering.memoryOnly
    XCTAssertFalse(privateCopy.usesStage(native: true))
    XCTAssertFalse(privateCopy.usesStage(native: false))
    XCTAssertTrue(OpenCloudClient.UploadBuffering.standard.usesStage(native: true))
    XCTAssertFalse(OpenCloudClient.UploadBuffering.standard.usesStage(native: false))
  }

  func testReviewedSyncRecoveryReservesAndWritesOnlyAnUndisclosedPath() async throws {
    let name = "original.txt"
    let recovery = try FolderSyncReview.cloudRecoveryName(for: name)
    let original = fixture.base.appendingPathComponent(name)
    let target = fixture.base.appendingPathComponent(recovery)
    let bytes = Data(repeating: 41, count: Int(fixture.length))
    let stage = try FolderSyncStage(expectedSize: fixture.length)
    defer { try? stage.discard() }
    for offset in stride(from: 0, to: bytes.count, by: 65_536) {
      try stage.append(bytes.subdata(in: offset..<min(offset + 65_536, bytes.count)))
    }
    let local = try stage.seal().identified(by: Data("synthetic-file-id".utf8))
    let previous = try XCTUnwrap(FolderSyncDecision.Remote(resourceID: "removed", etag: "\"old\""))
    let baseline = FolderSyncDecision.Baseline(local: local, remote: previous)
    let vacant = fixture.baseProof + [fixture.baseInventory()]
    let firstChecks = fixture.baseProof + vacant + vacant
    let placed = fixture.file(at: target, id: "recovery")
    let occupied = fixture.baseProof + [fixture.baseInventory([placed])]
    let acknowledgement = FileUploadResponse(
      url: target, status: 201, receivedBytes: 0, etag: fixture.etag)

    func save(_ transport: BackupDestinationTransport) async throws -> FolderSyncDecision.Remote {
      let client = OpenCloudClient(
        account: CloudAccount(
          id: UUID().uuidString, server: fixture.server, displayName: "Synthetic"),
        transport: transport)
      XCTAssertFalse(client.supportsAtomicSyncCreation)
      return try await client.folderSyncRecoveryCopy(
        original: name, destination: recovery, stage: stage, baseline: baseline,
        space: fixture.space, folder: fixture.base, folderID: "backup",
        credential: fixture.credential, path: .init(), recheckSource: {},
        reserve: { await transport.reserve() },
        requireCurrent: { try await transport.requireCurrent() })
    }

    for row in [
      fixture.file(at: original),
      fixture.file(at: fixture.base.appendingPathComponent("renamed.txt"), id: previous.resourceID),
    ] {
      let restoredDuringReview = BackupDestinationTransport(
        firstChecks + fixture.baseProof + [fixture.baseInventory([row])])
      do {
        _ = try await save(restoredDuringReview)
        XCTFail("A returned or renamed original should require a fresh review.")
      } catch { XCTAssertEqual(error as? CloudError, .preconditionRequired) }
      let restoredRequests = await restoredDuringReview.requests
      let restoredReservations = await restoredDuringReview.reservations
      XCTAssertTrue(restoredReservations.isEmpty)
      XCTAssertFalse(restoredRequests.contains { $0.httpMethod == "PUT" })
    }

    let beforePUT = firstChecks + vacant
    for matches in [true, false] {
      let returned = matches ? bytes : Data(repeating: 7, count: bytes.count)
      let transport = BackupDestinationTransport(
        beforePUT + occupied + occupied + [fixture.content(returned)] + occupied
          + [fixture.xml([placed])] + occupied, acknowledgement: acknowledgement)
      do {
        let saved = try await save(transport)
        XCTAssertTrue(matches)
        XCTAssertEqual(saved.resourceID, "recovery")
      } catch {
        XCTAssertFalse(matches)
        XCTAssertEqual(error as? CloudError, .preconditionRequired)
      }
      let requests = await transport.requests
      let reservations = await transport.reservations
      XCTAssertEqual(reservations, [beforePUT.count])
      let writes = requests.filter { $0.httpMethod == "PUT" }
      XCTAssertEqual(writes.map(\.url), [target])
      XCTAssertEqual(writes.first?.value(forHTTPHeaderField: "If-None-Match"), "*")
      XCTAssertTrue(
        requests.prefix(beforePUT.count).allSatisfy { $0.url != target && $0.url != original })
      XCTAssertEqual(
        requests.first { $0.httpMethod == "GET" && $0.url == target }?
          .value(forHTTPHeaderField: "If-Match"), fixture.etag)
    }
    let lostReply = BackupDestinationTransport(beforePUT)
    do {
      _ = try await save(lostReply)
      XCTFail("A lost reply must leave recovery pending.")
    } catch { XCTAssertEqual(error as? CloudError, .network) }
    let requests = await lostReply.requests
    let reservations = await lostReply.reservations
    XCTAssertEqual(requests.filter { $0.httpMethod == "PUT" }.map(\.url), [target])
    XCTAssertEqual(reservations, [beforePUT.count])
  }

  func testUniqueBackupRevocationDuringPUTStopsWithoutReadbackOrReplay() async throws {
    let staged = try fixture.staged(Data(repeating: 41, count: Int(fixture.length)))
    defer { try? FileManager.default.removeItem(at: staged.url) }
    let transport = BackupDestinationTransport(
      fixture.uniqueInventory(false) + fixture.uniqueInventory(false), revokeAfter: 9,
      acknowledgement: .init(url: fixture.uniqueDestination, status: 201, receivedBytes: 0),
      stallUpload: true)
    do {
      _ = try await fixture.submitUnique(transport, staged: staged)
      XCTFail("Loss of admission during a write must stop automatic processing")
    } catch is CancellationError {}
    let requests = await transport.requests
    let reservations = await transport.reservations
    let cancelledUploads = await transport.cancelledUploads
    XCTAssertEqual(requests.count, 9)
    XCTAssertEqual(requests.last?.httpMethod, "PUT")
    XCTAssertEqual(reservations, [8])
    XCTAssertEqual(cancelledUploads, 1)
  }
}

private enum BackupFolderEvent: Equatable, Sendable {
  case checked(URL, AutomaticBackupFolder, String?)
  case reserved(URL, AutomaticBackupFolder, Int)
  case confirmed(AutomaticBackupFolder, AutomaticBackupFolder)
}

private actor BackupDestinationTransport: HTTPTransport, FileDownloadTransport, FileUploadTransport
{
  private var replies: [HTTPResponse]
  private let revokeAfter: Int?
  private let replaceSource: URL?
  private let acknowledgement: FileUploadResponse?
  private let stallUpload: Bool
  private(set) var requests: [URLRequest] = []
  private(set) var reservations: [Int] = []
  private(set) var cancelledUploads = 0

  init(
    _ replies: [HTTPResponse], revokeAfter: Int? = nil, replaceSource: URL? = nil,
    acknowledgement: FileUploadResponse? = nil, stallUpload: Bool = false
  ) {
    self.replaceSource = replaceSource
    self.replies = replies
    self.revokeAfter = revokeAfter
    self.acknowledgement = acknowledgement
    self.stallUpload = stallUpload
  }

  func reserve() { reservations.append(requests.count) }

  private(set) var folderEvents: [BackupFolderEvent] = []

  func checkFolder(_ child: URL, parent: AutomaticBackupFolder, found: String?) {
    folderEvents.append(.checked(child, parent, found))
  }

  func reserveFolder(_ child: URL, parent: AutomaticBackupFolder) {
    folderEvents.append(.reserved(child, parent, requests.count))
  }

  func confirmFolder(_ child: AutomaticBackupFolder, parent: AutomaticBackupFolder) {
    folderEvents.append(.confirmed(parent, child))
  }

  func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int) async throws
    -> FileUploadResponse
  {
    requests.append(request)
    if stallUpload {
      do {
        try await Task.sleep(for: .seconds(3))
      } catch is CancellationError {
        cancelledUploads += 1
        throw CancellationError()
      }
    }
    guard let acknowledgement else { throw CloudError.network }
    return acknowledgement
  }

  func requireCurrent() throws {
    if requests.count == revokeAfter { throw CancellationError() }
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard !replies.isEmpty else { throw CloudError.network }
    let reply = replies.removeFirst()
    return HTTPResponse(
      status: reply.status, body: reply.body, contentRange: reply.contentRange,
      url: reply.url ?? request.url, etag: reply.etag, contentLength: reply.contentLength,
      link: reply.link)
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    let response = try send(request, maximumResponseBytes: Int.max)
    if let replaceSource {
      try Data(repeating: 42, count: response.body.count).write(to: replaceSource)
    }
    let headers = [
      "ETag": try XCTUnwrap(response.etag), "Content-Length": "\(response.body.count)",
    ]
    try await validate(
      .init(url: try XCTUnwrap(response.url), status: response.status, headers: headers))
    for start in stride(from: 0, to: response.body.count, by: 64 * 1024) {
      let end = min(start + 64 * 1024, response.body.count)
      try await consume(response.body.subdata(in: start..<end))
    }
  }
}

private struct BackupDestinationFixture {
  let server = URL(string: "https://cloud.example.test")!
  let root = URL(string: "https://cloud.example.test/dav/spaces/space")!
  let credential = AccessCredential.bearer("synthetic-token")
  let etag = #""v1""#
  let length: Int64 = 128 * 1024 + 1
  var base: URL { root.appendingPathComponent("Backup") }
  var baseFolder: AutomaticBackupFolder { .init(url: base, id: "backup") }
  var year: URL { base.appendingPathComponent("2026") }
  var month: URL { year.appendingPathComponent("12") }
  var file: URL { month.appendingPathComponent("picture.jpg") }
  var space: CloudSpace {
    CloudSpace(id: "space", name: "Personal", davRoot: root, rootItemID: "root", isPersonal: true)
  }

  var baseProof: [HTTPResponse] {
    let graph =
      #"{"value":[{"id":"space","name":"Personal","driveType":"personal","root":{"id":"root","webDavUrl":"\#(root)"}}]}"#
    return [
      HTTPResponse(status: 200, body: Data(graph.utf8)),
      xml([collection(root, id: "root")]), xml([collection(base, id: "backup")]),
    ]
  }

  var pathProof: [HTTPResponse] {
    baseProof + [
      baseInventory([collection(year, id: "year")]),
      xml([collection(year, id: "year"), collection(month, id: "month")]),
    ]
  }

  var occupiedProof: [HTTPResponse] { pathProof + [monthInventory([file()])] }
  var created: HTTPResponse { HTTPResponse(status: 201, body: Data()) }
  var uniqueDestination: URL {
    base.appendingPathComponent("photo-3c0d02bf-c43d-4811-9e91-fa5875db7b2b.jpg")
  }

  func uniqueInventory(_ occupied: Bool) -> [HTTPResponse] {
    baseProof + [baseInventory(occupied ? [file(at: uniqueDestination)] : [])]
  }

  func staged(_ bytes: Data) throws -> StagedUploadFile {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try bytes.write(to: url, options: .withoutOverwriting)
    return StagedUploadFile(
      id: UUID(), accountID: UUID().uuidString, length: Int64(bytes.count), url: url)
  }

  func submitUnique(_ transport: BackupDestinationTransport, staged: StagedUploadFile) async throws
    -> FolderSyncDecision.Remote
  {
    let client = OpenCloudClient(
      account: CloudAccount(id: staged.accountID, server: server, displayName: "Synthetic"),
      transport: transport, networkPolicy: .unmeteredOnly)
    let digest = try await OpenCloudClient.backupStageDigest(staged.url, length: staged.length) {}
    return try await client.uniqueBackupUpload(
      name: uniqueDestination.lastPathComponent, staged: staged,
      fingerprint: XCTUnwrap(FolderSyncDecision.Local(sha256: digest, size: staged.length)),
      space: space, parent: base, parentID: "backup", credential: credential, verifySource: {},
      beforePut: { await transport.reserve() },
      requireCurrent: { try await transport.requireCurrent() })
  }

  func check(_ transport: BackupDestinationTransport, destination: URL? = nil) async throws
    -> BackupDestinationCheck
  {
    try await client(transport).backupDestinationCheck(
      destination: destination ?? file, under: base, expectedBaseID: "backup", in: space,
      credential: credential, requireCurrent: { try await transport.requireCurrent() })
  }

  func automaticParent(_ transport: BackupDestinationTransport) async throws
    -> (id: String, original: BackupDestinationCheck)?
  {
    try await client(transport).automaticBackupParent(
      destination: file, under: base, expectedBaseID: "backup", in: space,
      credential: credential, requireCurrent: { try await transport.requireCurrent() })
  }

  func scheduledParent(
    _ transport: BackupDestinationTransport, allowCreation: Bool,
    expected: [AutomaticBackupFolder] = [], rejectReservation: Bool = false,
    destination: URL? = nil, base: URL? = nil, baseID: String = "backup", space: CloudSpace? = nil
  ) async throws -> AutomaticBackupParentResult {
    let creation = AutomaticBackupFolderCreation(
      reserve: { child, parent in
        guard !rejectReservation else { throw CloudError.preconditionRequired }
        await transport.reserveFolder(child, parent: parent)
      },
      confirm: { parent, child in await transport.confirmFolder(child, parent: parent) })
    return try await client(transport).automaticBackupParent(
      destination: destination ?? file, under: base ?? self.base, expectedBaseID: baseID,
      in: space ?? self.space, credential: credential,
      verifyAncestor: { child, parent, found in
        await transport.checkFolder(child, parent: parent, found: found)
        if let claimed = expected.first(where: { $0.url == child }),
          found?.utf8.elementsEqual(claimed.id.utf8) != true
        {
          throw CloudError.preconditionRequired
        }
      },
      creation: allowCreation ? creation : nil,
      requireCurrent: { try await transport.requireCurrent() })
  }

  func compare(_ transport: BackupDestinationTransport, stage: URL) async throws -> Bool {
    let item = CloudItem(
      id: "photo", name: "picture.jpg", url: file, isFolder: false, size: length, modifiedAt: nil,
      etag: etag)
    return try await client(transport).backupContentsMatch(
      item: item, under: base, expectedBaseID: "backup",
      in: space, credential: credential,
      requireCurrent: { try await transport.requireCurrent() },
      sourceDigest: { length in
        try await OpenCloudClient.backupStageDigest(
          stage, length: length, requireCurrent: { try await transport.requireCurrent() })
      })
  }

  private func client(_ transport: BackupDestinationTransport) -> OpenCloudClient {
    OpenCloudClient(
      account: CloudAccount(id: "account", server: server, displayName: "Synthetic"),
      transport: transport)
  }

  func xml(_ rows: [String]) -> HTTPResponse {
    let body = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      \(rows.joined())
      </d:multistatus>
      """
    return HTTPResponse(status: 207, body: Data(body.utf8))
  }

  func baseInventory(_ rows: [String] = []) -> HTTPResponse {
    xml([collection(base, id: "backup")] + rows)
  }

  func monthInventory(_ rows: [String] = []) -> HTTPResponse {
    xml([collection(month, id: "month")] + rows)
  }

  func content(_ bytes: Data) -> HTTPResponse {
    HTTPResponse(status: 200, body: bytes, etag: etag)
  }

  func collection(_ url: URL, id: String) -> String {
    row(url.path + "/", id: id, type: "<d:collection/>", metadata: "<v:integrity-id/>")
  }

  func file(
    at url: URL? = nil, named name: String = "picture.jpg", id: String = "photo",
    etag: String = #""v1""#, marker: String = "", includeMarker: Bool = true, status: String? = nil
  ) -> String {
    let metadata = """
      <d:getcontentlength>\(length)</d:getcontentlength><d:getetag>\(etag)</d:getetag>
      \(includeMarker ? "<v:integrity-id>\(marker)</v:integrity-id>" : "")
      """
    return row(
      (url ?? month.appendingPathComponent(name)).path, id: id, type: "", metadata: metadata,
      status: status)
  }

  private func row(
    _ path: String, id: String, type: String, metadata: String, status: String? = nil
  ) -> String {
    """
    <d:response><d:href>\(path)</d:href>
    \(status.map { "<d:status>HTTP/1.1 \($0)</d:status>" } ?? "")
    <d:propstat><d:prop><d:resourcetype>\(type)</d:resourcetype><oc:fileid>\(id)</oc:fileid>
    <d:getcontenttype/>\(metadata)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
    </d:response>
    """
  }
}
