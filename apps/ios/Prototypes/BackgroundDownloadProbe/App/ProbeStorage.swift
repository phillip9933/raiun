import Foundation
import OSLog

struct ProbeStorage {
  enum Failure: Int, Error {
    case locked = 1
    case badRecord = 2
    case wrongProtection = 3
    case protectionMetadataMissing = 4
  }

  private let root: URL

  init() throws {
    let fm = FileManager.default
    let support = try fm.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    var folder = support.appendingPathComponent(
      "IsolatedBackgroundDownloadProbe", isDirectory: true)
    try fm.createDirectory(
      at: folder, withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.complete])
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try folder.setResourceValues(values)
    root = folder
  }

  private var stateFile: URL { root.appendingPathComponent("state.json") }

  func load() throws -> Probe.State {
    do {
      let file = try FileHandle(forReadingFrom: stateFile)
      defer { try? file.close() }
      guard let data = try file.read(upToCount: 4_097), data.count <= 4_096 else {
        throw Failure.badRecord
      }
      let state = try JSONDecoder().decode(Probe.State.self, from: data)
      guard state.isCanonical else { throw Failure.badRecord }
      return state
    } catch let error as NSError
      where error.domain == NSCocoaErrorDomain
        && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)
    {
      return Probe.State()
    }
  }

  func save(_ state: Probe.State) throws {
    guard state.isCanonical else { throw Failure.badRecord }
    try JSONEncoder().encode(state).write(
      to: stateFile, options: [.atomic, .completeFileProtection])
  }

  private func stageURL(_ receipt: Probe.Receipt) throws -> URL {
    guard Probe.isToken(receipt.token) else { throw Failure.badRecord }
    return root.appendingPathComponent(receipt.token + ".staged", isDirectory: false)
  }

  func stage(
    _ temporaryURL: URL, for receipt: Probe.Receipt, recordStep: (Probe.StagingStep) -> Void
  ) throws {
    let bytes = try Probe.payload(at: temporaryURL, recordStep: recordStep)
    recordStep(.resolveStagePath)
    let target = try stageURL(receipt)
    recordStep(.writeProtectedStage)
    try bytes.write(to: target, options: [.completeFileProtection, .withoutOverwriting])
    recordStep(.inspectStageProtection)
    let staged = try FileManager.default.attributesOfItem(atPath: target.path)
    guard let protection = staged[.protectionKey] else {
      #if targetEnvironment(simulator)
        Self.observeURLProtectionReadback(at: target)
      #endif
      throw Failure.protectionMetadataMissing
    }
    guard protection as? FileProtectionType == .complete else { throw Failure.wrongProtection }
  }

  #if targetEnvironment(simulator)
    private static func observeURLProtectionReadback(at target: URL) {
      guard ProcessInfo.processInfo.arguments.contains("--probe-durable-tls-normal") else { return }
      let observation: String
      do {
        let protection = try target.resourceValues(forKeys: [.fileProtectionKey]).fileProtection
        switch protection {
        case nil: observation = "missing"
        case .some(.complete): observation = "complete"
        case .some: observation = "other"
        }
      } catch {
        observation = "lookup-error"
      }
      // The alternate projection supplies evidence only. The FileManager gate still refuses.
      Logger(subsystem: Probe.sessionID, category: "lifecycle").info(
        "Fixture URL protection readback=\(observation, privacy: .public)")
    }
  #endif

  func discardStage(_ receipt: Probe.Receipt) throws {
    do {
      try FileManager.default.removeItem(at: stageURL(receipt))
    } catch let error as NSError
      where error.domain == NSCocoaErrorDomain
        && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)
    {
      return
    }
  }
}
