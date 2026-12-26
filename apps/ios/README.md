# Raiun for iOS

Raiun for iOS is an independent native OpenCloud client in early development. It is not an official OpenCloud product. An internal TestFlight build exists. There is no public iOS release yet.

The current source has native browser/app-password sign-in, saved accounts, Space discovery, WebDAV browsing, account search, Favorites, Recents, rename, copy/move, foreground uploads/downloads, an Offline catalog with QuickLook, transfer history/cancellation and journaled account removal. GitHub runs native compilation, protocol and app tests, accessibility audits, and unsigned Simulator/device bundle checks. Validation is incomplete; see [feature parity](docs/PARITY.md) for exact tested revisions and failures. No live-server or physical-device acceptance is claimed. Background transfers, encrypted vaults, sharing, backup and Files integration remain incomplete. See [architecture](docs/architecture.md), [authentication](docs/AUTHENTICATION.md) and [design](docs/design.md) for the implementation boundaries. The [phone-test checklist](docs/PHONE-TESTING.md) covers a later signed candidate.

The local 2.0 work adds selection-based file actions, reviewed version restore, bulk export to Files and encrypted folder and Space creation. You can move items to a recoverable folder inside their vault. Offline editing and larger online edits have different limits. Background sync, camera backup on vault unlock and selected Wi-Fi routing are optional. See [the current scope](docs/PARITY.md#local-mobile-20-additions) before testing. Chosen-network routing requires the Wi-Fi Information capability in the app’s signing profile.

## Requirements

- macOS with Xcode 16.4 and iOS 18 or later for the native app.
- Swift 6.0. The package manifest targets iOS 18 and macOS 15.
- CI retains Xcode 16.4 / iOS 18.5 phone and tablet checks. It also runs a phone check with Xcode 26.6 / iOS 26.5.

These are repository configuration requirements, not evidence that the current source passed a build.

## Open and run

For this Vault-linked checkout, [generate the Apple SDK and build the Simulator target](VaultBridge/README.md#build-the-linked-app-for-simulator). The launcher supports browser authorization and server username/app-password sign-in. Use a development server and synthetic data. Do not enter personal production credentials during development checks.

The [linked validation workflow](../../.github/workflows/ios-vault-combined.yml)
checks iOS 18.5, 26.5 and 27.2 with pinned Xcode versions. Hosted Keychain
tests use a temporary logical identity in the disposable Simulator Debug
app. The dedicated App Lock and Settings checks each start a new Simulator
with the same tested build. The workflow records Simulator setup failures
and continues with the remaining checks. The device Release and archive
checks use unsigned builds. The archive check verifies the app, Share
extension, VaultBridge symbols and notices.

## Test and check

From this directory, run the Swift package tests. They run without the generated Vault SDK:

```sh
swift test
```

From the repository root, the native workflow runs this command on disposable GitHub-hosted macOS runners:

```sh
python3 apps/ios/scripts/ci.py
```

The workflow first checks Swift formatting on an isolated macOS runner and exports an exact correction patch if it fails. Native jobs wait for this check, so a formatting-only failure does not spend full Simulator builds. Skipped jobs are not test passes. The workflow then sets `IOS_CI_ARTIFACTS`, `IOS_DEVICE_FAMILY`, `IOS_SIMULATOR_RUNTIME` and `IOS_SIMULATOR_MODEL`. Each lane runs package tests, native app and UI tests, unsigned Release Simulator and device-SDK compilation, and strict Swift formatting checks. The large-text tests run separately at the system accessibility text size. Files and Search also run at the observed maximum system text size. The Files case scrolls through every sample row and checks full title/caption visibility; it supplements the unchanged strict audits. No test is omitted from the complete lane.

The script resolves AppAuth 3.0.0 from the committed `Package.resolved` file. It refuses a changed lockfile or a checkout at a different revision. It inspects the compiled Debug and Release apps for the app and AppAuth privacy manifests, AppAuth license, and third-party notices. These checks do not establish App Store acceptance. Each lane exports PNG captures, attachment manifests, logs and metadata under a distinct Xcode/runtime/device artifact name. Attachments are exported after each completed native test phase, and logs are flushed as output arrives. A later timeout must not discard completed-phase evidence. A separate `raiun-ios-raw-...` artifact preserves the original `.xcresult` bundles and MP4 recordings. This separation keeps review downloads small without removing native evidence. A failed build can have no raw result bundle; review metadata still records that failure.

The Xcode 27.2 lane additionally sets `IOS_ARCHIVE_PREFLIGHT=true` and runs `scripts/archive_check.py` after device compilation. It reuses the pinned package checkout and build directory to produce an unsigned Release device archive, then checks archive identity, executable platform, privacy resources, notices and test-fixture exclusion. Source and dependency pins must remain unchanged. Archive logs and the inspection report accompany the review evidence; the original archive and result bundle are preserved in the raw artifact. The gate passed at `b53e38b` in run 46609575213. This result does not validate later source changes. It does not sign, export or upload, and its archive is not an installable phone build. TestFlight delivery still requires the authorized Apple app registration, signing and upload setup.

The iOS 26 comparison lane uses `macos-26`, `/Applications/Xcode_26.6.app` and iOS 26.5. These versions are listed in the official [macOS 26 runner image](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md). Runner images can change; CI records the actual image and tool versions and fails if a required tool or runtime is absent. This lane has run; exact-source results are recorded in the parity document. Earlier results do not validate these changes or establish a visual review pass.

## Source map

- `App/` contains the SwiftUI app, account storage, screens and Debug UI fixtures.
- `Sources/RaiunCore/` contains OpenCloud models, endpoint policy, protocol code and protected local metadata stores for the supported Apple platforms.
- `Tests/` contains Swift package tests. `UITests/` contains native app tests.
- `Raiun.xcodeproj/` and `Config/` contain native build settings.
- `scripts/ci.py` and `../../.github/workflows/ios.yml` define isolated macOS validation.
- `docs/` contains architecture, design, parity and development-limit records.

The app is licensed under AGPL-3.0-only. See the repository [license](../../LICENSE), [security policy](../../SECURITY.md) and [iOS privacy statement](PRIVACY.md). Android and Desktop are separate native apps with separate release and data boundaries.

The matrix also targets an iPhone SE (3rd generation) on the GA `xcode-27` runner with pinned Xcode 27.2 and iOS 27.2. Runtime and device-type inventories are retained; an unavailable SE profile fails setup without substituting a larger phone. The lane compiled and ran at `b53e38b`; its UI checks failed and the job ended during maximum-text testing. This provides partial compact-screen coverage; Simulator layout coverage is not physical-device acceptance. Existing iOS 18.5 phone/tablet and iOS 26.5 phone lanes remain. The SE lane has a 90-minute outer job limit. Run 46609575213 recorded 57m25s before maximum-text completion and attachment export, then hit the former 60-minute limit. The extra time is headroom for the remaining work, not a measured performance pass. Other lanes retain 60 minutes. Individual tests remain bounded at 120 seconds; timeout failures remain visible.
