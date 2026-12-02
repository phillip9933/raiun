#if DEBUG
  import Foundation
  import LocalAuthentication
  import XCTest

  @testable import Raiun

  @MainActor
  private final class AuthenticationContextFixture {
    var preflightFailure: DeviceAuthenticationError?
    var policies: [LAPolicy] = []
    var reasons: [String] = []
    var invalidations = 0
    var reply: DeviceAuthenticationCompletion?

    func driver() -> DeviceAuthenticationTestDriver {
      DeviceAuthenticationTestDriver(
        canEvaluate: { policy in
          self.policies.append(policy)
          return self.preflightFailure
        },
        evaluate: { policy, reason, reply in
          self.policies.append(policy)
          self.reasons.append(reason)
          self.reply = reply
        }, invalidate: { self.invalidations += 1 })
    }
  }

  @MainActor
  final class DeviceAuthenticationTests: XCTestCase {
    func testFreshContextsCheckDeviceOwnerPolicyBeforeEachEvaluationWithFixedReason() throws {
      var contexts: [AuthenticationContextFixture] = []
      let adapter = DeviceAuthentication(testDriver: {
        let context = AuthenticationContextFixture()
        contexts.append(context)
        return context.driver()
      })
      XCTAssertEqual(
        DeviceAuthenticationTestDriver.marker, "RaiunAppLockAuthenticationTestDriver-v1")
      var results: [DeviceAuthenticationError?] = []
      for _ in 0..<2 {
        adapter.authenticate { results.append(Self.failure($0)) }
        let context = try XCTUnwrap(contexts.last)
        XCTAssertEqual(context.policies, [.deviceOwnerAuthentication, .deviceOwnerAuthentication])
        XCTAssertEqual(context.reasons, ["Unlock protected app data."])
        XCTAssertEqual(context.invalidations, 0)
        try XCTUnwrap(context.reply)(.success(()))
        XCTAssertEqual(context.invalidations, 1)
      }
      XCTAssertEqual(contexts.count, 2)
      XCTAssertFalse(contexts[0] === contexts[1])
      XCTAssertEqual(results.count, 2)
      XCTAssertTrue(results.allSatisfy { $0 == nil })
    }

    func testUnavailablePreflightNeverEvaluatesOrReturnsSuccess() {
      for failure in [DeviceAuthenticationError.unavailable, .setupRequired, .failed] {
        let context = AuthenticationContextFixture()
        context.preflightFailure = failure
        let adapter = DeviceAuthentication(testDriver: { context.driver() })
        var results: [DeviceAuthenticationError?] = []
        adapter.authenticate { results.append(Self.failure($0)) }
        XCTAssertEqual(results, [failure])
        XCTAssertEqual(context.policies, [.deviceOwnerAuthentication])
        XCTAssertTrue(context.reasons.isEmpty)
        XCTAssertNil(context.reply)
        XCTAssertEqual(context.invalidations, 1)
        adapter.cancel()
        XCTAssertEqual(results, [failure])
      }
    }

    func testConcurrentRequestCannotConsumeOrCancelThePendingRequest() throws {
      let context = AuthenticationContextFixture()
      var creations = 0
      let adapter = DeviceAuthentication(testDriver: {
        creations += 1
        return context.driver()
      })
      var first: [DeviceAuthenticationError?] = []
      var second: [DeviceAuthenticationError?] = []
      adapter.authenticate { first.append(Self.failure($0)) }
      adapter.authenticate { second.append(Self.failure($0)) }
      XCTAssertEqual(creations, 1)
      XCTAssertTrue(first.isEmpty)
      XCTAssertEqual(second, [.busy])
      XCTAssertEqual(context.invalidations, 0)
      try XCTUnwrap(context.reply)(.success(()))
      XCTAssertEqual(first.count, 1)
      XCTAssertNil(first[0])
      XCTAssertEqual(context.invalidations, 1)
      XCTAssertEqual(second, [.busy])
    }

    func testCancelAndLateDuplicateResultsCannotAffectReplacement() throws {
      var contexts: [AuthenticationContextFixture] = []
      var adapter: DeviceAuthentication? = DeviceAuthentication(testDriver: {
        let context = AuthenticationContextFixture()
        contexts.append(context)
        return context.driver()
      })
      let released = { [weak adapter] in adapter }
      var old: [DeviceAuthenticationError?] = []
      var current: [DeviceAuthenticationError?] = []
      adapter?.authenticate { old.append(Self.failure($0)) }
      let late = try XCTUnwrap(contexts[0].reply)
      adapter?.cancel()
      adapter?.cancel()
      XCTAssertEqual(old, [.cancelled])
      XCTAssertEqual(contexts[0].invalidations, 1)
      adapter?.authenticate { current.append(Self.failure($0)) }
      late(.success(()))
      late(.failure(.failed))
      XCTAssertTrue(current.isEmpty)
      XCTAssertEqual(contexts[1].invalidations, 0)
      let complete = try XCTUnwrap(contexts[1].reply)
      complete(.failure(.failed))
      complete(.success(()))
      XCTAssertEqual(current, [.failed])
      XCTAssertEqual(contexts[1].invalidations, 1)
      adapter?.authenticate { current.append(Self.failure($0)) }
      adapter?.cancel()
      XCTAssertEqual(current, [.failed, .cancelled])
      adapter = nil
      XCTAssertNil(released())
      try XCTUnwrap(contexts[2].reply)(.success(()))
      XCTAssertEqual(current, [.failed, .cancelled])
      XCTAssertEqual(old, [.cancelled])
    }

    func testNativeErrorsMapToFixedCategoriesWithoutRetainingErrorDetails() {
      let cases: [(LAError.Code, DeviceAuthenticationError)] = [
        (.userCancel, .cancelled), (.appCancel, .cancelled), (.systemCancel, .cancelled),
        (.passcodeNotSet, .setupRequired), (.biometryNotAvailable, .unavailable),
        (.biometryNotEnrolled, .unavailable), (.authenticationFailed, .failed),
        (.invalidContext, .failed), (.userFallback, .failed),
      ]
      for (code, expected) in cases {
        let error = NSError(
          domain: LAError.errorDomain, code: code.rawValue,
          userInfo: [NSLocalizedDescriptionKey: "untrusted diagnostic sentinel"])
        let result = DeviceAuthentication.safeError(error)
        XCTAssertEqual(result, expected)
        XCTAssertFalse(result.localizedDescription.contains("sentinel"))
      }
      XCTAssertEqual(DeviceAuthentication.safeError(nil), .failed)
      XCTAssertEqual(
        DeviceAuthentication.safeError(
          NSError(domain: LAError.errorDomain, code: Int.max)), .failed)
      XCTAssertEqual(
        DeviceAuthentication.safeError(
          NSError(domain: "foreign", code: LAError.Code.userCancel.rawValue)), .failed)
    }

    private static func failure(_ result: Result<Void, DeviceAuthenticationError>)
      -> DeviceAuthenticationError?
    {
      if case .failure(let error) = result { return error }
      return nil
    }
  }
#endif
