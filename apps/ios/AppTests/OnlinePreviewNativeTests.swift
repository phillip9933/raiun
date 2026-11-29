#if DEBUG
  import Foundation
  import QuickLook
  import RaiunCore
  import SwiftUI
  import UIKit
  import XCTest

  @testable import Raiun

  private struct NativeOnlineBytes: FileDownloadTransport {
    func receive(
      _ request: URLRequest,
      validate: @Sendable (FileDownloadMetadata) async throws -> Void,
      consume: @Sendable (Data) async throws -> Void
    ) async throws {
      try await validate(
        FileDownloadMetadata(
          url: request.url!, status: 200,
          headers: ["ETag": "\"v1\"", "Content-Length": "12"]))
      try await consume(Data("hello world\n".utf8))
    }
  }

  private actor NativeOnlineMetadata: HTTPTransport {
    let data: FavoritesHostData
    init(_ data: FavoritesHostData) { self.data = data }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
      if request.httpMethod == "GET" {
        return HTTPResponse(
          status: 200,
          body: try JSONSerialization.data(withJSONObject: [
            "value": [
              [
                "id": data.space.id, "name": data.space.name,
                "root": [
                  "id": data.space.rootItemID, "webDavUrl": data.space.davRoot.absoluteString,
                ],
              ]
            ]
          ]))
      }
      guard request.httpMethod == "PROPFIND" else { throw CloudError.invalidResponse }
      func row(_ url: URL, id: String, folder: Bool) -> String {
        """
        <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop>
        <oc:fileid>\(id)</oc:fileid><d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
        <d:getcontentlength>12</d:getcontentlength><d:getetag>&quot;v1&quot;</d:getetag>
        <d:getcontenttype>text/plain</d:getcontenttype><v:integrity-id/>
        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
      }
      let body = """
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
        \(row(data.space.davRoot, id: data.space.rootItemID, folder: true))
        \(row(data.item.url, id: data.item.id, folder: false))</d:multistatus>
        """
      return HTTPResponse(status: 207, body: Data(body.utf8))
    }
  }

  @MainActor
  private final class OnlinePreviewWindow: UIHostingController<AnyView> {
    let appeared: XCTestExpectation
    private var announced = false
    init(store: AppStore, appeared: XCTestExpectation) {
      self.appeared = appeared
      super.init(
        rootView: AnyView(RootView().environmentObject(store).environmentObject(store.library)))
    }
    required init?(coder: NSCoder) { return nil }
    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      if !announced {
        announced = true
        appeared.fulfill()
      }
    }
  }

  @MainActor
  final class OnlinePreviewNativeTests: XCTestCase {
    func testRealRootAnchorPresentsVerifiedTemporaryFileRecordsAndCleansAfterDismissal()
      async throws
    {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "online-native-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let data = FavoritesHostData()
      let store = AppStore(testLibrary: FileLibrary(storageRoot: root))
      store.adoptUITest(
        account: data.account, space: data.space, items: [data.item], sampleMode: false)
      store.library.admit(data.accountID)
      let disk = try RecentsDisk(root: root)
      store.recents.installTestServices(
        RecentsServices(
          disk: disk, authorization: { throw CloudError.invalidCredential },
          resolve: { _, _ in throw CloudError.network }))
      let client = OpenCloudClient(account: data.cloud, transport: NativeOnlineMetadata(data))
      store.onlinePreview.installTestServices(
        OnlinePreviewServices(
          files: try PreviewFiles(root: root), authorization: { .bearer("synthetic") },
          checkedRequest: {
            try await client.checkedDownloadRequest(for: $0, in: $1, credential: $2)
          },
          downloader: FileDownloader(transport: NativeOnlineBytes()), presenter: store.localPreview)
      )
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previous = scene.windows.first { $0.isKeyWindow }
      let appeared = expectation(description: "Root anchor appeared")
      let host = OnlinePreviewWindow(store: store, appeared: appeared)
      let window = UIWindow(windowScene: scene)
      window.frame = scene.coordinateSpace.bounds
      window.overrideUserInterfaceStyle = .light
      host.overrideUserInterfaceStyle = .light
      host.view.backgroundColor = .systemBackground
      window.rootViewController = host
      window.makeKeyAndVisible()
      addTeardownBlock {
        await store.drainRecents()
        await MainActor.run {
          window.isHidden = true
          window.rootViewController = nil
          previous?.makeKey()
        }
        try FileManager.default.removeItem(at: root)
      }
      let mounted = await XCTWaiter().fulfillment(of: [appeared], timeout: 5)
      XCTAssertEqual(mounted, .completed)
      store.preview(data.item)
      try await wait {
        host.presentedViewController is QLPreviewController && !store.onlinePreview.preparing
      }
      let viewer = try XCTUnwrap(host.presentedViewController as? QLPreviewController)
      let local = try XCTUnwrap(
        viewer.dataSource?.previewController(viewer, previewItemAt: 0).previewItemURL)
      XCTAssertEqual(try Data(contentsOf: local), Data("hello world\n".utf8))
      XCTAssertNotNil(viewer.viewIfLoaded?.window)
      try capture(window: window, viewer: viewer, scene: scene)
      try await wait { !store.recents.busy }
      XCTAssertEqual(store.recents.entries.map(\.resourceID), [data.item.id])
      XCTAssertTrue(store.library.offline.isEmpty)
      XCTAssertTrue(store.library.transfers.isEmpty)
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: root.appendingPathComponent("Offline").path))
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: root.appendingPathComponent("transfers.json").path))
      store.cancelOnlinePreview()
      await store.onlinePreview.drain()
      XCTAssertNil(viewer.presentingViewController)
      XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
      XCTAssertFalse(store.onlinePreview.cleanupRequired)
      XCTAssertEqual(store.recents.entries.map(\.resourceID), [data.item.id])
    }

    private func capture(window: UIWindow, viewer: QLPreviewController, scene: UIWindowScene) throws
    {
      window.layoutIfNeeded()
      viewer.view.layoutIfNeeded()
      XCTAssertTrue(viewer.view.window === window)
      XCTAssertEqual(window.bounds.width, scene.coordinateSpace.bounds.width, accuracy: 0.5)
      XCTAssertEqual(window.bounds.height, scene.coordinateSpace.bounds.height, accuracy: 0.5)
      XCTAssertGreaterThan(viewer.view.bounds.width, 0)
      XCTAssertGreaterThan(viewer.view.bounds.height, 0)
      let format = UIGraphicsImageRendererFormat()
      format.scale = scene.screen.scale
      format.opaque = true
      var drawn = false
      let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
        drawn = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
      }
      XCTAssertTrue(drawn)
      let pixels = try XCTUnwrap(image.cgImage)
      XCTAssertGreaterThan(pixels.width, 0)
      XCTAssertGreaterThan(pixels.height, 0)
      XCTAssertGreaterThan(try XCTUnwrap(image.pngData()).count, 0)
      XCTAssertTrue(
        hasDifferentPixels(pixels), "The actual preview window must contain visible content.")
      let capture = XCTAttachment(image: image)
      capture.name = "online-preview-actual-root-quicklook-light-synthetic"
      capture.lifetime = .keepAlways
      add(capture)
      let scope = XCTAttachment(
        string: """
          Actual UIKit window and Quick Look controller, mounted through product RootView's single anchor.
          Synthetic isolated account, Graph/DAV metadata and verified twelve-byte text download.
          Real QL.canPreview, presentation completion and visible controller; no presenter driver override.
          This capture is visual evidence for review, not proof of document rendering, accessibility,
          live-server, physical file-protection or renderer-memory acceptance.
          """)
      scope.name = "online-preview-actual-root-quicklook-synthetic-scope"
      scope.lifetime = .keepAlways
      add(scope)
    }

    private func hasDifferentPixels(_ image: CGImage) -> Bool {
      guard let data = image.dataProvider?.data else { return false }
      return withExtendedLifetime(data) {
        guard let bytes = CFDataGetBytePtr(data) else { return false }
        let pixelBytes = max(image.bitsPerPixel / 8, 1)
        let count = CFDataGetLength(data)
        guard count >= pixelBytes else { return false }
        let first = Array(UnsafeBufferPointer(start: bytes, count: pixelBytes))
        for y in stride(from: 0, to: image.height, by: max(image.height / 32, 1)) {
          for x in stride(from: 0, to: image.width, by: max(image.width / 32, 1)) {
            let offset = y * image.bytesPerRow + x * pixelBytes
            guard offset + pixelBytes <= count else { continue }
            if first.indices.contains(where: { first[$0] != bytes[offset + $0] }) { return true }
          }
        }
        return false
      }
    }

    private func wait(_ condition: @escaping @MainActor () -> Bool) async throws {
      let deadline = ContinuousClock.now.advanced(by: .seconds(10))
      while !condition() {
        guard ContinuousClock.now < deadline else { throw CloudError.network }
        try await Task.sleep(for: .milliseconds(10))
      }
    }
  }
#endif
