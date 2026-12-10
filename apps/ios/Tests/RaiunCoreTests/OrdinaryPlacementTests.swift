import Foundation
import XCTest

@testable import RaiunCore

private actor PlacementTransport: HTTPTransport {
  private var responses: [HTTPResponse]
  private var requests: [URLRequest] = []
  private let cancelAtRequest: Int?

  init(_ responses: [HTTPResponse], cancelAtRequest: Int? = nil) {
    self.responses = responses
    self.cancelAtRequest = cancelAtRequest
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    if requests.count == cancelAtRequest { withUnsafeCurrentTask { $0?.cancel() } }
    guard !responses.isEmpty else { throw CloudError.network }
    return responses.removeFirst()
  }

  func recorded() -> [URLRequest] { requests }
}

final class OrdinaryPlacementTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test")!
  private var account: CloudAccount {
    CloudAccount(id: "account", server: server, displayName: "Synthetic")
  }
  private var sourceSpace: CloudSpace {
    CloudSpace(
      id: "source", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/source"),
      rootItemID: "source-root")
  }
  private var destinationSpace: CloudSpace {
    CloudSpace(
      id: "shared", name: "Shared", davRoot: server.appendingPathComponent("dav/spaces/shared"),
      rootItemID: "shared-root")
  }
  private var credential: AccessCredential { .bearer("synthetic-token") }

  func testConditionalCopyAndMoveAcrossSpacesValidateSourceAndDestinationFolder() async throws {
    for copying in [false, true] {
      for folder in [false, true] {
        let source = item(folder: folder)
        let parent = destinationSpace.davRoot.appendingPathComponent("target", isDirectory: true)
        let destination = parent.appendingPathComponent("copy & name.txt")
        var responses = [xml([entry(source.url, id: source.id, folder: folder)])]
        if folder {
          let child = entry(source.url.appendingPathComponent("child"), id: "child", folder: false)
          responses.append(
            xml([entry(source.url, id: source.id, folder: true), markerStatus(child, code: 404)]))
        }
        responses += [
          xml([entry(parent, id: "target", folder: true)]), HTTPResponse(status: 201, body: Data()),
        ]
        let transport = PlacementTransport(responses)
        try await place(copying, source: source, destination: destination, transport: transport)
        let requests = await transport.recorded()
        XCTAssertEqual(requests.last?.httpMethod, copying ? "COPY" : "MOVE")
        XCTAssertEqual(
          requests.dropLast().map(\.httpMethod), Array(repeating: "PROPFIND", count: folder ? 3 : 2)
        )
        XCTAssertEqual(requests.first?.url, source.url)
        XCTAssertEqual(requests[requests.count - 2].url, parent)
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "If-Match"), "\"v1\"")
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Overwrite"), "F")
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "infinity")
        XCTAssertEqual(
          requests.last?.value(forHTTPHeaderField: "Destination"), destination.absoluteString)
        XCTAssertEqual(
          requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
        XCTAssertNil(requests.last?.httpBody)
      }
    }
  }

  func testReviewedCopyGuardsAtSubmissionAndRequiresVerifiedCreateReceipt() async throws {
    let source = item(folder: false)
    let parent = destinationSpace.davRoot.appendingPathComponent("reviewed", isDirectory: true)
    let destinationID = "reviewed-folder"
    func inventory(_ space: CloudSpace, kind: String) throws -> HTTPResponse {
      var row = EncryptedSpaceFixtures.drive(
        id: space.id, rootID: space.rootItemID, url: space.davRoot, encrypted: false)
      row["driveType"] = kind
      let response = try EncryptedSpaceFixtures.page([row])
      let endpoint = try EndpointPolicy(server: server).graphEndpoint()
      return HTTPResponse(status: 200, body: response.body, url: endpoint)
    }
    let base = [
      try inventory(sourceSpace, kind: "personal"),
      xml([entry(sourceSpace.davRoot, id: sourceSpace.rootItemID, folder: true)]),
      try inventory(destinationSpace, kind: "project"),
      xml([entry(destinationSpace.davRoot, id: destinationSpace.rootItemID, folder: true)]),
    ]
    let checked =
      base + [
        xml([entry(parent, id: destinationID, folder: true)]),
        xml([entry(source.url, id: source.id, folder: false)]),
      ]
    func copy(
      _ transport: PlacementTransport, beforeSubmit: @Sendable () async throws -> Void
    ) async throws {
      try await OpenCloudClient(account: account, transport: transport).copyReviewedOrdinaryFile(
        source, sourceSpace: sourceSpace, sourceFolder: sourceSpace.davRoot,
        sourceFolderID: sourceSpace.rootItemID, destinationSpace: destinationSpace,
        destinationFolder: parent, destinationFolderID: destinationID, credential: credential,
        requireCurrent: {}, beforeSubmit: beforeSubmit)
    }

    let retired = PlacementTransport(checked)
    do {
      try await copy(retired) { throw CancellationError() }
      XCTFail("A retired owner reached COPY")
    } catch is CancellationError {}
    let retiredRequests = await retired.recorded()
    XCTAssertEqual(
      retiredRequests.map(\.httpMethod),
      [
        "GET", "PROPFIND", "GET", "PROPFIND", "PROPFIND", "PROPFIND",
      ])

    let replaced = PlacementTransport(
      base + [xml([entry(parent, id: "replacement", folder: true)])])
    do {
      try await copy(replaced) { XCTFail("A replacement destination reached COPY") }
      XCTFail("A replacement destination was admitted")
    } catch is CloudError {}
    let replacedRequests = await replaced.recorded()
    XCTAssertFalse(replacedRequests.contains { $0.httpMethod == "COPY" })

    let created = PlacementTransport(
      checked + [HTTPResponse(status: 201, body: Data(), url: source.url)])
    try await copy(created) {}
    let createdRequests = await created.recorded()
    let mutation = try XCTUnwrap(createdRequests.last)
    XCTAssertEqual(mutation.httpMethod, "COPY")
    XCTAssertEqual(mutation.value(forHTTPHeaderField: "If-Match"), source.etag)
    XCTAssertEqual(mutation.value(forHTTPHeaderField: "Overwrite"), "F")
    XCTAssertEqual(
      mutation.value(forHTTPHeaderField: "Destination"),
      parent.appendingPathComponent(source.name).absoluteString)

    let refused = PlacementTransport(
      checked + [HTTPResponse(status: 412, body: Data(), url: source.url)])
    do {
      try await copy(refused) {}
      XCTFail("A failed create-only condition was acknowledged")
    } catch let error as ReviewedCopyError {
      XCTAssertEqual(error, .refusedCondition)
    }
    let refusedRequests = await refused.recorded()
    XCTAssertEqual(refusedRequests.filter { $0.httpMethod == "COPY" }.count, 1)
  }

  func testSameSpaceCopyAllowsSiblingFolderWithoutTreatingNamePrefixAsDescendant() async throws {
    let source = item(folder: true)
    let destination = sourceSpace.davRoot.appendingPathComponent("folder-copy")
    let transport = PlacementTransport([
      xml([entry(source.url, id: source.id, folder: true)]),
      xml([entry(source.url, id: source.id, folder: true)]),
      xml([entry(sourceSpace.davRoot, id: "source-root", folder: true)]),
      HTTPResponse(status: 201, body: Data()),
    ])
    try await OpenCloudClient(account: account, transport: transport).copy(
      item: source, to: destination, in: sourceSpace, credential: credential)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.last?.httpMethod, "COPY")
    XCTAssertEqual(
      requests.last?.value(forHTTPHeaderField: "Destination"), destination.absoluteString)
  }

  func testScanDestinationChecksEveryAncestorAndRefusesEncryptedParents() async throws {
    let root = destinationSpace.davRoot
    let first = root.appendingPathComponent("Documents")
    let final = first.appendingPathComponent("Scans")
    let parentEntry = entry(first, id: "documents", folder: true)
    let rootEntry = entry(root, id: destinationSpace.rootItemID, folder: true)
    let accepted = PlacementTransport([
      xml([rootEntry]), xml([parentEntry]), xml([entry(final, id: "scans", folder: true)]),
    ])
    let client = OpenCloudClient(account: account, transport: accepted)
    try await client.checkOrdinaryUploadFolder(final, in: destinationSpace, credential: credential)
    let requests = await accepted.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), Array(repeating: "PROPFIND", count: 3))
    XCTAssertEqual(requests.compactMap(\.url), [root, first, final])
    XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Depth") }, ["0", "0", "0"])

    let encrypted = parentEntry.replacingOccurrences(
      of: "<v:integrity-id></v:integrity-id>", with: "<v:integrity-id>encrypted</v:integrity-id>")
    let rejected = PlacementTransport([xml([rootEntry]), xml([encrypted])])
    do {
      try await OpenCloudClient(account: account, transport: rejected)
        .checkOrdinaryUploadFolder(final, in: destinationSpace, credential: credential)
      XCTFail("A folder below an encrypted parent was admitted")
    } catch { XCTAssertEqual(error as? CloudError, .vaultUnsupported) }
    let stopped = await rejected.recorded()
    XCTAssertEqual(stopped.compactMap(\.url), [root, first])
  }

  func testScanDestinationRejectsSamePathReplacementWithDifferentFolderID() async throws {
    let space = destinationSpace
    let folder = space.davRoot.appendingPathComponent("Scans")
    let transport = PlacementTransport([
      xml([entry(space.davRoot, id: space.rootItemID, folder: true)]),
      xml([entry(folder, id: "replacement-folder", folder: true)]),
    ])
    do {
      try await OpenCloudClient(account: account, transport: transport).checkOrdinaryUploadFolder(
        folder, expectedID: "reviewed-folder", in: space, credential: credential)
      XCTFail("A folder that replaced the reviewed destination was admitted")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidResponse)
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "PROPFIND"])
    XCTAssertEqual(requests.compactMap(\.url), [space.davRoot, folder])
  }

  func testUnsafeEndpointsRootsVaultsAndFolderDescendantsAreRefusedBeforeRequests() async throws {
    let folder = item(folder: true)
    let cases: [(CloudItem, URL, CloudSpace)] = [
      (item(), URL(string: "https://other.example.test/dav/spaces/shared/copy")!, destinationSpace),
      (item(), server.appendingPathComponent("dav/spaces/shared-other/copy"), destinationSpace),
      (item(), destinationSpace.davRoot, destinationSpace),
      (
        item(), destinationSpace.davRoot.appendingPathComponent("secret.VAULT/copy"),
        destinationSpace
      ),
      (
        item(), URL(string: "https://cloud.example.test/dav/spaces/shared/%252e%252e/copy")!,
        destinationSpace
      ),
      (item(), item().url, sourceSpace),
      (folder, folder.url.appendingPathComponent("child/copy"), sourceSpace),
      (
        item(encrypted: true), destinationSpace.davRoot.appendingPathComponent("copy"),
        destinationSpace
      ),
      (
        item(etag: "W/\"v1\""), destinationSpace.davRoot.appendingPathComponent("copy"),
        destinationSpace
      ),
      (
        CloudItem(
          id: "source-root", name: "Personal", url: sourceSpace.davRoot, isFolder: true,
          size: nil, modifiedAt: nil, etag: "\"v1\""),
        destinationSpace.davRoot.appendingPathComponent("copy"), destinationSpace
      ),
    ]
    for copying in [false, true] {
      for (source, destination, targetSpace) in cases {
        let transport = PlacementTransport([])
        do {
          try await place(
            copying, source: source, destination: destination, destinationSpace: targetSpace,
            transport: transport)
          XCTFail("Unsafe relocation admitted")
        } catch { XCTAssertTrue(error is CloudError) }
        let requests = await transport.recorded()
        XCTAssertTrue(requests.isEmpty)
      }
    }
  }

  func testChangedSourceWrongIdentityAndUnverifiedDestinationCannotMutate() async throws {
    let source = item()
    let target = destinationSpace.davRoot
    let sourceEntry = entry(source.url, id: source.id, folder: false)
    let targetEntry = entry(target, id: "shared-root", folder: true)
    let invalid: [[HTTPResponse]] = [
      [xml([sourceEntry.replacingOccurrences(of: "&quot;v1&quot;", with: "&quot;changed&quot;")])],
      [xml([entry(source.url, id: "replacement", folder: false)])],
      [xml([entry(source.url, id: source.id, folder: true)])],
      [xml([sourceEntry]), xml([entry(target, id: "shared-root", folder: false)])],
      [xml([sourceEntry]), xml([entry(target, id: "wrong-root", folder: true)])],
      [
        xml([sourceEntry]),
        xml([
          targetEntry.replacingOccurrences(
            of: "<v:integrity-id></v:integrity-id>",
            with: "<v:integrity-id>encrypted</v:integrity-id>")
        ]),
      ],
      [
        xml([sourceEntry]),
        xml([targetEntry.replacingOccurrences(of: "<v:integrity-id></v:integrity-id>", with: "")]),
      ],
    ]
    for copying in [false, true] {
      for responses in invalid {
        let transport = PlacementTransport(responses)
        do {
          try await place(
            copying, source: source, destination: target.appendingPathComponent("copy"),
            transport: transport)
          XCTFail("Unverified relocation admitted")
        } catch { XCTAssertTrue(error is CloudError || error is OrdinaryPlacementError) }
        let requests = await transport.recorded()
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "PROPFIND" })
      }
    }
  }

  func testFolderPreflightRejectsEncryptedAndUnknownDescendantsInsteadOfFilteringThem() async throws
  {
    let source = item(folder: true)
    let selfEntry = entry(source.url, id: source.id, folder: true)
    let child = entry(source.url.appendingPathComponent("child"), id: "child", folder: false)
    let invalid = [
      entry(source.url.appendingPathComponent("secret.vault"), id: "child", folder: true),
      child.replacingOccurrences(of: "text/plain", with: "application/vnd.opencloud.vault"),
      child.replacingOccurrences(of: "text/plain", with: "APPLICATION/VND.OPENCLOUD.VAULT"),
      child.replacingOccurrences(
        of: "<v:integrity-id></v:integrity-id>", with: "<v:integrity-id>encrypted</v:integrity-id>"),
      child.replacingOccurrences(of: "<v:integrity-id></v:integrity-id>", with: ""),
      markerStatus(child, code: 403),
      markerStatus(child, code: 404).replacingOccurrences(
        of: "<v:integrity-id/>",
        with: "<v:integrity-id>unexpected</v:integrity-id>"),
    ]
    for copying in [false, true] {
      for child in invalid {
        let transport = PlacementTransport([xml([selfEntry]), xml([selfEntry, child])])
        do {
          try await place(
            copying, source: source,
            destination: destinationSpace.davRoot.appendingPathComponent("copy"),
            transport: transport)
          XCTFail("Encrypted or unknown subtree admitted")
        } catch { XCTAssertTrue(error is OrdinaryPlacementError) }
        let requests = await transport.recorded()
        XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "PROPFIND"])
      }
    }
  }

  func testFolderScanBoundsFoldersAndDepthBeforeMutation() async throws {
    let source = item(folder: true)
    let selfEntry = entry(source.url, id: source.id, folder: true)
    let manyFolders = (0..<128).map {
      entry(source.url.appendingPathComponent("folder\($0)"), id: "folder\($0)", folder: true)
    }
    var deepResponses = [xml([selfEntry])]
    var path = source.url
    for depth in 0...32 {
      let child = path.appendingPathComponent("nested")
      deepResponses.append(
        xml([
          entry(path, id: depth == 0 ? source.id : "depth\(depth)", folder: true),
          entry(child, id: "depth\(depth + 1)", folder: true),
        ]))
      path = child
    }
    for responses in [[xml([selfEntry]), xml([selfEntry] + manyFolders)], deepResponses] {
      let transport = PlacementTransport(responses)
      do {
        try await place(
          true, source: source,
          destination: destinationSpace.davRoot.appendingPathComponent("copy"), transport: transport
        )
        XCTFail("Folder traversal exceeded its bounds")
      } catch { XCTAssertEqual(error as? OrdinaryPlacementError, .treeLimit) }
      let requests = await transport.recorded()
      XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "PROPFIND" })
    }
  }

  func testWideFileTreeCannotExceedEntryBudgetBeforeCopy() async throws {
    let source = item(folder: true)
    let selfEntry = entry(source.url, id: source.id, folder: true)
    let children = (0..<10_000).map {
      entry(source.url.appendingPathComponent("file\($0)"), id: "file\($0)", folder: false)
    }
    let transport = PlacementTransport([xml([selfEntry]), xml([selfEntry] + children)])
    do {
      try await place(
        true, source: source, destination: destinationSpace.davRoot.appendingPathComponent("copy"),
        transport: transport)
      XCTFail("Oversized file tree admitted")
    } catch { XCTAssertEqual(error as? OrdinaryPlacementError, .treeLimit) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "PROPFIND"])
  }

  func testConflictUnsupportedAndPartialResponsesNeverRetryOrDeleteSource() async throws {
    let source = item()
    for copying in [false, true] {
      for status in [412, 501, 207] {
        let transport = PlacementTransport([
          xml([entry(source.url, id: source.id, folder: false)]),
          xml([entry(destinationSpace.davRoot, id: "shared-root", folder: true)]),
          HTTPResponse(status: status, body: Data()),
        ])
        do {
          try await place(
            copying, source: source,
            destination: destinationSpace.davRoot.appendingPathComponent("copy"),
            transport: transport)
          XCTFail("Failed mutation accepted")
        } catch { XCTAssertEqual(error as? CloudError, .http(status)) }
        let requests = await transport.recorded()
        XCTAssertEqual(
          requests.map(\.httpMethod), ["PROPFIND", "PROPFIND", copying ? "COPY" : "MOVE"])
      }
    }
  }

  func testCancellationDuringFolderScanStopsBeforeDestinationOrMutation() async throws {
    let source = item(folder: true)
    let transport = PlacementTransport(
      [
        xml([entry(source.url, id: source.id, folder: true)]),
        xml([entry(source.url, id: source.id, folder: true)]),
      ], cancelAtRequest: 2)
    let client = OpenCloudClient(account: account, transport: transport)
    let sourceSpace = sourceSpace
    let destinationSpace = destinationSpace
    let credential = credential
    let operation = Task {
      try await client.copy(
        item: source, to: destinationSpace.davRoot.appendingPathComponent("copy"),
        sourceSpace: sourceSpace, destinationSpace: destinationSpace, credential: credential)
    }
    do {
      try await operation.value
      XCTFail("Cancelled scan continued")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "PROPFIND"])
  }

  private func place(
    _ copying: Bool, source: CloudItem, destination: URL,
    destinationSpace: CloudSpace? = nil, transport: PlacementTransport
  ) async throws {
    let client = OpenCloudClient(account: account, transport: transport)
    if copying {
      try await client.copy(
        item: source, to: destination, sourceSpace: sourceSpace,
        destinationSpace: destinationSpace ?? self.destinationSpace, credential: credential)
    } else {
      try await client.move(
        item: source, to: destination, sourceSpace: sourceSpace,
        destinationSpace: destinationSpace ?? self.destinationSpace, credential: credential)
    }
  }

  private func item(folder: Bool = false, encrypted: Bool = false, etag: String = "\"v1\"")
    -> CloudItem
  {
    CloudItem(
      id: "source-item", name: folder ? "folder" : "file.txt",
      url: sourceSpace.davRoot.appendingPathComponent(folder ? "folder" : "file.txt"),
      isFolder: folder,
      size: folder ? nil : 12, modifiedAt: nil, etag: etag, isEncryptedBoundary: encrypted)
  }

  private func xml(_ entries: [String]) -> HTTPResponse {
    HTTPResponse(
      status: 207,
      body: Data(
        ("<d:multistatus xmlns:d=\"DAV:\" xmlns:v=\"ocrclone\" xmlns:oc=\"http://owncloud.org/ns\">"
          + entries.joined() + "</d:multistatus>").utf8))
  }

  private func markerStatus(_ value: String, code: Int) -> String {
    value.replacingOccurrences(of: "<v:integrity-id></v:integrity-id>", with: "")
      .replacingOccurrences(
        of: "</d:response>",
        with:
          "<d:propstat><d:prop><v:integrity-id/></d:prop><d:status>HTTP/1.1 \(code) Status</d:status></d:propstat></d:response>"
      )
  }

  private func entry(_ url: URL, id: String, folder: Bool) -> String {
    """
    <d:response><d:href>\(url.absoluteString.replacingOccurrences(of: "&", with: "&amp;"))</d:href>
    <d:propstat><d:prop><oc:fileid>\(id)</oc:fileid>
    <d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
    <d:getcontentlength>12</d:getcontentlength><d:getetag>&quot;v1&quot;</d:getetag>
    <d:getcontenttype>\(folder ? "httpd/unix-directory" : "text/plain")</d:getcontenttype>
    <v:integrity-id></v:integrity-id></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }
}
