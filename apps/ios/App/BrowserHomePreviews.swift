import Foundation
import RaiunCore

struct BrowserHomePreview: Identifiable, Equatable {
  let id: FavoriteKey
  let name: String
  let isFolder: Bool

  struct Candidate {
    let accountID: String
    let spaceID: String
    let resourceID: String
    let url: URL
    let name: String
    let expectedRoot: URL?
    let contentType: String?

    init(
      accountID: String, spaceID: String, resourceID: String, url: URL, name: String,
      expectedRoot: URL? = nil, contentType: String? = nil
    ) {
      self.accountID = accountID
      self.spaceID = spaceID
      self.resourceID = resourceID
      self.url = url
      self.name = name
      self.expectedRoot = expectedRoot
      self.contentType = contentType
    }

    init(recent: RecentFileLocator) {
      self.init(
        accountID: recent.accountID, spaceID: recent.spaceID, resourceID: recent.resourceID,
        url: recent.url, name: recent.name)
    }

    init(favorite: FavoriteRow) {
      let locator = favorite.locator
      self.init(
        accountID: locator.accountID, spaceID: locator.space.id, resourceID: locator.resourceID,
        url: locator.url, name: favorite.title, expectedRoot: locator.space.davRoot,
        contentType: locator.sortMetadata?.contentType)
    }
  }

  /// Convert only ordinary, currently scoped locators to names. The locators
  /// never become Home actions or requests, and Home never opens a cache itself.
  static func admitted(
    _ candidates: some Sequence<Candidate>, account: CloudAccount, spaces: [CloudSpace],
    display: BrowserFileDisplay
  ) -> [Self] {
    let client = OpenCloudClient(account: account)
    let spacesByID = Dictionary(grouping: spaces) { Data($0.id.utf8) }
    var previews: [Self] = []
    var seen = Set<FavoriteKey>()
    for candidate in candidates {
      guard display.includes(name: candidate.name),
        candidate.accountID.utf8.elementsEqual(account.id.utf8),
        let matches = spacesByID[Data(candidate.spaceID.utf8)], matches.count == 1,
        let space = matches.first, candidateIsOrdinary(candidate, in: space, client: client)
      else { continue }
      let id = FavoriteKey(spaceID: space.id, resourceID: candidate.resourceID)
      guard seen.insert(id).inserted else { continue }
      let isFolder = candidate.url.hasDirectoryPath
      previews.append(
        Self(id: id, name: display.name(candidate.name, isFolder: isFolder), isFolder: isFolder))
      if previews.count == 3 { break }
    }
    return previews
  }

  private static func candidateIsOrdinary(
    _ candidate: Candidate, in space: CloudSpace, client: OpenCloudClient
  ) -> Bool {
    let url = candidate.url
    guard
      candidate.contentType?.caseInsensitiveCompare("application/vnd.opencloud.vault")
        != .orderedSame,
      candidate.expectedRoot?.absoluteString.utf8.elementsEqual(space.davRoot.absoluteString.utf8)
        != false,
      candidate.name.utf8.elementsEqual(url.lastPathComponent.utf8),
      let rebuilt = try? client.childURL(
        name: candidate.name, parent: url.deletingLastPathComponent(), in: space)
    else { return false }
    // Check the exact original URL as well as its parent and decoded name.
    // A collection's trailing slash is the only permitted difference.
    let original = url.hasDirectoryPath ? String(url.absoluteString.dropLast()) : url.absoluteString
    return original.utf8.elementsEqual(rebuilt.absoluteString.utf8)
  }
}
