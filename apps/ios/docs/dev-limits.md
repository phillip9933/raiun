# Development limits

## Validation status

See [PARITY.md](PARITY.md) for current native results and pending candidates. Historical entry-specific results below retain their source identifiers. A current Release artifact must pass fixture-exclusion inspection before distribution. UI and accessibility failures remain open; no signing, live-server or physical-device acceptance is claimed.

## DEV-LIMIT(IOS-001): synthetic UI-test fixtures

- **Type:** functional test fixture.
- **Purpose:** Native UI journeys without a server account.
- **Location:** `App/UITestFixtures.swift`, `App/AppStore.swift`, `App/AppStoreSearch.swift`, `App/RaiunApp.swift`.
- **Release behaviour:** No synthetic account or capture overrides.
- **Control:** Fixture entry points and arguments are compiled inside `#if DEBUG`.
- **Verification:** Release bundle inspection passed on all three lanes at `2c48cd5`; the current `62a0aa2` iOS 26 unsigned Release Simulator/device-SDK builds and bundle inspections also passed. iOS 18.5 phone/tablet tests completed; iOS 26 app tests failed compilation and iOS 27 app/test compilation failed. This is not a signed distribution or physical-device install result.
- **Status:** Open; Debug-only.

`--ui-testing` installs a fixed synthetic account, Space and file list using the reserved `.invalid` domain. Fixture mode skips saved-account restoration and blocks account refresh network work. UI fixtures do not use a personal server or Keychain credential. Ordinary fixture launches report the account-wide Search sample boundary without sending a request. The separate IOS-009 opt-in uses in-memory protocol responses; neither route establishes live-server acceptance. `--ui-theme light|dark` selects Debug capture conditions only. Text size is controlled by the Simulator system setting, so accessibility audits can change it. The earlier forced large-text modifier has been removed. Fixtures are not server responses and do not establish protocol acceptance. The initial CI large-text audit timed out; the accessibility audit reported Dynamic Type unsupported.

## DEV-LIMIT(IOS-002): Offline and Transfers screens

- **Type:** Previously placeholder screens; source implementation now exists.
- **Location:** `App/LibraryViews.swift`, `App/FileLibrary.swift`, `Sources/RaiunCore/FileDownload.swift`, `Sources/RaiunCore/OfflineCatalog.swift`.
- **Resolution:** Implemented foreground ordinary-file download, account-scoped Offline catalog, local QuickLook, transfer progress/history/cancellation and interrupted-state restoration.
- **Verification:** Catalog/download core coverage passed in the 299-case core suite at `62a0aa2`; each completed iOS 18.5 phone/tablet lane also passed 136 hosted cases with two explicit Simulator protection skips. Live-download and physical-device acceptance remain pending.
- **Status:** Resolved in source; unverified.

This is a foreground flow only. It does not implement uploads, background transfer, automatic resume, vault files, online QuickLook, or Files-provider integration. Offline removal deletes the local saved copy only.

## DEV-LIMIT(IOS-003): Debug URLProtocol adapter

- **Type:** Test transport injection seam.
- **Location:** `Sources/RaiunCore/HTTPTransport.swift`, `URLSessionTransport.init(testProtocolClass:)`; `Sources/RaiunCore/FavoriteActionTransport.swift`, `FavoriteActionTransport.init(server:testProtocolClass:)`; `Sources/RaiunCore/PublicLinkActionTransport.swift`, `PublicLinkActionTransport.init(server:testProtocolClass:)`; `Sources/RaiunCore/InternalShareActionTransport.swift`, `InternalShareActionTransport.init(server:testProtocolClass:)`.
- **Control:** The stored protocol-class list, initializer, and URLSession configuration injection are all inside `#if DEBUG`. Release has no initializer or injection branch.
- **Purpose:** Allow deterministic transport tests through Foundation `URLProtocol` fixtures.
- **Verification:** The transport fixtures are included in the 299 core cases passed on all four reported lanes at `62a0aa2`. The inspector checked seven explicit UI-fixture markers for Debug presence and Release absence at `2c48cd5`; it does not inspect the `testProtocolClass` URLProtocol injection initializers, so exclusion of those specific adapter seams remains pending. At `62a0aa2`, iOS 26 Release build and bundle inspection passed, but its app tests did not compile; iOS 27 app/test compilation failed.
- **Status:** Open until current Debug/Release builds and artifact inspection confirm the boundary.

## DEV-LIMIT(IOS-004): Debug OAuth refresh executor

- **Type:** Test-only refresh injection seam.
- **Location:** `App/OAuthSession.swift`, Debug convenience initializer and executor.
- **Control:** The injected executor and branch exist only under `#if DEBUG`. Release always calls AppAuth.
- **Purpose:** Test token rotation, storage failure, cancellation and late callbacks with synthetic auth state.
- **Verification:** OAuth session coverage passed in the 136 hosted cases on each completed iOS 18.5 phone/tablet lane at `62a0aa2`; Release bundle inspection passed on the earlier `2c48cd5` lanes. Binary-level exclusion inspection for the Debug executor remains pending.
- **Status:** Open until native validation confirms the boundary.

## DEV-LIMIT(IOS-005): Debug accessibility references and geometry

- **Type:** Test-only diagnostic screens and passive geometry collection.
- **Location:** `App/AccessibilityProbeView.swift`, `App/SettingsSectionProbe.swift`, `App/SettingsView.swift`, `App/SettingsSections.swift`, `App/SettingsProbeGeometry.swift`, `App/SearchView.swift`, `App/SearchProbeGeometry.swift`, `App/RaiunApp.swift`, `UITests/AccessibilityProbeTests.swift`.
- **Control:** The screens, argument parsing and metrics collection exist only under `#if DEBUG`. Reference screens require both `--ui-testing` and `--ui-accessibility-probe plain|navigation|tabs|list|rows|rowsOneDynamic|rowsOneNotes|search|browserStandalone|browserShell|rowsFivePlain|rowsFiveIdentified|settingsAccounts|settingsAppearance|settingsAbout`. Passive full Settings collection requires `--ui-testing`, the store's synthetic-account mode and an account list equal to the fixed `UITestFiles.account` fixture. It uses the ordinary Settings route, with no new screen or launch option. Passive Search collection requires paired `--ui-testing --ui-search-results`, synthetic store mode, the exact fixed fixture account list and a Search context for that same fixture account. Release opens the normal app and the measurement modifiers return the original view.
- **Purpose:** Compare the same semantic body and caption text without navigation, with `NavigationStack`, and with the same adaptive navigation shell as the app (phone tabs or regular-width iPad sidebar). Additional constituents isolate a semantic List, actual file-row buttons/context menus, and the search field/toolbar. `rowsOneDynamic` uses `List([referenceFolder])` with the same single folder, Button, FileRow, context-menu actions, navigation and styling as the unchanged static `rows` control; this isolates data-driven List composition without changing row count or content. `rowsOneNotes` uses the actual item with ID `notes` from `UITestFiles.items` in the same single-item dynamic List, Button, FileRow, context menu and NavigationStack style. Its expected title is “Meeting notes – November.txt” and caption is “9 KB”. This control distinguishes long or multiline content from the five-row composition and viewport boundary; it does not change product layout. Two composition references use the actual `BrowserView`: `browserStandalone` in a `NavigationStack`, and `browserShell` in `AppNavigation`, without the product RootView wrappers. Two five-row references compare the same synthetic files with and without the browser accessibility identifiers. Three Settings references use the actual shared Accounts, Appearance and About section views in an isolated `Form`/`NavigationStack`, retaining all product styling and the same inactive sample-account removal button. Each of the fifteen references has a separate strict `.all` audit. Existing full Settings top and scrolled audits remain unchanged; section probes supplement them. A section can still scroll at extreme sizes, so per-category geometry is evidence of residency, not an assumption that all content fits.
- **Data:** No saved-account restoration, Keychain access or network requests occur on the reference route. Only the two actual-browser modes invoke the paired `--ui-testing` fixture branch of account restoration. The other thirteen references do not restore account state. At most 32 synthetic category/font records are written to each `Library/Caches/AccessibilityProbes/<mode>.json` file, with a 64-KiB file limit. The app also writes these records to its diagnostic log. Records contain no user text or credentials. They do not change the audited accessibility tree. The three Settings modes additionally record actual named layout frames from transparent, noninteractive backgrounds outside the accessibility tree. Reference measurement is enabled only in those explicit paired Debug routes; its modifier returns the original view in Release. At most 256 category/layout events are saved to each `Library/Caches/SettingsSectionGeometry/<mode>.json` file, with a 256-KiB file limit. Each event includes fixed synthetic field names, frames in global coordinates and scene viewport/category metadata; no account text or credentials. These observations do not scroll or alter font sizes. Cache files can be removed with the disposable test app.
- **Full Settings comparison:** The same bounded trace and fixed names now also measure the ordinary synthetic Settings Form, including its Form bounds, section headers, About content bounds and existing field bounds. `settingsFull.json` uses the same 256-event/256-KiB limits and schema. The existing `atEventLimit` flag reports either limit; a byte-limited snapshot retains only complete accepted events. Named-layout callbacks record measured frames; category-change records can precede the next layout and must not be treated as settled geometry. CI preserves separate snapshots after ordinary and large-text native journeys in `settings-section-geometry/` and `settings-section-geometry-large-text/`. The latter explicitly labels the three isolated section traces as prior-phase controls and requires the full Settings file to have been modified after that native phase started; observed and required timestamps are retained. Each app launch starts a fresh full trace; the snapshots describe the last Settings session in each phase. No real account is admitted, and no font, scroll position, accessibility node or strict audit is changed. Native collection and comparison remain pending.
- **Search comparison:** The same bounded writer records `searchFull.json` from the ordinary paired synthetic Search route. Fixed frame names measure Search content, header, raw/fixed/line-frame/padded/background query stages, results List and result icon/title/Space/action/column/row. The optional numeric `metrics` field records only `queryLineMinimum`, the actual scaled minimum; empty metrics are omitted from existing Settings events. SwiftUI category, UIKit category notification, scaled-value and named-layout callbacks retain the scene category and viewport. A category notification can precede layout and is not proof that frames have settled. No query value, result name, account text, URL, credential or user content is logged. Each Search session starts a fresh trace within the existing 256-event/256-KiB limits. CI keeps independent snapshots after ordinary and maximum-text native phases in `search-geometry/` and `search-geometry-maximum-text/`; Settings exports retain only their four named files. The maximum Search snapshot requires the Search file to have been modified after that native phase started; observed and required timestamps are retained. A stale file fails export instead of being relabeled as current-phase evidence. No new route, account admission, font override, input action or strict-audit change is introduced. Native collection and comparison remain pending.
- **Verification:** At `62a0aa2`, each iOS 18.5 phone/tablet UI suite had 16 passes and 20 failures, and each large-text suite had two failures. Maximum-text Search failed before audit on the phone because native Select All was unavailable for query replacement; the tablet reached and failed the strict audit. iOS 26 app tests failed compilation and iOS 27 app/test compilation failed before product audits. The isolated probe results recorded at `2c48cd5` remain as historical evidence only. These diagnostic views do not establish product accessibility acceptance.
- **Status:** Open. These references diagnose an unresolved audit failure; they do not establish product accessibility acceptance.

## DEV-LIMIT(IOS-006): Debug upload URLProtocol adapter

- **Type:** Test-only transport injection.
- **Location:** `Sources/RaiunCore/FileUpload.swift`, `URLSessionFileUploadTransport.init(testProtocolClass:)`.
- **Control:** The initializer, stored protocol classes and session injection exist only under `#if DEBUG`. Release uses the normal Foundation transport.
- **Purpose:** Test native upload response callbacks, redirect refusal, response limits and cancellation with isolated synthetic `URLProtocol` fixtures. A default Foundation upload control must follow the same redirect fixture.
- **Scope:** These tests do not verify delivery of the file body, live server conditions or server-side atomicity. The production HTTPS and conditional-request policies are unchanged.
- **Verification:** Upload adapter cases are part of the 299 core cases passed on all four reported lanes at `62a0aa2`; unsigned Release compilation and bundle inspection passed at `2c48cd5`. A dedicated Release check for this adapter marker remains pending.
- **Status:** Open until native validation confirms the test boundary.

## DEV-LIMIT(IOS-007): Debug picker-copy container injection

- **Type:** Test-only filesystem boundary injection.
- **Location:** `App/UploadPickerCopies.swift`, `AppTests/UploadPickerCopyTests.swift`.
- **Control:** `init(testContainer:)` exists only under `#if DEBUG`. Production uses the canonical app container and its private temporary directory.
- **Purpose:** Test exact private-copy receipts, protection, relaunch cleanup and refusal of changed files, links and paths outside the accepted roots using isolated synthetic files. These tests do not exercise a provider or document-picker delivery.
- **Verification:** Picker boundary coverage is included in the 136 hosted cases passed on each completed iOS 18.5 phone/tablet lane at `62a0aa2`; both lanes explicitly skipped physical-protection observation. The two protection skips remain unverified on physical hardware. iOS 26 app tests failed compilation and iOS 27 app/test compilation failed. Initializer-specific Release exclusion inspection remains pending.
- **Status:** Open until native validation confirms the boundary.

## DEV-LIMIT(IOS-008): Debug native picker cancellation journey

- **Type:** Test-only UI entry permission.
- **Location:** `App/UploadItemView.swift`, `App/BrowserView.swift`, `UITests/RaiunUITests.swift`.
- **Control:** Both `--ui-testing` and `--ui-upload-picker-test` are required; their paired argument parser exists only under `#if DEBUG`. Release has no argument override. Ordinary synthetic fixture launches keep Add disabled.
- **Purpose:** Allow the synthetic Files destination to open the upload confirmation and real system document picker, cancel it, and reopen it. New-folder submission and Upload remain disabled in fixture mode. No file is selected or injected, and the test makes no explicit picker screenshots or hierarchy attachments. Existing strict accessibility audits remain unchanged.
- **Verification:** At `2c48cd5`, system-picker open/cancel/reopen passed on iOS 18.5 phone, iOS 18.5 tablet and iOS 26.5 phone. Release bundle inspection passed. This journey does not establish provider-copy delivery or successful upload acceptance.
- **Status:** Open until native validation confirms the boundary.

## DEV-LIMIT(IOS-009): Debug in-memory search journey

- **Type:** Test-only protocol responses and native UI journey.
- **Location:** `App/SearchUITestFixture.swift`, `App/UITestFixtures.swift`, `App/AppStoreSearch.swift`, `UITests/SearchJourneyTests.swift`.
- **Control:** Both `--ui-testing` and `--ui-search-results` are required. The argument parser, transport type, fixture data and AppStore override are inside `#if DEBUG`. Normal `--ui-testing` launches keep the sample-account Search boundary. Release has no override.
- **Purpose:** Exercise the real `SearchClient`, REPORT parser and `SearchHydrator` with the existing fixed account, Space and five synthetic items. Native tests capture matching and empty results. The matching journey leaves Personal for Spaces, searches, and restores the verified Personal folder through Show in folder. Strict `.all` accessibility audits remain active.
- **Data:** The in-memory transport admits only the fixed `.invalid` server and exact read-only GET, REPORT and PROPFIND routes. It uses a fixed public sentinel for the core credential parameter, without credential lookup, Keychain, sockets or a network fallback. Responses, patterns and results remain in memory; native attachments contain synthetic data only. No preview, transfer, account change or mutation is enabled.
- **Verification:** Account-search protocol/hydration coverage passed in the 299 core cases at `62a0aa2`. Standard Search UI ran on iOS 18.5 phone/tablet but strict audits failed. Maximum-text Search failed before audit on the phone because native Select All was unavailable for query replacement; the tablet reached and failed the strict audit. iOS 26 app tests failed compilation and iOS 27 app/test compilation failed. The bundle inspector verified `--ui-search-results` and `RaiunSearchUITestTransport-v1` present in Debug and absent from Release at `2c48cd5`; current iOS 26 Release bundle inspection also passed.
- **Status:** Open. These fixtures do not establish live-server search or hydration acceptance.


## DEV-LIMIT(IOS-010): Debug isolated Favorites services

- **Type:** Hosted-test service injection.
- **Location:** `App/FavoritesModel.swift`, `App/FavoritesServices.swift`, `AppTests/FavoritesTestSupport.swift`.
- **Control:** The stored override, installer and service-selection branch exist only inside `#if DEBUG`. Normal sample-account admission is rejected before the override. Release constructs the real credential, protocol and private-cache services.
- **Purpose:** Exercise refresh, mutation, cancellation, late-result rejection and serialized removal with fixed synthetic responses and isolated temporary cache roots. No saved accounts, real credentials or live endpoints are used.
- **Verification:** Favorites service coverage is included in the 136 hosted cases passed on each completed iOS 18.5 phone/tablet lane at `62a0aa2`. The sample Favorites UI audit failed on both; current local UI tint changes await CI. Release bundle inspection passed; no physical protection or live-server acceptance is claimed.
- **Status:** Open. A hosted fixture is not live-server or physical-device acceptance.


## DEV-LIMIT(IOS-011): Debug Recents and preview lifecycle services

- **Type:** Hosted-test storage, hydration and presentation drivers.
- **Location:** `App/RecentsModel.swift`, `App/RecentsServices.swift`, `App/LocalPreviewPresenter.swift`, `App/LocalPreviewSupport.swift` and their hosted tests.
- **Control:** Override storage, installers, driver types and selection branches exist only inside `#if DEBUG`. Normal sample-account admission fails before cache, credentials or private preview access. Release uses the real catalog, protected metadata store, hydration client and UIKit presenter.
- **Purpose:** Check one accepted history entry per completed presentation, late-callback refusal, account changes, FIFO writes, cancellation and journaled cleanup with isolated synthetic files and services.
- **Evidence scope:** Injected completion and visibility checks test lifecycle policy; they do not establish real QuickLook presentation or rendering. Native UIKit tests must be reported separately. Neither proves physical file protection or live-server access.
- **Verification:** Recents and preview service coverage is included in the 136 hosted cases passed on each completed iOS 18.5 phone/tablet lane at `62a0aa2`. The UIKit pending-presentation/dismissal regression passed on both devices; the sample Recents UI audit failed. Positive library captures use actual SwiftUI views hosted in UIKit with isolated synthetic data; they do not establish document-renderer acceptance.
- **Status:** Open. No fixture permits a production authentication, TLS or account-admission bypass.

## DEV-LIMIT(IOS-012): Debug in-memory public-link journeys

- **Type:** Native UI journeys with synthetic protocol responses.
- **Location:** `App/PublicLinksUITestFixture.swift`, `App/AppStoreSharing.swift`, `App/AppStorePublicLinks.swift`, `UITests/PublicLinksJourneyTests.swift`.
- **Control:** Both `--ui-testing` and `--ui-public-links` are required. The fixed actor, argument parser, synthetic credential and AppStore branches exist only under `#if DEBUG`. Ordinary sample launches refuse sharing actions before credential or transport access. Release uses real account services.
- **Purpose:** Exercise the actual inspection/public-link parsers, protected create form, explicit copy, revoke confirmation and unchanged unrelated metadata. The actor admits only the fixed `.invalid` account and exact bounded metadata/create/delete routes. It has no socket, Keychain or network fallback.
- **Data:** Fixed synthetic names, password and URL stay in process. Explicit Copy exercises the normal local-only expiring clipboard path with a synthetic URL. No live invitation, email or public link is created.
- **Verification:** Public-link create-form edit/cancel passed on both iOS 18.5 phone/tablet in `62a0aa2` without a long timeout. Positive create/copy and confirmed-revoke journeys failed expected status/wait assertions, leaving final mutation status uncertain; sample Sharing audits also failed. The bundle inspector verified `--ui-public-links` and `RaiunPublicLinksUITestTransport-v1` present in Debug and absent from Release at `2c48cd5`; iOS 26 Release bundle inspection passed at `62a0aa2`. iOS 26 app tests failed compilation and iOS 27 app/test compilation failed. Current local trace changes await CI.
- **Status:** Open. Fixture results do not establish live-server sharing, password enforcement or effective revocation acceptance.

The paired Debug fixture writes up to 256 validated fixed stage names to `Library/Caches/PublicLinksUITestTrace.json` across fixture-process launches in the same file, with explicit `sessionStarted` boundaries. It records request admission or rejection stages, never submitted fields, URLs, identifiers, password lengths, credentials or response bodies; request state is not reused. CI validates the fixed schema and a 64-KiB bound before exporting `public-links-trace.json`. This is diagnostic evidence for the synthetic fixture only. Native pre-entry and failed-status captures show the actual system password controls; no password-service override is enabled.


The isolated password-layout diagnostic also requires `--ui-password-layout-probe`,
the paired public-link flags and the fixed synthetic account, Space and item.
`App/PasswordLayoutProbe.swift` records passive SwiftUI row/field/Form/reader
frames, safe-area insets, fixed focus states and scroll-request events. Public
UIKit keyboard notifications provide begin/end screen frames, a scene-coordinate
conversion and animation metadata. The trace contains no view text, password
values or lengths, credentials, URLs or account/resource identifiers. Transparent
backgrounds add no accessibility node or hit target. They do not change focus,
layout, input or the native keyboard. Focus scrolling remains the unverified
isolated candidate; recording a scroll return does not prove layout completion.
The viewport-size correction records `viewportScrollRequested` before revealing
the focused row again after the Form viewport changes. The existing
`scrollReturned` event records only return from that call. Native event order
and final field visibility were tested in run `46675197232`: the viewport
request fired, but the focused field remained covered and the options journey
failed before long press. This correction has not established usable input.

The same optional probe adds `App/PasswordNativeScrollProbe.swift`. A transparent
UIKit view finds a unique secure UITextField with the exact synthetic password
identifier in its own window, then measures its nearest UIScrollView ancestor.
Lookup visits at most 1,024 views. Numeric status codes distinguish measured (0),
unavailable (1), ambiguous (2) and traversal limit (3). No substitute target is
used. Schema 2 / `RaiunPasswordLayoutProbe-v2` records native bounds, window frame,
content size/offset, content and adjusted insets, field window frame and window
keyboard-layout-guide frame. It reads no text, placeholder, selection or class
names and never changes layout, focus, input or scroll position.

Existing deduplicated layout deliveries and semantic checkpoints take these
samples only while trace capacity remains. Layout events remain memory-only;
existing semantic events flush them under the same 256-event/256-KiB limits.
Duplicate layout offers are rejected before Task creation. Native values are
read at event recording time; a queued SwiftUI observation can be earlier.
The collector requires complete finite numeric samples for status 0 and no
measurement fields for statuses 1–3. It retains strict historical schema 1
validation. Four validator regressions passed in an isolated read-only environment.
Run `46681671446` at `31b4d534` passes the one options observation in 49.520 seconds:
59 events, 53 measured native samples, six unavailable samples and no limit reached.
Native bottom insets grow from 34 to 335 points after the recorded requests;
the offset then moves from -56 to 16 and the field moves up 72 points above Done.
The window keyboard-guide frame is zero in all measured samples and is not an
occlusion boundary. Captures show AutoFill opening Passwords, then one app Cancel;
no submenu selection, typing, create/copy or audit result is established. The
earlier failed run has no native inset/offset measurements, so neither its cause
nor a causal instrumentation effect is established.

The separate `--ui-public-link-draft-probe` opt-in requires both public-link
fixture flags and the exact synthetic account, Space and item before comparing
the current draft with the fixture's unchanged expected name/password constants.
`App/PublicLinkDraftProbe.swift` receives only three booleans, never draft strings:
the exact name/password comparisons and `passwordIsEmpty`. The emptiness bit
distinguishes missing draft state from a nonempty mismatch without text or length.
The payload schema is 2; retained schema-1 traces remain historical evidence.
Fixed appear, comparison-bit-change, name/password submit and create/prepared
stages retain those bits. The observer watches comparison changes rather than
each character; identical bit triples at each stage are deduplicated before append
or persistence. It records no text, lengths, prefixes, hashes, timestamps,
clipboard, account details or per-character counts. No Task is created. At most
32 events and 16 KiB are saved to `Library/Caches/PublicLinkDraftProbe.json`, with
an explicit event-limit flag. Release and disabled modifiers return the original
view; real account contexts do not evaluate the comparisons. Submit validation,
focus changes, draft construction and fixture rejection rules are unchanged.

Manual `create-observe` selects the exact existing protected-create/copy method
with only this draft opt-in.
It also selects the two hosted gate and event-bound tests. All three expected
cases must complete without skips, recovery or allowance failures.
Manual `create` remains uninstrumented; `options` and `observe` retain their prior
layout/native-scroll probe and no draft probe. The launch helper adds the draft
flag only for `TEST_RUNNER_IOS_PUBLIC_LINK_DRAFT_PROBE=1`. Original inputs, waits,
120-second individual limits and strict audits are unchanged. The helper requires
the fresh fixed draft file only when requested and otherwise requires absence;
its strict schema permits fixed stages and actual booleans only. The shared bundle
inspector includes the flag as a Debug-positive/Release-negative marker. Gating,
deduplication/cap and validator regressions are added. Run `46691428251` attempt 2
at `24ea2ba` passed both hosted observer tests. Its original UI case failed
in 36.888 seconds at capture's exact launch-argument assertion, before password typing.
The trace contains only appear, name comparison and name submission events;
password Return/create comparisons were not exercised. The test-only correction
adds the probe flag to the expected exact array only when the same existing
`IOS_PUBLIC_LINK_DRAFT_PROBE` switch is exactly `1`. Ordinary expected arguments,
input and fixture admission remain unchanged. The provenance correction is published. Release inspection remains pending. The earlier `createRejectedPassword` result
is unresolved; no password-entry or create/copy fix is claimed.

At `ba72c4f`, run `46699191616` passed both hosted observer cases. The original
UI case failed in 54.728 seconds at the creation-status wait without an allowance or
recovery. Boolean samples already report a password mismatch at password Return,
Create and draft preparation. The native strong-password cover is visible before
Return. These observations do not establish the cause or when initial input diverged.

The isolated workflow retains the explicitly selected `autofill-comparison` mode. This is a test-only environment comparison, not a product fix
or default-environment acceptance. One separate setup test opens Settings on the
new workflow-created iOS18.5 Simulator. It follows General, AutoFill & Passwords,
and the exact named AutoFill Passwords and Passkeys switch with observed identifier
`AutoFillToggle`. It requires that unique outer element and its unique descendant
native Switch to be hittable/enabled and agree on known `0` or `1` state. It captures
before/after, taps the native child once only if on, and verifies both elements off. It does not open password records, sign in, change an account,
use private URLs or access preference keys. The Simulator is deleted after the run.

The setup class is compiled only with `RAIUN_AUTOFILL_ENVIRONMENT_COMPARISON`
and DEBUG. The helper adds that condition with `$(inherited)`; it does not replace
normal Debug conditions. Runtime guards require the explicit setup flag, iOS18.5
and the workflow-created Simulator UUID. Without the comparison build condition,
ordinary/main CI cannot discover this Settings test. The helper's unset mode and
manual observe/options/create/create-observe routes are unchanged.

The comparison selects 4 required cases: 2 hosted observer cases, 1 Settings setup,
and the unchanged original create/copy case with the same Boolean probe and fixed
fixture input. Setup must terminally pass without skip, allowance or recovery,
export both native PNG/AX pairs and numeric-state provenance, and verify off before
original execution is admitted. Any setup/evidence/budget failure stops the original
cases and remains a failure. At least 550 seconds must remain before setup and 320 seconds before
original execution. These are minimum admission floors, not sufficient or
guaranteed execution time. The setup uses the existing 600-second command ceiling,
limited by the global deadline and reserves. At `ba72c4f`, the original native
command took 461.95 seconds although its UI case took 54.728 seconds. Setup may
consume enough of the remaining budget that original execution must be refused.
The 20-minute job, 18-minute script, 120-second cases and 600-second phase ceilings are unchanged. Actual
native child-target action was unvalidated before run `46719908694`, described below.
At `f027d5d`, run `46712074938` passed formatting and Debug build, but only the
Settings case started and terminally failed in 30.940 seconds, without allowance or
recovery. Both hosted cases and the original create/copy case were not started.
Before/failure native PNG and AX show the top switch still on. Its aggregate outer
Switch received a synthesized tap at `(201,157.5)`, outside the observed native
child at `(313,142,51,31)`. The child-target correction above preserves this failed
result; its later native action and verified off-state result are described below. Ordinary input, field/AutoFill behavior, validation and strict audits
are unchanged. A failed/default environment remains failed even if this control passes.

The manual `populated-options` mode is a separate observation of the ordinary
Simulator environment. It does not run Settings setup or measure the AutoFill
switch state. The new native case enters the unchanged fixed synthetic name and
password through the native fields. Name Return selects the secure field. It
captures the populated state, requires that exact secure-field identifier to be
unique, enabled and hittable, taps it once, then captures the resulting native
controls and terminates. Only the retained pre-tap PNG and hierarchy can establish
whether the yellow cover is present. Its presence is not a test precondition or
a claimed outcome; an absent cover cannot support a cover-specific diagnosis. It selects no menu item and does not press password
Return, Create or Copy. No manual-password option label is assumed.

This mode enables only the existing Boolean draft probe, not the layout probe.
It requires both hosted probe tests and the new UI case, a fresh bounded Boolean
trace and both before/after PNG and hierarchy pairs. A matching or mismatching
password bit is an observation; neither is a password-entry acceptance result.
Password submission or create/prepared trace stages fail this mode. The fixture
trace must contain only `sessionStarted`. No credential lookup, socket or network
fallback is added. The ordinary original tests, comparison mode, strict audits
and 20/18-minute, 600/120-second limits remain unchanged. Push and manual defaults
now select `populated-options` for this isolated experiment; `autofill-comparison`
remains explicitly selectable. The helper's unset `options` baseline is unchanged.
Native compilation, visible-field availability, menu controls and timing are
unverified. Missing controls or captures remain failures, with no alternate tap.

At `b101fc4`, run `46719908694` passed both hosted probe cases and the Settings
setup (29.675 seconds), which measured both native switch states from 1 to 0. The
original UI case failed in 59.426 seconds at the unchanged keyboard-absence wait,
before Create. The password-submitted Boolean matched the fixed expected input;
no create/copy result was reached. No allowance or recovery occurred. Video shows
a keyboard dismissal transition, but no failure-time hierarchy is retained. This
changed-environment result does not prove the earlier substitution cause or a
production fix. Earlier failures remain failed.

Apple documents the public Settings switch in the [iPhone guide](https://support.apple.com/en-gb/guide/iphone/iphf9219d8c9/ios).
Its [Personal Safety guide](https://help.apple.com/pdf/personal-safety/en_GB/personal-safety-user-guide-en_GB.pdf)
includes the iOS18 General/AutoFill route. [XCTest typeText](https://developer.apple.com/documentation/xcuiautomation/xcuielement/typetext(_:))
requires keyboard focus; that requirement alone does not explain the observed mismatch.

The Debug trace is bounded to 256 events and 256 KiB at
`Library/Caches/PasswordLayoutProbe.json`. CI validates its fixed schema before
export. Geometry callback observation time and main-actor recording time are
separate because preference delivery can be queued. At most 256 layout-delivery
Tasks can be created per process; the snapshot reports whether this budget was
exhausted at its checkpoint. Layout callbacks append bounded in-memory events
only. Disk writes occur at fixed appear/disappear, focus, scroll-call and
keyboard notification checkpoints. The snapshot names its last checkpoint and
marks that trailing layout events may be missing. A late or queued layout change
after that checkpoint may never reach disk, including when the app terminates.
The trace can order persisted focus/scroll/keyboard events and earlier layout
observations. It cannot prove the final frame or the absence of a later change.
Native screenshots and accessibility snapshots remain the final-frame evidence.
Frames can also be absent when native toolbar content does not propagate SwiftUI
preferences. This diagnostic still requires both native evidence types. Run 46653410787
failed the post-tap visibility guard and then exceeded its native phase budget;
result export failed. No layout trace or corrected focus behavior has been
validated. The isolated script now separates build-for-testing from
test-without-building within the original 18-minute total and 120-second test
allowance. Native execution and Release exclusion of this new diagnostic remain
unverified.

## DEV-LIMIT(IOS-013): Debug online-preview service tests

- **Type:** Hosted-test credential, request, download and presentation dependencies.
- **Location:** `App/OnlinePreviewModel.swift`, `App/AppStorePreview.swift`, `App/AppStore.swift`, `AppTests/OnlinePreviewTests.swift` and `AppTests/OnlinePreviewNativeTests.swift`.
- **Control:** The stored override, installer, test-library initializer and selection branch exist only inside `#if DEBUG`. Ordinary sample accounts fail before service selection, credentials or temporary-file ownership. Release constructs the real services; there is no launch-argument bypass.
- **Purpose:** Check registration before the first suspension, late credentials/body cancellation, exact viewer dismissal, failed cleanup retry, account removal and unchanged Offline/history with isolated synthetic files. Deferred viewer callbacks are policy tests, not actual UIKit or renderer acceptance.
- **Storage bound:** One ordinary temporary preview at a time, up to 100 MiB. This is a product storage bound, not an assertion about QuickLook memory use. Physical-device resource acceptance is pending.
- **Verification:** Online-preview service cases are included in the 136 hosted cases passed on each completed iOS 18.5 phone/tablet lane at `62a0aa2`. The UIKit pending-presentation/dismissal regression passed on both devices; physical renderer, cleanup and accessibility acceptance remain open. Report UIKit lifecycle results separately from injected-driver tests.
- **Status:** Open. No live download, physical protection or complete preview acceptance is claimed.

## Incomplete features

Live OIDC acceptance, physical provider-copy delivery and upload, live copy/move and sharing actions, online-preview renderer/lifecycle acceptance, text editing, permission updates, guest invitation management, encrypted vaults, backup, background work and Files-provider integration remain pending. The internal-sharing account/controller integration passed hosted tests at `98009d5`; native UI and live-server acceptance remain incomplete. See [PARITY.md](PARITY.md) for current build and test results. These are partial capabilities, not release-ready substitutes. Keep unavailable actions clear and do not describe request builders as completed end-to-end behavior.
