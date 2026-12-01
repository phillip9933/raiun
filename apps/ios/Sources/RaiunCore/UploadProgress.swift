import Foundation

/// Body bytes reported by the client transport, never a server acknowledgement.
public struct FileUploadProgress: Equatable, Sendable {
  public let sent: Int64
  public let total: Int64

  public init(sent: Int64, total: Int64) {
    self.sent = sent
    self.total = total
  }
}

/// One monotonic counter per immutable upload body; ordinary updates are at most 4 Hz.
struct UploadProgressCounter {
  let total: Int64
  private var lastSent: Int64 = 0
  private var lastEmission: ContinuousClock.Instant?

  init(total: Int64) { self.total = total }

  mutating func consume(_ sent: Int64, at now: ContinuousClock.Instant) -> FileUploadProgress? {
    guard total > 0, sent > lastSent, sent <= total else { return nil }
    lastSent = sent
    guard sent == total || lastEmission.map({ now - $0 >= .milliseconds(250) }) != false else {
      return nil
    }
    lastEmission = now
    return FileUploadProgress(sent: sent, total: total)
  }
}
