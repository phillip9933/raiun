# iOS architecture

## Status

The current native baseline is recorded in [feature parity](PARITY.md). At `c3eb012`, all 91 core tests passed per runner and Debug/test plus unsigned Release Simulator compilation passed. Hosted tests passed 17/18; the failing protection assertion was corrected to read Foundation's documented string value. Product/reference accessibility, formatting and the Debug binary inspector also had failures. At `15684ec`, run `46201545184` passed all 91 core and 40/42 hosted testcases, including all 10 upload queue/recovery cases; two protection cases fail because Simulator does not return protection attributes. Unsigned device-SDK compilation and bundle inspections passed. Picker cancellation and accessibility failures remain recorded in parity status. No live-server or physical-device acceptance is claimed.

**Documentation review gap:** These English documents have not had a complete ASD-STE100 Issue 9 terminology review.

## Components

| Component | Location | Current role |
| --- | --- | --- |
| SwiftUI host and screens | `App/` | Lifecycle, browser/app-password sign-in, account/Space browser and four-tab shell. |
| Account state and credentials | `App/AppStore.swift`, `App/AccountStorage.swift`, `App/FileLibraryDisk.swift` | Account routing, recovery/removal journal integration, protected metadata and Keychain password access. |
| File library | `App/FileLibrary.swift`, `App/LibraryViews.swift` | Foreground downloads/uploads, per-account progress/history, offline inventory, local QuickLook and cleanup recovery. |
| Shared native contracts | `Sources/RaiunCore/` | Swift OpenCloud Graph/WebDAV contracts, endpoint policy, bounded transport, download staging, catalog and removal journal. |
| Package, hosted and UI tests | `Tests/RaiunCoreTests/`, `AppTests/`, `UITests/` | Protocol, storage, download and native lifecycle checks; see status above. |
| Browser authorization | `App/OAuthCoordinator.swift`, `Sources/RaiunCore/OAuthCallbackPolicy.swift` | Pinned AppAuth coordinator and callback policy. Browser login, bound Keychain state and refresh integration; native acceptance pending. |

`RaiunCore` is the shared Swift contract for the iOS host and future Swift modules. Android remains a separate Kotlin/Compose application with its own implementation. Do not require an Android runtime refactor or shared runtime to evolve iOS.

## Account origin and storage boundaries

1. `LoginView` accepts an HTTPS server URL, username and app password. `AppStore` discovers Spaces before storing the account. OIDC discovery is tested. Browser login, callback validation and saved-session refresh are connected; twelve synthetic native session tests pass per runner, with live identity-provider and Keychain acceptance pending; see [authentication](AUTHENTICATION.md) for the proposed integration and registration boundary.
2. Account metadata is written to an atomically replaced, complete-file-protected Application Support file. The directory is excluded from device backup. The app password or bound OAuth archive is stored separately in Keychain with `WhenUnlockedThisDeviceOnly` and synchronization disabled. Do not log credentials or response bodies.
3. An account-bound `OpenCloudClient` uses that account's server origin and Basic or refreshed Bearer authorization. `URLSessionTransport` uses an ephemeral session without cookies, URL credentials, disk cache or redirects; response bodies are bounded and network errors are generic. HTTPS certificate validation remains enabled. No custom TLS trust bypass or mTLS client-certificate flow is implemented.
4. `EndpointPolicy` checks HTTPS and exact server origin, constrains Graph pagination to the expected API path, and constrains DAV resources to a discovered Space root. Download URLs also remain on the source origin and path. The server remains the authorization authority.
5. Mutations refresh item identity/version before delete or move, use strong ETags, and prohibit MOVE overwrite. Foreground download and upload admit ordinary, non-vault files. Upload uses a private immutable staged file, create-only HEAD preflight and conditional PUT, refuses redirects, bounds response bytes and does not automatically retry.

## Offline files and removal

`FileDownloader` accepts a refreshed strong ETag and expected size, sends `If-Match` with identity encoding, rejects redirects and unexpected response metadata, streams into an exclusive private staging file, checks the final byte count, then atomically publishes without replacing an existing destination. On iOS, the staged file receives complete file protection. Cancellation and failure remove the transfer's staging file when possible. Request/response ETags and decoded final paths use exact UTF-8 comparison; Unicode normalization cannot substitute a different version or path.

`OfflineCatalog` keeps account-scoped metadata and opaque local filenames under protected, backup-excluded Application Support storage. It rejects folders, encrypted boundaries, malformed records and invalid local files. A catalog entry appears only after the download commits. Offline removal deletes the local copy; it does not change the server file. `QuickLook` opens the saved local copy. There is no background transfer session, conflict UI, external Files provider or server-side offline operation.

Transfer history stores account/resource metadata and status, not credentials. A restored active download, preparation or upload becomes `interrupted`; it is not resumed automatically. Account removal blocks new account work, cancels and awaits active transfers, persists a durable tombstone before credential deletion, and removes that account's offline files, staged uploads, recorded picker copies and history. Pending removals are replayed before account access; failed recovery blocks access until retried. Core storage and hosted recovery cases passed at the source identified above. Physical Keychain, protected-data and live transfer acceptance remain pending.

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

## Picker copies and upload recovery

`UIDocumentPickerViewController` requests one copy. `UploadPickerCopies` admits only regular, singly linked files under this app's private temporary or Inbox directories. A protected account-scoped receipt stores a container-relative path and file identity. The securing phase permits the copy's own protection-related ctime change; after source metadata is synced, the ready phase stores the complete fingerprint. Cleanup refuses changed/replaced files and links. This ordering was reviewed, but power-loss behavior has not been reproduced on hardware.

The confirmation captures account, Space and folder context. Admission checks that context before starting; the queued task stages the file, closes its source grant, releases the picker copy, obtains current credentials, and then uploads. Removal cancels and awaits the whole preparation/upload task before its journal removes local files. Startup cleans abandoned receipts before restoring accounts. Failed completed-transfer cleanup retains the owned leaf and offers an explicit retry without touching active transfers. A server success remains successful if later local cleanup/history persistence fails. Cancellation cannot undo a server operation already accepted.

Preparation reports real copied bytes. The network stage uses an indeterminate indicator because this first adapter does not report sent-byte progress. Sources and credentials are not saved for automatic replay. The source now has hosted recovery and picker boundary tests; its picker cancellation test passed on iOS 26.5 and failed on iOS 18.5; positive provider delivery and server upload still require acceptance.

## Ordinary copy and move

The relocation sheet captures the source account, Space, folder, item and navigation generation. Destination browsing has independent state, uses only discovered Spaces for that account, and rechecks admission after credential acquisition and each request. Cancelling, switching accounts or removing an account invalidates the captured target. Late messages and refreshed items are published only into the same admitted context. The user reviews destination/name and confirms before mutation.

Core placement validates source identity/type/strong ETag and the destination folder, then sends COPY or MOVE with `If-Match`, `Overwrite: F` and `Depth: infinity`. Folder placement, including folder rename, scans ordinary descendants first, bounded to 10,000 entries, 128 folders and 32 levels. Strict metadata inspection requires each encryption-related marker to be explicitly present or absent; unknown, failed or encrypted descendants stop the operation. Ordinary browsing retains its original filtering behavior.

The preflight does not atomically attest the entire subtree. Server conditional enforcement and concurrent server edits still matter; there is no automatic retry, overwrite fallback or rollback claim. After an interrupted operation, the user must check both locations. Synthetic protocol and native-source tests are added but await GitHub execution.

## Ordinary account search

Search protocol code is separate from the direct-child DAV parser. `SearchClient` creates bounded authenticated requests and `SearchReportParser` returns non-actionable locators. `SearchHydrator` traverses ordinary folders from a freshly discovered root before returning authoritative parent items and breadcrumbs. `AppStoreSearch` binds each operation to a captured account/navigation generation, uses the existing tracked-request cancellation boundary and rechecks admission after credentials and responses. `SearchView` owns transient input/results and superseded-query cancellation. Search history and queries are not persisted.

## Favorites metadata actions

`FavoritesClient` supplies explicit add/remove actions for ordinary files. It checks the account's current Space, ancestors, resource identity and ETag before sending the action. `FavoriteActionTransport` admits only the fixed Graph follow/unfollow paths for its account server. The resource ID is one canonical encoded segment. This separate transport preserves the stricter DAV path rules. It uses TLS, refuses redirects, disables cookies, credential storage and disk caching, and limits each response to 64 KiB. Credentials and requests remain in memory.

Graph does not give this metadata action an atomic source-version condition. Cancellation or a failed response can occur after the server changes state. The app must refresh before showing the resulting state; there is no application retry or rollback claim. Files now opens an account-scoped Favorites inventory. A complete REPORT response can replace the protected saved list; partial or failed refreshes preserve the prior list as potentially out of date. A serialized cache owner and cancellation barrier protect account transitions and journaled removal. Show in folder rechecks the location through ordinary ancestor listings. Folders remain unsupported by the action client. New protocol, cache, hosted lifecycle and native boundary tests await CI. See [Favorites contract](FAVORITES-SEARCH.md).

## Recent preview history

Recents is a separate local history of up to 100 ordinary file presentations per account. It is not a file cache or a server inventory. Stored entries contain exact account/server, Space/resource identities, the last known remote location, a display name and presentation time. The protected store accepts bounded metadata and preserves the prior archive if validation or a precommit write fails.

The native preview presenter validates the selected account, admitted Offline catalog record, ordinary metadata, protected-data availability and QuickLook support. At UIKit presentation completion it rechecks the active presentation ticket and actual controller, then synchronously queues an accepted history receipt. Ordinary dismissal after that point does not erase the accepted event. Account transitions invalidate the account epoch, cancel pending work and retain task handles until they finish. Removal drains those handles before the existing durable journal writes the history tombstone and clears the payload.

Recents navigation is separate from preview recording. Show in folder requires the sheet’s current account/navigation context, fresh Space discovery and checked ordinary ancestor listings. Exact resource identity and path must match. Renamed, moved, replaced or encrypted resources cannot be substituted. The current implementation opens saved Offline files; online preview and live/physical acceptance remain pending.

## Item sharing inspection

`ItemSharingClient` reads authenticated capabilities, checks the ordinary item and its ancestors, then requests its OCS share records using the opaque resource ID in the `space` query field. The field is not the drive/Space ID. The response is bounded and validated before publication. Unknown share types, permission bits and association remain explicit. A reported share does not grant the app permission to change access or establish the effective permissions of the current user.

The native Sharing sheet captures account, navigation, Space and item context. It checks admission before credentials, after credentials and after the network result. Cancellation and a changed context prevent late publication. It keeps response metadata in memory only. Public URLs, passwords and tokens are not part of the inspection model. Opening the sheet does not send an invitation or mutate any share. Public-link lifecycle source is described below. Permission updates, recipient search and sender-only Graph guest management remain pending.

The QuickLook delegate uses a narrow `@preconcurrency` conformance for Objective-C dismissal requirements that do not declare actor isolation. This preserves synchronous MainActor lifecycle handling and adds the Swift runtime isolation assertion; it does not change the Swift language mode or suppress checks for other protocols. See the [Swift migration guidance](https://www.swift.org/migration/documentation/swift-6-concurrency-migration-guide/commonproblems/). Actual UIKit dismissal tests remain required on each supported SDK.

## Public-link lifecycle

The source adds protected view-link creation, fresh URL retrieval for explicit Copy, and revocation. Each action checks current account/item admission and performs a fresh ordinary-item inspection. A separate OCS action transport admits only the collection POST and canonical single-share DELETE routes; generic DAV endpoint policy stays unchanged. Share records with unknown kind, role, item type or association remain read-only.

Acknowledgement and refreshed list state are separate. Failed or inconsistent refresh preserves the prior visible metadata and blocks further actions until a successful check. Cancellation after sending can leave server state changed; there is no automatic mutation retry. A URL is transient and goes to the local-only clipboard only after a final synchronous account check. [UIKit clipboard options](https://developer.apple.com/documentation/uikit/uipasteboard/optionskey) provide the local-only and expiration controls. The new lifecycle, transport, form and native journey tests require execution before acceptance. Permission updates, internal recipients and guest management remain pending.

## Temporary online-preview core

`PreviewFiles` owns bounded temporary bytes under `Library/Previews/<account UUID>/<session UUID>`. Its reservation and prepared-file values have no public unchecked initializer. It checks account/session ownership, private modes, complete-protection configuration and file identity before admission or cleanup. Each file is limited to 100 MiB; this bounds download storage, not QuickLook rendering memory. Cleanup is bounded and rejects unknown leaves or outside hardlinks. A permanent account-removal marker precedes cleanup. Callers must serialize access and stop active preview lifetimes before startup/removal cleanup.

`checkedDownloadRequest` verifies a fresh ordinary location and the captured exact resource, path, ETag and size before building the existing conditional download. Temporary previews do not enter the Offline catalog. The app adapter registers one complete account task before credential or file work. It keeps the exact preview lifetime through download, UIKit presentation, actual dismissal and cleanup. Temporary bytes stay outside Offline and transfer history. A failed cleanup retains its exact lease, blocks another preview and exposes Retry cleanup. Account removal drains the shared Offline/online presenter before journaled file deletion. Startup cleanup runs before preview admission. These source changes and their hosted/native checks require verification.

The shared presenter returns a lifetime whose cancellation does not mean dismissal. Exact-session dismissal cannot close a replacement viewer. Terminal UIKit callbacks settle the lifetime once, clear the controller data source and unblock waiting cleanup. A single stable anchor in the root view supports Files and Offline. A presentation receipt records Recents; it does not establish document-rendering success.

## Internal recipient search

Recipient search checks the current ordinary item and general sharing capability before requesting page one of the server directory. Exact user/group matches precede other users/groups. Byte-exact kind and opaque ID determine duplicates. Every result carries immutable account, server, query, search-instance and target context; callers cannot construct unchecked results through a public initializer. Only the core search API creates them.

Requests use the existing same-origin transport with cookies and caching disabled. Queries require two UTF-16 units, one line and at most 4,096 UTF-8 bytes. Responses are limited to 1 MiB and 200 supported rows. Remote recipients and continuation URLs are not followed. Results always state that this is the first page and the query may need refinement. These are implementation bounds, not claims about the complete server directory. Recipient selection UI remains pending; the new core tests require execution.

`InternalSharesClient` now has core source for explicit user/group creation and revocation. Creation requires the selected immutable recipient and current search context to match the account and freshly checked target. Files permit read, edit and reshare bits; folders can also permit create and delete. Read remains required. Revocation compares the selected direct grant with a fresh row, including recipient, resource, kind, item type and permission bits. Unknown records remain read-only. A dedicated transport admits only canonical internal-share forms and single-share deletion; public-link and generic endpoint policies are unchanged. Strict acknowledgement does not imply refreshed UI state or atomic server preconditions. After-send cancellation/failure can have an uncertain outcome and is not retried. App integration and native checks remain pending.
