#if RAIUN_VAULT_LINKED
  import AVFoundation
  import Foundation
  import RaiunCore
  import SwiftUI
  import VisionKit

  struct VaultDocumentScanView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.raiunSceneID) private var sceneID
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: EncryptedSpaceBrowser
    let presentation: UUID
    let scan: EncryptedSpaceBrowser.VaultScanState

    @State private var flow = DocumentScanFlow<VaultScanCapture>()
    @State private var format: ScanFormat = .pdf
    @State private var name = ""
    @State private var confirmation: VaultScanReview?
    @State private var invalidName = false

    private var ready: Bool {
      scenePhase == .active && model.imageIsCurrent(presentation, ownerScene: sceneID, in: store)
    }

    var body: some View {
      Group {
        if !ready {
          Text("Vault closed")
        } else {
          switch scan.status {
          case .capturing: captureContent
          case .uploading:
            VStack(spacing: 12) {
              ProgressView("Uploading encrypted scan…")
              Button("Cancel", role: .cancel, action: close)
            }
          case .stopping: ProgressView("Stopping upload…")
          case .saved:
            result("Encrypted scan saved.", symbol: "checkmark.circle")
          case .failed:
            result("Couldn’t save the encrypted scan.", symbol: "exclamationmark.circle")
          case .reviewRequired:
            result(
              "Couldn’t verify the encrypted scan upload. Check the vault folder before scanning again.",
              symbol: "exclamationmark.circle")
          }
        }
      }
      .privacySensitive()
      .confirmationDialog(
        "Upload encrypted scan?",
        isPresented: Binding(
          get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
        titleVisibility: .visible, presenting: confirmation
      ) { approved in
        Button("Upload encrypted scan") {
          guard ready, case .review(let pages) = flow else { return }
          flow = .closed
          confirmation = nil
          model.uploadVaultScan(approved, capture: pages, presentation: presentation, in: store)
        }
        Button("Cancel", role: .cancel) {}
      } message: { approved in
        Text(
          "Raiun will save “\(approved.target.name)” in this vault folder. A server without atomic creation can still overwrite a file during a concurrent write."
        )
      }
      .onChange(of: ready) { _, current in
        if !current { clear() }
      }
      .onDisappear(perform: clear)
    }

    @ViewBuilder private var captureContent: some View {
      switch flow {
      case .camera(let id):
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        if !VNDocumentCameraViewController.isSupported {
          problem(.unsupported)
        } else if authorization == .denied || authorization == .restricted {
          problem(.denied)
        } else {
          DocumentScanCamera(
            didScan: { accept($0, id: id) },
            didCancel: {
              guard ready, case .camera(id) = flow else { return }
              flow.cancel(id)
              close()
            },
            didFail: { flow.fail(id, reason: .failed) }
          )
          .id(id)
          .ignoresSafeArea()
        }
      case .problem(let reason):
        problem(reason)
      case .review(let pages):
        review(pages)
      case .batch, .closed:
        Color.clear
      }
    }

    private func accept(_ scanned: VNDocumentCameraScan, id: UUID) {
      guard case .camera(id) = flow else { return }
      let pages = VaultScanCapture(
        pageCount: scanned.pageCount, pageAt: { scanned.imageOfPage(at: $0) })
      flow.finish(
        id, pages: pages, count: pages.pageCount, maximum: ScanEncoder.maximumPageCount,
        active: ready)
      guard case .review = flow else { return }
      name = String(localized: "Scan")
    }

    private func review(_ pages: VaultScanCapture) -> some View {
      Form {
        Section("Scan") {
          LabeledContent("Pages", value: pages.pageCount.formatted())
          if pages.pageCount == 1 {
            Picker("Format", selection: $format) {
              Text("PDF").tag(ScanFormat.pdf)
              Text("JPEG").tag(ScanFormat.jpeg)
            }
          }
          TextField("File name", text: $name)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .onChange(of: name) { _, _ in invalidName = false }
          if invalidName { Text("Choose a valid file name.") }
        }
        Button("Review encrypted scan") {
          let base = ScanFileName.base(name)
          guard !base.isEmpty, base != ".", base != "..",
            let approved = model.reviewVaultScan(
              label: base + "." + format.fileExtension, format: format, scanID: scan.id,
              presentation: presentation, in: store)
          else {
            invalidName = true
            return
          }
          confirmation = approved
        }
        Button("Cancel", role: .cancel, action: close)
      }
    }

    private func problem(_ reason: DocumentScanFlow<VaultScanCapture>.Problem) -> some View {
      ContentUnavailableView {
        Label("Scan", systemImage: "doc.viewfinder")
      } description: {
        switch reason {
        case .unsupported: Text("Document scanning requires a supported iPhone or iPad camera.")
        case .denied:
          Text("Camera access is unavailable. Allow camera access for Raiun in Settings.")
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

    private func result(_ text: LocalizedStringKey, symbol: String) -> some View {
      ContentUnavailableView {
        Label(text, systemImage: symbol)
      } description: {
        EmptyView()
      } actions: {
        Button(scan.returnsToEditor ? "Return to editor" : "Back to folder", action: close)
      }
    }

    private func clear() {
      flow = .closed
      name = ""
      confirmation = nil
    }

    private func close() {
      clear()
      model.closeVaultScan(presentation, scanID: scan.id, in: store)
    }
  }
#endif
