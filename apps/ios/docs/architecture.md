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
| File lifecycle | `App/FileLibrary.swift`, `App/ActiveTransferContinuation.swift`, `App/UploadPickerCopies.swift`, `App/LocalPreviewPresenter.swift` | Foreground transfer admission, limited picker upload continuation, offline catalog and private file lifetimes. |
| Shared with me | `App/ReceivedSharesView.swift`, `Sources/RaiunCore/ReceivedSharesClient.swift` | Account-scoped Graph inventory and read-only listing of verified received folders. Opening a child checks current access, the original root, the ancestor collections and the child in its current parent. Rows and folder handles stay in memory. |
| Shared Swift contracts | `Sources/RaiunCore/` | OpenCloud protocols, transport and URL policy; transfer staging; search, favorites, recents, sharing and storage contracts. |
| Test targets | `Tests/RaiunCoreTests/`, `AppTests/`, `UITests/` | Protocol, persistence, app lifecycle and native interaction checks. CI execution status is recorded in PARITY.md. |

`RaiunCore` shares Swift contracts within iOS. Android remains an independent Kotlin/Compose app; iOS changes do not require an Android runtime refactor.

## Identity and network boundaries

- Each account binds its server URL, identity and credential. OpenCloud requests use the selected account's Basic credential or Bearer token. A saved OAuth archive binds the account, server, issuer, client, and endpoints. Reading a valid access token checks the saved account and the App Lock admission without changing the archive. Before renewal can rotate credentials, Raiun replaces the Keychain archive with an invalid marker. After renewal, Raiun saves the replacement archive before it returns the access token. When a renewal leaves the marker in Keychain, Raiun asks the user to sign in again. The app accepts its registered `app.raiun.ios:/oauth` callback only through the active coordinator.
- Metadata and credential storage stay separate. Account metadata and local indexes use atomic, complete-file-protected Application Support writes; the app data root is excluded from device backup. App passwords and OAuth archives use non-synchronizing, `WhenUnlockedThisDeviceOnly` Keychain entries. Do not log tokens, passwords or response bodies.
- Account colors use separate protected preference files in the app data root. A color change leaves the account ID and connection data intact. Account removal deletes the color preference with the other local account data.
- `URLSessionTransport` uses ephemeral sessions without cookies, credential storage, disk cache or redirects. `EndpointPolicy` binds Graph and DAV requests to the account server and expected API and Space paths. OIDC issuer discovery may identify a different HTTPS origin, but the issuer is checked and kept distinct from the OpenCloud resource server.
- The optional client certificate test imports one selected PKCS#12 identity into memory and sends one HEAD to the exact account server over the system-trusted direct route. It rejects redirects and uses a separate ephemeral session. Graph, DAV, transfers and OAuth still use their ordinary transports. [Apple memory-only import](https://developer.apple.com/documentation/security/ksecimporttomemoryonly)
- Actions recheck account, item and navigation context around asynchronous work. Destructive and sharing actions use fresh resource identity and strong ETags where supported. After-send cancellation may leave server state changed; uncertain mutations are not automatically retried.
- Ordinary grant edits submit only a permission mask for a proved direct user
  or group on the selected item. The app checks admission from the scene that
  opened the edit. The response and a refreshed share list must confirm the
  account, grant and exact mask. Guest permissions use a separate flow.
- Current ordinary-file transfer, preview and mutation paths refuse vault boundaries. Vault unlock and encrypted offline access remain pending.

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
and protected-data loss still revoke admission and cancel transfers. If the
server result is uncertain, Transfers retains the existing instruction to check
the destination. The assertion adds no storage or credential access. New work,
automatic restart and separate background sessions are outside this path.

**Cancel upload conflicts** uses the account's protected transfer history. It
captures the IDs of finished uploads with a confirmed occupied destination from
the create-only HEAD check. Confirmation rechecks the active scene, selected
account, App Lock admission, transfer state and local recovery. One atomic
write marks the captured conflicts as cancelled before the UI shows the change.
These records stay in history until **Clear transfers**. The action sends no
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
provider, live-server and device validation. Scheduled execution remains pending.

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
Version history now offers Preview only for a captured unique revision with a
strong ETag and known length within the existing 100 MiB temporary-preview cap.
The captured listing, account/Space/root/item/folder and browser generation must
remain current. A one-shot Browser handoff starts only from the history sheet's
`onDismiss`, rechecks active scene/scope, and revokes on store publication or
inactivity. Fresh inventory and HEAD admission produce the conditional revision
GET; the existing downloader independently validates response ETag, identity
encoding, range and exact body length. Unsupported/mismatched HEAD metadata stays
fail-closed; server condition forwarding and historical content availability
remain live compatibility limits.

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
commit-time source/destination identity contract. Both restores remain disabled
pending server-enforced conditions.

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
256 KiB limit. Edit note opens the pinned editor with an account-bound,
protected local draft. The app keeps the original bytes when the editor's
initial normalization is the only difference. Drafts record the item, project
root, original URL, version and revision. A newer server version opens before
the app offers to apply the exact local draft to that version.

An existing ordinary note also has a temporary recovery copy. After the
baseline snapshot the editor pulls bounded changes from its own page without
blurring the keyboard. One copy per window stays in memory. A brief inactive
interval still closes the editor and revokes its access. Reopen the same
note and choose Edit note to recover the last received change. The fresh
session must match the window, account, browsing generation, lock epoch,
Space, item, URL, server version, original bytes and saved draft revision.
Recovery never writes a draft or uploads. Saving, reverting or discarding
the edits clears the matching copy. Changing browsing context or sealing the
app clears all copies. Backgrounding or disconnecting a window clears its
copy. Edits still being composed or in transit can be lost. Use Save on this
device for durable storage. Native interruption testing remains pending.

Save to server reviews the file and Space. The upload queue rechecks ordinary
item and ancestor metadata and submits one conditional PUT with the saved
version. The local draft survives a stopped or unconfirmed request. A
definite acknowledgement removes only the submitted draft revision. After a
version or uncertain result, open the note again before submitting another
change. Native and live acceptance remain pending.

Save as makes a separate ordinary note in the source folder. The editor
preserves the reviewed WebKit snapshot in a new protected draft and leaves
the original draft and server note as they were. The user reviews the account,
Space, folder and new filename. The upload verifies the folder and its
permissions again before sending a create-only request. It always keeps the
copy draft. An uncertain send uses the same destination check as other saved
drafts. Other folders and encrypted notes remain outside this action.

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

### Manual two-way sync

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

Only direct children are eligible. A complete comparison requires at most
10,000 distinct names. Each file is limited to 16 MiB and local fingerprinting
to 256 MiB per scan. Deferred, hidden, encrypted and ambiguous entries cannot
prove absence. A single-use review expires after three minutes. The app
recompares before the confirmed copy and checks the scene, account, pair
revision, local folder and server identity again. Interruption revokes the
copy. Neither scheduling nor delete propagation is enabled.

When a comparison offers two through eight new files, the user can review
all their names and directions together and explicitly start copying. The
limit bounds the combined file sizes to 128 MiB. Larger sets keep individual
actions. Replacements, restores and server copies always require a separate
decision. Each step requires the original review deadline, the exact revision
from the previous verified copy and a fresh comparison of all pending names.
On cancellation or failure, completed receipts stay recorded. A new comparison
is required to proceed.

A new upload requires a fresh listing, HEAD 404, one PUT with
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

### Photo backup review

Files opens Camera backup for a current ordinary folder. Permission request,
date-range review and confirmed backup are separate user actions. A review
uses visible local-library metadata for a maximum of 31 days, 500 assets and
16 resources per asset. Limited access uses the current Photos selection.
Original photo, video and both Live Photo components use their creation month
for destination planning. The review holds metadata in memory.

The user can save the date range and network preference per account in the
protected local backup record. The settings are available when the user opens Camera backup from the
same account, server, Space and folder. The binding uses the exact Space
and folder identifiers and URLs. The record contains a digest of this
destination, the dates, their time zone and the network preference. It contains no source Photos
identifiers, URLs, access status or review results. The user can remove the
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
physical acceptance, change tracking and scheduled execution remain pending.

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
account/item identity and updated atomically. The editor asks before using a
draft whose original revision differs from the current server revision.
Saving prepares an account-owned upload with the original or explicitly
adopted ETag as the replacement condition. Only the acknowledged transfer
can remove the exact submitted draft revision. Native and live acceptance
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

### Read-only encrypted Space browser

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

The browser reads names and kinds. The codec bridge can decode a complete
nonempty ciphertext object up to 128 KiB of plaintext. It needs the expected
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
in-memory conditional GET for this path. It limits the object to 131,136
ciphertext bytes and checks the exact response URL, ETag and length before it
returns the bytes. It checks caller admission before the GET, while reading
and before it returns. The ETag identifies the version at the requested path
under the server's HTTP contract. The codec must authenticate the content
before the app uses it.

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
and deletes its vault files through the existing removal journal. Folder
retention and a fully disconnected vault launch remain open.
