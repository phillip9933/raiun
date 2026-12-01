# iOS architecture

## Current status

Current implementation and feature scope are summarized in [feature parity](PARITY.md). The source includes native account browsing and authentication, account-wide search, favorites, recents, ordinary file preview, foreground upload/download and public-link actions. These are partial product features, not a feature-complete client. Live identity-provider/server behavior and physical-device acceptance remain pending.

[PARITY.md](PARITY.md) is the source for current native results, failed checks and pending candidates. It separates core and hosted tests from native UI, live-server and physical-device acceptance. UI and accessibility findings remain open. Full feature parity, signing and TestFlight remain incomplete. Historical feature-specific results below retain their source identifiers.

**Documentation review gap:** A complete ASD-STE100 Issue 9 review is unavailable; this document makes no conformance claim.

## Components

| Component | Location | Role |
| --- | --- | --- |
| SwiftUI app and screens | `App/` | Account and Space browsing, search, favorites, recents, preview, uploads, public links and settings. |
| Account state and credentials | `App/AppStore.swift`, `App/AccountStorage.swift`, `App/OAuthSession.swift` | Account admission, Keychain credentials, OIDC session binding and journaled removal. |
| File lifecycle | `App/FileLibrary.swift`, `App/UploadPickerCopies.swift`, `App/LocalPreviewPresenter.swift` | Foreground transfers, offline catalog, private picker copies and online/local preview lifetime. |
| Shared Swift contracts | `Sources/RaiunCore/` | OpenCloud protocols, transport and URL policy; transfer staging; search, favorites, recents, sharing and storage contracts. |
| Test targets | `Tests/RaiunCoreTests/`, `AppTests/`, `UITests/` | Protocol, persistence, app lifecycle and native interaction checks. CI execution status is recorded in PARITY.md. |

`RaiunCore` shares Swift contracts within iOS. Android remains an independent Kotlin/Compose app; iOS changes do not require an Android runtime refactor.

## Identity and network boundaries

- Each account binds its server URL, identity and credential. OpenCloud requests use the selected account's Basic credential or refreshed Bearer token. WebFinger/OIDC discovery code and AppAuth login are connected in source; live IdP and Keychain behavior are not accepted yet. A saved OAuth archive is bound to account, server, issuer, client and endpoint data. Before token use, the Keychain value is replaced with an invalid marker; only a successfully saved refreshed archive restores access. Interrupted or failed persistence requires sign-in again. The app accepts Raiun's registered `app.raiun.ios:/oauth` callback only through the active coordinator; the identity-provider registration and live return remain pending.
- Metadata and credential storage stay separate. Account metadata and local indexes use atomic, complete-file-protected Application Support writes; the app data root is excluded from device backup. App passwords and OAuth archives use non-synchronizing, `WhenUnlockedThisDeviceOnly` Keychain entries. Do not log tokens, passwords or response bodies.
- `URLSessionTransport` uses an ephemeral session without cookies, credential storage, disk cache or redirects. HTTPS certificate checks stay enabled; there is no trust bypass or mTLS client-certificate flow. `EndpointPolicy` binds Graph and DAV requests to the account server and expected API/Space paths. OIDC issuer discovery may identify a different HTTPS origin, but the issuer is checked and kept distinct from the OpenCloud resource server.
- Actions recheck account, item and navigation context around asynchronous work. Destructive and sharing actions use fresh resource identity and strong ETags where supported. After-send cancellation may leave server state changed; uncertain mutations are not automatically retried.
- Vault/encrypted boundaries are refused by current ordinary-file transfer, preview and mutation paths. This client does not implement encrypted vaults, folder backup or encrypted offline access.

## Files, transfers and previews

Ordinary download is foreground-only. It sends `If-Match` with identity encoding, refuses redirects, validates status, ETag and expected byte count, and streams to an exclusive protected staging file. It publishes without replacing an existing file only after validation. Offline catalog metadata and opaque file names are account-scoped, protected and backup-excluded. Removing an Offline item deletes the local copy only. Upload uses a protected private stage and fresh item/folder context; a user-picked file is copied into an app-owned location with a protected receipt and file-identity checks. The foreground uploader uses conditional requests and bounded responses, refuses redirects and does not retry automatically. Create-only upload also does a HEAD preflight before conditional PUT; the preflight alone is not atomic. Transfer history records state and resource metadata, not credentials. Interrupted work is marked interrupted, not resumed.

The local upload-progress candidate uses `URLSessionTaskDelegate.didSendBodyData`
for sent-body counts. The known immutable source length bounds each count.
Negative, decreasing, over-total and post-terminal callbacks are discarded.
Ordinary progress is limited to four updates per second, with a final actual
full-body callback admitted immediately. A single consumer and a one-element
latest-value buffer avoid a Task for every callback. The main-actor queue checks
the transfer ID, account admission, upload state and task cancellation before
publishing progress. Delivery is best effort: terminal response handling finishes
the stream and cancels its consumer without awaiting the observer. Queued events
can be dropped, and progress cannot delay response validation or completion.
Counters remain in memory and are removed at completion or
account removal; they do not change the transfer-history schema or persist
credentials. Sent bytes do not acknowledge a server write. The existing source,
response, cancellation and cleanup checks remain the completion boundary. Core
and hosted regression sources are added; compilation and native execution of
this candidate remain pending.

Ordinary copy/move has a destination browser and confirmation. It uses `If-Match`, `Overwrite: F`, and bounded inspection of folder descendants; encrypted, unknown or failed descendant inspection stops the operation. Preflight does not make the whole subtree operation atomic, and an interrupted operation has no rollback guarantee.

QuickLook can preview saved Offline files and bounded temporary online copies. Temporary preview bytes stay outside Offline and transfer history. The presenter retains an exact session through actual dismissal and cleanup; failed cleanup keeps its owned lease and blocks another preview until retry. Recents is a separate bounded per-account history of accepted preview presentations, not a copy of files or server inventory. Show in folder revalidates the current account, Space, item and ancestor path before navigation.

Account-wide search parses server results as non-actionable locators, then hydrates ordinary items and breadcrumbs from a fresh root traversal before exposing actions. Search input/history are not persisted. Favorites inventory uses a complete validated server listing and protected per-account cache; add/remove actions are explicit and refreshed after mutation. The server action is not atomic with the client's local view, so a failed refresh preserves stale state and blocks further actions. Public-link inspection/create/copy/revoke is connected in source with fresh item checks and route-specific transports. A copied URL is transient and written to the local-only clipboard only after a final account check. Internal recipient search, explicit view/download grants and checked direct-share revocation are connected in source. The controller keeps query/selection epochs in memory, holds busy state until cancelled work settles and requires complete refreshed records after acknowledgements or uncertain outcomes. Public-link and internal-share operations share admission checks. Its 19 hosted account/controller cases passed per completed configuration at 98009d5; live acceptance remains pending. Permission changes, additional grant roles and guest invitation management remain gaps in iOS. The Android baseline supports sender-only guest invitations; recipients use the server web client.

## Read-only version metadata candidate

The isolated UI candidate adds `App/FileVersionsView.swift` through the shared
`BrowserView` list/grid file context menu. It reuses the existing captured
`FileVersionsContext`, services and transient controller. Every header/row render
requires current admission and an active scene. It starts only an idle load when
eligible, invalidates on disappearance/inactivity/context loss, and presents no
historical content or write action. Revision identity is `Data(id.utf8)`; dates
and sizes remain optional metadata. The native List exposes every admitted
record, with no additional pagination or display cap. No persistent store or
credential policy changes.

The paired Debug fixture runs the real client and XML parser over exact fixed
Graph, source DAV and metadata DAV responses. It cannot perform socket requests
or look up credentials. Its populated mode returns empty on the next metadata
check so Refresh tests observe replacement rather than an old row. Loading is
deliberately suspended until cancellation. Nine native cases are prepared, with
functional/lifetime cases separate from strict `.all` audits. Screen compilation,
UI/Release verification and the existing 16 hosted app/controller cases remain
unverified. Core run `46688071310` passed 320 cases at the identical core trees;
that result does not validate these App additions. No live or physical acceptance
is claimed.

`FileVersionsClient` first uses `SearchHydrator` to check a fresh exact Space,
ordinary ancestors and source file. It compares the captured strong ETag, size
and literal name before one Depth-one PROPFIND to the installation DAV prefix's
`meta/{opaque-file-id}/v/` collection. This freshness check does not make history
an atomic ETag snapshot. Returned revision IDs, dates and sizes are metadata;
no historical URL, content request or write authority is exposed.

The feature-local XML delegate retains Android's 2,000,000-byte and 10,001-response
ceilings without changing SearchXML limits. It also caps nodes at 100,000, depth
at 16, text per node at 16 KiB and opaque segments at 4 KiB. It requires UTF-8,
rejects DTD/entities and unsafe or out-of-collection hrefs, and refuses overflow
instead of truncating. Only successful property values contribute metadata;
missing/invalid dates and sizes remain unknown. Keys and path identities use exact
UTF-8 bytes. A metadata-parent collection is not a revision. No capability version
number is inferred; 404/405/501 mean unavailable for this file, without claiming
why it is unavailable.

This isolated core passed 320 package cases in run `46688071310` at `bf88cbba`,
including 16 version-history cases. Its core trees match `c4f36c4`. Those tests
do not establish the separate account/controller or new screen candidate.
Restore, version content, live backend/retention compatibility and physical
acceptance remain outside this scope. No dependency or persistent store is added.

The isolated app layer captures the selected account, Space, folder and complete
ordinary source item. It refuses sample credentials and loading or changed
contexts before and after each await. Network work uses the existing account
cancellation registry. The transient controller clears metadata synchronously
on invalidation and rejects late results from an older request. It stores no
history on disk. Sixteen focused hosted cases and their isolated validation
workflow are prepared; native execution remains pending. The first attempt of
run `46689630903` stopped at runtime inventory. Its setup retry reached a test
compilation error before executing cases. The corrected test uses an immutable
reference to MainActor-isolated admission state; its transition and assertions
are unchanged. Corrected native validation remains pending. The new screen
source above reuses this layer; restoration and content requests remain absent.

## Removal and recovery

Account removal first blocks new work, cancels and awaits account tasks, then stores a durable removal tombstone before deleting credentials and per-account offline, picker, preview, favorites, recents and transfer data. Recovery replays pending removals before account access; failure blocks account use until recovery succeeds. Startup cleanup is scoped to Raiun-owned files and validated receipts. A server mutation already accepted cannot be undone by local cancellation or cleanup.

## Acceptance stages

1. Validate the exact current candidate after the simulator selection, UI contrast/layout and test-navigation corrections. Resolve the recorded UI and accessibility failures. Inspect the unsigned device archive before preparing a signed phone candidate. Physical provider access remains a separate gate.
2. Test WebFinger/AppAuth callback, issuer separation, refresh, cancellation and Keychain recovery against a controlled identity provider and OpenCloud server. Exercise browse, search, favorites, preview/recents, public links, upload, download, copy/move and account removal with dedicated synthetic data.
3. Complete physical iPhone/iPad checks for protected-data locking, picker access, transfer cancellation/relaunch, QuickLook dismissal/cleanup, accessibility and real server behavior. Record device, OS, build identity and result. No physical or live acceptance is implied by simulator/hosted tests.
4. Evaluate background transfers, Files integration, backup and vaults as separate product stages with explicit lifecycle and threat boundaries. Current transfers are foreground-only; do not promise a persistent iOS worker or automatic resume.

See [platform support](PLATFORM-SUPPORT.md) for Apple review, background scheduling, signing and submission requirements. See [development limits](dev-limits.md) for Debug-only fixtures and unfinished capabilities.
