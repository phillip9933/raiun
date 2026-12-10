import FileProvider
import Foundation
import UniformTypeIdentifiers

enum FixtureNode: CaseIterable, Equatable {
  case root
  case folder
  case document
  #if RAIUN_FIXTURE_ROOT_SENTINEL
  case rootSentinel
  #endif

  static let payload = Data("Raiun File Provider synthetic rehearsal.\n".utf8)
  static let date = Date(timeIntervalSince1970: 1_796_774_400)

  var identifier: NSFileProviderItemIdentifier {
    switch self {
    case .root: .rootContainer
    case .folder: NSFileProviderItemIdentifier("fixture-folder-v1")
    case .document: FixtureDomain.documentIdentifier
    #if RAIUN_FIXTURE_ROOT_SENTINEL
    case .rootSentinel: NSFileProviderItemIdentifier("fixture-root-sentinel-v1")
    #endif
    }
  }

  var parentIdentifier: NSFileProviderItemIdentifier {
    self == .document ? Self.folder.identifier : .rootContainer
  }

  var name: String {
    switch self {
    case .root: FixtureDomain.displayName
    case .folder: "Sample Folder"
    case .document: "Synthetic.txt"
    #if RAIUN_FIXTURE_ROOT_SENTINEL
    case .rootSentinel: "Raiun Root Sentinel.txt"
    #endif
    }
  }

  var children: [Self] {
    switch self {
    case .root: Self.rootChildren
    case .folder: [.document]
    case .document: []
    #if RAIUN_FIXTURE_ROOT_SENTINEL
    case .rootSentinel: []
    #endif
    }
  }

  private static var rootChildren: [Self] {
    #if RAIUN_FIXTURE_ROOT_SENTINEL
    [.folder, .rootSentinel]
    #else
    [.folder]
    #endif
  }

  var isFolder: Bool { self == .root || self == .folder }

  var filePayload: Data? {
    switch self {
    case .document: Self.payload
    case .root, .folder: nil
    #if RAIUN_FIXTURE_ROOT_SENTINEL
    case .rootSentinel: Data("Raiun synthetic root sentinel.\n".utf8)
    #endif
    }
  }

  static func lookup(_ identifier: NSFileProviderItemIdentifier) -> Self? {
    allCases.first { $0.identifier == identifier }
  }
}

final class FixtureItem: NSObject, NSFileProviderItemProtocol {
  let node: FixtureNode

  init(_ node: FixtureNode) {
    self.node = node
  }

  var itemIdentifier: NSFileProviderItemIdentifier { node.identifier }
  var parentItemIdentifier: NSFileProviderItemIdentifier { node.parentIdentifier }
  var filename: String { node.name }
  var contentType: UTType { node.isFolder ? .folder : .utf8PlainText }
  var capabilities: NSFileProviderItemCapabilities {
    node.isFolder ? [.allowsReading, .allowsContentEnumerating] : [.allowsReading]
  }
  var fileSystemFlags: NSFileProviderFileSystemFlags {
    node.isFolder ? [.userReadable, .userExecutable] : [.userReadable]
  }
  var documentSize: NSNumber? {
    node.filePayload.map { NSNumber(value: $0.count) }
  }
  var childItemCount: NSNumber? {
    node.isFolder ? NSNumber(value: node.children.count) : nil
  }
  var contentModificationDate: Date? { FixtureNode.date }
  var itemVersion: NSFileProviderItemVersion {
    let id = node.identifier.rawValue
    return NSFileProviderItemVersion(
      contentVersion: Data("\(id):content:1".utf8),
      metadataVersion: Data("\(id):metadata:1".utf8))
  }
}

func fixtureError(_ code: NSFileProviderError.Code) -> NSError {
  NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
}
