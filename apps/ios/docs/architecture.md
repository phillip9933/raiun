# iOS architecture

## Current status

Current implementation and feature scope are summarized in [feature parity](PARITY.md). The source includes native account browsing and authentication, account-wide search, favorites, recents, ordinary file preview, foreground upload/download and public-link actions. These are partial product features, not a feature-complete client. Live identity-provider/server behavior and physical-device acceptance remain pending.

[PARITY.md](PARITY.md) is the source for current native results, failed checks and pending candidates. It separates core and hosted tests from native UI, live-server and physical-device acceptance. UI and accessibility findings remain open. The latest local parity changes still need a fresh native build and acceptance. Historical feature-specific results below retain their source identifiers.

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
| File lifecycle | `App/FileLibrary.swift`, `App/ActiveTransferContinuation.swift`, `App/UploadPickerCopies.swift`, `App/LocalPreviewPresenter.swift` | Foreground transfer admission, limited picker upload continuation, offline catalog and private file lifetimes. |
| Shared with me | `App/ReceivedSharesView.swift`, `Sources/RaiunCore/ReceivedSharesClient.swift` | Account-scoped Graph inventory and read-only listing of verified received folders. Opening a child checks current access, the original root, the ancestor collections and the child in its current parent. Rows and folder handles stay in memory. |
| Shared Swift contracts | `Sources/RaiunCore/` | OpenCloud protocols, transport and URL policy; transfer staging; search, favorites, recents, sharing and storage contracts. |
| Test targets | `Tests/RaiunCoreTests/`, `AppTests/`, `UITests/` | Protocol, persistence, app lifecycle and native interaction checks. CI execution status is recorded in PARITY.md. |

`RaiunCore` shares Swift contracts within iOS. Android remains an independent Kotlin/Compose app; iOS changes do not require an Android runtime refactor.

## Identity and network boundaries

- Browser discovery prefers the advertised client ID, then an explicitly configured ID. If neither is available, the public client can register with the verified provider using the app redirect, supported grants and no client secret. A login attempt can reuse a successful registration only for the same server, issuer and endpoints. A failed registration does not authorize retrying with credentials.
- Received files require a fresh share and ordinary path proof, exact resource identity, version and length. Unavailable parent metadata prevents a direct read. Folder uploads use fresh write permission, a generated name, one conditional request and verification. These actions stay unavailable with nonstandard connection settings.
- Offline folder review has a ceiling of 10,000 entries, 128 child directories and 32 levels. Each download commits against either an expected saved record or expected absence. Previous valid copies survive a failed refresh. A later review reconstructs progress from the protected per-account catalog.
- A resumed ordinary draft uses its stored revision, path, server version, encoding and previous upload reference. Saving a local revision does not replace the original cloud file. A checkpoint from an interrupted edit can be recovered as a separate new draft.
- For an explicitly confirmed vault export, the source is authenticated in an unlinked protected spool. A bounded memory upload avoids naming that plaintext in the ordinary sync staging directory. Both directions cap individual copies at 16 MiB. A manual recovery copy in two-way sync reserves its attempt before the write. An uncertain attempt never enables a second automatic upload.

- Each account binds its server URL, identity and credential. OpenCloud requests use the selected account's Basic credential or Bearer token. A saved OAuth archive binds the account, server, issuer, client, and endpoints. Reading a valid access token checks the saved account and the App Lock admission without changing the archive. Before renewal can rotate credentials, Raiun replaces the Keychain archive with an invalid marker. After renewal, Raiun saves the replacement archive before it returns the access token. When a renewal leaves the marker in Keychain, Raiun asks the user to sign in again. The app accepts its registered `app.raiun.ios:/oauth` callback only through the active coordinator.
- Metadata and credential storage stay separate. Account metadata and local indexes use atomic, complete-file-protected Application Support writes; the app data root is excluded from device backup. App passwords and OAuth archives use non-synchronizing, `WhenUnlockedThisDeviceOnly` Keychain entries. Do not log tokens, passwords or response bodies.
- Account colors use separate protected preference files in the app data root. A color change leaves the account ID and connection data intact. Account removal deletes the color preference with the other local account data.
- `URLSessionTransport` uses ephemeral sessions without cookies, credential storage, disk cache or redirects. `EndpointPolicy` binds Graph and DAV requests to the account server and expected API and Space paths. OIDC issuer discovery may identify a different HTTPS origin, but the issuer is checked and kept distinct from the OpenCloud resource server.
- The optional client certificate test imports one selected PKCS#12 identity into memory and sends one HEAD to the exact account server over the system-trusted direct route. It rejects redirects and uses a separate ephemeral session. A separate choice enables the identity for canonical Graph Space and ordinary folder listings, single-file previews and downloads from Files. These requests reject redirects and verify the expected origin. Locking or changing accounts revokes the in-memory identity. Cellular access for these reads is a persistent preference across accounts. Other transfers, OAuth and sign-in use their ordinary transports. By default iOS uses system DNS. For the current sign-in a user can test a private IPv4 address on one selected Wi-Fi network. This requires precise location authorization to read the network name. Supported reads use a loopback HTTPS tunnel to that address while preserving the public hostname, TLS trust, port and path. A mismatch or unavailable Wi-Fi name before dispatch uses the ordinary server address. A separate route-bound opt-in covers ordinary Files picker uploads, folder creation, rename, move, copy and single-file deletion. Preflight and write use the same route. A failed routed request is never replayed via the public route. Unconfirmed writes require a refresh. Folder deletion, sign-in, vault, backup, sync, scanner, inbox and draft publication keep their existing routes. Selected reads can pair the Wi-Fi address with a client identity. The tunnel preserves the canonical TLS name and requires the server to request the identity. No write opt-in applies to the pair. [Apple memory-only import](https://developer.apple.com/documentation/security/ksecimporttomemoryonly)
- Actions recheck account, item and navigation context around asynchronous work. Destructive and sharing actions use fresh resource identity and strong ETags where supported. After-send cancellation may leave server state changed; uncertain mutations are not automatically retried.
- Ordinary grant edits submit only a permission mask for a proved direct user
  or group on the selected item. The app checks admission from the scene that
  opened the edit. The response and a refreshed share list must confirm the
  account, grant and exact mask. Guest permissions use a separate flow.
- Ordinary-file transfer, preview and mutation paths refuse vault boundaries. The separately linked vault browser admits encrypted access under its own lifecycle.

## OpenCloud apps

`OpenCloudAppsView` starts in the signed-in drawer or sidebar. `OpenCloudWebApps` maps the server’s enabled `external_apps` IDs to known routes and file extensions. `WebExtensionConfigurationClient` fetches public `config.json` (256 KiB) and, for Document Workflow, `_workflow/api/healthz` (8 KiB). Both requests stay under the selected HTTPS installation, omit credentials and reject redirects. The companion check only reports service readiness. It cannot confirm an Inbox, start processing or configure a workspace.

`CompanionNotesSession` scopes the advertised Notes service to one foreground scene, sign-in, lock admission and connection revision. `CompanionNotesClient` uses `index.php/apps/notes/api/v1/notes` on the selected HTTPS installation. The list excludes content and admits up to 1,000 notes. The editor limits Markdown text to 256 KiB and accepts a single category when saving. A confirmed copy uses a fresh random title suffix and a collection POST. This reduces collision risk on servers without atomic create. A separate GET must confirm the title, category and exact contents. Before the POST, the app writes a protected, backup-excluded receipt with the proposed title, an attempt ID, the sign-in binding and a salted digest of the title, category and exact UTF-8 bytes. It stores no note text or category in the receipt. **Check save** survives closure, backgrounding and relaunch. A new admitted scene uses read-only GET requests to find one exact title and confirm its contents against the receipt. Missing, duplicate, partial or mismatched results keep the receipt and block a new note. Verified completion or account removal clears it. Ordinary `.ocnote` files still use the file editors.

The web extension action in `ServerDocumentAppsView` is independent of MIME provider choices. After confirmation, `ServerWebFileAction` revalidates the selected ordinary file and opens its private permanent link in the browser. OpenCloud Web can show the containing folder. No web extension scripts run in Raiun. The existing server-provider grant flow remains separate.

`ServerDrawingPreview` requests an optional server thumbnail on demand. It checks ordinary ancestors and verifies the file path, identity, strong version and length around a scoped thumbnail request. The renderer controls cache freshness. Preview accepts only a PNG or JPEG up to 2 MiB and 512 pixels per edge. It does not download the source drawing as a fallback. Account, scene, lock or connection changes invalidate pending results.

`NativeFolderTools` returns a scoped request to Files. The current folder, sign-in and scene must still match before starting a note, filtering files or opening duplicate checks. `WorkflowFolderBinding` records explicit, account-specific Inbox and Documents choices in the device Keychain. A fresh Space and folder check validates each path. `WorkflowScanUpload` addresses the confirmed Inbox by ID and verifies readback for both single-file and batch scans. A concurrent server move can still cause an uncertain outcome.

**Processing & review** shows the account and folders before **Connect**. `WorkflowProcessingSession` binds one foreground review to the current scene, sign-in, companion instance and saved folders. `WorkflowProcessingClient` uses the selected HTTPS origin for authenticated identity and Workflow calls. It checks public discovery first. The existing scoped folder reader checks ordinary paths and live source versions. The client requests current Inbox activity and a bounded active job list, then reads review details on demand. The local review ends on dismissal or loss of access.

For a manual filing plan, `WorkflowReviewDigest` follows the companion’s canonical approval format. The client checks the current source, policy and destination before approval and again before moving. Rejection also requires a fresh source. An uncertain write requires a fresh check. Explicit reconciliation queries the existing decision without reissuing the move. Server checks cannot atomically bind the parent folder ID through filing. A concurrent replacement can still require inspection in Files and Activity.

`NativeFilePreviewView` requests a bounded read only after user confirmation. `OrdinaryFileCopyReader` checks the parent, identity and version around the download. The view discards the result on loss of scene access. Preview readers never run extension scripts. An explicit archive export reads the same version again, checks the selected member and publishes a single regular file to a user-selected Files folder without replacing a destination. Archive limits apply to the gzip stream before and after inflation. Plain and compressed Draw.io files use the first page only, with the shared drawing canvas. Form filtering preserves question order and original numbering.

`PublicFormResponseSession` admits pasted public links only for the active HTTPS origin. It uses an independent anonymous transport and binds review to the current scene, account and app unlock. `PublicFormsClient` rechecks the public form before sending, accepts only a matching receipt and never automatically retries a submission. The author file cannot supply a destination.

## App Lock integration candidate

The tested focused App Lock source at `34765d9` is being integrated into PR99
`719b9e2`. Its policy, protected settings, native device authentication,
origin-bound settings transactions and native scene privacy/lifetime owner are
retained. A valid disabled policy preserves ordinary lifecycle/OAuth behavior;
unreadable settings remain sealed. Settings now submits an explicit change
through the current UIKit scene host and native device authentication. The
controller remains the only owner of admission and persistence. Focused SE,
hosted and unsigned results cover the earlier focused source. The combined
screens and physical authentication still require acceptance.

A single controller revokes admission before Store/Library publication, drains
registered requests and account tasks, then validates protected preparation
before exposing a fresh epoch. This includes foreground folder backup and
the in-flight guest, notification and permanent-delete actions. Native
per-scene cover and exact owned-modal
retirement remain required. After the drain, preparation retries a failed
preview cleanup using its retained file ownership and checks admission again.
If cleanup still fails, protected content stays blocked. The retiring host
keeps every captured modal until it detaches. A bounded retry can request
dismissal again while a modal remains attached. A timer cannot acknowledge
a missing completion after the modal disappears. Account colors
now use the same masked projection and protected preparation as account metadata.
Color removal precedes the account-removal receipt. Private cosmetic read errors
retain the existing readable warning rather than substituting policy defaults.

PR99 Scan/text generated uploads retain their existing media/type/conditional
write behavior. Their file/data enqueue paths share the same captured lock
admission, cancellation, progress and terminal history; an old epoch cannot invoke
an acknowledgement that clears a text draft. Text/Activity, notifications,
version history and Trash targets inherit current account/Space/root/generation
checks through Search context and centralized credential/request admission.
Their existing scene-loss clearing remains; native retirement disposes their
old presentation graph before replacement. New integration cases cover these
captured scopes and generated upload refusal/drain; they have not run.

When enabled, file actions use the focused in-root compact list/grid panel and
its exact permit-bound target. The complete PR99 action list remains available,
including text editing, Activity and version history. When App Lock is off, the visible
Actions button opens a scrollable native sheet. Context menus remain available. Main binary
inspection unions the lock fixture/observer Debug-positive and Release-negative
markers; isolated workflows/runners are not imported. Combined compiler,
hosted/native, strict audits, unsigned Release and physical checks remain pending.

## Files, transfers and previews

Ordinary download is foreground-only. It sends `If-Match` with identity encoding, refuses redirects, validates status, ETag and expected byte count, and streams to an exclusive protected staging file. It publishes without replacing an existing file only after validation. Offline catalog metadata and opaque file names are account-scoped, protected and backup-excluded. Removing an Offline item deletes the local copy only. Upload uses a protected private stage and fresh item/folder context; a user-picked file is copied into an app-owned location with a protected receipt and file-identity checks. The foreground uploader uses conditional requests and bounded responses, refuses redirects and does not retry automatically. Create-only upload also does a HEAD preflight before conditional PUT; the preflight alone is not atomic. Transfer history records state and resource metadata, not credentials. Interrupted work is marked interrupted, not resumed.

The Upload sheet checks the ordinary folder and filename before it starts
a picker transfer. A validated occupied HEAD result can offer one numbered
name. The same account, folder, active scene and unchanged private picker copy
must still be available when the user selects **Keep Both**. The sheet checks
the chosen name before it stages the upload. The transfer also checks the name
before its conditional PUT. The sheet releases its copy if the user cancels
or leaves the active scene during review. A conflict in transfer history has
no source copy to reuse. An uncertain upload result cannot open this choice.
Protection against a file created between the last check and the PUT depends
on the server enforcing the conditional request through final creation.
OpenCloud 9.0 does not carry this request condition through every storage step.

Picker uploads prepare their protected copy and check the destination without
a background assertion. The native adapter rechecks the originating scene,
protected data, account and destination on the main actor before it submits the
PUT. When App Lock is off, submitted picker uploads share one UIKit assertion.
iOS can grant a short period to finish the active request. Expiration cancels
the associated transfers and ends the assertion synchronously. App Lock sealing
and protected-data loss still revoke admission and cancel transfers.
Account removal and account-list refresh revoke each affected task’s share
of background time and progress before history removal or asynchronous
cleanup. Other accounts keep their active transfers. If the
server result is uncertain, Transfers retains the existing instruction to check
the destination. The assertion adds no storage or credential access. New work,
automatic restart and separate background sessions are outside this path.

**Cancel upload conflicts** uses the account's protected transfer history. It
captures the IDs of finished uploads with a confirmed occupied destination from
the create-only HEAD check. Confirmation rechecks the active scene, selected
account, App Lock admission, transfer state and local recovery. One atomic
write marks the captured conflicts as cancelled before the UI shows the change.
These records stay in history until **Clear finished history**. The action sends no
requests and leaves files, active transfers and uncertain uploads in place.

Folder backup saves a Files directory grant and settings in the account's
protected, backup-excluded data. Review enumerates bounded relative paths and
applies exclusions and optional date grouping. A separate confirmation starts
one foreground run. Each file is read while its renewed grant and coordinated
provider access are held. Descriptor-relative opens refuse symlinks, and staging
checks source identity, size and modification date. The destination must still
be an ordinary Space in fresh Graph and DAV metadata. The run creates missing
ordinary folders and sends files one at a time using the existing protected
create-only upload and Transfers state. Existing destinations are reported
separately. Closing the screen or leaving the active scene requests cancellation
and the app retains ownership until the actual work settles. A stopped run can
leave earlier files or folders on the server. This source requires Swift,
provider, live-server and device validation.

#### Scheduled one-way backups

A saved check-only preference grants no upload permission. An independent opt-in
allows up to eight uploads in a pass. A launch with an active owner scene can
check every 15 minutes. iOS may offer a background refresh to a previously
admitted session with App Lock off and protected data available. Cold launches,
locked devices and expired tasks cannot start new work. iOS decides delivery.
Full Photos access is required for automatic camera checks. The foreground and
background budgets are 120 and 25 seconds. These limits do not promise that a
large transfer can finish within a pass.

A protected deadline belongs to the exact account and backup consent. A
claim reserves a two-minute interruption delay. A background run requests
the earliest eligible wake across saved sources before it starts provider
or network work. Completion stores the next 15-minute deadline and updates
that request. If a replacement fails, a previously accepted wake for this
session stays eligible. A cold wake grants no access. An admitted foreground
can catch up. The scheduled Photos index includes at most 20,000 local
identifiers in the saved scope. A digest cursor advances across up to eight
assets and eight original resources per pass, keeping the resources of a
Live Photo together in the plan. A completed page wraps at the end. Revoked
access or an expired task leaves the cursor alone. Per-resource receipts
still govern replay after a restart, library change or cursor wrap.

The scheduler checks the saved source and destination, sync overlap, active
account, admission, network policy and existing directory chain. Only the
separate **Create missing backup folders** switch permits creating an ordinary
directory below the selected destination. It defaults to off for both new and
existing backups. Changing it retires the old upload approval. A pass may create
up to eight directories, one level at a time.

Before a conditional MKCOL, Raiun reserves the path in a protected account
journal independent of the schedule. The server cannot guarantee that the
parent stays the same during creation. Raiun checks the parent chain, requires
a new empty ordinary child, then records the verified parent and child IDs as
a digest. It walks the path again before continuing and checks the chain again
after staging the file. An uncertain creation, missing verified path or changed
identity blocks that branch for review, even after the switch is turned off
and on. This permission never applies to a missing destination root, encrypted
backup or two-way sync.

The random UUID suffix goes before the extension.
The original filename remains visible in Transfers. The client checks a complete
parent listing without disclosing the proposed name, stages and rereads the
source, and requires a conditional PUT, HTTP 201, strong ETag and a matching
conditional download digest. Random names reduce accidental collisions. They
cannot force atomic overwrite protection on the server.

Before sending the body Raiun creates and flushes an exclusive reservation in
private protected storage. Disabling and re-enabling the schedule does not
clear it. Changed or unconfirmed sources need review. A later pass can continue
with other files. Account removal clears the receipts. This does not alter
two-way sync or authorize new automatic cloud names there.

An incoming Share handoff holds one ordinary file in an opaque, protected
envelope under a dedicated App Group directory. A provider name without a dot
can regain a common document or media suffix when the temporary file extension
matches the requested content type exactly. The original and completed names
must both pass the same filename checks.

The app reads metadata only while the user reviews a current ordinary
destination. Each page inspects at most 128 directory entries, including
partial and claimed files. **Next page** continues the open directory stream.
**Refresh** starts a new review. A page can skip unreadable or oversized
entries with a warning. Skipped items stay untouched for recovery. The app
still rejects a changed root, a directory read failure or cancellation.
Concurrent publications can require a refresh. Confirmation claims the
exact envelope. The foreground queue publishes its protected account copy
before retiring the handoff, then uses the usual create-only upload. Interrupted
claims stay quarantined. The Xcode host embeds the Share extension, and both
targets declare its dedicated App Group. GitHub checks the compiled extension
identity, activation and privacy manifest. App Group provisioning and physical
acceptance remain pending.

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

Account-wide search parses server results as non-actionable locators, then hydrates ordinary items and breadcrumbs from a fresh root traversal before exposing actions. Search input/history are not persisted. Favorites inventory uses a complete validated server listing and protected per-account cache; add/remove actions are explicit and refreshed after mutation. The server action is not atomic with the client's local view, so a failed refresh preserves stale state and blocks further actions. Public-link inspection/create/copy/revoke is connected in source with fresh item checks and route-specific transports. A copied URL is transient and written to the local-only clipboard only after a final account check. Internal recipient search, explicit grants with view and download required and checked direct-share revocation are connected in source. The controller keeps query/selection epochs in memory, holds busy state until cancelled work settles and requires complete refreshed records after acknowledgements or uncertain outcomes. The create form captures its permission mask at submission. The controller and client check the mask for the item type, and the refreshed ordinary grant must match it exactly. Public-link and internal-share operations share admission checks. Its 19 hosted account/controller cases passed per completed configuration at 98009d5; live acceptance remains pending. Permission changes to existing ordinary grants and guest invitation management remain gaps in iOS. The Android baseline supports sender-only guest invitations; recipients use the server web client.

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
authority. Cancel, store publication and scene loss discard the target.
Selection consumes the target. After the Actions sheet closes, the app checks
the target again before running the action.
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
**Restore version** can submit verified nonempty historical contents as a
new current file revision. A fresh conditional read of the selected history
entry supplies the exact staged bytes. The app rechecks current content,
uses a single conditional resource-ID PUT and checks the current path, ID,
version and readback digest. A lost response leaves the outcome uncertain.
Local drafts and offline records stay independent. An intervening move
of the same resource can still race the final check.

Preview requires a captured unique revision with a
strong ETag and known length within the existing 100 MiB temporary-preview cap.
The captured listing, account/Space/root/item/folder and browser generation must
remain current. A one-shot Browser handoff starts only from the history sheet's
`onDismiss`, rechecks active scene/scope, and revokes on store publication or
inactivity. Fresh inventory and HEAD admission produce the conditional revision
GET; the existing downloader independently validates response ETag, identity
encoding, range and exact body length. Unsupported/mismatched HEAD metadata stays
fail-closed; server condition forwarding and historical content availability
remain live compatibility limits.

A separate **Save as local draft** action accepts ordinary text and Markdown
revisions up to 256 KiB. It checks the current folder, item, historical
URL, strong ETag and byte count. The local draft preserves UTF-8 byte order
marks and line endings. It has no permission to overwrite the live file.

The existing OnlinePreviewModel, account-task registry, PreviewFiles and native
presenter retain protected temporary bytes until actual Quick Look dismissal.
Historical metadata uses the source filename with the selected ETag/length; it
never installs a historical URL into Files. No Offline, transfer-history or
Recents entry is created. Failed cleanup keeps the exact lease and existing
retry barrier. Ordinary preview behavior is unchanged; an obsolete handoff can
cancel only its exact target ticket. Sample metadata fixtures cannot enter the
content route or acquire bytes. Five new hosted boundary/lifetime cases are
prepared but not executed. Native presentation, accessibility, physical/live
acceptance and single-item permanent deletion validation remain pending.
The reviewed OpenCloud 9 version COPY handler supplies neither an expected
live ETag nor a conditional promotion operation. The trash MOVE handler's
`Overwrite: F` check happens before the storage move. The POSIX backend can
replace a late destination, and the decomposed backend does not offer a public
commit-time source/destination identity contract. Version promotion and
restoration under the original filename therefore remain disabled.

For a single eligible trash file the app offers a random suffix in its
existing original folder. A complete inventory and current ordinary Space
and ancestor checks must agree before review and before one conditional MOVE.
The original leaf must stay absent or retain the same identity and version.
Missing vault markers leave encryption status unknown. The restore path
never downloads or opens the file. It refuses known vault paths, folders,
unclear names and incomplete metadata. The filename and residual concurrent
writer risk are shown before confirmation. Success requires the new identity,
strong ETag, exact destination and size, and removal from a fresh bin listing.
Restore and permanent deletion share an account and Space refresh barrier.

Reva can return an empty 404 property named `ocrclone:integrity-id` with no
namespace declaration. For that exact trash response header the client
supplies the missing prefix binding and requires this property to remain
empty and unsupported. Parser errors, including trailing documents, reject
the inventory.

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
the result. Mark as read and Mark all read confirm an exact snapshot of
dismissible IDs. The service checks those IDs against a fresh inbox and sends
one authenticated DELETE containing only the selected IDs. The global
deprovision notice stays visible. Acknowledgement triggers a refreshed read in
the original active presentation. An uncertain request requires an explicit
refresh, and no dismissal request is automatically repeated. Share notices can
open Shared with me for the same active account. Push notifications and
scheduled polling remain pending.

### Share an ordinary file copy

Files actions can prepare an ordinary file up to 16 MiB for the system share
sheet when App Lock is off. The reader checks the current account, Space,
item, strong version and exact response length before returning the bytes.
The originating window supplies a named attachment through NSItemProvider.
Raiun holds the copy in memory and revokes future reads when ownership ends.
A recipient can keep bytes it has already received. iPhone and iPad share
sheet behavior, target filename and live-server acceptance remain pending.

### File opening preference

The Settings page stores independent opt-in choices for text, PDF and image
filename extensions. Preview is the default. An opted-in tap opens an in-app
choice with Preview and Share a copy. The share choice is available only when
the existing App Lock-off ordinary-copy admission succeeds. The choice sheet
closes before the system share sheet can open; it does not set a system default
or send bytes until the user selects Share a copy. Unknown extensions and
files that fail the existing copy eligibility check keep the Preview path.
Encrypted boundaries do not use the choice flow. This uses the existing
in-memory copy reader and share provider; it adds no file staging or second
network path. Automated classification tests cover supported extensions.
Native layout, preference persistence and share-sheet acceptance remain
pending.

### Editing an existing ordinary OpenCloud Note

The ordinary Notes viewer reads the exact file with a strong ETag and a
256 KiB limit. After the initial snapshot, the editor saves each valid
bounded snapshot it receives while its scene and account remain admitted.
The draft store writes it atomically in the private Library, with complete
iOS file protection and exclusion from backups. The record retains the
ordinary Space root, item, original URL, base version and draft revision.
The editor retains the original bytes when initial normalization is the only
difference. A competing revision cannot overwrite the saved draft.

Inactivity closes the editor and revokes access. After unlocking and reading
the current file, a fresh editor can load its last protected checkpoint. If
a write failed, the temporary scene recovery can retain the last valid change
through brief inactivity. The app clears this memory copy on background,
lock, account change or scene removal. Pending composition and snapshots in
transit may be lost. The editor shows failed checkpoint writes.
An older draft opens in a separate read-only renderer. Its contents cannot
be applied to the newly loaded cloud version from this comparison.

Save checks the original ordinary item and ancestors and submits one
conditional PUT. It then resolves the same resource at the same path and
downloads the new strong version to verify its length and bytes. Only a
verified write can clear the submitted draft revision. The draft and exact
transfer stay available after an uncertain result. Reopen the note for a
fresh version check before another save.

Save as creates a separate ordinary draft in the selected folder. The editor
verifies the source again before preparing the copy and keeps its draft.
The upload verifies the chosen folder and uses a create-only request. It
checks the resulting file with a separate version-bound read. An uncertain
send uses the same destination check as other saved drafts. Native and live
acceptance remain pending.

Quick note can start offline from the last positively verified Personal
root. The app stores the account and root identity in a protected,
backup-excluded cache after its authenticated Graph and ordinary DAV checks.
Account removal clears the cache. A current listing that no longer identifies
the same Personal root invalidates it. The cached origin grants no access to
a file or upload destination. Filing still checks the current ordinary folder
and its permissions. With no verified Personal origin, Quick note cannot
start while disconnected.

### Send draft

The ordinary editor seals the current UTF-8 text or validated note snapshot
in the Android v1 envelope. It binds the code to the account’s server and
Personal drive. The review carries a single-use reservation. It checks the
source folder, scene, account and any saved draft revision before sending.
The sender confirms separately before a create-only upload to a random
filename in Personal. The code is separate from the upload. Acknowledgement
triggers a fresh Personal check and an exact metadata read. Require a strong
ETag and a bounded conditional GET with matching bytes before showing the
code. Failed verification cannot repeat the write. A remote copy can remain
without a usable code. Import creates a new unpublished ordinary draft.
Vault content stays outside this path.

A saved package retains the Personal root that was current at download.
Offline import requires a live scene and account admission, an exact record
before and after a bounded local read and a matching Personal root. The app
rechecks the origin after the read. When discovery has no result yet, the
captured origin can supply the root. A completed listing without a unique
Personal root or a sign-in requirement blocks this fallback. A legacy record
requires current discovery. A stored origin grants no permission to upload.

### Ordinary media thumbnails

The preview client uses the same DAV preview query as Android and limits the
response to 2 MiB. It accepts single-frame JPEG, PNG, HEIC and WebP previews up
to 512 pixels in either dimension. For GIF responses, it decodes only the first
frame and checks the canvas size and frame count. The request stays within the
admitted ordinary Space and uses a no-redirect, ephemeral transport.

Files shows the preview in both lists and Tiles. When the device has an eligible
saved JPEG, PNG, MP4 or MOV, it can generate an image from that exact saved
revision. Recents can display a saved image or video poster in lists and tiles
when one current history entry matches one ordinary Offline record. The
history entry never supplies a network path.

Cloud-only videos use a poster from the server when available. If the server
returns HTTP 425 while processing an upload, Files waits one second and
checks the active scene, account, folder and item again before repeating the
same bounded request once. Leaving the view cancels the wait.

For HTTP 204, 404, 415 or 501, a foreground browser tile can ask AVFoundation
for a poster from an ordinary cloud-only MP4 or MOV of up to 512 MiB. On an
unmetered connection outside Low Data Mode, Raiun checks the Space and
ordinary path, then requires exact HTTP 206 ranges with the resource ID,
strong ETag and length. The loader allows at most 24 reads of up to 256 KiB
each, bounded to 2 MiB in total. A small clip may fit entirely in those reads.
The ten-second timeout starts after credentials are available. Source bytes
stay in memory. Cancellation, a changed scene, unsupported response or budget
exhaustion leaves the glyph. Offline records and transfers stay unchanged.

### Account photo gallery

The drawer and sidebar show one sign-in’s browsed ordinary folders. The
in-memory index keeps at most 64 listings and 4,096 rows, including the
ancestor listings that establish each path. Replacing a directory invalidates
its descendants. A deep link cannot add an unproved branch. Switching
accounts retires the in-memory catalog and cancels any pending save.

The app keeps a protected, backup-excluded listing cache per sign-in under
Application Support. It stores ordinary media names, paths, IDs, media types,
modification dates, sizes and ETags plus the folder chain needed to check
each path. Hidden files and videos still follow the display switches when
browsing. The cache excludes vaults, permissions, unrelated files, media
content, camera dates and authorization decisions. It is limited to 4 MiB.
After live Space discovery, restore only entries with the same account,
server, Space root, ID and role. Rebuild the tree through the same ancestry
and alias checks as a fresh listing. A missing or unreadable file starts
an empty catalog. Source, selected Space IDs and the video switch live in a
separate protected preferences file. The account-removal journal removes
both files. An unreadable preference file leaves the source empty.

Showing a page requires fresh access to its folders. On refresh, check the
last visible parents before scanning local capture dates. Fetch each distinct
parent once and replace its catalog rows. If a change brings other parents
into view, allow one more round. A 403, 404 or 410 hides the affected
subtree for that browsing session and frees its slots for other verified
photos. Refresh retries the original catalog. Transient failures and
cancellation preserve the listings. Keep unverified items hidden. Recheck Space,
ordinary ancestry, parent ID, item ID, strong ETag and size before opening
Files. Settings, deactivation, account change and scene revocation retire
the previous page. No photo-library permission is needed.

Group the eligible catalog by camera day before selecting a 12-item window.
Use the local modification day when a date is unavailable, with undated
items last. Within each day sort by descending modification time, then
ascending Space and file IDs. Only an exact, current private download can
supply a camera day. The listing supplies the media type because saved
records omit MIME hints. JPEGs require the expected signature and size
and are limited to 32 MiB. Saved MP4 and MOV metadata uses the same
descriptor and byte limits as the poster, with a one-second timeout and
no frame generation. There is no cloud request for a capture date.

Keep sort dates and misses in memory across page turns. Invalidate them
on a change of source, account, catalog, offline inventory, calendar, time
zone or scene, or an explicit refresh. Parent refreshes can introduce new
versions, so sort again before authorizing any newly visible parents. Keep
unverified rows hidden when the bounded authorization rounds end.
The cloud video fallback uses the same network, byte-range and time limits
as Files.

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

### Permanent links

After confirmation, Raiun checks the selected ordinary item with a
depth-zero WebDAV request to its existing server. Only a verified server
link from that response can reach the clipboard. The account, scene,
folder and item must still be current. The clipboard entry is local to
this device and expires after five minutes. Copying creates no permission.

### Ordinary document scans

Files records the current account, Space, folder and DAV folder ID before it
opens Apple's document camera directly in the full-screen scan flow. The
completed camera scan stays in memory while the save form is open so the
user can change formats without taking the pictures again. Changing
formats clears the previous encoding before starting the next one. The
encoder redraws each page before export.
Select PDF for one document, JPEG for one page, or JPEG batch for up to 20
separate files. A JPEG batch has a 6 MiB limit for each file, a 32 MiB limit for
all files, and a 64 MP limit for all rendered pages. These files stay in memory
until the user reviews the ordered names and selects **Upload all**.

A brief inactive interval preserves the completed scan and name in memory.
If the user picked a different destination, the old choice expires and
upload requires a new selection. Backgrounding still discards the review.

The batch uses the ordinary protected, backup-excluded upload stage. It
submits one file at a time and waits for that transfer and its local cleanup.
The app checks the exact DAV folder ID and its ancestors before each transfer.
It uses a create-only request. These checks depend on server support for the
create condition and do not lock the folder. A revocable admission applies to
staging and the HEAD and PUT checks. Stop, scene deactivation, a browser
context change or App Lock stops the active transfer and clears unsent bytes.

A confirmed upload stays in the destination. If a PUT can have reached the
server, the result can be unknown. Check **Transfers** and the destination.
Only an explicit pre-submission failure can offer **Retry unsent pages**.
The view releases the camera capture at batch handoff. It can retain the
failed and subsequent encoded pages in memory, with their original names,
destination and admission. A retry repeats the folder and create-only checks.
Cancellation, uncertain writes, occupied names and pending local recovery
do not offer retry. The batch closes on loss of its context and has no
background or restart resume.
[Apple's native document camera](https://developer.apple.com/documentation/visionkit/vndocumentcameraviewcontroller)
supplies capture and page review. Native codec, camera, accessibility and live
server acceptance for JPEG batches remain pending.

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
Depth 0 DAV request returns opaque proof bytes. At the exact Space root,
Graph may omit the repeated opaque identifier that DAV returns. The client
checks the full match or the one exact repeated-root form. Subsequent
encrypted directory reads use the confirmed DAV identity. The linked build verifies
the proof before it opens an encrypted Space session. The encrypted Space
browser offers read-only navigation and bounded text preview.

### Project Space creation

From Files Locations, View and history opens Create Space for the current
account and window. The app checks the authenticated Graph subject and its
effective create permission when the sheet opens and before dispatch. The
reviewed name is the only field in the ordinary Graph create request.

The protected account journal records the attempt before the admitted request.
A valid server acknowledgement supplies the exact Space ID, root and Graph
subject. It is saved before authenticated readback. Readback only publishes
and clears the matching record after finding the exact project Space. A
lost response remains unconfirmed and the app never sends an automatic
second create. The user can review Locations and clear the local warning for
that one completed attempt. A request admitted before a lifecycle change
may still finish afterward. Account removal clears the protected local
record. Native and live-server verification are pending.
[OpenCloud v9.0.0 Graph handler](https://raw.githubusercontent.com/opencloud-eu/opencloud/v9.0.0/services/graph/pkg/service/v0/drives.go)

### Space membership

The core refreshes Graph drive selection and verifies the project type and
captured root before requesting its permissions. Only ordinary internal user
and group grants enter the member list. Existing roles and currently
assignable roles and actions are separate values. A role change captures one
direct grant and one listed role for confirmation. It checks the selected
account, project, grant, recipient and advertised update permission again
before submitting the role. The acknowledgement and a fresh membership list
must both match the new role. A lost response can leave the result uncertain.
Refresh the member list before offering a new change in that case. The
project-only native sheet owns account, App Lock and active scene checks.
Native role confirmation and live verification remain pending.

Add member requires the server's explicit create action and a supported role
with a distinct label. The app searches the same server's Graph directory for
an ordinary member or group. Review ties the exact directory identity and
role to the current project and scene. Before dispatch, the app refreshes
the project and its scoped permissions and revalidates the selected directory
identity. An existing grant for that identity blocks the invite. The operation
requires a matching response and a fresh membership list with the exact new
grant. When a request may have reached the server, refresh before trying again.
OpenCloud 9 creates share metadata and the storage grant in separate steps.
Native and live validation and removing members remain open.

### Folder backup

A profile binds a user-approved folder bookmark to the exact account and
server, an ordinary Space and a destination. The private Library stores
the bookmark with complete protection and an atomic revision. Account
removal cleans up that account's profiles. A scan resolves the permission
again, coordinates with Files and inventories a bounded set of file
metadata. It prunes excluded directories and skips aliases, symbolic links
and packages. The planner applies the Android exclusion syntax and date
folder rules, with explicit bounds on matching and relative paths.

The planner checks that each planned file has a distinct destination and
that a file and folder never share a planned path. The foreground run
rechecks the ordinary Space and folder scope before submitting each file.
Provider revocation and system scheduling remain pending.

One-way folder and camera backup share four initial policies. Saving never
starts a transfer. Each run requires a fresh review and confirmation.

- **All files** is the default for new and existing profiles. Eligible
  candidates go through the normal create-only upload checks.
- **New files only** records the current local inventory during setup.
  Folder profiles store SHA-256 digests of length-prefixed relative paths,
  including regular files outside the current filters. Edits and replacements
  at the same path stay excluded. A renamed path counts as new. A paused
  profile takes its snapshot at setup, even if first run much later.
- **Only upload missing files** checks the selected Space and folder and
  walks complete ordinary DAV listings down the actual planned path, including
  date folders. Any occupied final name is skipped regardless of content.
  Missing ancestors need proof of absence from a complete parent. Ambiguous
  aliases, denied or partial responses, changed IDs and vaults stop the check.
- **Skip identical files** uses that same path check. For matching lengths
  the client hashes a private local copy, streams a conditional server copy
  bound to the strong ETag, and reopens and hashes the original again before
  accepting a match. It checks the parent chain, resource ID and version again.
  Temporary copies are discarded between reads. Different contents or missing
  version metadata require a decision. An unverifiable read stops the run.

Checks happen after confirmation and before each upload is queued. Uploads
retain their independent create-only checks. The conflict prompt belongs to
the active review. **Skip this file** continues and **Cancel all conflicts**
stops all remaining work in this run. Earlier successes, manual transfers,
other profiles and cloud files are left alone. The backup record uses version
3 when a restricted policy is saved so older readers cannot silently expand
its scope. Versions 1 and 2 retain their historical defaults. The 2 MiB
atomic record limit applies across the account. Oversized settings fail
without replacing the last saved record.

New folder backup profiles default to **Unmetered network only**. Older
profiles keep their original connection behavior and can opt in. Editing
this setting invalidates any existing review. During a restricted run,
Raiun disables cellular and expensive interfaces on its server requests,
including Space discovery, destination checks, folder creation, upload
preflight, and the upload itself. The credential path can use an admitted
app password or unexpired saved OAuth token. If OAuth needs to renew, the
user can open Files over an unmetered connection before reviewing again.
This setting applies to Raiun's foreground folder backup traffic.

The Backup & sync root follows the current account and browser generation.
An inactive scene pauses editing and cancels foreground work. The local
setup form can return with the same admission and account. Any picker
choice that expired with its scene must be selected again before saving.
Backgrounding closes the form. Returning to the hub never starts a copy.

Starting a review saves one Boolean in the protected profile. If the app
closes before the review or backup completes, the reminder offers a new scan.
Each scan checks the current profile revision and renews Files access. A run
still requires a new review and explicit confirmation. An empty review,
a completed run while the screen is active, or dismissal of the reminder
clears the flag. The file list stays in memory.

[Apple's folder picker](https://developer.apple.com/documentation/uikit/providing-access-to-directories)

### Two-way sync

Each account can save 16 pairs in a separate protected, backup-excluded
record. Save checks the Files grant and the ordinary Personal or project
folder. It writes only the configuration. The app compares hashed path
prefixes against other pairs across accounts and checks cloud ancestry
within the same account and Space. Enabled backup grants are checked for
the current account. Backups check pair reservations on save, resume and run.
Different provider paths can still refer to the same storage.

The saved grant also includes a digest of the selected directory’s device
and inode. Each coordinated scan, read or create checks that identity on
the descriptor it uses. A replacement directory at the same path requires
a new pairing. Old development pairs with only path hashes cannot transfer.
An evicted iCloud placeholder reserves its visible filename.

A comparison covers one directory at a time. Selecting a matching subfolder
compares the exact same relative path under both grants. It creates no folders.
The path binds up to 64 individual names and 4,096 UTF-8 bytes to device
directory identities and cloud resource IDs. Each access walks from the
original grant, checks spelling and aliases, and refuses hidden, encrypted,
unavailable and replaced folders. DAV traversal requires complete parent
listings. Local traversal uses directory descriptors without following links.
Exclusive publication checks the chain again before and after rename.

An explicit read-only scan can summarize matching subfolders beneath the
reviewed folder. Each step uses the same ordinary child comparison, checks
the original account, scene and pair revision and observes the original
three-minute deadline. Repeated local or remote folder identities, a
changed path, an incomplete listing or a limit breach abort the summary.
The scan covers up to 256 descendants and 10,000 comparison rows including
the starting folder. A summary carries counts and the bound path. Opening
one requests a fresh comparison before any action can be reviewed.

A direct comparison or the read-only subfolder overview can offer a selection
of changes. The picker starts empty. It binds each choice to its exact
comparison, relative path, direction and observed versions. Up to eight
changes can total 128 MiB. A replacement counts the larger of the old and new
sizes. The review identifies cloud replacements and separate device copies.
The user selects **Review**, then **Apply changes**.

Before the first transfer, check all selected parents and their remaining
choices. Recheck each action again before transfer. The original deadline
applies through upload submission and exclusive device rename. Record only
verified results. Keep pending markers and completed receipts after an
interruption. Compare again before another action. Restores, unresolved
conflicts and uncertain copies need separate review.

**Review missing folders** offers up to eight folders under the same parent.
Check all source names and IDs before the first creation. Recheck each
proposal and the destination before creating an empty folder. Verify the
exact name, identity and emptiness after creation. Compare again before
reviewing any contents. An uncertain response leaves the folder in place
for inspection. A server-side parent replacement during MKCOL cannot be
prevented atomically by this client.

The protected sync record uses version 1 for basic root-only pairs, version 2
for nested history, version 3 for charging restrictions, and version 4 for
edit consent or an uncertain root edit. Version 5 covers subfolder consent
or an uncertain nested edit. The highest applicable version takes priority.
Up to 256 nested paths per pair can hold independent receipts, including pending downloads and sibling copies, within
the existing 4 MiB account limit. At the branch limit, additional paths
remain browsable but cannot offer transfers or new history. Existing paths
and the root remain usable. Reservations include known nested directory
identities across accounts, even when the visible provider paths differ.
An older app that understands version 1 alone cannot open version 2.

A complete comparison requires at most 10,000 distinct names. Fingerprinting
reads in chunks of at most 64 KiB, including files larger than 16 MiB. The old
16 MiB limit applies only to callers requesting a single in-memory Data value.
Deferred, hidden, encrypted and ambiguous entries cannot
prove absence. A single-use review expires after three minutes. The app
recompares before the confirmed copy and checks the scene, account, pair
revision, local folder and server identity again. Interruption revokes the
copy. Deletions never propagate.

Foreground transfers use a private, protected temporary file and incremental
SHA-256. Each stage requires free space for its exact expected length plus
16 MiB. The upload and its readback can coexist, and the destination provider
also needs space for a downloaded partial. Device publication rechecks the
bytes, parent and vacancy before exclusive rename. For each staged PUT,
Raiun rereads the private file in chunks of up to 64 KiB and checks SHA-256
against the sealed digest from the reviewed source. It rechecks authorization
and file identity after this pass. A mismatch stops the upload before PUT.
Conditional writes and server readback still apply because verification and
transfer are separate operations. A failed or ambiguous response leaves the
operation unverified.
Raiun removes only its own scratch files and never retries a PUT automatically.

**Automatic downloads** requires an explicit choice after comparing the root
of a saved pair. The app consumes the three-minute review and checks both
folders before saving the choice. Missing consent in an earlier record is off.
An active unlocked scene checks the current account's opted-in pairs on a
15-minute clock. Leaving the scene cancels the active work. Returning can
resume a due check. Quitting the app loses the clock, but keeps the preference.
**Allow background sync** separately binds an opt-in identifier to the pair.
A version 7 sync record carries that consent. Earlier records grant none.
The current process requests the next eligible pair before starting a pass.
A busy browser or backup keeps the pair due. A claimed pair advances its
deadline so another due pair can go next. An interrupted read alone does
not trigger a review warning. An unconfirmed write keeps its receipt.
An iOS refresh checks the account, lock state, schedule, pair and consent again.
It requires App Lock off and available protected data. Its 25-second budget
can end earlier on foreground return or OS cancellation. Pending operations
survive interruption and need review. The request grants no cold-start access. Automatic DAV requests exclude cellular,
expensive and constrained connections. An expired credential requiring renewal
stops this pass.

**Only while charging** is a separate per-pair preference confirmed with
automatic downloads. A due foreground pass waits if power is unavailable or
unknown. It accepts charging or full battery state, checks during admission,
cancels on loss of power and releases its battery observer when done.
Disabling automatic downloads also clears the charging preference.

A pass selects up to 32 transfers within 128 MiB across the pair.
A file larger than that can run alone. For a device edit, the budget uses
the larger of the local upload and the verified prior cloud length. A missing
cloud length requires review. A length change invalidates a stable edit sample
even if the ID and ETag still match. Each selected name requires a
fresh comparison of its parent before transfer. The default scope covers new
cloud files in the paired root. **Include matching subfolders** is a separate
choice. It covers existing ordinary directories with the same exact names on
both sides. The scheduler resolves the device and cloud identity of each
path before planning. A repeated directory identity, incomplete inventory
or expired comparison stops the scan before any transfer. A scan allows 256
descendants, 64 levels, 4,096 UTF-8 path bytes and 10,000 total rows. Before
each transfer, the app checks the full path again and writes the receipt in
that folder's history. Earlier downloads-only settings remain root-only.
Stop cancels a run. Turning off automation revokes future runs and clears the
pair's observation history. Existing download preferences never acquire edit
permission.

**Create missing folders on this device** requires a fresh comparison and
separate consent to check matching subfolders. Every proposed cloud folder
identity must be unique within the traversal. File copies take precedence.
Before each exclusive local creation, save the pending parent, name and
cloud identity in the pair. A matching post-check can clear that state
and record the new branch. An interrupted attempt suspends the pair until
the user inspects it, disables automation, compares and opts in again.
Contents always wait for a new pass.

**Sync edits** requires separate opt-in when confirming automation. Each
activation has a new random ID. For a nonempty device edit, two checks
between 60 seconds and 24 hours apart must agree on activation, exact path
and folder identities, device file identity, size, SHA-256, previous digest,
cloud resource ID and strong ETag. Only fingerprints and a monotonic timestamp are retained in
process memory between checks. Restarting requires two new observations.
The app checks the original cloud bytes, rereads the source, uses If-Match
for replacement, checks the server identity and readback, and verifies the
local file again before updating the shared baseline.

Native two-way sync supplies the verified stage as a single-use request
body stream. It rechecks admission and the stage before supplying the stream.
A request for a replacement stream or a nonzero offset fails the upload.
The existing conditional request and readback still determine success.
Ordinary one-way backup uses the standard file-backed upload.

When just the cloud version changed, the device original must still match
the verified baseline. Save the new version under a distinct name with
exclusive publication, retain the original and flag the pair for review.
The sibling cannot establish a common baseline. Deleting a saved sibling
does not authorize automatic restoration. Before an automatic replacement
or sibling publication, mark the original receipt as pending while keeping
its previous evidence. If completion is uncertain, skip that name until a
manual review verifies the bytes or finishes a reviewed transfer.

Unpaired device uploads stay manual because the server has no verified
atomic create guarantee. Cloud folder creation, restores, conflicts,
pending copies and deletions stay outside the automatic selection.

The selection uses comparison identity and row position. Copies follow
comparison order. A partial selection requires a new comparison to continue.
The selection and transfer paths both enforce the count and byte limits.

**Check for identical files** compares one reviewed page of up to eight
unresolved originals. A shared discovery listing precedes conditional reads.
Each file has a separate readback identity check and a fresh local read.
The entire reviewed page must still match the pair, relative path, revision,
deadline and both inventories before a single history update. Only equal
bytes establish a baseline. This operation leaves the copy time unchanged.

New uploads and replacements reread the reviewed device file after server
preflight and before PUT. No local or DAV check can atomically bind both
systems across the write. A new upload requires a fresh listing, HEAD 404,
one PUT with
`If-None-Match: *`, HTTP 201, a new listing and matching readback. Concurrent
creation still depends on end-to-end enforcement of the conditional PUT by
the deployment. The confirmation warns about simultaneous edits. A failed
verification cannot undo a write the server already accepted.

For an explicitly confirmed device edit, Raiun checks the cloud resource ID,
strong ETag and original bytes against the last verified receipt. It sends
one PUT with `If-Match` for that ETag. A new listing must show the same ID,
a changed strong ETag and the expected size. Only matching readback advances
the receipt. This depends on the server enforcing the condition and avoiding
ETag reuse across replacements. The ID checks before and after the PUT cannot
atomically bind it to a resource ID. An uncertain result requires a new
comparison. Raiun neither retries nor rolls back the write.

A download requires the reviewed resource ID and strong ETag. Raiun records
an incomplete download before creating the local file, uses exclusive rename
and checks the published bytes. Verified history stores the local SHA-256,
server ID and ETag. A missing device copy can be restored only by explicit
confirmation with the same remote version and the original SHA-256. The
old receipt stays valid throughout restoration. For a changed cloud file
or conflicting edits the user can save a versioned server copy beside the
original. Its separate receipt cannot authorize a replacement of either file.

### File checks

File checks keeps separate views for duplicates and text search. Downloaded
checks match account-scoped, versioned offline records to the current folder.
The optional subfolder scope uses the admitted browser catalog and follows
only proven ordinary descendants. The saved record and catalog revision must
stay current while reading each file. Hidden files follow the browser setting.
The persisted Gallery catalog retains media only. Other descendants can enter
a local check after browsing their folders in the current session.

Cloud duplicate checks use DAV metadata. The recursive choice verifies the
current Personal or project folder, then lists ordinary descendants within
the same Space. It checks identities, versions and paths again before
returning hints. It excludes hidden entries according to the browser setting
and never follows an encrypted boundary. Each scan is limited to 128 folders,
32 levels, 2,048 eligible files and 10,000 ordinary entries. The controller
stops on account or scene revocation. No check modifies files.

### Photo backup review

Files opens Camera backup for a current ordinary folder. Permission request,
date-range review and confirmed backup are separate user actions. A review
normally uses visible local-library metadata for up to 31 days, 500 assets and
16 resources per asset. Limited access uses the current Photos selection.
Original photo, video and both Live Photo components use their creation month
for destination planning. The review holds metadata in memory.

The user can save the date range and network preference per account in the
protected local backup record. The settings are available when the user opens Camera backup from the
same account, server, Space and folder. The binding uses the exact Space
and folder identifiers and URLs. The record contains a digest of this
destination, the dates, their time zone, media filter, initial policy and
network preference. **New files only** requires full Photos access and a
separately confirmed starting point. It saves SHA-256 digests of up to 10,000
eligible visible local Photos identifiers, scoped to the selected media type.
Manual review uses additions since that point, independent of capture date, and
refuses more than 500 new assets. This includes later imports of older photos.
Changing the media type requires a matching starting point. No raw Photos
identifiers, URLs, access status or review results are persisted. The user can remove the
settings from that folder. Saving settings for another folder replaces them.
Account removal clears the settings. Reopening a
saved setup still requires a new review with current Photos access and a
separate confirmation to start backup.

Camera backup keeps its previous network behavior until the user selects
**Unmetered network only**. Changing the selection requires a new review. The
confirmed choice constrains every Raiun server request in the run and requires
an admitted app password or an unexpired saved OAuth token. PhotoKit reads
local originals with network access disabled in either mode.

One retained foreground task verifies the account, Graph Space, ordinary DAV
destination and reviewed base item ID. Each source is re-resolved by exact
resource metadata and the reviewed creation and modification timestamps.
PhotoKit reads one original at a time with network access disabled. An
8 GiB per-file cap, protected staging and the create-only upload path bound
the operation. Cancellation revokes admission before upload submission and
retains cleanup ownership. A stopped run can leave created folders, completed
files or one component of a Live Photo. Native Photos, live-server and
physical acceptance and change tracking remain pending. See scheduled one-way backups above.

### Server document apps

The native Files action opens a scoped chooser for the server file. The
registry request uses the public endpoint. The grant requires a fresh app
selection and ordinary file checks, then the app hands one HTTPS address
to the system browser after explicit confirmation. The server controls
view/edit privileges. The address remains in memory for the handoff.
Failed or cancelled preparation requires another check before the next
explicit request. A browser may require the server's own sign-in. Native,
live editor and co-editing checks remain pending.

### Ordinary text documents

Files opens an editor for supported ordinary UTF-8 documents up to 256 KiB.
A conditional current-file read validates the ETag and byte count. The codec
preserves the leading UTF-8 BOM and existing newlines and compares the encoded
bytes to detect changes. Local drafts are protected, scoped to the exact
account/item identity and updated atomically. An older draft remains separate from the newer cloud
version. Both copies are available in a comparison. Save uses the captured
strong ETag as the replacement condition. Its exact transfer stays visible.
The app resolves the same item and checks the exact downloaded bytes before
removing the submitted revision. Drafts can point to the original folder
after a fresh ordinary resource lookup. An exact saved Markdown copy can
open read-only when the server cannot be reached. Native and live acceptance
remain pending.

For an existing ordinary `.txt` or `.md` file, Save as captures the text
shown in the editor and its encoding. It shows the original account, Space
and folder, and requires a different name. After confirmation, the app checks
the active scene and verifies the same ordinary folder. It stores the copy
as a separate protected draft and uses the same create-only upload and
attempt record as new text drafts. The source file and its draft have
independent save controls. The separate draft stays in Offline → Drafts for
recovery and can be removed there after the upload result is known.

Files → Add can start a plain-text or Markdown draft after the app verifies
its Personal or project Space, the exact folder and ordinary DAV ancestry.
Markdown drafts use the existing local preview and keep the typed UTF-8
source. The user can save either kind on this device and upload it to the
reviewed original folder. Markdown uses a separate typed record with a `.md`
filename. The upload uses the same create-only admission and saved review.
An explicit save stores the text locally. The Offline tab can reopen it for
the admitted account and scene while server discovery is unavailable.
Each record has a local ID, a revision and the original account, Space and
folder. The origin records where the draft began and carries no server access.
The store writes a versioned header and up to 256 KiB of UTF-8 text in one
protected file in the existing backup-excluded Library. Inventory reads
headers and file lengths for up to 128 entries per account. Opening a draft
also checks its text. The account removal journal clears both types of draft.

Ordinary new-file editors also write recovery checkpoints to a separate
account directory. The app seals these with AES-GCM using a device-only
Keychain key accessible while unlocked. Each checkpoint authenticates the
account, server and checkpoint identity. It includes the origin and, when
applicable, the saved revision and publication generation. Opening and
saving recheck the active scene, admission and checkpoint revision. An
outdated checkpoint can be reopened only as a separate draft. Neither
recovery nor manual local save starts an upload. App Lock still revokes
the editor. Pending WebKit input may not have reached the checkpoint.

An OpenCloud note draft uses the same protected directory and account removal
journal. An unmarked plain-text draft keeps its existing format. Note records have a
separate version with an explicit kind, and only the rich editor can load
or edit their bodies. Saving checks the draft revision and preserves the
stored bytes when the editor snapshot is unchanged. Offline → Drafts lists
both kinds for the active account.

Upload saved draft sends the reviewed, saved note revision to its original
ordinary folder. Raiun checks the folder and the exact draft again before
starting the create-only upload, then keeps the on-device draft. It records
the attempt in protected storage immediately before submission. A confirmed
acknowledgement clears the marker. If the result is uncertain, the marker
survives reopening and editing the draft. Check upload destination performs
an authenticated check of the previously reviewed filename and clears the
matching marker. Another upload needs a new confirmation.

For Save as on an existing OpenCloud note, `ExistingNoteCopyFolderPicker`
browses the source Space without changing Files selection. The picker checks
each folder's ordinary DAV ancestry and its exact identity. A selection is
valid only for the source editor and its current scene. Raiun records the
chosen folder as the origin of a separate draft and checks the folder before
the create-only upload. A reopened draft uses the recorded destination.

Saved ordinary plain-text drafts use the protected upload queue. The app
reviews the original account, Space, folder, draft revision and filename. It
verifies the ordinary folder again at upload. The queue sends a create-only
request for the saved bytes. An existing file keeps its contents.

The store records an attempt immediately before the request. It preserves the
original filename until a known upload or a separate destination check. The
user can check the destination without sending a write. An unresolved attempt
blocks a second upload and deletion of that draft. Existing note records keep
their format. A plain draft with no attempt needs no migration.

### OpenCloud Notes

Offline → Open local note uses the native one-document picker. The caller
holds only a pending grant while the picker dismisses. An active, admitted
scene then reads a bounded UTF-8 `.ocnote` through coordinated File Provider
access. The read closes its source and grant before the app presents the note.
The source stays unchanged. The local viewer needs no cloud credential.

The native viewer verifies and loads the byte-identical Android 1.7.1 Notes
assets through a fixed custom WebKit scheme. The nonpersistent WebView permits
one owned navigation and opens read-only by default. The asset handler,
content rules and page policy restrict navigation and other resources. App
Lock, scene changes and dismissal revoke the request and close the viewer.
The **Edit** action starts a new admitted WebKit session. Formatting uses a
fixed command list. Save a copy requests a bounded snapshot and compares it
with the initial editor snapshot to preserve unchanged input bytes.

To save a copy, the user chooses a new name and a folder in Files. The app
creates an owner-only stage and publishes with an exclusive same-directory
link. An occupied destination or a provider that rejects exclusive
publication prevents the copy.
The app verifies the resulting file before reporting success and does not
automatically repeat an uncertain publish. Provider behavior still requires
physical verification.

From an ordinary project or Personal folder, tapping an existing `.ocnote`
uses the same read-only viewer. Raiun verifies the exact browsing account,
file, owner scene, current server identity, strong ETag and bounded response
before handing bytes to WebKit. Cloud bytes stay in memory for the admitted
viewer. Edit note opens the version-checked editor. Uploading a saved note
draft can create an ordinary server file.

## Removal and recovery

Account removal first blocks new work, cancels and awaits account tasks, then stores a durable removal tombstone before deleting credentials and per-account offline, picker, preview, text-draft, favorites, recents and transfer data. Recovery replays pending removals before account access; failure blocks account use until recovery succeeds. Startup cleanup is scoped to Raiun-owned files and validated receipts. A server mutation already accepted cannot be undone by local cancellation or cleanup.

## Acceptance stages

1. Resolve the recorded UI and accessibility failures in the exact current candidate. Combined core/controller passes do not complete UI acceptance. The current SE unsigned archive passed inspection; signed phone preparation and physical provider acceptance remain separate gates.
2. Test WebFinger/AppAuth callback, issuer separation, refresh, cancellation and Keychain recovery against a controlled identity provider and OpenCloud server. Exercise browse, search, favorites, preview/recents, public links, upload, download, copy/move and account removal with dedicated synthetic data.
3. Complete physical iPhone/iPad checks for protected-data locking, picker access, transfer cancellation/relaunch, QuickLook dismissal/cleanup, accessibility and real server behavior. Record device, OS, build identity and result. No physical or live acceptance is implied by simulator/hosted tests.
4. Evaluate background transfers, Files integration, backup and vaults as separate product stages with explicit lifecycle and threat boundaries. Current transfers are foreground-only; do not promise a persistent iOS worker or automatic resume.

See [platform support](PLATFORM-SUPPORT.md) for Apple review, background scheduling, signing and submission requirements. See [development limits](dev-limits.md) for Debug-only fixtures and unfinished capabilities.


### Saved folder shortcuts

`AppStoreFolderShortcut.swift` holds the entry points for explicit saves and
admitted replay. Each account has one private Keychain slot with up to 16
folders. Saving the same exact folder replaces its record with a fresh UUID.
Removing one record invalidates only its UUID. The device-local store reads
older single-folder records and preserves them during the next edit. The
account-removal journal deletes the entire slot.

The private record holds the exact account and server, Space and root
identifiers, and folder URL and identifier. It also stores a bounded label for
the in-app list. Replay requires the active account and the current App Lock
admission. The app rechecks both after credential access and network work.
The existing search hydrator performs fresh Space discovery and checks
ordinary DAV ancestors and final folder identity. A deleted, moved,
replaced or encrypted folder is unavailable. The verified location can
only be consumed synchronously in the admitted app context.

Files provides **Save folder** in the folder actions and **Saved Folders**
in the **View and history** menu. The App Shortcut opens Raiun and requests
the same private list in an already admitted scene. The action has static
metadata, no parameters, and no data in its result. If the scene is locked,
busy, or still starting, use **Saved Folders** in Files after it is ready.
The app does not retain the system request.

When the user selects a folder, the replay checks the selected account, scene epoch,
App Lock admission, and exact saved folder. The final DAV listing checks the
folder's own identifier in the same response as its children. The app installs
the verified folder and selects Files only after these checks succeed.

See [shortcut limits](dev-limits.md#dev-limitios-019-saved-folder-shortcut-requires-an-admitted-scene).

### Encrypted Space browser

The separately linked browser discovers encrypted Spaces for the selected
account. It checks the exact Space root again before it asks for a vault
password. The app passes the password to the local codec actor. The server
receives only the account credential and requests for opaque DAV locations.
The app uses validated directory handles for navigation and keeps decoded
labels in the current presentation. It creates no plaintext cache or file.

App Lock and the current account generation gate all work. Scene or account
loss clears the presentation before request cancellation and actor disposal.
The same rule applies when the user closes the sheet. A replacement
presentation waits for the previous request and actor to retire. The secure
field is cleared on submit or revocation. The mutable password copy is wiped
if it has not reached the codec. SwiftUI text storage and retained rendering
buffers do not have a guaranteed erasure contract.

The browser reads names and kinds. The short text preview decodes a complete
nonempty ciphertext object up to 256 KiB of text. It needs the expected
length from admitted object metadata and verifies each rclone block before
supplying a temporary byte view through the actor. The bridge clears its
plaintext buffers after use. Tapping an eligible `.txt` file decodes UTF-8
into a literal on-screen preview after a fresh admission check. The view
holds the decoded string for its presentation lifetime. Vault previews keep
decoded text and rendered pages in memory. The root proof verifies the codec
key for the observed vault token. Individual EME
names and the observed server snapshot have no separate authenticity proof.
See [`DEV-LIMIT(IOS-020)`](dev-limits.md#dev-limitios-020-read-only-encrypted-space-browser).

#### Bounded ciphertext transport

RaiunCore can keep a direct child's opaque file ID, path, strong ETag and
expected length in a handle for one vault epoch. The content client uses an
in-memory conditional GET for this path. The text handle retains its 262,240-byte ciphertext ceiling.
Preview, individual offline media and snapshot entries use a separate
32 MiB plaintext limit. Same-vault copies use the file-backed transfer path.
File-backed transfers require signed 64-bit framed sizes and sufficient
staging space with a 16 MiB reserve. A restart from a full response to a
range request checks the additional space before replacing a partial file. The client
checks the exact response URL, ETag and length before it
returns the bytes. It checks caller admission before the GET, while reading
and before it returns. The ETag identifies the version at the requested path
under the server's HTTP contract. The codec must authenticate the content
before the app uses it.

#### Online vault scans and copies

The scan camera opens in the active vault folder or from a clean online
editor. A PDF or one JPEG is encoded in memory. The linked codec encrypts
the buffer into an app-private ciphertext stage. The app retains no scan
in Photos. Camera permission and scene transitions still need native testing.

Copy uses the current vault browser to pick an existing destination. It
authenticates the selected cloud revision in blocks using protected temporary
files. Only ciphertext is staged for upload. A digest binds the stage to the verified input. The
client refetches the original route and listing before submission. It
never deletes the original or exports a draft. Copying preserves identical
ciphertext, so the server can recognize that two stored objects match.

Both paths display a UUID-suffixed name, recheck the destination, reserve
the operation in protected storage, send a conditional create and check
the saved ciphertext by version-bound readback. An uncertain response
requires inspection. Random naming reduces collisions without eliminating
the server race.

#### Encrypted text editing and camera backup review

The offline editor needs an exact saved text copy with
the same account, scene and unlocked codec owner. The editor retains up to
256 KiB of nonempty UTF-8 source in memory. Read-only and editor Markdown previews share a
local renderer that parses up to 16 KiB at a time. The source editor uses
separate pages targeting 32 KiB. Saving combines all pages, preserves the
source byte order mark and retains the original version binding. The existing bridge encrypts the draft before it
is stored. A device-only Keychain key protects the
vault ciphertext and its file binding. Device drafts use a separate record
from offline copies. Updating a draft retains its original path and version
evidence. Account removal deletes both draft and offline records.

An explicit save to the cloud checks the authenticated root and each
folder ID again. It reads the reviewed original under its strong ETag and
checks the saved ciphertext digest. The client sends one conditional PUT
of ciphertext and confirms the resource identity, new ETag and ciphertext
by reading it back. The app discards the exact draft only after verification.
An uncertain reply keeps the draft. The next write needs a new review.

An unlocked online editor can also save an encrypted sibling from an
unchanged, saved draft revision. The user confirms the generated name.
The attempt is reserved before the conditional upload. A missing reply
blocks another copy of that revision. The original and local draft stay
in place. A random suffix reduces collision risk but the server still
needs to enforce the create condition through publication.

Camera review uses one source per sign-in. Choose a nested folder in an unlocked
vault. Explicitly choosing Photos replaces any previous camera source. Version 4
stores a capture cutoff and an optional hashed page cursor in the sealed
account and destination setup. It stores no Photos grant, raw identifier,
file name or vault key. No existing setup enables Photos. The Photos and
Files activation checks reject each other's records. Forget the setup to
remove the cursor and cutoff. Attempt records stay in place to avoid repeats.

Photos requires full authorization. Only visible assets from the user library
with a creation date after setup qualify. The index checks at most 20,000
matching asset identifiers. Stop if the complete index does not fit. Order by
identifier digest before paging. Keep Live Photo components on the same
eight-resource page, with separate receipts per destination, asset and resource
kind. Verify the exact original again after ten seconds, before and after
reading, and at upload admission. An unavailable local original does not
trigger an iCloud download. A failed write stops the pass. Completed passes
and explicit page navigation can update the cursor. Reaching the end clears
the cursor for a new pass. Recheck saved setup and account when advancing.

PhotoKit supplies chunks without an original byte count. The app removes the
name of an empty, owner-only, Complete-protected temporary file before asking
for the original. It holds separate read and write descriptors, checks the
framed size and storage budget as data arrives, then closes the writer. The vault codec reads the
verified length from the original descriptor. That descriptor closes before
the network submission. The path used for upload contains ciphertext only.
Photos uses the same randomized encrypted name, reservation and conditional
readback as the Files workflow. Uploads can stop between Live Photo components.

A version 3 setup seals its own
Files bookmark and display name inside the protected record. The folder
identity must still match the pick when the user saves. A profile-backed
version 2 setup references the exact grant without duplicating it. Version 1
keeps its profile-list revision constraint. Reading older records does not
migrate them. Explicit replacement creates a new activation. Forgetting
removes the camera setup alone. The destination fingerprint and source
identity are checked again on review. The final Files scan follows the
remote listing so a slow response cannot hide a change during that request.
The source scan follows no subfolders. Reject distinct source names that
can address the same destination name before offering any page.
Two metadata scans at least ten seconds apart select stable local photos
and videos modified after activation. Each page reviews up to 16 of the
2,048 eligible observations. Later pages recheck the selected metadata
and occupied names in the same vault folder. A new scan is required for
items that arrived after the review started. With explicit approval, the
foreground worker encrypts one file at a time under an encrypted name that
includes a random suffix, reserves the attempt in protected storage, and
checks the conditional upload by reading the ciphertext back. Vault lock
or loss of access stops new work. Original names without a random suffix
still require verified server-side create protection.

**Back up while open** separately authorizes an immediate scan and another
15 minutes after each pass. It skips previously attempted pages and admits
at most one eligible page per pass. The approval exists only for that
visible review. Stopping, closing the view or locking invalidates it.
A separate per-review continuation can let one reserved, uniquely named
ciphertext upload finish for up to 20 seconds after leaving the foreground.
It requires App Lock off and protected data. Closing the vault stops new
preparation and prevents a new body stream. The system can expire the
assertion earlier. Check interrupted uploads after reopening the vault.
This mode never schedules a background vault unlock.

**Back up on vault unlock** is a separate, persisted opt-in. Earlier setups
and replacements have no consent. The sealed setup stores a consent ID and
a sequence of folder fingerprints bound to the proof and destination.
A successful online unlock of the same vault resolves the saved route using
complete fresh listings. Each step requires exactly one matching child and
the same parent chain. A missing, ambiguous or replaced folder stops the run.
Browsing elsewhere in the vault does not change the backup destination.

The foreground task shares the one-page review limits and attempt journal.
A run starts after leaving setup or unlocking, then waits 15 minutes between
passes. Pause retires the run until the next unlock. Disabling preserves the
source, cutoff and receipts. The saved approval includes the same short
ciphertext continuation with App Lock off. Each transfer owns its assertion.
The main actor reserves the receipt after transport preflight, immediately
before starting the task. An interruption after reservation always needs
verification. Only the owner scene can retire an established presentation
through a window change. Loss of protected data revokes access globally.
Cancellation, lock and background transitions prevent new preparation. This
task uses neither a cold launch nor unattended key access.

#### Reviewed vault changes and transfers

Creation first requests a new, empty location and then writes the
password-derived integrity proof. The client requires an authenticated
OpenCloud capability response, verifies the new resource, checks for
an existing proof and reads back the exact value. No cleanup request or
automatic retry follows an uncertain result.

Only a currently unlocked encrypted project can supply the temporary
management context. Membership and changes to server-visible metadata
recheck Graph classification, DAV root identity and the original integrity
proof. The editor sends one field per confirmation and checks both Graph
and DAV afterwards. Graph provides no final compare-and-set for this
operation. All Graph pages must remain on the original endpoint. Ordinary Space
discovery continues to exclude vaults.

Folder-root sharing checks the exact encrypted folder and an internal user
before sending a direct view and download grant. The client rechecks the
grant list after submission or revocation. This flow excludes groups, public
links, guests, editing and resharing. It never sends the vault password.

An encrypted folder root rename must stay under the same parent. A new
URL would change existing protected record bindings. Refuse the operation
when local dependencies cannot be ruled out. The app requests a unique
destination, checks the same identity at the new address and closes the
old session even when the move result is uncertain.

Raiun Trash is a regular encrypted directory at the verified root. The
confirmation binds the session, source, version and unique destination.
If missing, the directory is created and checked before the move. A
collision, incomplete listing, replaced parent or lost response halts
the operation. Recovery uses the ordinary in-vault move command. There
is no expiration timer or automatic removal.

Online-only text and Markdown drafts have a separate suffix and
authenticated format. The editor mounts up to 64 KiB of source at once
and previews Markdown by page. The whole source can still occupy memory.
The 32 MiB limit and memory checks apply before larger operations. Apply
checks the original ciphertext digest and version, writes once through
the resource ID and verifies the ciphertext read back from the server.
The smaller offline format remains compatible.


Folder creation, moves and renames show the final name before submission.
The app binds a move to the vault session, both folder routes and the source
identity and version. It checks again after recording the attempt, sends one
request and checks both directories. The server can still change either side
during a move. Inconclusive results require manual inspection. No delete is
used to complete a move.

Copies within a vault authenticate the downloaded file before sending its
unchanged encrypted bytes under a reviewed name. The upload stage verifies
the complete ciphertext digest again after authentication. A missing reply
can be checked using the same receipt flow as an import.

A Files import keeps one encrypted package per account, vault and folder.
Only one scene at a time can use that package.
Approval checks the package and records the attempt before the conditional
upload. When a reply is missing, verification compares the complete remote
ciphertext against the protected receipt and rechecks the directory entry.
Unconfirmed attempts stay reserved. A new upload cannot reuse the old approval.

Save to Files keeps one account-scoped ciphertext checkpoint under a file
lock. A partial response must match the requested range, version and length.
A full response starts over. The codec verifies the entire file before the
app offers any bytes to the external provider. It writes through an unlinked
protected descriptor. Publication requires a fresh source check and a provider
that supports exclusive creation. An exported copy survives vault lock.


#### Selected encrypted files on this device

After an online vault check and unlock, a user can keep one listed file with
**Keep offline**. The current text, image and PDF size limit applies. Raiun
authenticates the vault ciphertext through the existing codec before saving.
It stores the ciphertext inside an AES-GCM envelope with complete iOS file
protection in private app storage outside backup. The filename is a digest of
the exact account, server, vault, folder and resource identity. The envelope
also authenticates the version and expected lengths. The device key is scoped
to the account in Keychain. Decrypted filenames and preview bytes stay in
memory.

After a restart, Raiun needs a current online root check, directory listing,
and vault unlock. **Open saved copy** then reads the exact listed version
locally. A changed version or invalid envelope stops the local operation.
App Lock, scene withdrawal and account change close the admitted vault.
Account removal drains current vault work, removes the account's device key
and deletes its vault files through the existing removal journal.

A user can also capture a complete selected folder and descendants, including
hidden files, as one vault snapshot. Capture rechecks the route and authenticates
each file before publishing the account-bound AES-GCM envelope. The foreground
capture admits 128 files, 64 directories and 512 MiB of ciphertext on disk.
A sealed manifest identifies a generation of protected members by digest.
Opening an item checks its length and digest before decoding. Older inline
snapshots keep their original 8 MiB bound. Text and Markdown allow 256 KiB
per file. JPEG, HEIC, PNG, WebP and PDF allow 32 MiB each, including individual downloads. A single-document capture rechecks the selected identity before and
after reading and omits its siblings. Each new entry stores the draft address
and base revision digests inside the sealed manifest. They allow local draft
editing, with no cloud write authority. Only a fresh online listing can
authorize a version-bound replacement. An older snapshot without a draft binding is preview-only. Existing bindings remain usable.
An older draft using the first envelope format needs the live identity for
its first reopen. The next explicit save updates its binding. Replacing
or removing the snapshot leaves individual downloads and drafts intact.
A fresh online vault unlock is required by default. Separate offline-unlock
consent allows one exact snapshot generation per sign-in to open
with a password from Settings and an active account. Device-only Keychain
storage retains the sealed approval and vault proof. The approval contains
no password or vault decryption key.
Replacement or removal revokes approval. The offline route makes no DAV
requests. Normal app startup may still attempt a refresh. Unseen password or
revocation changes cannot be detected offline.


### Ordinary selection and external copies

The browser captures up to 20 strong versions from one folder. A review
belongs to the selected account, scene, connection and file listing. Each
operation rechecks the source and relevant destination. Folder deletion
checks the tree for encrypted boundaries and ambiguous entries. Stop or an
uncertain result ends the batch without replay or rollback. Server behavior
can still allow a concurrent change after the final check.

Save copies to Files asks the user for one destination and requires a
separate confirmation. A current parent, resource ID, size, strong version
and exact bytes are checked for each ordinary file. The publisher requires
exclusive creation and reports uncertain publication separately. It never
registers a live Files location or shares account credentials.
