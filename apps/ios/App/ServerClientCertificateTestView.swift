import Darwin
import RaiunCore
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

struct ServerClientCertificateTestView: View {
  let context: AccountSearchContext
  @EnvironmentObject private var store: AppStore
  @Environment(\.raiunTheme) private var theme
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @State private var visible = false
  @State private var choosingFile = false
  @State private var selectionScope: Scope?
  @State private var file: URL?
  @State private var password = ""
  @State private var active: ClientCertificateProbeTicket?
  @State private var work: Task<Void, Never>?
  @State private var result: Outcome?

  private struct Scope: Equatable {
    let scene: AppLockSceneState.ID
    let revision: UUID
  }

  private enum Outcome {
    case success(ClientCertificateProbeResult)
    case enabled
    case unavailableFile
    case wrongWiFi
    case pairedTestFailed
    case failed
  }

  private enum Action {
    case test, enable
  }

  private var scope: Scope? {
    guard visible, scenePhase == .active, let sceneID,
      store.serverConnectionIsCurrent(context, in: sceneID),
      let revision = store.appLock.ownerSceneRevision(sceneID)
    else { return nil }
    return Scope(scene: sceneID, revision: revision)
  }

  var body: some View {
    let current = scope
    Form {
      if current != nil {
        Section {
          Text(verbatim: context.account.server.absoluteString)
            .fixedSize(horizontal: false, vertical: true)
        } header: {
          Text("Server")
        }
        .raiunSettingsRowSurface()

        Section {
          Button("Choose certificate file", systemImage: "doc.badge.plus") {
            guard let current = scope, active == nil else { return }
            selectionScope = current
            choosingFile = true
          }
          .disabled(active != nil)
          .accessibilityIdentifier("server-certificate.choose")
          .raiunSettingsRowSurface()
          if let file {
            Text(verbatim: file.lastPathComponent)
              .foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
              .raiunSettingsRowSurface()
            SecureField("Certificate password", text: $password)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .disabled(active != nil)
              .accessibilityIdentifier("server-certificate.password")
              .raiunSettingsRowSurface()
          }
        } footer: {
          Text(
            """
            Use the certificate to test this server or for listings, search, file previews, \
            server thumbnails and offline downloads. Locking Raiun or switching accounts \
            clears the certificate from memory.
            """
          )
          .foregroundStyle(theme.mutedText)
          if store.browsingWiFiRoute != nil {
            Text("To use this certificate with the local address, join the selected Wi-Fi first.")
              .foregroundStyle(theme.mutedText)
          }
        }

        Section {
          if active == nil {
            Button("Run direct certificate test") { perform(.test) }
              .disabled(file == nil)
              .accessibilityIdentifier("server-certificate.run")
            Button("Use for file reads") { perform(.enable) }
              .disabled(file == nil)
              .accessibilityIdentifier("server-certificate.enable")
          } else {
            ProgressView("Reading client certificate…")
            Button("Cancel", role: .cancel) { cancelTest() }
              .accessibilityIdentifier("server-certificate.cancel")
          }
          if let result {
            outcomeText(result)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("server-certificate.result")
          }
        }
        .raiunSettingsRowSurface()
      } else {
        Text("Server connection is unavailable.")
          .raiunSettingsRowSurface()
      }
    }
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .tint(theme.accent)
    .navigationTitle("Client certificate")
    .navigationBarTitleDisplayMode(.inline)
    .opaqueNavigationBarOnModernIOS()
    .privacySensitive()
    .fileImporter(
      isPresented: $choosingFile, allowedContentTypes: ClientCertificateInput.pickerContentTypes,
      onCompletion: selectedFile
    )
    .onAppear { visible = true }
    .onDisappear {
      visible = false
      reset()
    }
    .onChange(of: current) { previous, next in
      if previous != nil, previous != next { reset() }
    }
    .onReceive(store.appLock.objectWillChange) { _ in reset() }
  }

  private func selectedFile(_ selection: Result<URL, any Error>) {
    let owned = selectionScope
    selectionScope = nil
    guard let owned, scope == owned, active == nil else { return }
    guard case .success(let url) = selection else { return }
    password = ""
    if ClientCertificateInput.admits(url) {
      file = url
      result = nil
    } else {
      file = nil
      result = .unavailableFile
    }
  }

  private func perform(_ action: Action) {
    guard let current = scope, let file, active == nil,
      let admission = try? store.appLock.captureAdmission()
    else { return }
    let ticket = ClientCertificateProbeTicket()
    let submittedPassword = password
    password = ""
    result = nil
    active = ticket
    work = Task { @MainActor in
      defer {
        ticket.invalidate()
        if active === ticket {
          work = nil
          active = nil
        }
      }
      do {
        let read = Task.detached(priority: .utility) {
          try ClientCertificateInput.read(file, ticket: ticket)
        }
        var bytes = try await withTaskCancellationHandler {
          try await read.value
        } onCancel: {
          read.cancel()
        }
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        try Task.checkCancellation()
        guard active === ticket, scope == current else { return }
        let outcome: Outcome
        switch action {
        case .test:
          let status = try await store.testServerClientCertificate(
            context, in: current.scene, revision: current.revision, admission: admission,
            pkcs12: bytes, passphrase: submittedPassword, ticket: ticket)
          outcome = .success(status)
        case .enable:
          try await store.installBrowsingCertificate(
            context, in: current.scene, revision: current.revision, admission: admission,
            pkcs12: bytes, passphrase: submittedPassword, ticket: ticket)
          outcome = .enabled
        }
        try Task.checkCancellation()
        guard active === ticket, scope == current else { return }
        result = outcome
      } catch {
        guard active === ticket, scope == current, !Task.isCancelled else { return }
        switch error {
        case is ClientCertificateInput.Failure: result = .unavailableFile
        case WiFiRouteNetwork.SetupError.differentNetwork: result = .wrongWiFi
        case WiFiRouteNetwork.SetupError.pairedReadTestFailed: result = .pairedTestFailed
        default: result = .failed
        }
      }
    }
  }

  private func cancelTest() {
    active?.invalidate()
    active = nil
    work?.cancel()
    work = nil
  }

  private func reset() {
    cancelTest()
    choosingFile = false
    selectionScope = nil
    file = nil
    password = ""
    result = nil
  }

  private func outcomeText(_ outcome: Outcome) -> Text {
    switch outcome {
    case .success(.identityOffered(let statusCode)):
      Text("Raiun offered the certificate and received HTTPS status \(statusCode).")
    case .success(.noClientCertificateChallenge(let statusCode)):
      Text("Raiun received HTTPS status \(statusCode) and did not offer a certificate.")
    case .enabled:
      Text("The certificate is enabled. Return to Files and refresh to use it.")
    case .unavailableFile:
      Text("Choose a readable .p12 or .pfx file up to 256 KB.")
    case .wrongWiFi:
      Text("To use this certificate with the local address, join the selected Wi-Fi first.")
    case .pairedTestFailed:
      Text("Could not verify the client certificate on the local HTTPS connection.")
    case .failed:
      Text("Could not use the certificate. Check the file, its password and the server.")
    }
  }
}

enum ClientCertificateInput {
  enum Failure: Error { case unavailable }
  private static let maximumFileBytes = ClientCertificateProbe.maximumPKCS12Bytes
  static let pickerContentTypes: [UTType] =
    [.pkcs12]
    + [UTType(filenameExtension: "pfx", conformingTo: .data)].compactMap { $0 }

  private final class CoordinatedRead: Sendable {
    let result = Mutex<Result<Data, any Error>?>(nil)
  }

  static func admits(_ url: URL) -> Bool {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      url.baseURL == nil, components.scheme == "file", !url.hasDirectoryPath,
      components.host == nil || components.host == "",
      components.user == nil, components.password == nil, components.port == nil,
      components.query == nil, components.fragment == nil,
      components.percentEncodedPath.hasPrefix("/"),
      ["p12", "pfx"].contains(url.pathExtension.lowercased())
    else { return false }
    return components.percentEncodedPath.dropFirst().split(
      separator: "/", omittingEmptySubsequences: false
    )
    .allSatisfy { part in
      guard let segment = part.removingPercentEncoding else { return false }
      return !segment.isEmpty && segment != "." && segment != ".."
        && !segment.contains("/") && !segment.contains("\\")
        && !segment.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
  }

  static func read(_ url: URL, ticket: ClientCertificateProbeTicket) throws -> Data {
    try requireCurrent(ticket)
    guard admits(url), url.startAccessingSecurityScopedResource() else { throw Failure.unavailable }
    defer { url.stopAccessingSecurityScopedResource() }
    let read = CoordinatedRead()
    var coordinationError: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(
      readingItemAt: url, options: .withoutChanges, error: &coordinationError
    ) { file in
      read.result.withLock { result in
        guard result == nil else {
          result = .failure(Failure.unavailable)
          return
        }
        result = Result { try readFile(file, ticket: ticket) }
      }
    }
    try requireCurrent(ticket)
    guard coordinationError == nil, let result = read.result.withLock({ $0 }) else {
      throw Failure.unavailable
    }
    return try result.get()
  }

  private static func readFile(_ url: URL, ticket: ClientCertificateProbeTicket) throws -> Data {
    try requireCurrent(ticket)
    guard admits(url) else { throw Failure.unavailable }
    // The POSIX no-follow check needs the real system data root for Files URLs.
    let pathURL = url.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + url.path) : url
    let fd = pathURL.withUnsafeFileSystemRepresentation { path in
      path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC) } ?? -1
    }
    guard fd >= 0 else { throw Failure.unavailable }
    let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? input.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      (1...Int64(maximumFileBytes)).contains(info.st_size)
    else { throw Failure.unavailable }
    var bytes = Data()
    do {
      while true {
        try requireCurrent(ticket)
        let remaining = maximumFileBytes + 1 - bytes.count
        guard let chunk = try input.read(upToCount: remaining), !chunk.isEmpty else { break }
        bytes.append(chunk)
        guard bytes.count <= maximumFileBytes else { throw Failure.unavailable }
      }
      var final = stat()
      guard Darwin.fstat(fd, &final) == 0,
        final.st_size == info.st_size, final.st_size == bytes.count,
        final.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
        final.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
        final.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
        final.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec
      else { throw Failure.unavailable }
      try requireCurrent(ticket)
      return bytes
    } catch {
      bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex)
      throw error
    }
  }

  private static func requireCurrent(_ ticket: ClientCertificateProbeTicket) throws {
    try Task.checkCancellation()
    guard ticket.isCurrent else { throw CancellationError() }
  }
}
