#if DEBUG
  import Combine
  import Foundation
  import SwiftUI
  import UIKit
  import XCTest
  @testable import Raiun

  @MainActor
  final class LibraryRenderingHost: UIHostingController<AnyView> {
    private let appeared: XCTestExpectation
    private var announced = false
    private var layout: XCTestExpectation?

    init(root: AnyView, appeared: XCTestExpectation) {
      self.appeared = appeared
      super.init(rootView: root)
    }
    required init?(coder: NSCoder) { return nil }
    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      if !announced {
        announced = true
        appeared.fulfill()
      }
    }
    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      if let layout, view.window != nil {
        self.layout = nil
        layout.fulfill()
      }
    }
    func awaitLayout(_ expectation: XCTestExpectation) {
      layout = expectation
      view.setNeedsLayout()
      view.layoutIfNeeded()
    }
  }

  /// Synthetic positive native renders of the actual product views. These are
  /// not .all accessibility audits, VoiceOver or live-server acceptance.
  @MainActor
  final class LibraryRenderingTests: XCTestCase {
    #if targetEnvironment(simulator)
      func testScanReviewUsesCurrentFolderWithoutStartingUpload() async throws {
        let h = try AppLockHostedHarness(self)
        h.store.adoptUITest(
          account: UITestFiles.account, space: UITestFiles.space, items: [], sampleMode: false)
        let destination = try XCTUnwrap(h.store.folderDestination())
        XCTAssertEqual(destination.folderName, "Personal")
        let page = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 180)).image { ctx in
          UIColor.white.setFill()
          ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 180))
          ("Synthetic page" as NSString).draw(
            at: CGPoint(x: 8, y: 8),
            withAttributes: [
              .foregroundColor: UIColor.black
            ])
        }
        let pdf = try await ScanEncoder.encode(
          format: .pdf, pageCount: 1, pageAt: { _ in page }, checkAdmission: {})
        for (name, style) in themes {
          let ready = expectation(description: "Scan review mounted")
          let view = DocumentScanView(destination: destination, samplePage: page, pdf: pdf)
            .environmentObject(h.store)
            .environment(\.raiunSceneID, h.scene)
            .tint(RaiunTheme.accent)
            .onAppear { ready.fulfill() }
          try await capture(
            AnyView(view), name: "scan-save-form-\(name)", style: style, ready: ready)
          XCTAssertTrue(h.store.library.transfers.isEmpty)
          XCTAssertTrue(h.store.folderDestinationIsCurrent(destination))
        }
      }
    #endif

    func testFavoritesPositiveNativeRendersInLightAndDark() async throws {
      for (name, style) in themes {
        let h = try FavoritesHarness(test: self)
        let data = h.data
        h.install(snapshot: { try await data.snapshot() })
        let context = try h.context()
        let ready = expectation(description: "Favorites loaded for \(name)")
        var started = false
        var announced = false
        let observer = h.store.favorites.$phase.sink { phase in
          if phase != .idle { started = true }
          if started && phase == .idle && !announced && h.store.favorites.provenance == .checked
            && h.store.favorites.listing?.rows.map(\.locator.resourceID) == [data.item.id]
            && h.store.favorites.failure == nil
          {
            announced = true
            ready.fulfill()
          }
        }
        defer { observer.cancel() }
        let view = FavoritesView(context: context, onLocated: {}).environmentObject(h.store)
          .tint(RaiunTheme.accent)
        try await capture(AnyView(view), name: "favorites-\(name)", style: style, ready: ready)
        XCTAssertEqual(h.store.favorites.listing?.rows.count, 1)
        XCTAssertNil(h.store.favorites.failure)
      }
    }

    func testRecentsPositiveNativeRendersInLightAndDark() async throws {
      for (name, style) in themes {
        let h = try LocalPreviewHarness(test: self)
        try h.begin()
        h.driver.appeared()
        try await h.load()
        h.driver.dismissed(h.presenter)
        let context = try XCTUnwrap(h.store.recentContext())
        let ready = expectation(description: "Recents loaded for \(name)")
        var started = false
        var announced = false
        let observer = h.store.recents.$busy.sink { busy in
          if busy { started = true }
          if started && !busy && !announced && h.store.recents.loaded
            && h.store.recents.entries.map(\.resourceID) == [h.data.item.id]
            && h.store.recents.failure == nil
          {
            announced = true
            ready.fulfill()
          }
        }
        defer { observer.cancel() }
        let view = RecentsView(context: context, onLocated: {}).environmentObject(h.store)
          .tint(RaiunTheme.accent)
        try await capture(AnyView(view), name: "recents-\(name)", style: style, ready: ready)
        XCTAssertTrue(h.store.recents.loaded)
        XCTAssertEqual(h.store.recents.entries.count, 1)
        XCTAssertNil(h.store.recents.failure)
      }
    }

    /// Renders the shared product modifier on a real native TextEditor, without
    /// constructing an account, editor session, product launch fixture or transport.
    func testSharedTextEditorSurfaceNativeTraitsAndContent() async throws {
      let sizes: [(String, UIContentSizeCategory, DynamicTypeSize)] = [
        ("default", .large, .large),
        ("maximum", .accessibilityExtraExtraExtraLarge, .accessibility5),
      ]
      let documents = [
        ("empty", ""),
        (
          "populated",
          "Travel notes\n\nTrain tickets and a quiet afternoon walk.\nBring a notebook."
        ),
      ]
      for (theme, style) in themes {
        for (sizeName, category, size) in sizes {
          for (state, text) in documents {
            let name = "text-editor-surface-\(theme)-\(sizeName)-\(state)-synthetic"
            let ready = expectation(description: "\(name) observed SwiftUI text size")
            let editor = VStack(alignment: .leading, spacing: 12) {
              Text("File text")
                .font(.subheadline).foregroundStyle(RaiunTheme.mutedText)
                .fixedSize(horizontal: false, vertical: true)
              TextEditor(text: .constant(text))
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 160)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel("File text")
                .raiunTextEditorSurface(showPrompt: text.isEmpty)
            }
            .padding()
            .background(RaiunTheme.canvas)
            .environment(\.locale, Locale(identifier: "en"))
            .modifier(TextEditorCaptureSize(expected: size, ready: ready))
            try await capture(
              AnyView(editor), name: name, style: style, ready: ready,
              category: category, requestedSize: size, expectedEditorText: text)
          }
        }
      }
    }

    private struct TextEditorCaptureSize: ViewModifier {
      let expected: DynamicTypeSize
      let ready: XCTestExpectation
      @Environment(\.dynamicTypeSize) private var size
      @State private var announced = false

      func body(content: Content) -> some View {
        content.onChange(of: size, initial: true) { _, current in
          if current == expected && !announced {
            announced = true
            ready.fulfill()
          }
        }
      }
    }

    private var themes: [(String, UIUserInterfaceStyle)] { [("light", .light), ("dark", .dark)] }

    private func capture(
      _ root: AnyView, name: String, style: UIUserInterfaceStyle, ready: XCTestExpectation,
      category: UIContentSizeCategory? = nil, requestedSize: DynamicTypeSize? = nil,
      expectedEditorText: String? = nil
    ) async throws {
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { scene in
          category == nil || scene.activationState == .foregroundActive
        })
      let previousKey = scene.windows.first { $0.isKeyWindow }
      let appeared = expectation(description: "\(name) viewDidAppear")
      let host = LibraryRenderingHost(root: root, appeared: appeared)
      let window = UIWindow(windowScene: scene)
      window.frame = scene.coordinateSpace.bounds
      window.overrideUserInterfaceStyle = style
      if let category { window.traitOverrides.preferredContentSizeCategory = category }
      host.overrideUserInterfaceStyle = style
      host.view.backgroundColor = .systemBackground
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
      }
      let mounted = await XCTWaiter().fulfillment(of: [appeared, ready], timeout: 5)
      XCTAssertEqual(mounted, .completed, "\(name) did not mount and load its data.")
      let layout = expectation(description: "\(name) populated layout")
      host.awaitLayout(layout)
      let laidOut = await XCTWaiter().fulfillment(of: [layout], timeout: 5)
      XCTAssertEqual(laidOut, .completed, "\(name) did not complete layout.")
      XCTAssertEqual(host.view.bounds.width, scene.coordinateSpace.bounds.width, accuracy: 0.5)
      XCTAssertEqual(host.view.bounds.height, scene.coordinateSpace.bounds.height, accuracy: 0.5)
      let traits = host.view.traitCollection
      var editorCaptureReady = true
      if let category, let expectedEditorText {
        let traitsMatch =
          traits.userInterfaceStyle == style
          && traits.preferredContentSizeCategory == category
        let visible =
          scene.activationState == .foregroundActive && window.isKeyWindow
          && !window.isHidden && window.alpha == 1 && window.rootViewController === host
          && host.view.window === window
        let editor = nativeTextView(in: host.view)
        let editorMatches = editor?.text == expectedEditorText && editor?.isFirstResponder == false
        XCTAssertTrue(traitsMatch, "The actual UIKit traits must match the requested capture.")
        XCTAssertTrue(visible, "The native capture must have a visible active host.")
        XCTAssertTrue(
          editorMatches, "The native TextEditor must contain the synthetic document without focus.")
        editorCaptureReady = traitsMatch && visible && editorMatches
      }
      let format = UIGraphicsImageRendererFormat()
      format.scale = scene.screen.scale
      format.opaque = true
      var drawn = false
      let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
        drawn = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
      }
      XCTAssertTrue(drawn)
      let pixels = try XCTUnwrap(image.cgImage)
      XCTAssertGreaterThan(pixels.width, 0)
      XCTAssertGreaterThan(pixels.height, 0)
      XCTAssertGreaterThan(try XCTUnwrap(image.pngData()).count, 0)
      let hasVisibleContent = hasDifferentPixels(pixels)
      XCTAssertTrue(hasVisibleContent, "The native render must contain visible content.")
      let readyForPositiveCapture =
        mounted == .completed && laidOut == .completed && drawn && hasVisibleContent
        && editorCaptureReady
      let capturePrefix = readyForPositiveCapture ? "positive-native" : "incomplete-native"
      let captureName = "\(capturePrefix)-\(name)"
      let attachment = XCTAttachment(image: image)
      attachment.name = captureName
      attachment.lifetime = .keepAlways
      add(attachment)
      let scopeDescription =
        readyForPositiveCapture
        ? "Synthetic positive native UIKit/SwiftUI render with isolated test data. Not an .all accessibility audit, VoiceOver test or live-server acceptance."
        : "Incomplete synthetic native render retained for a failed readiness or drawing check."
      let editorScope = """

        OS: \(UIDevice.current.systemVersion); viewport in points: \(host.view.bounds.size).
        UIKit observed style: \(traits.userInterfaceStyle.rawValue).
        UIKit observed text category: \(traits.preferredContentSizeCategory.rawValue).
        Observation-gated SwiftUI text size: \(String(describing: requestedSize)).
        The shared TextEditor ran with an empty or a synthetic document. Full editor,
        draft persistence, keyboard, App Lock, accessibility, live-server and
        physical-device acceptance remain pending.
        """
      let scope = XCTAttachment(
        string: expectedEditorText == nil ? scopeDescription : scopeDescription + editorScope)
      scope.name = "\(captureName)-scope"
      scope.lifetime = .keepAlways
      add(scope)
    }

    private func nativeTextView(in view: UIView) -> UITextView? {
      if let editor = view as? UITextView { return editor }
      for child in view.subviews {
        if let editor = nativeTextView(in: child) { return editor }
      }
      return nil
    }

    private func hasDifferentPixels(_ image: CGImage) -> Bool {
      guard let data = image.dataProvider?.data else { return false }
      // The sampled pointer is borrowed from this CFData copy, not the image.
      return withExtendedLifetime(data) {
        guard let bytes = CFDataGetBytePtr(data) else { return false }
        let strideBytes = max(image.bitsPerPixel / 8, 1)
        let count = CFDataGetLength(data)
        guard count >= strideBytes else { return false }
        let first = Array(UnsafeBufferPointer(start: bytes, count: strideBytes))
        for y in stride(from: 0, to: image.height, by: max(image.height / 32, 1)) {
          for x in stride(from: 0, to: image.width, by: max(image.width / 32, 1)) {
            let offset = y * image.bytesPerRow + x * strideBytes
            guard offset + strideBytes <= count else { continue }
            if first.indices.contains(where: { first[$0] != bytes[offset + $0] }) { return true }
          }
        }
        return false
      }
    }
  }
#endif
