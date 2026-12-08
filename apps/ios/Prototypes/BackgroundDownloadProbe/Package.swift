// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "RaiunBackgroundDownloadProbe",
  platforms: [.macOS(.v15), .iOS(.v18)],
  targets: [
    .target(name: "ProbePolicy"),
    .testTarget(name: "ProbePolicyTests", dependencies: ["ProbePolicy"]),
  ]
)
