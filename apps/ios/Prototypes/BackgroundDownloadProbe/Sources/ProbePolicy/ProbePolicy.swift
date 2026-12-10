import Foundation

enum Probe {
  static let sessionID = "app.raiun.background-download-probe.v1"
  static let etag = "\"raiun-background-probe-v1\""
  static let size = 4_096

  enum Route: String, CaseIterable, Codable {
    case normal, slow, redirect, weak, wrongTag, wrongSize, partial, encoded, held, tlsNormal

    var url: URL {
      if self == .tlsNormal { return URL(string: "https://127.0.0.1:18765/normal")! }
      let scheme = self == .held ? "https" : "http"
      return URL(string: "\(scheme)://127.0.0.1:18765/\(rawValue)")!
    }
  }

  enum Gate: String, Codable {
    case admitted, sealed, retired
  }

  enum Outcome: String, Codable {
    case pending, staged, denied, failed
  }

  struct Receipt: Codable {
    let token: String
    let epoch: String
    let taskID: Int
    let route: Route
    var outcome = Outcome.pending
  }

  struct State: Codable {
    var epoch = Probe.token()
    var gate = Gate.sealed
    var receipt: Receipt?

    var isCanonical: Bool {
      guard Probe.isToken(epoch) else { return false }
      guard let receipt else { return true }
      return Probe.isToken(receipt.token) && Probe.isToken(receipt.epoch) && receipt.taskID > 0
    }

    func pending(taskID: Int, token: String?) -> Receipt? {
      guard isCanonical, let receipt, let token, receipt.taskID == taskID,
        token.utf8.elementsEqual(receipt.token.utf8), receipt.outcome == .pending
      else { return nil }
      return receipt
    }

    func permits(
      _ receipt: Receipt, inCurrentProcess: Bool, protectedDataAvailable: Bool
    ) -> Bool {
      inCurrentProcess && protectedDataAvailable && gate == .admitted && receipt.epoch == epoch
    }
  }

  static func token() -> String {
    UUID().uuidString.lowercased()
  }

  static func isToken(_ string: String) -> Bool {
    guard string.utf8.count == 36, let token = UUID(uuidString: string) else { return false }
    return token.uuidString.lowercased().utf8.elementsEqual(string.utf8)
  }

  enum StagingStep: String {
    case openStorage, loadReceipt, saveDeniedReceipt, saveRejectedReceipt
    case inspectTemporaryFile, openTemporaryFile, readTemporaryFile
    case resolveStagePath, writeProtectedStage, inspectStageProtection, saveStagedReceipt
    case discardStage, saveFailedReceipt
  }

  enum PayloadError: Int, Error {
    case wrongTypeOrSize = 1
    case notRegularFile = 2
    case symlinkMetadataMissing = 3
    case symbolicLink = 4
    case wrongFileSize = 5
    case wrongReadSize = 6
  }

  static func payload(at file: URL, recordStep: (StagingStep) -> Void = { _ in }) throws -> Data {
    recordStep(.inspectTemporaryFile)
    let attributes = try file.resourceValues(
      forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard attributes.isRegularFile == true else { throw PayloadError.notRegularFile }
    guard let isSymbolicLink = attributes.isSymbolicLink else {
      throw PayloadError.symlinkMetadataMissing
    }
    guard !isSymbolicLink else { throw PayloadError.symbolicLink }
    guard attributes.fileSize == size else { throw PayloadError.wrongFileSize }
    recordStep(.openTemporaryFile)
    let source = try FileHandle(forReadingFrom: file)
    defer { try? source.close() }
    recordStep(.readTemporaryFile)
    guard let bytes = try source.read(upToCount: size + 1), bytes.count == size else {
      throw PayloadError.wrongReadSize
    }
    return bytes
  }

  static func matches(
    route: Route, replyURL: URL?, status: Int, headers: [String: String]
  ) -> Bool {
    func values(_ name: String) -> [String] {
      headers.filter { $0.key.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }
    let tags = values("ETag")
    guard let replyURL, replyURL.absoluteString.utf8.elementsEqual(route.url.absoluteString.utf8),
      status == 200, tags.count == 1, tags[0].utf8.elementsEqual(etag.utf8),
      values("Content-Length") == [String(size)],
      values("Content-Range").isEmpty
    else { return false }
    let encoding = values("Content-Encoding")
    return encoding.isEmpty || encoding.map { $0.lowercased() } == ["identity"]
  }
}
