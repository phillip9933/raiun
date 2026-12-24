import Darwin
import Foundation

/// Both ordinary and encrypted one-way backups must retain a reservation
/// across a crash before a file upload or scheduled folder creation. An incomplete file stays put.
enum BackupReservation {
  enum Failure: Error { case unavailable }

  static func create(_ bytes: Data, at url: URL) throws {
    try bytes.write(to: url, options: [.withoutOverwriting, .completeFileProtection])
    let fd = Darwin.open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw Failure.unavailable }
    defer { _ = Darwin.close(fd) }
    var info = stat()
    guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_size == bytes.count, Darwin.fsync(fd) == 0
    else { throw Failure.unavailable }
    let parent = Darwin.open(
      url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { throw Failure.unavailable }
    defer { _ = Darwin.close(parent) }
    guard Darwin.fsync(parent) == 0 else { throw Failure.unavailable }
  }
}
