import CoreGraphics
import Foundation

enum LocalPDFTextSearch {
  enum Failure: Error {
    case invalidPDF
  }

  static let maximumSourceBytes: Int64 = 32 * 1_024 * 1_024
  static let maximumPages = 20
  private static let maximumPageEdge: CGFloat = 14_400
  private static let maximumRasterEdge = 2_048
  private static let maximumRasterPixels = 3_000_000

  static func supports(listedMIME: String?) -> Bool {
    listedMIME?.prefix(while: { $0 != ";" })
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "application/pdf"
  }

  static func contains(
    _ query: String, in bytes: Data, budget: inout LocalImageTextSearch.Budget,
    requireCurrent: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> Bool {
    try Task.checkCancellation()
    try await requireCurrent()
    let deadline = try budget.operationDeadline()
    guard Int64(bytes.count) <= maximumSourceBytes,
      bytes.starts(with: "%PDF-".utf8),
      let provider = CGDataProvider(data: bytes as CFData),
      let document = CGPDFDocument(provider), !document.isEncrypted
    else { throw Failure.invalidPDF }
    let pageCount = document.numberOfPages
    guard pageCount > 0 else { throw Failure.invalidPDF }
    guard pageCount <= maximumPages else { throw LocalImageTextSearch.Failure.limitReached }

    for index in 1...pageCount {
      try Task.checkCancellation()
      try await requireCurrent()
      guard ContinuousClock.now < deadline else { throw LocalImageTextSearch.Failure.limitReached }
      guard let page = document.page(at: index) else { throw Failure.invalidPDF }
      let image = try render(page, budget: &budget)
      if try await LocalImageTextSearch.contains(
        query, in: image, deadline: deadline, requireScope: requireCurrent)
      {
        return true
      }
    }
    return false
  }

  private static func render(_ page: CGPDFPage, budget: inout LocalImageTextSearch.Budget) throws
    -> CGImage
  {
    let cropBox = page.getBoxRect(.cropBox)
    let rotation = page.rotationAngle
    guard isSane(cropBox), isSane(page.getBoxRect(.mediaBox)), rotation.isMultiple(of: 90)
    else { throw Failure.invalidPDF }
    let size =
      rotation.isMultiple(of: 180)
      ? cropBox.size : CGSize(width: cropBox.height, height: cropBox.width)
    let scale = min(
      CGFloat(maximumRasterEdge) / max(size.width, size.height),
      sqrt(CGFloat(maximumRasterPixels) / (size.width * size.height)))
    let width = Int((size.width * scale).rounded(.down))
    let height = Int((size.height * scale).rounded(.down))
    guard (1...maximumRasterEdge).contains(width), (1...maximumRasterEdge).contains(height),
      width <= maximumRasterPixels / height
    else { throw LocalImageTextSearch.Failure.limitReached }
    _ = try budget.reserve(pixels: width * height)
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    let transform = page.getDrawingTransform(
      .cropBox, rect: bounds, rotate: 0, preserveAspectRatio: true)
    guard
      [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty]
        .allSatisfy(\.isFinite),
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue)
    else { throw Failure.invalidPDF }
    try Task.checkCancellation()
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(bounds)
    context.concatenate(transform)
    // Drawing into an in-memory bitmap does not open interactive PDF actions or links.
    context.drawPDFPage(page)
    try Task.checkCancellation()
    guard let image = context.makeImage() else { throw Failure.invalidPDF }
    return image
  }

  private static func isSane(_ box: CGRect) -> Bool {
    abs(box.origin.x) <= maximumPageEdge && abs(box.origin.y) <= maximumPageEdge
      && (1...maximumPageEdge).contains(box.width) && (1...maximumPageEdge).contains(box.height)
  }
}
