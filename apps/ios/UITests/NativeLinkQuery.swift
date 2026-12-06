import XCTest

@MainActor
func nativeLink(_ label: String, in app: XCUIApplication) -> XCUIElement {
  // Captured SwiftUI Links use Link on iOS 27 and Button on earlier runtimes.
  // Keep the label and semantic role checks; a static-text match is insufficient.
  app.descendants(matching: .any).matching(
    NSPredicate(
      format: "label == %@ AND (elementType == %d OR elementType == %d)",
      label, XCUIElement.ElementType.link.rawValue, XCUIElement.ElementType.button.rawValue)
  ).firstMatch
}
