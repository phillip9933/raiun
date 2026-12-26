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
    @State private var selectedPages: Set<Int>?

    private var ready: Bool {
      scenePhase == .active && model.imageIsCurrent(presentation, ownerScene: sceneID, in: store)
    }

    var body: some View {
      Group {
        if !ready {
          Text("Vault closed")
        } else {
          switch scan.status {
          case .capturing, .failed: captureContent
          case .uploading:
            VStack(spacing: 12) {
              ProgressView("Uploading encrypted scan…")
              Button("Cancel", role: .cancel) {
                model.stopVaultScan(presentation, scanID: scan.id, in: store)
              }
            }
          case .stopping: ProgressView("Stopping upload…")
          case .saved:
            result("Encrypted scan saved.", symbol: "checkmark.circle")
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
          confirmation = nil
          let indices = included(in: pages)
          guard !indices.isEmpty else { return }
          let capture = VaultScanCapture(
            pageCount: indices.count, pageAt: { try pages.pageAt(indices[$0]) })
          model.uploadVaultScan(
            approved, capture: capture, presentation: presentation, in: store)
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
      .onChange(of: scan.status) { _, status in
        if status.dropsCapture { clear() }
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
        if case .failed(let failure) = scan.status {
          Section {
            switch failure {
            case .limit:
              Text("This scan is too large. Choose fewer pages and review it again.")
            case .encoding:
              Text("Couldn’t prepare the scan. Choose different pages or try again.")
            case .preflight:
              Text(
                "The upload did not start. Check your connection and folder access, then try again."
              )
            case .stopped:
              Text("Upload stopped before sending. Your scanned pages are still here.")
            }
          }
        }
        Section("Scan") {
          let includedPages = included(in: pages)
          LabeledContent("Pages", value: includedPages.count.formatted())
          if includedPages.count == 1 {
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
        if pages.pageCount > 1, canChoosePages {
          Section("Pages to upload") {
            ForEach(0..<pages.pageCount, id: \.self) { index in
              Toggle(
                "Include page \(index + 1)",
                isOn: Binding(
                  get: { selectedPages?.contains(index) ?? true },
                  set: { include in
                    var selection = selectedPages ?? Set(0..<pages.pageCount)
                    if include { selection.insert(index) } else { selection.remove(index) }
                    selectedPages = selection
                    if selection.count != 1 { format = .pdf }
                  }))
            }
          }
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
        .disabled(included(in: pages).isEmpty)
        Button("Cancel", role: .cancel, action: close)
      }
    }

    private var canChoosePages: Bool {
      selectedPages != nil || scan.status == .failed(.limit) || scan.status == .failed(.encoding)
    }

    private func included(in pages: VaultScanCapture) -> [Int] {
      (0..<pages.pageCount).filter { selectedPages?.contains($0) ?? true }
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
        if scan.status == .reviewRequired, scan.recoveryReceipt != nil {
          Button("Check interrupted uploads") {
            model.openVaultTransfers(presentation, ownerScene: sceneID, in: store)
          }
        }
        Button(scan.returnsToEditor ? "Return to editor" : "Back to folder", action: close)
      }
    }

    private func clear() {
      flow = .closed
      name = ""
      confirmation = nil
      selectedPages = nil
    }

    private func close() {
      clear()
      model.closeVaultScan(presentation, scanID: scan.id, in: store)
    }
  }
#endif
