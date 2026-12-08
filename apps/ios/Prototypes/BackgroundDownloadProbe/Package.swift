// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "RaiunBackgroundDownloadProbe",
  targets: [
    .target(name: "ProbePolicy"),
    .testTarget(name: "ProbePolicyTests", dependencies: ["ProbePolicy"]),
  ]
)
