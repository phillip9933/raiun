import SwiftUI

#if DEBUG
  import UIKit
  // DEV-LIMIT(IOS-028): geometry is provided only by the synthetic dock probe.
  enum RaiunDockRowBoundary: Equatable, Sendable {
    case unrestricted
    case measuring
    case measured(top: CGFloat, height: CGFloat)

    var clearance: CGFloat {
      guard case .measured(_, let height) = self else { return 0 }
      return height
    }

    func reserving(_ height: CGFloat) -> Self {
      guard case .measured(let top, let current) = self else { return self }
      return .measured(top: top - height, height: current + height)
    }

    func includes(_ frame: CGRect) -> Bool {
      switch self {
      case .unrestricted: true
      case .measuring: false
      case .measured(let top, _): top.isFinite && !frame.isEmpty && frame.maxY <= top
      }
    }
  }

  private struct RaiunDockRowBoundaryKey: EnvironmentKey {
    static let defaultValue: RaiunDockRowBoundary = .unrestricted
  }

  extension EnvironmentValues {
    var raiunDockRowBoundary: RaiunDockRowBoundary {
      get { self[RaiunDockRowBoundaryKey.self] }
      set { self[RaiunDockRowBoundaryKey.self] = newValue }
    }
  }

  private struct RaiunDockRowAdmission: ViewModifier {
    @Environment(\.raiunDockRowBoundary) private var boundary
    @State private var measurement: Measurement?

    private struct Measurement: Equatable, Sendable {
      let boundary: RaiunDockRowBoundary
      let available: Bool
    }

    func body(content: Content) -> some View {
      let boundary = boundary
      if boundary == .unrestricted {
        content
      } else {
        let available = measurement == Measurement(boundary: boundary, available: true)
        content
          .background {
            RaiunDockRowGeometryProbe(boundary: boundary, needsMeasurement: measurement == nil) {
              measuredBoundary, frame in
              measurement = Measurement(
                boundary: measuredBoundary, available: measuredBoundary.includes(frame))
            }
          }
          .onDisappear { measurement = nil }
          .allowsHitTesting(available)
          .accessibilityHidden(!available)
      }
    }
  }

  // A UIKit-backed List can scroll its hosting cells without invalidating SwiftUI
  // geometry. Sample the attached row view in window coordinates during that
  // motion; never use an admission computed at the row's previous position.
  private struct RaiunDockRowGeometryProbe: UIViewRepresentable {
    let boundary: RaiunDockRowBoundary
    let needsMeasurement: Bool
    let measured: (RaiunDockRowBoundary, CGRect) -> Void

    func makeUIView(context: Context) -> RaiunDockRowProbeView {
      let view = RaiunDockRowProbeView()
      view.isUserInteractionEnabled = false
      view.isAccessibilityElement = false
      view.accessibilityElementsHidden = true
      return view
    }

    func updateUIView(_ view: RaiunDockRowProbeView, context: Context) {
      view.boundary = boundary
      view.measured = measured
      if needsMeasurement { view.invalidateMeasurement() }
    }

    static func dismantleUIView(_ view: RaiunDockRowProbeView, coordinator: ()) {
      view.stop()
      view.measured = nil
    }
  }

  private final class RaiunDockRowProbeView: UIView {
    var boundary = RaiunDockRowBoundary.measuring
    var measured: ((RaiunDockRowBoundary, CGRect) -> Void)?
    private var displayLink: CADisplayLink?
    private var lastBoundary: RaiunDockRowBoundary?
    private var lastIncluded: Bool?
    private lazy var tickTarget = RaiunDockRowTickTarget(owner: self)

    override func didMoveToWindow() {
      super.didMoveToWindow()
      stop()
      guard window != nil else { return }
      invalidateMeasurement()
      let link = CADisplayLink(target: tickTarget, selector: #selector(RaiunDockRowTickTarget.tick))
      link.add(to: .main, forMode: .common)
      displayLink = link
    }

    func stop() {
      displayLink?.invalidate()
      displayLink = nil
    }

    func invalidateMeasurement() {
      lastBoundary = nil
      lastIncluded = nil
    }

    func sample() {
      guard window != nil else { return }
      let frame = convert(bounds, to: nil)
      let included = boundary.includes(frame)
      guard lastBoundary != boundary || lastIncluded != included else { return }
      lastBoundary = boundary
      lastIncluded = included
      measured?(boundary, frame)
    }
  }

  @MainActor private final class RaiunDockRowTickTarget: NSObject {
    weak var owner: RaiunDockRowProbeView?

    init(owner: RaiunDockRowProbeView) {
      self.owner = owner
    }

    @objc func tick() {
      owner?.sample()
    }
  }

#endif

extension View {
  @ViewBuilder func raiunDockScrollClearance() -> some View {
    #if DEBUG
      modifier(RaiunDockScrollClearance())
    #else
      self
    #endif
  }

  @ViewBuilder func raiunAdmitDockRow() -> some View {
    #if DEBUG
      modifier(RaiunDockRowAdmission())
    #else
      self
    #endif
  }
}

#if DEBUG
  private struct RaiunDockScrollClearance: ViewModifier {
    @Environment(\.raiunDockRowBoundary) private var boundary

    @ViewBuilder func body(content: Content) -> some View {
      if boundary.clearance > 0 {
        content.contentMargins(.bottom, boundary.clearance, for: .scrollContent)
      } else {
        content
      }
    }
  }
#endif
