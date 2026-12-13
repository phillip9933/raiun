import Foundation

/// Confined to a single comparison. No server digests survive the request.
final class CloudDuplicateReview {
  let candidates: [CloudItem]
  private var pending: [Data: CloudItem]
  private var evidence: [Data: [String: String]] = [:]

  init(_ files: [CloudItem], folder: URL, space: CloudSpace, policy: EndpointPolicy) throws {
    guard space.isPersonal == true || space.isProject == true else {
      throw OrdinaryPlacementError.unverifiedMetadata
    }
    guard files.count <= 2_048 else { throw CloudError.responseTooLarge }
    try policy.resource(folder, in: space.davRoot)
    var ids = Set<Data>()
    var names = Set<Data>()
    var counts: [Int64: Int] = [:]
    for item in files {
      try Task.checkCancellation()
      try policy.resource(item.url, in: space.davRoot, allowRoot: false)
      try EndpointPolicy.validateName(item.name)
      guard !item.isFolder, !item.isEncryptedBoundary, let size = item.size, size >= 0,
        !item.id.isEmpty, ids.insert(Data(item.id.utf8)).inserted,
        names.insert(Data(item.name.utf8)).inserted,
        item.name.utf8.elementsEqual(item.url.lastPathComponent.utf8),
        EncryptedRootMetadata.sameCollection(item.url.deletingLastPathComponent(), folder)
      else { throw CloudError.invalidResponse }
      if size > 0 { counts[size, default: 0] += 1 }
    }
    candidates = files.filter { item in item.size.map { counts[$0, default: 0] > 1 } == true }
    pending = Dictionary(uniqueKeysWithValues: candidates.map { (Data($0.id.utf8), $0) })
  }

  func accept(_ current: CloudItem, checksums: [String: String]) throws {
    let id = Data(current.id.utf8)
    guard let original = pending.removeValue(forKey: id) else { return }
    guard current.id.utf8.elementsEqual(original.id.utf8), current.size == original.size,
      current.name.utf8.elementsEqual(original.name.utf8),
      current.url.absoluteString.utf8.elementsEqual(original.url.absoluteString.utf8),
      !current.isFolder, !current.isEncryptedBoundary
    else { throw CloudError.preconditionRequired }
    guard let version = try? OpenCloudClient.strongETag(original.etag) else { return }
    guard current.etag?.utf8.elementsEqual(version.utf8) == true else {
      throw CloudError.preconditionRequired
    }
    if !checksums.isEmpty { evidence[id] = checksums }
  }

  func report() throws -> CloudDuplicateReport {
    guard pending.isEmpty else { throw CloudError.preconditionRequired }
    return try CloudDuplicateReport.compare(candidates: candidates, checksums: evidence)
  }
}
