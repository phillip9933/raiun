import Foundation
import SwiftUI

enum SettingsGeometryScreen: String {
  case settings = "settingsFull"
  case appearance = "settingsAppearanceFull"
}

extension View {
  @ViewBuilder
  func settingsProbeGeometry(_ name: String) -> some View {
    #if DEBUG
      modifier(SettingsProbeGeometryModifier(name: name))
    #else
      self
    #endif
  }

  @ViewBuilder
  func settingsFullProbeGeometry(
    enabled: Bool, screen: SettingsGeometryScreen = .settings
  ) -> some View {
    #if DEBUG
      modifier(SettingsFullProbeGeometryModifier(enabled: enabled, screen: screen))
    #else
      self
    #endif
  }
}

extension AppStore {
  var recordsSyntheticSettingsGeometry: Bool {
    #if DEBUG
      isUITest && ProcessInfo.processInfo.arguments.contains("--ui-testing")
        && accounts == [UITestFiles.account]
    #else
      false
    #endif
  }
}

#if DEBUG
  import UIKit

  // DEV-LIMIT(IOS-005): Measurements require an explicit synthetic Debug route.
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

  /// The ordinary synthetic Settings journeys keep their actual Form/navigation.
  /// Only transparent backgrounds observe the layout; no node, text or scrolling
  /// is added to the audited interface.
  private struct SettingsFullProbeGeometryModifier: ViewModifier {
    let enabled: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var trace: SettingsProbeGeometryTrace

    @MainActor init(enabled: Bool, screen: SettingsGeometryScreen) {
      self.enabled = enabled
      _trace = State(wrappedValue: SettingsProbeGeometryTrace(mode: screen.rawValue))
    }

    func body(content: Content) -> some View {
      content
        .settingsProbeGeometry("Settings form")
        .environment(\.settingsProbeGeometryEnabled, enabled)
        .onPreferenceChange(SettingsProbeFrames.self) { [trace, dynamicTypeSize, enabled] frames in
          guard enabled else { return }
          Task { @MainActor in trace.update(frames, dynamicTypeSize: dynamicTypeSize) }
        }
        .onAppear {
          guard enabled else { return }
          trace.record(reason: "appeared", dynamicTypeSize: dynamicTypeSize)
        }
        .onChange(of: dynamicTypeSize) { _, value in
          guard enabled else { return }
          trace.record(reason: "swiftui-category-changed", dynamicTypeSize: value)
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
      let metrics: [String: Double]?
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
    private var metrics: [String: Double] = [:]
    private var storageLimitReached = false

    init(mode: String) { self.mode = mode }

    func update(
      _ frames: [String: CGRect], dynamicTypeSize: DynamicTypeSize,
      metrics: [String: Double] = [:]
    ) {
      guard self.frames != frames || self.metrics != metrics else { return }
      self.frames = frames
      record(reason: "named-layout-changed", dynamicTypeSize: dynamicTypeSize, metrics: metrics)
    }

    func record(
      reason: String, dynamicTypeSize: DynamicTypeSize, metrics: [String: Double] = [:]
    ) {
      guard events.count < 256, !storageLimitReached else { return }
      self.metrics = metrics
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
      let event = Event(
        sequence: events.count, reason: reason,
        swiftUIDynamicType: String(describing: dynamicTypeSize),
        sceneContentSizeCategory: scene?.traitCollection.preferredContentSizeCategory.rawValue
          ?? "unavailable",
        viewport: Self.coordinates(scene?.coordinateSpace.bounds ?? .zero),
        frames: frames.mapValues(Self.coordinates), metrics: metrics.isEmpty ? nil : metrics)
      events.append(event)
      do {
        var data = try snapshotData()
        if data.count > 256 * 1_024 {
          events.removeLast()
          storageLimitReached = true
          data = try snapshotData()
        }
        guard data.count <= 256 * 1_024,
          let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return }
        let directory = caches.appendingPathComponent("SettingsSectionGeometry", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent(mode + ".json"), options: .atomic)
      } catch { print("RaiunSettingsProbe: geometry-write-failed") }
    }

    private func snapshotData() throws -> Data {
      try JSONEncoder().encode(
        Snapshot(
          mode: mode, atEventLimit: storageLimitReached || events.count == 256, events: events))
    }

    private static func coordinates(_ frame: CGRect) -> [Double] {
      [Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height)]
    }
  }
#endif
