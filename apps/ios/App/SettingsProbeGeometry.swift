import SwiftUI

extension View {
  @ViewBuilder
  func settingsProbeGeometry(_ name: String) -> some View {
    #if DEBUG
      modifier(SettingsProbeGeometryModifier(name: name))
    #else
      self
    #endif
  }
}

#if DEBUG
  import Foundation
  import UIKit

  // DEV-LIMIT(IOS-005): Measurements require an explicit Settings probe route.
  private struct SettingsProbeGeometryEnabled: EnvironmentKey {
    static let defaultValue = false
  }

  extension EnvironmentValues {
    var settingsProbeGeometryEnabled: Bool {
      get { self[SettingsProbeGeometryEnabled.self] }
      set { self[SettingsProbeGeometryEnabled.self] = newValue }
    }
  }

  struct SettingsProbeFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
      value.merge(nextValue(), uniquingKeysWith: { _, newest in newest })
    }
  }

  private struct SettingsProbeGeometryModifier: ViewModifier {
    let name: String
    @Environment(\.settingsProbeGeometryEnabled) private var enabled

    func body(content: Content) -> some View {
      content.background {
        if enabled {
          GeometryReader { proxy in
            Color.clear.preference(
              key: SettingsProbeFrames.self, value: [name: proxy.frame(in: .global)])
          }
          .accessibilityHidden(true).allowsHitTesting(false)
        }
      }
    }
  }

  /// Observes actual layout without adding text/identifiers to the audited tree.
  /// Names are fixed synthetic field names; user/account contents are never logged.
  @MainActor
  final class SettingsProbeGeometryTrace {
    private struct Event: Encodable {
      let sequence: Int
      let reason: String
      let swiftUIDynamicType: String
      let sceneContentSizeCategory: String
      let viewport: [Double]
      let frames: [String: [Double]]
    }
    private struct Snapshot: Encodable {
      let schema = 1
      let synthetic = true
      let mode: String
      let maximumEvents = 256
      let atEventLimit: Bool
      let events: [Event]
    }
    private let mode: String
    private var events: [Event] = []
    private var frames: [String: CGRect] = [:]

    init(mode: String) { self.mode = mode }

    func update(_ frames: [String: CGRect], dynamicTypeSize: DynamicTypeSize) {
      guard self.frames != frames else { return }
      self.frames = frames
      record(reason: "named-layout-changed", dynamicTypeSize: dynamicTypeSize)
    }

    func record(reason: String, dynamicTypeSize: DynamicTypeSize) {
      guard events.count < 256 else { return }
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
      let event = Event(
        sequence: events.count, reason: reason,
        swiftUIDynamicType: String(describing: dynamicTypeSize),
        sceneContentSizeCategory: scene?.traitCollection.preferredContentSizeCategory.rawValue
          ?? "unavailable",
        viewport: Self.coordinates(scene?.coordinateSpace.bounds ?? .zero),
        frames: frames.mapValues(Self.coordinates))
      events.append(event)
      do {
        let data = try JSONEncoder().encode(
          Snapshot(
            mode: mode, atEventLimit: events.count == 256, events: events))
        guard data.count <= 256 * 1_024,
          let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return }
        let directory = caches.appendingPathComponent("SettingsSectionGeometry", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent(mode + ".json"), options: .atomic)
      } catch { print("RaiunSettingsProbe: geometry-write-failed") }
    }

    private static func coordinates(_ frame: CGRect) -> [Double] {
      [Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height)]
    }
  }
#endif
