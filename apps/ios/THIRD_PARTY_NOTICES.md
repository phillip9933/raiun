# Third-party notices

## AppAuth for iOS 3.0.0

- Project: [OpenID AppAuth-iOS](https://github.com/openid/AppAuth-iOS).
- Exact source: [`a972daac82d449d58ab119e91c68153e29ddac33`](https://github.com/openid/AppAuth-iOS/tree/a972daac82d449d58ab119e91c68153e29ddac33), release tag `3.0.0`.
- License: Apache License, Version 2.0. The complete upstream license is copied without changes to [`Config/ThirdParty/AppAuth-LICENSE.txt`](Config/ThirdParty/AppAuth-LICENSE.txt) and included in the app resource bundle.
- Package copyright: Copyright 2020 The AppAuth Authors. All Rights Reserved. The upstream source files retain their original copyright and attribution notices.
- Product: `AppAuth`, linked by the native `Raiun` target. Its internal dependency is `AppAuthCore`. The upstream Swift package declares no external package dependencies. `RaiunCore` does not depend on AppAuth.
- Purpose: Use the established native OAuth/OpenID Connect client for browser authorization and PKCE.

The exact version and revision are recorded in [`Raiun.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`](Raiun.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved). Update the project requirement, lock and this notice together after reviewing a new upstream release.

The pinned package copies its upstream privacy manifests for the `AppAuth` and `AppAuthCore` targets. These manifests declare no tracking, collected-data types or required-reason API types. The app's complete privacy disclosures require separate review of its own behavior.

The [maintainer's public security-advisory page](https://github.com/openid/AppAuth-iOS/security/advisories) showed no published advisories when reviewed on 28 November 2026. This was a public advisory review, not an automated vulnerability scan. Native dependency resolution, resource inclusion and compilation must be verified by the macOS build.

## VaultBridge

The linked development app uses the codec in `apps/desktop/crates/raiun-vault`.
Its Apple SDK build uses the [locked VaultBridge dependencies](VaultBridge/Cargo.lock).
The SDK manifest records the exact crate archives, Apple slices and toolchain.
The app's `VaultBridgeNotices` directory contains the versioned dependency
licenses, Rust library notices and the EME attribution from that SDK. The linked
app preflight compares these bytes with the SDK manifest.
