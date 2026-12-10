#if RAIUN_BG_CONTINUED_PROCESSING_PROBE
  import BackgroundTasks
  import CryptoKit
  import Foundation
  import OSLog
  import SwiftUI
  import UIKit

  @MainActor
  final class ContinuedProcessingProbe: ObservableObject {
    enum Outcome: String, Codable {
      case registering
      case schedulerRefused
      case registrationRefused
      case unsupportedAvailability
      case accepted
      case acceptedWithoutHandler
      case unexpectedTaskType
      case expired
      case completedWithoutBackground
      case completedAfterReactivation
      case continued
    }

    enum Registration: String, Codable {
      case notAttempted
      case registered
      case refused
    }

    enum Submission: String, Codable {
      case notAttempted
      case accepted
      case refused
    }

    struct Receipt: Codable, Equatable {
      let schemaVersion: Int
      let runID: String
      var outcome: Outcome
      var registration: Registration
      var submission: Submission
      var handlerStarted: Bool
      var failureCode: String?
      var submittedAtUptimeNanoseconds: UInt64?
      var backgroundAtUptimeNanoseconds: UInt64?
      var reactivatedAtUptimeNanoseconds: UInt64?
      var finishedAtUptimeNanoseconds: UInt64?
      var pidAtSubmit: Int32?
      var pidAtHandler: Int32?
      var pidAtFinish: Int32?
      var pidAtReactivate: Int32?
      var totalUnits: Int64
      var completedUnits: Int64
      var backgroundUnits: Int64
      var measuredBytes: Int64

      var finishPrecededReactivation: Bool {
        guard let finishedAtUptimeNanoseconds, let reactivatedAtUptimeNanoseconds else {
          return false
        }
        return finishedAtUptimeNanoseconds < reactivatedAtUptimeNanoseconds
      }

      var runtimePIDUnchanged: Bool {
        guard let pidAtSubmit, let pidAtHandler, let pidAtFinish, let pidAtReactivate else {
          return false
        }
        return pidAtSubmit == pidAtHandler && pidAtHandler == pidAtFinish
          && pidAtFinish == pidAtReactivate
      }

      var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), let string = String(data: data, encoding: .utf8)
        else { return "{\"encoding\":\"failed\"}" }
        return string
      }
    }

    static let totalUnits: Int64 = 80
    static let bytesPerUnit = 1_048_576
    private static let taskIdentifierPrefix =
      "app.raiun.scratch.background-download-probe.continued"

    @Published private(set) var receipt: Receipt?

    private let logger = Logger(
      subsystem: "app.raiun.background-download-probe.v1", category: "continued-processing")
    private var activeRunID: String?
    private var worker: Task<Void, Never>?

    func startFromTap() {
      guard UIApplication.shared.applicationState == .active, activeRunID == nil else { return }
      let runID = UUID().uuidString.lowercased()
      activeRunID = runID
      receipt = Receipt(
        schemaVersion: 1, runID: runID, outcome: .registering,
        registration: .notAttempted, submission: .notAttempted, handlerStarted: false,
        failureCode: nil, submittedAtUptimeNanoseconds: nil,
        backgroundAtUptimeNanoseconds: nil, reactivatedAtUptimeNanoseconds: nil,
        finishedAtUptimeNanoseconds: nil, pidAtSubmit: nil, pidAtHandler: nil,
        pidAtFinish: nil, pidAtReactivate: nil, totalUnits: Self.totalUnits,
        completedUnits: 0, backgroundUnits: 0, measuredBytes: 0)
      log("tap", runID: runID)
      guard #available(iOS 26.0, *) else {
        update(runID) {
          $0.outcome = .unsupportedAvailability
          $0.failureCode = "requires-iOS-26"
        }
        log("unsupported", runID: runID, detail: "requires-iOS-26")
        return
      }
      submit(runID: runID)
    }

    func observeScene(_ phase: ScenePhase) {
      guard let runID = activeRunID else { return }
      switch phase {
      case .background:
        guard receipt?.backgroundAtUptimeNanoseconds == nil else { return }
        update(runID) { $0.backgroundAtUptimeNanoseconds = Self.uptimeNanoseconds }
        log("scene-background", runID: runID)
      case .active:
        guard let current = receipt, current.backgroundAtUptimeNanoseconds != nil,
          current.reactivatedAtUptimeNanoseconds == nil
        else { return }
        update(runID) {
          $0.reactivatedAtUptimeNanoseconds = Self.uptimeNanoseconds
          $0.pidAtReactivate = ProcessInfo.processInfo.processIdentifier
          Self.finalizeOutcome(&$0)
        }
        log("scene-reactivated", runID: runID)
        if receipt?.handlerStarted == false, receipt?.submission == .accepted {
          update(runID) { $0.outcome = .acceptedWithoutHandler }
        }
      case .inactive:
        break
      @unknown default:
        break
      }
    }

    private func submit(runID: String) {
      guard #available(iOS 26.0, *) else { return }
      let identifier = "\(Self.taskIdentifierPrefix).\(runID)"
      let registered = BGTaskScheduler.shared.register(
        forTaskWithIdentifier: identifier, using: .main
      ) { [weak self] task in
        // Registration delivers on the main queue. Keep the scheduler object
        // on that actor and send only immutable input bytes to the hash worker.
        MainActor.assumeIsolated {
          guard let self, let continuedTask = task as? BGContinuedProcessingTask else {
            task.setTaskCompleted(success: false)
            self?.unexpectedTaskType(runID: runID)
            return
          }
          self.worker = Task { @MainActor [weak self] in
            await self?.run(continuedTask, runID: runID)
          }
        }
      }
      guard registered else {
        update(runID) {
          $0.registration = .refused
          $0.outcome = .registrationRefused
          $0.failureCode = "task-identifier-not-permitted"
        }
        log("registration-refused", runID: runID, detail: "task-identifier-not-permitted")
        return
      }
      update(runID) { $0.registration = .registered }

      let request = BGContinuedProcessingTaskRequest(
        identifier: identifier, title: "Synthetic continuation probe",
        subtitle: "Processing bounded in-memory test work")
      request.strategy = .fail
      do {
        try BGTaskScheduler.shared.submit(request)
        update(runID) {
          $0.submission = .accepted
          $0.outcome = .accepted
          $0.submittedAtUptimeNanoseconds = Self.uptimeNanoseconds
          $0.pidAtSubmit = ProcessInfo.processInfo.processIdentifier
        }
        log("scheduler-accepted", runID: runID)
      } catch {
        let code = Self.schedulerFailureCode(error)
        update(runID) {
          $0.submission = .refused
          $0.outcome = .schedulerRefused
          $0.failureCode = code
        }
        log("scheduler-refused", runID: runID, detail: code)
      }
    }

    @available(iOS 26.0, *)
    private func run(_ task: BGContinuedProcessingTask, runID: String) async {
      guard activeRunID == runID, var current = receipt, current.submission == .accepted else {
        task.setTaskCompleted(success: false)
        return
      }
      current.handlerStarted = true
      current.outcome = .accepted
      current.pidAtHandler = ProcessInfo.processInfo.processIdentifier
      receipt = current
      task.progress.totalUnitCount = Self.totalUnits
      task.progress.completedUnitCount = 0
      task.expirationHandler = { [weak self] in
        Task { @MainActor [weak self] in self?.expire(runID: runID) }
      }
      log("handler-started", runID: runID)

      let payload = Data(repeating: 0xA5, count: Self.bytesPerUnit)
      var rollingDigest = Data()
      do {
        for unit in 1...Self.totalUnits {
          try Task.checkCancellation()
          let priorDigest = rollingDigest
          rollingDigest = await Task.detached(priority: .utility) {
            var hasher = SHA256()
            hasher.update(data: payload)
            hasher.update(data: priorDigest)
            return Data(hasher.finalize())
          }.value
          try Task.checkCancellation()
          let finishedAt = Self.uptimeNanoseconds
          update(runID) {
            $0.completedUnits = unit
            $0.measuredBytes += Int64(payload.count + priorDigest.count)
            if let backgroundAt = $0.backgroundAtUptimeNanoseconds,
              finishedAt > backgroundAt, $0.reactivatedAtUptimeNanoseconds == nil
            {
              $0.backgroundUnits += 1
            }
          }
          task.progress.completedUnitCount = unit
          task.updateTitle(
            "Synthetic continuation probe",
            subtitle: "Completed \(unit) of \(Self.totalUnits) work units")
          log("work-unit", runID: runID, detail: "\(unit)")
          try await Task.sleep(for: .milliseconds(250))
        }
        update(runID) {
          $0.finishedAtUptimeNanoseconds = Self.uptimeNanoseconds
          $0.pidAtFinish = ProcessInfo.processInfo.processIdentifier
          if $0.backgroundAtUptimeNanoseconds == nil {
            $0.outcome = .completedWithoutBackground
            $0.failureCode = "no-post-background-work"
          } else {
            Self.finalizeOutcome(&$0)
          }
        }
        let successful = receipt?.completedUnits == Self.totalUnits
        task.setTaskCompleted(success: successful)
        log(successful ? "task-completed" : "task-incomplete", runID: runID)
      } catch is CancellationError {
        update(runID) {
          $0.outcome = .expired
          $0.failureCode = "task-expired-or-cancelled"
          $0.finishedAtUptimeNanoseconds = Self.uptimeNanoseconds
          $0.pidAtFinish = ProcessInfo.processInfo.processIdentifier
        }
        task.setTaskCompleted(success: false)
        log("task-expired", runID: runID)
      } catch {
        update(runID) {
          $0.outcome = .expired
          $0.failureCode = "work-failed"
          $0.finishedAtUptimeNanoseconds = Self.uptimeNanoseconds
          $0.pidAtFinish = ProcessInfo.processInfo.processIdentifier
        }
        task.setTaskCompleted(success: false)
        log("work-failed", runID: runID, detail: "unexpected-error")
      }
      task.expirationHandler = nil
      worker = nil
    }

    private func expire(runID: String) {
      guard activeRunID == runID else { return }
      worker?.cancel()
      log("expiration-requested", runID: runID)
    }

    private func unexpectedTaskType(runID: String) {
      update(runID) {
        $0.outcome = .unexpectedTaskType
        $0.failureCode = "unexpected-background-task-type"
      }
      log("unexpected-task-type", runID: runID)
    }

    private func update(_ runID: String, _ change: (inout Receipt) -> Void) {
      guard var current = receipt, current.runID == runID else { return }
      change(&current)
      receipt = current
    }

    private func log(_ event: String, runID: String, detail: String? = nil) {
      let pid = ProcessInfo.processInfo.processIdentifier
      let uptime = Self.uptimeNanoseconds
      logger.info(
        "continued-probe event=\(event, privacy: .public) run=\(runID, privacy: .public) pid=\(pid, privacy: .public) uptime-ns=\(uptime, privacy: .public) detail=\(detail ?? "none", privacy: .public)"
      )
    }

    private static var uptimeNanoseconds: UInt64 {
      DispatchTime.now().uptimeNanoseconds
    }

    private static func finalizeOutcome(_ receipt: inout Receipt) {
      guard receipt.finishedAtUptimeNanoseconds != nil,
        receipt.reactivatedAtUptimeNanoseconds != nil,
        receipt.completedUnits == totalUnits,
        receipt.outcome != .expired
      else { return }
      if receipt.runtimePIDUnchanged, receipt.backgroundUnits > 0,
        receipt.finishPrecededReactivation
      {
        receipt.outcome = .continued
        receipt.failureCode = nil
      } else if receipt.backgroundAtUptimeNanoseconds == nil || receipt.backgroundUnits == 0 {
        receipt.outcome = .completedWithoutBackground
        receipt.failureCode = "no-post-background-work"
      } else {
        receipt.outcome = .completedAfterReactivation
        receipt.failureCode = "finish-did-not-precede-reactivation-or-pid-changed"
      }
    }

    private static func schedulerFailureCode(_ error: Error) -> String {
      guard let schedulerError = error as? BGTaskScheduler.Error else {
        return "unclassified-scheduler-error"
      }
      return switch schedulerError.code {
      case .immediateRunIneligible: "immediate-run-ineligible"
      case .notPermitted: "not-permitted"
      case .unavailable: "unavailable"
      case .tooManyPendingTaskRequests: "too-many-pending-requests"
      @unknown default: "unclassified-scheduler-error"
      }
    }
  }
#endif
