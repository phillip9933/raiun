import Darwin
import Foundation
import RaiunCore
import Synchronization
import UniformTypeIdentifiers

struct ShareFileAttachment {
  let provider: NSItemProvider
  let contentIdentifier: String
  let suggestedName: String?

  init?(items: [Any]) {
    guard items.count == 1, let item = items.first as? NSExtensionItem,
      let attachments = item.attachments, attachments.count == 1, let provider = attachments.first
    else { return nil }

    // Files may advertise a file URL alongside their data. Photos, Voice Memos,
    // and PDF providers can vend ordinary file representations without a URL.
    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
    let fileBacked = types.contains(where: { $0.conforms(to: .fileURL) })
    guard
      !types.contains(where: {
        ($0.conforms(to: .url) && !$0.conforms(to: .fileURL))
          || $0.conforms(to: .directory) || $0.conforms(to: .package)
      }),
      let content = types.first(where: {
        $0.conforms(to: .data) && !$0.conforms(to: .url)
          && (fileBacked || $0.conforms(to: .image) || $0.conforms(to: .movie)
            || $0.conforms(to: .audio) || $0.conforms(to: .pdf))
      })
    else { return nil }

    self.provider = provider
    contentIdentifier = content.identifier
    suggestedName = provider.suggestedName.flatMap { name in
      guard !name.isEmpty, name.utf16.count <= 255,
        !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else { return nil }
      return name
    }
  }
}

/// The callback owns file reads until it returns. UI cancellation can veto a late
/// callback or a pending commit, but the store's result owns the terminal outcome.
final class ShareFilePublication: Sendable {
  enum Outcome: Equatable, Sendable {
    case saved, stopped, timedOut, tooLarge, invalidFile, unavailable, uncertain
  }

  private enum State: Equatable, Sendable {
    case waiting, publishing, cancelled, stopped
  }

  static let appGroupIdentifier = "group.app.raiun.ios.share"
  static let privateFolder = "IncomingFiles"
  static let timeLimit: Duration = .seconds(30)

  private let state = Mutex(State.waiting)
  private let deadline = ContinuousClock.now.advanced(by: ShareFilePublication.timeLimit)

  /// True means a callback has already acquired the temporary file and must report its outcome.
  func stop() -> Bool {
    state.withLock { state in
      switch state {
      case .waiting:
        state = .stopped
        return false
      case .publishing, .cancelled:
        state = .cancelled
        return true
      case .stopped:
        return false
      }
    }
  }

  func publishFromCallback(
    temporaryFile: URL?, providerFailed: Bool, suggestedName: String?, contentIdentifier: String
  ) -> Outcome? {
    let admitted = state.withLock { state in
      guard state == .waiting else { return false }
      state = .publishing
      return true
    }
    guard admitted else { return nil }

    do {
      try checkCancellation()
      guard !providerFailed, let temporaryFile, temporaryFile.isFileURL else { return .invalidFile }
      let suffix = temporaryFile.pathExtension
      let matches =
        !suffix.isEmpty && suffix.utf8.count <= 4
        && UTType(filenameExtension: suffix)?.identifier == contentIdentifier
      let filename = try ShareHandoffStore.providerFilename(
        suggestedName: suggestedName, representation: temporaryFile, typeMatchesExtension: matches)
      let store = try Self.openStore()
      _ = try store.publish(
        source: temporaryFile, filename: filename,
        checkCancellation: checkCancellation)
      return .saved
    } catch is CancellationError {
      return ContinuousClock.now >= deadline ? .timedOut : .stopped
    } catch let error as ShareHandoffError {
      switch error {
      case .sizeLimit: return .tooLarge
      case .invalidSource, .invalidName, .changedFile: return .invalidFile
      case .publicationUncertain, .cleanupRequired, .claimedOrUncertain: return .uncertain
      default: return .unavailable
      }
    } catch {
      return .unavailable
    }
  }

  private func checkCancellation() throws {
    guard ContinuousClock.now < deadline, state.withLock({ $0 == .publishing }) else {
      throw CancellationError()
    }
  }

  private static func openStore() throws -> ShareHandoffStore {
    guard
      let container = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    else { throw ShareHandoffError.unavailable }

    // Resolve only the system-provided container. ShareHandoffStore verifies the child
    // and every component without following links.
    guard let canonicalPath = Darwin.realpath(container.path, nil) else {
      throw ShareHandoffError.invalidRoot
    }
    defer { free(canonicalPath) }
    let root = URL(fileURLWithPath: String(cString: canonicalPath), isDirectory: true)
      .appendingPathComponent(privateFolder, isDirectory: true)
    guard Darwin.mkdir(root.path, mode_t(0o700)) == 0 || errno == EEXIST else {
      throw ShareHandoffError.storage
    }
    return try ShareHandoffStore(privateRoot: root)
  }
}
