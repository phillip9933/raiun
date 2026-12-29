import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

enum LocalImageTextSearch {
  enum Format: Equatable {
    case jpeg, png

    init?(listedMIME: String?) {
      guard let listedMIME else { return nil }
      switch listedMIME.prefix(while: { $0 != ";" })
        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      {
      case "image/jpeg": self = .jpeg
      case "image/png": self = .png
      default: return nil
      }
    }

    var identifier: String {
      switch self {
      case .jpeg: UTType.jpeg.identifier
      case .png: UTType.png.identifier
      }
    }
  }

  enum Failure: Error {
    case invalidImage, limitReached
  }

  static let maximumSourceBytes: Int64 = 8 * 1_024 * 1_024
  static let maximumImagePixels = 12_000_000
  private static let maximumSourceDimension = 8_192
  private static let maximumDimension = 2_048
  // Vision prioritizes the first language. Mixed documents can contain a
  // short Japanese heading above otherwise English invoice details.
  static func recognitionLanguages(for query: String) -> [String] {
    query.unicodeScalars.contains(where: isJapaneseScript)
      ? ["ja-JP", "en-US"] : ["en-US", "ja-JP"]
  }

  private static func isJapaneseScript(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xFF66...0xFF9F: true
    default: false
    }
  }

  static func matches(_ text: String, query: String) -> Bool {
    if text.range(of: query, options: .caseInsensitive) != nil { return true }
    // Some recognition results put spaces between individual Japanese glyphs.
    // Keep word boundaries intact for Latin, mixed, and explicitly spaced queries.
    guard !query.isEmpty, query.unicodeScalars.allSatisfy(isJapaneseScript) else { return false }
    return text.filter { !$0.isWhitespace }.contains(query)
  }

  struct Budget {
    enum Source {
      case image, pdf

      var maximumBytes: Int64 {
        switch self {
        case .image: LocalImageTextSearch.maximumSourceBytes
        case .pdf: LocalPDFTextSearch.maximumSourceBytes
        }
      }
    }

    private var remainingCount = 8
    private var remainingBytes: Int64 = 32 * 1_024 * 1_024
    private var remainingPixels = 32_000_000
    private var runDeadline: ContinuousClock.Instant?

    mutating func reserve(bytes: Int64, source: Source = .image) throws {
      let now = ContinuousClock.now
      let deadline = runDeadline ?? now.advanced(by: .seconds(20))
      guard bytes > 0 else { throw Failure.invalidImage }
      guard remainingCount > 0, bytes <= source.maximumBytes, bytes <= remainingBytes,
        now < deadline
      else { throw Failure.limitReached }
      remainingCount -= 1
      remainingBytes -= bytes
      runDeadline = deadline
    }

    mutating func reserve(pixels: Int) throws -> ContinuousClock.Instant {
      let deadline = try operationDeadline()
      guard pixels > 0, pixels <= maximumImagePixels, pixels <= remainingPixels else {
        throw Failure.limitReached
      }
      remainingPixels -= pixels
      return deadline
    }

    func operationDeadline() throws -> ContinuousClock.Instant {
      let now = ContinuousClock.now
      guard let runDeadline, now < runDeadline else { throw Failure.limitReached }
      return min(runDeadline, now.advanced(by: .seconds(6)))
    }
  }

  static func prepare(_ bytes: Data, format: Format, budget: inout Budget) throws
    -> (image: CGImage, deadline: ContinuousClock.Instant)
  {
    try Task.checkCancellation()
    let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard !bytes.isEmpty, Int64(bytes.count) <= maximumSourceBytes,
      let source = CGImageSourceCreateWithData(bytes as CFData, sourceOptions),
      let identifier = CGImageSourceGetType(source),
      identifier as String == format.identifier, CGImageSourceGetCount(source) == 1,
      let headers = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
      let width = (headers[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
      let height = (headers[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue,
      width > 0, height > 0
    else { throw Failure.invalidImage }
    guard width <= maximumSourceDimension, height <= maximumSourceDimension,
      width <= maximumImagePixels / height
    else { throw Failure.limitReached }
    let deadline = try budget.reserve(pixels: width * height)
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
      kCGImageSourceShouldCache: false,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
      image.width <= maximumDimension, image.height <= maximumDimension
    else { throw Failure.invalidImage }
    try Task.checkCancellation()
    return (image, deadline)
  }

  static func contains(
    _ query: String, in image: CGImage, deadline: ContinuousClock.Instant,
    requireScope: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> Bool {
    try Task.checkCancellation()
    try await requireScope()
    guard ContinuousClock.now < deadline else { throw Failure.limitReached }
    let recognizer = Recognition(query: query)
    let matched = try await withThrowingTaskGroup(of: Bool.self) { group in
      group.addTask {
        try await withTaskCancellationHandler {
          try recognizer.contains(query, in: image)
        } onCancel: {
          recognizer.cancel()
        }
      }
      group.addTask {
        let clock = ContinuousClock()
        while clock.now < deadline {
          try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(100))))
          try await requireScope()
        }
        throw Failure.limitReached
      }
      defer { group.cancelAll() }
      guard let matched = try await group.next() else { throw CancellationError() }
      return matched
    }
    try Task.checkCancellation()
    try await requireScope()
    guard ContinuousClock.now < deadline else { throw Failure.limitReached }
    return matched
  }

  /// One configured Vision request, with cancellation as its only cross-task operation.
  private final class Recognition: @unchecked Sendable {
    private let request = VNRecognizeTextRequest()

    init(query: String) {
      request.revision = VNRecognizeTextRequestRevision3
      request.recognitionLevel = .accurate
      request.recognitionLanguages = recognitionLanguages(for: query)
      request.usesLanguageCorrection = true
    }

    func contains(_ query: String, in image: CGImage) throws -> Bool {
      try Task.checkCancellation()
      try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
      try Task.checkCancellation()
      for observation in request.results ?? [] {
        try Task.checkCancellation()
        if let text = observation.topCandidates(1).first?.string,
          matches(text, query: query)
        {
          return true
        }
      }
      return false
    }

    func cancel() { request.cancel() }
  }
}
