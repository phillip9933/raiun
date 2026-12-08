// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "VaultBiometricNativeCheck",
  platforms: [.macOS(.v15)],
  targets: [
    .target(name: "VaultBiometricNativeCheck"),
    .testTarget(name: "VaultBiometricNativeCheckTests", dependencies: ["VaultBiometricNativeCheck"]),
  ]
)
