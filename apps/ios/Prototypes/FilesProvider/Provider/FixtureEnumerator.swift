import FileProvider
import Foundation

final class FixtureEnumerator: NSObject, NSFileProviderEnumerator {
  private let lifetime = FixtureLifetime()
  private let domainLifetime: FixtureLifetime
  private let nodes: [FixtureNode]
  private let anchor: NSFileProviderSyncAnchor

  init(
    container: NSFileProviderItemIdentifier, nodes: [FixtureNode],
    domainLifetime: FixtureLifetime
  ) {
    self.nodes = nodes
    self.domainLifetime = domainLifetime
    anchor = NSFileProviderSyncAnchor(Data("snapshot:1:\(container.rawValue)".utf8))
  }

  func invalidate() {
    lifetime.invalidate()
  }

  func enumerateItems(
    for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage
  ) {
    guard active else {
      observer.finishEnumeratingWithError(fixtureError(.providerDomainTemporarilyUnavailable))
      return
    }
    guard page.rawValue == NSFileProviderPage.initialPageSortedByName as Data
      || page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data
    else {
      observer.finishEnumeratingWithError(fixtureError(.pageExpired))
      return
    }
    observer.didEnumerate(nodes.map(FixtureItem.init))
    observer.finishEnumerating(upTo: nil)
  }

  func enumerateChanges(
    for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor
  ) {
    guard active else {
      observer.finishEnumeratingWithError(fixtureError(.providerDomainTemporarilyUnavailable))
      return
    }
    guard syncAnchor == anchor else {
      observer.finishEnumeratingWithError(fixtureError(.syncAnchorExpired))
      return
    }
    observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
  }

  func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
    completionHandler(active ? anchor : nil)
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
