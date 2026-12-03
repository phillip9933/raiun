import SwiftUI

extension View {
  @ViewBuilder
  func publicLinkDraftProbe(
    matches: (name: Bool, password: Bool, passwordIsEmpty: Bool)?
  ) -> some View {
    #if DEBUG
      if let matches {
        modifier(
          PublicLinkDraftProbeModifier(
            comparison: PublicLinkDraftComparison(
              nameMatchesExpected: matches.name, passwordMatchesExpected: matches.password,
              passwordIsEmpty: matches.passwordIsEmpty)))
      } else {
        self
      }
    #else
      self
    #endif
  }
}

#if DEBUG
  import Foundation

  // DEV-LIMIT(IOS-012): Only fixed-fixture comparison bits enter this observer.
  struct PublicLinkDraftComparison: Encodable, Equatable {
    let nameMatchesExpected: Bool
    let passwordMatchesExpected: Bool
    let passwordIsEmpty: Bool
  }

  private struct PublicLinkDraftProbeModifier: ViewModifier {
    let comparison: PublicLinkDraftComparison

    func body(content: Content) -> some View {
      content
        .onAppear { PublicLinkDraftTrace.shared.record(.appeared, comparison: comparison) }
        .onChange(of: comparison) { _, value in
          PublicLinkDraftTrace.shared.record(.bindingComparisonChanged, comparison: value)
        }
    }
  }

  @MainActor
  final class PublicLinkDraftTrace {
    static let shared = PublicLinkDraftTrace()
    enum Stage: String, Hashable {
      case appeared, bindingComparisonChanged, nameSubmitted, passwordSubmitted
      case createRequested, draftPrepared
    }
    private struct Event: Encodable {
      let stage: String
      let comparison: PublicLinkDraftComparison
    }
    private struct Snapshot: Encodable {
      let schema = 2
      let marker = "RaiunPublicLinkDraftProbe-v1"
      let synthetic = true
      let maximumEvents = 32
      let atEventLimit: Bool
      let events: [Event]
    }
    private var events: [Event] = []
    private var previous: [Stage: PublicLinkDraftComparison] = [:]
    private let destination: URL?

    init(destination: URL? = nil) {
      self.destination =
        destination
        ?? FileManager.default.urls(
          for: .cachesDirectory, in: .userDomainMask
        ).first?
        .appendingPathComponent("PublicLinkDraftProbe.json")
    }

    func record(_ stage: Stage, comparison: PublicLinkDraftComparison) {
      guard events.count < 32, previous[stage] != comparison, let destination else { return }
      previous[stage] = comparison
      events.append(Event(stage: stage.rawValue, comparison: comparison))
      do {
        let data = try JSONEncoder().encode(
          Snapshot(atEventLimit: events.count == 32, events: events))
        guard data.count <= 16_384 else { return }
        try data.write(to: destination, options: .atomic)
      } catch { print("RaiunPublicLinkDraftProbe: write-failed") }
    }
  }
#endif
