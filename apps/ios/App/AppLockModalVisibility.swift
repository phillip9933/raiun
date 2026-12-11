import UIKit

/// Revalidate an already admitted graph's visible modal; never acknowledge a new content root.
@MainActor
enum AppLockModalVisibility {
  struct Completion {
    let coordinator: any UIViewControllerTransitionCoordinator
    let subjects: Set<ObjectIdentifier>
  }

  enum RejectionStage: String, CaseIterable {
    case initialContainment = "initial-containment"
    case presentationParentCycle = "presentation-parent-cycle"
    case reciprocalOwner = "reciprocal-owner"
    case presentationGraph = "presentation-graph"
    case uncoordinatedTransition = "uncoordinated-transition"
    case ambiguousTransitions = "ambiguous-transitions"
    case leafAttachment = "leaf-attachment"
    case leafGeometry = "leaf-geometry"
    case leafBounds = "leaf-bounds"
    case leafVisibility = "leaf-visibility"
  }

  enum Assessment {
    case visible, partial, noModal, retainedNavigation
    case transitioning(any UIViewControllerTransitionCoordinator, Set<ObjectIdentifier>)
    case unavailable(RejectionStage)
  }

  static func assess(
    in root: UIViewController, containing content: UIViewController, window: UIWindow,
    completed: Completion?
  ) -> Assessment {
    guard let initial = containment(root), initial.contains(where: { $0 === content }) else {
      return .unavailable(.initialContainment)
    }
    var scope = initial
    var all = initial
    var seen: Set<ObjectIdentifier> = []
    var leaf: UIViewController?
    while true {
      var candidates: [ObjectIdentifier: UIViewController] = [:]
      for node in scope {
        guard var candidate = node.presentedViewController else { continue }
        // Both presentation properties can describe an ancestor's presentation.
        var parents: Set<ObjectIdentifier> = []
        while let parent = candidate.parent {
          guard parents.insert(ObjectIdentifier(candidate)).inserted else {
            return .unavailable(.presentationParentCycle)
          }
          candidate = parent
        }
        guard let presenter = candidate.presentingViewController,
          presenter.presentedViewController === candidate,
          scope.contains(where: { $0 === presenter })
        else { return .unavailable(.reciprocalOwner) }
        candidates[ObjectIdentifier(candidate)] = candidate
      }
      if candidates.isEmpty { break }
      guard candidates.count == 1, let next = candidates.values.first,
        seen.insert(ObjectIdentifier(next)).inserted, let children = containment(next)
      else { return .unavailable(.presentationGraph) }
      leaf = next
      scope = children
      all += children
    }
    var transitions: [ObjectIdentifier: any UIViewControllerTransitionCoordinator] = [:]
    var subjects: Set<ObjectIdentifier> = []
    for node in all {
      let id = ObjectIdentifier(node)
      let current = node.transitionCoordinator
      let genuinelyCompleted =
        completed.map { receipt in
          receipt.subjects.contains(id)
            && current.map {
              ($0 as AnyObject) === (receipt.coordinator as AnyObject)
            } == true
        } == true
      if genuinelyCompleted { continue }
      if let current {
        transitions[ObjectIdentifier(current as AnyObject)] = current
        subjects.insert(id)
      } else if node.isBeingPresented || node.isBeingDismissed {
        return .unavailable(.uncoordinatedTransition)
      }
    }
    if !transitions.isEmpty {
      guard transitions.count == 1, let transition = transitions.values.first else {
        return .unavailable(.ambiguousTransitions)
      }
      if leaf == nil, all.allSatisfy({ !$0.isBeingPresented && !$0.isBeingDismissed }),
        isRetainedNavigation(transition, in: content, window: window, subjects: subjects)
      {
        return .retainedNavigation
      }
      return .transitioning(transition, subjects)
    }
    guard let leaf else { return .noModal }
    guard let view = leaf.viewIfLoaded, view.window === window, !window.bounds.isEmpty else {
      return .unavailable(.leafAttachment)
    }
    let frame = view.convert(view.bounds, to: window)
    guard [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite),
      !frame.isEmpty
    else { return .unavailable(.leafGeometry) }
    guard window.bounds.contains(frame) else { return .unavailable(.leafBounds) }
    guard hasVisibleAncestry(view, to: window) else { return .unavailable(.leafVisibility) }
    return frame == window.bounds ? .visible : .partial
  }

  private static func isRetainedNavigation(
    _ transition: any UIViewControllerTransitionCoordinator,
    in content: UIViewController, window: UIWindow, subjects: Set<ObjectIdentifier>
  ) -> Bool {
    // A push or pop can animate inside the same full-window protected host.
    // Require ownership of both endpoints and of the actual animation container.
    guard let from = transition.viewController(forKey: .from),
      let to = transition.viewController(forKey: .to), from !== to,
      let navigation = to.parent as? UINavigationController, from.parent === navigation,
      let owned = containment(content), owned.contains(where: { $0 === navigation }),
      owned.contains(where: { $0 === from }), owned.contains(where: { $0 === to }),
      subjects.isSubset(of: Set(owned.map(ObjectIdentifier.init))),
      let view = navigation.viewIfLoaded, view.window === window,
      transition.containerView.window === window,
      transition.containerView.isDescendant(of: view), hasVisibleAncestry(view, to: window)
    else { return false }
    return true
  }

  static func hasVisibleAncestry(_ view: UIView, to window: UIWindow) -> Bool {
    var ancestor: UIView? = view
    while let current = ancestor {
      guard !current.isHidden, current.alpha.isFinite, current.alpha > 0 else {
        return false
      }
      if current === window { return true }
      ancestor = current.superview
    }
    return false
  }

  private static func containment(_ root: UIViewController) -> [UIViewController]? {
    var seen: Set<ObjectIdentifier> = []
    var result: [UIViewController] = []
    func visit(_ node: UIViewController) -> Bool {
      guard seen.insert(ObjectIdentifier(node)).inserted else { return false }
      result.append(node)
      for child in node.children {
        guard child.parent === node, visit(child) else { return false }
      }
      return true
    }
    return visit(root) ? result : nil
  }
}
