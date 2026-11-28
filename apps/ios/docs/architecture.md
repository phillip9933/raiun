# iOS architecture

## Status

This describes current source, not a verified build. The local download, offline catalog, transfer history and account-removal journal changes remain uncompiled and untested. At commit `c85388b`, The phone job of CI run `46147792229` passed 14 core tests, compiled the Debug app and tests, and built an unsigned Release Simulator app. Two of four UI tests passed; the normal accessibility audit reported unsupported Dynamic Type and the large-text audit timed out. Exported captures have not received visual review. That result predates the local additions.

**Documentation review gap:** These English documents have not had a complete ASD-STE100 Issue 9 terminology review.

## Components

| Component | Location | Current role |
| --- | --- | --- |
| SwiftUI host and screens | `App/` | Lifecycle, app-password sign-in, account/Space browser and four-tab shell. |
| Account state and credentials | `App/AppStore.swift`, `App/AccountStorage.swift`, `App/FileLibraryDisk.swift` | Account routing, recovery/removal journal integration, protected metadata and Keychain password access. |
| File library | `App/FileLibrary.swift`, `App/LibraryViews.swift` | Foreground downloads, per-account progress/history, offline inventory, local QuickLook and removal. |
| Shared native contracts | `Sources/RaiunCore/` | Swift OpenCloud Graph/WebDAV contracts, endpoint policy, bounded transport, download staging, catalog and removal journal. |
| Package and UI tests | `Tests/RaiunCoreTests/`, `UITests/` | Protocol, storage, download and native lifecycle cases in source; current later source is not compiled or executed. |

`RaiunCore` is the shared Swift contract for the iOS host and future Swift modules. Android remains a separate Kotlin/Compose application with its own implementation. Do not require an Android runtime refactor or shared runtime to evolve iOS.

## Account origin and storage boundaries

1. `LoginView` accepts an HTTPS server URL, username and app password. `AppStore` discovers Spaces before storing the account. OIDC, browser authorization and PKCE are not implemented; see [authentication](AUTHENTICATION.md) for the proposed integration and registration boundary.
2. Account metadata is written to an atomically replaced, complete-file-protected Application Support file. The directory is excluded from device backup. The password is stored separately in Keychain with `WhenUnlockedThisDeviceOnly` and synchronization disabled. Do not log credentials or response bodies.
3. An account-bound `OpenCloudClient` uses that account's server origin and Basic authorization. `URLSessionTransport` uses an ephemeral session without cookies, URL credentials, disk cache or redirects; response bodies are bounded and network errors are generic. HTTPS certificate validation remains enabled. No custom TLS trust bypass or mTLS client-certificate flow is implemented.
4. `EndpointPolicy` checks HTTPS and exact server origin, constrains Graph pagination to the expected API path, and constrains DAV resources to a discovered Space root. Download URLs also remain on the source origin and path. The server remains the authorization authority.
5. Mutations refresh item identity/version before delete or move, use strong ETags, and prohibit MOVE overwrite. Upload request builders are not an uploader. The current download path is foreground-only and admits ordinary, non-vault files.

## Offline files and removal

`FileDownloader` accepts a refreshed strong ETag and expected size, sends `If-Match` with identity encoding, rejects redirects and unexpected response metadata, streams into an exclusive private staging file, checks the final byte count, then atomically publishes without replacing an existing destination. On iOS, the staged file receives complete file protection. Cancellation and failure remove the transfer's staging file when possible.

`OfflineCatalog` keeps account-scoped metadata and opaque local filenames under protected, backup-excluded Application Support storage. It rejects folders, encrypted boundaries, malformed records and invalid local files. A catalog entry appears only after the download commits. Offline removal deletes the local copy; it does not change the server file. `QuickLook` opens the saved local copy. There is no background transfer session, upload, conflict UI, external Files provider or server-side offline operation.

Transfer history stores account/resource metadata and status, not credentials. A restored `downloading` entry becomes `interrupted`; it is not resumed automatically. Account removal blocks new account work, cancels and awaits active transfers, persists a durable tombstone before credential deletion, and removes that account's offline files and history. Pending removals are replayed before account access; failed recovery blocks access until retried. These local changes have source coverage only so far.

## Native contracts and staged acceptance

Keep portable models, transport protocols, server rules, catalog and journals in `Sources/RaiunCore/`; keep SwiftUI lifecycle, Keychain and Apple frameworks in `App/`. Keep test injection behind Debug-only seams. Do not port Android runtime layers into the iOS app. For authentication, use an established native OAuth library and system browser session. If encrypted folders are considered later, assess only narrow Swift-compatible crypto reuse and require cross-client fixtures before claiming compatibility.

Acceptance stages:

1. Compile the current snapshot and run package/UI tests on the pinned Xcode and Simulator environment. Review real captures, including light/dark and large text; current evidence includes a Dynamic Type failure and a timeout.
2. Implement and test OIDC discovery and AppAuth flow with registered Raiun callback, issuer/state/PKCE validation, cancellation, expiry, account switching and origin separation.
3. Exercise browse, download, offline reopen, cancellation, relaunch, interrupted cleanup and account removal against deterministic fixtures, then a controlled OpenCloud server and physical device.
4. Design uploads, background work, sharing, Files integration, backup and optional vault storage as separate stages with their own lifecycle and trust boundaries.

Simulator/package evidence does not establish live OIDC, Keychain, TLS client certificates, server behavior, background execution, Files integration, backup recovery, encryption or physical-device acceptance. Do not claim feature parity until the relevant native journeys are exercised.
