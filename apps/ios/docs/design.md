# Raiun iOS design

## Status and audience

This document describes the SwiftUI app and the design direction for an iOS companion to the Android OpenCloud client. The intended users and product priorities are assumed to match the Android client until confirmed. See [PARITY.md](PARITY.md) for feature coverage and the latest completed test results. Historical capture reviews below retain their source identifiers. Native compilation does not establish feature parity or visual, accessibility and device acceptance. These gates remain open.

## Platform approach

Use native SwiftUI controls, navigation, typography, sheets, context menus, focus, VoiceOver, Dynamic Type and system appearance. Keep the Raiun visual identity and semantic color intent shared with Android, while allowing iOS layouts and interactions to follow iOS conventions. Do not reproduce Compose/Material controls as a web-like skin.

## Information architecture

The iOS shell has four destinations: **Files**, **Offline**, **Transfers** and **Settings**. Phone and compact layouts use native tabs; regular-width iPad layouts use a sidebar. **Files** contains account context and discovered Spaces, then browses a Space with list/grid display, folder filtering, account search, Favorites, Recents, folder creation, Rename, Copy, Move, Upload and deletion. Sign-in offers the server browser flow and an app-password alternative. **Offline** lists saved ordinary files for the selected account and opens local copies with QuickLook. **Transfers** shows foreground download/upload state and per-account history, with cancellation. Restored unfinished transfers become interrupted. Account removal cancels active work and clears that account's local data. Native recovery tests cover these boundaries. Live server and physical-device acceptance remain pending. Keep account/server context visible.

Planned screen groups from Android source:

- Sign-in, account list, account details, and server-connection settings.
- Personal files, search, favorites, recents, offline files, trash, and file details/previews.
- Spaces list, Space members, and encrypted Space flows.
- Shares, guest invitation management, and shared-resource browsing.
- Transfers, conflict decisions, and recovery actions.
- Settings for appearance, language, app lock, encrypted preferences, backup, connections, and updates where an iOS distribution route exists.
- Encrypted-folder and encrypted-Space unlock, browser, preview/editor, offline state, and management.

This screen map is an Android-derived inventory, not a claim that every screen belongs in one iOS view hierarchy. Keep platform-specific entry points native.

## Main journeys and required states

### Read-only version-history candidate

An eligible ordinary file's existing list/grid context menu opens **Version
history**. One native sheet keeps the literal file name, account, spoken Server
label and Space in the same scrollable List as metadata. Records show date and
size, including explicit unknown values and zero bytes. Opaque revision IDs
provide byte-distinct row identity, not a content link or write authority.
Record numbering describes displayed order; it does not identify a current
version. The native List exposes all records admitted by the bounded parser.

Refresh replaces prior metadata after fresh admission. Loading has Cancel;
cancelled, failed, unavailable and successful empty states differ. Empty means
no accessible records were reported, not proof that no history is retained.
Close stays in a reserved native footer. Context loss, scene inactivity and
dismissal cancel work and clear the header and records. Initial inactive
rendering does not consume the idle load opportunity. There is no automatic
retry after cancellation, failure or invalidation.

Restore, historical download, preview, sharing and deletion are unavailable.
The source freshness check does not make the metadata an atomic ETag snapshot.
Nine native journeys separate functional/lifetime checks from populated and
empty strict audits. They use real client/parsers over opt-in synthetic responses.
Run `46696226944` at isolated source `98dc2ea` passed Debug compilation and all
16 hosted cases. UI results were five passes, two failures, one incomplete and
one unstarted case. The populated audit named the large Version history title
for clipped text and reported two nil-element Dynamic Type findings. The empty
audit case failed at context-menu entry before opening the sheet. These failures
remain recorded; visible title fit in the default capture does not dismiss them.

The 14-capture review in `outputs/ios-visual-parity-20261201/VISUAL-REVIEW.md`
compares native Files/Settings and isolated Versions with Android goldens. In the
populated iPhone capture, the first record starts at y524 in an 874-point scene.
The secondary Version history sheet now uses a native inline navigation title,
as existing create forms do. Full file/account/server/Space scope, native fonts,
scrolling and persistent Close remain. This is one density change, not a proven
accessibility fix. New native appearance and audit results are pending.

The explicit `screen-followup` mode selects the two strict audits,
scene-inactivity and unavailable-history journeys. The other five UI passes and
16 hosted passes remain prior-source evidence. Full nine-UI-plus-hosted and
hosted-only modes remain available. The follow-up keeps all assertions, required
per-case PNG/AX evidence, 120-second case limits and existing phase/global limits.
The earlier screen phase exhausted its measured 478.69-second allocation. A
smaller selection does not guarantee success within the remaining budget.
Coverage is light/default phone only with short `Project plan.pdf` fixture text.
Long literal filenames, dark, AX5, iPad, Release and physical/live acceptance
remain unverified.

### Visible item Actions

Files now has a visible ellipsis Actions menu beside each list item's opening
button and in a separate footer below each grid tile's opening button. Its full
accessible label is **Actions for <filename>**, with a minimum 44-point touch
area. The controls are siblings; opening Actions must not also open a file.
The existing primary tap and long-press context menu remain. Both menus reuse
the same action builder and admission checks. FileRow text, font scaling,
filtering and Space/loading/empty branches retain their existing behavior.

This provides a discoverable route to item commands, as Android's visible item
Actions control does. It also follows Apple's [context-menu guidance](https://developer.apple.com/design/human-interface-guidelines/context-menus)
to provide main-interface access to those commands. The native Menu uses its
normal tap action to present commands; it has no custom primary action.
The reduced list text width and taller grid tiles need native default/AX5,
long-name, phone/iPad, light/dark, VoiceOver and keyboard/focus validation.

Run `46721621596` at `26077c6` records an enabled, visible 44-point Actions
element that XCTest reports as not hittable. Its accessibility tree contains
one native Button below the identified Menu element, at the same frame.
The earlier strict entry candidate required that unique child to be enabled and
hittable before one tap. Both target states were captured. Later evidence below
corrects that child-target assumption; no recognizer cause was established.

The separate `actions-layout-observe` mode compares the existing list Actions
control with its grid footer. Both use the same action builder and control
declaration. One observation records the unique outer identifier and its
native representation: a leaf, one child or ambiguous descendants. Child
fields are null for a leaf and read only for one child. Ambiguity records its
count before failure. Finite 44-point visible frames are required for the outer
control and any unique child; enabled/hittable values are recorded without
opening Actions.
It changes layout once through the existing toolbar. A grid context journey
remains the functional reference. This mode collects evidence only; it does not
replace strict screen audits or establish a working Menu. The required journeys
retain their current assertions and failures.

Run `46736482873` at `f3679af` passed the list/grid observation in 42.349 seconds,
but its grid context reference failed in 107.012 seconds before history opened.
The observed outer Actions control was nonhittable in list and hittable in grid;
its anonymous child was nonhittable in both. This does not establish a product
cause or working Menu. Native video shows the toolbar popup before the context
input and a preview-refusal message afterward. Its frame gap from 85.842 to 91.547
seconds spans the press, so the exact touch state is unknown.

The two selected grid routes now require the unique native `files.view-toggle`
menu entry before selecting Grid once, then use a five-second XCTest wait for
that entry to disappear. The persistent `files.view-history` toolbar host is not the absence
target. Dismissal failure captures native PNG/AX and fails without another action.
The context route also captures immediately before its original long press.
No gesture, fallback, retry, audit or 120-second allowance changes. This is a
readiness/evidence correction, not proof that accessibility absence always means
the rendered popup has disappeared. Run `46741928302` at `0309f4c` passed both
selected cases: grid context 37.657 seconds and observation 29.320 seconds, with
clean prepress/history captures and no allowance or recovery. The repeated Actions
state is list outer=false/grid outer=true, while both anonymous children are
nonhittable. No Actions input or strict audit was selected by that run.

The next List-only composition candidate moves the existing context menu from
the primary Button to its enclosing HStack. It retains the same row long-press
commands and primary tap; grid and all command/admission guards are unchanged.
This tests a sibling interaction hypothesis, not a proven List overlay cause.
The interaction test now taps the uniquely identified/labeled outer Actions Menu
only when enabled, hittable, 44-point and fully within the usable viewport. Child
state stays diagnostic; exact child/outer frame equality and child hittability
are not interaction preconditions. Identity, history action/navigation, Close,
metadata and strict `.all` assertions remain. A false outer hittability value
still fails without another target or fallback. Native validation is pending.
The isolated push/manual default returns to the existing four-case `actions-menu`
selection, including real Actions/audits and mandatory list/grid context references.
The read-only observation remains manually selectable. No case, wait or budget is
added by this experiment; the earlier readiness checks remain.

Run `46746411093` at `d7fb894` completed all four cases: List and Grid context
references passed; both strict cases failed the outer Actions hittability guard
before tap or audit. Their actual PNG/AX show the enabled 44-point Menu fully
visible without a foreground obstruction. The row relocation did not establish a
fix or the physical input owner. No allowance or runner recovery occurred.

The next paired DEBUG observation keeps that source composition and adds an
identical noninteractive background anchor to the fixed sample Menu in each
layout. One queued post-layout query per layout uses its actual window frame and
public UIKit hitTest with a nil event, retaining bounded numeric/Boolean facts
and coarse public roles only. It never dispatches input, forces layout, changes
an existing control or retries a result. Two fixed cache checkpoints (at most
16 KiB combined) must associate with the separate native PNG/AX/frame captures;
missing, stale, capped or mismatched records fail the diagnostic honestly. An
early Grid sample may precede normal reveal scrolling and remain inconclusive.
Hit-test overrides, added hierarchy and checkpoint I/O can affect timing; this
cannot prove an overlay, real tapping defect or renderer behavior by itself.
The isolated default returns to existing `actions-layout-observe`; manual
`actions-menu` and unchanged required strict `.all` routes remain available.
No selected method, allowance, wait, gesture, audit or phase budget is added.

Run `46706642061` at `cc27622` completed all four prior follow-ups: lifecycle
and unavailable-history passed; both strict cases failed at context-menu entry
before either audit. There were no test-allowance errors or runner recoveries.
Retained captures show a readable inline title. This does not clear the old
audit failures or establish the context recognizer's cause.

The two screen-audit methods now explicitly open the visible production Actions
menu, with no fallback after a failed long press. Their content assertions and
strict `.all` audits remain. Functional/lifetime cases retain the context route.
The isolated `actions-menu` mode selects these two audits plus the existing list
refresh/close and grid context-menu journeys. All four results and per-case
PNG/AX evidence are required. Previous follow-up, all-screen-plus-hosted and
hosted-only modes remain available. Limits remain 120 seconds per test,
600 seconds per phase, 23 minutes per script and 25 minutes per job. This is a
product discoverability change with pending layout/audit validation, not a
verified fix for failed native presses or menu animation waits.

Run `46715553096` at `821216` passed both existing list/grid context journeys.
Both strict cases found the visible Actions control and its exact label, then
failed its hittability assertion before tapping or auditing. The diagnostic now
captures native PNG/AX and fixed target/frame/enabled/hittable state before that
unchanged assertion. These observations are sequential and can affect timing;
a later hittability pass alone is not a product fix. The strict audit must still
execute, and its result must be reported separately.

1. **Connect:** enter a server address and use the native browser flow, or select the app-password alternative. Current source uses AppAuth/PKCE, returns to Raiun and selects the new account; native integration acceptance is pending. Include cancellation, invalid server, browser-return failure and expired-session recovery.
2. **Browse and act:** browse account/Space content, filter the current folder, or search the account. Download ordinary files to Offline and preview saved copies with QuickLook. Use separate native forms for Rename, Copy, Move and Upload, with account/Space context, name validation and cancellation. Search, Favorites and Recents entries must pass a fresh location check before the app shows their folder. Favorites identifies saved versus checked membership; Recents identifies local preview presentation history. Synthetic UI tests cover selected edit/cancel journeys; live mutation acceptance remains pending. Online Preview now has source for a file context action, in-place cancellable progress and a shared native QuickLook viewer. It creates no Offline entry. Failed temporary cleanup remains visible and retryable. Native execution, appearance and accessibility checks are pending. Conflict resolution remains pending.
3. **Share:** the native item Sharing sheet inspects reported ordinary/public OCS share metadata and keeps item/account context visible. It provides protected view-link creation, explicit Copy, Revoke confirmation and internal user/group selection with view/download grants. A failed or unconfirmed refresh retains read-only metadata and blocks further changes until another check. Hosted integration tests passed; UI failures and live acceptance remain open in [PARITY.md](PARITY.md). Permission changes and guest invitations remain pending. Guest recipients use the server web client. Opening management must not send an invitation.
4. **Use an encrypted location:** not implemented. Any future unlock, browse, preview, queue, lock or offline flow needs a separate approved storage and key lifecycle design.
5. **Back up:** choose source and destination, set exclusions and schedule behavior, pause or resume, inspect queued work, and recover from permission or network failure. Explain that backup queues uploads and does not mirror deletions.
6. **Configure a connection:** select a local HTTPS route or certificate identity, scope it to exact origins, review the saved choice, and fail visibly when the route or trust checks fail. Never offer an HTTP or certificate-check bypass.

Every applicable screen needs loading, empty, error, success, disabled, cancellation and recovery states. Preserve the account/resource context when showing destructive actions, permission failures or transfer errors.

## Visual system

### Source of truth and neutral colors

The shared semantic reference is [`design/raiun/tokens.json`](../../../design/raiun/tokens.json), documented in [`design/raiun/DESIGN-SYSTEM.md`](../../../design/raiun/DESIGN-SYSTEM.md). It is a draft shared vocabulary, not proof of conformance. Use system appearance by default and map semantic roles into SwiftUI colors. Preserve neutral content panels; use status colors only for status cues and do not rely on color alone.

| Role | Light | Dark |
| --- | --- | --- |
| Canvas | `#F6F8FA` | `#11181C` |
| Surface | `#FFFFFF` | `#192327` |
| Inset | `#F1F4F6` | `#212D32` |
| Border | `#DCE3E7` | `#34464E` |
| Control border | `#7B8C95` | `#7A919C` |
| Text | `#192B32` | `#EDF3F6` |
| Muted text | `#52636D` | `#ADBEC6` |
| Primary | `#00677F` | `#83D1E5` |
| Focus | `#00677F` | `#83D1E5` |

The draft spacing scale is 4, 8, 12, 16, 24, 32 and 48 points; control and panel radii are 8 and 12. Treat these as starting semantic values. Prefer native sizing and hit-area behavior where that improves accessibility.

Android's current `OpenCloudTheme.kt` maps these semantic roles to Material 3 light/dark schemes and Android native controls. Its actual control outlines are stronger than the draft's quiet border. The iOS mapping must be reviewed separately for contrast, control states and native appearance.

### Account accents and crest

Android uses a stable account-ID-derived accent by default and permits a local per-account choice: Teal `#00677F`, Jade `#267A68`, Purple `#7057A5`, Rose `#A94F6D`, Amber `#9A6416`, Blue `#345B9E`, Forest `#34634D`, and Plum `#843E75`. Use the same named palette where practical. Keep other content surfaces neutral. Use account color as identity context (for example, a compact account mark and selected-account treatment), not as the color for status. Account names and server context remain authoritative; do not use color alone to identify an account. Maintain readable text contrast and adapt markers for dark appearance.

Use the source marks [`design/raiun/cloud-crest.svg`](../../../design/raiun/cloud-crest.svg) and [`design/raiun/wordmark.svg`](../../../design/raiun/wordmark.svg). Preserve their paths and colors; do not redraw, stretch, or recolor them. The crest uses `#A9B8E8`; the wordmark uses `#405080`.

The iOS `AppIcon.appiconset` uses the unchanged crest on Android's `#182326` launcher background. It is a square, opaque 1024×1024 RGB PNG; iOS supplies the corner mask. The original 108-unit SVG canvas provides the margins. Regenerate with `python3 apps/ios/scripts/generate_app_icon.py` from the repository root, or append `--check` to compare without changes. The command uses an existing `rsvg-convert` installation; version 2.63.4 was used for this asset. Ordinary builds use the committed PNG. Local raster review is complete; native Home Screen appearance and asset compilation remain pending.

## Accessibility and privacy

- Meet WCAG 2.2 AA mapped to native iOS behavior. Review VoiceOver labels/order, Dynamic Type and reflow, contrast, visible focus for keyboard use, and touch target size.
- Pair status color with text or an icon/shape cue. Announce validation and transfer changes accessibly.
- Keep labels persistent; do not use placeholders as the only field labels. Put validation beside the affected field.
- Keep destructive actions explicit and confirm irreversible changes. Keep account and resource scope visible at decision points.
- Avoid sensitive file names or content in notifications, screenshots, diagnostics and error text unless the user explicitly chooses that exposure.
- Store OAuth credentials and encryption material in the appropriate iOS protected storage. Never persist a vault password or unlocked key as a convenience fallback. Document iOS storage and backup boundaries before implementing these flows.
- External-app export of decrypted content must be a deliberate, explained handoff with a clear cleanup limitation.

## Capture and review plan

Run `46149370538` exported native screenshots and hierarchies. The reviewed phone browser, dark settings and tablet browser retain native navigation and neutral surfaces. Large text wraps file names; the fixed icon column was too narrow. Search placeholder contrast was weak. The local revision uses a persistent search label, shared muted-text colors and a scaled icon column. Folder icons use the teal content accent, matching Android browser captures. These revisions require a new native capture and audit. Do not use Android captures as iOS evidence. Complete the following capture set with synthetic account/file data:

1. Sign-in, account choice and server-connection settings.
2. Personal list, file preview, empty state, error state, and search results.
3. Spaces and shares, including guest sender management without a native recipient-opening path.
4. Offline saved-file list and QuickLook preview; transfer progress, cancellation, interrupted history, and failure/recovery.
5. Encrypted-location unlock, locked/offline state and decrypted preview, with synthetic content only.
6. Backup setup, exclusions and paused/failed state.
7. Settings and account-color selection.

Review light and dark appearance on a compact iPhone and a larger iPhone. Check default and large Dynamic Type, and perform VoiceOver and keyboard/focus passes. The current audit reports Dynamic Type unsupported at default size and a contrast failure at large size, without identifying the element. Large-text screenshots show actual scaling, but do not establish an audit pass. Both failures remain open. Record device/simulator, OS version, build identity, route, state and capture path with each review. Mark unrun combinations pending. Screenshots are visual evidence only; they do not prove network, TLS, credential, encryption, backup or accessibility behavior by themselves.

## Evidence and related sources

- Android feature baseline: [`apps/android/README.md`](../../android/README.md).
- Android architecture and trust boundaries: [`apps/android/docs/CURRENT-ARCHITECTURE.md`](../../android/docs/CURRENT-ARCHITECTURE.md).
- Android mapped shared design: [`apps/android/docs/SHARED-DESIGN.md`](../../android/docs/SHARED-DESIGN.md).
- Android connection policy: [`apps/android/docs/SERVER-CONNECTIONS.md`](../../android/docs/SERVER-CONNECTIONS.md).
- Android sender-only guest boundary: [`apps/android/docs/OPENCLOUD-9.md`](../../android/docs/OPENCLOUD-9.md).
- Android encrypted storage limits: [`apps/android/docs/ENCRYPTED-VAULTS-PLAN.md`](../../android/docs/ENCRYPTED-VAULTS-PLAN.md) and [`apps/android/docs/ENCRYPTED-SECURITY-REVIEW.md`](../../android/docs/ENCRYPTED-SECURITY-REVIEW.md).
- Android backup behavior: `apps/android/feature/files` and `apps/android/core/sync`.

Visual references in the repository root (`docs/screenshots/android-files-list.png`, `android-files-grid.png`, `android-light.png`, and `android-dark.png`) show Android only. They help identify information hierarchy and visual tone; they are not iOS captures or a pixel-level target.

## Reviewed native capture evidence

Source: `7edf9e2e8a7ff6441088aac2c595df4063f2a35a`. Build: [GitHub run 46149370538](https://github.com/phillip9933/raiun/actions/runs/46149370538), Xcode 16.4, iOS 18.5. Use `--ui-testing --ui-theme light` or `dark` on the CI simulator; only synthetic accounts and files are present. The separate large-text phase sets the simulator's system content size.

The artifact attachment manifests map capture names to files. Reviewed names: `light-files-synthetic`, `dark-settings-synthetic`, `light-accessibility-text-files-synthetic` on phone; `light-fixture-launch-synthetic` on tablet. Review found the contrast and icon-width issues above. Tablet diagnostics show nested tab controls with identical labels and frames. Test selection now requires a hittable exact-label control and rejects different-frame ambiguity. The browser root identifier previously replaced the search field identifier; it has been removed. Search and destination assertions remain.

Android comparison uses the rendered `file_browser_DEFAULT_TABLE_0_false.png` and `settings_dark.png` in Android's `app/src/test/snapshots/rendered/`. Accessibility-tree diagrams are not visual references. Native iOS tabs, system backgrounds and large navigation titles intentionally differ from Android. Feature coverage and screen-reader acceptance are incomplete.

## Native review at 875288f

Run 46196813794 supplies actual iPhone and iPad captures, including iOS 26.5’s native rounded navigation and tab controls. Teal folder/file icons, readable metadata and native grouped settings preserve the Android visual language while using platform navigation. Search keyboard dismissal was missing on phone; the follow-up adds Search/Done dismissal and interactive scroll dismissal. Large accessibility text visibly scales and wraps; phone list tests must scroll to reach later entries. The older runtime’s nil-element Dynamic Type audit failure remains unresolved; three Debug-only semantic-text reference screens isolate plain, navigation and tab wrappers without changing or filtering the production audits. Native validation of these follow-ups is pending.

## Upload confirmation and native checks — 29 November 2026

Files now offers Add → Upload file. Confirmation shows account, server, Space and folder before opening the native single-file copy picker. A file name can be edited before admission; existing destinations are refused rather than silently overwritten. Preparation reports copied bytes. The local foreground-progress candidate reports body bytes sent and a percentage in Transfers, using the actual native upload callback. At 100% sent, the row says Waiting for server confirmation; only the validated response marks the upload complete. Empty bodies keep an indeterminate indicator rather than a fabricated percentage. Cancellation remains available. Keep-open guidance is explicit because background transfer is not implemented. Failed cleanup retains an exact private-copy receipt and exposes a retry action, including after account removal. Provider originals are not removed. Native compilation, callback delivery, progress appearance and accessibility for this candidate remain unverified; physical provider and live-server acceptance remain pending.

At `c3eb012`, rename edit/cancel and search keyboard dismissal passed on iOS 18.5 phone/tablet and iOS 26.5 phone. Large-text Files navigation/auditing passed on iOS 26.5. iOS 18.5 Dynamic Type audits and Settings contrast remain failed; simple reference screens narrow the investigation but do not waive product requirements. Native captures and reports are retained in run `46199532507`.

## Copy and move confirmation

Item context menus now open separate native Copy and Move sheets. The sheet keeps source context visible, starts at the selected Space root, supports independent folder navigation and choosing another Space in the same account, and lets the user edit the destination name. A second confirmation shows the resulting destination; existing files are never silently replaced. Source navigation remains unchanged while browsing destinations. Busy/error/cancel states are explicit; completed-server operations are not presented as rolled back after cancellation. Secondary labels use the same contrast color as the corrected Settings screen. Native captures and live server acceptance for these screens remain pending.

## Adaptive iPad navigation — 29 November 2026

The iOS 18.5 tablet recording at `15684ec` shows compact tab labels that remain at the same size during the Dynamic Type audit. Regular-width iPad layouts now use a native NavigationSplitView sidebar with body-sized Files, Offline, Transfers and Settings links. Phone and compact layouts retain their native tabs. The reference audit uses the same navigation shell as the app. Native compilation, selection, large-text captures and accessibility audits for this change remain pending.

The next system-picker check waits up to 30 seconds for the same native Cancel control. The retained iOS 18 recording shows first-presentation content arriving near the previous 10-second deadline. This is a controlled readiness check, not a confirmed picker fix; it retains both cancel/reopen cycles and does not retry taps. Product accessibility audits now collect all findings without waiving any category or issue.

## Account-wide search

The Files toolbar separates **Search account** from the existing **Search this folder** field. The search sheet shows its account and server, a native text field and a list of results with Space names. Empty, progress, unsupported, retry and result-limit states are explicit. Each result offers **Show in folder**; the app checks its current location before returning to the ordinary browser. Closing cancels outstanding work. Native result captures, large-text/VoiceOver checks and live search acceptance remain pending.

## Accessibility follow-up at e7287fb

The tablet sidebar reference no longer reports Dynamic Type failures, but it reports contrast against a title frame that includes its icon. Native captures show black title glyphs on a pale background. The follow-up separates decorative icons from title text in the sidebar and preserves native selection colors; this is a geometry investigation, not a verified contrast fix.

The full Settings audit identifies a clipped Theme value and About text during its size sweep. The follow-up uses inline native theme choices and one intrinsically sized About row with separate accessible text/link children. Server text gains a meaningful “Server” accessibility prefix. These changes await native verification. The full Files audit still reports unidentified Dynamic Type and clipping findings. Tablet video shows five visible, scaling, wrapping rows; that observation does not clear the audit failures. No category or issue is waived.

Search uses a single-line query field with the body text style and intrinsic height for Dynamic Type. Long queries scroll horizontally. Return submits without adding a newline and dismisses the keyboard. The bottom Close button also uses the body text style. Native tests retain exact query, keyboard dismissal, empty and matching result checks, plus a separately observed maximum system text size. The earlier multiline field inserted a newline instead of submitting in the iOS 18.5 run at b6ebf438. This correction requires new native visual and accessibility review.


## Compact Files toolbar

The Files toolbar keeps Search account and Add directly visible. The explicit
View and history menu contains Recents, Favorites and the List/Grid choice.
The earlier five-action toolbar moved Add into an automatic overflow menu on
the iOS 18.5 phone at b6ebf438. Native journeys now require the direct Add action
and navigate through the explicit menu for history. Action permissions and
account boundaries are unchanged. New captures and accessibility checks are pending.


## Settings label sizing

At b6ebf438, the isolated About section passed on all three runners. The Add
account label produced a named clipping finding on both phones. Its accessible
text frame included the symbol, while the visible text started after the symbol.
The control now separates its decorative image from body text with intrinsic
vertical sizing. Theme also has an explicit body-sized, wrapping label and
Debug geometry measurement. The iOS 18 Appearance failures remain unresolved;
this label correction requires a fresh strict audit. Picker choices, selection
and account actions are unchanged.

The recovered iPhone SE capture at `b53e38b` shows a smaller About heading than
the other Settings headings. About now uses the native section-header font,
with its existing wrapping and color. The same capture and hierarchy show
Source and support fully visible as a Link. The scrolled test had searched only
for a Button. It now accepts either observed native role with the same label,
full visibility checks and strict audit. The isolated About probe uses the same
role query. These changes need native validation;
they do not clear the separate contrast and Dynamic Type findings.


## Public-link form audit follow-up

The b6ebf438 captures identified low-contrast default section text and a
server-only accessibility value in the link form. Headers, footers and prompts
now use the existing adaptive muted-text color. The server value has a Server
prefix for assistive technology. Captions, the expiration label and the create
action use intrinsic vertical sizing. Create remains disabled until valid.
Native audits and light/dark captures must verify these corrections. The
creation failure remains under investigation with fixed-stage diagnostics;
password entry and system password services are unchanged.

The recovered SE hierarchy at `b53e38b` places the internal-recipient query
partly under the persistent Create action. The field was reported hittable,
but the single tap did not give it keyboard focus. The test now uses measured
scrolling to place the full field between navigation and the action area before
the tap. It checks enabled state and keyboard appearance before typing. This
corrects the test's visibility assumption; native verification remains pending.


## Primary file opening

Tapping an ordinary file in either list or grid now starts the existing temporary
Preview flow. Folder taps still navigate. Details remains an explicit context
action, and Save offline remains a separate choice. The same account and
resource checks govern both tap and context-menu Preview. Native verification
of the tap route remains pending.


## File names at maximum text size

Recordings from b6ebf438 show that the decorative file-icon column grew to
roughly 100 points at large accessibility sizes. That reduced the width for
file names and split even Documents across lines on the phone. File-row icons
now use a fixed 26-point symbol in a 34-point column. They remain decorative
and hidden from assistive technology; title and metadata text retain their
full Dynamic Type range. The primary file area remains a touch target; the
separate visible Actions control has its own target.

A separate maximum-system-text journey scrolls through the actual Files list
and checks that every title and caption becomes fully visible. It also checks
text heights and captures each row for visual review. No app font override is
used. This verifies readability separately from the existing strict audits;
it does not waive the unresolved nil-element iOS 18 findings or establish
VoiceOver acceptance. New default-size and maximum-size captures are pending.

At `98009d5`, the iOS 18.5 phone maximum-text journey alternated scroll
directions around Notes despite enough viewport height for the row. The test
now uses a slow drag and a short endpoint hold, with measured navigation
attachments. The same twelve-drag bound and full row/title/caption visibility
checks remain. Native verification of this gesture correction is pending; it
does not clear the strict accessibility failures.

SE run `46630296597` at `48ccdfd` has a different limit: Notes is 347 points
high, while the usable list viewport is 285.5 points high. The fixed folder
search and large navigation title leave too little room above the tab bar.
In list mode, the existing folder-search label and field now scroll as the
first list row. Grid mode keeps its existing search position. The list remains
mounted for empty filter results, so editing does not replace the query field.
The maximum-text journey retains full row/title/caption checks and restores the
unchanged folder query before its final comparison. Native visual, focus and
strict-audit validation of this change is pending.


## Internal people and group sharing

Sharing now has a separate People and groups section. Share with people opens a
native form that identifies the account, server, Space and item. Search is an
explicit action and returns only its first page; the form asks users to refine
the query for other matches. A result shows its name, person/group kind, exact
recipient ID and available additional details. Selection does not create a grant.
Create share explicitly requests view/download access for the selected result.

Direct supported grants have a separate Revoke share confirmation. Public links
retain their own Create protected link, Copy link and Revoke link actions. Both
flows block competing work and require a fresh checked list after uncertain
results. Other shares and Space membership can still grant access.

The form uses native scrolling, scalable text and bottom Create/Cancel controls.
Compilation, real captures, accessibility audits and live recipient/grant
acceptance for this new integration remain pending. The existing public-link
test fixture must refuse internal recipient search before credentials; it is
not a positive internal-sharing server fixture.

## Search columns and sheet controls — 1 December 2026

At `98009d5`, the maximum-text Search capture draws a wrapped filename to the
left of its title column. The result now uses the ordinary Files row pattern:
a compact decorative icon and an expanding text column. Text keeps its full
Dynamic Type range. Phone18 run `46617646643`, tested merge `9777d3e` with the
iOS subtree equal to `26a2c87`, shows the filename and both captions aligned
inside the text column, with no result-row clipping finding. This is scoped
iOS 18.5 phone evidence, not validation across every runtime or screen width.

The same run identifies the query field's remaining sizing error. At maximum
text size, its raw line is 65 points high and its padded frame is 91.667 points,
but the outer background is still 48 points. SwiftUI and scene categories agree
before the audit; the scaled line minimum is 67.667 points. The outer minimum
now includes that scaled line and the existing two 12-point insets, while
retaining the 48-point minimum at smaller sizes. The native navigation title
also visibly truncates Search account. It now reads Search; the account name,
server and account-search field keep the scope visible. Native font scaling,
query submission and strict audits are unchanged. Phone18 run `46630296597`,
tested merge `48ccdfd`, confirms the background now matches the 91.667-point
padded field and Search is fully visible. The query clipping finding and five
Dynamic Type findings remain; these corrections do not establish an audit pass.

The larger field reduces the fixed-header result viewport to 216.333 points,
while the result text column is 236 points high. The actual capture hides part
of Show in folder under the persistent Close panel. Search now places the
existing account/query header and results in one native List. The header keeps
its 16-point padding, with no added row inset or separator. A bounded
maximum-text journey must expose the full title, Space and action above Close,
then return to the unchanged query before the existing strict audit. Close
remains persistent. Native validation of this scrolling change is pending;
the query audit cause remains unresolved.

Close controls in Search, Favorites, Recents and Sharing now use native opaque
neutral fills with inverse system text colors. Prior captures measured strong
text contrast, but only 1.52:1 between the gray control surface and its panel.
The new style needs native light/dark captures and unchanged strict audits.
It is not an accessibility acceptance claim.


The explicit Actions dialog candidate follows the inconclusive hit-owner retry
`46755296724` at `eb437c5`: both selected UI cases passed, but both probe records
reached their 16-link ancestry cap and Grid sampled before its normal reveal.
No hit owner or original Menu cause was established. The candidate replaces the
shared List/Grid Menu entry with the same 44-point identified native Button and
anchored confirmationDialog. Context long presses retain their existing actions.
A small adapter emits actual text Buttons for the dialog while preserving icon
labels, roles, dispatch and disabled checks for context actions and Favorites.

Each dialog captures one immutable account/generation/Space/folder/item snapshot
and nonce. Any browser-store publication conservatively dismisses it before data
assignment; inactive scenes and disappearance also clear it. A selection consumes
only that nonce and rechecks the full byte-bound context after State mutation,
before invoking existing service guards. Old dismissal/selection callbacks cannot
clear a successor or act on a newly selected account. The dialog snapshot is not
an authentication or service admission. Delete still opens its existing separate
confirmation; opening Actions never performs a server operation.

The focused actions-menu selection now requires seven presentation-guard hosted
cases and five native cases in separate result phases after one combined build.
Both original List strict `.all` journeys and List/Grid context references remain;
a Grid Actions Cancel/reopen/history/Close journey is added. Original assertions,
full geometry/hittability, metadata and file integrity checks remain, with no
alternate target, coordinate input, retry, audit filter or allowance increase.
Actual native action/Cancel identifier propagation remains unverified; pre-action
PNG/AX captures preserve any refusal. Source/native/Release acceptance is pending.
No further probe query or cap increase is part of this product candidate.
