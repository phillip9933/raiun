# Raiun for iOS

Raiun for iOS is an independent native OpenCloud client in early development. It is not an official OpenCloud product. There is no public iOS release or TestFlight route yet.

The current source has native browser/app-password sign-in, saved accounts, Space discovery, WebDAV browsing, rename, foreground downloads, an Offline catalog with QuickLook, transfer history/cancellation and journaled account removal. Protected picker-copy uploads are connected; all ten native queue/recovery tests pass, with picker/platform acceptance gaps below. At `15684ec`, GitHub run `46201545184` compiled Debug/test Simulator and unsigned Release Simulator/device-SDK apps on all three runners. All 91 core and 40/42 hosted testcases passed per runner. The two hosted failures concern unavailable Simulator file-protection attributes; actual hardware protection remains unverified. Picker cancellation passed iOS 26.5 and failed iOS 18.5; accessibility and formatting gates also remain failed. Corrections and copy/move integration are in development. No live-server or physical-device acceptance is claimed. Background transfers, encrypted vaults, sharing, backup and Files integration remain incomplete. See [feature parity](docs/PARITY.md), [architecture](docs/architecture.md), [authentication](docs/AUTHENTICATION.md) and [design](docs/design.md) for precise status.

## Requirements

- macOS with Xcode 16.4 and iOS 18 or later for the native app.
- Swift 6.0. The package manifest targets iOS 18 and macOS 15.
- CI retains Xcode 16.4 / iOS 18.5 phone and tablet checks. It also runs a phone check with Xcode 26.6 / iOS 26.5.

These are repository configuration requirements, not evidence that the current source passed a build.

## Open and run

Open `Raiun.xcodeproj` in Xcode, select the `Raiun` scheme and an iOS 18 or later Simulator, then select **Run**. The app supports browser authorization and server username/app-password sign-in. Use a development server and synthetic data. Do not enter personal production credentials during development checks.

## Test and check

From this directory, run the Swift package tests:

```sh
swift test
```

From the repository root, the native workflow runs this command on disposable GitHub-hosted macOS runners:

```sh
python3 apps/ios/scripts/ci.py
```

The workflow first checks Swift formatting on an isolated macOS runner and exports an exact correction patch if it fails. Native jobs wait for this check, so a formatting-only failure does not spend three full Simulator builds. Skipped jobs are not test passes. The workflow then sets `IOS_CI_ARTIFACTS`, `IOS_DEVICE_FAMILY`, `IOS_SIMULATOR_RUNTIME` and `IOS_SIMULATOR_MODEL`. Each lane runs package tests, native app and UI tests, unsigned Release Simulator and device-SDK compilation, and strict Swift formatting checks. The large-text test runs separately at the system accessibility text size. No test is omitted from the complete lane.

The script resolves AppAuth 3.0.0 from the committed `Package.resolved` file. It refuses a changed lockfile or a checkout at a different revision. It inspects the compiled Debug and Release apps for the app and AppAuth privacy manifests, AppAuth license, and third-party notices. These checks do not establish App Store acceptance. Each lane exports captures, logs and metadata under a distinct Xcode/runtime/device artifact name.

The current lane uses `macos-26`, `/Applications/Xcode_26.6.app` and iOS 26.5. These versions are listed in the official [macOS 26 runner image](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md). Runner images can change; CI records the actual image and tool versions and fails if a required tool or runtime is absent. This lane has run; exact-source results are recorded in the parity document. Earlier results do not validate these changes or establish a visual review pass.

## Source map

- `App/` contains the SwiftUI app, account storage, screens and Debug UI fixtures.
- `Sources/RaiunCore/` contains platform-independent OpenCloud models, endpoint policy, transport and protocol code.
- `Tests/` contains Swift package tests. `UITests/` contains native app tests.
- `Raiun.xcodeproj/` and `Config/` contain native build settings.
- `scripts/ci.py` and `../../.github/workflows/ios.yml` define isolated macOS validation.
- `docs/` contains architecture, design, parity and development-limit records.

The app is licensed under AGPL-3.0-only. See the repository [license](../../LICENSE), [security policy](../../SECURITY.md) and [iOS privacy statement](PRIVACY.md). Android and Desktop are separate native apps with separate release and data boundaries.
