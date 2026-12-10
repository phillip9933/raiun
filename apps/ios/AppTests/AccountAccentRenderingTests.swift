#if DEBUG
  import Foundation
  import RaiunCore
  import SwiftUI
  import UIKit
  import XCTest

  @testable import Raiun

  /// Actual picker appearance only. No save, account store or credential service is used.
  @MainActor
  final class AccountAccentRenderingTests: XCTestCase {
    func testActualPickerAutomaticLightAndCustomDarkNativeCaptures() async throws {
      let account = SavedAccount(
        id: "account-1", server: URL(string: "https://cloud.example.test")!,
        username: "synthetic", displayName: "Alex Morgan — synthetic account")
      XCTAssertEqual(AccountAccent.automatic(for: account.id), .jade)
      let cases: [(String, UIUserInterfaceStyle, AccountAccent?, DynamicTypeSize)] = [
        ("automatic-light", .light, nil, .large), ("plum-dark", .dark, .plum, .large),
        ("plum-dark-maximum", .dark, .plum, .accessibility5),
      ]
      for (name, style, choice, textSize) in cases {
        let scene = try XCTUnwrap(
          UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKey = scene.windows.first { $0.isKeyWindow }
        let appeared = expectation(description: "\(name) native appearance")
        let contentReady = expectation(description: "\(name) actual picker appearance")
        var announced = false
        var saveCalls = 0
        let picker = AccountAccentView(account: account, choice: choice) { _ in
          saveCalls += 1
          XCTFail("Appearance capture must not save an account preference")
        }
        .tint(RaiunTheme.accent)
        .environment(\.dynamicTypeSize, textSize)
        .onAppear {
          if !announced {
            announced = true
            contentReady.fulfill()
          }
        }
        let host = LibraryRenderingHost(root: AnyView(picker), appeared: appeared)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.overrideUserInterfaceStyle = style
        host.overrideUserInterfaceStyle = style
        host.view.backgroundColor = .systemBackground
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
          window.isHidden = true
          window.rootViewController = nil
          previousKey?.makeKey()
        }
        let mounted = await XCTWaiter().fulfillment(of: [appeared, contentReady], timeout: 5)
        XCTAssertEqual(mounted, .completed)
        let layout = expectation(description: "\(name) picker layout")
        host.awaitLayout(layout)
        let laidOut = await XCTWaiter().fulfillment(of: [layout], timeout: 5)
        XCTAssertEqual(laidOut, .completed)
        XCTAssertEqual(scene.activationState, .foregroundActive)
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertFalse(window.isHidden)
        XCTAssertEqual(window.alpha, 1)
        XCTAssertTrue(window.rootViewController === host)
        XCTAssertTrue(host.view.window === window)
        XCTAssertEqual(host.traitCollection.userInterfaceStyle, style)
        XCTAssertEqual(host.view.bounds.width, scene.coordinateSpace.bounds.width, accuracy: 0.5)
        XCTAssertEqual(host.view.bounds.height, scene.coordinateSpace.bounds.height, accuracy: 0.5)
        let accent = choice ?? .automatic(for: account.id)
        assertSwatch(accent, traits: host.traitCollection)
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
        let ready =
          mounted == .completed && laidOut == .completed && drawn
          && window.isKeyWindow && !window.isHidden && host.view.window === window
          && window.rootViewController === host && window.alpha == 1
          && scene.activationState == .foregroundActive
          && host.traitCollection.userInterfaceStyle == style
          && abs(host.view.bounds.width - scene.coordinateSpace.bounds.width) <= 0.5
          && abs(host.view.bounds.height - scene.coordinateSpace.bounds.height) <= 0.5
        let prefix = ready ? "native" : "incomplete-native"
        let capture = XCTAttachment(image: image)
        capture.name = "\(prefix)-account-color-\(name)-synthetic"
        capture.lifetime = .keepAlways
        add(capture)
        let scope = XCTAttachment(
          string: """
            Actual AccountAccentView with in-memory SavedAccount-owned synthetic identity.
            Intended choice: \(choice?.rawValue ?? "automatic"); resolved accent: \(accent.rawValue).
            OS: \(UIDevice.current.systemVersion); requested style: \(style.rawValue);
            observed style: \(host.traitCollection.userInterfaceStyle.rawValue);
            SwiftUI text size: \(textSize).
            native category: \(host.traitCollection.preferredContentSizeCategory.rawValue).
            Appearance/layout/drawing readiness: \(ready). No save or credential/network service used.
            Not a picker interaction, persistence, .all audit, VoiceOver or physical-device result.
            Source/toolchain provenance must accompany the native test result.
            """)
        scope.name = "account-color-\(name)-synthetic-scope"
        scope.lifetime = .keepAlways
        add(scope)
        XCTAssertEqual(saveCalls, 0)
      }
    }

    private func assertSwatch(_ accent: AccountAccent, traits: UITraitCollection) {
      // Independent expected values from the documented palette and dark-marker adaptation.
      let hex: UInt32 = accent == .jade ? 0x267A68 : 0x843E75
      XCTAssertTrue(accent == .jade || accent == .plum)
      let white: CGFloat = traits.userInterfaceStyle == .dark ? 0.35 : 0
      let resolved = UIColor(accent.indicator).resolvedColor(with: traits)
      var red: CGFloat = 0
      var green: CGFloat = 0
      var blue: CGFloat = 0
      var alpha: CGFloat = 0
      XCTAssertTrue(resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
      XCTAssertEqual(red, CGFloat((hex >> 16) & 0xff) / 255 * (1 - white) + white, accuracy: 0.0001)
      XCTAssertEqual(
        green, CGFloat((hex >> 8) & 0xff) / 255 * (1 - white) + white, accuracy: 0.0001)
      XCTAssertEqual(blue, CGFloat(hex & 0xff) / 255 * (1 - white) + white, accuracy: 0.0001)
      XCTAssertEqual(alpha, 1, accuracy: 0.0001)
    }
  }
#endif
