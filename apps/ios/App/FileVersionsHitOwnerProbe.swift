#if DEBUG
  import Foundation
  import RaiunCore
  import SwiftUI
  import UIKit

  // DEV-LIMIT(IOS-016): Fixed synthetic Menu observation; never an input fallback.
  @MainActor
  struct FileVersionsHitOwnerProbe: UIViewRepresentable {
    enum Layout: String, CaseIterable, Hashable { case list, grid }
    static let flag = "--ui-file-versions-hit-owner"
    static let marker = "RaiunFileVersionsHitOwnerProbe-v1"
    private static let maximumBytes = 16 * 1_024
    private static var claimed: Set<Layout> = []
    private static var encodedBytes = 0

    let layout: Layout
    let current: @MainActor () -> Bool

    static func admitted(store: AppStore, item: CloudItem) -> Bool {
      let arguments = ProcessInfo.processInfo.arguments
      guard arguments.filter({ $0 == flag }).count == 1,
        arguments.filter({ $0 == "--ui-testing" }).count == 1,
        arguments.filter({ $0 == "--ui-file-versions" }).count == 1,
        let index = arguments.firstIndex(of: "--ui-file-versions"),
        arguments.indices.contains(index + 1), arguments[index + 1] == "populated",
        store.isUITest, !store.loading, !store.recoveryRequired, !store.recoveryInProgress,
        store.selectedAccount == UITestFiles.account,
        store.selectedSpace == UITestFiles.space, let folder = store.folder,
        FileVersionsContext.sameURL(folder, UITestFiles.root),
        FileVersionsContext.sameCapturedItem(item, UITestFiles.items[2]),
        store.items.contains(where: { FileVersionsContext.sameCapturedItem($0, item) })
      else { return false }
      return true
    }

    func makeUIView(context: Context) -> Anchor {
      Anchor(layout: layout, current: current)
    }

    func updateUIView(_ view: Anchor, context: Context) {
      view.layout = layout
      view.current = current
    }

    final class Anchor: UIView {
      var layout: Layout
      var current: @MainActor () -> Bool

      init(layout: Layout, current: @escaping @MainActor () -> Bool) {
        self.layout = layout
        self.current = current
        super.init(frame: .zero)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
      }

      required init?(coder: NSCoder) { return nil }

      override func layoutSubviews() {
        super.layoutSubviews()
        // Bound jobs before sampling. Never force another layout or retry a result.
        guard !FileVersionsHitOwnerProbe.claimed.contains(layout),
          FileVersionsHitOwnerProbe.encodedBytes < FileVersionsHitOwnerProbe.maximumBytes,
          window != nil
        else { return }
        let target = layout
        FileVersionsHitOwnerProbe.claimed.insert(target)
        Task { @MainActor [weak self] in
          guard let self else { return }
          FileVersionsHitOwnerProbe.sample(self, layout: target)
        }
      }
    }

    private enum Status: String, Encodable {
      case unavailable, observed
      case ancestorLimit = "ancestor-limit"
      case wrongWindow = "wrong-window"
      case invalidGeometryOrWindow = "invalid-geometry-or-window"
      case admissionChanged = "admission-changed"
    }

    private enum Role: String, Encodable { case none, window, control, scroll, cell, view }

    private struct Facts: Encodable {
      let app: Int
      let scene: Int
      let key: Bool
      let hidden: Bool
      let hitPresent: Bool
      let hitRole: Role
      let hitFrame: [Double]
      let hitHidden: Bool
      let hitAlpha: Double
      let hitInteraction: Bool
      let controlKnown: Bool
      let controlEnabled: Bool
      let hitAncestors: Int
      let anchorAncestors: Int
      let hiddenAncestors: Int
      let disabledAncestors: Int
      let sharedAncestor: Bool
      let sharedHitDepth: Int
      let sameCellKnown: Bool
      let sameCell: Bool
    }

    private struct Record: Encodable {
      let schema: Int
      let marker: String
      let layout: String
      let uptime: Double
      let status: Status
      let queryPerformed: Bool
      let frame: [Double]
      let screenFrame: [Double]
      let windowFrame: [Double]
      let scale: Double
      let facts: Facts?
    }

    private static func rectangle(_ frame: CGRect) -> [Double] {
      [frame.minX, frame.minY, frame.width, frame.height].map(Double.init)
    }

    private static func ancestors(_ view: UIView?) -> (views: [UIView], capped: Bool) {
      var result: [UIView] = []
      var next = view
      while let view = next, result.count < 16 {
        result.append(view)
        next = view.superview
      }
      return (result, next != nil)
    }

    private static func role(_ view: UIView?) -> Role {
      guard let view else { return .none }
      return switch view {
      case is UIWindow: .window
      case is UIControl: .control
      case is UIScrollView: .scroll
      case is UICollectionViewCell, is UITableViewCell: .cell
      default: .view
      }
    }

    private static func sample(_ anchor: Anchor, layout: Layout) {
      let time = ProcessInfo.processInfo.systemUptime
      guard time.isFinite, encodedBytes < maximumBytes else { return }
      var status = Status.unavailable
      var queryPerformed = false
      var frame: [Double] = []
      var screenFrame: [Double] = []
      var windowFrame: [Double] = []
      var scale = 0.0
      var facts: Facts?
      if anchor.layout == layout, anchor.current(), let window = anchor.window {
        let measured = anchor.convert(anchor.bounds, to: window)
        frame = rectangle(measured)
        screenFrame = rectangle(window.convert(measured, to: nil as UIWindow?))
        windowFrame = rectangle(window.convert(window.bounds, to: nil as UIWindow?))
        scale = Double(window.screen.scale)
        let finite = (frame + screenFrame + windowFrame + [scale]).allSatisfy(\.isFinite)
        if finite, !measured.isEmpty, window.bounds.contains(measured),
          window.isKeyWindow, !window.isHidden,
          window.windowScene?.activationState == .foregroundActive
        {
          // Public query only: overridden hitTest/pointInside code may still have observer effects.
          let hit = window.hitTest(CGPoint(x: measured.midX, y: measured.midY), with: nil)
          queryPerformed = true
          let hitChain = ancestors(hit)
          let anchorChain = ancestors(anchor)
          if anchor.layout != layout || !anchor.current() || anchor.window !== window {
            status = .admissionChanged
          } else if hitChain.capped || anchorChain.capped {
            status = .ancestorLimit
          } else if hit == nil || hit?.window === window {
            status = .observed
            let cell = anchorChain.views.first {
              $0 is UICollectionViewCell || $0 is UITableViewCell
            }
            let shared = hitChain.views.firstIndex { candidate in
              anchorChain.views.contains { $0 === candidate }
            }
            facts = Facts(
              app: UIApplication.shared.applicationState.rawValue,
              scene: window.windowScene?.activationState.rawValue ?? -2,
              key: window.isKeyWindow, hidden: window.isHidden,
              hitPresent: hit != nil, hitRole: role(hit),
              hitFrame: hit.map { rectangle($0.convert($0.bounds, to: window)) } ?? [],
              hitHidden: hit?.isHidden ?? false, hitAlpha: Double(hit?.alpha ?? 0),
              hitInteraction: hit?.isUserInteractionEnabled ?? false,
              controlKnown: hit is UIControl,
              controlEnabled: (hit as? UIControl)?.isEnabled ?? false,
              hitAncestors: hitChain.views.count, anchorAncestors: anchorChain.views.count,
              hiddenAncestors: hitChain.views.filter(\.isHidden).count,
              disabledAncestors: hitChain.views.filter { !$0.isUserInteractionEnabled }.count,
              sharedAncestor: shared != nil, sharedHitDepth: shared ?? -1,
              sameCellKnown: cell != nil,
              sameCell: cell.map { cell in hitChain.views.contains { $0 === cell } } ?? false)
          } else {
            status = .wrongWindow
          }
        } else {
          status = .invalidGeometryOrWindow
          if !finite {
            frame = []
            screenFrame = []
            windowFrame = []
            scale = 0
          }
        }
      }
      let record = Record(
        schema: 1, marker: marker, layout: layout.rawValue, uptime: time, status: status,
        queryPerformed: queryPerformed,
        frame: frame, screenFrame: screenFrame, windowFrame: windowFrame, scale: scale, facts: facts
      )
      // One immutable checkpoint per layout, after the query and outside layout callbacks.
      guard let data = try? JSONEncoder().encode(record),
        data.count <= maximumBytes - encodedBytes
      else { return }
      encodedBytes += data.count
      do {
        let directory = try FileManager.default.url(
          for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("FileVersionsHitOwner", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(
          to: directory.appendingPathComponent(layout.rawValue + ".json"), options: .atomic)
      } catch {
        // Missing evidence fails the isolated helper. Never retry or change app behavior.
      }
    }
  }
#endif
