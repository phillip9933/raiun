import SwiftUI

extension View {
  @ViewBuilder
  func searchFullProbeGeometry(enabled: Bool, queryLineMinimum: CGFloat) -> some View {
    #if DEBUG
      modifier(
        SearchFullProbeGeometryModifier(enabled: enabled, queryLineMinimum: queryLineMinimum))
    #else
      self
    #endif
  }
}

#if DEBUG
  import Combine
  import UIKit

  // DEV-LIMIT(IOS-005): Passive measurements only on the paired synthetic Search route.
  private struct SearchFullProbeGeometryModifier: ViewModifier {
    let enabled: Bool
    let queryLineMinimum: CGFloat
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var trace = SettingsProbeGeometryTrace(mode: "searchFull")
    @State private var contentFrame: CGRect?
    @State private var rowFrames: [String: CGRect] = [:]

    private var metrics: [String: Double] {
      ["queryLineMinimum": Double(queryLineMinimum)]
    }

    func body(content: Content) -> some View {
      content
        .environment(\.settingsProbeGeometryEnabled, enabled)
        .onGeometryChange(for: CGRect?.self) { [enabled] geometry in
          enabled ? geometry.frame(in: .global) : nil
        } action: { frame in
          contentFrame = frame
          updateFrames()
        }
        .onPreferenceChange(SettingsProbeFrames.self) {
          frames in
          Task { @MainActor in
            rowFrames = frames
            updateFrames()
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

    private func updateFrames() {
      guard enabled else { return }
      var frames = rowFrames
      if let contentFrame {
        frames["Search content"] = contentFrame
        frames["Search results list"] = contentFrame
      }
      trace.update(frames, dynamicTypeSize: dynamicTypeSize, metrics: metrics)
    }
  }
#endif
