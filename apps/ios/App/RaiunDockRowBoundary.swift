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

  private struct RaiunDockRowObservation: Equatable {
    let boundary: RaiunDockRowBoundary
    let frame: CGRect
    var available: Bool { boundary.includes(frame) }
  }

  private struct RaiunDockRowObservationKey: EnvironmentKey {
    static let defaultValue: RaiunDockRowObservation? = nil
  }

  extension EnvironmentValues {
    fileprivate var raiunDockRowObservation: RaiunDockRowObservation? {
      get { self[RaiunDockRowObservationKey.self] }
      set { self[RaiunDockRowObservationKey.self] = newValue }
    }
  }

  private struct RaiunDockLeafAdmission: ViewModifier {
    let fixtureID: String
    let control: RaiunDockLeafControl
    @Environment(\.raiunDockRowBoundary) private var boundary
    @Environment(\.raiunDockRowObservation) private var observation

    @ViewBuilder func body(content: Content) -> some View {
      if boundary == .unrestricted {
        content
      } else {
        let available = observation?.boundary == boundary && observation?.available == true
        // Keep the rendered Button at the same structural identity. List can
        // retain its synthesized AX Button despite hidden leaf modifiers; replace
        // that representation explicitly while the control is covered.
        content
          .accessibilityRepresentation {
            if available {
              content
            } else {
              EmptyView()
            }
          }
          .accessibilityHidden(!available)
          .allowsHitTesting(available)
          .disabled(!available)
          .onChange(of: observation, initial: true) { _, observation in
            RaiunDockAdmissionTrace.record(
              fixtureID: fixtureID, control: control, boundary: boundary,
              observation: observation, available: available)
          }
      }
    }
  }

  // DEV-LIMIT(IOS-028): Fixed synthetic row indices and geometry only. No names,
  // URLs, account IDs, real item IDs, timestamps or credential data are recorded.
  @MainActor private enum RaiunDockAdmissionTrace {
    private struct Event: Codable, Equatable {
      let row: Int
      let control: String
      let boundary: String
      let top: Double?
      let sampledMaxY: Double?
      let hasMeasurement: Bool
      let admission: Bool
    }
    private static var events: [Event] = []
    private static let maximumEvents = 128

    static func record(
      fixtureID: String, control: RaiunDockLeafControl, boundary: RaiunDockRowBoundary,
      observation: RaiunDockRowObservation?, available: Bool
    ) {
      let arguments = ProcessInfo.processInfo.arguments
      guard arguments.contains("--ui-testing"), arguments.contains("--ui-dock-underlap-test"),
        events.count < maximumEvents,
        let row = (0..<24).first(where: {
          fixtureID == String(format: "dock-underlap-%02d", $0)
        })
      else { return }
      let state: String
      let top: Double?
      switch boundary {
      case .unrestricted:
        state = "unrestricted"
        top = nil
      case .measuring:
        state = "measuring"
        top = nil
      case .measured(let edge, _):
        state = "measured"
        top = finite(edge)
      }
      let event = Event(
        row: row, control: control.rawValue, boundary: state, top: top,
        sampledMaxY: observation.flatMap { finite($0.frame.maxY) },
        hasMeasurement: observation != nil, admission: available)
      guard events.last != event else { return }
      events.append(event)
      do {
        let snapshot = Snapshot(maximumEvents: maximumEvents, events: events)
        let encoded = try JSONEncoder().encode(snapshot)
        guard encoded.count <= 64 * 1_024,
          let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return }
        let fixture = arguments.contains("--ui-storm-transfers-test") ? "transfer" : "no-transfer"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoded.write(
          to: directory.appendingPathComponent("RaiunDockAdmissionTrace-\(fixture).json"),
          options: .atomic)
      } catch {
        print("RaiunDockAdmissionTrace: trace-write-failed")
      }
    }

    private struct Snapshot: Codable {
      let maximumEvents: Int
      let events: [Event]
    }

    private static func finite(_ value: CGFloat) -> Double? {
      value.isFinite && abs(value) <= 100_000 ? Double(value) : nil
    }
  }

  private struct RaiunDockRowAdmission: ViewModifier {
    @Environment(\.raiunDockRowBoundary) private var boundary
    @State private var measurement: Measurement?

    private typealias Measurement = RaiunDockRowObservation

    func body(content: Content) -> some View {
      let boundary = boundary
      if boundary == .unrestricted {
        content
      } else {
        let available = measurement?.boundary == boundary && measurement?.available == true
        content
          .environment(\.raiunDockRowObservation, measurement)
          .background {
            RaiunDockRowGeometryProbe(boundary: boundary, needsMeasurement: measurement == nil) {
              measuredBoundary, frame in
              measurement = Measurement(
                boundary: measuredBoundary, frame: frame)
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

enum RaiunDockLeafControl: String {
  case primary, actions
}

extension View {
  @ViewBuilder func raiunDockScrollClearance() -> some View {
    #if DEBUG
      modifier(RaiunDockScrollClearance())
    #else
      self
    #endif
  }

  @ViewBuilder func raiunAdmitDockLeaf(
    fixtureID: String, control: RaiunDockLeafControl
  ) -> some View {
    #if DEBUG
      modifier(RaiunDockLeafAdmission(fixtureID: fixtureID, control: control))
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
