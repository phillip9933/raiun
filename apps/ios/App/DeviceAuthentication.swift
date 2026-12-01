import Foundation
import LocalAuthentication

enum DeviceAuthenticationError: Error, Equatable, Sendable, LocalizedError {
  case busy
  case cancelled
  case setupRequired
  case unavailable
  case failed

  var errorDescription: String? {
    switch self {
    case .busy: "A device authentication request is already in progress."
    case .cancelled: "Device authentication was cancelled."
    case .setupRequired: "Set a device passcode before using app lock."
    case .unavailable: "Device authentication is unavailable."
    case .failed: "Device authentication did not complete."
    }
  }
}

typealias DeviceAuthenticationCompletion =
  @MainActor @Sendable (Result<Void, DeviceAuthenticationError>) -> Void

#if DEBUG
  // DEV-LIMIT(IOS-014): Controlled contexts exist only in Debug hosted tests.
  @MainActor
  struct DeviceAuthenticationTestDriver {
    static let marker = "RaiunAppLockAuthenticationTestDriver-v1"
    let canEvaluate: @MainActor (LAPolicy) -> DeviceAuthenticationError?
    let evaluate: @MainActor (LAPolicy, String, @escaping DeviceAuthenticationCompletion) -> Void
    let invalidate: @MainActor () -> Void
  }
#endif

/// An authentication result is not a policy grant or permission to read app data.
/// The owner must cancel an in-flight request before releasing this adapter.
@MainActor
final class DeviceAuthentication {
  private struct Context {
    let canEvaluate: @MainActor (LAPolicy) -> DeviceAuthenticationError?
    let evaluate: @MainActor (LAPolicy, String, @escaping DeviceAuthenticationCompletion) -> Void
    let invalidate: @MainActor () -> Void
  }

  private struct Request {
    let id: UUID
    let context: Context
    let completion: DeviceAuthenticationCompletion
  }

  private var current: Request?
  #if DEBUG
    private let testDriver: (@MainActor () -> DeviceAuthenticationTestDriver)?

    init(testDriver: @escaping @MainActor () -> DeviceAuthenticationTestDriver) {
      self.testDriver = testDriver
    }
  #endif

  init() {
    #if DEBUG
      testDriver = nil
    #endif
  }

  func authenticate(completion: @escaping DeviceAuthenticationCompletion) {
    guard current == nil else {
      completion(.failure(.busy))
      return
    }
    let request = Request(id: UUID(), context: makeContext(), completion: completion)
    current = request
    if let error = request.context.canEvaluate(.deviceOwnerAuthentication) {
      finish(request.id, result: .failure(error))
      return
    }
    guard current?.id == request.id else { return }
    let id = request.id
    request.context.evaluate(
      .deviceOwnerAuthentication,
      NSLocalizedString("Unlock protected app data.", comment: "Device authentication reason")
    ) { [weak self] result in
      self?.finish(id, result: result)
    }
  }

  func cancel() {
    guard let request = current else { return }
    current = nil
    request.context.invalidate()
    request.completion(.failure(.cancelled))
  }

  private func finish(_ id: UUID, result: Result<Void, DeviceAuthenticationError>) {
    guard let request = current, request.id == id else { return }
    current = nil
    request.context.invalidate()
    request.completion(result)
  }

  private func makeContext() -> Context {
    #if DEBUG
      if let testDriver {
        let driver = testDriver()
        return Context(
          canEvaluate: driver.canEvaluate, evaluate: driver.evaluate, invalidate: driver.invalidate)
      }
    #endif
    let context = LAContext()
    return Context(
      canEvaluate: { policy in
        var error: NSError?
        guard context.canEvaluatePolicy(policy, error: &error) else {
          guard let error else { return .unavailable }
          return Self.safeError(error)
        }
        return nil
      },
      evaluate: { policy, reason, reply in
        context.evaluatePolicy(policy, localizedReason: reason) { succeeded, error in
          let result: Result<Void, DeviceAuthenticationError>
          if succeeded && error == nil {
            result = .success(())
          } else {
            result = .failure(Self.safeError(error))
          }
          Task { @MainActor in reply(result) }
        }
      }, invalidate: { context.invalidate() })
  }

  nonisolated static func safeError(_ error: (any Error)?) -> DeviceAuthenticationError {
    guard let error else { return .failed }
    let native = error as NSError
    guard native.domain == LAError.errorDomain,
      let code = LAError.Code(rawValue: native.code)
    else { return .failed }
    switch code {
    case .appCancel, .systemCancel, .userCancel: return .cancelled
    case .passcodeNotSet: return .setupRequired
    case .biometryNotAvailable, .biometryNotEnrolled: return .unavailable
    default: return .failed
    }
  }
}
