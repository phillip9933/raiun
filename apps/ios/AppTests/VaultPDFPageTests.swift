#if RAIUN_VAULT_LINKED
  import CoreFoundation
  import CoreGraphics
  import Foundation
  import XCTest

  @testable import Raiun

  final class VaultPDFPageTests: XCTestCase {
    func testRendersSelectedPageToIndependentBoundedBitmap() throws {
      let source = try makePDF(pageCount: 2)
      let mutableSource = NSMutableData(data: source)
      let result = try XCTUnwrap(
        VaultPDFPage.renderPDFData(mutableSource as CFData, pageNumber: 2))

      XCTAssertEqual(result.pageCount, 2)
      XCTAssertGreaterThanOrEqual(result.bitmap.width, 1)
      XCTAssertGreaterThanOrEqual(result.bitmap.height, 1)
      XCTAssertLessThanOrEqual(result.bitmap.width, 2_048)
      XCTAssertLessThanOrEqual(result.bitmap.height, 2_048)
      XCTAssertLessThanOrEqual(result.bitmap.width * result.bitmap.height, 4_000_000)
      mutableSource.resetBytes(in: NSRange(location: 0, length: mutableSource.length))
      let pixels = try XCTUnwrap(result.bitmap.dataProvider?.data)
      XCTAssertGreaterThan(CFDataGetLength(pixels), 0)
      let pixelBytes = try XCTUnwrap(CFDataGetBytePtr(pixels))
      let center =
        (result.bitmap.height / 2) * result.bitmap.bytesPerRow
        + (result.bitmap.width / 2) * 4
      guard CFDataGetLength(pixels) >= center + 4 else {
        return XCTFail("The rendered page has no center pixel")
      }
      XCTAssertGreaterThan(pixelBytes[center], pixelBytes[center + 1])
      XCTAssertGreaterThan(pixelBytes[center], pixelBytes[center + 2])
    }

    private func openFixtureVault() async throws -> (VaultCodecOwner, VaultCodecScope) {
      let scope = VaultCodecScope(
        accountID: "synthetic", server: URL(string: "https://vault.example.invalid")!,
        spaceID: "space", rootID: "root", epoch: UUID())
      let owner = VaultCodecOwner(scope: scope)
      let proof = Data(
        "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"
          .utf8)
      try await owner.unlock(password: Array("potato".utf8), proof: proof, scope: scope)
      return (owner, scope)
    }

    func testLargeScanRemainsPageBounded() async throws {
      var pdf = try makePDF(pageCount: 2)
      let marker = try XCTUnwrap(pdf.range(of: Data("startxref".utf8), options: .backwards))
      let padding = String(repeating: "% Synthetic scan padding\n", count: 14_000)
      pdf.insert(contentsOf: padding.utf8, at: marker.lowerBound)
      XCTAssertGreaterThan(pdf.count, 262_144)
      let (owner, scope) = try await openFixtureVault()
      let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: target) }
      let expected = pdf.count
      let written = try await owner.encryptScan(&pdf, to: target, scope: scope)
      XCTAssertTrue(pdf.isEmpty)
      let ciphertext = try Data(contentsOf: target)
      XCTAssertEqual(Int64(ciphertext.count), written)
      let page = try await owner.withDecodedContent(
        ciphertext, expectedPlaintextLength: expected, scope: scope, media: true
      ) { (content: borrowing VaultContentBytes) in
        try VaultPDFPage.render(content, pageNumber: 2)
      }
      await owner.seal()
      XCTAssertEqual(page.pageCount, 2)
      XCTAssertLessThanOrEqual(page.bitmap.width * page.bitmap.height, 4_000_000)
    }

    func testRejectsNonPDFMalformedAndOversizedInputs() throws {
      let nonPDF = Data("nope!".utf8) as CFData
      XCTAssertNil(VaultPDFPage.renderPDFData(nonPDF, pageNumber: 1))

      let malformed = Data("%PDF-1.7 broken".utf8) as CFData
      XCTAssertNil(VaultPDFPage.renderPDFData(malformed, pageNumber: 1))

      var oversized = Data(count: VaultCodecOwner.maximumMediaBytes + 1)
      oversized.replaceSubrange(0..<8, with: "%PDF-1.7".utf8)
      XCTAssertNil(VaultPDFPage.renderPDFData(oversized as CFData, pageNumber: 1))
    }

    func testRejectsPageOutsideDocumentAndExcessivePageCount() throws {
      let twoPages = try makePDF(pageCount: 2)
      XCTAssertNil(VaultPDFPage.renderPDFData(twoPages as CFData, pageNumber: 0))
      XCTAssertNil(VaultPDFPage.renderPDFData(twoPages as CFData, pageNumber: 3))

      let tooManyPages = try makePDF(pageCount: 101)
      XCTAssertNil(VaultPDFPage.renderPDFData(tooManyPages as CFData, pageNumber: 1))
    }

    func testRejectsEncryptedPDFWithoutRequestingPassword() throws {
      let encrypted = try makePDF(pageCount: 1, encrypted: true)
      XCTAssertNil(VaultPDFPage.renderPDFData(encrypted as CFData, pageNumber: 1))
    }

    func testRejectsPageWithUnreasonableDimensions() throws {
      let oversizedPage = try makePDF(pageCount: 1, pageSize: CGSize(width: 14_401, height: 800))
      XCTAssertNil(VaultPDFPage.renderPDFData(oversizedPage as CFData, pageNumber: 1))
    }

    func testAuthenticatesVaultPDFAndHandlesItsRotatedPage() async throws {
      let (owner, scope) = try await openFixtureVault()
      // Two synthetic colored pages. The second page has /Rotate 90.
      let bytes = try XCTUnwrap(
        Data(
          base64Encoded: """
            UkNMT05FAAAHAgMEBQYHCAkKCwwNDg8QERITFBUWFxhR7nn/bJBVWDcQCrp98cIvi93R5bn4DTi1Qpjrkg
            bje/EyhS9GYnNTxF18x49w1hR483ofEZgO1J/YGRV9rUKdiCaPzAuV7061dlTmQNopEqX73gGsmNzqGkop
            Wak1i1it08M/zPkeu0XLmHi+hfoOYhdxW3KTsL5OBPV/aUJGn4GeGjocJH+SYpWg9EjG3CPlWyYtoiAM/o
            4tuSI1ZC2/GIo3EMRcXK7XaKYLSjlXnI5XbbbGC6iiEVI/y8isWisz52GIu3BLMs0tR26dqhqzy/PuzKam
            Kr0gHod1z7jXk/c7rygMWDxKi4B6XCDRAN8vzRe8UMWaUE6Z4OuuX4IUkmgv+9nQULpdEnNG3lCt93JMTl
            LdKdH5lxrjN+EaIPcBfW7NZ18dAZ9IGIj+LGkPhTyF4i0tToFM5lLfS3Udpmui9cbDqlTFpx4O2Abnxnnc
            yGFk+iiJ2PMwGGDJ1/H/z0JNIFQAGOjYZVBmZf00L2oKIucEL2hgskWcVMefmtGxtrT1HpYrMNCBBoJAET
            6ok88W7ZMYjolIIYK2QyEk96ukBJ3gu8hF3J9lwT/DKsIlZ94Q+VpJChdC1QwdZF0WFYc96sjXHw8R6xGh
            mgHsdGmHllFbw5f7+ArZvniqAce9eU9sQsjvsERiNtxc/J8R+HRVT0WdKJYQvRj/FvSHvdIffOOV8foTRd
            b4aMW84nWa1Mpv1MZtdMFYjWsCBAN/6gO9A3gIMSO95tDzdM95t3HvSCIdXhjBaiooqWjehg5ii4YtiZ+8
            sX6JYx26vbV+WpIYa4C6ydIQJcWcmusxbRhFIx+pgzth9UoUG3nxGPCz0jeBTD17tZvJZqnDwoEja8jrXh
            E3xFPex+Hkwz9/wXysWwaTD+HeYaqzIpR0KzoP
            """, options: .ignoreUnknownCharacters))
      let rendered = try await owner.withDecodedContent(
        bytes, expectedPlaintextLength: 657, scope: scope
      ) { (content: borrowing VaultContentBytes) in
        try VaultPDFPage.render(content, pageNumber: 2)
      }
      var damaged = bytes
      damaged[damaged.count - 1] ^= 1
      do {
        _ = try await owner.withDecodedContent(
          damaged, expectedPlaintextLength: 657, scope: scope
        ) { (content: borrowing VaultContentBytes) in
          try VaultPDFPage.render(content, pageNumber: 2)
        }
        XCTFail("Tampered vault content produced a PDF page")
      } catch VaultCodecError.invalidContent {}
      await owner.seal()

      XCTAssertEqual(rendered.pageNumber, 2)
      XCTAssertEqual(rendered.pageCount, 2)
      XCTAssertLessThan(rendered.bitmap.width, rendered.bitmap.height)
      let data = try XCTUnwrap(rendered.bitmap.dataProvider?.data)
      let center =
        (rendered.bitmap.height / 2) * rendered.bitmap.bytesPerRow
        + (rendered.bitmap.width / 2) * 4
      guard CFDataGetLength(data) >= center + 4 else {
        return XCTFail("The rendered page has no center pixel")
      }
      let pixel = try XCTUnwrap(CFDataGetBytePtr(data)) + center
      XCTAssertGreaterThan(pixel[0], pixel[2])
      XCTAssertEqual(pixel[3], 255)
    }

    private func makePDF(
      pageCount: Int, pageSize: CGSize = CGSize(width: 612, height: 792), encrypted: Bool = false
    ) throws -> Data {
      let output = NSMutableData()
      let consumer = try XCTUnwrap(CGDataConsumer(data: output as CFMutableData))
      var box = CGRect(origin: .zero, size: pageSize)
      var options: [CFString: Any]?
      if encrypted {
        options = [
          kCGPDFContextUserPassword: "synthetic-user",
          kCGPDFContextOwnerPassword: "synthetic-owner",
          kCGPDFContextEncryptionKeyLength: 128,
        ]
      }
      let context = try XCTUnwrap(
        CGContext(consumer: consumer, mediaBox: &box, options.map { $0 as CFDictionary }))
      for index in 0..<pageCount {
        context.beginPDFPage(nil)
        context.setFillColor(
          index.isMultiple(of: 2)
            ? CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
            : CGColor(red: 0.8, green: 0.3, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 30, y: 30, width: pageSize.width - 60, height: pageSize.height - 60))
        context.endPDFPage()
      }
      context.closePDF()
      return output as Data
    }
  }
#endif
