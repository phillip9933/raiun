# Android feature parity

This document uses the current Android README (1.7.0) and source as the feature baseline. It does not claim independent Android validation here. Android source and test paths identify each feature. The iOS source includes native account and Space browsing, foreground transfers, an account-scoped offline catalog, QuickLook, transfer history and journaled account removal.

The latest completed native run is [CI run 46630296597](https://github.com/phillip9933/raiun/actions/runs/46630296597), PR head `78b28e5`, tested merge `48ccdfd`. The iOS source subtree and workflow match that head. All four configurations passed 301 core tests and 160 hosted tests, with two explicit physical-protection skips each. All four completed unsigned Release Simulator/device compilation and bundle inspection. The SE/Xcode 27.2 lane also passed unsigned Release archive inspection. These are synthetic Simulator and build results, not live-server or physical-device acceptance.

| Native UI phase | iOS 18.5 phone | iOS 18.5 tablet | iOS 26.5 phone | SE / iOS 27.2 |
| --- | --- | --- | --- | --- |
| Ordinary UI | 17 passed, 21 failed | 17 passed, 21 failed | 24 passed, 14 failed | 22 passed, 13 failed, 3 incomplete |
| Large text | 2 failed | 2 failed | 1 passed, 1 failed | 2 failed |
| Maximum text | 1 passed, 1 failed | 1 passed, 1 failed | 1 passed, 1 failed | 2 failed |

The SE completed all phases within its 90-minute job limit. Favorites, confirmed public-link revoke and upload-picker reopening exceeded the unchanged 120-second individual allowance; three runner recoveries occurred. They are not passes. The other three lanes have complete terminal records without allowance errors or runner recoveries. No accessibility finding is waived. Full feature parity, signing, TestFlight and physical-device acceptance remain incomplete.

The SE About probe now passes, and the Preview journey reaches its strict audit instead of failing to find Documents; its contrast failure remains. The taller Search field and shorter title are present in native captures, but the header reduces the old fixed results viewport and maximum-text audits still fail. Public-link creation and revocation reached confirmed status on iOS 26.5; their complete journeys still fail accessibility checks. The iOS 18.5 password-entry failure and the SE copy/revoke failures remain under investigation. Internal-sharing account/controller cases and trace-retention tests passed in the hosted suite; that does not establish live recipient or grant acceptance.

Pending source `a8f6f36` adds bounded, measured foreground upload progress, separate from server acknowledgement and durable history. Pending source `d25cccaf` puts the Search header and results in one scrolling list, retaining the persistent Close action and strict maximum-text audit. Both have source review; native compilation and new test execution remain pending. An isolated minimal Menu/sheet diagnostic at `f3a4aab` ([run 46636470018](https://github.com/phillip9933/raiun/actions/runs/46636470018)) reproduced animation-idle waits without account/model work. It exceeded its individual allowance and does not establish the original journey as passing or identify the platform root cause. The historical `98009d5` feature results below do not replace the current failure record.

| Android feature | Android evidence | iOS implementation and tests |
| --- | --- | --- |
| OpenCloud sign-in, browser-based OIDC/PKCE, saved accounts and account switching | `feature/auth`, `feature/account`; `docs/AUTHENTICATION.md` | Partial source: app-password connection, account storage and AppAuth/PKCE flow. Hosted auth/session cases are included in the 158 passes per completed lane at 98009d5; live sign-in and Keychain acceptance remain pending. |
| Wi-Fi-specific server routing and scoped TLS client certificates | `feature/settings`; `docs/SERVER-CONNECTIONS.md` | Pending — preserve certificate validation, canonical host identity, origin allowlists, and explicit failure behavior. No OAuth certificate-bound tokens are supported by the Android baseline. |
| Account identity and per-account color; app lock; appearance, language and file-opening preferences | `feature/account`, `feature/settings`, `core/security`; `docs/SHARED-DESIGN.md` | Partial source: account/server context and light/dark/system appearance. Account accents, app lock, language and file-opening controls are pending. 98009d5 compiled all three completed native configurations; iOS 27 setup failed before compilation. Native accessibility failures remain open. |
| Personal files and Spaces browsing, including encrypted Spaces | `feature/files`, `feature/spaces`; `app` route composition | Partial source: Graph Space discovery and DAV browsing are present. Encrypted Spaces are excluded and unsupported. Core protocol tests and native compilation passed at the source above. Live server acceptance remains pending. |
| Search, favorites, recents and offline inventories | `feature/search`, `feature/files` | Partial source: current-folder search, account-wide REPORT search, Favorites, protected per-account Recents, and the Offline catalog are implemented. The results above retain the unresolved UI and accessibility failures. Maximum Files passed on the iOS 18.5 phone/tablet and iOS 26.5 phone, and failed on the SE. Maximum Search failed in all four configurations. Live download and physical preview acceptance remain pending. |
| Upload, download, copy, move, conflict handling, cancellation and transfer history | `feature/files`, `feature/transfers`, `core/sync` | Partial source: foreground ordinary-file downloads use protected staging and ETag/size checks before offline publication. Uploads use conditional PUT, create-only HEAD preflight, bounded responses and private staging. Picker receipts, per-account preparation/upload history, cancellation and local-cleanup retry are connected. In the run above, all 10 upload queue/recovery cases and 14 picker boundary cases passed per device; one picker and one staging physical-protection observation were skipped per device. System-picker open/cancel/reopen passed on all three devices. Copy/move has a native destination browser and confirmation, cross-Space placement, strong source conditions, no overwrite and bounded encrypted-descendant refusal. All nine core placement and seven hosted relocation cases passed per runner. Synthetic rename and copy/move edit/cancel UI cases passed on all three devices. These tests do not prove live mutation or physical protection. Interrupted transfers are marked on restore and do not resume. The measured upload-progress candidate is source-reviewed but not yet natively validated. Conflict resolution UI and background work remain pending. |
| Deleted-file inventory, restoration and permanent deletion | `feature/files/DeletedFilesScreen.kt`, `DeletedFilesBinTest.kt` | Pending — no iOS recycle-bin implementation or native acceptance. Restoration and permanent deletion need distinct confirmations and fresh account/Space admission. |
| Account removal and local-data cleanup | `feature/account`, `core/security` | Partial source: iOS has a durable removal journal, cancels and awaits active transfers, then removes Keychain credential, offline files, upload staging/picker copies and transfer history. Core journal and hosted recovery tests passed. Physical Keychain and active live-download removal remain pending. |
| Ordinary sharing, public links, shared folders, and guest invitation management | `feature/shares`; `docs/OPENCLOUD-9.md` | Partial source: native Sharing and protected public-link create/copy/revoke flows. The current public-link UI failures are described above. Internal user/group recipient selection and create/revoke are connected; 19 hosted account/controller cases passed per completed configuration. Live acceptance remains pending. Permission updates, extra grant roles, shared-folder entry and guest management remain gaps. Guest support is sender-only; recipients use the server web client. |
| File and folder previews, text editing, version history, file activity and server document-app handoff | `feature/files`; `docs/SERVER-DOCUMENT-APPS.md` | Partial source: saved ordinary files and temporary online copies use QuickLook. The pending UIKit presentation/dismissal regression passed on both iOS 18.5 devices; this does not establish physical rendering or cleanup acceptance. Text editing, versions, activity and document-app handoff remain pending. Keep external plaintext handoff explicit. |
| Encrypted folders and Spaces: password unlock, optional biometric access, browsing, preview, editing, scanning, copy/move and management | `app` vault route; `core/crypto`, `core/security`, `core/sync`; `docs/ENCRYPTED-VAULTS-PLAN.md`, `docs/ENCRYPTED-SECURITY-REVIEW.md` | Pending — no implementation or tests verified. Use the compatible Web rclone-crypt profile; do not invent alternate formats or claim filename/manifest authentication. |
| Encrypted offline access and prepared background transfers | `core/sync`; encrypted-vault docs | Pending — no implementation or tests verified. Durable background inputs are ciphertext; preparation and final verification require an admitted live unlock. Generic encrypted upload byte-offset resume remains disabled until durable conditional finalization is established. |
| Folder and camera backup with date-based destinations, exclusions and pause controls | `feature/files`, `core/sync` | Pending — no implementation or tests verified. Backup queues uploads; it is not a two-way mirror and does not delete source files. |
| PDF/JPEG scan to ordinary or encrypted locations | `feature/files`; pinned scanner artifact in `apps/android/third_party` | Pending — no implementation or tests verified. |
| Android file picker/provider access and incoming shared-file workflows | `core:documentsprovider`, `feature/files`, `feature/shares` | Pending — platform-specific iOS Files/document-provider behavior needs its own native design and acceptance. |
| Video thumbnails, server notifications, Space membership and home-screen folder shortcuts | `feature/files`, `feature/spaces`, `app` | Pending — no implementation or tests verified. Map to native iOS entry points where available. |
| In-app Android release checks and verified APK installation | Android `README.md`, `feature/settings`, `apps/android/docs/APP-UPDATES.md` | Pending — Android APK installation has no direct iOS equivalent. Define an iOS distribution/update route before treating this row as applicable. |
| English, German, French, Spanish, European Portuguese and Japanese; independent app-language selection | Android `README.md`, `feature/settings`, Android localized resources | Pending — no implementation or localization tests verified. |

## Parity status rules

- Keep full parity pending until the iOS behavior exists and has named tests and current-source verification, or an explicit platform-specific reason that a behavior does not apply.
- Record iOS test status separately from Android evidence. Android tests do not validate iOS behavior.
- Mark platform equivalents as **adapted** only when the user journey and security outcome remain clear. Explain native differences in `design.md`.
- Do not claim visual parity from shared tokens or Android screenshots. Review real iOS captures from the candidate build.
- Record unimplemented features, unsupported server paths and unavailable device acceptance as gaps, not passes.


## Isolated read-only version-history core candidate

An unintegrated `FileVersionsClient` candidate reads server-retained version IDs,
dates and sizes after fresh Graph/ordinary source validation and strong-ETag
freshness checks. It has bounded strict metadata parsing and no content, restore,
COPY, delete or other mutation operation. Core run `46688071310` at `bf88cbba`
passed 320 cases, including its 16 new protocol/parser cases; the tested core
trees match `c4f36c4`. The isolated read-only screen uses the captured
account/controller, with native list/grid entry and nine UI cases. No integrated
acceptance, atomic history snapshot or current live-server compatibility is
claimed. Existing matrix results above remain historical evidence for their
exact source.

Run `46689630903` first stopped at runtime inventory. Its one setup retry reached
compilation but rejected a mutable local captured by a test closure; no hosted
cases ran. The correction uses MainActor-isolated reference state and preserves
the original transition and assertions. Later run `46696226944` at `98dc2ea`
passed Debug compilation and all 16 hosted admission/controller cases. Native UI
results were five passes, two failures, one incomplete and one unstarted case,
with no individual allowance exceedance or runner recovery. The populated strict
audit reported a named Version history title clip and two nil-element Dynamic
Type findings. The empty strict case failed before sheet entry/audit. Scene
inactivity was incomplete; unavailable history did not start. Screen export failed
after the 478.69-second allocated screen budget expired. Recovered original
populated/empty captures establish those states, not complete UI acceptance.

A 14-capture iOS/Android visual review supports a native inline title for this
secondary sheet. This isolated candidate changes only that production modifier;
it does not establish an audit fix. The explicit `screen-followup` validation
selects exactly the two existing strict audits, scene inactivity and unavailable
history. All case bodies and limits remain unchanged. The omitted five functional
UI passes and 16 unchanged hosted passes remain evidence for `98dc2ea`; full
screen-plus-hosted and hosted-only modes remain available. New native results and
full integrated validation are pending. Scope remains light/default phone with
short `Project plan.pdf` fixture text. Long literal filenames, dark/AX5/iPad,
Release exclusion and physical/live behavior remain unverified. No primary-branch
integration is claimed.
