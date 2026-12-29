#if RAIUN_VAULT_LINKED
  import SwiftUI
  import UniformTypeIdentifiers

  struct VaultFileActivityView: View {
    let activity: VaultFileActivity?
    var body: some View {
      switch activity {
      case .receiving(let read, let total):
        ProgressView(value: Double(read), total: Double(total)) {
          Text("Downloading")
        } currentValueLabel: {
          Text(Double(read) / Double(total), format: .percent.precision(.fractionLength(0)))
        }
        .padding()
      case .saving: ProgressView("Saving a copy…")
      case .copying: ProgressView("Copying file…")
      case .creatingFolder: ProgressView("Creating folder…")
      case .renaming: ProgressView("Renaming…")
      case .moving: ProgressView("Moving…")
      case nil: ProgressView("Reading vault")
      }
    }
  }

  struct VaultTransferView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var model: EncryptedSpaceBrowser
    let presentation: UUID
    let review: VaultTransferReview
    @State private var pickerID: UUID?
    @State private var picking = false
    @State private var choosingCloudFile = false
    @State private var pickerFailed = false
    @State private var discardID: UUID?
    @State private var discarding = false

    var body: some View {
      List {
        Section("Destination") {
          Text(verbatim: model.copyPath)
          if let activity = review.activity {
            switch activity {
            case .checking: ProgressView("Checking saved uploads…")
            case .preparing: ProgressView("Preparing a copy…")
            case .sending: ProgressView("Uploading and verifying the encrypted file…")
            case .discarding: ProgressView("Discarding prepared copy…")
            case .verifying: ProgressView("Verifying encrypted file…")
            }
          } else {
            if pickerFailed {
              Text("Couldn’t open the selection in Files. Check access and try again.")
            }
            if let notice = review.notice { feedback(notice) }
            if review.notice == .unavailable {
              Button("Refresh") { run(.reload) }
            } else if review.mode.isRecovery {
              EmptyView()
            } else if let row = review.ready {
              file(row)
              Text(
                "This encrypted copy stays on this device until you upload or discard it. The original stays in its folder."
              )
              .font(.footnote)
              Text(
                "Raiun adds a unique ending. If someone makes changes at the same time, their work could still be overwritten."
              )
              .font(.footnote)
              Button("Upload encrypted file") { run(.send(row.id)) }
                .accessibilityIdentifier("vault.upload.confirm")
              Button("Discard prepared copy", role: .destructive) {
                discardID = row.id
                discarding = true
              }
            } else {
              Button("Choose file", systemImage: "doc.badge.plus") {
                pickerFailed = false
                pickerID = review.id
                picking = true
              }
              if store.allowsVaultCloudCopy {
                Button("Copy from cloud folder", systemImage: "icloud.and.arrow.down") {
                  choosingCloudFile = true
                }
              }
              Text("Choose a nonempty file. Review the encrypted copy before uploading.")
                .font(.footnote)
            }
          }
        }
        if !review.busy && review.notice != .unavailable {
          Section("Interrupted uploads") {
            let pending = review.mode.visibleRows(review.pending)
            if review.incomplete {
              Text("Some upload records couldn’t be read. Check the folder before uploading again.")
              Button("Refresh") { run(.reload) }
            }
            if pending.isEmpty && !review.incomplete && review.notice != .verified {
              if case .scanRecovery = review.mode {
                Text("No matching upload record. Check the vault folder before scanning again.")
              } else {
                Text("No interrupted uploads to check in this folder.")
              }
            } else if !pending.isEmpty {
              Text(
                "Verify downloads the entire encrypted file to check it. Nothing is uploaded again."
              )
              .font(.footnote)
              ForEach(pending) { row in
                Button {
                  run(.verify(row.id))
                } label: {
                  VStack(alignment: .leading) {
                    file(row)
                    Text("Verify")
                  }
                }
              }
            }
          }
        }
        Button {
          model.closeVaultTransfers(presentation, in: store)
        } label: {
          switch review.mode {
          case .folder: Text("Back to folder")
          case .cameraRecovery: Text("Back to camera backup")
          case .scanRecovery: Text("Back to scan")
          }
        }
        .disabled(review.busy)
      }
      .privacySensitive()
      .sheet(isPresented: $choosingCloudFile) {
        VaultCloudCopyView(
          model: model, presentation: presentation,
          direction: .intoVault { request in run(.prepareCloud(request)) })
      }
      .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
        defer { pickerID = nil }
        guard let id = pickerID, id == review.id else { return }
        switch result {
        case .success(let url):
          model.vaultTransfer(.prepare(url), reviewID: id, presentation: presentation, in: store)
        case .failure(let error):
          pickerFailed = VaultFileExport.isPickerFailure(error)
        }
      }
      .confirmationDialog("Discard prepared copy?", isPresented: $discarding, presenting: discardID)
      { id in
        Button("Discard prepared copy", role: .destructive) { run(.discard(id)) }
        Button("Cancel", role: .cancel) {}
      }
    }

    private func run(_ action: VaultTransferReview.Action) {
      model.vaultTransfer(action, reviewID: review.id, presentation: presentation, in: store)
    }

    private func file(_ row: VaultTransferReview.Row) -> some View {
      VStack(alignment: .leading) {
        Text(verbatim: row.label).fixedSize(horizontal: false, vertical: true)
        Text(row.plaintextBytes, format: .byteCount(style: .file)).font(.footnote)
      }
    }

    @ViewBuilder private func feedback(_ notice: VaultTransferReview.Notice) -> some View {
      switch notice {
      case .verified: Label("Encrypted upload verified.", systemImage: "checkmark.circle")
      case .discarded: Text("Prepared copy discarded.")
      case .failed: Text("Couldn’t verify the item or folder. Refresh and try again.")
      case .uncertain:
        Text("Couldn’t verify the upload. Check the folder. No file was uploaded again.")
      case .invalidFile:
        Text("Couldn’t prepare this file. Check its name, size, access and available storage.")
      case .unavailable:
        Text("Couldn’t read saved uploads. Check this folder before uploading again.")
      }
    }
  }
#endif
