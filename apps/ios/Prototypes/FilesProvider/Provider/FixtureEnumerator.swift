import FileProvider
import Foundation
import OSLog

enum FixtureActivation {
  private static let log = Logger(
    subsystem: "local.raiun.rehearsal.files.dec09", category: "synthetic-activation")

  static func scope(of container: NSFileProviderItemIdentifier) -> String {
    switch container {
    case .rootContainer: "root"
    case .workingSet: "working-set"
    case .trashContainer: "trash"
    case FixtureNode.folder.identifier: "sample-folder"
    default: "other"
    }
  }

  static func record(_ event: String) {
    // Callers supply fixed stage names and the five synthetic container classes above.
    log.notice("FILES_ACTIVATION_PROVIDER_V1 \(event, privacy: .public)")
  }
}

final class FixtureEnumerator: NSObject, NSFileProviderEnumerator {
  private let lifetime = FixtureLifetime()
  private let domainLifetime: FixtureLifetime
  private let nodes: [FixtureNode]
  private let anchor: NSFileProviderSyncAnchor
  private let scope: String

  init(
    container: NSFileProviderItemIdentifier, nodes: [FixtureNode],
    domainLifetime: FixtureLifetime
  ) {
    self.nodes = nodes
    self.domainLifetime = domainLifetime
    scope = FixtureActivation.scope(of: container)
    anchor = NSFileProviderSyncAnchor(Data("snapshot:1:\(container.rawValue)".utf8))
  }

  func invalidate() {
    lifetime.invalidate()
    FixtureActivation.record("enumerator-invalidated-\(scope)")
  }

  func enumerateItems(
    for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage
  ) {
    FixtureActivation.record("items-entered-\(scope)")
    guard active else {
      FixtureActivation.record("items-inactive-\(scope)")
      observer.finishEnumeratingWithError(fixtureError(.providerDomainTemporarilyUnavailable))
      return
    }
    guard page.rawValue == NSFileProviderPage.initialPageSortedByName as Data
      || page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data
    else {
      FixtureActivation.record("items-page-rejected-\(scope)")
      observer.finishEnumeratingWithError(fixtureError(.pageExpired))
      return
    }
    observer.didEnumerate(nodes.map(FixtureItem.init))
    FixtureActivation.record("items-batch-\(scope)-\(nodes.count)")
    observer.finishEnumerating(upTo: nil)
    FixtureActivation.record("items-finished-\(scope)")
    #if RAIUN_FIXTURE_ROOT_SENTINEL
    if scope == "root", nodes == [.folder, .rootSentinel] {
      FixtureActivation.record("root-sentinel-and-sample-folder-submitted")
    }
    #endif
  }

  func enumerateChanges(
    for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor
  ) {
    FixtureActivation.record("changes-entered-\(scope)")
    guard active else {
      FixtureActivation.record("changes-inactive-\(scope)")
      observer.finishEnumeratingWithError(fixtureError(.providerDomainTemporarilyUnavailable))
      return
    }
    guard syncAnchor == anchor else {
      FixtureActivation.record("changes-anchor-rejected-\(scope)")
      observer.finishEnumeratingWithError(fixtureError(.syncAnchorExpired))
      return
    }
    observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
    FixtureActivation.record("changes-finished-\(scope)")
  }

  func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
    let isActive = active
    let stage = isActive ? "anchor-returned" : "anchor-unavailable"
    FixtureActivation.record("\(stage)-\(scope)")
    completionHandler(isActive ? anchor : nil)
  }

  private var active: Bool { lifetime.active && domainLifetime.active }
}

final class FixtureLifetime: @unchecked Sendable {
  private let lock = NSLock()
  private var valid = true

  var active: Bool { lock.withLock { valid } }

  func invalidate() {
    lock.withLock { valid = false }
  }
}
