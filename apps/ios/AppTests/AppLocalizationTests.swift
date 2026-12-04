import Foundation
import XCTest

final class AppLocalizationTests: XCTestCase {
  func testAppBundleContainsNavigationAndCameraLocalizations() throws {
    XCTAssertEqual(
      Bundle.main.object(forInfoDictionaryKey: "CFBundleIdentifier") as? String,
      "app.raiun.ios")
    XCTAssertEqual(
      Bundle.main.object(forInfoDictionaryKey: "UIPrefersShowingLanguageSettings") as? Bool, true)
    let expectedFiles = [
      "de": "Dateien", "es": "Archivos", "fr": "Fichiers", "ja": "ファイル", "pt-PT": "Ficheiros",
    ]
    for (language, label) in expectedFiles {
      let url = Bundle.main.bundleURL.appendingPathComponent(language + ".lproj", isDirectory: true)
      let localized = try XCTUnwrap(Bundle(url: url), "Missing \(language) app localization")
      XCTAssertEqual(localized.localizedString(forKey: "Files", value: nil, table: nil), label)
      let cameraKey = "NSCameraUsageDescription"
      let camera = localized.localizedString(forKey: cameraKey, value: nil, table: "InfoPlist")
      XCTAssertFalse(camera.isEmpty)
      XCTAssertNotEqual(camera, cameraKey)
      XCTAssertNotEqual(camera, Bundle.main.infoDictionary?[cameraKey] as? String)
    }
  }
}
