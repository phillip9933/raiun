import Foundation
import XCTest
import zlib

@testable import RaiunCore

final class DrawioSceneTests: XCTestCase {
  func testReadsGeometryAndPlainLabelsWhileCountingOmissions() throws {
    let model = graph(
      """
      <object id="a" label="Plan &amp; review" link="https://example.invalid">
        <mxCell parent="1" vertex="1" style="fillColor=#FFCCAA">
          <mxGeometry x="-20" y="10" width="70" height="30" as="geometry"/>
        </mxCell>
      </object>
      <mxCell id="b" parent="1" vertex="1" value="&lt;script&gt;omit&lt;/script&gt;" style="ellipse;html=1">
        <mxGeometry x="80" y="40" width="40" height="20" as="geometry"/>
      </mxCell>
      <mxCell id="c" parent="1" vertex="1" style="rhombus;fillColor=none">
        <mxGeometry x="140" y="5" width="20" height="20" as="geometry"/>
      </mxCell>
      <mxCell id="edge" parent="1" edge="1" source="a" target="b" style="endArrow=none">
        <mxGeometry relative="1" as="geometry">
          <Array as="points"><mxPoint x="60" y="25"/></Array>
        </mxGeometry>
      </mxCell>
      <mxCell id="image" parent="1" vertex="1" style="shape=image;image=https://example.invalid">
        <mxGeometry width="99" height="99" as="geometry"/>
      </mxCell>
      <mxCell id="hidden" parent="0" visible="0"/>
      <mxCell id="hidden-shape" parent="hidden" vertex="1">
        <mxGeometry width="99" height="99" as="geometry"/>
      </mxCell>
      """)
    let scene = try read(
      #"<?xml version="1.0" encoding="UTF-8"?><mxfile><diagram>\#(model)</diagram><diagram/></mxfile>"#
    )
    XCTAssertEqual(scene.elements.map(\.kind), [.line, .rectangle, .ellipse, .diamond, .text])
    XCTAssertEqual(scene.unsupportedCount, 5)
    XCTAssertEqual(scene.elements.last?.text, "Plan & review")
    XCTAssertEqual(scene.elements[1].fillColor, "#FFCCAA")
    XCTAssertEqual(scene.elements[3].fillColor, "transparent")
    let connector = try XCTUnwrap(scene.elements.first)
    XCTAssertEqual(connector.points.count, 3)
    assertPoint(connector, 0, x: 50, y: 25)
    assertPoint(connector, 1, x: 60, y: 25)
    assertPoint(connector, 2, x: 87.506_099_048_911_52, y: 42.191_311_905_569_69)
    XCTAssertEqual(scene.minX, -20.5)
    XCTAssertEqual(scene.width, 181)
    XCTAssertEqual(try read(model).unsupportedCount, 4)
  }

  func testClipsStraightArrowToRectangleAndDiamondBoundaries() throws {
    let model = graph(
      vertex("rectangle", x: 0, y: 0) + vertex("diamond", x: 80, y: 40, style: "rhombus")
        + edge("connector", attributes: #"source="rectangle" target="diamond""#))
    let connector = try XCTUnwrap(read(model).elements.first)
    XCTAssertEqual(connector.kind, .arrow)
    XCTAssertEqual(connector.points.count, 2)
    assertPoint(connector, 0, x: 40, y: 20)
    assertPoint(connector, 1, x: 90, y: 45)
  }

  func testClipsTowardWaypointAndKeepsExplicitEndpoints() throws {
    let model = graph(
      vertex("rectangle", x: 0, y: 0)
        + edge(
          "mixed", attributes: #"source="rectangle""#,
          points: """
            <mxPoint as="targetPoint" x="80" y="70"/>
            <Array as="points">
              <mxPoint x="20" y="10"/><mxPoint x="20" y="40"/><mxPoint x="20" y="40"/>
            </Array>
            """)
        + edge(
          "free", attributes: "",
          points: """
            <mxPoint as="sourcePoint" x="120" y="5"/>
            <mxPoint as="targetPoint" x="160" y="30"/>
            """))
    let elements = try read(model).elements
    XCTAssertEqual(elements.count, 3)
    let mixed = try XCTUnwrap(elements.first)
    let free = try XCTUnwrap(elements.dropFirst().first)
    XCTAssertEqual(mixed.points.count, 3)
    assertPoint(mixed, 0, x: 20, y: 20)
    assertPoint(mixed, 1, x: 20, y: 40)
    assertPoint(mixed, 2, x: 80, y: 70)
    XCTAssertEqual(free.points.count, 2)
    assertPoint(free, 0, x: 120, y: 5)
    assertPoint(free, 1, x: 160, y: 30)
  }

  func testKeepsExistingProjectionForOverlappingAndUnsupportedAttachments() throws {
    let model = graph(
      vertex("a", x: 0, y: 0) + vertex("b", x: 30, y: 0)
        + vertex("c", x: 100, y: 0, style: "rotation=45")
        + edge("overlap", attributes: #"source="a" target="b""#)
        + edge("anchored", attributes: #"source="a" target="c" style="exitX=1;exitY=0""#)
        + edge("curved", attributes: #"source="a" target="c" style="curved=1""#))
    let connectors = try read(model).elements.prefix(3)
    XCTAssertEqual(connectors.map(\.kind), [.arrow, .arrow, .arrow])
    for (element, targetX) in Swift.zip(connectors, [50.0, 120.0, 120.0]) {
      assertPoint(element, 0, x: 20, y: 10)
      assertPoint(element, 1, x: targetX, y: 10)
    }
  }

  private func vertex(_ id: String, x: Int, y: Int, style: String = "") -> String {
    """
    <mxCell id="\(id)" parent="1" vertex="1" style="\(style)">
      <mxGeometry x="\(x)" y="\(y)" width="40" height="20" as="geometry"/>
    </mxCell>
    """
  }

  private func edge(_ id: String, attributes: String, points: String = "") -> String {
    """
    <mxCell id="\(id)" parent="1" edge="1" \(attributes)>
      <mxGeometry relative="1" as="geometry">\(points)</mxGeometry>
    </mxCell>
    """
  }

  private func assertPoint(
    _ element: ExcalidrawElement, _ index: Int, x: Double, y: Double,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    guard element.points.indices.contains(index) else {
      return XCTFail("Missing connector point \(index)", file: file, line: line)
    }
    XCTAssertEqual(element.x + element.points[index].x, x, accuracy: 1e-8, file: file, line: line)
    XCTAssertEqual(element.y + element.points[index].y, y, accuracy: 1e-8, file: file, line: line)
  }

  func testReadsDrawioRawDeflateWithAnEncodedUnicodeLabel() throws {
    let scene = try read(page(Self.compressed))
    XCTAssertEqual(scene.elements.map(\.kind), [.rectangle, .text])
    XCTAssertEqual(scene.elements.last?.text, "雨 + 100%")
    XCTAssertEqual(scene.unsupportedCount, 0)
  }

  func testRejectsMalformedExternalAndOverBudgetXMLBeforeRendering() throws {
    let deep = String(repeating: "<nested>", count: 24) + String(repeating: "</nested>", count: 24)
    let many = String(repeating: "<node/>", count: 4_096)
    let excessCells = String(repeating: "<mxCell/>", count: 256)
    let model = graph("")
    let invalid = [
      #"<!DOCTYPE mxGraphModel SYSTEM "https://example.invalid/no-access">\#(model)"#,
      #"<!DOCTYPE mxGraphModel [<!ENTITY x "value">]>\#(model)"#,
      #"<?xml version="1.0" encoding="UTF-16"?>\#(model)"#,
      #"<?xml-stylesheet href="https://example.invalid/no-access"?>\#(model)"#,
      "<mxGraphModel><root/></mxGraphModel><mxGraphModel/>",
      graph(#"<mxCell id="0"/>"#),
      graph(deep),
      graph(excessCells),
      "<mxfile><diagram>\(model)</diagram><diagram>\(many)</diagram></mxfile>",
    ]
    for row in invalid {
      XCTAssertThrowsError(try read(row)) {
        XCTAssertEqual($0 as? DrawioSceneError, .invalidDrawing)
      }
    }
    let utf16 = try XCTUnwrap(model.data(using: .utf16))
    XCTAssertThrowsError(try DrawioScene.read(utf16))
    XCTAssertThrowsError(
      try DrawioScene.read(Data(repeating: 0, count: DrawioScene.maximumBytes + 1)))
  }

  func testRejectsInvalidAndOversizedCompressedPages() throws {
    let raw = try XCTUnwrap(Data(base64Encoded: Self.compressed))
    let model = graph("")
    let dtd = #"<!DOCTYPE mxGraphModel SYSTEM "https://example.invalid/no-access">\#(model)"#
    let invalid = [
      "%%%%",
      "U3V3BwA=",  // %GG
      "U3VzAwA=",  // %FF
      (raw + Data([0])).base64EncodedString(),
      try zip(Data(repeating: 97, count: DrawioScene.maximumBytes + 1)),
      try zip(Data(dtd.utf8)),
    ]
    for row in invalid {
      XCTAssertThrowsError(try read(page(row))) {
        XCTAssertEqual($0 as? DrawioSceneError, .invalidDrawing)
      }
    }
  }

  private func zip(_ bytes: Data) throws -> String {
    var stream = z_stream()
    guard
      deflateInit2_(
        &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, zlibVersion(),
        Int32(MemoryLayout<z_stream>.size)) == Z_OK
    else { throw DrawioSceneError.invalidDrawing }
    defer { deflateEnd(&stream) }
    var encoded = Data(count: Int(deflateBound(&stream, uLong(bytes.count))))
    let status = bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
      stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
      stream.avail_in = uInt(input.count)
      defer { stream.next_in = nil }
      return encoded.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
        stream.next_out = output.bindMemory(to: UInt8.self).baseAddress
        stream.avail_out = uInt(output.count)
        defer { stream.next_out = nil }
        return deflate(&stream, Z_FINISH)
      }
    }
    XCTAssertEqual(status, Z_STREAM_END)
    return Data(encoded.prefix(Int(stream.total_out))).base64EncodedString()
  }

  private func graph(_ content: String) -> String {
    #"<mxGraphModel><root><mxCell id="0"/><mxCell id="1" parent="0"/>\#(content)</root></mxGraphModel>"#
  }

  private func page(_ content: String) -> String {
    "<mxfile><diagram>\(content)</diagram></mxfile>"
  }

  private func read(_ xml: String) throws -> ExcalidrawScene {
    try DrawioScene.read(Data(xml.utf8))
  }

  private static let compressed =
    "jVDRCoMwEPuavJ9XBvo4nfq0jyh4WKGu0nWb+/uh7SYyBnu7JOQSAlWNc+v1ZM6uEwtVQ1XeuRCvca7EWjANHdQJzARmcPNDzVaVJu3lEv4x6G9D+"
    + "nEXH2TeU9reJDKoCxQljjmWgBJMGRH4sEgpqRU3SvBPMD2GLphozGMfMjL0JiWqxOlrxP3HuTUHN6n8G24jrdpuwxc="
}
