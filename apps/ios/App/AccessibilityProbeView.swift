#if DEBUG
  import Combine
  import Foundation
  import SwiftUI
  import UIKit

  // DEV-LIMIT(IOS-005): Opt-in synthetic references; absent from Release.
  struct AccessibilityProbeView: View {
    enum Mode: String {
      case plain, navigation, tabs

      static var requested: Mode? {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--ui-testing"),
          let index = arguments.firstIndex(of: "--ui-accessibility-probe"),
          arguments.indices.contains(index + 1)
        else { return nil }
        return Mode(rawValue: arguments[index + 1])
      }
    }

    let mode: Mode
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var trace: AccessibilityProbeTrace

    init(mode: Mode) {
      self.mode = mode
      _trace = State(initialValue: AccessibilityProbeTrace(mode: mode))
    }

    var body: some View {
      reference
        .task { trace.record(reason: "appeared", dynamicTypeSize: dynamicTypeSize) }
        .onChange(of: dynamicTypeSize) { _, value in
          trace.record(reason: "swiftui-category-changed", dynamicTypeSize: value)
        }
        .onReceive(
          NotificationCenter.default.publisher(for: UIContentSizeCategory.didChangeNotification)
        ) { _ in
          trace.record(reason: "uikit-category-notification", dynamicTypeSize: dynamicTypeSize)
        }
        .onReceive(
          NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
        ) { _ in
          trace.record(reason: "became-active", dynamicTypeSize: dynamicTypeSize)
        }
    }

    @ViewBuilder private var reference: some View {
      switch mode {
      case .plain:
        content
      case .navigation:
        NavigationStack { content.navigationTitle("Reference") }
      case .tabs:
        TabView {
          NavigationStack { content.navigationTitle("Reference") }
            .tabItem { Label("Files", systemImage: "folder") }
          Text("Offline reference").font(.body)
            .tabItem { Label("Offline", systemImage: "arrow.down.circle") }
          Text("Transfers reference").font(.body)
            .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
          Text("Settings reference").font(.body)
            .tabItem { Label("Settings", systemImage: "gearshape") }
        }
      }
    }

    private var content: some View {
      VStack(alignment: .leading, spacing: 16) {
        Text("Accessibility reference body")
          .font(.body).accessibilityIdentifier("accessibility.probe.body")
        Text("Accessibility reference caption")
          .font(.caption).accessibilityIdentifier("accessibility.probe.caption")
      }
      .padding()
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(Color(.systemBackground))
    }
  }

  /// Keep metrics outside the accessibility tree so diagnostics do not change
  /// the text or accessibility properties of the controls under test.
  @MainActor
  private final class AccessibilityProbeTrace {
    private struct Event: Encodable {
      let sequence: Int
      let reason: String
      let swiftUIDynamicType: String
      let sceneContentSizeCategory: String
      let activeSceneCount: Int
      let bodyPoints: Double
      let captionPoints: Double
      let largeTitlePoints: Double
    }

    private struct Snapshot: Encodable {
      let schema = 1
      let synthetic = true
      let mode: String
      let maximumEvents: Int
      let atEventLimit: Bool
      let events: [Event]
    }

    private let mode: AccessibilityProbeView.Mode
    private let maximumEvents = 32
    private var events: [Event] = []

    init(mode: AccessibilityProbeView.Mode) { self.mode = mode }

    func record(reason: String, dynamicTypeSize: DynamicTypeSize) {
      guard events.count < maximumEvents else { return }
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      let activeScenes = scenes.filter { $0.activationState == .foregroundActive }
      let traits = (activeScenes.first ?? scenes.first)?.traitCollection
      let event = Event(
        sequence: events.count, reason: reason,
        swiftUIDynamicType: String(describing: dynamicTypeSize),
        sceneContentSizeCategory: traits?.preferredContentSizeCategory.rawValue ?? "unavailable",
        activeSceneCount: activeScenes.count,
        bodyPoints: Double(
          UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).pointSize),
        captionPoints: Double(
          UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).pointSize),
        largeTitlePoints: Double(
          UIFont.preferredFont(forTextStyle: .largeTitle, compatibleWith: traits).pointSize))
      events.append(event)
      do {
        let snapshot = Snapshot(
          mode: mode.rawValue, maximumEvents: maximumEvents,
          atEventLimit: events.count == maximumEvents, events: events)
        let encoded = try JSONEncoder().encode(snapshot)
        guard encoded.count <= 64 * 1_024,
          let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else {
          print("RaiunAccessibilityProbe: trace-storage-unavailable")
          return
        }
        let directory = caches.appendingPathComponent("AccessibilityProbes", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoded.write(
          to: directory.appendingPathComponent(mode.rawValue + ".json"), options: .atomic)
        // Contains only controlled category names, font sizes and sequence metadata.
        let line = try JSONEncoder().encode(event)
        print("RaiunAccessibilityProbe \(mode.rawValue): \(String(decoding: line, as: UTF8.self))")
      } catch {
        print("RaiunAccessibilityProbe: trace-write-failed")
      }
    }
  }
#endif
