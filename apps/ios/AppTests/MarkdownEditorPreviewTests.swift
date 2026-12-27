import Foundation
import XCTest

@testable import Raiun

final class MarkdownEditorPreviewTests: XCTestCase {
  func testReaderExposesOnlyLineNumbersForSourceNavigation() {
    let blocks = MarkdownPreviewBlock.render("# First\n\nSecond paragraph.\n\n## Third")
    XCTAssertEqual(blocks.compactMap(\.sourceLine), [1, 3, 5])
    for block in blocks {
      XCTAssertTrue(block.content.runs.allSatisfy { $0.markdownSourcePosition == nil })
    }
  }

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

  func testTablesKeepTheirRowsColumnsAndBlockOrder() throws {
    let source = #"""
      # Inventory

      | Item | Label | Count |
      | :--- | :---: | ---: |
      | A \| B | | 2 |
      | C | **In stock** | 12 |

      A paragraph between tables.

      > | Next |
      > | --- |
      > | Row |

      ```
      | Literal |
      | --- |
      ```
      """#
    let blocks = MarkdownPreviewBlock.render(source)
    XCTAssertEqual(blocks.first?.kind, .heading(1))
    XCTAssertEqual(blocks.last?.kind, .code)
    let tables = blocks.indices.filter { index in
      if case .table = blocks[index].kind { return true }
      return false
    }
    XCTAssertEqual(tables.count, 2)
    let first = try XCTUnwrap(tables.first)
    let second = try XCTUnwrap(tables.last)
    let paragraph = try XCTUnwrap(
      blocks.firstIndex { String($0.content.characters) == "A paragraph between tables." })
    XCTAssertLessThan(first, paragraph)
    XCTAssertGreaterThan(second, paragraph)
    XCTAssertTrue(blocks[second].quoted)
    let table = try unwrapTable(from: blocks[first])
    XCTAssertEqual(table.columns.map(\.alignment), [.left, .center, .right])
    XCTAssertEqual(table.rows.map(\.isHeader), [true, false, false])
    XCTAssertEqual(table.heading(for: 0).map { String($0.characters) }, "Item")
    let firstRow = try XCTUnwrap(table.rows.dropFirst().first)
    XCTAssertEqual(firstRow.cells[0].map { String($0.characters) }, "A | B")
    XCTAssertTrue(firstRow.cells[1]?.characters.allSatisfy(\.isWhitespace) ?? true)
    XCTAssertEqual(firstRow.cells[2].map { String($0.characters) }, "2")
    let emphasized = try XCTUnwrap(table.rows.last?.cells[1])
    XCTAssertEqual(String(emphasized.characters), "In stock")
    XCTAssertTrue(
      emphasized.runs.contains {
        $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
      })
  }

  func testTableLinksImagesAndHTMLStayInert() throws {
    let source = """
      | Link | Image | HTML |
      | --- | --- | --- |
      | [Visible link](https://link.invalid/private) | ![Visible image](https://image.invalid/private.png) | <b>Visible HTML</b> |
      """
    let table = try unwrapTable(from: MarkdownPreviewBlock.render(source).first)
    let cells = try XCTUnwrap(table.rows.last?.cells)
    XCTAssertEqual(cells[0].map { String($0.characters) }, "Visible link")
    XCTAssertEqual(cells[1].map { String($0.characters) }, "Visible image")
    XCTAssertTrue(cells[2].map { String($0.characters).contains("Visible HTML") } ?? false)
    for cell in cells.values {
      for run in cell.runs {
        XCTAssertNil(run.link)
        XCTAssertNil(run.imageURL)
        XCTAssertNil(run.presentationIntent)
        XCTAssertFalse(run.inlinePresentationIntent?.contains(.inlineHTML) == true)
      }
    }
  }

  func testOversizedTablesKeepTheirLastRowAndColumn() throws {
    let rows = (1...80).map { "| Value \($0) |" }
    let tallSource = (["| Header |", "| --- |"] + rows).joined(separator: "\n")
    let tall = try unwrapTable(from: MarkdownPreviewBlock.render(tallSource).first)
    XCTAssertFalse(tall.fitsGrid)
    XCTAssertEqual(tall.rows.last?.cells[0].map { String($0.characters) }, "Value 80")

    let titles = (1...17).map { "Column \($0)" }
    let dividers = Array(repeating: "---", count: titles.count)
    let wideSource = [titles, dividers, titles].map { "| " + $0.joined(separator: " | ") + " |" }
      .joined(separator: "\n")
    let wide = try unwrapTable(from: MarkdownPreviewBlock.render(wideSource).first)
    XCTAssertFalse(wide.fitsGrid)
    XCTAssertEqual(wide.rows.last?.cells[16].map { String($0.characters) }, "Column 17")
  }

  private func unwrapTable(from block: MarkdownPreviewBlock?) throws -> MarkdownPreviewBlock.Table {
    let table: MarkdownPreviewBlock.Table?
    if case .table(let parsedTable) = block?.kind {
      table = parsedTable
    } else {
      table = nil
    }
    return try XCTUnwrap(table, "Expected a table preview")
  }
}
