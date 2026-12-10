#if RAIUN_VAULT_LINKED
  import XCTest

  @testable import Raiun

  final class EncryptedImageZoomStateTests: XCTestCase {
    func testScaleIsClampedAndZoomingOutToFitResetsPan() {
      var state = EncryptedImageZoomState()
      let viewport = EncryptedImageZoomViewport(width: 300, height: 500)

      state.zoom(by: 100, within: viewport)
      XCTAssertEqual(state.scale, 5)
      state.setOffset(EncryptedImageZoomOffset(x: 900, y: -1_900), within: viewport)
      XCTAssertEqual(state.offset, EncryptedImageZoomOffset(x: 600, y: -1000))

      state.zoom(by: 0.01, within: viewport)
      XCTAssertEqual(state.scale, 1)
      XCTAssertEqual(state.offset, .zero)
    }

    func testPanIsContainedByCurrentZoomAndResetClearsTransform() {
      var state = EncryptedImageZoomState()
      let viewport = EncryptedImageZoomViewport(width: 320, height: 480)
      state.setScale(2, within: viewport)
      state.setOffset(EncryptedImageZoomOffset(x: 500, y: 500), within: viewport)
      XCTAssertEqual(state.offset, EncryptedImageZoomOffset(x: 160, y: 240))

      state.reset()
      XCTAssertEqual(state.scale, 1)
      XCTAssertEqual(state.offset, .zero)
    }
  }
#endif
