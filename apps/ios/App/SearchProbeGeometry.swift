import SwiftUI

extension View {
  @ViewBuilder
  func searchFullProbeGeometry(enabled: Bool, queryLineMinimum: CGFloat) -> some View {
    #if DEBUG
      if enabled && !SearchProbeComparison.recordsGeometry {
        // Do not install callbacks or initialize the trace in the off comparison.
        self.environment(\.settingsProbeGeometryEnabled, false)
      } else {
        modifier(
          SearchFullProbeGeometryModifier(enabled: enabled, queryLineMinimum: queryLineMinimum))
      }
    #else
      self
    #endif
  }
}

#if DEBUG
  import Combine
  import UIKit

  // DEV-LIMIT(IOS-018): Only the admitted synthetic Search route consults this control.
  enum SearchProbeComparison {
    static let recordsGeometry: Bool = {
      let arguments = ProcessInfo.processInfo.arguments
      let flag = "--ui-search-probe-comparison"
      guard arguments.contains("--ui-testing"), arguments.contains("--ui-search-results"),
        arguments.filter({ $0 == flag }).count == 1,
        let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1)
      else { return true }
      // Missing, malformed or duplicate selection cannot turn collection off.
      return arguments[index + 1] != "off"
    }()
  }

  // DEV-LIMIT(IOS-005): Passive measurements only on the paired synthetic Search route.
  private struct SearchFullProbeGeometryModifier: ViewModifier {
    let enabled: Bool
    let queryLineMinimum: CGFloat
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var trace = SettingsProbeGeometryTrace(mode: "searchFull")

    private var metrics: [String: Double] {
      ["queryLineMinimum": Double(queryLineMinimum)]
    }

    func body(content: Content) -> some View {
      content
        .settingsProbeGeometry("Search content")
        .environment(\.settingsProbeGeometryEnabled, enabled)
        .onPreferenceChange(SettingsProbeFrames.self) {
          [trace, dynamicTypeSize, enabled, metrics] frames in
          guard enabled else { return }
          Task { @MainActor in
            trace.update(frames, dynamicTypeSize: dynamicTypeSize, metrics: metrics)
          }
        }
        .onAppear {
          guard enabled else { return }
          trace.record(reason: "appeared", dynamicTypeSize: dynamicTypeSize, metrics: metrics)
        }
        .onChange(of: dynamicTypeSize) { _, value in
          guard enabled else { return }
          trace.record(reason: "swiftui-category-changed", dynamicTypeSize: value, metrics: metrics)
        }
        .onChange(of: queryLineMinimum) { _, _ in
          guard enabled else { return }
          trace.record(
            reason: "scaled-query-minimum-changed", dynamicTypeSize: dynamicTypeSize,
            metrics: metrics)
        }
        .onReceive(
          NotificationCenter.default.publisher(for: UIContentSizeCategory.didChangeNotification)
        ) { _ in
          guard enabled else { return }
          trace.record(
            reason: "uikit-category-notification", dynamicTypeSize: dynamicTypeSize,
            metrics: metrics)
        }
    }
  }
#endif
