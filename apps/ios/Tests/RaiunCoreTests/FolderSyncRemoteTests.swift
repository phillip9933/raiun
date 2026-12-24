import Foundation
import XCTest

@testable import RaiunCore

final class FolderSyncRemoteTests: XCTestCase {
  private let fixture = FolderSyncFixture()

  private let handoffName = "Raiun-0dc2756b-ec5a-4208-9c62-a86a1df92ca1.raiundraft"

  private var handoffStart: [HTTPResponse] {
    let path = fixture.root.appendingPathComponent(handoffName).path
    return Array(fixture.verification.prefix(2)) + [
      fixture.xml([fixture.file(handoffName, href: path)])
    ]
  }

  private func checkHandoff(_ transport: FolderSyncTransport) async throws {
    let account = CloudAccount(id: "account", server: fixture.server, displayName: "Example")
    try await OpenCloudClient(account: account, transport: transport).verifyDraftHandoffCopy(
      named: handoffName, expected: fixture.bytes, in: fixture.space,
      credential: fixture.credential,
      requireCurrent: { try await transport.requireCurrent() })
  }

  func testHandoffReadsExactPersonalVersionWithBoundedConditionalGET() async throws {
    let transport = FolderSyncTransport(handoffStart + [fixture.content()])
    try await checkHandoff(transport)
    let requests = await transport.requests
    XCTAssertEqual(requests.map { $0.httpMethod }, ["GET", "PROPFIND", "PROPFIND", "GET"])
    XCTAssertEqual(requests.last?.url, fixture.root.appendingPathComponent(handoffName))
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "If-Match"), fixture.etag)
    let limits = await transport.limits
    XCTAssertEqual(limits.last, fixture.bytes.count)
  }

  func testHandoffRejectsDifferentBytesVersionsAndPartialOrRedirectedCopies() async throws {
    for reply in [
      fixture.content(bytes: fixture.editedBytes), fixture.content(etag: fixture.editedETag),
      fixture.content(contentRange: "bytes 0-3/4"), fixture.content(url: fixture.fileURL),
      fixture.content(bytes: Data()), fixture.content(encoding: "gzip"),
    ] {
      let transport = FolderSyncTransport(handoffStart + [reply])
      do {
        try await checkHandoff(transport)
        XCTFail("Unverified handoff accepted")
      } catch {}
      let count = await transport.requests.count
      XCTAssertEqual(count, 4)
    }
  }

  func testHandoffStopsBeforeReadingAfterRevocationOrChangedPersonalDrive() async throws {
    for transport in [
      FolderSyncTransport(handoffStart, stopAfterCount: 3),
      FolderSyncTransport([fixture.graph(type: "project")]),
      FolderSyncTransport(Array(handoffStart.prefix(2)) + [fixture.xml([fixture.file("other")])]),
    ] {
      do {
        try await checkHandoff(transport)
        XCTFail("Stale source accepted")
      } catch {}
      let count = await transport.requests.count
      XCTAssertLessThanOrEqual(count, 3)
    }
  }

  func testCloudDuplicateTreeGroupsAcrossFoldersAndSkipsHiddenAndVaults() async throws {
    let shared = String(repeating: "ab", count: 32)
    let root = fixture.listing([
      fixture.childFolder("Archive"), fixture.childFolder(".private"),
      fixture.collection(
        fixture.folder.appendingPathComponent("Protected"), id: "vault", encrypted: true),
      checksumRow("notes.txt", digest: shared),
    ])
    let child = fixture.xml([
      fixture.collection(fixture.child, id: "folder-Archive"),
      checksumRow("copy.txt", parent: fixture.child, digest: shared),
      checksumRow(".hidden.txt", parent: fixture.child, digest: shared),
      checksumRow("ignored.bin", parent: fixture.child, digest: shared),
    ])
    let transport = FolderSyncTransport(fixture.verification + [root, child, root, child])
    let report = try await scanDuplicates(transport)
    XCTAssertEqual(report.groups.map { Set($0.map(\.name)) }, [Set(["notes.txt", "copy.txt"])])
    XCTAssertEqual(report.skipped, 0)
    let requests = await transport.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"] + Array(repeating: "PROPFIND", count: 6))
    XCTAssertEqual(
      requests.suffix(4).map { $0.url?.lastPathComponent },
      ["Pair", "Archive", "Pair", "Archive"])
  }

  func testCloudDuplicateTreeWithholdsResultsAfterChangedVersionAliasOrRevocation() async throws {
    let shared = String(repeating: "ab", count: 32)
    let root = fixture.listing([
      fixture.childFolder("Archive"), checksumRow("notes.txt", digest: shared),
    ])
    let child = fixture.xml([
      fixture.collection(fixture.child, id: "folder-Archive"),
      checksumRow("copy.txt", parent: fixture.child, digest: shared),
    ])
    let changed = fixture.xml([
      fixture.collection(fixture.child, id: "folder-Archive"),
      checksumRow("copy.txt", parent: fixture.child, digest: shared, etag: fixture.editedETag),
    ])
    let alias = fixture.xml([
      fixture.collection(fixture.child, id: "folder-Archive"),
      checksumRow("copy.txt", parent: fixture.child, digest: shared, explicitID: "file-notes.txt"),
    ])
    let hiddenAlias = fixture.xml([
      fixture.collection(fixture.child, id: "folder-Archive"),
      checksumRow(
        ".hidden.txt", parent: fixture.child, digest: shared, explicitID: "file-notes.txt"),
    ])
    for responses in [[root, child, root, changed], [root, alias], [root, hiddenAlias]] {
      do {
        _ = try await scanDuplicates(FolderSyncTransport(fixture.verification + responses))
        XCTFail("An unverified tree returned candidate matches")
      } catch { XCTAssertTrue(error is CloudError) }
    }
    let revoked = FolderSyncTransport(fixture.verification + [root, child], stopAfterCount: 4)
    do {
      _ = try await scanDuplicates(revoked)
      XCTFail("Revoked cloud duplicate scan returned results")
    } catch { XCTAssertTrue(error is CancellationError) }
  }

  private func checksumRow(
    _ name: String, parent: URL? = nil, digest: String, etag: String = #""v1""#,
    explicitID: String? = nil
  ) -> String {
    fixture.file(
      name, explicitID: explicitID, href: parent?.appendingPathComponent(name).path, etag: etag
    )
    .replacingOccurrences(
      of: "</d:prop>",
      with:
        "<oc:checksums><oc:checksum>SHA256:\(digest)</oc:checksum></oc:checksums></d:prop>")
  }

  private func scanDuplicates(_ transport: FolderSyncTransport) async throws -> CloudDuplicateReport
  {
    let account = CloudAccount(id: "account", server: fixture.server, displayName: "Example")
    return try await OpenCloudClient(account: account, transport: transport)
      .compareCloudFilesInTree(
        folder: fixture.folder, folderID: "folder", in: fixture.space,
        credential: fixture.credential,
        showHidden: false, includesFile: { $0.name.hasSuffix(".txt") },
        requireCurrent: { try await transport.requireCurrent() })
  }

  func testGalleryReadChecksOneLiveParentAndHonorsRevocation() async throws {
    let listing = fixture.listing([
      fixture.file("first.jpg", contentType: "image/jpeg"),
      fixture.file("next.mp4", contentType: "video/mp4"),
    ])
    let transport = FolderSyncTransport(fixture.verification + [listing])
    let items = try await fixture.gallery(transport)
    XCTAssertEqual(items.map(\.name), ["first.jpg", "next.mp4"])
    let methods = await transport.requests.map(\.httpMethod)
    XCTAssertEqual(methods, ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])

    let interrupted = FolderSyncTransport(fixture.verification + [listing], stopAfterCount: 3)
    do {
      _ = try await fixture.gallery(interrupted)
      XCTFail("A revoked gallery continued reading")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let count = await interrupted.requests.count
    XCTAssertEqual(count, 3)
    for bad in [
      fixture.xml([fixture.collection(fixture.folder, id: "replacement")]),
      HTTPResponse(status: 207, body: listing.body, contentRange: "items 0-0/2"),
      HTTPResponse(status: 207, body: listing.body, url: fixture.root),
    ] {
      do {
        _ = try await fixture.gallery(FolderSyncTransport(fixture.verification + [bad]))
        XCTFail("An unverified listing reached the gallery")
      } catch { XCTAssertFalse(error is CancellationError) }
    }
  }

  func testGalleryOpenRechecksParentAndVersionBeforeHandingOff() async throws {
    let row = fixture.file("still.jpg", contentType: "image/jpeg")
    let root = fixture.xml([
      fixture.collection(fixture.root, id: "root"),
      fixture.collection(fixture.folder, id: "folder"),
    ])
    let listing = fixture.listing([row])
    let first = FolderSyncTransport(fixture.verification + [listing])
    let photos = try await fixture.gallery(first)
    let item = try XCTUnwrap(photos.first)
    let account = CloudAccount(id: "account", server: fixture.server, displayName: "Example")
    func open(_ parent: String, _ response: HTTPResponse) async throws -> SearchLocation {
      let transport = FolderSyncTransport([fixture.graph(), root, response] + fixture.verification)
      return try await SearchHydrator(account: account, transport: transport).resolveGalleryItem(
        item, in: fixture.space, folderID: parent, credential: fixture.credential,
        requireCurrent: { try await transport.requireCurrent() })
    }
    let opened = try await open("folder", listing)
    XCTAssertEqual(opened.item.id, item.id)
    for (parent, response) in [
      ("replacement", listing),
      (
        "folder",
        fixture.listing([
          fixture.file("still.jpg", etag: fixture.editedETag, contentType: "image/jpeg")
        ])
      ),
    ] {
      do {
        _ = try await open(parent, response)
        XCTFail("A stale gallery item was opened")
      } catch {
        XCTAssertEqual(error as? SearchHydrationError, .staleResource)
      }
    }
  }

  func testInventoryRetainsHiddenOccupiedAndUnverifiableRows() async throws {
    let response = fixture.listing([
      fixture.file("note.txt"), fixture.file(".hidden"), fixture.childFolder("Archive"),
      fixture.file("weak.txt", etag: #"W/"v1""#), fixture.file("size-unknown", size: nil),
      fixture.file("large", size: 5 * 1_024 * 1_024 * 1_024),
      fixture.file("empty", size: 0), fixture.file("negative", size: -1),
      fixture.file("Vault.vault"),
      fixture.file("Opaque", contentType: "application/vnd.opencloud.vault; charset=utf-8"),
    ])
    let transport = FolderSyncTransport(fixture.verification + [response])
    let entries = try await fixture.inventory(transport).entries
    XCTAssertEqual(
      entries.map(\.name),
      [
        "note.txt", ".hidden", "Archive", "weak.txt", "size-unknown", "large", "empty",
        "negative", "Vault.vault", "Opaque",
      ])
    let observation = entries.map { entry in
      switch entry.value {
      case .file(let version): "\(version.resourceID) \(version.etag) \(version.size ?? -1)"
      case .nonFile: "occupied"
      case .unverified: "unverified"
      case .missing: "missing"
      }
    }
    XCTAssertEqual(
      observation,
      [
        #"file-note.txt "v1" 4"#, "unverified", "occupied", "unverified", "unverified",
        #"file-large "v1" 5368709120"#, #"file-empty "v1" 0"#, "unverified", "unverified",
        "unverified",
      ])
    let requests = await transport.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "1")
  }

  func testMatchingFilesShareOneParentListingAndKeepSeparateConditionalReads() async throws {
    let listing = fixture.listing([fixture.file("note.txt"), fixture.file("other.txt")])
    let start = fixture.verification + [listing]
    let end = fixture.verification + [fixture.xml([fixture.file("other.txt")])]
    let transport = FolderSyncTransport(
      start + [fixture.content()] + fixture.readEnd + [fixture.content()] + end)
    let matches = try await fixture.matches(transport)
    XCTAssertEqual(matches, ["note.txt"])
    let requests = await transport.requests
    XCTAssertEqual(requests.filter { $0.value(forHTTPHeaderField: "Depth") == "1" }.count, 1)
    XCTAssertEqual(
      requests.filter { $0.value(forHTTPHeaderField: "If-Match") == fixture.etag }.count, 2)
    XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" || $0.httpMethod == "PROPFIND" })
    let changed = FolderSyncTransport(
      fixture.verification + [
        fixture.listing([
          fixture.file("note.txt"), fixture.file("other.txt", etag: fixture.editedETag),
        ])
      ])
    do {
      _ = try await fixture.matches(changed)
      XCTFail("Read from a changed comparison")
    } catch { XCTAssertEqual(error as? CloudError, .preconditionRequired) }
    let count = await changed.requests.count
    XCTAssertEqual(count, start.count)
    let revoked = FolderSyncTransport(
      start + [fixture.content()] + fixture.readEnd,
      stopAfterCount: start.count + 1 + fixture.readEnd.count)
    do {
      _ = try await fixture.matches(revoked)
      XCTFail("Partial result after cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
  }

  func testSourceChangedDuringServerPreflightPreventsBothKindsOfPUT() async throws {
    struct Changed: Error {}
    for edit in [false, true] {
      let preflight =
        edit ? fixture.editStart : fixture.verification + [fixture.listing([]), fixture.absent]
      let transport = FolderSyncTransport(preflight)
      do {
        if edit {
          _ = try await fixture.uploadEdit(transport, recheckSource: { throw Changed() })
        } else {
          _ = try await fixture.upload(transport, recheckSource: { throw Changed() })
        }
        XCTFail("Uploaded a changed local file")
      } catch { XCTAssertTrue(error is Changed) }
      let requests = await transport.requests
      XCTAssertEqual(requests.count, preflight.count)
      XCTAssertFalse(requests.contains { $0.httpMethod == "PUT" })
    }
  }

  func testNestedDownloadProvesEveryParentBeforeAndAfterReading() async throws {
    let path = try fixture.nestedPath
    let transport = FolderSyncTransport(
      fixture.nestedReadStart + [fixture.content()] + fixture.nestedReadStart
        + [fixture.xml([fixture.nestedFile])])
    let bytes = try await fixture.download(transport, path: path)
    XCTAssertEqual(bytes, fixture.bytes)
    let requests = await transport.requests
    XCTAssertEqual(
      requests.filter { $0.value(forHTTPHeaderField: "Depth") == "1" }.compactMap { $0.url?.path },
      [
        fixture.folder.path, fixture.child.path, fixture.grandchild.path,
        fixture.folder.path, fixture.child.path, fixture.grandchild.path,
      ])
    let read = try XCTUnwrap(
      requests.first { $0.url == fixture.nestedFileURL && $0.httpMethod == "GET" })
    XCTAssertEqual(read.value(forHTTPHeaderField: "If-Match"), fixture.etag)
    XCTAssertEqual(requests.last?.url, fixture.nestedFileURL)
  }

  func testNestedChildDiscoveryRejectsUnsafeAndAmbiguousFolders() async throws {
    let valid = FolderSyncTransport(
      fixture.verification + [fixture.listing([fixture.childFolder("Archive")])])
    let id = try await fixture.childID(valid, name: "Archive")
    XCTAssertEqual(id, "folder-Archive")

    let listings = [
      fixture.listing([fixture.childFolder("Archive"), fixture.childFolder("ARCHIVE")]),
      fixture.listing([fixture.childFolder("Archive"), fixture.file(".Archive.icloud")]),
      fixture.listing([
        fixture.childFolder("Archive"),
        fixture.collection(fixture.folder.appendingPathComponent("Alias"), id: "folder-Archive"),
      ]),
      fixture.listing([fixture.collection(fixture.child, id: "folder-Archive", encrypted: true)]),
      fixture.listing([fixture.file("Archive")]),
      fixture.listing([fixture.childFolder("ARCHIVE")]),
      fixture.listing([fixture.collection(fixture.child, id: "root")]),
    ]
    for listing in listings {
      let transport = FolderSyncTransport(fixture.verification + [listing])
      do {
        _ = try await fixture.childID(transport, name: "Archive")
        XCTFail("An unverified child became a path")
      } catch {
        XCTAssertTrue(error is CloudError)
      }
    }

    let unused = FolderSyncTransport([])
    for name in ["../Archive", ".hidden", "safe／slash", "Archive.vault"] {
      do {
        _ = try await fixture.childID(unused, name: name)
        XCTFail("Unsafe child reached DAV")
      } catch {
        XCTAssertTrue(
          error as? CloudError == .invalidName || error as? CloudError == .vaultUnsupported)
      }
    }
    let count = await unused.requests.count
    XCTAssertEqual(count, 0)
  }

  func testNestedReplacementDuringReadOrAfterHEADIsRejected() async throws {
    let path = try fixture.nestedPath
    let replaced =
      fixture.verification + [
        fixture.listing([fixture.collection(fixture.child, id: "replacement")])
      ]
    let download = FolderSyncTransport(fixture.nestedReadStart + [fixture.content()] + replaced)
    do {
      _ = try await fixture.download(download, path: path)
      XCTFail("Bytes escaped after an ancestor was replaced")
    } catch {
      XCTAssertEqual(error as? CloudError, .preconditionRequired)
    }
    let downloadRequests = await download.requests
    XCTAssertEqual(downloadRequests.last?.url, fixture.folder)

    let empty =
      Array(fixture.nestedReadStart.dropLast()) + [
        fixture.xml([fixture.collection(fixture.grandchild, id: "folder-Final")])
      ]
    let upload = FolderSyncTransport(empty + [fixture.absent] + replaced)
    do {
      _ = try await fixture.upload(upload, path: path)
      XCTFail("A replaced ancestor authorized PUT")
    } catch {
      XCTAssertEqual(error as? CloudError, .preconditionRequired)
    }
    let uploadRequests = await upload.requests
    XCTAssertFalse(uploadRequests.contains { $0.httpMethod == "PUT" })
  }

  func testNestedCreateAndEditVerifyReadbackWithConditionalWrites() async throws {
    let path = try fixture.nestedPath
    let empty =
      Array(fixture.nestedReadStart.dropLast()) + [
        fixture.xml([fixture.collection(fixture.grandchild, id: "folder-Final")])
      ]
    let readback =
      fixture.nestedReadStart + [fixture.content()] + fixture.nestedReadStart
      + [fixture.xml([fixture.nestedFile])]
    let create = FolderSyncTransport(
      empty + [fixture.absent] + empty + [HTTPResponse(status: 201, body: Data())] + readback)
    let created = try await fixture.upload(create, path: path)
    XCTAssertEqual(created, fixture.version)
    let createRequests = await create.requests
    let createWrites = createRequests.filter { $0.httpMethod == "PUT" }
    XCTAssertEqual(createWrites.map(\.url), [fixture.nestedFileURL])
    XCTAssertEqual(createWrites.first?.value(forHTTPHeaderField: "If-None-Match"), "*")

    let editedFile = fixture.file(
      "note.txt", href: fixture.nestedFileURL.path, etag: fixture.editedETag)
    let editedStart =
      Array(fixture.nestedReadStart.dropLast()) + [
        fixture.xml([fixture.collection(fixture.grandchild, id: "folder-Final"), editedFile])
      ]
    let editedReadback =
      editedStart + [fixture.content(bytes: fixture.editedBytes, etag: fixture.editedETag)]
      + editedStart + [fixture.xml([editedFile])]
    let edit = FolderSyncTransport(
      readback + [HTTPResponse(status: 204, body: Data())] + editedReadback)
    let edited = try await fixture.uploadEdit(edit, path: path)
    XCTAssertEqual(edited.etag, fixture.editedETag)
    let editRequests = await edit.requests
    let editWrites = editRequests.filter { $0.httpMethod == "PUT" }
    XCTAssertEqual(editWrites.map(\.url), [fixture.nestedFileURL])
    XCTAssertEqual(editWrites.first?.value(forHTTPHeaderField: "If-Match"), fixture.etag)
  }

  func testIncompleteAndMisdirectedListingsCannotAuthorizeAbsence() async throws {
    let listing = fixture.listing([])
    let invalid = [
      HTTPResponse(status: 207, body: listing.body, contentRange: "items 0-0/2"),
      HTTPResponse(status: 207, body: listing.body, link: #"<?page=2>; rel="next""#),
      HTTPResponse(status: 207, body: listing.body, url: fixture.root),
      fixture.xml([fixture.file("note.txt")]),
      fixture.listing([fixture.file("note.txt", href: "/dav/spaces/space/Another/note.txt")]),
      fixture.listing([fixture.file("note.txt", href: "https://different.example.test/note.txt")]),
      fixture.listing([fixture.file("note.txt", listedName: "different.txt")]),
      fixture.listing([fixture.file("note.txt", status: "HTTP/1.1 206 Partial Content")]),
    ]
    for response in invalid {
      let transport = FolderSyncTransport(fixture.verification + [response])
      do {
        _ = try await fixture.upload(transport)
        XCTFail("Unproved absence authorized a write")
      } catch {
        XCTAssertTrue(error is CloudError)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods, ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])
    }
  }

  func testFolderMustBeExactOrdinaryPersonalOrProjectBinding() async throws {
    let routes = [
      [fixture.graph(type: "virtual")],
      [
        fixture.graph(), fixture.xml([fixture.collection(fixture.root, id: "root")]),
        fixture.xml([fixture.collection(fixture.folder, id: "replacement-folder")]),
      ],
      [
        fixture.graph(), fixture.xml([fixture.collection(fixture.root, id: "root")]),
        fixture.xml([fixture.collection(fixture.folder, id: "folder", encrypted: true)]),
      ],
    ]
    for route in routes {
      let transport = FolderSyncTransport(route)
      do {
        _ = try await fixture.inventory(transport)
        XCTFail("Invalid Space or folder was admitted")
      } catch {
        XCTAssertTrue(error is CloudError || error is OrdinaryPlacementError)
      }
      let depths = await transport.requests.compactMap { $0.value(forHTTPHeaderField: "Depth") }
      XCTAssertFalse(depths.contains("1"))
    }
  }

  func testByteDownloadAndEditRefuseOversizedListedDataBeforeTransfer() async throws {
    let listing = fixture.listing([
      fixture.file("note.txt", size: FolderSyncReview.maximumFileBytes + 1)
    ])
    for edit in [false, true] {
      let transport = FolderSyncTransport(fixture.verification + [listing])
      do {
        if edit {
          _ = try await fixture.uploadEdit(transport)
        } else {
          _ = try await fixture.download(transport)
        }
        XCTFail("The byte API admitted a large file")
      } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods, ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])
    }
  }

  func testDownloadRefusesChangedReviewedSizeBeforeContentRead() async throws {
    let changed = fixture.listing([fixture.file("note.txt", size: 5)])
    let reviewed = try XCTUnwrap(
      FolderSyncDecision.Remote(resourceID: fixture.version.resourceID, etag: fixture.etag, size: 4)
    )
    for staging in [false, true] {
      let transport = FolderSyncTransport(fixture.verification + [changed])
      do {
        if staging {
          _ = try await fixture.downloadStage(transport, expected: reviewed)
        } else {
          _ = try await fixture.download(transport, expected: reviewed)
        }
        XCTFail("Changed size reached a content read")
      } catch { XCTAssertEqual(error as? CloudError, .preconditionRequired) }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods, ["GET", "PROPFIND", "PROPFIND", "PROPFIND"])
    }
  }

  func testByteDownloadAcceptsAVerifiedEmptyFile() async throws {
    let empty = fixture.file("note.txt", size: 0)
    let reviewed = try XCTUnwrap(
      FolderSyncDecision.Remote(resourceID: fixture.version.resourceID, etag: fixture.etag, size: 0)
    )
    let body = fixture.content(bytes: Data(), headerLength: "0")
    let transport = FolderSyncTransport(
      fixture.verification + [fixture.listing([empty]), body] + fixture.verification
        + [fixture.xml([empty])])
    let bytes = try await fixture.download(transport, expected: reviewed)
    XCTAssertTrue(bytes.isEmpty)
  }

  func testConditionalDownloadRequiresExactVersionAndPostReadItemBinding() async throws {
    let transport = FolderSyncTransport(fixture.readStart + [fixture.content()] + fixture.readEnd)
    let result = try await fixture.download(transport)
    XCTAssertEqual(result, fixture.bytes)
    let requests = await transport.requests
    XCTAssertEqual(requests[4].url, fixture.fileURL)
    XCTAssertEqual(requests[4].value(forHTTPHeaderField: "If-Match"), fixture.etag)
    XCTAssertEqual(requests[4].value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertEqual(requests.last?.url, fixture.fileURL)
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "0")
    let limits = await transport.limits
    XCTAssertEqual(limits[4], fixture.bytes.count)
  }

  func testChangedOrAliasReviewNeverReadsBody() async throws {
    let listings = [
      fixture.listing([fixture.file("note.txt", explicitID: "replacement")]),
      fixture.listing([fixture.file("note.txt", etag: #""new""#)]),
      fixture.listing([fixture.file("note.txt"), fixture.file("NOTE.txt")]),
      fixture.listing([fixture.file("NOTE.txt")]),
    ]
    for listing in listings {
      let transport = FolderSyncTransport(fixture.verification + [listing])
      do {
        _ = try await fixture.download(transport)
        XCTFail("A stale or ambiguous row reached GET")
      } catch {
        XCTAssertEqual(error as? CloudError, .preconditionRequired)
      }
      let count = await transport.requests.count
      XCTAssertEqual(count, 4)
    }
  }

  func testUnverifiedGETOrReplacedPostReadItemDoesNotReleaseBytes() async throws {
    let badResponses = [
      fixture.content(etag: nil), fixture.content(etag: #""changed""#),
      fixture.content(contentRange: "bytes 0-3/4"), fixture.content(encoding: "gzip"),
      fixture.content(headerLength: "5"), fixture.content(bytes: Data([1])),
      fixture.content(bytes: Data([1, 2, 3, 4, 5])),
      fixture.content(url: fixture.folder.appendingPathComponent("other.txt")),
    ]
    for response in badResponses {
      let transport = FolderSyncTransport(fixture.readStart + [response])
      do {
        _ = try await fixture.download(transport)
        XCTFail("Unverified response escaped")
      } catch {
        XCTAssertTrue(error is CloudError || error is FileDownloadError)
      }
      let count = await transport.requests.count
      XCTAssertEqual(count, 5)
    }
    let replaced = fixture.xml([fixture.file("note.txt", explicitID: "replacement")])
    let transport = FolderSyncTransport(
      fixture.readStart + [fixture.content()] + fixture.verification + [replaced])
    do {
      _ = try await fixture.download(transport)
      XCTFail("An identically versioned replacement escaped")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidResponse)
    }
  }

  func testStagedCreateAndReplacementRejectSameSizeCorruptionBeforePUT() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }

    for edit in [false, true] {
      for beforeSeal in [true, false] {
        let preflight =
          edit ? fixture.editStart : fixture.verification + [fixture.listing([]), fixture.absent]
        let transport = FolderSyncTransport(preflight)
        let stage = try FolderSyncStage(expectedSize: 4, directory: directory)
        defer { try? stage.discard() }
        try stage.append(fixture.editedBytes)
        let files = try FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let url = try XCTUnwrap(files.first)
        let corrupt: @Sendable () throws -> Void = {
          let handle = try FileHandle(forWritingTo: url)
          defer { try? handle.close() }
          try handle.write(contentsOf: Data([5, 6, 7, 8]))
        }
        // Before seal the snapshot will exactly match the damaged file. Only
        // hashing the staged bytes again will catch this case.
        if beforeSeal { try corrupt() }
        let reviewed = try stage.seal()
        // seal() finalizes the stream passed to append, even if the disk bytes changed.
        XCTAssertEqual(
          reviewed.sha256, "ee10da4aefe61a37df1dee937ca3221afa3b2351f9ea34edbbb769573c6785f7")
        XCTAssertEqual(try stage.fingerprint(), reviewed)
        do {
          _ = try await fixture.uploadStage(stage, transport, edit: edit) {
            if !beforeSeal { try corrupt() }
          }
          XCTFail("Returned a version for a changed stage")
        } catch {
          if beforeSeal || error as? FileUploadError != .sourceChanged {
            XCTAssertEqual(error as? FileDownloadError, .versionMismatch)
          }
        }
        let requests = await transport.requests
        let writes = await transport.sources
        XCTAssertEqual(requests.count, preflight.count)
        XCTAssertFalse(requests.contains { $0.httpMethod == "PUT" })
        XCTAssertTrue(writes.isEmpty)
      }
    }
  }

  func testStagedReplacementUsesReviewedETagAndChecksReadback() async throws {
    let stage = try FolderSyncStage(expectedSize: Int64(fixture.editedBytes.count))
    defer { try? stage.discard() }
    try stage.append(fixture.editedBytes)
    try stage.seal()
    let acknowledgement = HTTPResponse(status: 204, body: Data(), etag: fixture.editedETag)
    let start = fixture.editStart + [acknowledgement]
    let transport = FolderSyncTransport(start + fixture.editEnd)
    let version = try await fixture.uploadStage(stage, transport, edit: true)
    XCTAssertEqual(version.resourceID, fixture.version.resourceID)
    XCTAssertEqual(version.etag, fixture.editedETag)
    let puts = await transport.requests.filter { $0.httpMethod == "PUT" }
    XCTAssertEqual(puts.count, 1)
    let put = try XCTUnwrap(puts.first)
    XCTAssertNil(put.httpBody)
    XCTAssertEqual(put.value(forHTTPHeaderField: "If-Match"), fixture.etag)
    XCTAssertNil(put.value(forHTTPHeaderField: "If-None-Match"))
    let source = try stage.uploadURL()
    let writes = await transport.sources
    XCTAssertEqual(writes, [source])

    let wrong = fixture.content(bytes: fixture.bytes, etag: fixture.editedETag)
    let failed = FolderSyncTransport(
      start + fixture.editEndPrefix + [wrong] + fixture.editEndSuffix)
    do {
      _ = try await fixture.uploadStage(stage, failed, edit: true)
      XCTFail("Accepted a replacement with the wrong bytes")
    } catch { XCTAssertEqual(error as? CloudError, .preconditionRequired) }
    let attempts = await failed.sources
    XCTAssertEqual(attempts, [source])
  }

  func testStagedCreationBindsReadbackAndStopsOnAmbiguousAcknowledgement() async throws {
    let start = fixture.verification + [fixture.listing([]), fixture.absent]
    let created = HTTPResponse(status: 201, body: Data(), etag: fixture.etag)
    let prefix = start + [created] + fixture.readStart
    let stage = try FolderSyncStage(expectedSize: Int64(fixture.bytes.count))
    defer { try? stage.discard() }
    try stage.append(fixture.bytes)
    try stage.seal()
    let source = try stage.uploadURL()
    let transport = FolderSyncTransport(prefix + [fixture.content()] + fixture.readEnd)
    let result = try await fixture.uploadStage(stage, transport)
    XCTAssertEqual(result, fixture.version)
    let requests = await transport.requests
    XCTAssertEqual(requests[5].value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(requests[5].httpBody)
    let stagedURLs = await transport.sources
    XCTAssertEqual(stagedURLs, [source])
    let read = FolderSyncTransport(fixture.readStart + [fixture.content()] + fixture.readEnd)
    let download = try await fixture.downloadStage(read, expected: result)
    defer { try? download.discard() }
    XCTAssertEqual(try download.fingerprint(), try stage.fingerprint())
    for replies in [
      start, start + [HTTPResponse(status: 204, body: Data())],
      prefix + [fixture.content(bytes: fixture.editedBytes)] + fixture.readEnd,
    ] {
      let failed = FolderSyncTransport(replies)
      do {
        _ = try await fixture.uploadStage(stage, failed)
        XCTFail("An uncertain creation advanced history")
      } catch {
        let writes = await failed.sources
        XCTAssertEqual(writes, [source])
      }
    }
  }

  func testUploadReturnsVersionOnlyForTheExactBytesReadBack() async throws {
    let created = HTTPResponse(status: 201, body: Data(), etag: fixture.etag)
    let prefix =
      fixture.verification + [fixture.listing([]), fixture.absent, created]
      + fixture.readStart
    let transport = FolderSyncTransport(prefix + [fixture.content()] + fixture.readEnd)
    let result = try await fixture.upload(transport)
    XCTAssertEqual(result, fixture.version)
    let requests = await transport.requests
    XCTAssertEqual(requests[4].httpMethod, "HEAD")
    XCTAssertEqual(requests[4].url, fixture.fileURL)
    let put = requests[5]
    XCTAssertEqual(put.httpMethod, "PUT")
    XCTAssertEqual(put.url, fixture.fileURL)
    XCTAssertEqual(put.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(put.value(forHTTPHeaderField: "If-Match"))
    XCTAssertEqual(put.httpBody, fixture.bytes)

    let wrong = fixture.content(bytes: Data([4, 3, 2, 1]))
    let corrupted = FolderSyncTransport(prefix + [wrong] + fixture.readEnd)
    do {
      _ = try await fixture.upload(corrupted)
      XCTFail("Matching size but different bytes became a fingerprint")
    } catch {
      XCTAssertEqual(error as? CloudError, .preconditionRequired)
    }
  }

  func testUploadDoesNotSubmitInKnownConflictOrRetryAnUncertainWrite() async throws {
    let existing = fixture.listing([fixture.file("NOTE.txt")])
    let occupied = FolderSyncTransport(fixture.verification + [existing])
    do {
      _ = try await fixture.upload(occupied)
      XCTFail("Case alias was overwritten")
    } catch {
      XCTAssertEqual(error as? FileUploadError, .destinationOccupied)
    }
    let occupiedMethods = await occupied.requests.map(\.httpMethod)
    XCTAssertFalse(occupiedMethods.contains("HEAD"))
    XCTAssertFalse(occupiedMethods.contains("PUT"))

    let empty = fixture.verification + [fixture.listing([])]
    let denied = FolderSyncTransport(empty + [HTTPResponse(status: 403, body: Data())])
    do {
      _ = try await fixture.upload(denied)
      XCTFail("A denied HEAD authorized a write")
    } catch {
      XCTAssertEqual(error as? CloudError, .http(403))
    }
    let deniedMethods = await denied.requests.map(\.httpMethod)
    XCTAssertEqual(deniedMethods.last, "HEAD")

    for status in [200, 204, 412] {
      let transport = FolderSyncTransport(
        empty + [fixture.absent, HTTPResponse(status: status, body: Data())])
      do {
        _ = try await fixture.upload(transport)
        XCTFail("A non-create response was accepted")
      } catch {
        XCTAssertEqual(error as? CloudError, .http(status))
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods.suffix(2), ["HEAD", "PUT"])
      XCTAssertEqual(methods.filter { $0 == "PUT" }.count, 1)
    }
  }

  func testFolderCreationChecksNestedParentAndReturnsOnlyVerifiedEmptyFolder() async throws {
    let path = try fixture.nestedPath
    let parent = fixture.collection(fixture.grandchild, id: "folder-Final")
    let destination = fixture.grandchild.appendingPathComponent("New Folder")
    let folder = fixture.collection(destination, id: "new-folder")
      .replacingOccurrences(of: "New Folder", with: "New%20Folder")
    let chain = Array(fixture.nestedReadStart.dropLast())
    let transport = FolderSyncTransport(
      chain + [fixture.xml([parent]), fixture.created]
        + chain + [fixture.xml([parent, folder]), fixture.xml([folder])])
    let created = try await fixture.createFolder(transport, name: "New Folder", path: path)
    XCTAssertEqual(created, "new-folder")
    let requests = await transport.requests
    let mutations = requests.filter { $0.httpMethod == "MKCOL" }
    XCTAssertEqual(mutations.count, 1)
    let mutation = try XCTUnwrap(mutations.first)
    XCTAssertEqual(mutation.url, destination)
    XCTAssertEqual(mutation.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertNil(mutation.httpBody)
    XCTAssertEqual(requests.last?.url, destination)
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "1")
  }

  func testFolderCreationRefusesOccupiedOrIncompleteInventoryAndChangedSource() async throws {
    struct SourceChanged: Error {}
    let listings = [
      fixture.listing([fixture.childFolder("archive")]),
      fixture.listing([fixture.file("Archive")]),
      fixture.listing([fixture.file(".ARCHIVE.icloud")]),
      HTTPResponse(status: 207, body: fixture.listing([]).body, link: "<next>; rel=next"),
    ]
    for listing in listings {
      let transport = FolderSyncTransport(fixture.verification + [listing])
      do {
        _ = try await fixture.createFolder(transport)
        XCTFail("Occupied or incomplete listing admitted creation")
      } catch {
        XCTAssertTrue(error is FileUploadError || error as? CloudError == .invalidResponse)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertFalse(methods.contains("MKCOL"))
    }
    let transport = FolderSyncTransport(fixture.verification + [fixture.listing([])])
    do {
      _ = try await fixture.createFolder(transport, recheckSource: { throw SourceChanged() })
      XCTFail("Changed source admitted creation")
    } catch { XCTAssertTrue(error is SourceChanged) }
    let methods = await transport.requests.map(\.httpMethod)
    XCTAssertFalse(methods.contains("MKCOL"))
  }

  func testFolderCreationDoesNotRetryOrReturnAmbiguousResults() async throws {
    let child = fixture.childFolder("Archive")
    let hidden = fixture.file(".hidden", href: fixture.child.appendingPathComponent(".hidden").path)
    let before = fixture.verification + [fixture.listing([fixture.childFolder("Elsewhere")])]
    let postWrite = [fixture.created] + fixture.verification
    let replies: [([HTTPResponse], CloudError)] = [
      ([HTTPResponse(status: 204, body: Data())], .http(204)),
      ([HTTPResponse(status: 412, body: Data())], .http(412)),
      ([HTTPResponse(status: 201, body: Data(), url: fixture.root)], .invalidResponse),
      (
        [fixture.created] + Array(fixture.verification.dropLast())
          + [fixture.xml([fixture.collection(fixture.folder, id: "replacement")])],
        .invalidResponse
      ),
      (postWrite + [fixture.listing([fixture.childFolder("archive")])], .preconditionRequired),
      (
        postWrite + [fixture.listing([child, fixture.file(".archive.icloud")])],
        .preconditionRequired
      ),
      (
        postWrite + [fixture.listing([fixture.collection(fixture.child, id: "folder-Elsewhere")])],
        .preconditionRequired
      ),
      (
        postWrite + [fixture.listing([child]), fixture.xml([child, hidden])], .preconditionRequired
      ),
      (
        postWrite + [
          fixture.listing([child]),
          fixture.xml([fixture.collection(fixture.child, id: "replaced")]),
        ], .invalidResponse
      ),
    ]
    for (route, expectedError) in replies {
      let transport = FolderSyncTransport(before + route)
      do {
        _ = try await fixture.createFolder(transport)
        XCTFail("Uncertain folder creation returned an ID")
      } catch { XCTAssertEqual(error as? CloudError, expectedError) }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods.filter { $0 == "MKCOL" }.count, 1)
      XCTAssertFalse(methods.contains("DELETE"))
    }
    let revoked = FolderSyncTransport(before + [fixture.created], stopAfter: "MKCOL")
    do {
      _ = try await fixture.createFolder(revoked)
      XCTFail("Revoked folder creation returned an ID")
    } catch { XCTAssertTrue(error is CancellationError) }
    let methods = await revoked.requests.map(\.httpMethod)
    XCTAssertEqual(methods.last, "MKCOL")
  }

  func testReviewedEditUsesOnlyIfMatchAndVerifiesTheNewVersionAndBytes() async throws {
    let acknowledgements = [
      HTTPResponse(status: 200, body: Data(), etag: fixture.editedETag),
      HTTPResponse(status: 204, body: Data()),
    ]
    for acknowledgement in acknowledgements {
      let transport = FolderSyncTransport(fixture.editStart + [acknowledgement] + fixture.editEnd)
      let result = try await fixture.uploadEdit(transport)
      XCTAssertEqual(result.resourceID, fixture.version.resourceID)
      XCTAssertEqual(result.etag, fixture.editedETag)
      let requests = await transport.requests
      let puts = requests.filter { $0.httpMethod == "PUT" }
      XCTAssertEqual(puts.count, 1)
      let put = try XCTUnwrap(puts.first)
      XCTAssertEqual(put.url, fixture.fileURL)
      XCTAssertEqual(put.value(forHTTPHeaderField: "If-Match"), fixture.etag)
      XCTAssertNil(put.value(forHTTPHeaderField: "If-None-Match"))
      XCTAssertFalse(requests.contains { $0.httpMethod == "HEAD" })
      XCTAssertEqual(put.httpBody, fixture.editedBytes)
      let reads = requests.filter { $0.httpMethod == "GET" && $0.url == fixture.fileURL }
      XCTAssertEqual(
        reads.map { $0.value(forHTTPHeaderField: "If-Match") },
        [
          fixture.etag, fixture.editedETag,
        ])
    }
  }

  func testReviewedEditRequiresTheOriginalIdentityVersionAndBytesBeforePUT() async throws {
    let routes = [
      fixture.verification + [
        fixture.listing([fixture.file("note.txt", explicitID: "replacement")])
      ],
      fixture.verification + [
        fixture.listing([fixture.file("note.txt", etag: fixture.editedETag)])
      ],
      fixture.readStart + [fixture.content(bytes: fixture.editedBytes)] + fixture.readEnd,
    ]
    for replies in routes {
      let transport = FolderSyncTransport(replies)
      do {
        _ = try await fixture.uploadEdit(transport)
        XCTFail("An unverified baseline reached replacement")
      } catch {
        XCTAssertEqual(error as? CloudError, .preconditionRequired)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertFalse(methods.contains("PUT"))
    }
  }

  func testReviewedEditDoesNotRetryOrAcceptUncertainReplacement() async throws {
    let acknowledgement = HTTPResponse(status: 204, body: Data())
    let substituted = fixture.file("note.txt", explicitID: "replacement", etag: fixture.editedETag)
    let substitutedRead = fixture.verification + [fixture.listing([substituted])]
    let corruptContent = fixture.content(etag: fixture.editedETag)
    let corruptRead = fixture.editEndPrefix + [corruptContent] + fixture.editEndSuffix
    let differentAcknowledgement = HTTPResponse(status: 204, body: Data(), etag: fixture.etag)
    let postWrite: [[HTTPResponse]] = [
      [HTTPResponse(status: 201, body: Data())],
      [HTTPResponse(status: 302, body: Data())],
      [HTTPResponse(status: 412, body: Data())],
      [HTTPResponse(status: 204, body: Data(), url: fixture.folder)],
      [acknowledgement] + fixture.readStart,  // The tag did not change.
      [acknowledgement] + substitutedRead,
      [acknowledgement] + corruptRead,
      [differentAcknowledgement] + fixture.editEndPrefix,
    ]
    for replies in postWrite {
      let transport = FolderSyncTransport(fixture.editStart + replies)
      do {
        _ = try await fixture.uploadEdit(transport)
        XCTFail("An unverified replacement became a new version")
      } catch {
        XCTAssertTrue(error is CloudError)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods.filter { $0 == "PUT" }.count, 1)
    }
  }

  func testReviewedEditRechecksAdmissionBeforeAndAfterPUT() async throws {
    let before = FolderSyncTransport(fixture.editStart, stopAfterCount: fixture.editStart.count)
    let after = FolderSyncTransport(
      fixture.editStart + [HTTPResponse(status: 204, body: Data())], stopAfter: "PUT")
    for (transport, expectedWrites) in [(before, 0), (after, 1)] {
      do {
        _ = try await fixture.uploadEdit(transport)
        XCTFail("A revoked edit was accepted")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods.filter { $0 == "PUT" }.count, expectedWrites)
    }
  }

  func testRevokedAdmissionAndUnsafeNamesDoNotReachPUT() async throws {
    let transport = FolderSyncTransport(
      fixture.verification + [fixture.listing([]), fixture.absent], stopAfter: "HEAD")
    do {
      _ = try await fixture.upload(transport)
      XCTFail("Admission was not rechecked after HEAD")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let methods = await transport.requests.map(\.httpMethod)
    XCTAssertFalse(methods.contains("PUT"))

    let unused = FolderSyncTransport([])
    for name in ["../note.txt", "safe／slash", ".hidden", "Locked.vault", "Raiun Server Copy-1"] {
      do {
        _ = try await fixture.upload(unused, name: name)
        XCTFail("Unsafe filename was accepted")
      } catch {
        XCTAssertTrue(
          error as? CloudError == .invalidName || error as? CloudError == .vaultUnsupported)
      }
    }
    do {
      let oversized = Data(count: FolderSyncReview.maximumFileBytes + 1)
      _ = try await fixture.upload(unused, bytes: oversized)
      XCTFail("Oversized payload was accepted")
    } catch {
      XCTAssertEqual(error as? CloudError, .responseTooLarge)
    }
    let count = await unused.requests.count
    XCTAssertEqual(count, 0)
  }
}

private actor FolderSyncTransport: HTTPTransport, FileDownloadTransport, FileUploadTransport {
  private(set) var sources: [URL] = []

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    let response = try send(request, maximumResponseBytes: 64 * 1024)
    var headers = [String: String]()
    headers["ETag"] = response.etag
    try await validate(
      .init(url: try XCTUnwrap(response.url), status: response.status, headers: headers))
    try await consume(response.body)
  }

  func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int) throws
    -> FileUploadResponse
  {
    sources.append(source)
    let response = try send(request, maximumResponseBytes: maximumResponseBytes)
    return .init(
      url: try XCTUnwrap(response.url), status: response.status,
      receivedBytes: response.body.count, etag: response.etag, contentRange: response.contentRange)
  }

  private var replies: [HTTPResponse]
  private let stopAfter: String?
  private let stopAfterCount: Int?
  private(set) var requests: [URLRequest] = []
  private(set) var limits: [Int] = []

  init(_ replies: [HTTPResponse], stopAfter: String? = nil, stopAfterCount: Int? = nil) {
    self.replies = replies
    self.stopAfter = stopAfter
    self.stopAfterCount = stopAfterCount
  }

  func requireCurrent() throws {
    if let stopAfter, requests.last?.httpMethod == stopAfter { throw CancellationError() }
    if requests.count == stopAfterCount { throw CancellationError() }
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    limits.append(maximumResponseBytes)
    guard !replies.isEmpty else { throw CloudError.network }
    let reply = replies.removeFirst()
    return HTTPResponse(
      status: reply.status, body: reply.body, contentRange: reply.contentRange,
      url: reply.url ?? request.url, etag: reply.etag, contentEncoding: reply.contentEncoding,
      contentLength: reply.contentLength, link: reply.link)
  }
}

private struct FolderSyncFixture {
  let server = URL(string: "https://cloud.example.test")!
  let root = URL(string: "https://cloud.example.test/dav/spaces/space")!
  var folder: URL { root.appendingPathComponent("Pair") }
  var fileURL: URL { folder.appendingPathComponent("note.txt") }
  let etag = #""v1""#
  let bytes = Data([1, 2, 3, 4])
  let editedETag = #""v2""#
  let editedBytes = Data([4, 3, 2, 1])
  let absent = HTTPResponse(status: 404, body: Data())
  let created = HTTPResponse(status: 201, body: Data())
  let credential = AccessCredential.bearer("synthetic-token")
  var version: FolderSyncDecision.Remote { .init(resourceID: "file-note.txt", etag: etag)! }
  var space: CloudSpace {
    CloudSpace(id: "space", name: "Personal", davRoot: root, rootItemID: "root", isPersonal: true)
  }
  var verification: [HTTPResponse] {
    [graph(), xml([collection(root, id: "root")]), xml([collection(folder, id: "folder")])]
  }
  var readStart: [HTTPResponse] { verification + [listing([file("note.txt")])] }
  var readEnd: [HTTPResponse] {
    verification + [xml([file("note.txt")])]
  }
  var editStart: [HTTPResponse] { readStart + [content()] + readEnd }
  var editEndPrefix: [HTTPResponse] {
    verification + [listing([file("note.txt", etag: editedETag)])]
  }
  var editEndSuffix: [HTTPResponse] {
    verification + [xml([file("note.txt", etag: editedETag)])]
  }
  var editEnd: [HTTPResponse] {
    editEndPrefix + [content(bytes: editedBytes, etag: editedETag)] + editEndSuffix
  }

  var child: URL { folder.appendingPathComponent("Archive") }
  var grandchild: URL { child.appendingPathComponent("Final") }
  var nestedFileURL: URL { grandchild.appendingPathComponent("note.txt") }
  var nestedFile: String { file("note.txt", href: nestedFileURL.path) }
  var nestedReadStart: [HTTPResponse] {
    verification + [
      listing([childFolder("Archive")]),
      xml([collection(child, id: "folder-Archive"), collection(grandchild, id: "folder-Final")]),
      xml([collection(grandchild, id: "folder-Final"), nestedFile]),
    ]
  }
  var nestedPath: FolderSyncPath {
    get throws {
      try FolderSyncPath().appending(
        name: "Archive", localID: Data(repeating: 1, count: 32), remoteID: "folder-Archive"
      )
      .appending(name: "Final", localID: Data(repeating: 2, count: 32), remoteID: "folder-Final")
    }
  }

  func graph(type: String = "personal") -> HTTPResponse {
    let raw =
      #"{"value":[{"id":"space","name":"Personal","driveType":"\#(type)","root":{"id":"root","webDavUrl":"\#(root)"}}]}"#
    return HTTPResponse(status: 200, body: Data(raw.utf8))
  }

  func xml(_ rows: [String]) -> HTTPResponse {
    let raw = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      \(rows.joined())
      </d:multistatus>
      """
    return HTTPResponse(status: 207, body: Data(raw.utf8))
  }

  func listing(_ children: [String]) -> HTTPResponse {
    xml([collection(folder, id: "folder")] + children)
  }

  func childFolder(_ name: String) -> String {
    collection(folder.appendingPathComponent(name), id: "folder-\(name)")
  }

  func collection(_ url: URL, id: String, encrypted: Bool = false) -> String {
    row(
      href: url.path + "/", id: id, resource: "<d:collection/>",
      metadata:
        "<d:getcontenttype/>\(encrypted ? "<v:integrity-id>proof</v:integrity-id>" : "<v:integrity-id/>")"
    )
  }

  func file(
    _ name: String, explicitID: String? = nil, href: String? = nil, listedName: String? = nil,
    etag: String = #""v1""#, size: Int? = 4, contentType: String = "text/plain",
    status: String? = nil
  ) -> String {
    let length = size.map { "<d:getcontentlength>\($0)</d:getcontentlength>" } ?? ""
    let display = listedName.map { "<oc:name>\($0)</oc:name>" } ?? ""
    let metadata = """
      <d:getcontenttype>\(contentType)</d:getcontenttype><v:integrity-id/>
      <d:getetag>\(etag)</d:getetag>\(length)\(display)
      """
    return row(
      href: href ?? folder.appendingPathComponent(name).path, id: explicitID ?? "file-\(name)",
      resource: "", metadata: metadata, status: status)
  }

  private func row(
    href: String, id: String, resource: String, metadata: String, status: String? = nil
  ) -> String {
    let responseStatus = status.map { "<d:status>\($0)</d:status>" } ?? ""
    return """
      <d:response><d:href>\(href)</d:href>\(responseStatus)<d:propstat><d:prop>
      <d:resourcetype>\(resource)</d:resourcetype><oc:fileid>\(id)</oc:fileid>\(metadata)
      </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
      """
  }

  func content(
    bytes: Data? = nil, etag: String? = #""v1""#, contentRange: String? = nil,
    encoding: String? = nil, headerLength: String? = nil, url: URL? = nil
  ) -> HTTPResponse {
    HTTPResponse(
      status: 200, body: bytes ?? self.bytes, contentRange: contentRange, url: url,
      etag: etag, contentEncoding: encoding, contentLength: headerLength)
  }

  func matches(_ transport: FolderSyncTransport) async throws -> [String] {
    let local = try XCTUnwrap(FolderSyncDecision.Local(sha256: String(repeating: "a", count: 64)))
    let other = try XCTUnwrap(FolderSyncDecision.Remote(resourceID: "file-other.txt", etag: etag))
    let matched = try await client(transport).folderSyncMatches(
      [
        .init(name: "note.txt", value: .init(local: local, remote: version)),
        .init(name: "other.txt", value: .init(local: local, remote: other)),
      ], space: space, folder: folder, folderID: "folder", credential: credential, path: .init(),
      requireCurrent: { try await transport.requireCurrent() },
      readLocal: { name, _ in
        name == "note.txt" ? Data([1, 2, 3, 4]) : Data([4, 3, 2, 1])
      })
    return matched.map(\.name)
  }

  func gallery(_ transport: FolderSyncTransport) async throws -> [CloudItem] {
    try await client(transport).galleryChildren(
      at: folder, expectedID: "folder", in: space, credential: credential,
      requireCurrent: { try await transport.requireCurrent() })
  }

  func inventory(_ transport: FolderSyncTransport) async throws
    -> FolderSyncReview.Inventory<FolderSyncDecision.Remote>
  {
    try await client(transport).folderSyncInventory(
      space: space, folder: folder, folderID: "folder", credential: credential,
      requireCurrent: { try await transport.requireCurrent() })
  }

  func childID(_ transport: FolderSyncTransport, name: String) async throws -> String {
    try await client(transport).folderSyncChildID(
      name: name, space: space, folder: folder, folderID: "folder", credential: credential,
      path: .init(), requireCurrent: { try await transport.requireCurrent() })
  }

  func download(
    _ transport: FolderSyncTransport, path: FolderSyncPath = .init(),
    expected: FolderSyncDecision.Remote? = nil
  ) async throws -> Data {
    try await client(transport).folderSyncDownload(
      name: "note.txt", expected: expected ?? version, space: space, folder: folder,
      folderID: "folder", credential: credential, path: path,
      requireCurrent: { try await transport.requireCurrent() })
  }

  func downloadStage(
    _ transport: FolderSyncTransport, expected: FolderSyncDecision.Remote
  ) async throws -> FolderSyncStage {
    try await client(transport).folderSyncDownloadStage(
      name: "note.txt", expected: expected, space: space, folder: folder, folderID: "folder",
      credential: credential, requireCurrent: { try await transport.requireCurrent() })
  }

  func upload(
    _ transport: FolderSyncTransport, name: String = "note.txt", bytes: Data? = nil,
    path: FolderSyncPath = .init(), recheckSource: @Sendable () throws -> Void = {}
  )
    async throws -> FolderSyncDecision.Remote
  {
    try await client(transport).folderSyncUpload(
      name: name, bytes: bytes ?? self.bytes, space: space, folder: folder, folderID: "folder",
      credential: credential, path: path, recheckSource: recheckSource,
      requireCurrent: { try await transport.requireCurrent() })
  }

  func createFolder(
    _ transport: FolderSyncTransport, name: String = "Archive", path: FolderSyncPath = .init(),
    recheckSource: @Sendable () throws -> Void = {}
  ) async throws -> String {
    try await client(transport).folderSyncCreateEmptyFolder(
      name: name, space: space, folder: folder, folderID: "folder", credential: credential,
      path: path, recheckSource: recheckSource,
      requireCurrent: { try await transport.requireCurrent() }
    )
  }

  func uploadEdit(
    _ transport: FolderSyncTransport, path: FolderSyncPath = .init(),
    recheckSource: @Sendable () throws -> Void = {}
  ) async throws
    -> FolderSyncDecision.Remote
  {
    let fingerprint = try XCTUnwrap(
      FolderSyncDecision.Local(
        sha256: "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a"))
    return try await client(transport).folderSyncUploadEdit(
      name: "note.txt", bytes: editedBytes, previous: .init(local: fingerprint, remote: version),
      space: space, folder: folder, folderID: "folder", credential: credential, path: path,
      recheckSource: recheckSource, requireCurrent: { try await transport.requireCurrent() })
  }

  func uploadStage(
    _ stage: FolderSyncStage, _ transport: FolderSyncTransport, edit: Bool = false,
    recheckSource: @Sendable () throws -> Void = {}
  ) async throws -> FolderSyncDecision.Remote {
    if edit {
      let fingerprint = try XCTUnwrap(
        FolderSyncDecision.Local(
          sha256: "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a"))
      return try await client(transport).folderSyncUploadEdit(
        name: "note.txt", stage: stage, previous: .init(local: fingerprint, remote: version),
        space: space, folder: folder, folderID: "folder", credential: credential,
        recheckSource: recheckSource, requireCurrent: { try await transport.requireCurrent() })
    }
    return try await client(transport).folderSyncUpload(
      name: "note.txt", stage: stage, space: space, folder: folder, folderID: "folder",
      credential: credential, recheckSource: recheckSource,
      requireCurrent: { try await transport.requireCurrent() })
  }

  private func client(_ transport: FolderSyncTransport) -> OpenCloudClient {
    OpenCloudClient(
      account: CloudAccount(id: "account", server: server, displayName: "Example"),
      transport: transport)
  }
}
