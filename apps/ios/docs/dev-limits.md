# Development limits

## Validation status

See [PARITY.md](PARITY.md) for current native results and pending candidates. Historical entry-specific results below retain their source identifiers. A current Release artifact must pass fixture-exclusion inspection before distribution. UI and accessibility failures remain open; no signing, live-server or physical-device acceptance is claimed.

## DEV-LIMIT(IOS-016): read-only version-history UI fixture

- **Type:** opt-in functional fixture; native views and real metadata parsers.
- **Location:** `App/FileVersionsUITestFixture.swift`, `App/FileVersionsView.swift`, `UITests/FileVersionsJourneyTests.swift`, `scripts/ci.py`.
- **Control:** Debug-only `--ui-testing --ui-file-versions <populated|empty|unavailable|loading>`, `store.isUITest` and exact fixed account/Space/folder/source admission. Invalid fixture admission fails before services; it cannot fall back to live transport. Normal sample-service refusal remains unchanged.
- **Data boundary:** One process-local actor serves only fixed Graph GET and source/version metadata PROPFIND routes, with a fixed synthetic bearer value, no sockets or credential lookup. It refuses unexpected requests and caps the process at 64 requests; each response respects the requested byte bound. No parsed listing is injected and no historical-content or mutation route exists.
- **Behavior:** Populated includes two byte-distinct Unicode revision IDs, known zero size and unknown size/date; the next metadata request returns empty. Loading suspends cancellable synthetic work for at most one hour and has no background scheduler. The test must cancel or dismiss it within the ordinary 120-second case allowance. The native List exposes all admitted records without another display cap.
- **Release:** Fixture implementation is absent. Bundle inspection requires `--ui-file-versions` and `RaiunFileVersionsUITestTransport-v1` present in Debug and absent in Release.
- **Hit-owner observation candidate:** `App/FileVersionsHitOwnerProbe.swift` is paired DEBUG-only with `--ui-testing --ui-file-versions populated --ui-file-versions-hit-owner`, fixed current sample account/Space/folder/item and no live fallback. Only the existing read-only observation test enables it. An identical noninteractive/accessibility-hidden Menu background anchor records one queued post-layout numeric/Boolean observation per List/Grid layout; at most one public `window.hitTest(center, with: nil)` per layout, no coordinate input, action, forced layout or retry. Two fixed synthetic cache records total at most16 KiB; caps precede sampling/jobs, failure or frame mismatch remains failed/inconclusive. No names, text, URLs, account/item IDs, addresses, private classes or full hierarchy are retained. The helper requires fresh exact records and independent PNG/AX/frame association; it does not convert the strict Actions refusal/audit into a pass. Public hit-testing invokes overridden framework code, the extra anchor changes hierarchy and checkpoint I/O changes timing: passive intent is not a zero-effect guarantee. The probe/flag/marker are absent from Release; inspection additionally checks `--ui-file-versions-hit-owner` and `RaiunFileVersionsHitOwnerProbe-v1`. Fourteen isolated helper regressions pass. Source review is complete; Swift formatting, native execution and Release binary validation remain pending. The original failed d7 run46746411093 remains failed.
- **Verification:** Run `46696226944` at `98dc2ea` passed strict formatting, Debug compilation and 16 hosted cases; UI results were five passes, two failures, one incomplete and one unstarted. The populated `.all` audit reported two nil-element Dynamic Type issues and title clipping. Run `46706642061` at `cc27622` passed formatting/build and completed four UI follow-ups: two passed, while both strict cases failed at context-menu entry before audit. It reported no test-allowance errors or runner recoveries. Original failed evidence remains retained. Release, full screen matrix, physical/live and current layout acceptance remain pending. The isolated core's 320 passing cases do not validate this fixture or screen. Retire the fixture with its markers after equivalent real-server/device coverage is established; never replace failing audits with fixture assumptions.

The visible item Actions control is product behavior, not a fixture-only route.
Both strict screen cases explicitly use it; the seven functional/lifetime cases
keep their original context-menu entry. No failed-entry fallback is allowed.
The isolated `actions-menu` selection requires both strict cases and the existing
list refresh/close and grid context cases, all four terminal passes and PNG/AX
evidence. `screen-followup`, complete `screen` and `hosted` selections remain.
The current Actions layout and audit results are unverified; prior context
failures remain failures. No fixture gate, request cap, test allowance, audit
category or live-account boundary changes.

At `821216`, run `46715553096` passed the two context cases but both strict
cases failed visible Actions hittability before tap/audit. A test-only preassert
PNG/AX and fixed target-state attachment now preserves that refusal evidence.
No check, action count or wait changes; capture may affect timing, so a later
diagnostic pass is not evidence of a product correction.

Run `46721621596` at `26077c6` again passed the two context cases; both strict
cases failed before tap or audit. PNG/AX and target state show the identified
Menu element is enabled, visible and 44 points square, with one nested native
Button at the same frame. The strict entry test now requires one identified
outer element and one descendant Button, matching frames, visible bounds and
an enabled, hittable native target. It taps that child once, with no fallback.
Outer hittability remains in the capture. Native validation is pending; all
subsequent assertions and `.all` audits remain. No product source, waits,
timeouts, fixture admission or functional context journeys change.

At `49e54`, run `46725551997` again passed the two context cases. Both strict
cases failed exact frame equality on a numerical difference of about
0.0000000000001 points, before tap or audit. The capture also reports both
outer and child as nonhittable. Neither failure is resolved or waived.
The isolated `actions-layout-observe` selection now requires one separate
list/grid observation and the existing grid context reference. Both layouts
need their own PNG, AX and fixed target-state attachment. Missing, ambiguous,
nonfinite, undersized or offscreen controls fail evidence collection. A leaf
outer control is valid; absent child fields remain null. Exactly one child is
read and checked; multiple children record their count before failure without
selecting one. Outer state precedes structural rejection. False recorded
enabled/hittable values are observations; no Actions control is tapped.
The nine existing journeys and strict audit helper remain unchanged; the
complete `screen` selection excludes this explicitly named diagnostic case.
No production source or UIKit observer is added. Native validation remains
pending, and evidence collection is not product acceptance.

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


The native Actions dialog candidate is production UI, with no fixture-specific
presentation or service bypass. Its target/one-shot selection guards are covered
by seven new hosted source regressions, pending execution. The isolated
`actions-menu` selection requires those hosted guards plus both unchanged strict
`.all` List journeys, both existing context references and one new Grid Actions
Cancel/reopen/history journey (five native cases). It builds the union once and
reconciles each phase independently; no skip, allowance/recovery or missing
required case is accepted. Normal hosted/screen selections retain the 16 existing
version-history hosted cases and add the new guards. Current 120/600-second and
23/25-minute budgets remain. Hit-owner diagnostics and failed evidence remain
manual/inconclusive, with no extra query/cap. Native dialog labels/identifiers,
all production-only actions, iPad anchoring and Release acceptance remain pending.
