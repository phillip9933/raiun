import FileProvider
import Foundation
import OSLog

final class FixtureExtension: NSObject, NSFileProviderReplicatedExtension {
  private static let hydrationLog = Logger(
    subsystem: "local.raiun.rehearsal.files.dec09", category: "synthetic-hydration")

  private let domain: NSFileProviderDomain
  private let lifetime = FixtureLifetime()

  required init(domain: NSFileProviderDomain) {
    self.domain = domain
    super.init()
    FixtureActivation.record(
      domain.identifier == FixtureDomain.identifier ? "init-fixture-domain" : "init-other-domain")
    #if RAIUN_FIXTURE_GROUP_PROBE
    if domain.identifier == FixtureDomain.identifier {
      FixtureActivation.record("document-group-provider-\(FixtureDomain.documentGroupAvailability)")
    }
    #endif
  }

  func invalidate() {
    lifetime.invalidate()
    FixtureActivation.record("invalidated")
  }

  func item(
    for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
    completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
  ) -> Progress {
    let progress = Progress(totalUnitCount: 1)
    let root = identifier == .rootContainer
    if root { FixtureActivation.record("root-item-requested") }
    do {
      try requireDomain()
      guard let node = FixtureNode.lookup(identifier) else {
        throw fixtureError(.noSuchItem)
      }
      progress.completedUnitCount = 1
      completionHandler(FixtureItem(node), nil)
      if root { FixtureActivation.record("root-item-returned") }
    } catch {
      completionHandler(nil, error)
      if root { FixtureActivation.record("root-item-rejected") }
    }
    return progress
  }

  func enumerator(
    for container: NSFileProviderItemIdentifier, request: NSFileProviderRequest
  ) throws -> NSFileProviderEnumerator {
    let scope = FixtureActivation.scope(of: container)
    FixtureActivation.record("enumerator-requested-\(scope)")
    do {
      try requireDomain()
      let nodes: [FixtureNode]
      if container == .workingSet {
        nodes = FixtureNode.root.children + [.document]
      } else if container == .trashContainer {
        nodes = []
      } else if let node = FixtureNode.lookup(container), node.isFolder {
        nodes = node.children
      } else {
        throw fixtureError(.noSuchItem)
      }
      let enumerator = FixtureEnumerator(
        container: container, nodes: nodes, domainLifetime: lifetime)
      FixtureActivation.record("enumerator-returned-\(scope)")
      return enumerator
    } catch {
      FixtureActivation.record("enumerator-rejected-\(scope)")
      throw error
    }
  }

  func fetchContents(
    for identifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
    request: NSFileProviderRequest,
    completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
  ) -> Progress {
    let node = FixtureNode.lookup(identifier)
    let payload = node?.filePayload
    let progress = Progress(totalUnitCount: Int64(payload?.count ?? FixtureNode.payload.count))
    DispatchQueue.global(qos: .userInitiated).async {
      var staged: URL?
      do {
        try self.requireDomain()
        guard let node, let payload else { throw fixtureError(.noSuchItem) }
        if node == .document { Self.hydrationLog.notice("FIXTURE_FETCH_ENTERED_V1") }
        #if RAIUN_FIXTURE_ROOT_SENTINEL
        if node == .rootSentinel {
          Self.hydrationLog.notice("FILES_ROOT_HYDRATION_PROVIDER_V1 fetch-entered")
        }
        #endif
        let item = FixtureItem(node)
        if let version = requestedVersion {
          guard version.contentVersion == item.itemVersion.contentVersion,
                version.metadataVersion == item.itemVersion.metadataVersion
          else {
            throw fixtureError(.noSuchItem)
          }
        }
        try Self.requireProgress(progress)
        guard let manager = NSFileProviderManager(for: self.domain) else {
          throw fixtureError(.providerDomainTemporarilyUnavailable)
        }
        let url = try manager.temporaryDirectoryURL()
          .appendingPathComponent("raiun-fixture-\(UUID().uuidString)")
        staged = url
        try payload.write(to: url, options: [.atomic, .completeFileProtection])
        try Self.verifyStagedBytes(at: url, expected: payload)
        try Self.requireProgress(progress)
        try self.requireDomain()
        if node == .document { Self.hydrationLog.notice("FIXTURE_STAGED_BYTES_MATCHED_V1") }
        #if RAIUN_FIXTURE_ROOT_SENTINEL
        if node == .rootSentinel {
          Self.hydrationLog.notice("FILES_ROOT_HYDRATION_PROVIDER_V1 staged-exact-bytes")
        }
        #endif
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

  private static func verifyStagedBytes(at url: URL, expected: Data) throws {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var read = Data()
    while read.count <= expected.count {
      guard let bytes = try file.read(upToCount: expected.count + 1 - read.count), !bytes.isEmpty
      else { break }
      read.append(bytes)
    }
    guard read == expected else { throw CocoaError(.fileReadCorruptFile) }
  }

  private static func requireProgress(_ progress: Progress) throws {
    guard !progress.isCancelled else { throw CocoaError(.userCancelled) }
  }
}
