#if DEBUG
  import Foundation
  import SwiftUI
  import UIKit
  import XCTest

  @testable import Raiun

  @MainActor
  final class ReceivedShareLayoutRenderingTests: XCTestCase {
    private struct Row: Identifiable {
      let id: Int
      let name: String
      let folder: Bool
      var hidden = false
      var size: Int64? = nil
    }

    private struct Fixture: View {
      @State var layout: BrowserFileLayout
      let rows: [Row]
      var body: some View {
        NavigationStack {
          List {
            ReceivedShareItems(items: rows, layout: layout) { row in
              NavigationLink {
                Text(verbatim: "Synthetic local destination \(row.id)")
              } label: {
                ReceivedShareRow(
                  name: row.name, isFolder: row.folder, isHidden: row.hidden, size: row.size,
                  layout: layout)
              }
            }
          }
          .listStyle(.plain)
          .scrollContentBackground(.hidden)
          .background(RaiunTheme.canvas)
          .navigationTitle("Shared with me")
          .toolbar {
            ToolbarItem(placement: .primaryAction) {
              ReceivedShareLayoutControl(
                layout: $layout, enabled: true, identifier: "synthetic.received-layout")
            }
          }
        }
      }
    }

    func testSharedInventoryLayoutsRenderInLightAndDarkWithoutAnAccount() async throws {
      let rows = [
        Row(id: 1, name: "Raiun Testing", folder: true),
        Row(id: 2, name: "Hidden shared folder", folder: true, hidden: true),
      ]
      for layout in BrowserFileLayout.allCases {
        for style in [UIUserInterfaceStyle.light, .dark] {
          try await capture(
            layout: layout, rows: rows, style: style, category: .large,
            name: "shared-inventory-\(layout.rawValue)-\(style == .dark ? "dark" : "light")")
        }
      }
    }

    func testSharedFolderLayoutsRenderKnownSizeAndOrdinaryFileLabels() async throws {
      let rows = [
        Row(id: 1, name: "Nested shared folder", folder: true),
        Row(id: 2, name: "Read-only ordinary text.txt", folder: false, size: 4096),
        Row(id: 3, name: "Raiun.apk", folder: false, size: nil),
      ]
      for layout in BrowserFileLayout.allCases {
        try await capture(
          layout: layout, rows: rows, style: .light, category: .large,
          name: "shared-folder-\(layout.rawValue)")
      }
    }

    func testEverySharedLayoutRendersLongHiddenNamesAtMaximumText() async throws {
      for layout in BrowserFileLayout.allCases {
        try await capture(
          layout: layout,
          rows: [
            Row(
              id: 1,
              name:
                "A long synthetic shared folder name that wraps without losing its hidden status",
              folder: true, hidden: true)
          ],
          style: .dark, category: .accessibilityExtraExtraExtraLarge,
          name: "shared-maximum-text-\(layout.rawValue)")
      }
    }

    private func capture(
      layout: BrowserFileLayout, rows: [Row], style: UIUserInterfaceStyle,
      category: UIContentSizeCategory, name: String
    ) async throws {
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
          .first { $0.activationState == .foregroundActive })
      let previous = scene.windows.first { $0.isKeyWindow }
      let appeared = expectation(description: "\(name) appeared")
      let root = Fixture(layout: layout, rows: rows)
        .environment(\.locale, Locale(identifier: "en"))
        .tint(RaiunTheme.accent)
      let host = LibraryRenderingHost(root: AnyView(root), appeared: appeared)
      let window = UIWindow(windowScene: scene)
      window.frame = scene.coordinateSpace.bounds
      window.overrideUserInterfaceStyle = style
      window.traitOverrides.preferredContentSizeCategory = category
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKey()
      }
      let mounted = await XCTWaiter().fulfillment(of: [appeared], timeout: 5)
      XCTAssertEqual(mounted, .completed)
      let laidOut = expectation(description: "\(name) laid out")
      host.awaitLayout(laidOut)
      let layoutResult = await XCTWaiter().fulfillment(of: [laidOut], timeout: 5)
      XCTAssertEqual(layoutResult, .completed)
      XCTAssertEqual(host.view.traitCollection.preferredContentSizeCategory, category)
      XCTAssertGreaterThan(host.view.bounds.width, 0)
      let format = UIGraphicsImageRendererFormat()
      format.scale = scene.screen.scale
      format.opaque = true
      var drawn = false
      let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
        drawn = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
      }
      XCTAssertTrue(drawn)
      XCTAssertGreaterThan(try XCTUnwrap(image.pngData()).count, 0)
      let capture = XCTAttachment(image: image)
      capture.name = "synthetic-received-share-layout-\(name)"
      capture.lifetime = .keepAlways
      add(capture)
      let scope = XCTAttachment(
        string:
          "Actual ReceivedShareItems/ReceivedShareRow presentation; synthetic local labels and local NavigationLinks only. No account, credentials, network, visibility mutation or read-grant acceptance. Layout \(layout.rawValue); UIKit category \(category.rawValue)."
      )
      scope.name = "\(name)-scope"
      scope.lifetime = .keepAlways
      add(scope)
    }
  }
#endif
