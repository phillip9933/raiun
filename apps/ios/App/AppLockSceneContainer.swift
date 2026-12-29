import SwiftUI
import UIKit

extension AppLockSceneHost {
  final class Container: UIViewController {
    let store: AppStore
    var incomingNote = IncomingNote()
    weak var coordinator: Coordinator?
    private weak var owner: Owner?
    var preferredScheme: ColorScheme?
    private(set) var appeared = false
    private(set) var rejectedAttachment = false

    init(store: AppStore, owner: Owner, preferredScheme: ColorScheme?) {
      self.store = store
      self.owner = owner
      self.preferredScheme = preferredScheme
      super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }

    /// Reparenting is unsupported. Latch before UIKit can synchronously reenter this host.
    func rejectAttachment(in window: UIWindow) {
      rejectedAttachment = true
      var ancestor: UIViewController? = self
      while let current = ancestor {
        if current === window.rootViewController {
          window.isUserInteractionEnabled = false
          window.accessibilityElementsHidden = true
          window.isHidden = true
          return
        }
        ancestor = current.parent
      }
      // A foreign window is not ours to hide; conceal only this owned view graph.
      viewIfLoaded?.isUserInteractionEnabled = false
      viewIfLoaded?.accessibilityElementsHidden = true
      viewIfLoaded?.isHidden = true
    }

    override func loadView() {
      let attachment = AttachmentView()
      attachment.backgroundColor = .systemBackground
      attachment.changed = { [weak self] in
        guard let self else { return }
        self.owner?.attach(self)
      }
      view = attachment
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      appeared = true
      owner?.attach(self)
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      appeared = false
      coordinator?.reconcileDisposal()
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      owner?.attach(self)
    }
  }

  private final class AttachmentView: UIView {
    var changed: (() -> Void)?
    override func didMoveToWindow() {
      super.didMoveToWindow()
      changed?()
    }
  }

  final class HostingRoot: UIHostingController<AnyView> {
    private(set) var appeared = false
    var changed: (() -> Void)?

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      appeared = true
      changed?()
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      appeared = false
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      if appeared { changed?() }
    }
  }

  final class PrivacyWindow: UIWindow {
    override var canBecomeKey: Bool { false }
  }

}
