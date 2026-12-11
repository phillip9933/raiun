import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import Raiun

final class RaiunBackgroundImageTests: XCTestCase {
  @MainActor
  func testNormalizationAppliesOrientationBoundsPixelsAndDiscardsSourceMetadata() throws {
    let plainJPEG = try sourceImage(width: 3000, height: 1500, includeMetadata: false)
    let input = try jpegByInsertingSyntheticExifAPP1(into: plainJPEG)
    let inputSource = try XCTUnwrap(CGImageSourceCreateWithData(input as CFData, nil))
    let inputProperties = try XCTUnwrap(
      CGImageSourceCopyPropertiesAtIndex(inputSource, 0, nil) as? [CFString: Any])
    let sourceGPS = try XCTUnwrap(
      inputProperties[kCGImagePropertyGPSDictionary] as? [CFString: Any])
    let sourceExif = try XCTUnwrap(
      inputProperties[kCGImagePropertyExifDictionary] as? [CFString: Any])
    let sourceTIFF = try XCTUnwrap(
      inputProperties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
    XCTAssertEqual((sourceGPS[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue, 10.5)
    XCTAssertEqual(
      (sourceGPS[kCGImagePropertyGPSLongitude] as? NSNumber).map { abs($0.doubleValue) }, 20.25)
    XCTAssertEqual(sourceGPS[kCGImagePropertyGPSLatitudeRef] as? String, "N")
    XCTAssertEqual(sourceGPS[kCGImagePropertyGPSLongitudeRef] as? String, "W")
    XCTAssertEqual((inputProperties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, 6)
    XCTAssertEqual(
      sourceExif[kCGImagePropertyExifDateTimeOriginal] as? String, "2018:02:03 04:05:06")
    XCTAssertEqual(
      sourceTIFF[kCGImagePropertyTIFFArtist] as? String, "Synthetic artist")
    XCTAssertEqual(sourceTIFF[kCGImagePropertyTIFFDateTime] as? String, "2018:02:03 04:05:06")

    let jpeg = try RaiunBackgroundPhoto.normalize(input)
    let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
    XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
    let properties = try XCTUnwrap(
      CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    XCTAssertEqual((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 960)
    XCTAssertEqual((properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, 1920)
    XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
    if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
      // ImageIO may add only these regenerated, non-sensitive dimensions to the fresh JPEG.
      XCTAssertEqual(exif.count, 3)
      XCTAssertEqual((exif[kCGImagePropertyExifColorSpace] as? NSNumber)?.intValue, 1)
      XCTAssertEqual((exif[kCGImagePropertyExifPixelXDimension] as? NSNumber)?.intValue, 960)
      XCTAssertEqual((exif[kCGImagePropertyExifPixelYDimension] as? NSNumber)?.intValue, 1920)
      XCTAssertNil(exif[kCGImagePropertyExifDateTimeOriginal])
    }
    XCTAssertNil(properties[kCGImagePropertyOrientation])
    let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
    XCTAssertNil(tiff?[kCGImagePropertyTIFFArtist])
    XCTAssertNil(tiff?[kCGImagePropertyTIFFDateTime])
    XCTAssertEqual(
      try RaiunBackgroundPhoto.displayImage(jpeg).size, CGSize(width: 960, height: 1920))
    XCTAssertNotEqual(jpeg, input)
  }

  func testRejectsEmptyMalformedAndOversizedInput() throws {
    XCTAssertThrowsError(try RaiunBackgroundPhoto.normalize(Data()))
    XCTAssertThrowsError(try RaiunBackgroundPhoto.normalize(Data("not a photo".utf8)))
    XCTAssertThrowsError(
      try RaiunBackgroundPhoto.normalize(
        Data(repeating: 0, count: RaiunBackgroundPhoto.maxSourceBytes + 1)))
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("large-input")
    try Data(repeating: 0, count: RaiunBackgroundPhoto.maxSourceBytes + 1).write(to: input)
    XCTAssertThrowsError(try RaiunBackgroundPhoto.readBounded(input))
  }

  @MainActor
  func testPrivateStorageReopensReplacesAndRemovesOnlyNormalizedPhoto() async throws {
    let parent = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: parent) }
    let directory = parent.appendingPathComponent("appearance", isDirectory: true)
    let storage = RaiunBackgroundImageStorage(directory: directory)
    XCTAssertNil(try storage.read())
    let first = try RaiunBackgroundPhoto.normalize(sourceImage(width: 100, height: 50))
    try storage.write(first)
    XCTAssertEqual(try storage.read(), first)
    XCTAssertEqual(
      try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: directory.path), ["background.jpg"])

    let store = RaiunBackgroundImageStore(directory: directory)
    XCTAssertNil(store.image)
    XCTAssertFalse(store.isReady)
    await store.load()
    XCTAssertNotNil(store.image)
    XCTAssertFalse(store.hasFailed)
    store.revoke()
    XCTAssertNil(store.image)
    XCTAssertFalse(store.isReady)
    await store.remove()
    XCTAssertEqual(try storage.read(), first, "A sealed store cannot remove the photo")
    let replacement = try RaiunBackgroundPhoto.normalize(sourceImage(width: 60, height: 120))
    try storage.write(replacement)
    await store.load()
    XCTAssertEqual(store.image?.size, CGSize(width: 120, height: 60))
    await store.remove()
    XCTAssertNil(store.image)
    XCTAssertNil(try storage.read())
    await store.remove()
    XCTAssertFalse(store.hasFailed)
  }

  @MainActor
  func testSavedPhotoReportsCompleteFileProtection() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = RaiunBackgroundImageStorage(directory: directory)
    try storage.write(RaiunBackgroundPhoto.normalize(sourceImage(width: 20, height: 10)))
    let file = directory.appendingPathComponent("background.jpg")
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    let protection = attributes[.protectionKey] as? FileProtectionType
    #if targetEnvironment(simulator)
      if protection == nil {
        throw XCTSkip("This Simulator did not expose the file-protection attribute.")
      }
    #endif
    XCTAssertEqual(protection, .complete)
  }

  @MainActor
  func testFailedReplacementPreservesOldPhotoAndRevokedImportCannotCommit() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = RaiunBackgroundImageStorage(directory: directory)
    let original = try RaiunBackgroundPhoto.normalize(sourceImage(width: 20, height: 10))
    try storage.write(original)
    let store = RaiunBackgroundImageStore(directory: directory)
    await store.load()
    let displayed = try XCTUnwrap(store.image)
    await store.replacePhoto { throw CocoaError(.fileReadCorruptFile) }
    XCTAssertTrue(store.hasFailed)
    XCTAssertTrue(store.image === displayed)
    XCTAssertEqual(try storage.read(), original)

    let replacement = try RaiunBackgroundPhoto.normalize(sourceImage(width: 40, height: 20))
    await store.replacePhoto {
      // Simulate picker completion after the original scene's admission was withdrawn and renewed.
      store.revoke()
      await store.load()
      return RaiunBackgroundPhoto(jpeg: replacement)
    }
    XCTAssertEqual(try storage.read(), original)
    XCTAssertEqual(store.image?.size, displayed.size)
    XCTAssertFalse(store.hasFailed)
    XCTAssertFalse(store.isBusy)
  }

  @MainActor
  func testUnsafeDestinationRefusesReplacementWithoutFollowingSymlink() throws {
    let parent = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: parent) }
    let directory = parent.appendingPathComponent("appearance", isDirectory: true)
    let storage = RaiunBackgroundImageStorage(directory: directory)
    let original = try RaiunBackgroundPhoto.normalize(sourceImage(width: 20, height: 10))
    try storage.write(original)
    let external = parent.appendingPathComponent("preserved.jpg")
    try FileManager.default.moveItem(
      at: directory.appendingPathComponent("background.jpg"), to: external)
    try FileManager.default.createSymbolicLink(
      at: directory.appendingPathComponent("background.jpg"), withDestinationURL: external)
    XCTAssertThrowsError(try storage.write(Data("replacement".utf8)))
    XCTAssertThrowsError(try storage.read())
    XCTAssertThrowsError(try storage.remove())
    XCTAssertEqual(try Data(contentsOf: external), original)
  }

  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
  }

  private func sourceImage(width: Int, height: Int, includeMetadata: Bool = true) throws -> Data {
    let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let image = try XCTUnwrap(context.makeImage())
    let bytes = NSMutableData()
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
    if includeMetadata {
      CGImageDestinationAddImage(
        destination, image,
        [
          kCGImagePropertyOrientation: 6,
          kCGImagePropertyGPSDictionary: [
            kCGImagePropertyGPSVersion: [2, 3, 0, 0],
            kCGImagePropertyGPSLatitude: 10.5,
            kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 20.25,
            kCGImagePropertyGPSLongitudeRef: "W",
            kCGImagePropertyGPSMapDatum: "WGS-84",
          ],
          kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: "2018:02:03 04:05:06"
          ],
          kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFArtist: "Synthetic artist",
            kCGImagePropertyTIFFDateTime: "2018:02:03 04:05:06",
          ],
        ] as CFDictionary)
    } else {
      CGImageDestinationAddImage(destination, image, nil)
    }
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return bytes as Data
  }

  private func jpegByInsertingSyntheticExifAPP1(into jpeg: Data) throws -> Data {
    let app1 = try XCTUnwrap(
      Data(base64Encoded: Self.syntheticExifAPP1, options: .ignoreUnknownCharacters))
    XCTAssertEqual(Array(jpeg.prefix(2)), [0xff, 0xd8])
    XCTAssertEqual(Array(app1.prefix(2)), [0xff, 0xe1])
    var output = Data(jpeg.prefix(2))
    output.append(app1)
    output.append(jpeg.dropFirst(2))
    return output
  }

  private static let syntheticExifAPP1 = """
    /+EBD0V4aWYAAElJKgAIAAAABQASAQMAAQAAAAYAAAA7AQIAEQAAAEoAAAAyAQIA
    FAAAAFsAAABphwQAAQAAAG8AAAAliAQAAQAAAJUAAAAAAAAAU3ludGhldGljIGFy
    dGlzdAAyMDE4OjAyOjAzIDA0OjA1OjA2AAEAA5ACABQAAACBAAAAAAAAADIwMTg6
    MDI6MDMgMDQ6MDU6MDYABQAAAAEABAAAAAIDAAABAAIAAgAAAE4AAAACAAUAAwAA
    ANcAAAADAAIAAgAAAFcAAAAEAAUAAwAAAO8AAAAAAAAACgAAAAEAAAAeAAAAAQAA
    AAAAAAABAAAAFAAAAAEAAAAPAAAAAQAAAAAAAAABAAAA
    """
}
