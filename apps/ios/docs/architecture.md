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
At tested PR merge `a32ed02` / iOS head `13261e7`, all four native configurations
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

These files are imported byte for byte from separately validated components.
Their combined native build/tests remain pending. No primary menu or screen is
connected yet. Restore, permanent deletion and historical-content retrieval are
not implemented. The existing transfer, credential and removal paths are unchanged.

## App-lock policy foundation

`RaiunCore/AppLockPolicy.swift` supplies the Foundation-only session policy used by
AppLockController.
It represents validated enabled/delay settings, opaque operation permits and
single-use authentication attempts. The caller supplies aggregate lifecycle
input and monotonic elapsed seconds. Enabled background transitions revoke old
operation permits even when a nonzero background delay permits a later return.
The configured choices are 0, 1, 5 or 30 minutes, with immediate relock by default.
Explicit lock and protected-data loss revoke grants; reauthentication or a new
policy never restores old permits. Temporary inactivity pauses enabled access
without cancelling its own pending prompt. Disabled policy preserves ordinary
background callbacks; a new enabled policy rejects disabled-session permits.

Initialization must follow validated settings. Its default-off initializer is
not a fallback for unavailable or malformed storage. At Stage 1 source `4ae1d02`,
the policy had no connected service gate. The prepared Stage 3 integration below
adds service admission; scene aggregation, enable UI and native privacy remain
pending. Run `46706876045`, attempt 2, at `4ae1d02` passed all 343 package
cases, including the seven policy cases. Its first attempt did not execute on a
runner. These package results do not establish completed app-lock or device
security acceptance.

### Settings and authentication adapters

`App/AppLockPreferences.swift` adds a private settings store. It uses the existing
Application Support/Raiun location but validates owned Raiun/AppLock directories
through no-follow descriptors before applying protection or backup exclusion.
The fixed `settings.json` contains only version 1, enabled and a validated
0/1/5/30-minute delay. Its single-writer canonical JSON rejects unknown/duplicate
fields and numeric coercions. Reads are bounded to 4 KiB. Only a positively absent
leaf under an opened parent while protected data is available means off/immediate.
Unreadable, malformed or unknown state throws; no UserDefaults fallback exists.
Writes use atomic replacement and complete protection. A replacement may precede
a later error: the controller must stay sealed and validate the persisted
state instead of assuming that a failed write preserved the previous settings.

`App/DeviceAuthentication.swift` owns one request and a fresh LAContext per
request. It checks availability and evaluates `.deviceOwnerAuthentication` with
system passcode fallback and a fixed localized reason. Cancellation resolves once
without waiting for a native callback; terminal/cancel paths invalidate the
context. Request IDs refuse stale and duplicate results. Only typed result values
cross to MainActor; no raw error, account metadata or authentication state is
logged or persisted. The owner must cancel before releasing an in-flight adapter.
The Info.plist Face ID purpose string accompanies the real API source.

The Stage 3 controller source now calls these adapters. The adapters alone do not
authorize settings changes, replace policy, restore content or implement a lock UI.
Run `46710883429` at Stage 2 source `62897f5` passed all eleven adapter hosted
cases, with no skips, allowance exceedance or recovery. Formatting, Debug build
and positive Debug markers passed. Debug-only root/protection/context drivers are
registered under IOS-014. Release compilation reached its remaining 409.08-second
budget and timed out after 409.34 seconds; no compiler failure was identified in
that report, and Release inspection did not run. Later run `46730233650` at
`ca82d479` passed unsigned Release Simulator compilation and all three Debug-driver
exclusion checks. Its hosted tests also passed as detailed below. The earlier
overall failed run remains a separate result.
The existing Simulator protection-attribute assertion can return
without observing a class; physical complete-protection denial and real device
authentication remain unverified. Controller/service enforcement must precede
enable UI.
The write-denial test sets an owner-controlled immutable flag only on its private
temporary settings file, then restores the original flags. It requires an actual
replacement failure with prior enabled bytes intact; no disk-failure mock is used.
That fixture passed in the Stage 2 Simulator run; it does not prove exhaustive
disk-failure, crash-durability or physical protection behavior.

### Controller and service admission candidate

`App/AppLockController.swift` privately owns the only session policy. A policy
grant and completed current content preparation are separate requirements. Opaque
admissions bind the policy permit to a controller epoch; the local-only Preparation
cannot authorize credentials, requests or ordinary file work. AppStore constructs
one controller and gives that same instance to FileLibrary. Production startup
reads validated lock settings before account, credential or library restoration.
Enabled cold startup stays sealed. Default-off preparation commits local state
before ordinary account/Space browsing. No enable UI or per-scene lifecycle
activation is connected; native presentation/privacy work remains pending.

Seal closes readiness before synchronous callbacks and any await. It rotates the
epoch/browser generation, invalidates contexts and OAuth state, cancels all owned
requests/file jobs, and hides public projections. Cancellation entries retain join
handles until actual terminal return, including earlier navigation cancellation,
native credential/browser continuations and the full account-removal transaction.
Readmission joins those tasks and exact retiring preview lifetimes before local
recovery. It does not await an unavailable AppAuth remote cancellation handle or
restore an old refresh archive. Removal-journal receipts contain exact removed IDs
only after platform deletion and the complete journal read succeeded; failed
replay yields no receipt. Absence from the account list is not removal proof.

The controller uses Combine's synthesized publisher through a private `@Published`
notification signal. Phase, epoch and admission changes precede each signal update,
so synchronous observers see the current protected state. The signal has no role in
access decisions. Release run `46719017556` rejected the earlier explicit
MainActor publisher as a nonisolated ObservableObject witness. The synthesized
publisher correction compiled in the later `5e5b1fe` Debug build and its hosted
observer regressions passed. Its separate Release validation also passed strict
formatting, unsigned Simulator compilation, bundle inspection and absence of all
three Debug-only markers (verified artifact `15529057420`). These are
source-specific results, not physical acceptance or validation of the later
terminal-cleanup candidate.

FileLibrary retains one private transfer ledger and owned cleanup receipts while
public metadata is hidden. Verified upload acknowledgement remains completed;
uncertain submitted outcomes do not restart. Preparation refuses live tasks or
remaining cleanup debt. It may retry only known owned cleanup with the explicit
picker-receipt callback. Public projections require the current epoch; synchronous
publication observers cannot revive old account data after a seal. Picker
destinations also capture the existing browser generation and reject late
callbacks after re-entry to the same account.

Run `46724398762` at `5e5b1fe` completed all 228 hosted cases: 225 passed,
2 physical-protection cases skipped explicitly, and the immediate preview
cancellation case failed because busy remained true. No allowance or recovery
occurred. Admission correctly refused the queued operation before credentials or
file work, but that refusal also bypassed the operation's terminal bookkeeping.
The correction keeps that refusal and runs a synchronous, ticket-bound completion
inside the registered task's terminal lifetime. Normal preview file/viewer cleanup
still completes before this callback. Private references clear first; preparing
clears while busy remains true, then busy clears last. Drains therefore join the
callback as well as the operation, including pre-entry cancellation/sealing.
Run `46730233650` at `ca82d479` passed the unchanged failing assertion and both
additional callback/lock-before-entry regressions. This does not change the failed
result of the earlier run.

Grace can retain authentication but never skip drainage, recovery or fresh local
preparation. Temporary inactivity preserves the controller's current native prompt;
its result is buffered until active and discarded on true background/lock. New
permits do not revive old work. Unexpected settings changes/failures remain sealed.
Settings controls are not exposed. The settings transaction below treats a failed
write as unresolved because replacement can occur before an error.

Run `46730233650` at `ca82d479` completed all 230 hosted cases: 228 passed and
2 physical-protection cases skipped explicitly. There were no failed or incomplete
cases, individual allowance errors or runner recoveries. Coverage includes sealed
startup, synchronous observers, cancelled/retiring work, current native-result
identity, grace, default-off lifecycle, stale picker epochs and verified removal
receipts. All eleven adapter cases and the preview cleanup regressions passed.
Formatting, Debug compilation and driver inspection passed. Source and dependency
pins remained unchanged.

The services job still failed: its 30-second Simulator shutdown phase timed out
with 41.15 seconds elapsed, including termination handling. Deletion of that exact
owned Simulator then succeeded in 3.19 seconds. No timeout or failure was waived.
The independent unsigned Release Simulator job passed compilation, bundle checks
and exclusion of all three Debug-only markers. Neither job tested a native lock
screen, enabled scene integration or physical authentication. Later lifecycle
changes require their own native validation.
Prepared native validation separates complete services-hosted regressions and
Release inspection into independent mandatory jobs. Both retain the 25-minute
outer limit, 23-minute script budget, 600-second phase ceiling and 120-second case
cap. Seven helper regressions passed. They are separate from the app results above;
the failed shutdown phase remains an unresolved CI cleanup result.


### Scene lifecycle preparation

The A1 lifecycle candidate adds synchronous scene registration,
state changes and removal. `App/AppLockSceneState.swift` stores only opaque scene
identities and activation states. AppLockController keeps policy, authentication
and access authority. Aggregate eligibility changes invalidate queued preparation;
unrelated scene changes with the same aggregate state preserve it. A preparation
identity remains current through snapshot publication. A superseding lifecycle
event revokes provisional admissions before a successor can publish.

Unlock requests require an active registered origin. Temporary origin inactivity
buffers the current result even when another window remains active. Origin
backgrounding or removal cancels that request. Late results cannot apply to a
newer request. Positively validated disabled settings permit local recovery after
protected data returns without requesting device authentication.

Run `46740970166` at `86d700e` passed all 245 executable hosted cases with two
explicit physical-protection skips. All 17 new scene methods passed, including
initial protected-data observations, cancelled bootstrap Retry, same-value
callbacks and publication reentry. There were 247 unique starts and terminals,
no failed/incomplete cases, allowance errors or runner recoveries. Formatting,
Debug build, owned Simulator cleanup and source/dependency checks passed. The
independent unsigned Release Simulator job passed compilation and exclusion of
all three Debug-only drivers. Earlier run `46739779981` stopped at two formatting
corrections before compilation or tests; that failure remains separate.

Native scene observers, privacy covers, root attachment and enabled Settings controls
remain separate work. No real multiwindow,
snapshot, screen-reader or physical authentication behavior is established by
controller tests. Settings transaction validation is recorded below.

### Authenticated settings changes

`AppLockController.requestSettingsChange` owns authorization for each change to
enabled state or background delay. Each change requires fresh device authentication
from its active scene. An unchanged value needs no prompt or write. Disabling
app lock preserves the stored delay; a disabled proposal with another delay is
refused. Authentication cancellation before the commit preserves only a valid
previous session.

After authentication, the controller blocks access and waits for owned work to
finish. `App/AppLockSettingsTransaction.swift` reads the canonical settings again,
requires the expected previous value, writes once and verifies the saved value.
Any write error leaves the change unresolved, even when the proposed bytes are
present. Ordinary Retry, Unlock and lifecycle events cannot remove this barrier.
Explicit reconciliation requires fresh authentication and reads the canonical
file without another write. Only the expected previous or proposed value can
restore access. Other or unreadable values keep access blocked. The earlier write
error remains available; reconciliation does not prove that the write succeeded.

The authorizing scene and request remain current through content preparation and
final owner publication. Scene loss or cancellation during that interval revokes
provisional access and requires reconciliation. Already saved bytes remain saved;
the controller does not roll them back. The settings-specific authority ends
after successful owner publication, before subsequent network browsing.

The controller remains the single policy and authentication owner. Its size
reflects the shared ordering of lifecycle, authentication and access revocation;
the separate transaction type contains only canonical file operations. Fourteen
new hosted test methods cover changes, uncertain writes, cancellation, stale
results and publication boundaries.

Run `46750975392` at `7d86fb32` passed the complete hosted suite on Xcode 16.4 /
iOS 18.5 iPhone 16 Pro Simulator: 259 passes and two explicit physical-protection
skips, with 261 unique starts and terminals. All fourteen settings methods passed,
including post-write uncertainty, read-only reconciliation and authorizing-origin
loss during actual owner publication. There were no failed/incomplete cases,
allowance errors or runner recoveries. Formatting, Debug build, attachment export,
owned Simulator cleanup and unchanged source/dependency checks passed. The
independent unsigned Release Simulator job passed compilation, bundle/Face ID
purpose inspection and absence of all three Debug-driver markers.

These are controller/service and concrete private-store results with controlled
authentication. No Settings UI or per-scene production observer was connected at
that source. Scene/privacy/root integration is separate unvalidated A3 work;
Settings activation, physical authentication, snapshot privacy and screen-reader
acceptance remain pending.

### Native scene host and privacy surface

The next source slice connects the complete root to an app-owned UIKit scene
host. Each exact scene gets one retained coordinator and an opaque, non-key
privacy window. Native deactivation covers the ordinary window synchronously
before updating the access controller. Safe Unlock, Retry and reconciliation
controls belong to a separately acknowledged sanitized host, so service drainage
does not prevent the user from requesting unlock.

A new content host needs current controller and Store admission, the same scene,
window and epoch, full native attachment and an appearance acknowledgement.
An already-admitted full-screen modal has a separate current ownership and
transition check. A stale callback cannot grant access. True seals retain the
old graph until service drainage and actual native detachment complete; the host
does not complete preview lifetimes or delete backing files. Unexpected native
reparenting is rejected without transferring an unlocked session. AppStore owns
one shared startup task; window replacement cannot restart restoration.

The Settings switch remains disconnected. Physical authentication,
system-window layering, app-switcher snapshots and multiple-scene tests remain
open.

### Isolated native root validation

A3 run `46762645058` at `54c0011b` passed unsigned Release Simulator
compilation and all three app-lock driver exclusions. Its hosted test build
failed before execution because one test initializer captured itself too early.
Correction `d6689e75` lets the hosted tests compile. Run `46765856174` records
272 passes, three failures, two physical-protection skips and one incomplete
case. The unsigned Release job passes.

The separate UI branch adds an exact paired Debug fixture (IOS-017). It writes
private canonical enabled/disabled settings and uses controlled authentication,
then follows the actual root, scene, bootstrap and service publication paths.
Five native journeys cover initial locking, explicit unlock, cancelled unlock
with manual retry, backgrounding from Details and disabled background return.
Thirteen required PNG/hierarchy pairs preserve observed states; every journey
retains a strict accessibility audit. All seven hosted fixture tests pass in
run `46767577188` at `f3e77b8`. The hosted suite repeats the three scene-host
failures and one incomplete case. The unsigned Release job passes and excludes
the five app-lock test markers. The SE test build stops on a compiler diagnostic
in a weak-reference test before the UI cases run.

The follow-up uses a weak capture for the same deallocation assertion. It also
repairs the corrupt settings fixture outside the production writer, waits for
the actual draining screen to appear and records the first dismissal completion
once. During disposal, an attachment callback can queue one more check after
UIKit has returned. The cover stays until the window and every owned content
view meet the existing detachment checks. Repeat the hosted, unsigned Release
and SE UI checks to validate these changes.

## Removal and recovery

Account removal first blocks new work, cancels and awaits account tasks, then stores a durable removal tombstone before deleting credentials and per-account offline, picker, preview, favorites, recents and transfer data. Recovery replays pending removals before account access; failure blocks account use until recovery succeeds. Startup cleanup is scoped to Raiun-owned files and validated receipts. A server mutation already accepted cannot be undone by local cancellation or cleanup.

## Acceptance stages

1. Validate the exact current candidate after the simulator selection, UI contrast/layout and test-navigation corrections. Resolve the recorded UI and accessibility failures. The current SE unsigned archive passed inspection; signed phone preparation and physical provider acceptance remain separate gates.
2. Test WebFinger/AppAuth callback, issuer separation, refresh, cancellation and Keychain recovery against a controlled identity provider and OpenCloud server. Exercise browse, search, favorites, preview/recents, public links, upload, download, copy/move and account removal with dedicated synthetic data.
3. Complete physical iPhone/iPad checks for protected-data locking, picker access, transfer cancellation/relaunch, QuickLook dismissal/cleanup, accessibility and real server behavior. Record device, OS, build identity and result. No physical or live acceptance is implied by simulator/hosted tests.
4. Evaluate background transfers, Files integration, backup and vaults as separate product stages with explicit lifecycle and threat boundaries. Current transfers are foreground-only; do not promise a persistent iOS worker or automatic resume.

See [platform support](PLATFORM-SUPPORT.md) for Apple review, background scheduling, signing and submission requirements. See [development limits](dev-limits.md) for Debug-only fixtures and unfinished capabilities.
