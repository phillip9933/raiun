// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RaiunKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "RaiunCore", targets: ["RaiunCore"])],
    targets: [
        .target(name: "RaiunCore"),
        .testTarget(
            name: "RaiunCoreTests", dependencies: ["RaiunCore"],
            resources: [.copy("NativeTLSFixture")]
        )
    ],
    swiftLanguageModes: [.v6]
)
