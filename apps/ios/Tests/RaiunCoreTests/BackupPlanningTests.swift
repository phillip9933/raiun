import Foundation
import XCTest

@testable import RaiunCore

final class BackupExclusionsTests: XCTestCase {
  func testPatternLinesMatchAndroidBlankLineNormalizationExactly() throws {
    let patterns = "\r\n \t\r*.tmp\r\nCache/\r\n\u{0085}\n"
    XCTAssertEqual(BackupExclusions.patternLines(patterns), ["*.tmp", "Cache/", "\u{0085}"])
    XCTAssertThrowsError(try BackupExclusions(patterns: "\u{0085}")) {
      XCTAssertEqual($0 as? BackupPlanningError, .invalidRules)
    }
  }

  func testAndroidBasenameDirectoryPruningAndCaseSensitiveFixtures() throws {
    let exclusions = try BackupExclusions(patterns: "*.tmp\ncache/")
    XCTAssertTrue(try exclusions.excludes(relativePath: "folder/file.tmp", isDirectory: false))
    XCTAssertFalse(try exclusions.excludes(relativePath: "folder/file.TMP", isDirectory: false))
    XCTAssertTrue(
      try exclusions.excludes(relativePath: "a/cache/deep/photo.jpg", isDirectory: false))
    XCTAssertFalse(try exclusions.excludes(relativePath: "a/cache", isDirectory: false))
    XCTAssertTrue(try exclusions.excludes(relativePath: "a/cache", isDirectory: true))
  }

  func testAndroidAnchoredSlashAndZeroOrManyGlobstarDirectories() throws {
    let exclusions = try BackupExclusions(patterns: "private/*.jpg\nimages/**/draft?.jpg")
    let cases: [(String, Bool)] = [
      ("private/a.jpg", true), ("nested/private/a.jpg", false), ("private/deep/a.jpg", false),
      ("images/draft1.jpg", true), ("images/2026/oct/draft2.jpg", true),
      ("images/2026/oct/draft22.jpg", false),
    ]
    for (path, expected) in cases {
      XCTAssertEqual(try exclusions.excludes(relativePath: path, isDirectory: false), expected)
    }
  }

  func testAndroidLiteralThumbnailAndExcludedAncestors() throws {
    let exclusions = try BackupExclusions(patterns: "private/\n.thumbnail")
    XCTAssertTrue(try exclusions.excludes(relativePath: "private", isDirectory: true))
    XCTAssertTrue(
      try exclusions.excludes(relativePath: "private/deep/file.jpg", isDirectory: false))
    XCTAssertFalse(try exclusions.excludes(relativePath: "private", isDirectory: false))
    XCTAssertTrue(
      try exclusions.excludes(relativePath: "nested/.thumbnail/x.jpg", isDirectory: false))
    XCTAssertTrue(try exclusions.excludes(relativePath: "nested/.thumbnail", isDirectory: false))
    XCTAssertFalse(try exclusions.excludes(relativePath: "nested/.THUMBNAIL", isDirectory: true))
    XCTAssertFalse(
      try BackupExclusions(patterns: "").excludes(relativePath: "a", isDirectory: false))
  }

  func testRulesHaveNoCommentNegationOrCharacterClassSyntaxAndKeepLiteralSpaces() throws {
    let exclusions = try BackupExclusions(patterns: "\r\n \t\r#note\r!keep\n[ab].txt\n file ")
    for path in ["#note", "!keep", "[ab].txt", " file "] {
      XCTAssertTrue(try exclusions.excludes(relativePath: path, isDirectory: false))
    }
    for path in ["note", "keep", "a.txt", "file"] {
      XCTAssertFalse(try exclusions.excludes(relativePath: path, isDirectory: false))
    }
  }

  func testUnicodeMatchingUsesAndroidUTF16UnitsWithoutCanonicalFolding() throws {
    let one = try BackupExclusions(patterns: "?.txt")
    let two = try BackupExclusions(patterns: "??.txt")
    XCTAssertFalse(try one.excludes(relativePath: "😀.txt", isDirectory: false))
    XCTAssertTrue(try two.excludes(relativePath: "😀.txt", isDirectory: false))
    let literal = try BackupExclusions(patterns: "caf\u{00e9}.txt")
    XCTAssertTrue(try literal.excludes(relativePath: "caf\u{00e9}.txt", isDirectory: false))
    XCTAssertFalse(try literal.excludes(relativePath: "cafe\u{0301}.txt", isDirectory: false))
    XCTAssertThrowsError(try BackupExclusions(patterns: String(repeating: "😀", count: 128)))
  }

  func testAndroidInvalidRuleAndCountLengthBoundaries() throws {
    let invalid = [
      "/absolute", "folder//file", "a/../b", "a\\b", "/", "a\u{0000}b", "a\u{0085}b",
      String(repeating: "a", count: 256), Array(repeating: "a", count: 101).joined(separator: "\n"),
      String(repeating: "\n", count: 8_193),
    ]
    for rules in invalid {
      XCTAssertThrowsError(try BackupExclusions(patterns: rules)) {
        XCTAssertEqual($0 as? BackupPlanningError, .invalidRules)
      }
    }
    XCTAssertNoThrow(try BackupExclusions(patterns: String(repeating: "a", count: 255)))
    XCTAssertNoThrow(
      try BackupExclusions(patterns: Array(repeating: "a", count: 100).joined(separator: "\n")))
  }

  func testAndroidManyStarsFixtureAndExplicitWorkRefusal() throws {
    let rule = String(repeating: "*a", count: 80) + "b"
    let path = String(repeating: "a", count: 4_000)
    XCTAssertFalse(
      try BackupExclusions(patterns: rule).excludes(relativePath: path, isDirectory: false))
    let expensive = try BackupExclusions(
      patterns: Array(repeating: rule, count: 10).joined(separator: "\n"))
    XCTAssertThrowsError(try expensive.excludes(relativePath: path, isDirectory: false)) {
      XCTAssertEqual($0 as? BackupPlanningError, .matchingLimitExceeded)
    }
  }

  func testMatcherRefusesMalformedOrEscapingPathsEvenWithNoRules() throws {
    let empty = try BackupExclusions(patterns: "")
    for path in ["/a", "a/", "a//b", ".", "../a", "a\\b", "a/%2f/b", "a/%252e%252e"] {
      XCTAssertThrowsError(try empty.excludes(relativePath: path, isDirectory: false))
    }
    XCTAssertFalse(try empty.excludes(relativePath: "", isDirectory: true))
    let vault = try BackupExclusions(patterns: "*.vault/")
    XCTAssertTrue(try vault.excludes(relativePath: "Private.vault/file", isDirectory: false))
    XCTAssertThrowsError(
      try empty.excludes(relativePath: String(repeating: "a", count: 4_097), isDirectory: false))
  }
}

final class BackupDestinationPlannerTests: XCTestCase {
  private static let timestamp: Int64 = 1_790_726_399_000
  private static let utc = TimeZone(secondsFromGMT: 0)!

  func testAndroidDefaultYearMonthAndUndatedPreserveSourceParents() throws {
    let plain = try Self.plan()
    XCTAssertEqual(plain.parentSegments, ["Photos", "Camera"])
    XCTAssertEqual(plain.relativeSegments, ["Photos", "Camera", "picture.jpg"])
    XCTAssertFalse(plain.usesUndatedFolder)
    let dated = try Self.plan(organization: "YEAR_MONTH")
    XCTAssertEqual(dated.parentSegments, ["Photos", "2026", "09", "Camera"])
    let missingDates: [Int64?] = [nil, 0, -1]
    for timestamp in missingDates {
      let undated = try Self.plan(organization: "YEAR_MONTH", timestamp: timestamp)
      XCTAssertEqual(undated.parentSegments, ["Photos", "Undated", "Camera"])
      XCTAssertTrue(undated.usesUndatedFolder)
    }
  }

  func testAndroidDateFolderPresetsPlanAsMonthDayHierarchyOrSingleDateFolder() throws {
    XCTAssertEqual(
      try Self.plan(organization: "[YYYY]/[MM]/[DD]").parentSegments,
      ["Photos", "2026", "09", "29", "Camera"])
    XCTAssertEqual(
      try Self.plan(organization: "[YYYY]-[MM]-[DD]").parentSegments,
      ["Photos", "2026-09-29", "Camera"])
  }

  func testAndroidAllTokensReorderedAndEnglishMonthNames() throws {
    XCTAssertEqual(
      try Self.plan(organization: "[DD]/[MMMM]/[YY]").parentSegments,
      ["Photos", "29", "September", "26", "Camera"])
    XCTAssertEqual(
      try Self.plan(organization: "[DD] of [MMMM]").parentSegments,
      ["Photos", "29 of September", "Camera"])
    XCTAssertEqual(
      try Self.plan(organization: "[YYYY]/[YY]/[MMMM]/[MMM]/[MM]/[M]/[DD]/[D]").parentSegments,
      ["Photos", "2026", "26", "September", "Sep", "09", "9", "29", "29", "Camera"])
  }

  func testExplicitTimezoneChangesDayWithoutReadingDeviceDefaults() throws {
    let east = try BackupDestinationPlanner.plan(
      destinationPath: "/Photos", relativeParent: "Camera", filename: "picture.jpg",
      dateOrganization: "[YYYY]/[MM]/[DD]", epochMilliseconds: Self.timestamp,
      timeZone: TimeZone(secondsFromGMT: 9 * 3_600)!)
    XCTAssertEqual(east.parentSegments, ["Photos", "2026", "09", "30", "Camera"])
    let newYear = try Self.plan(organization: "[YYYY]", timestamp: 1_609_459_200_000)
    XCTAssertEqual(newYear.parentSegments, ["Photos", "2021", "Camera"])
  }

  func testRootDestinationAndSingleDisplaySlashAreNotAbsoluteOutput() throws {
    let root = try BackupDestinationPlanner.plan(
      destinationPath: "/", relativeParent: "", filename: "image.jpg",
      epochMilliseconds: nil, timeZone: Self.utc)
    XCTAssertEqual(root.relativeSegments, ["image.jpg"])
    let wrapped = try BackupDestinationPlanner.plan(
      destinationPath: "/Photos/", relativeParent: "Camera/Edited", filename: "image.jpg",
      epochMilliseconds: nil, timeZone: Self.utc)
    XCTAssertEqual(wrapped.parentSegments, ["Photos", "Camera", "Edited"])
  }

  func testUnsafePathsAndVaultNamesCannotBecomeOrdinaryBackupDestinations() throws {
    for destination in ["/../outside", "//", "/Photos//Edited", "/Private.vault", "/%252e%252e"] {
      XCTAssertThrowsError(
        try BackupDestinationPlanner.plan(
          destinationPath: destination, relativeParent: "", filename: "image.jpg",
          epochMilliseconds: nil, timeZone: Self.utc))
    }
    for source in ["/Camera", "Camera/", "Camera//Edited", "../escape", "a\\b", "a/%2f"] {
      XCTAssertThrowsError(
        try BackupDestinationPlanner.plan(
          destinationPath: "/Photos", relativeParent: source, filename: "image.jpg",
          epochMilliseconds: nil, timeZone: Self.utc))
    }
    for filename in ["", ".", "..", "a/b", "a\\b", "a\n", "Private.vault", "%2f"] {
      XCTAssertThrowsError(
        try BackupDestinationPlanner.plan(
          destinationPath: "", relativeParent: "", filename: filename,
          epochMilliseconds: nil, timeZone: Self.utc))
    }
  }

  func testMalformedTemplatesRefuseInsteadOfSilentlyReroutingToUndated() throws {
    for template in [
      "", "literal", "../[YYYY]", "[YYYY]//[MM]", "[UNKNOWN]", "[yyyy]", "[YYYY", "[YYYY]]",
      "[YYYY]\\[MM]", "[YYYY]\n", "😀[YYYY]", "cafe\u{0301}[YYYY]",
      String(repeating: "a", count: 129),
    ] {
      XCTAssertThrowsError(try Self.plan(organization: template, timestamp: nil))
    }
    XCTAssertThrowsError(try Self.plan(organization: "[YYYY].vault"))
    XCTAssertThrowsError(try Self.plan(organization: "YEAR_MONTH", timestamp: Int64.max)) {
      XCTAssertEqual($0 as? BackupPlanningError, .unsupportedDate)
    }
  }

  func testUnicodeTemplateLettersAndFilenamesRetainExactBytes() throws {
    let result = try Self.plan(organization: "[M]月")
    XCTAssertEqual(result.parentSegments, ["Photos", "9月", "Camera"])
    let names = ["caf\u{00e9}.jpg", "cafe\u{0301}.jpg"]
    let planned = try names.map { name in
      try BackupDestinationPlanner.plan(
        destinationPath: "/Photos", relativeParent: "", filename: name,
        epochMilliseconds: nil, timeZone: Self.utc)
    }
    XCTAssertEqual(Data(planned[0].filename.utf8), Data(names[0].utf8))
    XCTAssertEqual(Data(planned[1].filename.utf8), Data(names[1].utf8))
    XCTAssertNotEqual(Data(planned[0].filename.utf8), Data(planned[1].filename.utf8))
  }

  func testComponentDepthAndTotalUTF16BoundsIncludeFinalFilename() throws {
    let component = String(repeating: "a", count: 255)
    XCTAssertNoThrow(
      try BackupDestinationPlanner.plan(
        destinationPath: "", relativeParent: "", filename: component,
        epochMilliseconds: nil, timeZone: Self.utc))
    XCTAssertThrowsError(
      try BackupDestinationPlanner.plan(
        destinationPath: "", relativeParent: "", filename: component + "a",
        epochMilliseconds: nil, timeZone: Self.utc))
    for count in [63, 64] {
      let make = {
        try BackupDestinationPlanner.plan(
          destinationPath: "",
          relativeParent: Array(repeating: "a", count: count).joined(separator: "/"),
          filename: "file.jpg", epochMilliseconds: nil, timeZone: Self.utc)
      }
      if count == 63 { XCTAssertNoThrow(try make()) } else { XCTAssertThrowsError(try make()) }
    }
    let parent = Array(repeating: component, count: 16).joined(separator: "/")
    for length in [16, 17] {
      let make = {
        try BackupDestinationPlanner.plan(
          destinationPath: "", relativeParent: parent,
          filename: String(repeating: "b", count: length),
          epochMilliseconds: nil, timeZone: Self.utc)
      }
      if length == 16 { XCTAssertNoThrow(try make()) } else { XCTAssertThrowsError(try make()) }
    }
  }

  private static func plan(
    organization: String = "NONE", timestamp: Int64? = 1_790_726_399_000
  ) throws -> BackupPlannedFile {
    try BackupDestinationPlanner.plan(
      destinationPath: "/Photos", relativeParent: "Camera", filename: "picture.jpg",
      dateOrganization: organization, epochMilliseconds: timestamp, timeZone: utc)
  }
}
