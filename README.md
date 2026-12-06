# Raiun

Independent OpenCloud apps for Android and desktop, built around the same product and design. This is not an official OpenCloud GmbH product or supported client.

<a href="https://github.com/phillip9933/raiun/releases/tag/android-v1.7.1"><img src="docs/badges/github-releases-android.svg" alt="Download Raiun Android 1.7.1 from GitHub Releases" height="40"></a>
<a href="https://github.com/phillip9933/raiun/releases/tag/desktop-v0.8.0"><img src="docs/badges/github-releases-linux.svg" alt="Download Raiun Linux 0.8.0 Beta from GitHub Releases" height="40"></a>
<a href="https://github.com/phillip9933/raiun/releases/tag/desktop-v0.7.5"><img src="docs/badges/github-releases-windows.svg" alt="Download Raiun Windows 0.7.5 Beta from GitHub Releases" height="40"></a>

**Support:** [Buy me a coffee](https://buymeacoffee.com/phillip9933) · [GitHub Sponsors](https://github.com/sponsors/phillip9933)

I build projects to solve problems I run into in my own life. I share them because I believe in open source and hope others can learn from them, adapt them or find them useful. Making them public does not mean they are suitable for every setup, and I can't promise a support schedule. Bug reports and feature requests are welcome so please open an issue to share problems, ideas or suggestions and help make these projects better.

## Apps

| Platform | Source and setup | Release status |
| --- | --- | --- |
| Android | [apps/android](apps/android/README.md) | [1.7.1](https://github.com/phillip9933/raiun/releases/tag/android-v1.7.1) |
| Linux Desktop | [apps/desktop](apps/desktop/README.md) | [0.8.0 Beta](https://github.com/phillip9933/raiun/releases/tag/desktop-v0.8.0) |
| Windows Desktop | [apps/desktop](apps/desktop/README.md) | [0.7.5 Beta](https://github.com/phillip9933/raiun/releases/tag/desktop-v0.7.5) |

Android and desktop have independent versions and release pages. Android 1.7.1 requires Android 12 or later. Use 1.6.0 on Android 8–11. Linux Desktop 0.8.0 Beta includes AppImage and headless CLI downloads for x86-64. Windows Desktop remains on 0.7.5 Beta. The older Windows beta.2 and beta.3 downloads remain withdrawn. The 0.7.4 reconnect fixes passed owner-reported checks with both the Default and a newly added Windows account. macOS is not released.

## Join the Android beta on Google Play

The beta is available through a closed test that anyone can join through the tester group. It requires Android 12 or newer.

1. Join the [Rogers Works App Testing Google Group](https://groups.google.com/g/kura-best-testers).
2. Open the [Raiun Google Play test page](https://play.google.com/apps/testing/app.raiun.cloud) with the same Google account and select **Become a tester**.
3. Follow the link to Google Play and install Raiun using that account.

If you installed Raiun from GitHub, switching to Google Play requires a fresh install. Save any local files you need before uninstalling. Uninstalling removes Raiun’s saved accounts, settings and offline copies from that device.

## Features

Android includes Personal files and Spaces, encrypted folders and Spaces, offline access, transfers, folder/camera backup and document scanning. See its [features and limitations](apps/android/README.md), [privacy notice](apps/android/PRIVACY.md) and [changelog](apps/android/CHANGELOG.md).

## Screenshots

Android folder browsing in list and grid views (app renders with demo files):

| List view | Grid view |
| --- | --- |
| <img src="docs/screenshots/android-files-list.png" alt="Android folder list view" width="260"> | <img src="docs/screenshots/android-files-grid.png" alt="Android folder grid view" width="260"> |

Android settings, rendered from the app with test data:

| Light | Dark |
| --- | --- |
| <img src="docs/screenshots/android-light.png" alt="Android light interface" width="260"> | <img src="docs/screenshots/android-dark.png" alt="Android dark interface" width="260"> |

Desktop light and dark interfaces (browser layout previews; no account connected):

| Light | Dark |
| --- | --- |
| ![Desktop light interface](docs/screenshots/desktop-light.png) | ![Desktop dark interface](docs/screenshots/desktop-dark.png) |

## Roadmap and work

Follow the public [Roadmap and work board](https://github.com/users/phillip9933/projects/3) for Android and Desktop release planning and implementation status. [Issues](https://github.com/phillip9933/raiun/issues) contain scope, acceptance criteria and verification. Release maturity and work completion are separate; see the [contribution and release policy](CONTRIBUTING.md#issues-work-board-and-release-roadmap).

## Develop

Each app owns its toolchain, dependency locks, tests and build outputs. To build Android:

```sh
cd apps/android
python3 scripts/install_offline_scanner_sdk.py
./gradlew :app:assembleDebug
```

Use JDK 21 and Android SDK 36. Open `apps/android` in Android Studio. GitHub Actions remain in the repository's `.github/workflows` directory and run Android from that same project directory. See [Contributing](CONTRIBUTING.md) and the [monorepo guide](docs/MONOREPO.md).

For Linux desktop, use Rust, Node.js/npm and the native dependencies listed in
[its setup guide](apps/desktop/README.md), then run:

```sh
cd apps/desktop
scripts/build-linux.sh
```

Desktop CI is independent of the Android SDK. Shared [branding and design
references](design/) stay at the repository root. Each app owns its native
resources and packaging.

## Releases and security

Download Android APKs and Linux/Windows desktop packages from [GitHub Releases](https://github.com/phillip9933/raiun/releases). Install a release signed with the original identity over an existing Raiun installation to preserve app data. Read the app's limitations and keep independent backups.

New releases will use platform-specific tags and assets so Android and desktop can version independently. Existing tags remain unchanged. See [Releasing](docs/RELEASING.md), [version history](CHANGELOG.md), [security reporting](SECURITY.md), [privacy](PRIVACY.md) and [third-party notices](THIRD-PARTY-NOTICES.md).

## License

Licensed under [AGPL-3.0-only](LICENSE). See [NOTICE](NOTICE); third-party components retain their own licenses and notices. The license does not grant rights to third-party trademarks.

## AI usage

I use AI tools for analysis, implementation, tests, and documentation. I decide what ships and take responsibility for maintaining it. Project-specific testing and known limitations are documented separately.
