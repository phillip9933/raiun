# Raiun iOS privacy

This describes the iOS candidate source. The app is in development. Its distribution disclosures and signed archive have not been validated.

Raiun connects to the OpenCloud server you select. That server receives sign-in requests, file requests and the changes you make. Its administrator and identity provider control their own data practices. Raiun has no developer-operated file service, advertising, analytics or telemetry endpoint.

Account names and server addresses stay in the app's protected local storage. App passwords and bound browser authorization sessions stay in separate services in this device's Keychain, accessible only while unlocked and not synchronized to other devices. Browser sign-in uses the system browser authentication session; the selected server and identity provider receive its requests. Ordinary files you save offline stay in the app's protected storage and are excluded from device backup. These are ordinary file copies, not encrypted vault files. Removing an offline copy does not delete the server file.

Favorites keeps a protected, backup-excluded local copy of resource locations for the selected account. Recents keeps up to 100 local preview-presentation entries per account, including file names, remote locations and opening times. These records contain no credentials or local file paths. Removing an entry from Recents does not remove the file.

Removing an account cancels and awaits its pending work, then removes its credentials, offline files, staged uploads, recorded picker copies, Favorites cache, Recents and local transfer history. Interrupted removal is completed through a recovery journal. A server operation already accepted by the server cannot be undone by removing the local account. The current app does not delete your server account.

QuickLook previews saved files on the device. If you choose a system sharing or file-opening action, the selected destination can receive a copy. The app cannot recall copies exported to another app or service.

The appearance preference uses this app's UserDefaults. The privacy manifest declares reason `CA92.1` for that use. No tracking is performed. Private local-file validation inspects metadata including type, size, link count and modification/change timestamps to detect a changed source. The manifest declares `C617.1` for metadata access within the app container. This follows [Apple’s required-reason API definitions](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype). Metadata is not used for tracking. Check the complete archive's required-reason API report before distribution, including dependencies and any later features.

Browser authorization and token persistence are connected in source and synthetic native session tests pass; live server/device acceptance is pending. The upload transport operates on caller-owned private immutable staging and does not delete the source or automatically retry. The native picker requests a copy. Raiun accepts private temporary or Inbox copies, records their identity for cleanup, and prepares an opaque account-scoped protected staging file. It removes these owned temporary copies after use or cancellation, leaving the provider original intact. Failed local cleanup remains retryable; interrupted transfers do not automatically resume. This integration awaits native and physical provider acceptance. Update these disclosures as background transfers, photo backup, scanning or Files integration are implemented.

Report a security problem through the repository's [security policy](../../SECURITY.md). Review the [platform and distribution gates](docs/PLATFORM-SUPPORT.md) before preparing a release.

Public-link drafts keep the password in memory for the confirmed operation and discard form input on close. The sharing list does not retain public URLs. Copy link retrieves and checks a fresh URL, then writes it only after the explicit action. The clipboard item is local to this device and expires after five minutes. The app does not open or fetch a public URL with account credentials.
