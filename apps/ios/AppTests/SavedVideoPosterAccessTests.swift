import AVFoundation
import CoreVideo
import Darwin
import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class SavedVideoPosterAccessTests: XCTestCase {
  func testOpenedDescriptorPinsTheExactSavedInodeAndBoundsReads() throws {
    let source = try temporaryMP4()
    defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
    let original = try Data(contentsOf: source)
    let descriptor = try SavedVideoDescriptor.open(
      source, expectedLength: Int64(original.count), container: .mp4)
    XCTAssertTrue(descriptor.isUnchanged)

    try FileManager.default.removeItem(at: source)
    let replacement = fixture(
      brand: "isom", payload: Data(repeating: 0x55, count: original.count - 12))
    try replacement.write(to: source)
    XCTAssertFalse(descriptor.isUnchanged)

    XCTAssertEqual(try descriptor.read(offset: 0, count: 12), original.prefix(12))
    XCTAssertEqual(
      try descriptor.read(offset: 12, count: original.count - 12), original.dropFirst(12))
    XCTAssertNotEqual(
      try descriptor.read(offset: 12, count: replacement.count - 12), replacement.dropFirst(12))
    XCTAssertThrowsError(try descriptor.read(offset: -1, count: 1))
    XCTAssertThrowsError(
      try descriptor.read(offset: 0, count: SavedVideoPosterAccess.maximumChunkBytes + 1))
    XCTAssertThrowsError(try descriptor.read(offset: Int64(original.count), count: 1))
  }

  func testRejectsSymlinkHardlinkWrongSizeAndUnrecognizedContainer() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("clip.mp4")
    try fixture(brand: "isom", payload: Data(repeating: 1, count: 32)).write(to: source)
    let length = try XCTUnwrap(
      FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber
    )
    .int64Value
    XCTAssertThrowsError(
      try SavedVideoDescriptor.open(source, expectedLength: length - 1, container: .mp4))

    let alias = directory.appendingPathComponent("alias.mp4")
    XCTAssertEqual(Darwin.link(source.path, alias.path), 0)
    XCTAssertThrowsError(
      try SavedVideoDescriptor.open(source, expectedLength: length, container: .mp4))
    try FileManager.default.removeItem(at: alias)

    try FileManager.default.removeItem(at: source)
    let symlinkTarget = directory.appendingPathComponent("target.mp4")
    try fixture(brand: "isom", payload: Data(repeating: 1, count: 32)).write(to: symlinkTarget)
    try FileManager.default.createSymbolicLink(at: source, withDestinationURL: symlinkTarget)
    XCTAssertThrowsError(
      try SavedVideoDescriptor.open(source, expectedLength: length, container: .mp4))

    try FileManager.default.removeItem(at: source)
    try fixture(brand: "qt  ", payload: Data(repeating: 1, count: 32)).write(to: source)
    XCTAssertThrowsError(
      try SavedVideoDescriptor.open(source, expectedLength: length, container: .mp4))
    XCTAssertNotNil(SavedVideoPosterAccess.container(for: "clip.mp4"))
    XCTAssertNil(SavedVideoPosterAccess.container(for: "clip.avi"))
    XCTAssertNotNil(SavedVideoPosterAccess.container(for: "clip.mov"))
    let wrongName = directory.appendingPathComponent("clip.mov")
    try FileManager.default.moveItem(at: source, to: wrongName)
    XCTAssertEqual(
      try SavedVideoDescriptor.open(wrongName, expectedLength: length, container: .mov).length,
      length)
  }

  func testRequestBudgetHasAFiniteAggregateCeiling() throws {
    var budget = SavedVideoReadBudget(maximum: 96)
    XCTAssertTrue(budget.consume(64))
    XCTAssertTrue(budget.consume(32))
    XCTAssertFalse(budget.consume(1))
    XCTAssertFalse(budget.consume(-1))
  }

  @MainActor
  func testGeneratedMP4ProducesBoundedPosterThroughDescriptorLoader() async throws {
    let file = try await Self.makeTinyMP4()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let size = try XCTUnwrap(
      FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
    ).int64Value

    let image = try await SavedVideoPosterAccess.makePoster(
      file: file, expectedLength: size, container: .mp4,
      permit: SavedVideoPosterReadPermit())

    let preview = try XCTUnwrap(image)
    XCTAssertEqual(preview.duration, 1)
    let poster = preview.image
    XCTAssertLessThanOrEqual(poster.width, SavedVideoPosterAccess.maximumDimension)
    XCTAssertLessThanOrEqual(poster.height, SavedVideoPosterAccess.maximumDimension)
  }

  func testOnlyFinitePositiveDurationsCanAppearOnATimelineTile() {
    for value in [Double.nan, .infinity, -.infinity, 0, -1, .greatestFiniteMagnitude] {
      XCTAssertNil(SavedVideoPoster.seconds(value))
    }
    XCTAssertEqual(SavedVideoPoster.seconds(0.05), 1)
    XCTAssertEqual(SavedVideoPoster.seconds(59.99), 59)
    XCTAssertEqual(SavedVideoPoster.seconds(3_661.01), 3_661)
  }

  private func temporaryMP4() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let file = directory.appendingPathComponent("clip.mp4")
    try fixture(brand: "isom", payload: Data(repeating: 0x2a, count: 128)).write(to: file)
    return file
  }

  private func fixture(brand: String, payload: Data) -> Data {
    var data = Data()
    var boxSize = UInt32(payload.count + 12).bigEndian
    withUnsafeBytes(of: &boxSize) { data.append(contentsOf: $0) }
    data.append(Data("ftyp".utf8))
    data.append(Data(brand.utf8))
    data.append(payload)
    return data
  }

  // Only the completed URL crosses back to the test's actor. AVFoundation
  // owns the writer's completion queue and no UIKit work is required here.
  static func makeTinyMP4() async throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let output = directory.appendingPathComponent("generated.mp4")
    let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
    let input = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: 32,
        AVVideoHeightKey: 32,
      ])
    input.expectsMediaDataInRealTime = false
    let attributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
      kCVPixelBufferWidthKey as String: 32,
      kCVPixelBufferHeightKey as String: 32,
      kCVPixelBufferCGImageCompatibilityKey as String: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: input, sourcePixelBufferAttributes: attributes)
    XCTAssertTrue(writer.canAdd(input))
    writer.add(input)
    XCTAssertTrue(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    let pool = try XCTUnwrap(adaptor.pixelBufferPool)
    var optionalBuffer: CVPixelBuffer?
    XCTAssertEqual(
      CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &optionalBuffer),
      kCVReturnSuccess)
    let buffer = try XCTUnwrap(optionalBuffer)
    guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
      throw NSError(domain: "SavedVideoPosterTests", code: 2)
    }
    do {
      defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
      let address = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
      address.initializeMemory(
        as: UInt8.self, repeating: 0, count: CVPixelBufferGetDataSize(buffer))
      let stride = CVPixelBufferGetBytesPerRow(buffer)
      for row in 0..<32 {
        for column in 0..<32 {
          address.storeBytes(
            of: UInt8(255), toByteOffset: row * stride + column * 4, as: UInt8.self)
        }
      }
    }
    XCTAssertTrue(adaptor.append(buffer, withPresentationTime: .zero))
    XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: 1, timescale: 30)))
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else {
      throw writer.error ?? NSError(domain: "SavedVideoPosterTests", code: 1)
    }
    return output
  }
}
