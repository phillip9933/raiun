#if RAIUN_VAULT_LINKED
  import RaiunCore
  import SwiftUI
  import UniformTypeIdentifiers

  struct VaultCameraBackupReviewView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.raiunSceneID) private var sceneID
    @ObservedObject var model: EncryptedSpaceBrowser
    let presentation: UUID
    @State private var pickingFolder = false
    @State private var pickerReviewID: UUID?
    @State private var pickerFailed = false
    @State private var confirmingPhotos = false
    @State private var confirmingReplacement = false
    @State private var confirmingRemoval = false
    @State private var confirmingUpload = false
    @State private var upload: CameraUpload?
    @State private var scheduleApproval: UUID?
    @State private var confirmingWatch = false
    @State private var confirmingBackup = false
    @State private var backupReviewID: UUID?

    private struct CameraUpload {
      let reviewID: UUID
      let file: EncryptedCameraBackupPlan.File
    }

    private func label(
      _ source: EncryptedSpaceBrowser.VaultCameraBackupReview.Source, savedID: UUID?
    ) -> String {
      let category: String
      if source.picked == nil {
        category = String(localized: "Backup & sync")
      } else if source.id == savedID {
        category = String(localized: "Saved on this device")
      } else {
        category = String(localized: "New")
      }
      return category + " · " + source.name
    }

    @ViewBuilder private func scheduleControl(
      _ review: EncryptedSpaceBrowser.VaultCameraBackupReview
    ) -> some View {
      let enabled = review.saved?.schedule != nil
      if enabled
        || (review.saved?.canPrepareUpload == true && review.selection != nil
          && review.sourceID == review.saved?.sourceID)
      {
        Toggle(
          "Whenever I unlock this vault",
          isOn: Binding(
            get: { enabled },
            set: { requested in
              if requested {
                scheduleApproval = review.id
              } else {
                model.setAutomaticCamera(
                  false, presentation: presentation, reviewID: review.id, in: store)
              }
            })
        )
        .disabled(review.busy)
        .accessibilityIdentifier("vault.camera.schedule")
        .confirmationDialog(
          "Enable automatic camera backup?",
          isPresented: Binding(
            get: { scheduleApproval != nil }, set: { if !$0 { scheduleApproval = nil } }),
          presenting: scheduleApproval
        ) { id in
          Button("Enable automatic backup") {
            model.setAutomaticCamera(true, presentation: presentation, reviewID: id, in: store)
          }
          Button("Cancel", role: .cancel) {}
        } message: { _ in
          Text(
            "Checks start when you return to the vault folder and repeat every 15 minutes while the vault is open. New files get unique encrypted names to reduce overwrite risk. Mobile data may be used."
          )
        }
        Text(
          "New files are prepared only while the vault is unlocked. With App Lock off, an encrypted upload already in progress can finish in the background."
        )
        .font(.footnote).foregroundStyle(.secondary)
      }
    }

    @ViewBuilder private func automaticControls(
      _ review: EncryptedSpaceBrowser.VaultCameraBackupReview
    ) -> some View {
      if review.saved?.canPrepareUpload == true && review.sourceID == review.selection?.sourceID
        && review.selection != nil && review.saved?.schedule == nil
      {
        Button("While this review stays open", systemImage: "clock.arrow.circlepath") {
          backupReviewID = review.id
          confirmingWatch = true
        }
        .disabled(review.busy)
        .confirmationDialog(
          "Start automatic encrypted backup?", isPresented: $confirmingWatch,
          presenting: backupReviewID
        ) { id in
          Button("Start backup") {
            model.beginCameraWatch(presentation, reviewID: id, in: store)
            backupReviewID = nil
          }
          Button("Cancel", role: .cancel) { backupReviewID = nil }
        } message: { _ in
          if review.photosSelected {
            Text(
              "Check Photos now and every 15 minutes for up to eight files. Locking or leaving stops new uploads. Random names reduce the risk of overwriting a simultaneous upload."
            )
          } else {
            Text(
              "Check now and every 15 minutes. Upload up to 16 new photos or videos each time. Leaving this screen or locking stops new uploads. Random suffixes reduce the risk of overwriting a simultaneous upload."
            )
          }
        }
      }
      scheduleControl(review)
    }

    @ViewBuilder private func manualControls(
      _ review: EncryptedSpaceBrowser.VaultCameraBackupReview
    ) -> some View {
      Button("Review new camera files", systemImage: "photo.stack") {
        model.compareCameraSource(presentation, reviewID: review.id, in: store)
      }
      .disabled(review.busy)
      if review.saved?.canPrepareUpload == true {
        Toggle(
          "Finish manual uploads in the background",
          isOn: Binding(
            get: { review.finishCurrentUpload },
            set: {
              model.setCameraContinuation(
                $0, presentation: presentation, reviewID: review.id, in: store)
            }
          )
        )
        .disabled(review.busy)
        .accessibilityIdentifier("vault.camera.continue")
        if review.finishCurrentUpload {
          Text(
            "Only an encrypted upload already in progress with a unique name can finish. App Lock must be off. Reopen the vault to verify the upload."
          )
          .font(.footnote).foregroundStyle(.secondary)
        }
      }
    }

    private func interruptedUploads(_ review: EncryptedSpaceBrowser.VaultCameraBackupReview)
      -> some View
    {
      Button("Check interrupted uploads", systemImage: "arrow.triangle.2.circlepath") {
        model.openVaultTransfers(presentation, ownerScene: sceneID, in: store)
      }
      .disabled(review.busy)
    }

    @ViewBuilder private func photoPaging(_ review: EncryptedSpaceBrowser.VaultCameraBackupReview)
      -> some View
    {
      if review.watchID == nil && review.photosSelected {
        if review.photoBrowsing.hasPrevious {
          Button("Previous page", systemImage: "chevron.left") {
            model.reviewPhotos(presentation, reviewID: review.id, in: store, move: .previous)
          }
        }
        if review.photoBrowsing.hasNext {
          Button("Next page", systemImage: "chevron.right") {
            model.reviewPhotos(presentation, reviewID: review.id, in: store, move: .next)
          }
        }
      }
    }

    private func chooseFolder(_ review: EncryptedSpaceBrowser.VaultCameraBackupReview) {
      pickerFailed = false
      pickerReviewID = review.id
      pickingFolder = true
    }

    private func pageAction(_ reviewID: UUID) -> some View {
      Button("Back up this page with unique names", systemImage: "arrow.up.circle") {
        backupReviewID = reviewID
        confirmingBackup = true
      }
      .confirmationDialog(
        "Back up encrypted camera files?", isPresented: $confirmingBackup,
        presenting: backupReviewID
      ) { id in
        Button("Start backup") {
          model.backUpCameraPage(presentation, reviewID: id, in: store)
          backupReviewID = nil
        }
        Button("Cancel", role: .cancel) { backupReviewID = nil }
      } message: { _ in
        Text(
          "Keep Raiun open and the vault unlocked. Each copy adds a random suffix to its file name. A server without atomic creation can still overwrite a file during a concurrent write."
        )
      }
    }

    var body: some View {
      if model.imageIsCurrent(presentation, ownerScene: sceneID, in: store),
        let review = model.cameraReview
      {
        List {
          Section("Camera backup review") {
            if review.watchID == nil && !review.submission.needsVerification {
              interruptedUploads(review)
            }
            Button("Back to folder", systemImage: "arrow.left") {
              model.closeCameraReview(presentation, in: store)
            }
          }
          if let token = review.watchID {
            Section {
              Button("Stop automatic backup", systemImage: "stop.circle") {
                model.endCameraWatch(token)
              }
              Text("Checking every 15 minutes while this screen is open.")
                .font(.footnote).foregroundStyle(.secondary)
            }
          } else {
            Section("Source") {
              if let saved = review.saved {
                if review.selection != nil && review.sourceID == review.selection?.sourceID {
                  LabeledContent {
                    Text(
                      saved.activatedAt,
                      format: .dateTime.year().month().day().hour().minute().second())
                  } label: {
                    if review.photosSelected {
                      Text("Captured after")
                    } else {
                      Text("Review files modified after")
                    }
                  }
                } else if review.selection == nil {
                  Text(
                    "The saved setup uses a different vault folder or the source settings changed.")
                }
                Button("Forget camera review setup", role: .destructive) {
                  confirmingRemoval = true
                }
                .disabled(review.busy)
                .confirmationDialog("Forget camera review setup?", isPresented: $confirmingRemoval)
                {
                  Button("Forget setup", role: .destructive) {
                    model.forgetCameraSetup(presentation, reviewID: review.id, in: store)
                  }
                } message: {
                  Text(
                    "This removes the setup for this sign-in. Files and ordinary backups stay unchanged."
                  )
                }
              }
              if review.profilesUnavailable {
                Text(
                  "Saved backup folders are unavailable. You can still choose a folder in Files."
                )
                .font(.footnote).foregroundStyle(.secondary)
              }
              if pickerFailed || isFolderSelectionFailure(review.result) {
                Text("Couldn’t open the selection in Files. Check access and try again.")
                Button("Choose folder again", systemImage: "arrow.clockwise") {
                  chooseFolder(review)
                }
                .disabled(review.busy)
              } else {
                Button("Choose folder in Files", systemImage: "folder") { chooseFolder(review) }
                  .disabled(review.busy)
              }
              if review.photosSelected {
                Label("Photos", systemImage: "photo.on.rectangle")
                Text(
                  "Local originals only. Live Photos include a separate video. No iCloud downloads."
                )
                .font(.footnote).foregroundStyle(.secondary)
              } else {
                Button("Use Photos", systemImage: "photo.on.rectangle") {
                  backupReviewID = review.id
                  confirmingPhotos = true
                }
                .disabled(review.busy)
                .confirmationDialog(
                  "Back up new captures from Photos?", isPresented: $confirmingPhotos,
                  presenting: backupReviewID
                ) { id in
                  Button("Use Photos") {
                    model.savePhotosSetup(presentation, reviewID: id, in: store)
                    backupReviewID = nil
                  }
                  Button("Cancel", role: .cancel) { backupReviewID = nil }
                } message: { _ in
                  Text(
                    "Only photos and videos taken after setup qualify. This replaces any saved encrypted camera setup and requires full Photos access. Uploads need your approval."
                  )
                }
              }
              if !review.photosSelected && !review.sources.isEmpty {
                Menu {
                  ForEach(review.sources) { source in
                    Button {
                      model.selectCameraSource(
                        source.id, presentation: presentation, reviewID: review.id, in: store)
                    } label: {
                      Text(verbatim: label(source, savedID: review.saved?.sourceID))
                    }
                  }
                } label: {
                  let selected = review.sources.first { $0.id == review.sourceID }
                  if let selected {
                    Text(verbatim: label(selected, savedID: review.saved?.sourceID))
                  } else {
                    Text("Choose a saved source folder")
                  }
                }
                .disabled(review.busy)
                if review.selection == nil || review.selection?.sourceID != review.sourceID {
                  Text(
                    "Save this source and the open vault folder on this device. Only photos and videos modified after saving qualify. Nothing runs automatically."
                  )
                  .font(.footnote).foregroundStyle(.secondary)
                  Button("Save camera review setup", systemImage: "checkmark") {
                    if review.saved != nil {
                      confirmingReplacement = true
                    } else {
                      model.saveCameraSetup(presentation, reviewID: review.id, in: store)
                    }
                  }
                  .disabled(review.sourceID == nil || review.busy)
                  .confirmationDialog(
                    "Replace camera review setup?", isPresented: $confirmingReplacement
                  ) {
                    Button("Replace setup", role: .destructive) {
                      model.saveCameraSetup(presentation, reviewID: review.id, in: store)
                    }
                  } message: {
                    if let selected = review.sources.first(where: { $0.id == review.sourceID }) {
                      Text(verbatim: label(selected, savedID: review.saved?.sourceID))
                    }
                    Text(
                      "This replaces the saved folders for this sign-in and starts a new date cutoff."
                    )
                  }
                }
              }
              Text(
                "Uploads using the original file name require verified create-only support from your server."
              )
              .font(.footnote).foregroundStyle(.secondary)
            }
            if review.selection != nil && review.sourceID == review.selection?.sourceID {
              Section("One-time backup") {
                manualControls(review)
              }
            }
            if review.saved?.schedule != nil
              || (review.saved?.canPrepareUpload == true && review.selection != nil
                && review.sourceID == review.selection?.sourceID)
            {
              Section("Automatic camera backup") {
                automaticControls(review)
              }
            }
          }
          if review.photosSelected && review.skippedPhotos > 0 {
            Text(
              "Some originals were unavailable, too large or could not be verified. They can be reviewed again."
            )
          }
          switch review.result {
          case .idle, .folderSelectionFailed:
            EmptyView()
          case .saving:
            ProgressView("Checking folders…")
          case .checking:
            ProgressView("Checking for stable camera files…")
          case .uploading(let label):
            ProgressView("Uploading encrypted camera file…")
            Text(verbatim: label).lineLimit(2).truncationMode(.middle)
            if review.watchID == nil {
              Button("Cancel") { model.cancelCameraDelivery(presentation, in: store) }
            }
          case .uploaded:
            Text("Encrypted camera upload verified.")
          case .uploadFailed:
            uploadProblem(review)
          case .backupFinished(let count):
            LabeledContent("Encrypted camera files verified", value: count.formatted())
            photoPaging(review)
          case .backupStopped(let count):
            LabeledContent("Encrypted camera files verified", value: count.formatted())
            uploadProblem(review)
            photoPaging(review)
          case .photosPermission:
            Text("Allow full Photos access in Settings, then reopen camera backup.")
          case .photosLimit:
            Text("More than 20,000 captures match this setup. Choose a smaller source in Files.")
          case .photos(_, let items):
            Section("New camera files") {
              if items.isEmpty {
                Text("No new files on this page.")
              }
              ForEach(items) { item in
                Text(verbatim: item.label)
              }
              if review.reservedCount > 0 {
                Text("Camera files from earlier backup attempts were skipped.")
              }
              if review.watchID == nil {
                if !items.isEmpty { pageAction(review.id) }
                photoPaging(review)
              }
            }
          case .failed:
            Text("Could not verify the setup. Check folder access and reopen the review.")
            photoPaging(review)
          case .candidates(let names, let occupied, let page, let pages, _):
            Section("New camera files") {
              if review.watchID == nil && pages.count > 1 {
                Text("Page \(page + 1) of \(pages.count)")
                Button("Previous page", systemImage: "chevron.left") {
                  model.compareCameraSource(
                    presentation, reviewID: review.id, in: store, page: page - 1)
                }
                .disabled(page == 0)
                Button("Next page", systemImage: "chevron.right") {
                  model.compareCameraSource(
                    presentation, reviewID: review.id, in: store, page: page + 1)
                }
                .disabled(page + 1 >= pages.count)
              }
              if names.isEmpty && occupied == 0 && review.reservedCount == 0 {
                Text("No new files to review.")
              }
              if occupied > 0 { Text("Names already in the vault were skipped.") }
              if review.reservedCount > 0 {
                Text("Camera files from earlier backup attempts were skipped.")
              }
              ForEach(names.indices, id: \.self) { index in
                let name = names[index]
                if review.watchID == nil,
                  let file = review.uploadable.first(where: {
                    $0.path.first?.utf8.elementsEqual(name.utf8) == true
                  })
                {
                  Button {
                    upload = CameraUpload(reviewID: review.id, file: file)
                    confirmingUpload = true
                  } label: {
                    Label {
                      Text(verbatim: name)
                    } icon: {
                      Image(systemName: "arrow.up.circle")
                    }
                  }
                  .accessibilityHint("Review this file for encrypted upload.")
                } else {
                  Text(verbatim: name)
                }
              }
              if review.watchID == nil && !review.uniqueCandidates.isEmpty {
                LabeledContent(
                  "Files ready for backup", value: review.uniqueCandidates.count.formatted())
                pageAction(review.id)
              }
            }
          }
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) {
          (result: Result<URL, any Error>) in
          defer { pickerReviewID = nil }
          guard let id = pickerReviewID, id == model.cameraReview?.id,
            model.imageIsCurrent(presentation, ownerScene: sceneID, in: store)
          else { return }
          switch result {
          case .success(let url):
            model.pickCameraFolder(
              url, presentation: presentation, reviewID: id, ownerScene: sceneID, in: store)
          case .failure(let error):
            pickerFailed = VaultFileExport.isPickerFailure(error)
          }
        }
        .confirmationDialog(
          "Upload encrypted camera file?", isPresented: $confirmingUpload,
          presenting: upload
        ) { approval in
          Button("Upload encrypted file") {
            model.uploadCameraFile(
              approval.file, presentation: presentation, reviewID: approval.reviewID, in: store)
            upload = nil
          }
          Button("Cancel", role: .cancel) { upload = nil }
        } message: { approval in
          Text(verbatim: approval.file.path[0])
        }
        .task(id: review.watchID) {
          if let token = review.watchID {
            await model.runCameraWatch(token, presentation: presentation, in: store)
          }
        }
        .onDisappear {
          if let token = review.watchID { model.endCameraWatch(token) }
        }
        .privacySensitive()
        .accessibilityIdentifier("vault.camera-backup.review")
      }
    }

    private func isFolderSelectionFailure(
      _ result: EncryptedSpaceBrowser.VaultCameraBackupReview.Result
    ) -> Bool {
      if case .folderSelectionFailed = result { return true }
      return false
    }

    @ViewBuilder private func uploadProblem(
      _ review: EncryptedSpaceBrowser.VaultCameraBackupReview
    ) -> some View {
      if review.submission.needsVerification {
        Text("Raiun couldn’t verify the last upload. Check it before trying again.")
        interruptedUploads(review)
      } else if review.submission == .notStarted {
        Text("The last upload did not start. Review the camera files again to continue.")
      } else {
        Text("Backup stopped. Review the remaining camera files before continuing.")
      }
    }
  }
#endif
