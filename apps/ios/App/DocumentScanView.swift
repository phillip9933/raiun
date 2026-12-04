import AVFoundation
import Foundation
import RaiunCore
import SwiftUI
import VisionKit

struct DocumentScanView: View {
  let destination: OrdinaryFolderDestination
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.dynamicTypeSize) private var textSize
  @Environment(\.scenePhase) private var scenePhase
  @State private var format: ScanFormat = .pdf
  @State private var name = ""
  @State private var capture: Capture?
  @State private var encoding: Task<Void, Never>?
  @State private var encoded: EncodedScan?
  @State private var failure: String?

  private struct Capture: Identifiable {
    let id = UUID()
    let format: ScanFormat
  }

  private var current: Bool { store.folderDestinationIsCurrent(destination) }
  private var ready: Bool { current && scenePhase == .active }

  var body: some View {
    NavigationStack {
      Form {
        Section("Destination") {
          destinationRow("Account", value: destination.session.account.displayName)
          destinationRow("Server", value: destination.session.account.server.host ?? "")
          destinationRow("Space", value: destination.space.name)
          destinationRow("Folder", value: destination.folderName)
        }
        Section {
          Picker("Format", selection: $format) {
            Text("PDF").tag(ScanFormat.pdf)
            Text("JPEG").tag(ScanFormat.jpeg)
          }
          .disabled(encoded != nil || encoding != nil)
          if format == .jpeg {
            Text("JPEG uses one page. For more pages, use PDF.")
              .font(.caption).foregroundStyle(RaiunTheme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
          }
          if let encoded {
            TextField("File name", text: $name)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
            Text(verbatim: fileName(encoded))
              .font(.body).fixedSize(horizontal: false, vertical: true)
            Text(encoded.pageCount == 1 ? "1 page" : "\(encoded.pageCount) pages")
              .font(.caption).foregroundStyle(RaiunTheme.mutedText)
            Text(
              ByteCountFormatter.string(
                fromByteCount: Int64(encoded.data.count), countStyle: .file)
            )
            .font(.caption).foregroundStyle(RaiunTheme.mutedText)
            Button("Discard scan", role: .destructive) {
              self.encoded = nil
              failure = nil
            }
          } else if encoding != nil {
            ProgressView("Preparing scan…")
          } else {
            Button("Open camera", systemImage: "camera", action: openCamera)
              .disabled(!ready)
          }
          if let failure {
            Text(verbatim: failure).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .navigationTitle("Scan document")
      .navigationBarTitleDisplayMode(.inline)
      .safeAreaInset(edge: .bottom) {
        footer.controlSize(.large).padding().background(.bar)
      }
    }
    .fullScreenCover(item: $capture) { request in
      DocumentScanCamera(
        didScan: { accept($0, request: request) },
        didCancel: { finishCamera(request) },
        didFail: {
          if finishCamera(request) { failure = "The camera could not finish the scan. Try again." }
        }
      )
      .ignoresSafeArea()
    }
    .onChange(of: current) { _, isCurrent in
      if !isCurrent { close() }
    }
    .onChange(of: scenePhase) { _, phase in
      // The system camera permission prompt may temporarily make the scene inactive
      // during capture. Discard buffered content on any loss of activation.
      if phase == .background || (phase == .inactive && capture == nil) { close() }
    }
    .onDisappear {
      if capture == nil { discard() }
    }
  }

  @ViewBuilder
  private var footer: some View {
    let cancel = Button("Cancel", role: .cancel, action: close).buttonStyle(.bordered)
    let submit = Button("Upload", action: upload).buttonStyle(.borderedProminent)
      .disabled(
        !ready || encoded == nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    if textSize.isAccessibilitySize {
      VStack {
        submit
        cancel
      }.frame(maxWidth: .infinity)
    } else {
      HStack {
        cancel
        Spacer()
        submit
      }
    }
  }

  private func destinationRow(_ label: LocalizedStringKey, value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.caption).foregroundStyle(RaiunTheme.mutedText)
      Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func openCamera() {
    guard ready, capture == nil, encoding == nil, encoded == nil else { return }
    guard VNDocumentCameraViewController.isSupported else {
      failure = "Document scanning requires a supported iPhone or iPad camera."
      return
    }
    let authorization = AVCaptureDevice.authorizationStatus(for: .video)
    guard authorization != .denied, authorization != .restricted else {
      failure = "Camera access is unavailable. Allow camera access for Raiun in Settings."
      return
    }
    failure = nil
    capture = Capture(format: format)
  }

  @discardableResult
  private func finishCamera(_ request: Capture) -> Bool {
    guard capture?.id == request.id else { return false }
    capture = nil
    return true
  }

  private func accept(_ scan: VNDocumentCameraScan, request: Capture) {
    guard finishCamera(request), ready else { return }
    encoding = Task { @MainActor in
      defer { encoding = nil }
      do {
        let result = try await ScanEncoder.encode(
          format: request.format, pageCount: scan.pageCount,
          pageAt: { scan.imageOfPage(at: $0) },
          checkAdmission: {
            guard ready else { throw CancellationError() }
          })
        try Task.checkCancellation()
        guard ready else { return }
        name = defaultFileName()
        encoded = result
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
    guard ready, let encoded else { return }
    do {
      try store.uploadScan(
        encoded, name: fileName(encoded), destination: destination)
      close()
    } catch let error as CloudError {
      failure = error.localizedDescription
    } catch {
      failure = "The scan could not be queued. Check the destination and try again."
    }
  }

  private func fileName(_ scan: EncodedScan) -> String {
    name.trimmingCharacters(in: .whitespacesAndNewlines) + "." + scan.format.fileExtension
  }

  private func defaultFileName() -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd-HHmmss"
    return "Scan " + formatter.string(from: .now)
  }

  private func discard() {
    capture = nil
    encoding?.cancel()
    encoded = nil
    name = ""
  }

  private func close() {
    discard()
    dismiss()
  }
}

private struct DocumentScanCamera: UIViewControllerRepresentable {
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
