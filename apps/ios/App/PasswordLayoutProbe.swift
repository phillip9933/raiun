import SwiftUI

extension View {
  @ViewBuilder
  func passwordProbeFrame(_ name: String, enabled: Bool) -> some View {
    #if DEBUG
      if enabled {
        background {
          GeometryReader { proxy in
            Color.clear.preference(
              key: PasswordProbeFrames.self,
              value: [
                name: PasswordProbeMeasurement(
                  frame: proxy.frame(in: .global), safeArea: proxy.safeAreaInsets)
              ])
          }.accessibilityHidden(true).allowsHitTesting(false)
        }
      } else {
        self
      }
    #else
      self
    #endif
  }

  @ViewBuilder
  func passwordLayoutProbe(enabled: Bool) -> some View {
    #if DEBUG
      if enabled { modifier(PasswordLayoutProbeModifier()) } else { self }
    #else
      self
    #endif
  }
}

#if DEBUG
  import Combine
  import Foundation
  import Synchronization
  import UIKit

  // DEV-LIMIT(IOS-012): Passive measurements on the explicit paired synthetic route only.
  private struct PasswordProbeMeasurement: Equatable, Sendable {
    let frame: CGRect
    let safeArea: EdgeInsets
  }

  private struct PasswordProbeFrames: PreferenceKey {
    static let defaultValue: [String: PasswordProbeMeasurement] = [:]
    static func reduce(
      value: inout [String: PasswordProbeMeasurement],
      nextValue: () -> [String: PasswordProbeMeasurement]
    ) {
      value.merge(nextValue(), uniquingKeysWith: { _, newest in newest })
    }
  }

  private struct PasswordLayoutProbeModifier: ViewModifier {
    func body(content: Content) -> some View {
      content
        .background {
          PasswordNativeScrollProbe().accessibilityHidden(true).allowsHitTesting(false)
        }
        .onPreferenceChange(PasswordProbeFrames.self) { measurements in
          let observed = ProcessInfo.processInfo.systemUptime
          PasswordProbeDelivery.offer(measurements, observed: observed)
        }
        .onAppear { PasswordLayoutTrace.shared.record(.appeared) }
        .onDisappear { PasswordLayoutTrace.shared.record(.disappeared) }
        .onReceive(
          Publishers.MergeMany(
            [
              UIResponder.keyboardWillChangeFrameNotification,
              UIResponder.keyboardDidChangeFrameNotification,
              UIResponder.keyboardWillHideNotification,
              UIResponder.keyboardDidHideNotification,
            ].map { NotificationCenter.default.publisher(for: $0) })
        ) { notification in
          PasswordLayoutTrace.shared.keyboard(notification)
        }
    }
  }

  /// A process admits at most 256 layout deliveries, including queued callbacks.
  /// This bound applies before creating a Task, independently of the trace event cap.
  private enum PasswordProbeDelivery {
    private struct State: Sendable {
      var remaining = 256
      var previous: [String: PasswordProbeMeasurement]?
    }
    private static let state = Mutex(State())
    static var exhausted: Bool { state.withLock { $0.remaining == 0 } }

    static func offer(_ measurements: [String: PasswordProbeMeasurement], observed: Double) {
      let admitted = state.withLock { value in
        guard value.remaining > 0, value.previous != measurements else { return false }
        value.previous = measurements
        value.remaining -= 1
        return true
      }
      guard admitted else { return }
      Task { @MainActor in
        PasswordLayoutTrace.shared.update(measurements, observed: observed)
      }
    }
  }

  /// Stores numeric geometry and fixed event names, never view or credential contents.
  @MainActor
  final class PasswordLayoutTrace {
    static let shared = PasswordLayoutTrace()
    enum Reason: String {
      case appeared, disappeared, layoutChanged, focusChanged, scrollRequested, scrollReturned
      case viewportScrollRequested
      case keyboardWillChange, keyboardDidChange, keyboardWillHide, keyboardDidHide
    }
    private struct Keyboard: Encodable {
      let beginScreen: [Double]?
      let endScreen: [Double]?
      let endScene: [Double]?
      let duration: Double?
      let curve: Int?
      let local: Bool?
    }
    private struct Event: Encodable {
      let sequence: Int
      let observedUptime: Double
      let recordedUptime: Double
      let reason: Reason.RawValue
      let focus: Int
      let viewport: [Double]?
      let frames: [String: [Double]]
      let safeAreas: [String: [Double]]
      let keyboard: Keyboard?
      let nativeScroll: PasswordNativeScrollSample
    }
    private struct Snapshot: Encodable {
      let marker = "RaiunPasswordLayoutProbe-v2"
      let schema = 2
      let synthetic = true
      let maximumEvents = 256
      let atEventLimit: Bool
      let layoutDeliveryLimitReached: Bool
      let checkpoint: Reason.RawValue
      let persistedAtUptime: Double
      let trailingLayoutMayBeMissing = true
      let events: [Event]
    }
    private var events: [Event] = []
    private var frames: [String: [Double]] = [:]
    private var safeAreas: [String: [Double]] = [:]
    private var focus = 0
    private var lastKeyboard: Keyboard?
    private var storageLimitReached = false
    private weak var nativeSource: (any PasswordNativeScrollSource)?
    private static let parts: Set<String> = [
      "form", "reader", "labelRow", "passwordRow", "passwordField", "keyboardDone",
    ]

    fileprivate func update(
      _ measurements: [String: PasswordProbeMeasurement], observed: Double
    ) {
      guard events.count < 256, !storageLimitReached else { return }
      var nextFrames: [String: [Double]] = [:]
      var nextInsets: [String: [Double]] = [:]
      for (name, measurement) in measurements where Self.parts.contains(name) {
        if let frame = Self.coordinates(measurement.frame) { nextFrames[name] = frame }
        let inset = measurement.safeArea
        let values = [
          Double(inset.top), Double(inset.leading), Double(inset.bottom), Double(inset.trailing),
        ]
        if values.allSatisfy(\.isFinite) { nextInsets[name] = values }
      }
      guard nextFrames != frames || nextInsets != safeAreas else { return }
      frames = nextFrames
      safeAreas = nextInsets
      record(.layoutChanged, observed: observed)
    }

    func focusChanged(_ value: Int) {
      guard (0...2).contains(value) else { return }
      focus = value
      record(.focusChanged)
    }

    fileprivate func keyboard(_ notification: Notification) {
      let reason: Reason
      switch notification.name {
      case UIResponder.keyboardWillChangeFrameNotification: reason = .keyboardWillChange
      case UIResponder.keyboardDidChangeFrameNotification: reason = .keyboardDidChange
      case UIResponder.keyboardWillHideNotification: reason = .keyboardWillHide
      case UIResponder.keyboardDidHideNotification: reason = .keyboardDidHide
      default: return
      }
      let info = notification.userInfo
      let begin = (info?[UIResponder.keyboardFrameBeginUserInfoKey] as? NSValue)?.cgRectValue
      let end = (info?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
      let scene = activeScene()
      let converted = end.flatMap { frame in
        scene.map { $0.coordinateSpace.convert(frame, from: $0.screen.coordinateSpace) }
      }
      let duration = (info?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?
        .doubleValue
      lastKeyboard = Keyboard(
        beginScreen: begin.flatMap(Self.coordinates), endScreen: end.flatMap(Self.coordinates),
        endScene: converted.flatMap(Self.coordinates),
        duration: duration.flatMap { $0.isFinite ? $0 : nil },
        curve: (info?[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.intValue,
        local: (info?[UIResponder.keyboardIsLocalUserInfoKey] as? NSNumber)?.boolValue)
      record(reason)
    }

    func record(_ reason: Reason, observed: Double? = nil) {
      let now = ProcessInfo.processInfo.systemUptime
      if events.count < 256, !storageLimitReached {
        events.append(
          Event(
            sequence: events.count, observedUptime: observed ?? now, recordedUptime: now,
            reason: reason.rawValue, focus: focus,
            viewport: activeScene().flatMap { Self.coordinates($0.coordinateSpace.bounds) },
            frames: frames, safeAreas: safeAreas, keyboard: lastKeyboard,
            nativeScroll: nativeSource?.nativeScrollSample() ?? .init(.unavailable)))
      }
      // Layout callbacks only update bounded memory. A later semantic checkpoint
      // includes preceding layout events; no timer or layout-driven write is used.
      guard reason != .layoutChanged else { return }
      persist(checkpoint: reason, uptime: now)
    }

    func registerNativeSource(_ source: any PasswordNativeScrollSource) {
      nativeSource = source
    }

    func removeNativeSource(_ source: any PasswordNativeScrollSource) {
      if nativeSource === source { nativeSource = nil }
    }

    private func persist(checkpoint: Reason, uptime: Double) {
      do {
        var data = try snapshot(checkpoint: checkpoint, uptime: uptime)
        while data.count > 256 * 1_024, !events.isEmpty {
          events.removeLast()
          storageLimitReached = true
          data = try snapshot(checkpoint: checkpoint, uptime: uptime)
        }
        guard data.count <= 256 * 1_024,
          let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return }
        try data.write(
          to: cache.appendingPathComponent("PasswordLayoutProbe.json"), options: .atomic)
      } catch { print("RaiunPasswordLayoutProbe: write-failed") }
    }

    private func snapshot(checkpoint: Reason, uptime: Double) throws -> Data {
      try JSONEncoder().encode(
        Snapshot(
          atEventLimit: storageLimitReached || events.count == 256,
          layoutDeliveryLimitReached: PasswordProbeDelivery.exhausted,
          checkpoint: checkpoint.rawValue, persistedAtUptime: uptime, events: events))
    }

    private func activeScene() -> UIWindowScene? {
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      return scenes.first { $0.activationState == .foregroundActive }
    }

    private static func coordinates(_ frame: CGRect) -> [Double]? {
      let values = [
        Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height),
      ]
      return values.allSatisfy(\.isFinite) ? values : nil
    }
  }
#endif
