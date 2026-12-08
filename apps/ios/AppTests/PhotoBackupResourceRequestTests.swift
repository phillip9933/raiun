import Foundation
import RaiunCore
import Synchronization
import XCTest

@testable import Raiun

final class PhotoBackupResourceRequestTests: XCTestCase {
  func testOrderedSynchronousCallbacksAndLateCallbacksAreOneShot() async throws {
    let provider = FakeProvider()
    defer { provider.releaseCallbacks() }
    try await PhotoBackupResourceRequest.run(
      current: { true }, sink: provider.write,
      start: { data, done in
        let stop = provider.register(data, done)
        data(Data([1, 2]))
        data(Data([3]))
        done(true)
        return stop
      })

    provider.emit(Data([4]))
    provider.complete(false)
    XCTAssertEqual(provider.bytes, Data([1, 2, 3]))
    XCTAssertEqual(provider.stops, 0)
  }

  func testSinkFailureBeforeRequestIDReturnsCancelsOnceAndDropsLateData() async throws {
    let provider = FakeProvider()
    defer { provider.releaseCallbacks() }
    do {
      try await PhotoBackupResourceRequest.run(
        current: { true },
        sink: { _ in throw UploadStagingError.sizeLimit },
        start: { data, done in
          let stop = provider.register(data, done)
          data(Data([1]))
          return stop
        })
      XCTFail("A failed staging sink returned success")
    } catch {
      XCTAssertEqual(error as? UploadStagingError, .sizeLimit)
    }

    provider.emit(Data([2]))
    provider.complete(true)
    XCTAssertEqual(provider.stops, 1)
  }

  func testProviderFailureAfterDataNeverCompletesSuccessfully() async throws {
    let provider = FakeProvider()
    defer { provider.releaseCallbacks() }
    do {
      try await PhotoBackupResourceRequest.run(
        current: { true }, sink: provider.write,
        start: { data, done in
          let stop = provider.register(data, done)
          data(Data([1]))
          done(false)
          return stop
        })
      XCTFail("A failed PhotoKit request returned success")
    } catch {
      XCTAssertEqual(error as? PhotoBackupResourceReadError, .originalUnavailable)
    }
    XCTAssertEqual(provider.bytes, Data([1]))
    XCTAssertEqual(provider.stops, 0)
  }

  func testReentrantDataWhileSinkIsWritingFailsWithoutSecondWrite() async throws {
    let provider = FakeProvider()
    defer { provider.releaseCallbacks() }
    do {
      try await PhotoBackupResourceRequest.run(
        current: { true },
        sink: { bytes in
          provider.write(bytes)
          provider.emit(Data([2]))
        },
        start: { data, done in
          let stop = provider.register(data, done)
          data(Data([1]))
          return stop
        })
      XCTFail("Overlapping callbacks returned success")
    } catch {
      XCTAssertEqual(error as? PhotoBackupResourceReadError, .callbackOrder)
    }

    XCTAssertEqual(provider.bytes, Data([1]))
    XCTAssertEqual(provider.stops, 1)
  }

  func testScopeLossStopsSubsequentCallbacks() async throws {
    let provider = FakeProvider()
    defer { provider.releaseCallbacks() }
    do {
      try await PhotoBackupResourceRequest.run(
        current: { provider.stillCurrent }, sink: provider.write,
        start: { data, done in
          let stop = provider.register(data, done)
          data(Data([1]))
          provider.invalidate()
          data(Data([2]))
          return stop
        })
      XCTFail("Revoked preparation returned success")
    } catch {
      XCTAssertEqual(error as? PhotoBackupResourceReadError, .scopeChanged)
    }

    XCTAssertEqual(provider.bytes, Data([1]))
    XCTAssertEqual(provider.stops, 1)
  }

  func testCancellationWithoutProviderCompletionSettlesAndStopsRequest() async throws {
    let provider = FakeProvider()
    defer { provider.releaseCallbacks() }
    let (started, signal) = AsyncStream<Void>.makeStream()
    let task = Task {
      try await PhotoBackupResourceRequest.run(
        current: { true }, sink: provider.write,
        start: { data, done in
          let stop = provider.register(data, done)
          signal.yield(())
          signal.finish()
          return stop
        })
    }
    for await _ in started { task.cancel() }
    do {
      try await task.value
      XCTFail("Cancelled request returned success")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }

    provider.emit(Data([1]))
    provider.complete(true)
    XCTAssertTrue(provider.bytes.isEmpty)
    XCTAssertEqual(provider.stops, 1)
  }

  private final class FakeProvider: Sendable {
    private struct State {
      var data: PhotoBackupResourceRequest.DataCallback?
      var completion: PhotoBackupResourceRequest.CompletionCallback?
      var bytes = Data()
      var stops = 0
      var current = true
    }

    private let state = Mutex(State())
    var bytes: Data { state.withLock { $0.bytes } }
    var stops: Int { state.withLock { $0.stops } }
    var stillCurrent: Bool { state.withLock { $0.current } }

    func register(
      _ data: @escaping PhotoBackupResourceRequest.DataCallback,
      _ completion: @escaping PhotoBackupResourceRequest.CompletionCallback
    ) -> PhotoBackupResourceRequest.Stop {
      state.withLock {
        $0.data = data
        $0.completion = completion
      }
      return { self.state.withLock { $0.stops += 1 } }
    }

    func emit(_ bytes: Data) {
      let callback = state.withLock { $0.data }
      callback?(bytes)
    }

    func complete(_ success: Bool) {
      let callback = state.withLock { $0.completion }
      callback?(success)
    }

    func releaseCallbacks() {
      state.withLock {
        $0.data = nil
        $0.completion = nil
      }
    }

    func write(_ data: Data) { state.withLock { $0.bytes.append(data) } }
    func invalidate() { state.withLock { $0.current = false } }
  }
}
