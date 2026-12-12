import Foundation
import XCTest

final class AppLocalizationTests: XCTestCase {
  func testAppBundleContainsNavigationAndPhotoPermissionLocalizations() throws {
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
      for key in [
        "Security", "Selected account", "Date opened", "Newest first", "Oldest first",
        "Customize Home", "Reset folder view and sort", "Filter server results",
        "Send draft", "Continue a draft", "Your draft code", "Find cloud duplicates",
      ] {
        let text = localized.localizedString(forKey: key, value: nil, table: nil)
        XCTAssertFalse(text.isEmpty)
        XCTAssertNotEqual(text, key)
      }
      for key in ["NSCameraUsageDescription", "NSPhotoLibraryUsageDescription"] {
        let purpose = localized.localizedString(forKey: key, value: nil, table: "InfoPlist")
        XCTAssertFalse(purpose.isEmpty)
        XCTAssertNotEqual(purpose, key)
        XCTAssertNotEqual(purpose, Bundle.main.infoDictionary?[key] as? String)
      }
    }
  }
}
