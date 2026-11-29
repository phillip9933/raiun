# iOS architecture

## Current status

Current implementation and feature scope are summarized in [feature parity](PARITY.md). The source includes native account browsing and authentication, account-wide search, favorites, recents, ordinary file preview, foreground upload/download and public-link actions. These are partial product features, not a feature-complete client. Live identity-provider/server behavior and physical-device acceptance remain pending.

The latest completed source run is [`62a0aa2`, CI run 46224289990](https://github.com/phillip9933/raiun/actions/runs/46224289990). Each iOS 18.5 phone/tablet lane passed 299 core and 136 hosted cases, with two explicit Simulator protection skips. Each ordinary UI suite had 16 passes and 20 failures; both large-text suites had two failures. Maximum-text Files readability passed on both devices. Maximum-text Search failed before audit on the phone because native Select All was unavailable for query replacement; the tablet reached and failed the strict audit. The pending UIKit presentation/dismissal regression passed on both devices. iOS 26 Release Simulator/device-SDK builds and bundle inspections passed, but its app-test build failed; iOS 27 app/test compilation failed in `FileLibrary.swift`. New local internal-sharing, compile, tint, search-session and fixture-trace changes await CI. No live-server or physical-device acceptance is claimed.

**Documentation review gap:** A complete ASD-STE100 Issue 9 review is unavailable; this document makes no conformance claim.

## Components

| Component | Location | Role |
| --- | --- | --- |
| SwiftUI app and screens | `App/` | Account and Space browsing, search, favorites, recents, preview, uploads, public links and settings. |
| Account state and credentials | `App/AppStore.swift`, `App/AccountStorage.swift`, `App/OAuthSession.swift` | Account admission, Keychain credentials, OIDC session binding and journaled removal. |
| File lifecycle | `App/FileLibrary.swift`, `App/UploadPickerCopies.swift`, `App/LocalPreviewPresenter.swift` | Foreground transfers, offline catalog, private picker copies and online/local preview lifetime. |
| Shared Swift contracts | `Sources/RaiunCore/` | OpenCloud protocols, transport and URL policy; transfer staging; search, favorites, recents, sharing and storage contracts. |
| Test targets | `Tests/RaiunCoreTests/`, `AppTests/`, `UITests/` | Protocol, persistence, app lifecycle and native interaction checks. CI execution status is recorded above and in parity. |

`RaiunCore` shares Swift contracts within iOS. Android remains an independent Kotlin/Compose app; iOS changes do not require an Android runtime refactor.

## Identity and network boundaries

- Each account binds its server URL, identity and credential. OpenCloud requests use the selected account's Basic credential or refreshed Bearer token. WebFinger/OIDC discovery code and AppAuth login are connected in source; live IdP and Keychain behavior are not accepted yet. A saved OAuth archive is bound to account, server, issuer, client and endpoint data. Before token use, the Keychain value is replaced with an invalid marker; only a successfully saved refreshed archive restores access. Interrupted or failed persistence requires sign-in again. The app accepts Raiun's registered `app.raiun.ios:/oauth` callback only through the active coordinator; the identity-provider registration and live return remain pending.
- Metadata and credential storage stay separate. Account metadata and local indexes use atomic, complete-file-protected Application Support writes; the app data root is excluded from device backup. App passwords and OAuth archives use non-synchronizing, `WhenUnlockedThisDeviceOnly` Keychain entries. Do not log tokens, passwords or response bodies.
- `URLSessionTransport` uses an ephemeral session without cookies, credential storage, disk cache or redirects. HTTPS certificate checks stay enabled; there is no trust bypass or mTLS client-certificate flow. `EndpointPolicy` binds Graph and DAV requests to the account server and expected API/Space paths. OIDC issuer discovery may identify a different HTTPS origin, but the issuer is checked and kept distinct from the OpenCloud resource server.
- Actions recheck account, item and navigation context around asynchronous work. Destructive and sharing actions use fresh resource identity and strong ETags where supported. After-send cancellation may leave server state changed; uncertain mutations are not automatically retried.
- Vault/encrypted boundaries are refused by current ordinary-file transfer, preview and mutation paths. This client does not implement encrypted vaults, folder backup or encrypted offline access.

## Files, transfers and previews

Ordinary download is foreground-only. It sends `If-Match` with identity encoding, refuses redirects, validates status, ETag and expected byte count, and streams to an exclusive protected staging file. It publishes without replacing an existing file only after validation. Offline catalog metadata and opaque file names are account-scoped, protected and backup-excluded. Removing an Offline item deletes the local copy only. Upload uses a protected private stage and fresh item/folder context; a user-picked file is copied into an app-owned location with a protected receipt and file-identity checks. The foreground uploader uses conditional requests and bounded responses, refuses redirects and does not retry automatically. Create-only upload also does a HEAD preflight before conditional PUT; the preflight alone is not atomic. Transfer history records state and resource metadata, not credentials. Interrupted work is marked interrupted, not resumed.

Ordinary copy/move has a destination browser and confirmation. It uses `If-Match`, `Overwrite: F`, and bounded inspection of folder descendants; encrypted, unknown or failed descendant inspection stops the operation. Preflight does not make the whole subtree operation atomic, and an interrupted operation has no rollback guarantee.

QuickLook can preview saved Offline files and bounded temporary online copies. Temporary preview bytes stay outside Offline and transfer history. The presenter retains an exact session through actual dismissal and cleanup; failed cleanup keeps its owned lease and blocks another preview until retry. Recents is a separate bounded per-account history of accepted preview presentations, not a copy of files or server inventory. Show in folder revalidates the current account, Space, item and ancestor path before navigation.

Account-wide search parses server results as non-actionable locators, then hydrates ordinary items and breadcrumbs from a fresh root traversal before exposing actions. Search input/history are not persisted. Favorites inventory uses a complete validated server listing and protected per-account cache; add/remove actions are explicit and refreshed after mutation. The server action is not atomic with the client's local view, so a failed refresh preserves stale state and blocks further actions. Public-link inspection/create/copy/revoke is connected in source with fresh item checks and route-specific transports. A copied URL is transient and written to the local-only clipboard only after a final account check. Internal recipient search, explicit view/download grants and checked direct-share revocation are now connected in local source. The controller keeps query/selection epochs in memory, holds busy state until cancelled work settles and requires complete refreshed records after acknowledgements or uncertain outcomes. Public-link and internal-share operations share admission checks. This new integration has not run natively. Permission changes, additional grant roles and guest invitation management remain gaps in iOS. The Android baseline supports sender-only guest invitations; recipients use the server web client.

## Removal and recovery

Account removal first blocks new work, cancels and awaits account tasks, then stores a durable removal tombstone before deleting credentials and per-account offline, picker, preview, favorites, recents and transfer data. Recovery replays pending removals before account access; failure blocks account use until recovery succeeds. Startup cleanup is scoped to Raiun-owned files and validated receipts. A server mutation already accepted cannot be undone by local cancellation or cleanup.

## Acceptance stages

1. Rerun the current local source after the pending internal-sharing, compile, tint, search-session and fixture-trace changes. Resolve the 62a0 UI and accessibility failures without weakening account, server or file-boundary checks. The 62a0 public-link create-form edit/cancel case passed on iOS 18.5 phone/tablet; create/copy and confirmed-revoke journeys failed expected wait/status assertions, leaving final mutation status uncertain. Physical provider access is a separate gate.
2. Test WebFinger/AppAuth callback, issuer separation, refresh, cancellation and Keychain recovery against a controlled identity provider and OpenCloud server. Exercise browse, search, favorites, preview/recents, public links, upload, download, copy/move and account removal with dedicated synthetic data.
3. Complete physical iPhone/iPad checks for protected-data locking, picker access, transfer cancellation/relaunch, QuickLook dismissal/cleanup, accessibility and real server behavior. Record device, OS, build identity and result. No physical or live acceptance is implied by simulator/hosted tests.
4. Evaluate background transfers, Files integration, backup and vaults as separate product stages with explicit lifecycle and threat boundaries. Current transfers are foreground-only; do not promise a persistent iOS worker or automatic resume.

See [platform support](PLATFORM-SUPPORT.md) for Apple review, background scheduling, signing and submission requirements. See [development limits](dev-limits.md) for Debug-only fixtures and unfinished capabilities.
