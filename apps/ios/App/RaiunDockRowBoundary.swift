import SwiftUI

#if DEBUG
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
          .onGeometryChange(for: Measurement.self) { geometry in
            Measurement(
              boundary: boundary, available: boundary.includes(geometry.frame(in: .global)))
          } action: { measured in
            measurement = measured
          }
          .allowsHitTesting(available)
          .accessibilityHidden(!available)
      }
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
