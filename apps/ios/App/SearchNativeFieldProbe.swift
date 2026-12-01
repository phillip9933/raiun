import SwiftUI

extension View {
  @ViewBuilder
  func searchNativeFieldProbe(enabled: Bool) -> some View {
    #if DEBUG
      if enabled { modifier(SearchNativeFieldProbeModifier()) } else { self }
    #else
      self
    #endif
  }
}

#if DEBUG
  import Combine
  import UIKit

  // DEV-LIMIT(IOS-005): Explicit, paired synthetic Search diagnostic only.
  private struct SearchNativeFieldProbeModifier: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var trace = SearchNativeFieldTrace()

    func body(content: Content) -> some View {
      content.background {
        SearchNativeFieldAnchor(trace: trace, category: String(describing: dynamicTypeSize))
          .accessibilityHidden(true).allowsHitTesting(false)
      }
      .onReceive(
        NotificationCenter.default.publisher(for: UIContentSizeCategory.didChangeNotification)
      ) { _ in trace.checkpoint(.contentSizeNotification) }
      .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification))
      {
        _ in trace.checkpoint(.keyboardHidden)
      }
      .onDisappear { trace.checkpoint(.disappeared) }
    }
  }

  private struct SearchNativeFieldAnchor: UIViewRepresentable {
    let trace: SearchNativeFieldTrace
    let category: String

    func makeUIView(context: Context) -> Anchor {
      let view = Anchor()
      view.isUserInteractionEnabled = false
      view.accessibilityElementsHidden = true
      view.trace = trace
      trace.anchor = view
      return view
    }

    func updateUIView(_ view: Anchor, context: Context) {
      trace.swiftUICategory = category
      trace.capture(.swiftUIUpdate)
    }

    final class Anchor: UIView {
      weak var trace: SearchNativeFieldTrace?

      override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { trace?.checkpoint(.attached) }
      }

      override func layoutSubviews() {
        super.layoutSubviews()
        trace?.capture(.layout)
      }
    }
  }

  @MainActor
  final class SearchNativeFieldTrace {
    enum Reason: String {
      case attached
      case layout
      case swiftUIUpdate
      case contentSizeNotification
      case keyboardHidden
      case disappeared
    }
    struct Sample: Encodable, Equatable {
      let status: String
      let swiftUICategory: String
      var fieldCategory: String?
      var windowCategory: String?
      var bounds: [Double]?
      var windowFrame: [Double]?
      var intrinsicSize: [Double]?
      var fontMetrics: [Double]?
      var adjustsFont: Bool?
    }
    private struct Event: Encodable {
      let sequence: Int
      let uptime: Double
      let reason: String
      let sample: Sample
    }
    private struct Snapshot: Encodable {
      let schema = 1
      let synthetic = true
      let mode = "searchNativeField"
      let maximumEvents = 128
      let maximumWrites = 32
      let trailingLayoutMayBeMissing = true
      let atEventLimit: Bool
      let atWriteLimit: Bool
      let checkpoint: String
      let events: [Event]
    }
    weak var anchor: UIView?
    var swiftUICategory = "unavailable"
    private var events: [Event] = []
    private var writes = 0
    private var flushedCount = -1
    private let destination: URL?

    init(destination: URL? = nil) {
      self.destination =
        destination
        ?? FileManager.default.urls(
          for: .cachesDirectory, in: .userDomainMask
        ).first?
        .appendingPathComponent("SearchNativeFieldGeometry", isDirectory: true)
        .appendingPathComponent("searchNativeField.json")
    }

    /// Use the nearest bounded common ancestor of the diagnostic anchor and an
    /// identifier-bound field. Never fall back to a sibling or a private type.
    static func resolve(_ anchor: UIView) -> (status: String, field: UITextField?) {
      guard anchor.window != nil else { return ("unavailable", nil) }
      var boundary = anchor.superview
      for _ in 0..<8 {
        guard let container = boundary, !(container is UIWindow) else { break }
        var pending = [container]
        var visited = 0
        var matches: [UITextField] = []
        while let view = pending.popLast() {
          visited += 1
          guard visited <= 256 else { return ("scan-limit", nil) }
          if let field = view as? UITextField, field.window === anchor.window {
            var ancestor: UIView? = field
            var identified = false
            var visible = true
            while let node = ancestor {
              identified = identified || node.accessibilityIdentifier == "search.account.query"
              visible = visible && !node.isHidden && node.alpha > 0
              if node === container { break }
              ancestor = node.superview
            }
            if identified && visible { matches.append(field) }
          }
          guard visited + pending.count + view.subviews.count <= 256 else {
            return ("scan-limit", nil)
          }
          pending.append(contentsOf: view.subviews)
        }
        if matches.count > 1 { return ("ambiguous", nil) }
        if let field = matches.first { return ("matched", field) }
        boundary = container.superview
      }
      return ("unavailable", nil)
    }

    func capture(_ reason: Reason) {
      // Synchronous MainActor reads only; no Task, forced layout or per-layout IO.
      guard events.count < 128 else { return }
      let resolution = anchor.map(Self.resolve) ?? (status: "unavailable", field: nil)
      var sample = Sample(status: resolution.status, swiftUICategory: swiftUICategory)
      if let field = resolution.field, let window = field.window {
        sample.fieldCategory = Self.category(field.traitCollection.preferredContentSizeCategory)
        sample.windowCategory = Self.category(window.traitCollection.preferredContentSizeCategory)
        sample.bounds = Self.coordinates(field.bounds)
        sample.windowFrame = Self.coordinates(field.convert(field.bounds, to: window))
        let intrinsic = field.intrinsicContentSize
        sample.intrinsicSize = [Double(intrinsic.width), Double(intrinsic.height)]
        if let font = field.font {
          sample.fontMetrics = [
            font.pointSize, font.lineHeight, font.ascender, font.descender, font.leading,
          ].map { Double($0) }
        }
        sample.adjustsFont = field.adjustsFontForContentSizeCategory
      }
      let numbers = [sample.bounds, sample.windowFrame, sample.intrinsicSize, sample.fontMetrics]
        .compactMap { $0 }.flatMap { $0 }
      if !numbers.allSatisfy(\.isFinite) {
        sample = Sample(status: "nonfinite-metrics", swiftUICategory: swiftUICategory)
      }
      let uptime = ProcessInfo.processInfo.systemUptime
      guard uptime.isFinite else { return }
      if let last = events.last, last.sample == sample,
        last.reason == reason.rawValue || reason == .layout || reason == .swiftUIUpdate
      {
        return
      }
      events.append(
        Event(
          sequence: events.count, uptime: uptime,
          reason: reason.rawValue, sample: sample))
    }

    func checkpoint(_ reason: Reason) {
      capture(reason)
      guard writes < 32, flushedCount != events.count, let destination else { return }
      writes += 1
      do {
        let data = try JSONEncoder().encode(
          Snapshot(
            atEventLimit: events.count == 128, atWriteLimit: writes == 32,
            checkpoint: reason.rawValue, events: events))
        guard data.count <= 128 * 1_024 else { return }
        try FileManager.default.createDirectory(
          at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        flushedCount = events.count
      } catch { print("RaiunSearchNativeFieldProbe: write-failed") }
    }

    private static func coordinates(_ frame: CGRect) -> [Double] {
      [Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height)]
    }

    private static func category(_ category: UIContentSizeCategory) -> String {
      switch category {
      case .extraSmall: "extraSmall"
      case .small: "small"
      case .medium: "medium"
      case .large: "large"
      case .extraLarge: "extraLarge"
      case .extraExtraLarge: "extraExtraLarge"
      case .extraExtraExtraLarge: "extraExtraExtraLarge"
      case .accessibilityMedium: "accessibilityMedium"
      case .accessibilityLarge: "accessibilityLarge"
      case .accessibilityExtraLarge: "accessibilityExtraLarge"
      case .accessibilityExtraExtraLarge: "accessibilityExtraExtraLarge"
      case .accessibilityExtraExtraExtraLarge: "accessibilityExtraExtraExtraLarge"
      default: "unavailable"
      }
    }
  }
#endif
