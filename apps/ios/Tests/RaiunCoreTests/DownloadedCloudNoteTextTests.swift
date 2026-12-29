import Foundation
import RaiunCore
import XCTest

final class DownloadedCloudNoteTextTests: XCTestCase {
  func testConcatenatesAdjacentRunsAndSeparatesBreaksAndBlocks() throws {
    let note = """
      {"type":"doc","content":[{"type":"heading","attrs":{"level":1},"content":[
        {"type":"text","text":"Visible "},{"type":"text","text":"title","marks":[{"type":"bold"}]}]},
        {"type":"paragraph","content":[{"type":"text","text":"First"},{"type":"hardBreak"},
          {"type":"text","text":"Second"}]},
        {"type":"image","attrs":{"src":"https://private.invalid","alt":"Excluded"}}]}
      """
    XCTAssertEqual(
      try DownloadedCloudNoteText.searchableText(Data(note.utf8)),
      "Visible title\nFirst\nSecond\n\n\n")
  }

  func testRefusesMalformedUnknownDuplicateAndUnboundedDocuments() {
    let text = #"{"type":"text","text":"visible"}"#
    let valid = #"{"type":"doc","content":[\#(text)]}"#
    let tooDeep =
      #"{"type":"doc","content":["#
      + String(repeating: #"{"type":"blockquote","content":["#, count: 33)
      + text + String(repeating: "]}", count: 34)
    for source in [
      text, String(valid.dropLast()), valid + valid, tooDeep,
      valid + String(repeating: " ", count: VersionedCloudNote.maximumBytes),
      valid.replacingOccurrences(of: #""type":"text""#, with: #""type":"unrecognized""#),
      valid.replacingOccurrences(
        of: #""text":"visible""#, with: #""text":"visible","t\u0065xt":"other""#),
    ] {
      XCTAssertThrowsError(try DownloadedCloudNoteText.searchableText(Data(source.utf8)))
    }
  }
}
