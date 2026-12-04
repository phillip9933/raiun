# iOS architecture

## Current status

Current implementation and feature scope are summarized in [feature parity](PARITY.md). The source includes native account browsing and authentication, account-wide search, favorites, recents, ordinary file preview, foreground upload/download and public-link actions. These are partial product features, not a feature-complete client. Live identity-provider/server behavior and physical-device acceptance remain pending.

[PARITY.md](PARITY.md) is the source for current native results, failed checks and pending candidates. It separates core and hosted tests from native UI, live-server and physical-device acceptance. UI and accessibility findings remain open. Full feature parity, signing and TestFlight remain incomplete. Historical feature-specific results below retain their source identifiers.

Combined validation at PR head `8c29eda` / tested PR merge `46669ece`,
[run 46702761945, attempt 2](https://github.com/phillip9933/raiun/actions/runs/46702761945/attempts/2),
passed 336 core and 193 hosted tests with two physical-protection skips per
configuration. All four unsigned Simulator/device Release builds and bundle checks
passed; the SE unsigned archive check also passed. UI acceptance failed on every
configuration. These results validate combined protocol/controller source, not new
screens, signing, live services or physical protection. See PARITY.md for the failed
UI matrix and four incomplete SE journeys.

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
- Account colors use separate protected preference files in the app data root. A color change leaves the account ID and connection data intact. Account removal deletes the color preference with the other local account data.
- `URLSessionTransport` uses an ephemeral session without cookies, credential storage, disk cache or redirects. HTTPS certificate checks stay enabled; there is no trust bypass or mTLS client-certificate flow. `EndpointPolicy` binds Graph and DAV requests to the account server and expected API/Space paths. OIDC issuer discovery may identify a different HTTPS origin, but the issuer is checked and kept distinct from the OpenCloud resource server.
- Actions recheck account, item and navigation context around asynchronous work. Destructive and sharing actions use fresh resource identity and strong ETags where supported. After-send cancellation may leave server state changed; uncertain mutations are not automatically retried.
- Vault/encrypted boundaries are refused by current ordinary-file transfer, preview and mutation paths. This client does not implement encrypted vaults, folder backup or encrypted offline access.

## Files, transfers and previews

Ordinary download is foreground-only. It sends `If-Match` with identity encoding, refuses redirects, validates status, ETag and expected byte count, and streams to an exclusive protected staging file. It publishes without replacing an existing file only after validation. Offline catalog metadata and opaque file names are account-scoped, protected and backup-excluded. Removing an Offline item deletes the local copy only. Upload uses a protected private stage and fresh item/folder context; a user-picked file is copied into an app-owned location with a protected receipt and file-identity checks. The foreground uploader uses conditional requests and bounded responses, refuses redirects and does not retry automatically. Create-only upload also does a HEAD preflight before conditional PUT; the preflight alone is not atomic. Transfer history records state and resource metadata, not credentials. Interrupted work is marked interrupted, not resumed.

The integrated foreground upload-progress path uses `URLSessionTaskDelegate.didSendBodyData`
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
response, cancellation and cleanup checks remain the completion boundary.
Historically, at tested PR merge `a32ed02` / iOS head `13261e7`, all four native configurations
compiled this path and passed its three core progress/dispatch cases plus two
hosted queue/lifetime cases. Real-network delegate callback delivery and live
upload success remain unverified; these results do not establish physical
staging protection.

Ordinary copy/move has a destination browser and confirmation. It uses `If-Match`, `Overwrite: F`, and bounded inspection of folder descendants; encrypted, unknown or failed descendant inspection stops the operation. Preflight does not make the whole subtree operation atomic, and an interrupted operation has no rollback guarantee.

QuickLook can preview saved Offline files and bounded temporary online copies. Temporary preview bytes stay outside Offline and transfer history. The presenter retains an exact session through actual dismissal and cleanup; failed cleanup keeps its owned lease and blocks another preview until retry. Recents is a separate bounded per-account history of accepted preview presentations, not a copy of files or server inventory. Show in folder revalidates the current account, Space, item and ancestor path before navigation.

Account-wide search parses server results as non-actionable locators, then hydrates ordinary items and breadcrumbs from a fresh root traversal before exposing actions. Search input/history are not persisted. Favorites inventory uses a complete validated server listing and protected per-account cache; add/remove actions are explicit and refreshed after mutation. The server action is not atomic with the client's local view, so a failed refresh preserves stale state and blocks further actions. Public-link inspection/create/copy/revoke is connected in source with fresh item checks and route-specific transports. A copied URL is transient and written to the local-only clipboard only after a final account check. Internal recipient search, explicit view/download grants and checked direct-share revocation are connected in source. The controller keeps query/selection epochs in memory, holds busy state until cancelled work settles and requires complete refreshed records after acknowledgements or uncertain outcomes. Public-link and internal-share operations share admission checks. Its 19 hosted account/controller cases passed per completed configuration at 98009d5; live acceptance remains pending. Permission changes, additional grant roles and guest invitation management remain gaps in iOS. The Android baseline supports sender-only guest invitations; recipients use the server web client.

## Read-only deleted-file and version metadata

The local source now includes separate read-only inventory clients, strict bounded
multistatus parsers, account admission and transient controllers for deleted files
and file versions. These layers do not persist metadata or expose mutation URLs.
Each request rechecks the captured account, Space and resource around awaits;
controller invalidation clears metadata and rejects late completion by epoch.
Version metadata additionally requires a current ordinary file with a strong ETag.
The history request is not an atomic snapshot tied to that ETag.

`FileVersionsView` keeps account, server, Space and file scope with the returned
metadata. Its controller clears old rows on refresh and rejects context loss or
late completion. Initial inactive rendering waits for active, current, idle
admission before loading. `FileActionsPresentation` captures exact byte identity
and the current browser generation; it is presentation state, not service
authority. Store publication, scene loss and dismissal clear it. Each dialog
selection consumes and rechecks that exact target before the existing action.
Context menus retain their original routes and icons.

The paired Debug fixture uses the real client/parsers with fixed Graph/DAV
responses. It has no socket or credential fallback. The ordinary sample mode
still refuses the service. The fixture and its flags do not exist in Release;
see IOS-016 in [dev-limits.md](dev-limits.md). Ten native journeys and seven
Actions guard cases are included. Integrated formatting, builds, tests, strict
audits and native captures remain pending; historical isolated results do not
validate this source integration.

`TrashView` uses the captured account and Space through the existing Trash
controller. Initial loading waits for an active scene and an idle, current
context. Refresh replaces rows. Cancellation, context loss and dismissal clear
them and reject late results. The detail sheet renders original locations as
literal display metadata. See the fixture boundary and Release checks under
IOS-018 in [dev-limits.md](dev-limits.md).

Combined source `8c29eda`, tested as `46669ece`, passes all 32 new core and 31 new
hosted cases on iOS 18.5 phone/tablet, iOS 26.5 phone and SE/iOS 27.2. The core
cases comprise 16 deleted-file and 16 version-history tests; the hosted cases
comprise 15 deleted-file and 16 version-history admission/controller tests.
Earlier isolated checks remain historical results for their exact sources.
The current source adds the Version history sheet to item actions and Deleted
files to the selected Space's View and history menu. The historical content
client can prepare a conditional read for a selected revision. It requires a
fresh matching record and a HEAD response with the exact version and length.
Opening or restoring historical bytes still needs a native flow and validated
content retrieval. Deleted-file restoration, permanent deletion, and live or
physical acceptance remain pending.

Item Activity uses the captured browser target to check account and item
admission. It refreshes the ordinary Space, ancestor and item identity before
requesting up to 200 events from the
[Libre Graph activity endpoint](https://github.com/opencloud-eu/libre-graph-api/blob/main/api/openapi-spec/v1.0.yaml).
Only the Android allowlist of item ID characters can enter the fixed KQL query.
The parser bounds the response and renders server templates once for plain-text
display. It masks the public-link token variable supplied by
[OpenCloud 9](https://github.com/opencloud-eu/opencloud/blob/v9.0.0/services/activitylog/pkg/service/http/service.go#L150-L153).
The view holds events in memory until refresh, dismissal or context loss.
Current-source native and live checks are pending.

### Server notifications

View and history opens an account-scoped Notifications inbox. It uses the OCS
notifications collection and checks the selected account and presentation
lifetime before and after authorization and retrieval. Bounded server messages
render as plain text. Closing, scene inactivity or changing accounts discards
the result. Dismissal on the server, push notifications and scheduled polling
remain pending. The core parser and hosted controller cases await native execution.

### Ordinary media thumbnails

The preview client uses the same DAV preview query as Android and limits the
response to 2 MiB. It accepts supported single-frame image formats up to
512 pixels in either dimension. The request stays within the admitted ordinary
Space and uses a no-redirect, ephemeral transport. Files list and grid wiring,
local-copy thumbnails, native tests and live server verification remain pending.

### Guest invitation inventory

Sharing offers a separate Guest invitations inventory when the server reports
the explicit capability. View invitations and Refresh acquire credentials and
check the captured account, Space, folder and item. The core refreshes the
ordinary item before reading the bounded Graph permissions collection. It
validates allowed roles before interpreting an omitted collection as empty.
Existing grants may carry a valid role outside the caller's assignable roles.
The list shows these records with the label Role name unavailable. Guest rows stay
in memory and clear on context change, cancellation or scene inactivity.

The sender form opens after a fresh inventory and asks the user to review
one recipient, role and optional expiry. After explicit Send, the core checks
the current resource again and requires both the server's current create
action and a matching assignable role. It sends one invitation request.
Failures after dispatch leave the outcome uncertain and require a fresh
inventory before the form reopens for that item. An acknowledgment is
reconciled against the exact returned permission record. Email delivery still requires live verification. Role/expiry changes and revocation
remain pending. Source, native testing and live server acceptance are tracked
separately.

### Ordinary document scans

Files captures the current account, Space and folder before opening Apple's
document camera. The encoder limits page count, raster dimensions, rendered
pixels and output bytes. PDF supports multiple pages. JPEG supports one page
in this slice. Source images are redrawn before export. Encoded bytes stay in
memory until the user taps Upload, then use the existing account-owned
protected staging directory and conditional create-only transfer. Fresh DAV
folder and ancestor checks precede the upload. The normal transfer history,
cancellation and cleanup paths apply.
[Apple's native document camera](https://developer.apple.com/documentation/visionkit/vndocumentcameraviewcontroller)
supplies capture and page review. Actual camera behavior, native encoding
results, live upload and physical storage checks remain pending.

### Vault format

RaiunCore now reads the rclone crypt header shape and calculates checked block
lengths using the pinned OpenCloud Web and official rclone fixtures. A valid
shape provides no authentication or file access. The
[vault bridge](../VaultBridge/README.md) reuses the existing Desktop Rust codec
for password verification, verified session ownership and filename decoding.
Seven offline Linux tests, strict Clippy and a linked C smoke test passed.
The isolated Apple check linked Swift against the codec for arm64 iPhone and
both Simulator architectures and ran a synthetic verified-session ownership
test on macOS. The ordinary browser still excludes encrypted locations.
Separate encrypted discovery uses an explicit Graph content type. A root
proof reader refreshes current account, Space and root identity before one
Depth 0 DAV request returns opaque proof bytes. The bridge must still verify
those bytes before providing any app session. App integration, content
decoding, encrypted browsing and vault mutations remain pending.

### Space membership

The read-only core refreshes Graph drive selection and verifies an explicit
project type and the captured root before requesting its permissions.
Only ordinary internal user and group grants enter the member list. Existing
roles and currently assignable roles/actions are separate values. Native
presentation, membership changes and current-source tests remain pending.

### Ordinary text documents

Files opens an editor for supported ordinary UTF-8 documents up to 256 KiB.
A conditional current-file read validates the ETag and byte count. The codec
preserves the leading UTF-8 BOM and existing newlines and compares the encoded
bytes to detect changes. Local drafts are protected, scoped to the exact
account/item identity and updated atomically. The editor asks before using a
draft whose original revision differs from the current server revision.
Saving prepares an account-owned upload with the original or explicitly
adopted ETag as the replacement condition. Only the acknowledged transfer
can remove the exact submitted draft revision. Native and live acceptance
remain pending.

## Removal and recovery

Account removal first blocks new work, cancels and awaits account tasks, then stores a durable removal tombstone before deleting credentials and per-account offline, picker, preview, text-draft, favorites, recents and transfer data. Recovery replays pending removals before account access; failure blocks account use until recovery succeeds. Startup cleanup is scoped to Raiun-owned files and validated receipts. A server mutation already accepted cannot be undone by local cancellation or cleanup.

## Acceptance stages

1. Resolve the recorded UI and accessibility failures in the exact current candidate. Combined core/controller passes do not complete UI acceptance. The current SE unsigned archive passed inspection; signed phone preparation and physical provider acceptance remain separate gates.
2. Test WebFinger/AppAuth callback, issuer separation, refresh, cancellation and Keychain recovery against a controlled identity provider and OpenCloud server. Exercise browse, search, favorites, preview/recents, public links, upload, download, copy/move and account removal with dedicated synthetic data.
3. Complete physical iPhone/iPad checks for protected-data locking, picker access, transfer cancellation/relaunch, QuickLook dismissal/cleanup, accessibility and real server behavior. Record device, OS, build identity and result. No physical or live acceptance is implied by simulator/hosted tests.
4. Evaluate background transfers, Files integration, backup and vaults as separate product stages with explicit lifecycle and threat boundaries. Current transfers are foreground-only; do not promise a persistent iOS worker or automatic resume.

See [platform support](PLATFORM-SUPPORT.md) for Apple review, background scheduling, signing and submission requirements. See [development limits](dev-limits.md) for Debug-only fixtures and unfinished capabilities.
