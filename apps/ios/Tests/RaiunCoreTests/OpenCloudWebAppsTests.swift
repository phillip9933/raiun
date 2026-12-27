import Foundation
import XCTest

@testable import RaiunCore

final class OpenCloudWebAppsTests: XCTestCase {
  func testBrowserRoutesAreFixedAndRetainTheSelectedInstallation() throws {
    let input = """
      {"external_apps":[
        {"id":"oc-duplicates","path":"app.js"},
        {"id":"document-workflow","path":"https://untrusted.example/entry.js","config":{"url":"//example.org"}},
        {"id":"notes/dist","path":"app.mjs"},
        {"id":"web-app-notes","path":"other.mjs"},
        {"id":"forms","path":"app.js","disabled":true},
        {"id":"excalidraw","path":" "},
        {"id":"notes/subpath","path":"/archive"}
      ]}
      """
    let catalog = try OpenCloudWebApps(configuration: Data(input.utf8))
    XCTAssertEqual(catalog.apps, [.workflow, .notes, .duplicates])
    let base = "https://files.example:8443/cloud"
    for suffix in ["", "/"] {
      let server = try XCTUnwrap(URL(string: base + suffix))
      for target: WebAppDestination in [.inbox, .documents, .activity, .notes, .duplicates] {
        let url = try catalog.destination(target, on: server)
        XCTAssertEqual(url.absoluteString, base + "/" + target.rawValue)
      }
    }
    for invalid in [
      "http://files.example", "https://user@files.example", "https://files.example/?q=a",
    ] {
      let url = try XCTUnwrap(URL(string: invalid))
      XCTAssertThrowsError(try catalog.destination(.inbox, on: url))
    }
  }

  func testEmptyListAndInvalidMetadataAreDifferent() throws {
    let none = try OpenCloudWebApps(configuration: Data(#"{"apps":["files"]}"#.utf8))
    XCTAssertEqual(none.apps, [])
    let server = try XCTUnwrap(URL(string: "https://files.example"))
    XCTAssertThrowsError(try none.destination(.notes, on: server))
    for invalid in ["<html>", #"{"external_apps":{}}"#, #"{"external_apps":[{"id":"forms"}]}"#] {
      XCTAssertThrowsError(try OpenCloudWebApps(configuration: Data(invalid.utf8)))
    }
  }

  func testFileActionsRequireTheExactFinalExtension() {
    for app in OpenCloudWebApp.allCases {
      for suffix in app.extensions {
        XCTAssertEqual(OpenCloudWebApp.forFile("my.folder." + suffix.uppercased()), app)
      }
    }
    for name in [
      "zip", "photo.zip.exe", "vault.drawio.vault", "private.ocnote", "docs.7z", "test.ocform ",
    ] {
      XCTAssertNil(OpenCloudWebApp.forFile(name))
    }
  }
}
