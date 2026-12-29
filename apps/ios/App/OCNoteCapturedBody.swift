import Foundation

struct OCNoteCapturedBody {
  private(set) var last: Data?
  private var needsSnapshot = false

  var current: Data? { needsSnapshot ? nil : last }

  mutating func record(_ bytes: Data) {
    last = bytes
    needsSnapshot = false
  }

  mutating func invalidate() {
    needsSnapshot = true
  }
}
