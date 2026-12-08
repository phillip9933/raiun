import FileProvider
import Foundation

final class FixtureExtension: NSObject, NSFileProviderReplicatedExtension {
  private let domain: NSFileProviderDomain
  private let lifetime = FixtureLifetime()

  required init(domain: NSFileProviderDomain) {
    self.domain = domain
    super.init()
  }

  func invalidate() {
    lifetime.invalidate()
  }

  func item(
    for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
    completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
  ) -> Progress {
    let progress = Progress(totalUnitCount: 1)
    do {
      try requireDomain()
      guard let node = FixtureNode.lookup(identifier) else {
        throw fixtureError(.noSuchItem)
      }
      progress.completedUnitCount = 1
      completionHandler(FixtureItem(node), nil)
    } catch {
      completionHandler(nil, error)
    }
    return progress
  }

  func enumerator(
    for container: NSFileProviderItemIdentifier, request: NSFileProviderRequest
  ) throws -> NSFileProviderEnumerator {
    try requireDomain()
    let nodes: [FixtureNode]
    if container == .workingSet {
      nodes = [.folder, .document]
    } else if container == .trashContainer {
      nodes = []
    } else if let node = FixtureNode.lookup(container), node != .document {
      nodes = node.children
    } else {
      throw fixtureError(.noSuchItem)
    }
    return FixtureEnumerator(container: container, nodes: nodes, domainLifetime: lifetime)
  }

  func fetchContents(
    for identifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
    request: NSFileProviderRequest,
    completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
  ) -> Progress {
    let progress = Progress(totalUnitCount: Int64(FixtureNode.payload.count))
    DispatchQueue.global(qos: .userInitiated).async {
      var staged: URL?
      do {
        try self.requireDomain()
        guard identifier == FixtureNode.document.identifier else {
          throw fixtureError(.noSuchItem)
        }
        let item = FixtureItem(.document)
        if let version = requestedVersion {
          guard version.contentVersion == item.itemVersion.contentVersion,
                version.metadataVersion == item.itemVersion.metadataVersion
          else {
            throw fixtureError(.versionNoLongerAvailable)
          }
        }
        try Self.requireProgress(progress)
        guard let manager = NSFileProviderManager(for: self.domain) else {
          throw fixtureError(.providerDomainTemporarilyUnavailable)
        }
        let url = try manager.temporaryDirectoryURL()
          .appendingPathComponent("raiun-fixture-\(UUID().uuidString)")
        staged = url
        try FixtureNode.payload.write(to: url, options: [.atomic, .completeFileProtection])
        try Self.requireProgress(progress)
        try self.requireDomain()
        progress.completedUnitCount = progress.totalUnitCount
        // File Provider takes control of this copy on successful completion.
        completionHandler(url, item, nil)
      } catch {
        if let staged { try? FileManager.default.removeItem(at: staged) }
        completionHandler(nil, nil, error)
      }
    }
    return progress
  }

  func createItem(
    basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
    options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
  ) -> Progress {
    completionHandler(nil, fields, false, readOnlyError)
    return Progress(totalUnitCount: 1)
  }

  func modifyItem(
    _ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
    changedFields: NSFileProviderItemFields, contents newContents: URL?,
    options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
  ) -> Progress {
    completionHandler(nil, changedFields, false, readOnlyError)
    return Progress(totalUnitCount: 1)
  }

  func deleteItem(
    identifier: NSFileProviderItemIdentifier, baseVersion: NSFileProviderItemVersion,
    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
    completionHandler: @escaping (Error?) -> Void
  ) -> Progress {
    completionHandler(readOnlyError)
    return Progress(totalUnitCount: 1)
  }

  private var readOnlyError: CocoaError { CocoaError(.fileWriteNoPermission) }

  private func requireDomain() throws {
    guard domain.identifier == FixtureDomain.identifier else {
      throw fixtureError(.noSuchItem)
    }
    guard lifetime.active else {
      throw fixtureError(.providerDomainTemporarilyUnavailable)
    }
  }

  private static func requireProgress(_ progress: Progress) throws {
    guard !progress.isCancelled else { throw CocoaError(.userCancelled) }
  }
}
