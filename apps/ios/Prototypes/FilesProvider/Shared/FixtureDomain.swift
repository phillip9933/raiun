#if !DEBUG || !targetEnvironment(simulator)
#error("The Files rehearsal only builds for a Debug iOS Simulator.")
#endif

import FileProvider

enum FixtureDomain {
  static let identifier = NSFileProviderDomainIdentifier(rawValue: "raiun.synthetic.files.dec09.v1")
  static let documentIdentifier = NSFileProviderItemIdentifier("fixture-document-v1")
  static let displayName = "Raiun Files Rehearsal"
}
