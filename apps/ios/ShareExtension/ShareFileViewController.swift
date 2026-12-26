import RaiunCore
import UIKit
import UniformTypeIdentifiers

final class ShareFileViewController: UIViewController {
  private let detailLabel = UILabel()
  private let titleLabel = UILabel()
  private let statusLabel = UILabel()
  private let saveButton = UIButton(type: .system)
  private let dismissButton = UIButton(type: .system)

  private var attachment: ShareFileAttachment?
  private var publication: ShareFilePublication?
  private var providerProgress: Progress?
  private var timeout: Task<Void, Never>?
  private var outcome: ShareFilePublication.Outcome?
  private var requestEnded = false

  override func viewDidLoad() {
    super.viewDidLoad()
    isModalInPresentation = true
    buildView()
    attachment = ShareFileAttachment(items: extensionContext?.inputItems ?? [])
    if let attachment {
      let name = ShareHandoffStore.displayName(attachment.suggestedName)
      let type = UTType(attachment.contentIdentifier)?.localizedDescription
      let detail = [name, type].compactMap { $0 }.joined(separator: "\n")
      detailLabel.text = detail
      detailLabel.isHidden = detail.isEmpty
      statusLabel.text = String(localized: "Save one file on this device for review in Raiun.")
    } else {
      saveButton.isHidden = true
      statusLabel.text = String(localized: "Share one file, photo, video, or audio recording.")
    }
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    stopPublication(timedOut: false)
    timeout?.cancel()
  }

  private func buildView() {
    view.backgroundColor = .systemBackground
    let scroll = UIScrollView()
    scroll.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(scroll)

    titleLabel.text = String(localized: "Save to Raiun")
    titleLabel.font = .preferredFont(forTextStyle: .title2)
    titleLabel.accessibilityTraits.insert(.header)
    statusLabel.font = .preferredFont(forTextStyle: .body)
    detailLabel.font = .preferredFont(forTextStyle: .headline)
    detailLabel.isHidden = true
    for label in [titleLabel, detailLabel, statusLabel] {
      label.adjustsFontForContentSizeCategory = true
      label.numberOfLines = 0
    }
    configure(saveButton, title: String(localized: "Save File"))
    configure(dismissButton, title: String(localized: "Cancel"))
    saveButton.addTarget(self, action: #selector(saveFile), for: .touchUpInside)
    dismissButton.addTarget(self, action: #selector(dismissRequest), for: .touchUpInside)

    let stack = UIStackView(arrangedSubviews: [
      titleLabel, detailLabel, statusLabel, saveButton, dismissButton,
    ])
    stack.axis = .vertical
    stack.spacing = 16
    stack.isLayoutMarginsRelativeArrangement = true
    stack.directionalLayoutMargins = NSDirectionalEdgeInsets(
      top: 24, leading: 20, bottom: 24, trailing: 20)
    stack.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(stack)
    let safe = view.safeAreaLayoutGuide
    let content = scroll.contentLayoutGuide
    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: safe.topAnchor),
      scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
      stack.topAnchor.constraint(equalTo: content.topAnchor),
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
      stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
    ])
  }

  private func configure(_ button: UIButton, title: String) {
    button.setTitle(title, for: .normal)
    button.titleLabel?.numberOfLines = 0
    button.titleLabel?.font = .preferredFont(forTextStyle: .body)
    button.titleLabel?.adjustsFontForContentSizeCategory = true
    button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
  }

  @objc private func saveFile() {
    guard !requestEnded, outcome == nil, publication == nil, let attachment else { return }
    let job = ShareFilePublication()
    publication = job
    saveButton.isEnabled = false
    report(String(localized: "Saving file…"))
    let suggestedName = attachment.suggestedName
    let contentIdentifier = attachment.contentIdentifier
    providerProgress = attachment.provider.loadFileRepresentation(
      forTypeIdentifier: contentIdentifier
    ) { [weak self] temporaryFile, error in
      // The provider can delete the URL when this callback returns. Only the outcome crosses actors.
      guard
        let result = job.publishFromCallback(
          temporaryFile: temporaryFile, providerFailed: error != nil, suggestedName: suggestedName,
          contentIdentifier: contentIdentifier)
      else { return }
      Task { @MainActor [weak self] in self?.finish(result) }
    }
    timeout = Task { [weak self] in
      do { try await Task.sleep(for: ShareFilePublication.timeLimit) } catch { return }
      self?.stopPublication(timedOut: true)
    }
  }

  @objc private func dismissRequest() {
    if outcome == nil, publication != nil {
      stopPublication(timedOut: false)
      return
    }
    guard !requestEnded else { return }
    requestEnded = true
    if outcome == .saved {
      extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
    } else if outcome == nil || outcome == .stopped {
      extensionContext?.cancelRequest(
        withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    } else {
      extensionContext?.cancelRequest(withError: NSError(domain: "app.raiun.ios.share", code: 1))
    }
  }

  private func stopPublication(timedOut: Bool) {
    guard let publication, outcome == nil else { return }
    if publication.stop() {
      dismissButton.isEnabled = false
      report(String(localized: "Stopping…"))
    } else {
      providerProgress?.cancel()
      finish(timedOut ? .timedOut : .stopped)
    }
  }

  private func finish(_ result: ShareFilePublication.Outcome) {
    guard !requestEnded, outcome == nil else { return }
    timeout?.cancel()
    timeout = nil
    providerProgress = nil
    publication = nil
    attachment = nil
    outcome = result
    saveButton.isHidden = true
    dismissButton.setTitle(String(localized: "Done"), for: .normal)
    dismissButton.isEnabled = true
    let message: String
    switch result {
    case .saved:
      message = String(
        localized:
          "Saved on this device. Open the destination folder in Raiun, then choose + → Shared with Raiun."
      )
    case .stopped: message = String(localized: "Saving stopped before the file was added.")
    case .timedOut: message = String(localized: "Saving took too long. The file was not added.")
    case .tooLarge: message = String(localized: "This file exceeds the 64 MiB limit.")
    case .invalidFile: message = String(localized: "Raiun could not use this file.")
    case .unavailable: message = String(localized: "Raiun could not save the file on this device.")
    case .uncertain:
      message = String(
        localized: "Saving could not be confirmed. Check Raiun before sharing again.")
    }
    report(message)
  }

  private func report(_ message: String) {
    statusLabel.text = message
    UIAccessibility.post(notification: .announcement, argument: message)
  }
}
