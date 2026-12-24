import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum ScanFormat: String, CaseIterable, Hashable, Sendable {
  case pdf, jpeg

  var fileExtension: String { self == .pdf ? "pdf" : "jpg" }
  var mimeType: String { self == .pdf ? "application/pdf" : "image/jpeg" }
}

/// Bytes only. This value is not an account, destination or upload admission.
struct EncodedScan: Sendable {
  private(set) var data: Data
  let format: ScanFormat
  let pageCount: Int

  fileprivate init(data: Data, format: ScanFormat, pageCount: Int) {
    self.data = data
    self.format = format
    self.pageCount = pageCount
  }

  mutating func takeData() -> Data {
    let result = data
    data = Data()
    return result
  }
}

enum ScanEncodingError: Error, LocalizedError, Equatable {
  case pageCount, jpegRequiresOnePage, outputLimit, pageUnavailable, unsupportedImage
  case imageTooLarge, pixelBudget, outputTooLarge, encoding

  var errorDescription: String? {
    switch self {
    case .pageCount: "Choose between one and \(ScanEncoder.maximumPageCount) pages."
    case .jpegRequiresOnePage: "Choose one page for JPEG, or use PDF for multiple pages."
    case .outputLimit: "The scan output limit is not supported."
    case .pageUnavailable: "A scanned page is unavailable. Scan the document again."
    case .unsupportedImage: "A scanned page could not be read. Scan that page again."
    case .imageTooLarge: "A scanned page is too large to encode safely."
    case .pixelBudget: "These pages need too much memory. Split the scan into smaller documents."
    case .outputTooLarge: "The scan exceeds the output size limit. Use fewer pages."
    case .encoding: "The scan could not be encoded. Try scanning the document again."
    }
  }
}

enum ScanEncoder {
  static let maximumPageCount = 20
  static let maximumSourceDimension = 8192
  static let maximumSourcePixels = 24_000_000
  static let maximumSourceBytes = 96 * 1024 * 1024
  static let maximumRenderedDimension = 2048
  static let maximumRenderedPixels = 64_000_000
  static let maximumOutputBytes = 32 * 1024 * 1024
  static let maximumJPEGPageBytes = 6 * 1024 * 1024
  private static let pdfPointsPerPixel: CGFloat = 72.0 / 300.0

  /// The caller owns the page provider and current admission; neither is retained after return.
  /// Check hooks must validate existing authority, never present authentication or start effects.
  @MainActor
  static func encode(
    format: ScanFormat, pageCount: Int, maximumBytes: Int = maximumOutputBytes,
    pageAt: @MainActor (Int) throws -> UIImage,
    checkAdmission: @MainActor () throws -> Void
  ) async throws -> EncodedScan {
    try checkCurrent(checkAdmission)
    guard (1...maximumPageCount).contains(pageCount) else { throw ScanEncodingError.pageCount }
    guard format != .jpeg || pageCount == 1 else { throw ScanEncodingError.jpegRequiresOnePage }
    guard maximumBytes > 0, maximumBytes <= maximumOutputBytes else {
      throw ScanEncodingError.outputLimit
    }
    if format == .jpeg {
      var pixels = 0
      await Task.yield()
      let data = try writeJPEG(
        at: 0, maximumBytes: maximumBytes, pixels: &pixels, pageAt: pageAt,
        checkAdmission: checkAdmission)
      await Task.yield()
      try checkCurrent(checkAdmission)
      return EncodedScan(data: data, format: .jpeg, pageCount: 1)
    }
    let buffer = ScanOutputBuffer(maximumBytes: maximumBytes)
    let consumer = try buffer.consumer()
    try await writePDF(
      consumer: consumer, buffer: buffer, pageCount: pageCount,
      pageAt: pageAt, checkAdmission: checkAdmission)
    // Let pending scene/account revocations run before returning bytes to the caller.
    await Task.yield()
    try checkCurrent(checkAdmission)
    let data = try buffer.result()
    guard let provider = CGDataProvider(data: data as CFData),
      let document = CGPDFDocument(provider), document.numberOfPages == pageCount
    else { throw ScanEncodingError.encoding }
    try checkCurrent(checkAdmission)
    return EncodedScan(data: data, format: format, pageCount: pageCount)
  }

  @MainActor
  static func encodeJPEGBatch(
    pageCount: Int, maximumPageBytes: Int = maximumJPEGPageBytes,
    maximumBatchBytes: Int = maximumOutputBytes,
    pageAt: @MainActor (Int) throws -> UIImage,
    checkAdmission: @MainActor () throws -> Void
  ) async throws -> [Data] {
    try checkCurrent(checkAdmission)
    guard (1...maximumPageCount).contains(pageCount) else { throw ScanEncodingError.pageCount }
    guard (1...maximumJPEGPageBytes).contains(maximumPageBytes),
      (1...maximumOutputBytes).contains(maximumBatchBytes)
    else { throw ScanEncodingError.outputLimit }
    var pages: [Data] = []
    var remainingBytes = maximumBatchBytes
    var pixels = 0
    for index in 0..<pageCount {
      await Task.yield()
      try checkCurrent(checkAdmission)
      guard remainingBytes > 0 else { throw ScanEncodingError.outputTooLarge }
      let page = try writeJPEG(
        at: index, maximumBytes: min(maximumPageBytes, remainingBytes), pixels: &pixels,
        pageAt: pageAt, checkAdmission: checkAdmission)
      remainingBytes -= page.count
      pages.append(page)
    }
    await Task.yield()
    try checkCurrent(checkAdmission)
    return pages
  }

  @MainActor
  private static func writeJPEG(
    at index: Int, maximumBytes: Int, pixels: inout Int,
    pageAt: @MainActor (Int) throws -> UIImage,
    checkAdmission: @MainActor () throws -> Void
  ) throws -> Data {
    try autoreleasepool {
      let image = try rasterPage(
        at: index, pixels: &pixels, pageAt: pageAt, checkAdmission: checkAdmission)
      let buffer = ScanOutputBuffer(maximumBytes: maximumBytes)
      let consumer = try buffer.consumer()
      guard
        let destination = CGImageDestinationCreateWithDataConsumer(
          consumer, UTType.jpeg.identifier as CFString, 1, nil)
      else {
        try buffer.checkCapacity()
        throw ScanEncodingError.encoding
      }
      try buffer.checkCapacity()
      CGImageDestinationAddImage(
        destination, image,
        [kCGImageDestinationLossyCompressionQuality as String: 0.9] as CFDictionary)
      let finished = CGImageDestinationFinalize(destination)
      try buffer.checkCapacity()
      guard finished else { throw ScanEncodingError.encoding }
      try checkCurrent(checkAdmission)
      return try buffer.result()
    }
  }

  @MainActor
  private static func writePDF(
    consumer: CGDataConsumer, buffer: ScanOutputBuffer, pageCount: Int,
    pageAt: @MainActor (Int) throws -> UIImage,
    checkAdmission: @MainActor () throws -> Void
  ) async throws {
    guard let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
      try buffer.checkCapacity()
      throw ScanEncodingError.encoding
    }
    defer { context.closePDF() }
    try buffer.checkCapacity()
    var pixels = 0
    for index in 0..<pageCount {
      await Task.yield()
      try checkCurrent(checkAdmission)
      try autoreleasepool {
        let image = try rasterPage(
          at: index, pixels: &pixels, pageAt: pageAt, checkAdmission: checkAdmission)
        var bounds = CGRect(
          x: 0, y: 0, width: CGFloat(image.width) * pdfPointsPerPixel,
          height: CGFloat(image.height) * pdfPointsPerPixel)
        let mediaBox = Data(bytes: &bounds, count: MemoryLayout<CGRect>.size)
        context.beginPDFPage([kCGPDFContextMediaBox as String: mediaBox] as CFDictionary)
        context.draw(image, in: bounds)
        context.endPDFPage()
        try buffer.checkCapacity()
        try checkCurrent(checkAdmission)
      }
    }
  }

  @MainActor
  private static func rasterPage(
    at index: Int, pixels: inout Int,
    pageAt: @MainActor (Int) throws -> UIImage,
    checkAdmission: @MainActor () throws -> Void
  ) throws -> CGImage {
    try checkCurrent(checkAdmission)
    let image: UIImage
    do { image = try pageAt(index) } catch is CancellationError {
      throw CancellationError()
    } catch {
      // Provider error descriptions can contain document paths or private scanner details.
      throw ScanEncodingError.pageUnavailable
    }
    try checkCurrent(checkAdmission)
    guard image.images == nil, let source = image.cgImage, image.scale.isFinite, image.scale > 0
    else { throw ScanEncodingError.unsupportedImage }
    guard source.width > 0, source.height > 0,
      source.width <= maximumSourceDimension, source.height <= maximumSourceDimension,
      source.width * source.height <= maximumSourcePixels,
      source.bytesPerRow > 0, source.bytesPerRow <= maximumSourceBytes / source.height
    else { throw ScanEncodingError.imageTooLarge }
    // UIImage.size already accounts for orientation; scale converts its points to pixels.
    let width = image.size.width * image.scale
    let height = image.size.height * image.scale
    guard width.isFinite, height.isFinite, width > 0, height > 0,
      width <= CGFloat(maximumSourceDimension), height <= CGFloat(maximumSourceDimension)
    else { throw ScanEncodingError.unsupportedImage }
    let ratio = min(1, CGFloat(maximumRenderedDimension) / max(width, height))
    let outputWidth = Int((width * ratio).rounded(.down))
    let outputHeight = Int((height * ratio).rounded(.down))
    guard outputWidth > 0, outputHeight > 0 else { throw ScanEncodingError.unsupportedImage }
    let count = outputWidth * outputHeight
    guard count <= maximumRenderedPixels - pixels else { throw ScanEncodingError.pixelBudget }
    pixels += count
    let size = CGSize(width: CGFloat(outputWidth), height: CGFloat(outputHeight))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    format.preferredRange = .standard
    let rendered = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
      let bounds = CGRect(origin: .zero, size: size)
      renderer.cgContext.setFillColor(UIColor.white.cgColor)
      renderer.cgContext.fill(bounds)
      image.withRenderingMode(.alwaysOriginal).draw(in: bounds)
    }
    try checkCurrent(checkAdmission)
    guard let result = rendered.cgImage,
      result.width == outputWidth, result.height == outputHeight
    else { throw ScanEncodingError.encoding }
    return result
  }

  @MainActor
  private static func checkCurrent(_ admission: @MainActor () throws -> Void) throws {
    try Task.checkCancellation()
    try admission()
  }
}

/// Core Graphics/ImageIO callbacks own this bounded sink, never a URL or mutable external buffer.
/// A lock also protects against codec callbacks on a non-caller thread.
private final class ScanOutputBuffer {
  private let maximumBytes: Int
  private let lock = NSLock()
  private var data = Data()
  private var exceeded = false

  init(maximumBytes: Int) { self.maximumBytes = maximumBytes }

  func consumer() throws -> CGDataConsumer {
    var callbacks = CGDataConsumerCallbacks(
      putBytes: { info, bytes, count in
        guard let info else { return 0 }
        return Unmanaged<ScanOutputBuffer>.fromOpaque(info).takeUnretainedValue()
          .append(bytes, count: count)
      },
      releaseConsumer: { info in
        if let info { Unmanaged<ScanOutputBuffer>.fromOpaque(info).release() }
      })
    let reference = Unmanaged.passRetained(self)
    guard let consumer = CGDataConsumer(info: reference.toOpaque(), cbks: &callbacks) else {
      reference.release()
      throw ScanEncodingError.encoding
    }
    return consumer
  }

  private func append(_ bytes: UnsafeRawPointer, count: Int) -> Int {
    lock.lock()
    defer { lock.unlock() }
    guard !exceeded, count >= 0, count <= maximumBytes - data.count else {
      exceeded = true
      return 0
    }
    data.append(bytes.assumingMemoryBound(to: UInt8.self), count: count)
    return count
  }

  func checkCapacity() throws {
    lock.lock()
    defer { lock.unlock() }
    if exceeded { throw ScanEncodingError.outputTooLarge }
  }

  func result() throws -> Data {
    lock.lock()
    defer { lock.unlock() }
    if exceeded { throw ScanEncodingError.outputTooLarge }
    guard !data.isEmpty else { throw ScanEncodingError.encoding }
    return data
  }
}
