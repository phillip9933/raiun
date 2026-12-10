import Combine
import CoreTransferable
import Foundation
import ImageIO
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// Scene-owned decoded content. The admitted shell loads it and revokes it before covering content.
/// Disk operations run synchronously on MainActor, serializing commits across app windows.
@MainActor
final class RaiunBackgroundImageStore: ObservableObject {
  @Published private(set) var image: UIImage?
  @Published private(set) var isBusy = false
  @Published private(set) var isReady = false
  @Published private(set) var hasFailed = false
  private let storage: RaiunBackgroundImageStorage
  private var generation = UUID()
  private var admitted = false

  init() {
    storage = RaiunBackgroundImageStorage(
      directory: URL.applicationSupportDirectory.appendingPathComponent(
        "RaiunAppearance", isDirectory: true))
  }

  init(directory: URL) {
    storage = RaiunBackgroundImageStorage(directory: directory)
  }

  func load() async {
    guard !admitted, !Task.isCancelled else { return }
    admitted = true
    hasFailed = false
    do {
      image = try storage.read().flatMap { try RaiunBackgroundPhoto.displayImage($0) }
    } catch {
      image = nil
      hasFailed = true
    }
    isReady = true
  }

  func replace(with item: PhotosPickerItem) async {
    await replacePhoto { try await item.loadTransferable(type: RaiunBackgroundPhoto.self) }
  }

  func replacePhoto(_ loadPhoto: @MainActor () async throws -> RaiunBackgroundPhoto?) async {
    guard admitted, isReady, !isBusy, !Task.isCancelled else { return }
    let request = generation
    isBusy = true
    hasFailed = false
    defer { if generation == request { isBusy = false } }
    do {
      guard let photo = try await loadPhoto() else {
        throw CocoaError(.fileReadCorruptFile)
      }
      try Task.checkCancellation()
      guard admitted, generation == request else { return }
      try install(photo)
    } catch is CancellationError {
      // Cancellation and withdrawn scene admission must not display a late error.
    } catch {
      if admitted, generation == request { hasFailed = true }
    }
  }

  func remove() async {
    guard admitted, isReady, !isBusy, !Task.isCancelled else { return }
    hasFailed = false
    do {
      try storage.remove()
      image = nil
    } catch {
      hasFailed = true
    }
  }

  func revoke() {
    admitted = false
    generation = UUID()
    image = nil
    isReady = false
    isBusy = false
    hasFailed = false
  }

  private func install(_ photo: RaiunBackgroundPhoto) throws {
    let decoded = try RaiunBackgroundPhoto.displayImage(photo.jpeg)
    try storage.write(photo.jpeg)
    image = decoded
  }
}

/// The Photos-owned URL is consumed only inside the import callback. No original copy or URI survives.
struct RaiunBackgroundPhoto: Transferable, Sendable {
  let jpeg: Data
  static let maxSourceBytes = 32 * 1024 * 1024
  static let maxSourcePixels = 256_000_000
  static let maxImageEdge = 1920

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .image) { received in
      try Task.checkCancellation()
      let bytes = try readBounded(received.file)
      let jpeg = try normalize(bytes)
      try Task.checkCancellation()
      return Self(jpeg: jpeg)
    }
  }

  static func readBounded(_ url: URL) throws -> Data {
    guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
    let input = try FileHandle(forReadingFrom: url)
    defer { try? input.close() }
    var bytes = Data()
    while true {
      try Task.checkCancellation()
      guard let chunk = try input.read(upToCount: min(64 * 1024, maxSourceBytes - bytes.count + 1)),
        !chunk.isEmpty
      else { break }
      guard chunk.count <= maxSourceBytes - bytes.count else {
        throw CocoaError(.fileReadTooLarge)
      }
      bytes.append(chunk)
    }
    guard !bytes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
    return bytes
  }

  static func normalize(_ bytes: Data) throws -> Data {
    guard !bytes.isEmpty, bytes.count <= maxSourceBytes,
      let source = CGImageSourceCreateWithData(
        bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetStatus(source) == .statusComplete,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
      let height = properties[kCGImagePropertyPixelHeight] as? NSNumber
    else { throw CocoaError(.fileReadCorruptFile) }
    let w = width.doubleValue
    let h = height.doubleValue
    guard w.isFinite, h.isFinite, w > 0, h > 0, w * h <= Double(maxSourcePixels),
      let thumbnail = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: maxImageEdge,
          kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary),
      thumbnail.width <= maxImageEdge, thumbnail.height <= maxImageEdge,
      let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil, width: thumbnail.width, height: thumbnail.height,
        bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw CocoaError(.fileReadCorruptFile) }
    // Render fresh opaque sRGB pixels so no source EXIF, GPS, comments or orientation is copied.
    let bounds = CGRect(
      x: 0, y: 0, width: CGFloat(thumbnail.width), height: CGFloat(thumbnail.height))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(bounds)
    context.draw(thumbnail, in: bounds)
    let output = NSMutableData()
    guard let pixels = context.makeImage(),
      let destination = CGImageDestinationCreateWithData(
        output, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(
      destination, pixels, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(destination), output.length <= maxSourceBytes else {
      throw CocoaError(.fileWriteUnknown)
    }
    return output as Data
  }

  @MainActor
  static func displayImage(_ jpeg: Data) throws -> UIImage {
    guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
      CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
      let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
      width.intValue > 0, height.intValue > 0,
      width.intValue <= maxImageEdge, height.intValue <= maxImageEdge,
      let image = UIImage(data: jpeg)
    else { throw CocoaError(.fileReadCorruptFile) }
    return image
  }
}

/// A single device-local preference, outside account files, extensions and cloud synchronization.
@MainActor
struct RaiunBackgroundImageStorage {
  let directory: URL
  private var file: URL { directory.appendingPathComponent("background.jpg") }

  func read() throws -> Data? {
    guard try validateDirectory() else { return nil }
    guard try validateFile() else { return nil }
    return try RaiunBackgroundPhoto.readBounded(file)
  }

  func write(_ jpeg: Data) throws {
    if try !validateDirectory() {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
    }
    var protectedDirectory = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try protectedDirectory.setResourceValues(values)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete],
      ofItemAtPath: directory.path)
    _ = try validateFile()
    // The destination's excluded parent exists before atomic publication. Failure retains the old JPEG.
    try jpeg.write(to: file, options: [.atomic, .completeFileProtection])
  }

  func remove() throws {
    guard try validateDirectory(), try validateFile() else { return }
    try FileManager.default.removeItem(at: file)
  }

  private func validateDirectory() throws -> Bool {
    try validate(directory, type: .typeDirectory)
  }

  private func validateFile() throws -> Bool {
    try validate(file, type: .typeRegular)
  }

  private func validate(_ url: URL, type: FileAttributeType) throws -> Bool {
    do {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      guard attributes[.type] as? FileAttributeType == type else {
        throw CocoaError(.fileReadNoPermission)
      }
      return true
    } catch let error as CocoaError
      where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
    {
      return false
    }
  }
}
