/// Read-only hints based on server checksums. A hint cannot authorize a file mutation.
public struct CloudDuplicateReport: Sendable {
  public let groups: [[CloudItem]]
  public let skipped: Int

  private static let algorithms = ["SHA-256", "SHA-1", "MD5"]
  private typealias VerifiedFile = (item: CloudItem, checksums: [String: String])

  /// Candidates are distinct, ordinary files from size buckets with at least two files.
  /// Only checksums verified against the corresponding candidate version belong in `checksums`.
  static func compare(candidates: [CloudItem], checksums: [String: [String: String]]) throws
    -> CloudDuplicateReport
  {
    try Task.checkCancellation()
    var bySize: [Int64: [VerifiedFile]] = [:]
    var skipped = 0
    for item in candidates {
      try Task.checkCancellation()
      guard let size = item.size, let digests = checksums[item.id], !digests.isEmpty else {
        skipped += 1
        continue
      }
      bySize[size, default: []].append((item, digests))
    }

    var groups: [[CloudItem]] = []
    for (_, files) in bySize.sorted(by: { $0.key > $1.key }) where files.count > 1 {
      let (matches, incomparable) = try compareSameSize(files)
      groups.append(contentsOf: matches)
      skipped += incomparable
    }
    try Task.checkCancellation()
    return CloudDuplicateReport(groups: groups, skipped: skipped)
  }

  private static func compareSameSize(_ files: [VerifiedFile]) throws -> (
    groups: [[CloudItem]], skipped: Int
  ) {
    var sharedAlgorithms: Set<String> = []
    var possibleGroups: [[CloudItem]] = []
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
          possibleGroups.append(group.map(\.item))
        }
      }
    }

    var shown: Set<String> = []
    var groups: [[CloudItem]] = []
    // Stable sorting keeps the algorithm and encounter order when group counts tie.
    for group in possibleGroups.sorted(by: { $0.count > $1.count }) {
      try Task.checkCancellation()
      let ids = group.map(\.id)
      if shown.isDisjoint(with: ids) {
        shown.formUnion(ids)
        groups.append(group)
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
