#if DEBUG
  import Foundation
  import SwiftUI
  import XCTest

  @testable import Raiun

  @MainActor
  final class SettingsProbeGeometryTests: XCTestCase {
    func testMetricChangesRecordWithoutFrameChangesAndEmptyMetricsRemainAbsent() throws {
      let mode = "synthetic-geometry-metrics-\(UUID().uuidString)"
      let caches = try XCTUnwrap(
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
      let file = caches.appendingPathComponent("SettingsSectionGeometry", isDirectory: true)
        .appendingPathComponent(mode + ".json")
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
      addTeardownBlock { try FileManager.default.removeItem(at: file) }
      let trace = SettingsProbeGeometryTrace(mode: mode)
      let frames = ["Synthetic query": CGRect(x: 0, y: 0, width: 100, height: 48)]
      trace.update(frames, dynamicTypeSize: .large)
      trace.update(frames, dynamicTypeSize: .large, metrics: ["queryLineMinimum": 24])
      trace.update(frames, dynamicTypeSize: .large, metrics: ["queryLineMinimum": 24])
      trace.update(frames, dynamicTypeSize: .accessibility5, metrics: ["queryLineMinimum": 72])
      let payload = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
      let events = try XCTUnwrap(payload["events"] as? [[String: Any]])
      XCTAssertEqual(events.count, 3)
      XCTAssertNil(events[0]["metrics"])
      XCTAssertEqual(events[1]["metrics"] as? [String: Double], ["queryLineMinimum": 24])
      XCTAssertEqual(events[2]["metrics"] as? [String: Double], ["queryLineMinimum": 72])
      XCTAssertEqual(events[2]["swiftUIDynamicType"] as? String, "accessibility5")
      XCTAssertEqual(events.compactMap { $0["sequence"] as? Int }, Array(events.indices))
    }

    func testByteLimitReportsAnIncompleteTraceAndPreservesAcceptedEvents() throws {
      let mode = "synthetic-geometry-limit-\(UUID().uuidString)"
      let caches = try XCTUnwrap(
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
      let file = caches.appendingPathComponent("SettingsSectionGeometry", isDirectory: true)
        .appendingPathComponent(mode + ".json")
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
      addTeardownBlock { try FileManager.default.removeItem(at: file) }
      let trace = SettingsProbeGeometryTrace(mode: mode)
      let frames = Dictionary(
        uniqueKeysWithValues: (0..<1_024).map {
          ("synthetic.field.\($0)", CGRect(x: CGFloat($0), y: 0, width: 100, height: 20))
        })
      for offset in 0..<8 {
        trace.update(
          frames.mapValues { $0.offsetBy(dx: CGFloat(offset), dy: 0) }, dynamicTypeSize: .large)
      }
      let data = try Data(contentsOf: file)
      let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let events = try XCTUnwrap(payload["events"] as? [[String: Any]])
      XCTAssertLessThanOrEqual(data.count, 256 * 1_024)
      XCTAssertEqual(payload["atEventLimit"] as? Bool, true)
      XCTAssertFalse(events.isEmpty)
      XCTAssertLessThan(
        events.count, 8, "The byte limit must stop collection before the event limit.")
      XCTAssertEqual(events.compactMap { $0["sequence"] as? Int }, Array(events.indices))
      trace.update(frames, dynamicTypeSize: .accessibility5)
      XCTAssertEqual(try Data(contentsOf: file), data)
    }
  }
#endif
