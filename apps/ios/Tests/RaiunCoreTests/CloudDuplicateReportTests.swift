import Foundation
import XCTest

@testable import RaiunCore

final class CloudDuplicateReportTests: XCTestCase {
  private let sha256 = String(repeating: "a", count: 64)
  private let sha1 = String(repeating: "b", count: 40)
  private let md5 = String(repeating: "c", count: 32)

  func testEqualDigestsRemainInSeparateSizeBucketsOrderedByBytes() throws {
    let small = [file("smaller-first", size: 2), file("smaller-second", size: 2)]
    let large = [file("larger-first", size: 4), file("larger-second", size: 4)]
    let rows = [small[0], large[0], small[1], large[1]]
    let checksums = Dictionary(
      uniqueKeysWithValues: rows.map { (Data($0.id.utf8), ["SHA-256": sha256]) })

    let report = try CloudDuplicateReport.compare(candidates: rows, checksums: checksums)

    XCTAssertEqual(report.groups, [large, small])
    XCTAssertEqual(report.skipped, 0)
  }

  func testSharedWeakDigestCannotExpandStrongerPair() throws {
    let rows = [file("one"), file("two"), file("three")]
    let report = try CloudDuplicateReport.compare(
      candidates: rows,
      checksums: [
        Data("one".utf8): ["SHA-256": sha256, "SHA-1": sha1, "MD5": md5],
        Data("two".utf8): ["SHA-256": sha256, "SHA-1": sha1, "MD5": md5],
        Data("three".utf8): ["SHA-1": sha1],
      ])

    XCTAssertEqual(report.groups, [[rows[0], rows[1]]])
    XCTAssertEqual(report.matches.map(\.algorithm), ["SHA-256"])
    XCTAssertEqual(report.skipped, 0)
  }

  func testAnyDisagreementAmongSharedAlgorithmsVetoesGroup() throws {
    let rows = [file("one"), file("two")]
    for conflictingEvidence in [
      ["SHA-256": String(repeating: "d", count: 64), "MD5": md5],
      ["SHA-256": sha256, "MD5": String(repeating: "d", count: 32)],
    ] {
      let report = try CloudDuplicateReport.compare(
        candidates: rows,
        checksums: [
          Data("one".utf8): ["SHA-256": sha256, "MD5": md5], Data("two".utf8): conflictingEvidence,
        ])

      XCTAssertTrue(report.groups.isEmpty)
      XCTAssertEqual(report.skipped, 0)
    }
  }

  func testEqualSizedOverlappingGroupsPreferStrongerAlgorithm() throws {
    let first = file("first")
    let bridge = file("bridge")
    let last = file("last")
    let report = try CloudDuplicateReport.compare(
      candidates: [last, bridge, first],
      checksums: [
        Data("first".utf8): ["SHA-256": sha256],
        Data("bridge".utf8): ["SHA-256": sha256, "MD5": md5],
        Data("last".utf8): ["MD5": md5],
      ])

    XCTAssertEqual(report.groups, [[bridge, first]])
    XCTAssertEqual(report.skipped, 0)
  }

  func testMissingAndIncomparableChecksumsAreSkippedButDifferentDigestsAreComparable() throws {
    let report = try CloudDuplicateReport.compare(
      candidates: [file("one"), file("two"), file("isolated"), file("empty"), file("missing")],
      checksums: [
        Data("one".utf8): ["SHA-256": sha256],
        Data("two".utf8): ["SHA-256": String(repeating: "d", count: 64)],
        Data("isolated".utf8): ["SHA-1": sha1], Data("empty".utf8): [:],
      ])

    XCTAssertTrue(report.groups.isEmpty)
    XCTAssertEqual(report.skipped, 3)
  }

  func testSoleVerifiedFileDoesNotCountAsSkipped() throws {
    let report = try CloudDuplicateReport.compare(
      candidates: [file("verified"), file("missing")],
      checksums: [Data("verified".utf8): ["MD5": md5]])

    XCTAssertTrue(report.groups.isEmpty)
    XCTAssertEqual(report.skipped, 1)
  }

  func testStrongerDigestWinsOverLargerWeakGroupAndZeroByteFilesAreExcluded() throws {
    let strongA = file("strong-a")
    let strongB = file("strong-b")
    let weakA = file("weak-a")
    let weakB = file("weak-b")
    let weakC = file("weak-c")
    let report = try CloudDuplicateReport.compare(
      candidates: [
        strongA, strongB, weakA, weakB, weakC, file("zero-a", size: 0), file("zero-b", size: 0),
      ],
      checksums: [
        Data("strong-a".utf8): ["SHA-256": sha256, "MD5": md5],
        Data("strong-b".utf8): ["SHA-256": sha256, "MD5": md5],
        Data("weak-a".utf8): ["MD5": md5], Data("weak-b".utf8): ["MD5": md5],
        Data("weak-c".utf8): ["MD5": md5],
        Data("zero-a".utf8): ["SHA-256": sha256], Data("zero-b".utf8): ["SHA-256": sha256],
      ])

    XCTAssertEqual(report.groups, [[strongA, strongB], [weakA, weakB, weakC]])
    XCTAssertEqual(report.matches.map(\.algorithm), ["SHA-256", "MD5"])
    XCTAssertEqual(report.skipped, 0)
  }

  func testCancelledComparisonThrowsEvenWithoutCandidates() async {
    let comparison = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try CloudDuplicateReport.compare(candidates: [], checksums: [:])
    }

    do {
      _ = try await comparison.value
      XCTFail("Cancelled comparison returned a report")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
  }

  private func file(_ id: String, size: Int64 = 8) -> CloudItem {
    CloudItem(
      id: id, name: id, url: URL(string: "https://cloud.example.test/\(id)")!, isFolder: false,
      size: size, modifiedAt: nil, etag: "\"version\"")
  }
}
