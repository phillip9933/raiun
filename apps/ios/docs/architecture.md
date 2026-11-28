# iOS architecture

## Status

At source `7edf9e2`, GitHub run `46149370538` compiled Debug/test and unsigned Release Simulator apps on phone and tablet. All three native recovery tests passed per device. Core tests passed 52 of 54 cases per job; two transport fixtures failed. UI tests passed two of four cases on phone and one of four on tablet. Browser and settings captures were reviewed; accessibility failures remain open. Later source revisions require a new CI run. No live-server or physical-device acceptance is claimed.

**Documentation review gap:** These English documents have not had a complete ASD-STE100 Issue 9 terminology review.

## Components

| Component | Location | Current role |
| --- | --- | --- |
| SwiftUI host and screens | `App/` | Lifecycle, app-password sign-in, account/Space browser and four-tab shell. |
| Account state and credentials | `App/AppStore.swift`, `App/AccountStorage.swift`, `App/FileLibraryDisk.swift` | Account routing, recovery/removal journal integration, protected metadata and Keychain password access. |
| File library | `App/FileLibrary.swift`, `App/LibraryViews.swift` | Foreground downloads, per-account progress/history, offline inventory, local QuickLook and removal. |
| Shared native contracts | `Sources/RaiunCore/` | Swift OpenCloud Graph/WebDAV contracts, endpoint policy, bounded transport, download staging, catalog and removal journal. |
| Package, hosted and UI tests | `Tests/RaiunCoreTests/`, `AppTests/`, `UITests/` | Protocol, storage, download and native lifecycle checks; see status above. |
| Browser authorization | `App/OAuthCoordinator.swift`, `Sources/RaiunCore/OAuthCallbackPolicy.swift` | Pinned AppAuth coordinator and callback policy. Browser login, bound Keychain state and refresh integration; native acceptance pending. |

`RaiunCore` is the shared Swift contract for the iOS host and future Swift modules. Android remains a separate Kotlin/Compose application with its own implementation. Do not require an Android runtime refactor or shared runtime to evolve iOS.

## Account origin and storage boundaries

1. `LoginView` accepts an HTTPS server URL, username and app password. `AppStore` discovers Spaces before storing the account. OIDC discovery is tested. Browser login, callback validation and saved-session refresh are now connected in source; their native integration tests are pending; see [authentication](AUTHENTICATION.md) for the proposed integration and registration boundary.
2. Account metadata is written to an atomically replaced, complete-file-protected Application Support file. The directory is excluded from device backup. The app password or bound OAuth archive is stored separately in Keychain with `WhenUnlockedThisDeviceOnly` and synchronization disabled. Do not log credentials or response bodies.
3. An account-bound `OpenCloudClient` uses that account's server origin and Basic or refreshed Bearer authorization. `URLSessionTransport` uses an ephemeral session without cookies, URL credentials, disk cache or redirects; response bodies are bounded and network errors are generic. HTTPS certificate validation remains enabled. No custom TLS trust bypass or mTLS client-certificate flow is implemented.
4. `EndpointPolicy` checks HTTPS and exact server origin, constrains Graph pagination to the expected API path, and constrains DAV resources to a discovered Space root. Download URLs also remain on the source origin and path. The server remains the authorization authority.
5. Mutations refresh item identity/version before delete or move, use strong ETags, and prohibit MOVE overwrite. Upload request builders are not an uploader. The current download path is foreground-only and admits ordinary, non-vault files.

## Offline files and removal

`FileDownloader` accepts a refreshed strong ETag and expected size, sends `If-Match` with identity encoding, rejects redirects and unexpected response metadata, streams into an exclusive private staging file, checks the final byte count, then atomically publishes without replacing an existing destination. On iOS, the staged file receives complete file protection. Cancellation and failure remove the transfer's staging file when possible.

`OfflineCatalog` keeps account-scoped metadata and opaque local filenames under protected, backup-excluded Application Support storage. It rejects folders, encrypted boundaries, malformed records and invalid local files. A catalog entry appears only after the download commits. Offline removal deletes the local copy; it does not change the server file. `QuickLook` opens the saved local copy. There is no background transfer session, upload, conflict UI, external Files provider or server-side offline operation.

Transfer history stores account/resource metadata and status, not credentials. A restored `downloading` entry becomes `interrupted`; it is not resumed automatically. Account removal blocks new account work, cancels and awaits active transfers, persists a durable tombstone before credential deletion, and removes that account's offline files and history. Pending removals are replayed before account access; failed recovery blocks access until retried. Core storage and hosted recovery cases passed at the source identified above. Physical Keychain, protected-data and live transfer acceptance remain pending.

## Native contracts and staged acceptance

Keep portable models, transport protocols, server rules, catalog and journals in `Sources/RaiunCore/`; keep SwiftUI lifecycle, Keychain and Apple frameworks in `App/`. Keep test injection behind Debug-only seams. Do not port Android runtime layers into the iOS app. For authentication, use an established native OAuth library and system browser session. If encrypted folders are considered later, assess only narrow Swift-compatible crypto reuse and require cross-client fixtures before claiming compatibility.

Acceptance stages:

1. Compile the current snapshot and run package/UI tests on the pinned Xcode and Simulator environment. Review real captures, including light/dark and large text; current evidence includes Dynamic Type and contrast failures plus iPad selector failures.
2. Implement and test OIDC discovery and AppAuth flow with registered Raiun callback, issuer/state/PKCE validation, cancellation, expiry, account switching and origin separation.
3. Exercise browse, download, offline reopen, cancellation, relaunch, interrupted cleanup and account removal against deterministic fixtures, then a controlled OpenCloud server and physical device.
4. Design uploads, background work, sharing, Files integration, backup and optional vault storage as separate stages with their own lifecycle and trust boundaries.

Simulator/package evidence does not establish live OIDC, Keychain, TLS client certificates, server behavior, background execution, Files integration, backup recovery, encryption or physical-device acceptance. Do not claim feature parity until the relevant native journeys are exercised.

## Browser session recovery

`OAuthSession` validates the saved account/server/issuer/client/endpoint binding before AppAuth can use credentials. `AccountStorage.beginOAuthUse` first replaces the Keychain archive with an invalid marker. A successful callback saves the updated bound archive before the app receives an access token. Failed persistence, cancellation before commit or interruption leaves a marker which requires sign-in again on restore. This deliberately favors a visible recovery step over reuse of a potentially stale refresh token. The operation also checks current account admission before storage and token use.

`LoginView` obtains its browser presentation controller from its own window. The app accepts the registered callback only through the active coordinator's raw callback policy. Account removal cancels sign-in and invalidates the session before deleting app-password and OAuth credentials. The removal journal still controls local-file and history cleanup. AppAuth token HTTP requests have no cancellation handle; late results cannot restore a removed session.

The native tests use synthetic auth state, including a real AppAuth cached-token path. Injected refresh callbacks exist only in Debug tests. Keychain protection on locked hardware, real identity-provider returns and server token rotation remain unverified.
