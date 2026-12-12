import Foundation
import RaiunCore
import UIKit
import UniformTypeIdentifiers

/// Holds an explicitly selected ordinary file copy or verified link for one UIKit activity.
@MainActor
final class FileCopyShareDataProvider {
  enum AdmissionError: Error, Equatable {
    case invalidName, tooLarge, unavailable
  }

  enum Outcome: Equatable, Sendable {
    case completed, cancelled, failed
  }

  static let maximumBytes = OrdinaryFileCopyReader.maximumBytes

  let suggestedName: String?
  let typeIdentifier: String
  private var content: Data?
  private var isCurrentOwner: (@MainActor @Sendable () -> Bool)?
  private weak var activity: UIActivityViewController?
  private var hasCreatedActivity = false
  private var dismissalRequested = false
  private var onFinish: (@MainActor @Sendable (Outcome) -> Void)?

  /// The owner check must bind the originally admitted account and window,
  /// including the caller's current lifecycle and App Lock requirements.
  init(data: Data, name: String, isCurrentOwner: @escaping @MainActor @Sendable () -> Bool) throws {
    guard data.count <= Self.maximumBytes else { throw AdmissionError.tooLarge }
    let type = try Self.contentType(for: name)
    guard isCurrentOwner() else { throw AdmissionError.unavailable }

    suggestedName = name
    typeIdentifier = type.identifier
    // Copy even Data created with externally owned, mutable backing storage.
    content = data.withUnsafeBytes { Data($0) }
    self.isCurrentOwner = isCurrentOwner
  }

  /// Share only the verified address. No filename, file bytes or rich preview.
  init(link: PermanentFileLink, isCurrentOwner: @escaping @MainActor @Sendable () -> Bool) throws {
    guard isCurrentOwner() else { throw AdmissionError.unavailable }
    suggestedName = nil
    typeIdentifier = UTType.utf8PlainText.identifier
    content = Data(link.urlForUserAction().absoluteString.utf8)
    self.isCurrentOwner = isCurrentOwner
  }

  /// The caller owns presenter/window admission and sets a popover anchor when required.
  /// It must retain this instance until UIKit completes or the owner invalidates it.
  func makeActivityViewController(
    onFinish: @escaping @MainActor @Sendable (Outcome) -> Void
  ) throws -> UIActivityViewController {
    guard !hasCreatedActivity, admittedContent() != nil else { throw AdmissionError.unavailable }
    hasCreatedActivity = true
    self.onFinish = onFinish

    let configuration = UIActivityItemsConfiguration(itemProviders: [makeItemProvider()])
    let controller = UIActivityViewController(activityItemsConfiguration: configuration)
    controller.completionWithItemsHandler = { [weak self] _, completed, _, error in
      let outcome: Outcome = error != nil ? .failed : (completed ? .completed : .cancelled)
      Task { @MainActor in self?.finish(outcome) }
    }
    activity = controller
    return controller
  }

  /// The registration itself holds no file bytes and can outlive its owner.
  func makeItemProvider() -> NSItemProvider {
    let provider = NSItemProvider()
    provider.suggestedName = suggestedName
    provider.preferredPresentationStyle = suggestedName == nil ? .inline : .attachment
    provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .all) {
      [weak self] completion in
      Task { @MainActor in
        guard let data = self?.admittedContent() else {
          completion(nil, AdmissionError.unavailable)
          return
        }
        completion(data, nil)
      }
      return nil
    }
    return provider
  }

  /// Revocation is synchronous for all future provider reads.
  /// Bytes previously delivered to UIKit cannot be recalled.
  func invalidate() {
    content = nil
    isCurrentOwner = nil
    guard !dismissalRequested, let activity, let presenter = activity.presentingViewController,
      presenter.presentedViewController === activity
    else { return }
    dismissalRequested = true
    presenter.dismiss(animated: false)
  }

  private func admittedContent() -> Data? {
    guard let isCurrentOwner else { return nil }
    guard isCurrentOwner() else {
      invalidate()
      return nil
    }
    // The owner check can synchronously invalidate this session.
    return content
  }

  private func finish(_ outcome: Outcome) {
    activity?.completionWithItemsHandler = nil
    activity = nil
    content = nil
    isCurrentOwner = nil
    let completion = onFinish
    onFinish = nil
    completion?(outcome)
  }

  private static func contentType(for name: String) throws -> UTType {
    guard (try? OrdinaryFileCopyReader.validateName(name)) != nil else {
      throw AdmissionError.invalidName
    }
    let fileExtension = (name as NSString).pathExtension
    guard !fileExtension.isEmpty, fileExtension.utf8.count <= 32,
      let type = UTType(filenameExtension: fileExtension, conformingTo: .data),
      !type.isDynamic
    else { return .data }
    return type
  }
}
