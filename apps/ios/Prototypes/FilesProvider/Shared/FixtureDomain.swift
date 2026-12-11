#if !DEBUG || !targetEnvironment(simulator)
#error("The Files rehearsal only builds for a Debug iOS Simulator.")
#endif

import FileProvider
#if RAIUN_FIXTURE_GROUP_PROBE
import Foundation
#endif

enum FixtureDomain {
  static let identifier = NSFileProviderDomainIdentifier(rawValue: "raiun.synthetic.files.dec09.v1")
  static let documentIdentifier = NSFileProviderItemIdentifier("fixture-document-v1")
  static let displayName = "Raiun Files Rehearsal"

  #if RAIUN_FIXTURE_ROOT_SENTINEL
  static let rootSentinelIdentifier = NSFileProviderItemIdentifier("fixture-root-sentinel-v1")
  #endif

  #if RAIUN_FIXTURE_GROUP_PROBE
  static var documentGroupAvailability: String {
    let identifier = "group.local.raiun.rehearsal.files.dec09.documents"
    let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    return url == nil ? "unavailable" : "available"
  }
  #endif
}
