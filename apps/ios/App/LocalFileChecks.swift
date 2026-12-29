import CryptoKit
import Darwin
import Foundation
import RaiunCore

enum LocalFileChecks {
  enum Mode: Sendable {
    case duplicates
    case text(String)
    case textIncludingImages(String)

    func validated() throws -> Self {
      switch self {
      case .duplicates: self
      case .text(let raw): .text(try Self.validatedQuery(raw))
      case .textIncludingImages(let raw): .textIncludingImages(try Self.validatedQuery(raw))
      }
    }

    private static func validatedQuery(_ raw: String) throws -> String {
      let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !query.isEmpty, query.utf8.count <= 1_024, query.count <= 256 else {
        throw Failure.invalidQuery
      }
      return query
    }
  }

  enum Failure: Error, Equatable {
    case invalidQuery
  }

  struct Result: Sendable {
    let groups: [[CloudItem]]
    let skipped: Int
    let isLimited: Bool
  }

  struct Candidate: Sendable {
    let item: CloudItem
    let record: OfflineRecord
  }

  static let maximumCandidates = 128
  static let maximumDuplicateBytes: Int64 = 64 * 1_024 * 1_024
  private static let maximumTotalBytes: Int64 = 256 * 1_024 * 1_024
  private static let textExtensions: Set<String> = ["txt", "md", "markdown", "csv", "log"]

  static func run(
    _ mode: Mode, candidates: [Candidate], urls: [String: URL], isLimited: Bool,
    requireScope: @escaping @MainActor @Sendable () throws -> Void = {},
    requireCurrent: @escaping @MainActor @Sendable (Candidate) throws -> Void
  ) async throws -> Result {
    let mode = try mode.validated()
    var limited = isLimited || candidates.count > maximumCandidates
    let workItems = eligible(Array(candidates.prefix(maximumCandidates)), for: mode)
    var skipped = 0
    var remaining = maximumTotalBytes
    var matchingText: [CloudItem] = []
    var digests: [Data: [CloudItem]] = [:]
    var digestOrder: [Data] = []
    var recognitionBudget = LocalImageTextSearch.Budget()
    for (candidate, job) in workItems {
      try Task.checkCancellation()
      try await requireCurrent(candidate)
      guard let size = candidate.item.size, size >= 0 else {
        skipped += 1
        continue
      }
      guard size <= job.maximumBytes, size <= remaining else {
        skipped += 1
        limited = true
        continue
      }
      guard let url = urls[candidate.record.id] else {
        skipped += 1
        continue
      }
      let outcome: Outcome
      do {
        switch job {
        case .image: try recognitionBudget.reserve(bytes: size)
        case .pdf: try recognitionBudget.reserve(bytes: size, source: .pdf)
        case .text, .note, .digest: break
        }
        remaining -= size
        outcome = try await inspect(
          url, candidate: candidate, job: job, size: size, recognitionBudget: &recognitionBudget,
          requireScope: requireScope, requireCurrent: requireCurrent)
      } catch is CancellationError {
        throw CancellationError()
      } catch LocalImageTextSearch.Failure.limitReached {
        limited = true
        skipped += 1
        continue
      } catch {
        try Task.checkCancellation()
        skipped += 1
        continue
      }
      try Task.checkCancellation()
      try await requireCurrent(candidate)
      switch outcome {
      case .digest(let digest):
        if digests[digest] == nil { digestOrder.append(digest) }
        digests[digest, default: []].append(candidate.item)
      case .text(let matched):
        if matched { matchingText.append(candidate.item) }
      }
    }
    try Task.checkCancellation()
    let groups =
      switch mode {
      case .duplicates: digestOrder.compactMap { digests[$0] }.filter { $0.count > 1 }
      case .text, .textIncludingImages: matchingText.isEmpty ? [] : [matchingText]
      }
    return Result(groups: groups, skipped: skipped, isLimited: limited)
  }

  private static func eligible(_ candidates: [Candidate], for mode: Mode) -> [(Candidate, Job)] {
    let candidates = candidates.filter {
      !$0.item.isFolder && !$0.item.isEncryptedBoundary
        && !$0.record.item.isFolder && !$0.record.item.isEncryptedBoundary
    }
    switch mode {
    case .duplicates:
      let counts = Dictionary(grouping: candidates.compactMap(\.item.size), by: { $0 })
      return candidates.filter { candidate in
        candidate.item.size.map { (counts[$0]?.count ?? 0) > 1 } == true
      }.map { ($0, .digest) }
    case .text(let query), .textIncludingImages(let query):
      return candidates.compactMap { candidate in
        let suffix = (candidate.item.name as NSString).pathExtension.lowercased()
        if suffix == "ocnote" { return (candidate, .note(query)) }
        let mime = candidate.item.listedContentType
        if LocalPDFTextSearch.supports(listedMIME: mime) {
          guard case .textIncludingImages = mode else { return nil }
          return (candidate, .pdf(query))
        }
        if case .textIncludingImages = mode,
          let format = LocalImageTextSearch.Format(listedMIME: mime)
        {
          return (candidate, .image(query, format))
        }
        guard
          mime?.hasPrefix("text/") == true || textExtensions.contains(suffix)
        else { return nil }
        return (candidate, .text(query))
      }
    }
  }

  private enum Job {
    case digest
    case text(String)
    case note(String)
    case image(String, LocalImageTextSearch.Format)
    case pdf(String)

    var maximumBytes: Int64 {
      switch self {
      case .digest: maximumDuplicateBytes
      case .text: LocalTextSearch.maximumSourceBytes
      case .note: Int64(VersionedCloudNote.maximumBytes)
      case .image: LocalImageTextSearch.maximumSourceBytes
      case .pdf: LocalPDFTextSearch.maximumSourceBytes
      }
    }
  }

  private enum Outcome {
    case digest(Data)
    case text(Bool)
  }

  private static func inspect(
    _ url: URL, candidate: Candidate, job: Job, size: Int64,
    recognitionBudget: inout LocalImageTextSearch.Budget,
    requireScope: @escaping @MainActor @Sendable () throws -> Void,
    requireCurrent: @escaping @MainActor @Sendable (Candidate) throws -> Void
  ) async throws
    -> Outcome
  {
    try Task.checkCancellation()
    guard FileVersionsContext.sameSource(candidate.record.item, candidate.item) else {
      throw OfflineCatalogError.invalidRecord
    }
    let file = url.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + url.path) : url
    let fd = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw OfflineCatalogError.invalidFile }
    defer { _ = Darwin.close(fd) }
    let opened = try stamp(fd, at: file, expectedSize: size)
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    var hasher = SHA256()
    var bytes = Data()
    var textSearch: LocalTextSearch?
    if case .text(let query) = job { textSearch = LocalTextSearch(query: query) }
    var count: Int64 = 0
    let scopeInterval: Int64 = 1_024 * 1_024
    var scopeCheckpoint = scopeInterval
    while count < size {
      try Task.checkCancellation()
      if count >= scopeCheckpoint {
        // The owner scene can retire while another app scene remains active.
        try await requireScope()
        scopeCheckpoint += scopeInterval
      }
      guard let data = try handle.read(upToCount: Int(min(size - count, 64 * 1_024))),
        !data.isEmpty
      else { throw OfflineCatalogError.invalidFile }
      count += Int64(data.count)
      switch job {
      case .digest: hasher.update(data: data)
      case .text: try textSearch?.consume(data)
      case .note, .image, .pdf: bytes.append(data)
      }
    }
    try Task.checkCancellation()
    guard try stamp(fd, at: file, expectedSize: size) == opened else {
      throw OfflineCatalogError.invalidFile
    }
    switch job {
    case .digest:
      return .digest(Data(hasher.finalize()))
    case .text:
      guard let textSearch else { throw OfflineCatalogError.invalidRecord }
      return .text(try textSearch.finish())
    case .note(let query):
      try await requireCurrent(candidate)
      let text = try DownloadedCloudNoteText.searchableText(bytes)
      guard try stamp(fd, at: file, expectedSize: size) == opened else {
        throw OfflineCatalogError.invalidFile
      }
      return .text(text.range(of: query, options: .caseInsensitive) != nil)
    case .image(let query, let format):
      try await requireCurrent(candidate)
      let prepared = try LocalImageTextSearch.prepare(
        bytes, format: format, budget: &recognitionBudget)
      let matched = try await LocalImageTextSearch.contains(
        query, in: prepared.image, deadline: prepared.deadline, requireScope: requireScope)
      guard try stamp(fd, at: file, expectedSize: size) == opened else {
        throw OfflineCatalogError.invalidFile
      }
      return .text(matched)
    case .pdf(let query):
      let matched = try await LocalPDFTextSearch.contains(
        query, in: bytes, budget: &recognitionBudget,
        requireCurrent: { try requireCurrent(candidate) })
      guard try stamp(fd, at: file, expectedSize: size) == opened else {
        throw OfflineCatalogError.invalidFile
      }
      return .text(matched)
    }
  }

  private static func stamp(_ fd: Int32, at file: URL, expectedSize: Int64) throws -> Stamp {
    var opened = stat()
    var named = stat()
    guard Darwin.fstat(fd, &opened) == 0, Darwin.lstat(file.path, &named) == 0,
      opened.st_mode & S_IFMT == S_IFREG, named.st_mode & S_IFMT == S_IFREG,
      opened.st_nlink == 1, named.st_nlink == 1, opened.st_size == expectedSize,
      Stamp(opened) == Stamp(named)
    else { throw OfflineCatalogError.invalidFile }
    return Stamp(opened)
  }

  private struct Stamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let length: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      length = info.st_size
      modifiedSeconds = info.st_mtimespec.tv_sec
      modifiedNanoseconds = info.st_mtimespec.tv_nsec
      changedSeconds = info.st_ctimespec.tv_sec
      changedNanoseconds = info.st_ctimespec.tv_nsec
    }
  }
}
