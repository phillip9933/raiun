# Raiun for iOS

Raiun for iOS is an independent native OpenCloud client in early development. It is not an official OpenCloud product. There is no public iOS release or TestFlight route yet.

The current source has a SwiftUI app-password sign-in and browsing flow, Keychain-backed account credentials, OpenCloud Space discovery and WebDAV browsing. It also includes foreground file download, an account-scoped Offline catalog, QuickLook for saved files, per-account transfer history with progress and cancellation, and journaled account removal. Core, native app and UI test cases are present, but the local download, catalog and removal additions have not been compiled or tested. The earlier phone job at `c85388b` (run `46147792229`) covered the then-current baseline only: 14 core tests passed and Debug app/test plus unsigned Release Simulator builds succeeded; two of four UI tests passed, while the Dynamic Type audit failed and the large-text audit timed out. It does not validate the later local additions. OIDC, uploads, background transfers, encrypted vaults, sharing, backup and Files integration are not implemented. See [feature parity](docs/PARITY.md), [architecture](docs/architecture.md), [authentication](docs/AUTHENTICATION.md) and [design](docs/design.md).

## Requirements

- macOS with Xcode 16.4 and iOS 18 or later for the native app.
- Swift 6.0. The package manifest targets iOS 18 and macOS 15.
- The CI workflow uses an iOS 18.5 Simulator runtime on Xcode 16.4.

These are repository configuration requirements, not evidence that the current source passed a build.

## Open and run

Open `Raiun.xcodeproj` in Xcode, select the `Raiun` scheme and an iOS 18 or later Simulator, then select **Run**. The app currently uses server username and app-password sign-in. Use a development server and synthetic data. Do not enter personal production credentials during development checks.

## Test and check

From this directory, run the Swift package tests:

```sh
swift test
```

On a disposable GitHub-hosted macOS runner with Xcode 16.4, the native workflow runs:

```sh
python3 apps/ios/scripts/ci.py
```

The script requires GitHub Actions and `IOS_CI_ARTIFACTS`; the workflow sets both. It runs package tests, iPhone and iPad Simulator UI tests, an unsigned Release configuration compile, and Swift formatting checks. It exports test captures and build metadata as CI artifacts. This command is not a local check. The `c85388b` result does not include the later uncompiled local download/catalog/removal source. Captures were exported, but upload initially failed and no visual review pass is claimed.

## Source map

- `App/` contains the SwiftUI app, account storage, screens and Debug UI fixtures.
- `Sources/RaiunCore/` contains platform-independent OpenCloud models, endpoint policy, transport and protocol code.
- `Tests/` contains Swift package tests. `UITests/` contains native app tests.
- `Raiun.xcodeproj/` and `Config/` contain native build settings.
- `scripts/ci.py` and `../../.github/workflows/ios.yml` define isolated macOS validation.
- `docs/` contains architecture, design, parity and development-limit records.

The app is licensed under AGPL-3.0-only. See the repository [license](../../LICENSE), [security policy](../../SECURITY.md) and [privacy statement](../../PRIVACY.md). Android and Desktop are separate native apps with separate release and data boundaries.
