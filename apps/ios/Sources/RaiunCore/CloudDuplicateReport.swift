import Foundation

/// Read-only hints based on server checksums. A hint cannot authorize a file mutation.
public struct CloudDuplicateReport: Sendable {
  public struct Match: Sendable {
    public let algorithm: String
    public let files: [CloudItem]
  }
  public let matches: [Match]
  public var groups: [[CloudItem]] { matches.map(\.files) }
  public let skipped: Int

  private static let algorithms = ["SHA-256", "SHA-1", "MD5"]
  private typealias VerifiedFile = (item: CloudItem, checksums: [String: String])

  /// Candidates are distinct, ordinary files from size buckets with at least two files.
  /// Only checksums verified against the corresponding candidate version belong in `checksums`.
  static func compare(candidates: [CloudItem], checksums: [Data: [String: String]]) throws
    -> CloudDuplicateReport
  {
    try Task.checkCancellation()
    var bySize: [Int64: [VerifiedFile]] = [:]
    var skipped = 0
    for item in candidates {
      try Task.checkCancellation()
      if item.size == 0 { continue }
      guard let size = item.size, size > 0,
        let digests = checksums[Data(item.id.utf8)], !digests.isEmpty
      else {
        skipped += 1
        continue
      }
      bySize[size, default: []].append((item, digests))
    }

    var groups: [Match] = []
    for (_, files) in bySize.sorted(by: { $0.key > $1.key }) where files.count > 1 {
      let (matches, incomparable) = try compareSameSize(files)
      groups.append(contentsOf: matches)
      skipped += incomparable
    }
    try Task.checkCancellation()
    return CloudDuplicateReport(matches: groups, skipped: skipped)
  }

  private static func compareSameSize(_ files: [VerifiedFile]) throws -> (
    groups: [Match], skipped: Int
  ) {
    var sharedAlgorithms: Set<String> = []
    var shown = Set<Data>()
    var groups: [Match] = []
    // Stronger evidence gets first choice. Never expand an established
    // group with weaker evidence or discard an independent remaining pair.
    for algorithm in algorithms {
      var byDigest: [String: [VerifiedFile]] = [:]
      var digestOrder: [String] = []
      var offered = 0
      for file in files {
        try Task.checkCancellation()
        guard let digest = file.checksums[algorithm] else { continue }
        offered += 1
        if byDigest[digest] == nil { digestOrder.append(digest) }
        byDigest[digest, default: []].append(file)
      }
      if offered > 1 { sharedAlgorithms.insert(algorithm) }
      for digest in digestOrder {
        try Task.checkCancellation()
        if let group = byDigest[digest], group.count > 1, try agrees(group) {
          let remaining = group.map(\.item).filter { !shown.contains(Data($0.id.utf8)) }
          if remaining.count > 1 {
            shown.formUnion(remaining.map { Data($0.id.utf8) })
            groups.append(Match(algorithm: algorithm, files: remaining))
          }
        }
      }
    }

    let skipped = files.count { sharedAlgorithms.isDisjoint(with: $0.checksums.keys) }
    return (groups, skipped)
  }

  private static func agrees(_ files: [VerifiedFile]) throws -> Bool {
    var agreed: [String: String] = [:]
    for file in files {
      try Task.checkCancellation()
      for (algorithm, digest) in file.checksums {
        if let previous = agreed[algorithm], previous != digest { return false }
        agreed[algorithm] = digest
      }
    }
    return true
  }
}
