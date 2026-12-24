import Darwin
import Foundation
import RaiunCore
import Synchronization
import XCTest

@testable import Raiun

final class VaultImportSourceTests: XCTestCase {
  func testSelectionIsLexicalAndRejectsAmbiguousURLs() throws {
    let root = FileManager.default.temporaryDirectory
    let missing = root.appendingPathComponent("未作成.txt", isDirectory: false)
    XCTAssertEqual(try VaultImportSource(url: missing).label, "未作成.txt")
    let invalid = [
      URL(string: "file://other-host/filename")!,
      URL(string: "https://example.invalid/filename")!,
      URL(string: "file:///tmp/filename?selection")!,
      URL(string: "file:///tmp/filename#selection")!,
      URL(string: "file:///tmp/folder%2Ffilename")!,
      URL(string: "file:///tmp/%2e%2e/filename")!,
      URL(string: "file:///tmp/filename%00")!,
      URL(string: "filename", relativeTo: root)!,
      root.appendingPathComponent("folder", isDirectory: true),
    ]
    for url in invalid {
      XCTAssertThrowsError(try VaultImportSource(url: url)) {
        XCTAssertEqual($0 as? VaultImportSourceError, .invalidSelection)
      }
    }
  }

  func testOriginalUsesExactGrantReadOnlyDescriptorAndClosesIt() async throws {
    let fixture = try Fixture()
    let input = try VaultImportSource(url: fixture.file)
    let descriptor = Mutex<Int32>(-1)
    let written = try await input.encrypt(
      to: fixture.output, provider: fixture.provider(), requireCurrent: {},
      encryptFile: { fd, size, output in
        XCTAssertEqual(fcntl(fd, F_GETFL) & O_ACCMODE, O_RDONLY)
        XCTAssertEqual(lseek(fd, 0, SEEK_CUR), 0)
        let bytes = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        XCTAssertEqual(try bytes.read(upToCount: Int(size)), fixture.plaintext)
        descriptor.withLock { $0 = fd }
        return try Fixture.writeSyntheticStage(output, length: size)
      })
    XCTAssertEqual(written, Int64(fixture.plaintext.count))
    XCTAssertEqual(fixture.calls.withLock { $0 }, [.start, .coordinate, .stop])
    XCTAssertEqual(fcntl(descriptor.withLock { $0 }, F_GETFD), -1)
    XCTAssertEqual(try Data(contentsOf: fixture.file), fixture.plaintext)
  }

  func testDeniedGrantAndSubstitutedAccessorDoNotEncrypt() async throws {
    let fixture = try Fixture()
    let source = try VaultImportSource(url: fixture.file)
    let other = fixture.root.appendingPathComponent("Different.bin")
    try fixture.plaintext.write(to: other)
    await requireFailure(.permissionDenied) {
      try await source.encrypt(
        to: fixture.output, provider: fixture.provider(granted: false), requireCurrent: {},
        encryptFile: Fixture.rejectEncryption)
    }
    XCTAssertEqual(fixture.calls.withLock { $0 }, [.start])
    fixture.calls.withLock { $0 = [] }
    await requireFailure(.changedSource) {
      try await source.encrypt(
        to: fixture.output, provider: fixture.provider(accessor: other), requireCurrent: {},
        encryptFile: Fixture.rejectEncryption)
    }
    XCTAssertEqual(fixture.calls.withLock { $0 }, [.start, .coordinate, .stop])
  }

  func testSymlinksDirectoryFIFOAndEmptyFileNeverReachEncoder() async throws {
    let fixture = try Fixture()
    let alias = fixture.root.appendingPathComponent("Alias.bin")
    let folder = fixture.root.appendingPathComponent("Folder", isDirectory: false)
    let ancestor = fixture.root.appendingPathComponent("Ancestor", isDirectory: false)
    let fifo = fixture.root.appendingPathComponent("FIFO")
    let empty = fixture.root.appendingPathComponent("Empty.bin")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.file)
    try FileManager.default.createSymbolicLink(at: ancestor, withDestinationURL: fixture.root)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    XCTAssertEqual(Darwin.mkfifo(fifo.path, 0o600), 0)
    try Data().write(to: empty)
    for (file, error) in [
      (alias, VaultImportSourceError.changedSource), (folder, .changedSource),
      (ancestor.appendingPathComponent(fixture.file.lastPathComponent), .changedSource),
      (fifo, .changedSource), (empty, .emptyFile),
    ] {
      let source = try VaultImportSource(url: file)
      await requireFailure(error) {
        try await source.encrypt(
          to: fixture.output, provider: fixture.provider(selected: file), requireCurrent: {},
          encryptFile: Fixture.rejectEncryption)
      }
    }
  }

  func testSameSizeEditAndReplacementDuringEncryptionRequireReview() async throws {
    for replace in [true, false] {
      let fixture = try Fixture()
      let source = try VaultImportSource(url: fixture.file)
      await requireFailure(.changedSource) {
        try await source.encrypt(
          to: fixture.output, provider: fixture.provider(), requireCurrent: {},
          encryptFile: { _, length, output in
            let changed = Data(repeating: 0x56, count: fixture.plaintext.count)
            if replace {
              try changed.write(to: fixture.file, options: .atomic)
            } else {
              let writer = try FileHandle(forWritingTo: fixture.file)
              try writer.write(contentsOf: changed)
              try writer.close()
            }
            return try Fixture.writeSyntheticStage(output, length: length)
          })
      }
      XCTAssertEqual(fixture.calls.withLock { $0 }, [.start, .coordinate, .stop])
    }
  }

  func testRevocationAndWrongCiphertextLengthNeverReturnApprovedSize() async throws {
    let fixture = try Fixture()
    let admitted = Mutex(true)
    let source = try VaultImportSource(url: fixture.file)
    do {
      _ = try await source.encrypt(
        to: fixture.output, provider: fixture.provider(),
        requireCurrent: { if !admitted.withLock({ $0 }) { throw CancellationError() } },
        encryptFile: { _, length, output in
          let written = try Fixture.writeSyntheticStage(output, length: length)
          admitted.withLock { $0 = false }
          return written
        })
      XCTFail("Revoked import returned a length")
    } catch is CancellationError {}
    XCTAssertEqual(fixture.calls.withLock { $0 }, [.start, .coordinate, .stop])
    try FileManager.default.removeItem(at: fixture.output)
    await requireFailure(.invalidStage) {
      try await source.encrypt(
        to: fixture.output, provider: fixture.provider(), requireCurrent: {},
        encryptFile: { _, length, output in
          let expected = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: length)
          try Data([1]).write(to: output, options: .withoutOverwriting)
          return expected
        })
    }
  }

  func testTaskCancellationReleasesGrantAndDescriptorAfterCodecStops() async throws {
    let fixture = try Fixture()
    let source = try VaultImportSource(url: fixture.file)
    let (entered, signal) = AsyncStream<Int32>.makeStream()
    let task = Task {
      defer { signal.finish() }
      return try await source.encrypt(
        to: fixture.output, provider: fixture.provider(), requireCurrent: {},
        encryptFile: { fd, _, _ in
          signal.yield(fd)
          signal.finish()
          try await Task.sleep(for: .seconds(10))
          return 0
        })
    }
    var signals = entered.makeAsyncIterator()
    let observed = await signals.next()
    let fd = try XCTUnwrap(observed)
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("Cancelled import returned a length")
    } catch is CancellationError {}
    XCTAssertEqual(fixture.calls.withLock { $0 }, [.start, .coordinate, .stop])
    XCTAssertEqual(fcntl(fd, F_GETFD), -1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.output.path))
  }

  func testExistingStageAndUnprotectedLocationDoNotReachCodec() async throws {
    let fixture = try Fixture()
    let source = try VaultImportSource(url: fixture.file)
    let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    await requireFailure(.invalidStage) {
      try await source.encrypt(
        to: outside, provider: fixture.provider(), requireCurrent: {},
        encryptFile: Fixture.rejectEncryption)
    }
    XCTAssertTrue(fixture.calls.withLock { $0.isEmpty })

    let existing = Data([0x29, 0x18])
    try existing.write(to: fixture.output)
    await requireFailure(.invalidStage) {
      try await source.encrypt(
        to: fixture.output, provider: fixture.provider(), requireCurrent: {},
        encryptFile: Fixture.rejectEncryption)
    }
    XCTAssertEqual(try Data(contentsOf: fixture.output), existing)
  }

  private func requireFailure(
    _ expected: VaultImportSourceError, action: () async throws -> Int64
  ) async {
    do {
      _ = try await action()
      XCTFail("Import accepted \(expected)")
    } catch {
      XCTAssertEqual(error as? VaultImportSourceError, expected)
    }
  }

  private final class Fixture: Sendable {
    enum Event { case start, coordinate, stop }
    let calls = Mutex<[Event]>([])
    let plaintext = Data([0x3c, 0x7f, 0x09])
    let root: URL
    let file: URL
    let output: URL

    init() throws {
      root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "vault-import-test-" + UUID().uuidString, isDirectory: true)
      file = root.appendingPathComponent("Original.bin", isDirectory: false)
      output = root.appendingPathComponent("Ciphertext.bin", isDirectory: false)
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      try plaintext.write(to: file)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func provider(selected: URL? = nil, accessor: URL? = nil, granted: Bool = true)
      -> OCNoteImport.Provider
    {
      let selected = selected ?? file
      return OCNoteImport.Provider(
        startAccess: { url in
          XCTAssertEqual(url, selected)
          self.calls.withLock { $0.append(.start) }
          return granted
        },
        stopAccess: { url in
          XCTAssertEqual(url, selected)
          self.calls.withLock { $0.append(.stop) }
        },
        coordinate: { url, read in
          XCTAssertEqual(url, selected)
          self.calls.withLock { $0.append(.coordinate) }
          read(accessor ?? selected)
          return true
        })
    }

    static func writeSyntheticStage(_ output: URL, length: Int64) throws -> Int64 {
      let size = try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: length)
      try Data(repeating: 0xee, count: Int(size)).write(to: output, options: .withoutOverwriting)
      return size
    }

    static func rejectEncryption(_: Int32, _: Int64, _: URL) async throws -> Int64 {
      XCTFail("The codec was invoked with an unsafe selection")
      throw VaultImportSourceError.invalidSelection
    }
  }
}
