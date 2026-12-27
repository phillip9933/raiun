import Foundation
import XCTest

@testable import RaiunCore

final class ExcalidrawSceneTests: XCTestCase {
  func testReadsCommonGeometryWithoutProcessingAssetsOrMarkup() throws {
    let geometry: [ExcalidrawKind] = [
      .rectangle, .diamond, .ellipse, .line, .arrow, .text, .freedraw,
    ]
    let rows =
      geometry.map { kind in
        """
        {"type":"\(kind.rawValue)","x":2,"y":3,"width":20,"height":10,"points":[[0,0],[20,10]],
        "text":"<img src='https://example.invalid'>","fontSize":16,"backgroundColor":"#FFCCAA"}
        """
      } + [
        #"{"type":"image","fileId":"asset"}"#,
        #"{"type":"iframe","link":"https://example.invalid"}"#,
        #"{"type":"rectangle","isDeleted":true}"#,
      ]
    let scene = try read(rows.joined(separator: ","))
    XCTAssertEqual(scene.elements.map(\.kind), geometry)
    XCTAssertEqual(scene.unsupportedCount, 2)
    XCTAssertEqual(scene.elements[5].text, "<img src='https://example.invalid'>")
    XCTAssertEqual(scene.elements[3].points, [.init(x: 0, y: 0), .init(x: 20, y: 10)])
  }

  func testRotatedBoundsIncludeTheWholePathAndStrokes() throws {
    let scene = try read(
      """
      {"type":"rectangle","x":0,"y":0,"width":20,"height":10,"angle":1.5707963267948966,"strokeWidth":2},
      {"type":"line","x":30,"y":4,"width":3,"height":0,"points":[[-2,0],[8,0]],"strokeWidth":2}
      """)
    XCTAssertEqual(scene.minX, 4, accuracy: 0.000001)
    XCTAssertEqual(scene.minY, -6, accuracy: 0.000001)
    XCTAssertEqual(scene.width, 35, accuracy: 0.000001)
    XCTAssertEqual(scene.height, 22, accuracy: 0.000001)
    XCTAssertEqual(try read(#"{"type":"image"}"#).width, 1)
  }

  func testRejectsBrokenAndOverBudgetScenes() {
    let nested = String(repeating: "[", count: 30) + "0" + String(repeating: "]", count: 30)
    let broken = [
      #"{"type":"rectangle","x":true,"y":0,"width":20,"height":10}"#,
      #"{"type":"rectangle","x":"1","y":0,"width":20,"height":10}"#,
      #"{"type":"rectangle","x":100001,"y":0,"width":20,"height":10}"#,
      #"{"type":"ellipse","x":0,"y":0,"width":0,"height":10}"#,
      #"{"type":"arrow","x":0,"y":0,"width":1,"height":1,"points":[[0,0],[0,1,2]]}"#,
      #"{"type":"rectangle","x":0,"y":0,"width":20,"height":10,"strokeColor":"url(https://example.invalid)"}"#,
      Array(repeating: #"{"type":"image"}"#, count: 257).joined(separator: ","),
      """
      {"type":"image","data":\(nested)}
      """,
    ]
    for row in broken { XCTAssertThrowsError(try read(row)) }
    XCTAssertThrowsError(try read("", version: "3"))
    XCTAssertThrowsError(try ExcalidrawScene.read(Data(count: ExcalidrawScene.maximumBytes + 1)))
  }

  private func read(_ rows: String, version: String = "2") throws -> ExcalidrawScene {
    try ExcalidrawScene.read(
      Data(
        """
        {"type":"excalidraw","version":\(version),"elements":[\(rows)],"files":{"asset":{"dataURL":"https://example.invalid"}}}
        """.utf8))
  }
}
