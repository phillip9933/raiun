#if RAIUN_VAULT_LINKED
  import CoreGraphics
  import CoreFoundation
  import Foundation

  /// A rasterized vault PDF page with no reference to its decrypted source.
  struct VaultPDFPage: @unchecked Sendable {
    private static let maximumInputBytes = VaultCodecOwner.maximumMediaBytes
    private static let maximumPageCount = 100
    private static let maximumPageEdgePoints: CGFloat = 14_400
    private static let maximumRasterEdge = 2_048
    private static let maximumRasterPixels = 4_000_000
    private static let maximumRasterBytes = 16_000_000

    let bitmap: CGImage
    let pageNumber: Int
    let pageCount: Int

    static func render(
      _ content: borrowing VaultContentBytes, pageNumber: Int
    ) throws -> Self {
      guard (8...maximumInputBytes).contains(content.count), pageNumber > 0,
        hasPDFHeader(content),
        let rendered = content.withBorrowedPDFData({ renderPDFData($0, pageNumber: pageNumber) })
      else { throw VaultCodecError.invalidContent }
      try Task.checkCancellation()
      return Self(
        bitmap: rendered.bitmap, pageNumber: pageNumber, pageCount: rendered.pageCount)
    }

    /// This seam also lets hosted tests exercise Quartz using an in-memory PDF.
    static func renderPDFData(
      _ bytes: CFData, pageNumber: Int
    ) -> (bitmap: CGImage, pageCount: Int)? {
      guard (8...maximumInputBytes).contains(CFDataGetLength(bytes)), pageNumber > 0,
        hasPDFHeader(bytes), !Task.isCancelled,
        let provider = CGDataProvider(data: bytes),
        // The input limit bounds bytes supplied to Quartz, not its internal parser allocations.
        let document = CGPDFDocument(provider), !document.isEncrypted,
        (1...maximumPageCount).contains(document.numberOfPages),
        pageNumber <= document.numberOfPages,
        let page = document.page(at: pageNumber),
        let bitmap = render(page)
      else { return nil }
      return (bitmap, document.numberOfPages)
    }

    private static func hasPDFHeader(_ content: borrowing VaultContentBytes) -> Bool {
      content[0] == 0x25 && content[1] == 0x50 && content[2] == 0x44
        && content[3] == 0x46 && content[4] == 0x2d
    }

    private static func hasPDFHeader(_ bytes: CFData) -> Bool {
      guard CFDataGetLength(bytes) >= 5, let pointer = CFDataGetBytePtr(bytes) else { return false }
      return pointer[0] == 0x25 && pointer[1] == 0x50 && pointer[2] == 0x44
        && pointer[3] == 0x46 && pointer[4] == 0x2d
    }

    private static func render(_ page: CGPDFPage) -> CGImage? {
      let box = page.getBoxRect(.cropBox)
      let size =
        page.rotationAngle.isMultiple(of: 180)
        ? box.size : CGSize(width: box.height, height: box.width)
      guard isSane(box), !Task.isCancelled,
        let dimensions = rasterDimensions(for: size),
        let context = CGContext(
          data: nil, width: dimensions.width, height: dimensions.height,
          bitsPerComponent: 8, bytesPerRow: dimensions.width * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return nil }

      let bounds = CGRect(
        x: 0, y: 0, width: CGFloat(dimensions.width), height: CGFloat(dimensions.height))
      let transform = page.getDrawingTransform(
        .cropBox, rect: bounds, rotate: 0, preserveAspectRatio: true)
      guard
        [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty]
          .allSatisfy(\.isFinite)
      else { return nil }
      context.setFillColor(CGColor(gray: 1, alpha: 1))
      context.fill(bounds)
      context.saveGState()
      context.concatenate(transform)
      context.drawPDFPage(page)
      context.restoreGState()
      guard !Task.isCancelled, let bitmap = context.makeImage(),
        bitmap.width == dimensions.width, bitmap.height == dimensions.height,
        bitmap.bytesPerRow <= maximumRasterBytes / bitmap.height
      else { return nil }
      return bitmap
    }

    private static func isSane(_ box: CGRect) -> Bool {
      box.origin.x.isFinite && box.origin.y.isFinite
        && abs(box.origin.x) <= maximumPageEdgePoints
        && abs(box.origin.y) <= maximumPageEdgePoints
        && box.width.isFinite && box.height.isFinite
        && box.width > 0 && box.height > 0
        && box.width <= maximumPageEdgePoints && box.height <= maximumPageEdgePoints
    }

    private static func rasterDimensions(
      for size: CGSize
    ) -> (width: Int, height: Int)? {
      let area = size.width * size.height
      guard area.isFinite, area > 0 else { return nil }
      let scale = min(
        CGFloat(maximumRasterEdge) / max(size.width, size.height),
        sqrt(CGFloat(maximumRasterPixels) / area))
      guard scale.isFinite, scale > 0 else { return nil }
      let width = Int(floor(size.width * scale))
      let height = Int(floor(size.height * scale))
      guard (1...maximumRasterEdge).contains(width), (1...maximumRasterEdge).contains(height),
        width <= maximumRasterPixels / height,
        width * height <= maximumRasterBytes / 4
      else { return nil }
      return (width, height)
    }
  }
#endif
