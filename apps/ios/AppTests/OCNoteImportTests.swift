import Darwin
import Foundation
import RaiunCore
import Synchronization
import XCTest

@testable import Raiun

final class OCNoteImportTests: XCTestCase {
  func testBrowserRoutesOnlyOrdinaryNoteFilesToTheNotesViewer() {
    func item(_ name: String, folder: Bool = false, encrypted: Bool = false) -> CloudItem {
      CloudItem(
        id: "synthetic", name: name,
        url: URL(string: "https://example.test/dav/")!.appendingPathComponent(name),
        isFolder: folder, size: 256, modifiedAt: nil, etag: "\"synthetic\"",
        isEncryptedBoundary: encrypted)
    }
    XCTAssertTrue(CloudOCNoteSelection.usesNoteViewer(item("Plan.OCNOTE")))
    XCTAssertFalse(CloudOCNoteSelection.usesNoteViewer(item("Plan.ocnote.txt")))
    XCTAssertFalse(CloudOCNoteSelection.usesNoteViewer(item("Plan.ocnote", folder: true)))
    XCTAssertFalse(CloudOCNoteSelection.usesNoteViewer(item("Plan.ocnote", encrypted: true)))
  }

  func testUTF8AndExactByteLimit() throws {
    try OCNoteImport.validateBytes(Data())
    try OCNoteImport.validateBytes(Data("日本語 🐈\r\n".utf8))
    let maximum = Data(repeating: 0x61, count: OCNoteImport.maximumBytes)
    try OCNoteImport.validateBytes(maximum)
    XCTAssertThrowsError(try OCNoteImport.validateBytes(maximum + Data([0x61]))) {
      XCTAssertEqual($0 as? OCNoteImportError, .tooLarge)
    }
    let rejected: [[UInt8]] = [
      [0xEF, 0xBB, 0xBF], [0xC0, 0xAF], [0xED, 0xA0, 0x80], [0xF0, 0x9F],
    ]
    for bytes in rejected {
      XCTAssertThrowsError(try OCNoteImport.validateBytes(Data(bytes))) {
        XCTAssertEqual($0 as? OCNoteImportError, .invalidUTF8)
      }
    }
  }

  func testExactGrantAndAccessorProduceOriginalBytesAndCloseScope() throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let selection = root.appendingPathComponent("Selected.ocnote")
    let accessor = root.appendingPathComponent("Accessor.ocnote")
    let expected = Data("{\"type\":\"doc\"}\r\n".utf8)
    try Data("different".utf8).write(to: selection)
    try expected.write(to: accessor)
    let fixture = ProviderFixture(accessor: accessor)
    let result = try OCNoteImport.readSelection([selection], provider: fixture.provider) {}
    XCTAssertEqual(result, expected)
    XCTAssertEqual(
      fixture.events.withLock { $0 },
      [
        .start(selection), .coordinate(selection), .stop(selection),
      ])
    XCTAssertEqual(try Data(contentsOf: selection), Data("different".utf8))
    XCTAssertEqual(try Data(contentsOf: accessor), expected)
  }

  func testUnsafeOrMultipleURLsDoNotAcquireGrant() throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let note = root.appendingPathComponent("note.ocnote")
    let fixture = ProviderFixture(accessor: note)
    let base = root.absoluteString
    let unsafe = [
      URL(string: "https://example.invalid/note.ocnote")!,
      URL(string: base + "note.ocnote?query")!,
      URL(string: base + "note.ocnote#fragment")!,
      URL(string: base + "note%00.ocnote")!,
      URL(string: base + "alias%2Fnote.ocnote")!,
      URL(string: base + "%2E%2E/note.ocnote")!,
      root.appendingPathComponent("note.json"),
    ]
    for selection in [[], [note, note]] + unsafe.map({ [$0] }) {
      XCTAssertThrowsError(try OCNoteImport.readSelection(selection, provider: fixture.provider) {})
      {
        XCTAssertEqual($0 as? OCNoteImportError, .invalidSelection)
      }
    }
    XCTAssertEqual(fixture.events.withLock { $0 }, [])
  }

  func testDenialAndRevocationBeforeOrDuringCoordination() throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let note = root.appendingPathComponent("note.ocnote")
    try Data("{}".utf8).write(to: note)

    let denied = ProviderFixture(accessor: note, allowsAccess: false)
    XCTAssertThrowsError(try OCNoteImport.readSelection([note], provider: denied.provider) {}) {
      XCTAssertEqual($0 as? OCNoteImportError, .permissionDenied)
    }
    XCTAssertEqual(denied.events.withLock { $0 }, [.start(note)])

    let revoked = ProviderFixture(accessor: note)
    XCTAssertThrowsError(
      try OCNoteImport.readSelection([note], provider: revoked.provider) {
        throw CancellationError()
      }
    ) {
      XCTAssertTrue($0 is CancellationError)
    }
    XCTAssertEqual(revoked.events.withLock { $0 }, [])

    XCTAssertThrowsError(
      try OCNoteImport.readSelection([note], provider: revoked.provider) {
        if revoked.events.withLock({ $0.contains(.coordinate(note)) }) { throw CancellationError() }
      }
    ) {
      XCTAssertTrue($0 is CancellationError)
    }
    XCTAssertEqual(revoked.events.withLock { $0 }, [.start(note), .coordinate(note), .stop(note)])
  }

  func testDirectoryFIFOAndLeafOrAncestorSymlinksFailBeforeRead() throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let note = root.appendingPathComponent("real.ocnote")
    try Data("{}".utf8).write(to: note)
    let directory = root.appendingPathComponent("directory.ocnote", isDirectory: false)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let leaf = root.appendingPathComponent("leaf.ocnote")
    try FileManager.default.createSymbolicLink(at: leaf, withDestinationURL: note)
    let ancestor = directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: ancestor, withDestinationURL: root)
    let fifo = root.appendingPathComponent("pipe.ocnote")
    XCTAssertEqual(Darwin.mkfifo(fifo.path, 0o600), 0)

    for invalid in [directory, leaf, ancestor.appendingPathComponent("real.ocnote"), fifo] {
      let fixture = ProviderFixture(accessor: invalid)
      XCTAssertThrowsError(try OCNoteImport.readSelection([note], provider: fixture.provider) {}) {
        XCTAssertEqual($0 as? OCNoteImportError, .invalidFile)
      }
      XCTAssertEqual(
        fixture.events.withLock { $0 }, [.start(note), .coordinate(note), .stop(note)])
    }

    let fixture = ProviderFixture(accessor: note)
    XCTAssertThrowsError(try OCNoteImport.readSelection([leaf], provider: fixture.provider) {}) {
      XCTAssertEqual($0 as? OCNoteImportError, .invalidFile)
    }
    XCTAssertEqual(fixture.events.withLock { $0 }, [.start(leaf), .stop(leaf)])
  }

  func testRealCoordinatorReadsZeroExactAndOversizeFiles() throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let note = root.appendingPathComponent("bounded.ocnote")
    // This app-owned fixture supplies its own access. Coordination and descriptor I/O are real.
    let provider = OCNoteImport.Provider(
      startAccess: { _ in true }, stopAccess: { _ in },
      coordinate: OCNoteImport.Provider.system.coordinate)
    for length in [0, OCNoteImport.maximumBytes, OCNoteImport.maximumBytes + 1] {
      let expected = Data(repeating: 0x61, count: length)
      try expected.write(to: note)
      if length <= OCNoteImport.maximumBytes {
        XCTAssertEqual(try OCNoteImport.readSelection([note], provider: provider) {}, expected)
      } else {
        XCTAssertThrowsError(try OCNoteImport.readSelection([note], provider: provider) {}) {
          XCTAssertEqual($0 as? OCNoteImportError, .tooLarge)
        }
      }
      XCTAssertEqual(try Data(contentsOf: note), expected)
    }
  }

  func testRejectsSymlinkInsertedAfterReadingMetadataAndBeforeOpen() throws {
    let root = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let note = root.appendingPathComponent("note.ocnote")
    let original = root.appendingPathComponent("original.ocnote")
    try Data("{}".utf8).write(to: note)
    let fixture = ProviderFixture(accessor: note)
    let coordinatedChecks = Mutex(0)
    XCTAssertThrowsError(
      try OCNoteImport.readSelection([note], provider: fixture.provider) {
        guard fixture.events.withLock({ $0.contains(.coordinate(note)) }) else { return }
        let check = coordinatedChecks.withLock { count in
          count += 1
          return count
        }
        // The second check in the accessor is immediately before the descriptor open.
        if check == 2 {
          try FileManager.default.moveItem(at: note, to: original)
          try FileManager.default.createSymbolicLink(at: note, withDestinationURL: original)
        }
      }
    ) { XCTAssertEqual($0 as? OCNoteImportError, .invalidFile) }
    // Two checks in the accessor and one after coordination. The read loop never starts.
    XCTAssertEqual(coordinatedChecks.withLock { $0 }, 3)
    XCTAssertEqual(try Data(contentsOf: original), Data("{}".utf8))
  }

  private func fixtureDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }
}

private final class ProviderFixture: Sendable {
  enum Event: Equatable, Sendable {
    case start(URL)
    case coordinate(URL)
    case stop(URL)
  }

  let events = Mutex<[Event]>([])
  private let accessor: URL
  private let allowsAccess: Bool

  init(accessor: URL, allowsAccess: Bool = true) {
    self.accessor = accessor
    self.allowsAccess = allowsAccess
  }

  var provider: OCNoteImport.Provider {
    OCNoteImport.Provider(
      startAccess: { [self] url in
        events.withLock { $0.append(.start(url)) }
        return allowsAccess
      },
      stopAccess: { [self] url in events.withLock { $0.append(.stop(url)) } },
      coordinate: { [self] url, access in
        events.withLock { $0.append(.coordinate(url)) }
        access(accessor)
        return true
      })
  }
}
