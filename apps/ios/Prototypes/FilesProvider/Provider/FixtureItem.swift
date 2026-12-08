import FileProvider
import Foundation
import UniformTypeIdentifiers

enum FixtureNode: CaseIterable, Equatable {
  case root
  case folder
  case document

  static let payload = Data("Raiun File Provider synthetic rehearsal.\n".utf8)
  static let date = Date(timeIntervalSince1970: 1_796_774_400)

  var identifier: NSFileProviderItemIdentifier {
    switch self {
    case .root: .rootContainer
    case .folder: NSFileProviderItemIdentifier("fixture-folder-v1")
    case .document: NSFileProviderItemIdentifier("fixture-document-v1")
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
    }
  }

  var children: [Self] {
    switch self {
    case .root: [.folder]
    case .folder: [.document]
    case .document: []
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
  var contentType: UTType { node == .document ? .utf8PlainText : .folder }
  var capabilities: NSFileProviderItemCapabilities {
    node == .document ? [.allowsReading] : [.allowsReading, .allowsContentEnumerating]
  }
  var fileSystemFlags: NSFileProviderFileSystemFlags {
    node == .document ? [.userReadable] : [.userReadable, .userExecutable]
  }
  var documentSize: NSNumber? {
    node == .document ? NSNumber(value: FixtureNode.payload.count) : nil
  }
  var childItemCount: NSNumber? {
    node == .document ? nil : NSNumber(value: node.children.count)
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
