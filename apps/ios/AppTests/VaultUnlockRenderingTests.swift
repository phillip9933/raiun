#if DEBUG && RAIUN_VAULT_LINKED
  import Foundation
  import SwiftUI
  import UIKit
  import XCTest

  @testable import Raiun

  @MainActor
  final class VaultUnlockRenderingTests: XCTestCase {
    func testEmptyFormLight() async throws {
      try await capture(
        name: "light", style: .light, category: .large, size: .large,
        space: "Travel documents")
    }

    func testEmptyFormDark() async throws {
      try await capture(
        name: "dark", style: .dark, category: .large, size: .large,
        space: "Travel documents")
    }

    func testEmptyFormMaximumText() async throws {
      try await capture(
        name: "maximum-text", style: .light, category: .accessibilityExtraExtraExtraLarge,
        size: .accessibility5, space: "Travel and immigration documents")
    }

    private func capture(
      name: String, style: UIUserInterfaceStyle, category: UIContentSizeCategory,
      size: DynamicTypeSize, space: String
    ) async throws {
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
          .first { $0.activationState == .foregroundActive })
      let previousKey = scene.windows.first { $0.isKeyWindow }
      let appeared = expectation(description: "\(name) hosting controller appeared")
      let observedSize = expectation(description: "\(name) form received the requested text size")
      let form = VaultUnlockForm(
        space: space, rejected: false,
        password: Binding(
          get: { "" },
          set: { _ in XCTFail("The capture must not edit the password") }),
        onUnlock: { XCTFail("The capture must not submit the form") },
        onBack: { XCTFail("The capture must not navigate") }
      )
      .environment(\.locale, Locale(identifier: "en"))
      .tint(RaiunTheme.accent)
      .modifier(VaultUnlockCaptureSize(expected: size, ready: observedSize))
      let host = LibraryRenderingHost(root: AnyView(form), appeared: appeared)
      let window = UIWindow(windowScene: scene)
      window.frame = scene.coordinateSpace.bounds
      window.overrideUserInterfaceStyle = style
      window.traitOverrides.preferredContentSizeCategory = category
      host.overrideUserInterfaceStyle = style
      host.view.backgroundColor = .systemBackground
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
      }
      let mounted = await XCTWaiter().fulfillment(of: [appeared, observedSize], timeout: 5)
      guard mounted == .completed else {
        return XCTFail("The form did not appear with the requested text size: \(mounted)")
      }
      let layout = expectation(description: "\(name) form layout")
      host.awaitLayout(layout)
      let laidOut = await XCTWaiter().fulfillment(of: [layout], timeout: 5)
      let bounds = host.view.bounds
      let viewport = scene.coordinateSpace.bounds
      let traits = host.view.traitCollection
      guard laidOut == .completed, scene.activationState == .foregroundActive, window.isKeyWindow,
        !window.isHidden, window.alpha == 1, window.rootViewController === host,
        host.view.window === window, bounds.width > 0, bounds.height > 0,
        abs(bounds.width - viewport.width) <= 0.5, abs(bounds.height - viewport.height) <= 0.5,
        traits.userInterfaceStyle == style, traits.preferredContentSizeCategory == category
      else {
        return XCTFail(
          "The form did not complete layout in the requested visible window and traits")
      }
      let format = UIGraphicsImageRendererFormat()
      format.scale = scene.screen.scale
      format.opaque = true
      var drawn = false
      let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
        drawn = host.view.drawHierarchy(in: bounds, afterScreenUpdates: true)
      }
      guard drawn else { return XCTFail("UIKit could not draw the form hierarchy") }
      let filename = "native-vault-unlock-\(name)-synthetic"
      let capture = XCTAttachment(image: image)
      capture.name = filename
      capture.lifetime = .keepAlways
      add(capture)
      let scope = XCTAttachment(
        string: """
          Actual VaultUnlockForm in a standalone UIKit host. Empty password, no rejection.
          Synthetic Space name: \(space). The app's sheet and admission are outside this capture.
          UIKit style: \(traits.userInterfaceStyle.rawValue).
          UIKit text category: \(traits.preferredContentSizeCategory.rawValue).
          SwiftUI observed the requested Dynamic Type size: \(size).
          iOS \(UIDevice.current.systemVersion). Viewport in points: \(bounds.size).
          No input, submit, navigation, account, credential or transport access from the form.
          """)
      scope.name = "\(filename)-scope"
      scope.lifetime = .keepAlways
      add(scope)
    }
  }

  private struct VaultUnlockCaptureSize: ViewModifier {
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
#endif
