import AVFoundation
import Foundation
import RaiunCore
import SwiftUI
import VisionKit

struct DocumentScanView: View {
  @Environment(\.raiunTheme) private var theme
  let destination: OrdinaryFolderDestination
  private let workflowDestination: ChosenScanDestination?
  private var onInboxSubmission: (@MainActor (String?) -> Void)?
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.dynamicTypeSize) private var textSize
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var format: CaptureFormat = .pdf
  @State private var name = ""
  @State private var flow = DocumentScanFlow<CapturedPages>()
  @State private var encoding: Task<Void, Never>?
  @State private var encoded: EncodedScan?
  @State private var jpegPages: [Data]?
  @State private var review: ScanBatchReview?
  @State private var batch: ScanBatchUpload?
  @State private var retry: ScanBatchRetry?
  @State private var batchTask: Task<Void, Never>?
  @State private var outcomes: [ScanBatchUpload.Outcome] = []
  @State private var batchFinished = false
  @State private var stopping = false
  @State private var exited = false
  @State private var failure: String?
  @State private var destinationScope: ScanDestinationScope?
  @State private var chosenDestination: ChosenScanDestination?
  @State private var needsNewDestination = false
  @State private var showDestinationPicker = false
  @State private var confirmDiscard = false
  @State private var awaitingWorkflowCameraPermission = false
  @State private var renewedWorkflowDestination: ChosenScanDestination?

  private enum CaptureFormat: Hashable {
    case pdf, jpeg, jpegBatch
  }

  private struct CapturedPages {
    let pageCount: Int
    let pageAt: @MainActor (Int) throws -> UIImage
  }

  init(destination: OrdinaryFolderDestination) {
    self.destination = destination
    workflowDestination = nil
  }

  init(
    workflowDestination: ChosenScanDestination,
    onInboxSubmission: (@MainActor (String?) -> Void)? = nil
  ) {
    self.onInboxSubmission = onInboxSubmission
    destination = workflowDestination.target
    self.workflowDestination = workflowDestination
    _awaitingWorkflowCameraPermission = State(
      initialValue: VNDocumentCameraViewController.isSupported
        && AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined)
  }

  #if DEBUG && targetEnvironment(simulator)
    /// Hosted rendering only. The simulator has no VisionKit document camera.
    init(destination: OrdinaryFolderDestination, samplePage: UIImage, pdf: EncodedScan) {
      self.destination = destination
      workflowDestination = nil
      _flow = State(initialValue: .review(CapturedPages(pageCount: 1, pageAt: { _ in samplePage })))
      _name = State(initialValue: "Scan 2026-12-12")
      _encoded = State(initialValue: pdf)
    }
  #endif

  private var uploadDestination: OrdinaryFolderDestination {
    scanChoice?.target ?? destination
  }
  private var scanChoice: ChosenScanDestination? {
    renewedWorkflowDestination ?? workflowDestination ?? chosenDestination
  }
  private var current: Bool {
    if workflowDestination != nil {
      guard let scanChoice else { return false }
      return scanChoice.scope.scene == sceneID
        && store.scanDestinationIsCurrent(scanChoice.target, choice: scanChoice)
    }
    if let chosenDestination,
      chosenDestination.scope.origin?.id != destination.id
        || chosenDestination.scope.scene != sceneID
    {
      return false
    }
    return store.scanDestinationIsCurrent(uploadDestination, choice: chosenDestination)
  }
  private var ready: Bool { current && scenePhase == .active && !exited }
  private var canName: Bool {
    let base = ScanFileName.base(name)
    return !base.isEmpty && base != "." && base != ".."
  }

  var body: some View {
    ZStack {
      switch flow {
      case .camera(let id):
        if awaitingWorkflowCameraPermission && !exited {
          ProgressView("Checking folder…")
        } else if current && !exited {
          camera(id)
        } else {
          Color.clear.onAppear { close() }
        }
      case .problem(let reason):
        problem(reason)
      case .review(let scan):
        saveForm(pageCount: scan.pageCount)
      case .batch:
        saveForm(pageCount: review?.targets.count ?? 0)
      case .closed:
        Color.clear.onAppear { close() }
      }
    }
    .privacySensitive()
    .interactiveDismissDisabled(batchTask != nil)
    .alert("Discard these scanned files?", isPresented: $confirmDiscard) {
      Button("Keep scan", role: .cancel) {}
      Button("Discard scan", role: .destructive, action: close)
    } message: {
      Text("Scans that have not been queued for upload will be removed from this device.")
    }
    .onChange(of: scenePhase == .active && !current) { _, invalid in
      if invalid && !awaitingWorkflowCameraPermission { close() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background { close() }
      guard phase == .inactive, !flow.capturing else { return }
      guard flow.retainsPagesDuringInterruption else {
        close()
        return
      }
      // A picker choice belongs to one uninterrupted scene revision. Keep
      // the pages and name, but never silently upload to the original folder.
      destinationScope = nil
      showDestinationPicker = false
      if chosenDestination != nil {
        chosenDestination = nil
        needsNewDestination = true
        review = nil
        failure = String(localized: "Choose the scan destination again before uploading.")
      }
    }
    .onDisappear {
      if !showDestinationPicker { discard() }
    }
    .task { await requestWorkflowCameraPermission() }
  }

  private func requestWorkflowCameraPermission() async {
    guard awaitingWorkflowCameraPermission else { return }
    guard let workflowDestination, let sceneID, current else {
      close()
      return
    }
    guard await AVCaptureDevice.requestAccess(for: .video) else {
      if !Task.isCancelled { close() }
      return
    }
    do {
      // The permission callback can arrive just before the scene reports active.
      for _ in 0..<40 {
        try Task.checkCancellation()
        guard !exited else { return }
        if store.appLock.ownerSceneRevision(sceneID) != nil {
          renewedWorkflowDestination = try await store.resumeWorkflowScanAfterCameraPermission(
            workflowDestination, in: sceneID)
          try Task.checkCancellation()
          guard !exited else { return }
          awaitingWorkflowCameraPermission = false
          return
        }
        try await Task.sleep(for: .milliseconds(100))
      }
    } catch {
      if Task.isCancelled { return }
    }
    close()
  }

  @ViewBuilder
  private func camera(_ id: UUID) -> some View {
    let authorization = AVCaptureDevice.authorizationStatus(for: .video)
    if !VNDocumentCameraViewController.isSupported {
      problem(.unsupported)
    } else if authorization == .denied || authorization == .restricted {
      problem(.denied)
    } else {
      DocumentScanCamera(
        didScan: { accept($0, id: id) },
        didCancel: { flow.cancel(id) },
        didFail: { flow.fail(id, reason: .failed) }
      )
      .id(id)
      .ignoresSafeArea()
    }
  }

  private func problem(_ reason: DocumentScanFlow<CapturedPages>.Problem) -> some View {
    ContentUnavailableView {
      Label("Scan", systemImage: "doc.viewfinder")
    } description: {
      switch reason {
      case .unsupported: Text("Document scanning requires a supported iPhone or iPad camera.")
      case .denied: Text("Camera access is unavailable. Allow camera access for Raiun in Settings.")
      case .failed: Text("The camera could not finish the scan. Try again.")
      case .pageCount: Text(verbatim: ScanEncodingError.pageCount.localizedDescription)
      }
    } actions: {
      if reason == .failed || reason == .pageCount {
        Button("Retry") { if ready { flow = .init() } }
      }
      Button("Cancel", role: .cancel, action: close)
    }
  }

  private func saveForm(pageCount: Int) -> some View {
    NavigationStack {
      Form {
        if review == nil { captureControls(pageCount: pageCount).raiunSettingsRowSurface() }
        Section("Destination") {
          if review == nil && workflowDestination == nil {
            Button(action: openDestinationPicker) {
              VStack(alignment: .leading, spacing: 4) {
                Label("Change scan destination", systemImage: "folder")
                  .font(.subheadline)
                if !needsNewDestination {
                  Text(verbatim: uploadDestination.folderName).foregroundStyle(.primary)
                }
              }
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
              .contentShape(Rectangle())
            }
            .accessibilityLabel("Change scan destination")
            .accessibilityValue(
              Text(verbatim: needsNewDestination ? "" : uploadDestination.folderName)
            )
            .disabled(!ready || sceneID == nil || encoding != nil)
            .accessibilityIdentifier("scan.destination.change")
          } else {
            destinationRow("Folder", value: uploadDestination.folderName)
          }
          if !needsNewDestination { destinationRow("Space", value: uploadDestination.space.name) }
          destinationRow("Account", value: destination.session.account.displayName)
          destinationRow("Server", value: destination.session.account.server.host ?? "")
        }
        .raiunSettingsRowSurface()
        if let review {
          batchReview(review).raiunSettingsRowSurface()
        }
        if let failure {
          Text(verbatim: failure).fixedSize(horizontal: false, vertical: true)
        }
      }
      .scrollContentBackground(.hidden)
      .background { RaiunMenuBackground() }
      .navigationTitle("Scan")
      .navigationBarTitleDisplayMode(.inline)
      .navigationDestination(isPresented: $showDestinationPicker) {
        if let destinationScope {
          ScanDestinationPicker(scope: destinationScope, embedded: true) { choice in
            guard ready, store.scanDestinationIsCurrent(choice.target, choice: choice) else {
              return
            }
            chosenDestination = choice
            needsNewDestination = false
            failure = nil
          }
        }
      }
      .safeAreaInset(edge: .bottom) {
        footer.controlSize(.large).padding().background(.bar)
      }
    }
  }

  private func captureControls(pageCount: Int) -> some View {
    Section {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) { formatChoices(pageCount) }.fixedSize()
        VStack(alignment: .leading, spacing: 4) { formatChoices(pageCount) }
      }
      .buttonStyle(.borderless)
      .disabled(!ready || encoding != nil)
      .accessibilityElement(children: .contain)
      .accessibilityLabel("Format")
      if format == .jpeg {
        Text("JPEG uses one page. For more pages, use PDF or JPEG batch.")
          .font(.caption).foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let encoded {
        scanName
        Text(verbatim: fileName(encoded))
          .font(.body).fixedSize(horizontal: false, vertical: true)
        scanSize(pages: encoded.pageCount, bytes: encoded.data.count)
      } else if let jpegPages {
        scanName
        scanSize(pages: jpegPages.count, bytes: jpegPages.reduce(0) { $0 + $1.count })
      } else if encoding != nil {
        ProgressView("Preparing scan…")
      } else {
        Button("Retry") { prepare(format) }.disabled(!ready)
      }
    }
  }

  @ViewBuilder private func formatChoices(_ pageCount: Int) -> some View {
    formatButton(.pdf, "PDF")
    if pageCount == 1 { formatButton(.jpeg, "JPEG") }
    formatButton(.jpegBatch, "JPEG batch")
  }

  private func formatButton(_ choice: CaptureFormat, _ title: LocalizedStringKey) -> some View {
    Button {
      if choice != format { prepare(choice) }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: format == choice ? "checkmark.circle.fill" : "circle")
          .accessibilityHidden(true)
        Text(title).fixedSize(horizontal: false, vertical: true)
      }
      .frame(minWidth: 44, minHeight: 44)
      .contentShape(Rectangle())
    }
    .accessibilityAddTraits(choice == format ? .isSelected : [])
  }

  private var scanName: some View {
    let title: LocalizedStringKey = format == .jpegBatch ? "Base file name" : "File name"
    return TextField(title, text: $name)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
  }

  private func openDestinationPicker() {
    guard ready, let sceneID else { return }
    if destinationScope == nil {
      destinationScope = try? store.scanDestinationScope(origin: destination, scene: sceneID)
    }
    guard let scope = destinationScope, scope.origin?.id == destination.id, scope.scene == sceneID,
      store.scanDestinationScopeIsCurrent(scope)
    else {
      failure = String(localized: "Scan destination is unavailable.")
      return
    }
    showDestinationPicker = true
  }

  private func scanSize(pages: Int, bytes: Int) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if pages == 1 {
        Text("1 page")
      } else {
        Text("\(pages) pages")
      }
      Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
    }
    .font(.caption).foregroundStyle(theme.mutedText)
  }

  private func batchReview(_ review: ScanBatchReview) -> some View {
    Section("JPEG files") {
      if let jpegPages {
        destinationRow("Base file name", value: review.baseName)
        scanSize(pages: jpegPages.count, bytes: jpegPages.reduce(0) { $0 + $1.count })
      }
      if batchTask != nil {
        ProgressView(stopping ? "Stopping upload…" : "Uploading JPEG files…")
      }
      ForEach(review.targets.indices, id: \.self) { index in
        let target = review.targets[index]
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: target.name).fixedSize(horizontal: false, vertical: true)
          if index < outcomes.count {
            Text(outcomeLabel(outcomes[index])).font(.caption)
          } else if batchFinished {
            Text("Not sent").font(.caption)
          }
        }
      }
      if batchFinished && outcomes.contains(.unknown) {
        Text("The server may have saved a file. Check Transfers and the destination.")
      } else if batchFinished && outcomes.count < review.targets.count
        && outcomes.contains(.uploaded)
      {
        Text("Check Transfers and the destination for the files that were sent.")
      }
      if !batchFinished && batchTask == nil {
        Button("Edit file name") { self.review = nil }
      }
    }
  }

  private func outcomeLabel(_ outcome: ScanBatchUpload.Outcome) -> LocalizedStringKey {
    switch outcome {
    case .uploaded: "Uploaded"
    case .occupied: "Name already in use"
    case .notSent: "Stopped before sending"
    case .unknown: "Result unknown"
    }
  }

  @ViewBuilder
  private var footer: some View {
    if batchTask != nil {
      Button("Stop upload", role: .destructive, action: stopBatch)
        .buttonStyle(.bordered).disabled(stopping).frame(maxWidth: .infinity)
    } else if let retry {
      VStack {
        Button("Retry unsent pages") {
          startBatch(retry.pages, review: retry.review)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!ready)
        Button("Close") { confirmDiscard = true }.buttonStyle(.bordered)
      }
      .frame(maxWidth: .infinity)
    } else if batchFinished {
      Button("Close", action: close).buttonStyle(.bordered).frame(maxWidth: .infinity)
    } else {
      let cancel = Button("Cancel", role: .cancel) { confirmDiscard = true }.buttonStyle(.bordered)
      let submit = Button(submitLabel, action: upload).buttonStyle(.borderedProminent)
        .disabled(!ready || needsNewDestination || (encoded == nil && jpegPages == nil) || !canName)
      if textSize.isAccessibilitySize {
        VStack {
          submit
          cancel
        }.frame(maxWidth: .infinity)
      } else {
        ViewThatFits(in: .horizontal) {
          HStack {
            cancel
            Spacer()
            submit
          }
          VStack {
            submit
            cancel
          }.frame(maxWidth: .infinity)
        }
      }
    }
  }

  private var submitLabel: LocalizedStringKey {
    if review != nil { return "Upload all" }
    return jpegPages == nil ? "Upload" : "Review file names"
  }

  private func destinationRow(_ label: LocalizedStringKey, value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.caption).foregroundStyle(theme.mutedText)
      Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func accept(_ scan: VNDocumentCameraScan, id: UUID) {
    guard case .camera(id) = flow else { return }
    let pages = CapturedPages(pageCount: scan.pageCount, pageAt: { scan.imageOfPage(at: $0) })
    flow.finish(
      id, pages: pages, count: scan.pageCount, maximum: ScanEncoder.maximumPageCount,
      active: ready)
    guard case .review = flow else { return }
    name = defaultFileName()
    prepare(.pdf)
  }

  private func prepare(_ choice: CaptureFormat) {
    guard case .review(let scan) = flow, ready, encoding == nil, review == nil,
      batchTask == nil, !batchFinished, choice != .jpeg || scan.pageCount == 1
    else { return }
    format = choice
    encoded = nil
    jpegPages = nil
    failure = nil
    encoding = Task { @MainActor in
      defer { encoding = nil }
      do {
        let checkAdmission: @MainActor () throws -> Void = {
          guard ready else { throw CancellationError() }
        }
        if choice == .jpegBatch {
          let pages = try await ScanEncoder.encodeJPEGBatch(
            pageCount: scan.pageCount, pageAt: scan.pageAt,
            checkAdmission: checkAdmission)
          try checkAdmission()
          jpegPages = pages
        } else {
          let result = try await ScanEncoder.encode(
            format: choice == .pdf ? .pdf : .jpeg, pageCount: scan.pageCount,
            pageAt: scan.pageAt, checkAdmission: checkAdmission)
          try checkAdmission()
          encoded = result
        }
      } catch is CancellationError {
        return
      } catch let error as ScanEncodingError {
        if ready { failure = error.localizedDescription }
      } catch {
        if ready { failure = "The scan could not be prepared. Try again." }
      }
    }
  }

  private func upload() {
    guard ready, !needsNewDestination, batchTask == nil, !batchFinished, canName else { return }
    failure = nil
    if let jpegPages {
      if let review {
        startBatch(jpegPages, review: review)
      } else {
        do {
          review = try store.reviewScanBatch(
            baseName: ScanFileName.base(name), count: jpegPages.count,
            destination: uploadDestination,
            choice: scanChoice)
        } catch {
          failure = String(localized: "Choose a valid base file name and check the destination.")
        }
      }
      return
    }
    guard let encoded else { return }
    do {
      let transferID = try store.uploadScan(
        encoded, name: fileName(encoded), destination: uploadDestination, choice: scanChoice)
      onInboxSubmission?(transferID)
      close()
    } catch let error as CloudError {
      failure = error.localizedDescription
    } catch {
      failure = "The scan could not be queued. Check the destination and try again."
    }
  }

  private func startBatch(_ pages: [Data], review: ScanBatchReview) {
    guard ready, !needsNewDestination, batchTask == nil, let original = self.review else { return }
    let prefix = Array(outcomes.prefix { $0 == .uploaded })
    guard prefix.count + review.targets.count == original.targets.count else { return }
    let target = uploadDestination
    let choice = scanChoice
    guard let sceneID,
      let operation = try? store.beginScanBatch(
        review, pages: pages, destination: target, ownerScene: sceneID, choice: choice)
    else {
      failure = String(localized: "The batch could not start. Check the destination and Transfers.")
      return
    }
    batch = operation
    flow = .batch
    retry = nil
    batchFinished = false
    failure = nil
    outcomes = prefix
    jpegPages = nil
    batchTask = Task { @MainActor in
      defer {
        batch = nil
        batchTask = nil
      }
      let remaining = await store.uploadScanBatch(
        review, destination: target, operation: operation, choice: choice
      ) {
        if ready && batch === operation { outcomes = prefix + $0 }
      }
      if ready && batch === operation {
        retry = remaining
        if outcomes.contains(.uploaded) { onInboxSubmission?(nil) }
        batchFinished = true
      }
    }
  }

  private func stopBatch() {
    stopping = true
    batch?.stop()
  }

  private func fileName(_ scan: EncodedScan) -> String {
    ScanFileName.base(name) + "." + scan.format.fileExtension
  }

  private func defaultFileName() -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd-HHmmss"
    return "Scan " + formatter.string(from: .now)
  }

  private func discard() {
    flow = .closed
    encoding?.cancel()
    encoded = nil
    jpegPages = nil
    review = nil
    retry = nil
    outcomes = []
    batch?.stop()
    batch = nil
    batchTask?.cancel()
    name = ""
  }

  private func close() {
    guard !exited else { return }
    exited = true
    discard()
    dismiss()
  }
}

struct DocumentScanCamera: UIViewControllerRepresentable {
  let didScan: @MainActor (VNDocumentCameraScan) -> Void
  let didCancel: @MainActor () -> Void
  let didFail: @MainActor () -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(didScan: didScan, didCancel: didCancel, didFail: didFail)
  }

  func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
    let camera = VNDocumentCameraViewController()
    camera.delegate = context.coordinator
    return camera
  }

  func updateUIViewController(_ controller: VNDocumentCameraViewController, context: Context) {}

  static func dismantleUIViewController(
    _ controller: VNDocumentCameraViewController, coordinator: Coordinator
  ) {
    controller.delegate = nil
  }

  @MainActor
  // The iOS 18 SDK exposes the UIKit camera delegate without actor annotations.
  final class Coordinator: NSObject, @preconcurrency VNDocumentCameraViewControllerDelegate {
    let didScan: @MainActor (VNDocumentCameraScan) -> Void
    let didCancel: @MainActor () -> Void
    let didFail: @MainActor () -> Void

    init(
      didScan: @escaping @MainActor (VNDocumentCameraScan) -> Void,
      didCancel: @escaping @MainActor () -> Void,
      didFail: @escaping @MainActor () -> Void
    ) {
      self.didScan = didScan
      self.didCancel = didCancel
      self.didFail = didFail
    }

    func documentCameraViewController(
      _ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan
    ) { didScan(scan) }

    func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
      didCancel()
    }

    func documentCameraViewController(
      _ controller: VNDocumentCameraViewController, didFailWithError error: any Error
    ) { didFail() }
  }
}
