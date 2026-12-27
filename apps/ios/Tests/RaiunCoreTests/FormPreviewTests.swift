import Foundation
import XCTest

@testable import RaiunCore

final class FormPreviewTests: XCTestCase {
  func testReadsAllTypesAndOnlyProjectsActiveFormText() throws {
    let supported = [
      "text", "textarea", "number", "email", "url", "radio", "checkbox",
      "select", "boolean", "date", "time", "file",
    ]
    let options = #","options":[{"id":"yes","label":"Yes"},{"id":"no","label":"No"}]"#
    let rows = supported.map { field($0, $0, added: $0 == "radio" ? options : "") }
    let preview = try read(rows.joined(separator: ","))
    XCTAssertEqual(preview.title, "Event")
    XCTAssertEqual(preview.description, "Choose a time.")
    XCTAssertEqual(preview.fields.map(\.type), supported)
    XCTAssertEqual(preview.fields[5].options, ["Yes", "No"])
    XCTAssertEqual(
      preview.fields.first,
      FormPreviewField(
        label: "Label", description: "Help", type: "text", required: true, options: []))
  }

  func testRefusesUnsupportedSchemaUnknownTypesAndRepeatedIDs() {
    let invalid = [
      field("same", "text") + "," + field("same", "number"),
      field("question", "unknown"),
      field(
        "question", "radio", added: #","options":[{"id":"x","label":"A"},{"id":"x","label":"B"}]"#),
      field("question", "text").replacingOccurrences(of: "true", with: "1"),
      field("question", "text").replacingOccurrences(of: "true", with: #""true""#),
      field("question", "text").replacingOccurrences(
        of: "Label", with: String(repeating: "a", count: 513)),
    ]
    for rows in invalid { XCTAssertThrowsError(try read(rows)) }
    XCTAssertThrowsError(try read("", version: #""1""#))
    XCTAssertThrowsError(try read("", version: "2"))
  }

  func testBoundsFormShapeBeforeExposingAnyPreview() {
    let rows = (0..<257).map { field(String($0), "text") }.joined(separator: ",")
    XCTAssertThrowsError(try read(rows))
    let nested = String(repeating: "[", count: 20) + "0" + String(repeating: "]", count: 20)
    XCTAssertThrowsError(try read(field("one", "text", added: ",\"nested\":\(nested)")))
    XCTAssertThrowsError(try FormPreview.read(Data(count: FormPreview.maximumBytes + 1)))
  }

  func testAcceptsTheUpstreamOptionLimitAndRefusesTheNextOption() throws {
    func choices(_ count: Int) -> String {
      let options = (0..<count).map { index in
        """
        {"id":"\(index)","label":"Option \(index)"}
        """
      }.joined(separator: ",")
      return field("question", "select", added: ",\"options\":[\(options)]")
    }

    XCTAssertEqual(try read(choices(200)).fields.first?.options.count, 200)
    XCTAssertThrowsError(try read(choices(201)))
  }

  private func field(_ id: String, _ type: String, added: String = "") -> String {
    """
    {"id":"\(id)","type":"\(type)","label":"Label","description":"Help","required":true\(added)}
    """
  }

  private func read(_ rows: String, version: String = "1") throws -> FormPreview {
    try FormPreview.read(
      Data(
        """
        {"schemaVersion":\(version),"title":"Event","description":"Choose a time.","fields":[\(rows)],
        "archivedFields":[{"id":"former","type":"unsupported"}],"settings":{},
        "publication":{"token":"synthetic-not-a-credential","url":"https://example.invalid"}}
        """.utf8))
  }
}
