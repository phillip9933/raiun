# Raiun iOS privacy

This describes the iOS candidate source. The app is in development. Its distribution disclosures and signed archive have not been validated.

Raiun connects to the OpenCloud server you select. That server receives sign-in requests, file requests and the changes you make. Its administrator and identity provider control their own data practices. Raiun has no developer-operated file service, advertising, analytics or telemetry endpoint.

Account names and server addresses stay in the app's protected local storage. App passwords stay in this device's Keychain. Ordinary files you save offline stay in the app's protected storage and are excluded from device backup. These are ordinary file copies, not encrypted vault files. Removing an offline copy does not delete the server file.

Removing an account stops its downloads and removes its credentials, offline files and local transfer history. Interrupted removal is completed through a recovery journal. A server operation already accepted by the server cannot be undone by removing the local account. The current app does not delete your server account.

QuickLook previews saved files on the device. If you choose a system sharing or file-opening action, the selected destination can receive a copy. The app cannot recall copies exported to another app or service.

The appearance preference uses this app's UserDefaults. The privacy manifest declares reason `CA92.1` for that use. No tracking is performed. The source does not read file creation or modification timestamps through required-reason APIs; it inspects private file type, size and link count to validate local storage. Check the complete archive's required-reason API report before distribution, including dependencies and any later features.

Browser authorization and token persistence are being implemented separately from the current app-password flow. Update this document when those paths, uploads, background transfers, photo backup, scanning or Files integration become supported.

Report a security problem through the repository's [security policy](../../SECURITY.md). Review the [platform and distribution gates](docs/PLATFORM-SUPPORT.md) before preparing a release.
