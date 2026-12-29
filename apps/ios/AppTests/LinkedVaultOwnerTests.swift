import CoreFoundation
import Foundation
import XCTest

@testable import Raiun

#if RAIUN_VAULT_LINKED
  import CoreGraphics
  import ImageIO
  import RaiunCore
  import UniformTypeIdentifiers
#endif

final class LinkedVaultOwnerTests: XCTestCase {
  func testLinkedCodecAuthenticatesThePublicWebFixtureAndSealsItsScope() async throws {
    let server = URL(string: "https://vault.example.invalid")!
    let scope = VaultCodecScope(
      accountID: "synthetic", server: server, spaceID: "space", rootID: "root", epoch: UUID())
    let replacement = VaultCodecScope(
      accountID: "synthetic", server: server, spaceID: "space", rootID: "root", epoch: UUID())
    let owner = VaultCodecOwner(scope: scope)
    // This synthetic proof and filename also run in the standalone Apple SDK smoke.
    let proof = Data(
      "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"
        .utf8)
    let encodedName = "ap8un5letkkhetgjpn9528qi4c"
    try await owner.unlock(password: Array("potato".utf8), proof: proof, scope: scope)
    let name = try await owner.decodeName(encodedName, scope: scope)
    XCTAssertEqual(name, "école.txt")
    let ciphertext = try XCTUnwrap(
      Data(base64Encoded: "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgAlU4bLsueJe1FZKue3sKTlQ=="))
    let firstByte = try await owner.withDecodedContent(
      ciphertext, expectedPlaintextLength: 1, scope: scope
    ) { (content: borrowing VaultContentBytes) in
      content[0]
    }
    XCTAssertEqual(firstByte, 7)
    do {
      _ = try await owner.withDecodedContent(ciphertext, expectedPlaintextLength: 1, scope: scope) {
        (content: borrowing VaultContentBytes) in
        try content.plainText()
      }
      XCTFail("Binary fixture was accepted as a text preview")
    } catch VaultCodecError.invalidContent {}
    do {
      _ = try await owner.decodeName(encodedName, scope: replacement)
      XCTFail("A replacement epoch used the original codec")
    } catch VaultCodecError.unavailable {}
    await owner.seal()
    do {
      _ = try await owner.decodeName(encodedName, scope: scope)
      XCTFail("A sealed owner decoded data")
    } catch VaultCodecError.unavailable {}
    do {
      try await owner.withDecodedContent(ciphertext, expectedPlaintextLength: 1, scope: scope) {
        _ in
        XCTFail("A sealed owner returned decrypted content")
      }
      XCTFail("A sealed owner admitted content decoding")
    } catch VaultCodecError.unavailable {}
  }
  #if RAIUN_VAULT_LINKED
    func testLinkedStillImagePreviewAuthenticatesAndOwnsIndependentPixels() async throws {
      struct Fixture {
        let length: Int
        let encoded: String
        func bytes() throws -> Data {
          try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
        }
      }
      let scope = VaultCodecScope(
        accountID: "synthetic", server: URL(string: "https://vault.example.invalid")!,
        spaceID: "space", rootID: "root", epoch: UUID())
      let owner = VaultCodecOwner(scope: scope)
      let proof = Data(
        "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"
          .utf8)
      try await owner.unlock(password: Array("potato".utf8), proof: proof, scope: scope)
      // Synthetic PNG/JPEG fixtures framed and secretbox-authenticated with the public test key.
      let png = Fixture(
        length: 77,
        encoded: """
          UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxitYvAS2i/vwiyn/OTZKYj1G8c2zJZ9ZxeHV/3h4BzgZo
          WsfHMDfUAJK0yMlLoFSqL99QYZdVOuWf6z1RK/fgWjxbXBhKq555HQ2vu1h7E7/Qhg2EnR01h6uxeEq08=
          """)
      let jpeg = Fixture(
        length: 287,
        encoded: """
          UkNMT05FAAACAgMEBQYHCAkKCwwNDg8QERITFBUWFxh9xrZXzFDKckshtedZkHsrz91jVt0ZYWHapsARILlfOX
          HaTQskk2huTf9mFfAt8E3T7oiOZAUavoWzYZJXUL4Fiwoj3dcRUQFgmPO8b/LTcnhPCiPITPUjszxa73L4L6Bj
          qmYh+0LOtJTonRqSb5lvqGv9pDOCTnr105518WfCJ7NAJlpPaUZGvky53y+YVHhC+etidLRI99/neBDPF+T8nQ
          r2UeA+sSsGlxb6U+zUwcvajbWxwEdj1NtI+hNc5o9Rg9jBoSTLZXE3oGJ/wFUcDVlqI67LOpG67kx7TVlY9uHv
          /1wOTGdqh7HPYfGeLlx1lZJw3YH9FBrKBYD2TcjER/aJ+5bBUd4vHwp1XDQq5dr9HyzkrU+wN2FDtbaGhb8x6E
          g1ojTL/1AEbhLNHAY=
          """)
      let animated = Fixture(
        length: 208,
        encoded: """
          UkNMT05FAAADAgMEBQYHCAkKCwwNDg8QERITFBUWFxi+4yfKOPbp6WTky7rYWX/eWyGqQRI6tGByoYlVwbOSW2
          JJmLw/91FG5BdaBg8VdwZrEgd0Li0i2nnj2YlEBqpKYIuTmh7TP7AZi3oLzis9iTk+a8ZfjnV0voGBkhoQXnG2
          4NiN/AF+9kZibiGWcTQ18macHk/Z12R36WDaHs8+49pQtOY21t3v3x2nKGG59EAqzFzXiCtptbw9V54OCzxUJl
          AeDscuTRxdy64NcEZSat/7H70q73OcIfty5c3hpX+4PwMXFPgX0u748aqnB6Vv9y7L04S4pMddc4vgey3vmg==
          """)
      let large = Fixture(
        length: 114,
        encoded: """
          UkNMT05FAAAEAgMEBQYHCAkKCwwNDg8QERITFBUWFxh11FV0pqmMX1azNwaZOg0e4eDnS2PacZCk3zidPuVw8N
          BPPp60ggdLgd5CbgWdfi2rsxbrGO+/n0sYffyElTXONzMWXKE8C7sfz+yEzaSBPImm5MzeUpo15HwsTH12Cl0o
          B1JLcTPa+gn6CUjQ8IgRlQSkKrP0xZIfnEbOlToaULfZ
          """)
      let truncated = Fixture(
        length: 65,
        encoded: """
          UkNMT05FAAAFAgMEBQYHCAkKCwwNDg8QERITFBUWFxiyOJk+Xsa05NbNcRl/poCn50jumCa6Du7d42ohQtR6r7
          bkKDoJmD9gz5/hceFUVUbPGO0OJ/IRV+XlY4dzWbLHKRKCy1F39Sq6xkMGZs3sL0w=
          """)
      func decode(_ fixture: Fixture, as format: EncryptedStillImageFormat) async throws
        -> VaultStillImage
      {
        try await owner.withDecodedContent(
          fixture.bytes(), expectedPlaintextLength: fixture.length, scope: scope
        ) { (content: borrowing VaultContentBytes) in
          try VaultStillImage.render(content, format: format)
        }
      }
      let pngPreview = try await decode(png, as: .png)
      let jpegPreview = try await decode(jpeg, as: .jpeg)
      for (fixture, kind) in [
        (png, EncryptedStillImageFormat.jpeg), (animated, .png), (large, .png),
        (truncated, .png),
      ] {
        do {
          _ = try await decode(fixture, as: kind)
          XCTFail("The image exceeded the supported still preview format")
        } catch VaultCodecError.invalidContent {}
      }
      var tampered = try png.bytes()
      tampered[tampered.count - 1] ^= 1
      do {
        _ = try await owner.withDecodedContent(
          tampered, expectedPlaintextLength: png.length, scope: scope
        ) { (content: borrowing VaultContentBytes) in
          try VaultStillImage.render(content, format: .png)
        }
        XCTFail("A tampered encrypted file produced a bitmap")
      } catch VaultCodecError.invalidContent {}

      await owner.seal()
      // Force reading the independent bitmap after the raw codec buffer and owner are gone.
      for preview in [pngPreview, jpegPreview] {
        XCTAssertEqual(preview.bitmap.width, 2)
        XCTAssertEqual(preview.bitmap.height, 3)
        let provider = try XCTUnwrap(preview.bitmap.dataProvider)
        let pixels = try XCTUnwrap(provider.data)
        guard CFDataGetLength(pixels) >= 4 else {
          return XCTFail("The independent bitmap did not contain an RGBA pixel")
        }
        let pixel = try XCTUnwrap(CFDataGetBytePtr(pixels))
        XCTAssertGreaterThan(pixel[0], pixel[2])
        XCTAssertGreaterThan(pixel[2], pixel[1])
        XCTAssertEqual(pixel[3], 255)
      }
    }

    func testCameraJPEGAndSingleHEICAndWebPPreviewThroughAuthenticatedBytes() async throws {
      let scope = VaultCodecScope(
        accountID: "synthetic", server: URL(string: "https://vault.example.invalid")!,
        spaceID: "space", rootID: "root", epoch: UUID())
      let owner = VaultCodecOwner(scope: scope)
      let proof = Data(
        "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"
          .utf8)
      try await owner.unlock(password: Array("potato".utf8), proof: proof, scope: scope)

      // A synthetic single HEVC intra-frame in an HEIF container. The fixed
      // fixture avoids an HEIC encoder dependency on the iOS Simulator.
      let heic = try XCTUnwrap(
        Data(
          base64Encoded: """
            AAAAGGZ0eXBoZWljAAAAAG1pZjFoZWljAAABTm1ldGEAAAAAAAAAL2hkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAA
            AABQaWN0dXJlSGFuZGxlcgAAAAAOcGl0bQAAAAAAAQAAAB5pbG9jAAAAAEQAAAEAAQAAAAEAAAFuAAAAGQAAACxp
            aW5mAAAAAAABAAAAHmluZmUCAAAAAAEAAGh2YzFTeW50aGV0aWMAAAAAu2lwcnAAAACdaXBjbwAAAHFodmNDAQQI
            AAAAn6gAAAAAHvAA/P34+AAADwOgAAEAF0ABDAH//wQIAAADAJ+oAAADAAAeugJAoQABACZCAQEECAAAAwCfqAAA
            AwAAHqBCGWW6q8rwFoCAAAADAIAAAAMAhKIAAQAGRAHBc8CJAAAAFGlzcGUAAAAAAAAAIAAAABgAAAAQcGl4aQAA
            AAADCAgIAAAAFmlwbWEAAAAAAAAAAQABA4ECAwAAACFtZGF0AAAAFSgBr3j3BAP/Tz3+ltQ9JptYmUjTfA==
            """, options: .ignoreUnknownCharacters))
      let webP = try XCTUnwrap(
        Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvH8AFAAdQniLXqP+BiOh/AAA="))

      func decode(_ bytes: Data, as format: EncryptedStillImageFormat) async throws
        -> VaultStillImage
      {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(
          UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        var plaintext = bytes
        let expected = plaintext.count
        // The app's existing media encryption stages ciphertext only.
        _ = try await owner.encryptScan(&plaintext, to: staging, scope: scope)
        let ciphertext = try Data(contentsOf: staging)
        return try await owner.withDecodedContent(
          ciphertext, expectedPlaintextLength: expected, scope: scope, media: true
        ) { (content: borrowing VaultContentBytes) in
          try VaultStillImage.render(content, format: format)
        }
      }

      let jpeg = try await decode(makeCameraJPEG(), as: .jpeg)
      XCTAssertEqual(jpeg.bitmap.width, 512)
      XCTAssertEqual(jpeg.bitmap.height, 384)
      for (bytes, format) in [(heic, EncryptedStillImageFormat.heic), (webP, .webP)] {
        let image = try await decode(bytes, as: format)
        XCTAssertEqual(image.bitmap.width, 32)
        XCTAssertEqual(image.bitmap.height, 24)
        do {
          _ = try await decode(Data(bytes.dropLast()), as: format)
          XCTFail("Truncated media should not produce a preview")
        } catch VaultCodecError.invalidContent {}
      }
      do {
        _ = try await decode(heic, as: .webP)
        XCTFail("A filename should not select a decoder for another format")
      } catch VaultCodecError.invalidContent {}
      await owner.seal()
    }

    private func makeCameraJPEG() throws -> Data {
      let canvas = try XCTUnwrap(
        CGContext(
          data: nil, width: 4_032, height: 3_024, bitsPerComponent: 8, bytesPerRow: 4_032,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
      canvas.setFillColor(gray: 0.4, alpha: 1)
      canvas.fill(CGRect(x: 0, y: 0, width: 4_032, height: 3_024))
      let image = try XCTUnwrap(canvas.makeImage())
      let data = NSMutableData()
      let destination = try XCTUnwrap(
        CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
      CGImageDestinationAddImage(destination, image, nil)
      XCTAssertTrue(CGImageDestinationFinalize(destination))
      return data as Data
    }
  #endif
}
