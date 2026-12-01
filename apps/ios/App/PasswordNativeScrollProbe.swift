#if DEBUG
  import SwiftUI
  import UIKit

  // DEV-LIMIT(IOS-012): Numeric observations on the gated synthetic password route.
  struct PasswordNativeScrollSample: Encodable, Equatable {
    enum Status: Int { case measured, unavailable, ambiguous, traversalLimit }
    let status: Int
    var scrollBounds: [Double]?
    var scrollWindowFrame: [Double]?
    var contentSize: [Double]?
    var contentOffset: [Double]?
    var contentInset: [Double]?
    var adjustedContentInset: [Double]?
    var fieldWindowFrame: [Double]?
    var keyboardGuideWindowFrame: [Double]?

    init(_ status: Status) { self.status = status.rawValue }
  }

  @MainActor
  protocol PasswordNativeScrollSource: AnyObject {
    func nativeScrollSample() -> PasswordNativeScrollSample
  }

  struct PasswordNativeScrollProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> PasswordNativeScrollProbeView {
      let view = PasswordNativeScrollProbeView(frame: .zero)
      view.isUserInteractionEnabled = false
      view.isAccessibilityElement = false
      return view
    }

    func updateUIView(_ uiView: PasswordNativeScrollProbeView, context: Context) {}

    static func dismantleUIView(_ uiView: PasswordNativeScrollProbeView, coordinator: ()) {
      PasswordLayoutTrace.shared.removeNativeSource(uiView)
    }
  }

  @MainActor
  final class PasswordNativeScrollProbeView: UIView, PasswordNativeScrollSource {
    private static let maximumViews = 1_024

    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window != nil {
        PasswordLayoutTrace.shared.registerNativeSource(self)
      } else {
        PasswordLayoutTrace.shared.removeNativeSource(self)
      }
    }

    func nativeScrollSample() -> PasswordNativeScrollSample {
      guard let window else { return .init(.unavailable) }
      var pending: [UIView] = [window]
      var visited = 0
      var match: UITextField?
      while let view = pending.popLast() {
        guard visited < Self.maximumViews else { return .init(.traversalLimit) }
        visited += 1
        if let field = view as? UITextField,
          field.accessibilityIdentifier == "public-link-create.password", field.isSecureTextEntry
        {
          guard match == nil else { return .init(.ambiguous) }
          match = field
        }
        let children = view.subviews
        guard children.count <= Self.maximumViews - visited - pending.count else {
          return .init(.traversalLimit)
        }
        pending.append(contentsOf: children)
      }
      guard let field = match else { return .init(.unavailable) }
      var ancestor = field.superview
      var depth = 0
      while let view = ancestor, depth < Self.maximumViews {
        if let scroll = view as? UIScrollView {
          return sample(field: field, scroll: scroll, window: window)
        }
        depth += 1
        ancestor = view.superview
      }
      return .init(ancestor == nil ? .unavailable : .traversalLimit)
    }

    private func sample(field: UITextField, scroll: UIScrollView, window: UIWindow)
      -> PasswordNativeScrollSample
    {
      guard field.window === window, scroll.window === window else { return .init(.unavailable) }
      let guide = window.keyboardLayoutGuide
      guard let owner = guide.owningView else { return .init(.unavailable) }
      guard
        let bounds = rectangle(scroll.bounds),
        let scrollFrame = rectangle(scroll.convert(scroll.bounds, to: window)),
        let fieldFrame = rectangle(field.convert(field.bounds, to: window)),
        let keyboardFrame = rectangle(owner.convert(guide.layoutFrame, to: window)),
        let size = numbers([Double(scroll.contentSize.width), Double(scroll.contentSize.height)]),
        size.allSatisfy({ $0 >= 0 }),
        let offset = numbers([Double(scroll.contentOffset.x), Double(scroll.contentOffset.y)]),
        let inset = insets(scroll.contentInset),
        let adjustedInset = insets(scroll.adjustedContentInset)
      else { return .init(.unavailable) }
      var value = PasswordNativeScrollSample(.measured)
      value.scrollBounds = bounds
      value.scrollWindowFrame = scrollFrame
      value.contentSize = size
      value.contentOffset = offset
      value.contentInset = inset
      value.adjustedContentInset = adjustedInset
      value.fieldWindowFrame = fieldFrame
      value.keyboardGuideWindowFrame = keyboardFrame
      return value
    }

    private func rectangle(_ value: CGRect) -> [Double]? {
      guard value.width >= 0, value.height >= 0 else { return nil }
      return numbers([
        Double(value.origin.x), Double(value.origin.y), Double(value.width), Double(value.height),
      ])
    }

    private func insets(_ value: UIEdgeInsets) -> [Double]? {
      numbers([Double(value.top), Double(value.left), Double(value.bottom), Double(value.right)])
    }

    private func numbers(_ values: [Double]) -> [Double]? {
      values.allSatisfy(\.isFinite) ? values : nil
    }
  }
#endif
