import Foundation
import XCTest

@testable import Raiun
@testable import RaiunCore

final class AutomaticFolderBackupTests: XCTestCase {
  func testOversizedFirstFileNeedsReviewButLeavesLaterFilesEligible() throws {
    let destination = try XCTUnwrap(URL(string: "https://example.invalid/backup"))
    let limit: Int64 = 8 * 1_024 * 1_024 * 1_024
    func candidate(_ name: String, size: Int64) -> FolderBackupPreparation.Candidate {
      .init(
        source: .init(relativePath: [name], size: size, lastModified: nil),
        destination: destination.appendingPathComponent(name), usesUndatedFolder: false)
    }

    let result = AutomaticBackupLimits.folderCandidates([
      candidate("oversized.mp4", size: limit + 1),
      candidate("empty.txt", size: 0),
      candidate("at-limit.mp4", size: limit),
    ])

    XCTAssertTrue(result.needsReview)
    XCTAssertEqual(result.eligible.map(\.source.relativePath), [["empty.txt"], ["at-limit.mp4"]])
  }
}
