import CoreGraphics
import Foundation
import ImageIO
import RaiunCore
import XCTest

@testable import Raiun

final class SavedPhotoDetailsMetadataTests: XCTestCase {
  @MainActor
  func testGalleryUsesReloadedOfflineCopyOnlyForTheCurrentListingAndAccount() async throws {
    let bytes = try imageData(
      type: "public.jpeg",
      metadata: [
        kCGImagePropertyExifDictionary: [
          kCGImagePropertyExifDateTimeOriginal: "2024:02:29 21:00:00"
        ]
      ])
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("Offline")
    let accountID = UUID().uuidString
    let space = CloudSpace(
      id: "personal", name: "Personal", davRoot: URL(string: "https://example.invalid/p/")!,
      rootItemID: "root", isProject: false, isPersonal: true)
    func photo(_ etag: String) -> GalleryListingPhoto {
      let item = CloudItem(
        id: "photo", name: "image.jpg", url: space.davRoot.appendingPathComponent("image.jpg"),
        isFolder: false, size: Int64(bytes.count), modifiedAt: nil, etag: etag,
        listedContentType: "image/jpeg")
      return GalleryListingPhoto(
        space: space, folder: space.davRoot, folderID: space.rootItemID, item: item)
    }
    let current = photo("\"a\"")
    let record = OfflineRecord(accountID: accountID, item: current.item, spaceID: space.id)
    let catalog = OfflineCatalog(root: root)
    let staging = try catalog.stagingURL(for: record)
    try bytes.write(to: staging)
    _ = try catalog.commit(record, downloadedFile: staging)
    let offline = try catalog.read(accountID: accountID)
    XCTAssertNil(try XCTUnwrap(offline.first).item.listedContentType)
    func date(_ row: GalleryListingPhoto, account: String) async throws -> Date? {
      let order = try await GalleryCaptureDates.update(
        GalleryOrder(), photos: [row], offline: offline, accountID: account,
        root: root, zone: .gmt, requireCurrent: {})
      return order.date(for: row)
    }
    let captured = try await date(current, account: accountID)
    XCTAssertEqual(captured, GalleryDay.cameraDate("2024:02:29 21:00:00", in: .gmt))
    let stale = try await date(photo("\"b\""), account: accountID)
    let other = try await date(current, account: UUID().uuidString)
    XCTAssertNil(stale)
    XCTAssertNil(other)
    do {
      _ = try await GalleryCaptureDates.update(
        GalleryOrder(), photos: [current], offline: offline, accountID: accountID,
        root: root, zone: .gmt, requireCurrent: { throw CancellationError() })
      XCTFail("Revoked access must stop metadata inspection")
    } catch is CancellationError {}
  }

  func testReadsOnlyTheAllowlistedCameraAndPixelFields() throws {
    let data = try imageData(
      type: "public.jpeg",
      metadata: [
        kCGImagePropertyTIFFDictionary: [
          kCGImagePropertyTIFFMake: "  Example Camera\n",
          kCGImagePropertyTIFFModel: "Model 7",
          kCGImagePropertyTIFFImageDescription: "private comment",
        ],
        kCGImagePropertyExifDictionary: [
          kCGImagePropertyExifDateTimeOriginal: "2024:02:29 23:58:57",
          kCGImagePropertyExifUserComment: "private comment",
        ],
        kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 51.5],
      ])

    XCTAssertEqual(
      SavedPhotoDetailsMetadata.read(from: data),
      SavedPhotoDetailsMetadata(
        pixelWidth: 2, pixelHeight: 3, cameraMake: "Example Camera", cameraModel: "Model 7",
        cameraDate: "2024:02:29 23:58:57"))
  }

  func testMissingOrMalformedOptionalCameraValuesDoNotInvalidateDimensions() throws {
    let data = try imageData(
      type: "public.png",
      metadata: [
        kCGImagePropertyTIFFDictionary: [
          kCGImagePropertyTIFFMake: String(repeating: "x", count: 81)
        ],
        kCGImagePropertyExifDictionary: [
          kCGImagePropertyExifDateTimeOriginal: "2023:02:29 12:00:00"
        ],
      ])

    XCTAssertEqual(
      SavedPhotoDetailsMetadata.read(from: data),
      SavedPhotoDetailsMetadata(
        pixelWidth: 2, pixelHeight: 3, cameraMake: nil, cameraModel: nil, cameraDate: nil))
  }

  func testRejectsNonImagesUnsupportedImageTypesAndOversizedBytes() throws {
    XCTAssertNil(SavedPhotoDetailsMetadata.read(from: Data("not an image".utf8)))
    XCTAssertNil(SavedPhotoDetailsMetadata.read(from: Data(repeating: 0, count: 0)))
    XCTAssertNil(
      SavedPhotoDetailsMetadata.read(
        from: Data(repeating: 0, count: SavedPhotoDetailsMetadata.maximumBytes + 1)))
    let gif = try imageData(type: "com.compuserve.gif", metadata: [:])
    XCTAssertNil(SavedPhotoDetailsMetadata.read(from: gif))
  }

  func testDateMustBeExactCalendarValidCameraLocalFormat() throws {
    for invalid in ["2023:02:29 12:00:00", "2024:13:01 12:00:00", "2024-02-29T12:00:00Z"] {
      let data = try imageData(
        type: "public.jpeg",
        metadata: [
          kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: invalid]
        ])
      XCTAssertNil(SavedPhotoDetailsMetadata.read(from: data)?.cameraDate, invalid)
    }
  }

  func testSavedCopyReadRequiresTheExactLengthAndRejectsAnAlias() throws {
    let data = try imageData(type: "public.jpeg", metadata: [:])
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("photo.jpg")
    let alias = folder.appendingPathComponent("alias.jpg")
    try data.write(to: file)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)

    let size = Int64(data.count)
    XCTAssertEqual(
      try SavedPhotoDetailsAccess.readFile(file, expectedLength: size)?.pixelHeight, 3)
    XCTAssertNil(try SavedPhotoDetailsAccess.readFile(file, expectedLength: size - 1))
    XCTAssertNil(try SavedPhotoDetailsAccess.readFile(alias, expectedLength: size))
    XCTAssertEqual(
      try SavedPhotoDetailsAccess.readBytes(file, expectedLength: size, maximumBytes: data.count),
      data)
    XCTAssertNil(
      try SavedPhotoDetailsAccess.readBytes(
        file, expectedLength: size, maximumBytes: data.count - 1))
    XCTAssertNil(
      try SavedPhotoDetailsAccess.readBytes(alias, expectedLength: size, maximumBytes: data.count))
  }

  private func imageData(type: String, metadata: [CFString: Any]) throws -> Data {
    let colorSpace = try XCTUnwrap(CGColorSpaceCreateDeviceRGB() as CGColorSpace?)
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: 2, height: 3, bitsPerComponent: 8, bytesPerRow: 8,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try XCTUnwrap(context.makeImage())
    let output = NSMutableData()
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithData(output, type as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, metadata as CFDictionary)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return output as Data
  }
}
