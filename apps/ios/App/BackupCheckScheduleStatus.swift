import SwiftUI

struct BackupCheckScheduleStatus: View {
  @ObservedObject var schedule: BackupCheckSchedule
  let id: UUID

  var body: some View {
    if schedule.backgroundUnavailable {
      Text("iOS could not schedule a background check.")
    }
    if schedule.runningUpload == id {
      ProgressView("Uploading automatic backups…")
    } else {
      lastResult
    }
  }

  @ViewBuilder private var lastResult: some View {
    switch schedule.statuses[id] {
    case .noCandidates:
      Text("No files matched the saved backup settings.")
    case .review:
      Text("Files match the saved settings. Review them to check what needs to be backed up.")
    case .checkFailed:
      Text("The scheduled check could not finish. Review the source and permissions.")
    case .cameraLimit:
      Text(
        "Scheduled camera checks support up to 20,000 Photos items, including items excluded at setup. Choose a narrower date range or media type."
      )
    case .automaticResult(let count):
      if count > 0 {
        Text("\(count) files backed up")
      } else {
        Text("No files uploaded in the last automatic backup.")
      }
    case .folderMissing:
      Text(
        "A backup folder is missing. Create it yourself or enable Create missing backup folders.")
    case .folderUnconfirmed:
      Text(
        "Raiun could not verify a backup folder. Check it on the server. Automatic uploads to that path are blocked."
      )
    case .folderLimit:
      Text("Raiun created eight folders. Remaining folders will be checked on a later pass.")
    case .automaticStopped:
      Text(
        "Automatic backup could not finish. Check Transfers and review the destination.")
    case nil:
      Text("Waiting for the first scheduled check.")
    }
  }
}
