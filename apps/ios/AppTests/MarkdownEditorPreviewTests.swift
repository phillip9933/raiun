import Foundation
import XCTest

@testable import Raiun

final class MarkdownEditorPreviewTests: XCTestCase {
  func testPreviewEligibilityIsLimitedToMarkdownExtensions() {
    for name in ["README.md", "Notes.MARKDOWN", "report.final.Md"] {
      XCTAssertTrue(MarkdownPreviewBlock.supports(fileName: name), name)
    }
    for name in ["README", "notes.md.txt", "notes.txt", "page.html", "metadata.json"] {
      XCTAssertFalse(MarkdownPreviewBlock.supports(fileName: name), name)
    }
    XCTAssertTrue(MarkdownPreviewBlock.render("\n \t").isEmpty)
  }

  func testPreviewRendersHeadingEmphasisListAndCode() throws {
    let source = """
      # Release notes

      **Important:** inline `code`.

      - First
      - Second

      1. Numbered

      ```
      keep **this** literal
      ```
      """
    let blocks = MarkdownPreviewBlock.render(source)
    let heading = try XCTUnwrap(blocks.first)
    XCTAssertEqual(heading.kind, .heading(1))
    XCTAssertEqual(String(heading.content.characters), "Release notes")
    XCTAssertEqual(blocks.compactMap(\.marker), ["•", "•", "1."])
    XCTAssertTrue(
      blocks.contains { block in
        block.content.runs.contains {
          $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        }
      })
    let code = try XCTUnwrap(blocks.first { $0.kind == .code })
    XCTAssertTrue(String(code.content.characters).contains("keep **this** literal"))
  }

  func testLinksImagesAndHTMLNeverReachPreviewAsActiveAttributes() {
    let source = """
      [Visible link](https://link.invalid/private)
      ![Visible image description](https://image.invalid/private.png)
      <https://autolink.invalid/private>
      <a href="https://html.invalid/private">HTML text</a>
      <img src="https://html.invalid/private.png">
      """
    let blocks = MarkdownPreviewBlock.render(source)
    let visible = blocks.map { String($0.content.characters) }.joined(separator: "\n")
    XCTAssertTrue(visible.contains("Visible link"))
    XCTAssertFalse(visible.contains("https://link.invalid/private"))
    XCTAssertFalse(visible.contains("https://image.invalid/private.png"))
    for block in blocks {
      for run in block.content.runs {
        XCTAssertNil(run.link)
        XCTAssertNil(run.imageURL)
        XCTAssertNil(run.presentationIntent)
        XCTAssertFalse(run.inlinePresentationIntent?.contains(.inlineHTML) == true)
        XCTAssertFalse(run.inlinePresentationIntent?.contains(.blockHTML) == true)
      }
    }
  }
}
