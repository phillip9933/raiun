# Development limits

## Ordinary draft handoff

The local iOS implementation requires the original ordinary folder to
remain open and a verified Personal root on the same account. A pending new
draft needs a valid name. The v1 payload is limited to 256 KiB of text or
note bytes. Sending needs a connection. A recipient who kept the encrypted
package offline can open it from **Offline** with the code. The copy must
belong to the active account and come from the top level of Personal.
Older copies without a saved Personal location require a matching Personal
Space in the current session. Disconnected access cannot detect a remote
change or revocation. Import creates an unpublished local draft. Upload
requires separate destination checks and confirmation. Code display is
ephemeral and requires a verified server readback. Interrupted transfers
can leave an encrypted file without a retrievable code. Physical transfer,
Apple scene capture and the complete editor UI require native checks.

## Folder timeline and local checks

The [Files location rehearsal](../FilesLocation/README.md) is isolated from the normal app. Its read-only exports require a new simulator checkout. A successful domain registration does not prove that Files can enumerate a child or return its contents. No production capability or signing change belongs in this rehearsal.

For opt-in PDF OCR, the source ceiling is 32 MiB, up to 20 pages. Files share the current scan’s total byte, pixel, time and count budgets. Larger sources and incomplete reads must produce an incomplete result.

The synthetic browser displays photo placeholders and uses an empty set
of private downloads. Its UI checks exercise navigation and empty results.
Use separate synthetic file fixtures to test reading and comparison.

Local checks take up to 128 matching saved files from the visible page.
Duplicate detection compares equal-sized files and reads at most 64 MiB
per file and 256 MiB per run. Text search reads up to 32 MiB per UTF-8 file in chunks. OpenCloud note
search extracts visible text from supported documents up to 256 KiB, with a query of at most 256 characters and 1,024 UTF-8 bytes.
The reader requires the current account, folder, scene, version and
catalog record. It does not download files or repair the offline catalog.
Interrupted, limited or unreadable scans cannot prove that no matches exist.
Native checks with saved test files and scene retirement are pending.

Optional image search uses Vision on one saved JPEG or PNG at a time.
It accepts up to eight images per query, with limits of 8 MiB and 12 million
source pixels per image and 32 MiB and 32 million pixels in total. The
recognizer receives a thumbnail with a longest side of at most 2,048 pixels.
It requests cancellation after six seconds on an image or 20 seconds for
the image scan. Cancellation waits for the current operation to finish.
Recognized text stays in memory. The panel shows matching filenames only.

## DEV-LIMIT(IOS-028) Translucent dock scrolling rehearsal

- **Control:** `DEBUG`, the fixed UI-test account, and `--ui-dock-underlap-test` are required. Normal builds reserve separate space above the dock.
- **Scope:** Scroll a synthetic list under the translucent dock, keep covered rows and actions out of the accessibility tree and touch handling, and verify that the final row and Transfers remain reachable. The rehearsal changes no saved settings and uses no network or credentials.
- **Verification:** The iOS 26.5 SE control launched with Glass and its ordinary sample files. The first underlap run reached the Files list and dock. It did not find the transfer summary, and its accessibility snapshot showed the list ending above the dock. The revised Debug-only overlay measures the dock and Add button clearance, and adds a separate no-transfer layout check. Both revised checks need native validation. [SE simulator results](https://github.com/phillip9933/raiun/actions/runs/48702315897)

## DEV-LIMIT(IOS-029) Synthetic Offline actions

- **Type:** UI fixture.
- **Control:** Debug builds require both `--ui-testing` and `--ui-offline-actions`. The fixture requires the fixed sample account and a library without any admitted account.
- **Scope:** Show one synthetic PDF row in memory. The fixture uses no file bytes, local catalog, credentials or network. The UI test cancels the removal prompt in Detailed list and Grid view.
- **Release behaviour:** Offline shows the selected account's saved files.
- **Verification:** Native simulator checks are pending. The bundle inspection requires the fixture flag in Debug and checks that Release excludes it.

## Validation status

See [PARITY.md](PARITY.md) for current native results and pending candidates. Historical entry-specific results below retain their source identifiers. A current Release artifact must pass fixture-exclusion inspection before distribution. UI and accessibility failures remain open; no signing, live-server or physical-device acceptance is claimed.

## DEV-LIMIT(IOS-001): synthetic UI-test fixtures

- **Type:** functional test fixture.
- **Purpose:** Native UI journeys without a server account. With `--ui-testing`, `--ui-details-file-display-test` gives the sample PDF a fixed modification date for independent size and date checks.
- **Location:** `App/UITestFixtures.swift`, `App/AppStore.swift`, `App/AppStoreSearch.swift`, `App/RaiunApp.swift`.
- **Release behaviour:** No synthetic account or capture overrides.
- **Control:** Fixture entry points and arguments are compiled inside `#if DEBUG`.
- **Verification:** Release bundle inspection passed on all three lanes at `2c48cd5`; the current `62a0aa2` iOS 26 unsigned Release Simulator/device-SDK builds and bundle inspections also passed. iOS 18.5 phone/tablet tests completed; iOS 26 app tests failed compilation and iOS 27 app/test compilation failed. This is not a signed distribution or physical-device install result.
- **Status:** Open; Debug-only.

On the Debug simulator, `--ui-testing` resets the two pin order keys unless
the test requests `--ui-keep-pins` on relaunch. Compact navigation tests
also use `--ui-fresh-compact-settings` on the first launch to clear the
three glass preferences. Physical devices and Release builds exclude the
reset.

Synthetic simulator launches also reset Home to its default layout. The
Home persistence test adds `--ui-keep-home-layout` only on relaunch to check
the saved section order and start screen. The synthetic browser keeps its
folder display overrides in memory. The store tests use an isolated suite
to check persistence.

`--ui-testing` installs a fixed synthetic account, Space and file list using the reserved `.invalid` domain. Fixture mode skips saved-account restoration and blocks account refresh network work. UI fixtures do not use a personal server or Keychain credential. Ordinary fixture launches report the account-wide Search sample boundary without sending a request. The separate IOS-009 opt-in uses in-memory protocol responses; neither route establishes live-server acceptance. `--ui-theme light|dark` selects Debug capture conditions only. Text size is controlled by the Simulator system setting, so accessibility audits can change it. The earlier forced large-text modifier has been removed. Fixtures are not server responses and do not establish protocol acceptance. The initial CI large-text audit timed out; the accessibility audit reported Dynamic Type unsupported.

The synthetic account shows its automatic color. Account color changes require
a saved account and use the app's protected local preference storage.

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
- **Settings return check:** In compact Debug UI tests with `--ui-testing --ui-lock-window-diagnostics`, the Appearance link reports how many times the privacy window became visible after initial admission. The counter is local to that window, contains no account data and cannot admit content.
- **Location:** `App/AccessibilityProbeView.swift`, `App/SettingsSectionProbe.swift`, `App/SettingsView.swift`, `App/SettingsSections.swift`, `App/SettingsProbeGeometry.swift`, `App/SearchView.swift`, `App/SearchProbeGeometry.swift`, `App/RaiunApp.swift`, `UITests/AccessibilityProbeTests.swift`.
- **Control:** The screens, argument parsing and metrics collection exist only under `#if DEBUG`. Reference screens require both `--ui-testing` and `--ui-accessibility-probe plain|navigation|tabs|list|rows|rowsOneDynamic|rowsOneNotes|search|browserStandalone|browserShell|rowsFivePlain|rowsFiveIdentified|settingsAccounts|settingsAppearance|settingsAbout|dock`. Passive full Settings collection requires `--ui-testing`, the store's synthetic-account mode and an account list equal to the fixed `UITestFiles.account` fixture. It uses the ordinary Settings route, with no new screen or launch option. Passive Search collection requires paired `--ui-testing --ui-search-results`, synthetic store mode, the exact fixed fixture account list and a Search context for that same fixture account. Release opens the normal app and the measurement modifiers return the original view.
- **Purpose:** Compare the same semantic body and caption text without navigation, with `NavigationStack`, and with the same adaptive navigation shell as the app (phone tabs or regular-width iPad sidebar). Additional constituents isolate a semantic List, actual file-row buttons/context menus, and the search field/toolbar. `rowsOneDynamic` uses `List([referenceFolder])` with the same single folder, Button, FileRow, context-menu actions, navigation and styling as the unchanged static `rows` control; this isolates data-driven List composition without changing row count or content. `rowsOneNotes` uses the actual item with ID `notes` from `UITestFiles.items` in the same single-item dynamic List, Button, FileRow, context menu and NavigationStack style. Its expected title is “Meeting notes – November.txt” and caption is “9 KB”. This control distinguishes long or multiline content from the five-row composition and viewport boundary; it does not change product layout. Two composition references use the actual `BrowserView`: `browserStandalone` in a `NavigationStack`, and `browserShell` in `AppNavigation`, without the product RootView wrappers. Two five-row references compare the same synthetic files with and without the browser accessibility identifiers. Three Settings references use the actual shared Accounts, Appearance and About section views in an isolated `Form`/`NavigationStack`, retaining all product styling and the same inactive sample-account removal button. The dock uses the five production destinations on a synthetic screen. Each of the sixteen references has a separate strict `.all` audit. Existing full Settings top and scrolled audits remain unchanged; section probes supplement them. A section can still scroll at extreme sizes, so per-category geometry is evidence of residency, not an assumption that all content fits.
- **Data:** No saved-account restoration, Keychain access or network requests occur on the reference route. Only the two actual-browser modes invoke the paired `--ui-testing` fixture branch of account restoration. The other fourteen references do not restore account state. At most 32 synthetic category/font records are written to each `Library/Caches/AccessibilityProbes/<mode>.json` file, with a 64-KiB file limit. The app also writes these records to its diagnostic log. Records contain no user text or credentials. They do not change the audited accessibility tree. The three Settings modes additionally record actual named layout frames from transparent, noninteractive backgrounds outside the accessibility tree. Reference measurement is enabled only in those explicit paired Debug routes; its modifier returns the original view in Release. At most 256 category/layout events are saved to each `Library/Caches/SettingsSectionGeometry/<mode>.json` file, with a 256-KiB file limit. Each event includes fixed synthetic field names, frames in global coordinates and scene viewport/category metadata; no account text or credentials. These observations do not scroll or alter font sizes. Cache files can be removed with the disposable test app.
- **Full Settings comparison:** The same bounded trace and fixed names now also measure the ordinary synthetic Settings Form, including its Form bounds, section headers, About content bounds and existing field bounds. `settingsFull.json` uses the same 256-event/256-KiB limits and schema. The existing `atEventLimit` flag reports either limit; a byte-limited snapshot retains only complete accepted events. Named-layout callbacks record measured frames; category-change records can precede the next layout and must not be treated as settled geometry. CI preserves separate snapshots after ordinary and large-text native journeys in `settings-section-geometry/` and `settings-section-geometry-large-text/`. The latter explicitly labels the three isolated section traces as prior-phase controls and requires the full Settings file to have been modified after that native phase started; observed and required timestamps are retained. Each app launch starts a fresh full trace; the snapshots describe the last Settings session in each phase. No real account is admitted, and no font, scroll position, accessibility node or strict audit is changed. Run `46645428400` collected both phase snapshots in all four configurations; the Settings audits remain failed.
- **Search comparison:** The same bounded writer records `searchFull.json` from the ordinary paired synthetic Search route. Fixed frame names measure Search content, header, raw/fixed/line-frame/padded/background query stages, results List and result icon/title/Space/action/column/row. The optional numeric `metrics` field records only `queryLineMinimum`, the actual scaled minimum; empty metrics are omitted from existing Settings events. SwiftUI category, UIKit category notification, scaled-value and named-layout callbacks retain the scene category and viewport. A category notification can precede layout and is not proof that frames have settled. No query value, result name, account text, URL, credential or user content is logged. Each Search session starts a fresh trace within the existing 256-event/256-KiB limits. CI keeps independent snapshots after ordinary and maximum-text native phases in `search-geometry/` and `search-geometry-maximum-text/`; Settings exports retain only their four named files. The maximum Search snapshot requires the Search file to have been modified after that native phase started; observed and required timestamps are retained. A stale file fails export instead of being relabeled as current-phase evidence. No new route, account admission, font override, input action or strict-audit change is introduced. Run `46645428400` collected both snapshots in all four configurations. The iOS 18.5 phone trace records a 65-point raw maximum-size field and 91.667-point background with matching SwiftUI/scene categories; result visibility still fails before audit. The other three configurations reach and fail the maximum Search audit.
- **Verification:** At `62a0aa2`, each iOS 18.5 phone/tablet UI suite had 16 passes and 20 failures, and each large-text suite had two failures. Maximum-text Search failed before audit on the phone because native Select All was unavailable for query replacement; the tablet reached and failed the strict audit. iOS 26 app tests failed compilation and iOS 27 app/test compilation failed before product audits. The isolated probe results recorded at `2c48cd5` remain as historical evidence only. Current tested PR merge `a32ed02` / iOS head `13261e7`, run `46645428400`, completed all four lanes with 304 core and 162 hosted passes plus two physical-protection skips per lane. Both large-text journeys fail on every lane; maximum Files passes and maximum Search fails everywhere. The new iOS 26.5 large-text Files contrast failure remains unresolved. These diagnostic views do not establish product accessibility acceptance.
- **Status:** Open. These references diagnose an unresolved audit failure; they do not establish product accessibility acceptance.

## DEV-LIMIT(IOS-006): Debug upload URLProtocol adapter

- **Type:** Test-only transport injection.
- **Location:** `Sources/RaiunCore/FileUpload.swift`, `URLSessionFileUploadTransport.init(testProtocolClass:)`.
- **Control:** The initializer, stored protocol classes and session injection exist only under `#if DEBUG`. Release uses the normal Foundation transport.
- **Purpose:** Test native upload response callbacks, redirect refusal, response limits and cancellation with isolated synthetic `URLProtocol` fixtures. A default Foundation upload control must follow the same redirect fixture.
- **Scope:** These tests do not verify delivery of the file body, live server conditions or server-side atomicity. The production HTTPS and conditional-request policies are unchanged.
- **Verification:** Upload adapter cases are part of the 299 core cases passed on all four reported lanes at `62a0aa2`; unsigned Release compilation and bundle inspection passed at `2c48cd5`. A dedicated Release check for this adapter marker remains pending. Current run `46645428400` passes the three added core progress/dispatch cases and two hosted progress cases on every lane. No real-network `didSendBodyData` delivery or server acknowledgement is established.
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
- **Purpose:** Allow the synthetic Files destination to open the upload confirmation and real system document picker, cancel it, and reopen it. New-folder submission and Upload remain disabled in fixture mode. The test uses a disposable simulator and selects no files. A failure records the application state and may capture the synthetic app while it is in the foreground. Debug logs record cancel and dismissal steps without file or account data.
- **Verification:** At `2c48cd5`, system-picker open/cancel/reopen passed on iOS 18.5 phone, iOS 18.5 tablet and iOS 26.5 phone. Release bundle inspection passed. At current run `46645428400`, the journey passes the same three configurations; the SE journey is incomplete after its unchanged 120-second allowance. This journey does not establish provider-copy delivery or successful upload acceptance.
- **Latest focused result:** iOS 27.2 passed the full cancellation journey. iOS 18.5 completed both picker cancellations but lost the app after canceling the review. A follow-up avoids publishing a duplicate closed state during review teardown and records app termination details when available. Native revalidation is pending. [Focused results](https://github.com/phillip9933/raiun/actions/runs/48837441230)
- **Presentation follow-up:** The iOS 18.5 retry attached the picker but displayed a blank screen. Compact iOS 18 uploads now ask the attached review controller to open the native picker directly. The selected copy must still pass the current review and owner-scene checks. Native revalidation is pending. [Retry results](https://github.com/phillip9933/raiun/actions/runs/48846722891)
- **Status:** Open until native validation confirms the boundary.

## DEV-LIMIT(IOS-009): Debug in-memory search journey

- **Type:** Test-only protocol responses and native UI journey.
- **Location:** `App/SearchUITestFixture.swift`, `App/UITestFixtures.swift`, `App/AppStoreSearch.swift`, `UITests/SearchJourneyTests.swift`.
- **Control:** Both `--ui-testing` and `--ui-search-results` are required. The argument parser, transport type, fixture data and AppStore override are inside `#if DEBUG`. Normal `--ui-testing` launches keep the sample-account Search boundary. Release has no override.
- **Purpose:** Exercise the real `SearchClient`, REPORT parser and `SearchHydrator` with the existing fixed account, Space and five synthetic items. Native tests capture matching and empty results. The matching journey leaves Personal for Spaces, searches, and restores the verified Personal folder through Show in folder. Strict `.all` accessibility audits remain active.
- **Data:** The in-memory transport admits only the fixed `.invalid` server and exact read-only GET, REPORT and PROPFIND routes. It uses a fixed public sentinel for the core credential parameter, without credential lookup, Keychain, sockets or a network fallback. Responses, patterns and results remain in memory; native attachments contain synthetic data only. No preview, transfer, account change or mutation is enabled.
- **Verification:** Account-search protocol/hydration coverage passed in the 299 core cases at `62a0aa2`. Standard Search UI ran on iOS 18.5 phone/tablet but strict audits failed. Maximum-text Search failed before audit on the phone because native Select All was unavailable for query replacement; the tablet reached and failed the strict audit. iOS 26 app tests failed compilation and iOS 27 app/test compilation failed. The bundle inspector verified `--ui-search-results` and `RaiunSearchUITestTransport-v1` present in Debug and absent from Release at `2c48cd5`; current iOS 26 Release bundle inspection also passed. In primary run `46645428400`, all four Release Simulator/device builds and bundle inspections pass. Maximum Search fails result visibility before audit on the iOS 18.5 phone; tablet, iOS 26.5 phone and SE reach and fail the strict audit. In the separate focused run `46654814831` at `16cfb7`, the phone lane fails a keyboard-absence assertion before centering or audit; later recording frames show populated input, empty results and a dismissed keyboard, so its observation timing remains unresolved. The tablet lane completes in 87.403 seconds and reaches the strict audit, which reports nine findings: three without issue elements and six Dynamic Type findings. No allowance failure or runner recovery is recorded for that tablet lane. These isolated experiment results do not replace the primary results.
- **Status:** Open. These fixtures do not establish live-server search or hydration acceptance.


## DEV-LIMIT(IOS-010): Debug isolated Favorites services and layout

- **Type:** Hosted-test service injection.
- **Location:** `App/FavoritesModel.swift`, `App/FavoritesServices.swift`, `AppTests/FavoritesTestSupport.swift`.
- **Control:** The stored override, installer and service-selection branch exist only inside `#if DEBUG`. Normal sample-account admission is rejected before the override. Release constructs the real credential, protocol and private-cache services.
- **Purpose:** Exercise refresh, mutation, cancellation, late-result rejection and serialized removal with fixed synthetic responses and isolated temporary cache roots. No saved accounts, real credentials or live endpoints are used.
- **Native layout fixture:** The paired Debug flags `--ui-testing` and `--ui-favorites-layout-test` publish a fixed sample listing through the real Favorites model before any service or cache access. The normal sample error remains the default. Both list and grid use the real toolbar and the in-view row action panel. Show in folder and Remove stay disabled. Focused UI tests check panel reachability and dismissal with lock-window diagnostics. The bundle inspector checks that the launch flag is absent from Release.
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

## DEV-LIMIT(IOS-016): Debug version-history journeys

- **Type:** Paired synthetic UI service selection.
- **Location:** `App/FileVersionsUITestFixture.swift`, the Debug branch in `App/FileVersionsView.swift`, `UITests/FileVersionsJourneyTests.swift` and `scripts/ci.py` bundle inspection.
- **Control:** Paired `--ui-testing` and exactly one `--ui-file-versions` mode flag, a valid fixed mode and the exact sample account/server/Space/folder/item are required. Unknown or malformed mode cannot fall through to network or credentials. The fixture exists only under `#if DEBUG`; the ordinary sample route still refuses before credential lookup. Release uses the real account services.
- **Purpose:** Exercise the actual Graph/source-DAV/version-DAV client and XML parser over fixed in-memory responses. The transport accepts only the synthetic account's exact bounded routes, methods and headers, with at most 64 requests per process. It cannot perform sockets, retrieve revision content or mutate files. Loading suspends until cancellation; a second metadata check replaces populated rows with a successful empty result.
- **Inspection:** `--ui-file-versions` and `RaiunFileVersionsUITestTransport-v1` must be present in Debug app code and absent from Release code. The existing executable/companion inspection remains in place. No hit-owner observation probe or flag is included in this integration.
- **Verification:** Historical isolated source `007f380` passed seven Actions guard cases and three functional native journeys in run `46853103177`; both strict audits failed. Maximum-text and shorter-notice checks retained further failures. Ten native functional/lifecycle/audit journeys are now included in the integrated source; no integrated execution or pass is claimed.
- **Status:** Open. Exact-head native, Release, accessibility, live-server and physical validation remain required.

## DEV-LIMIT(IOS-018) Debug Deleted files journeys and lifecycle tests

- **Location** `App/TrashUITestFixture.swift`, the Debug initializer in
  `App/TrashView.swift`, `AppTests/TrashViewLifecycleTests.swift`,
  `UITests/TrashJourneyTests.swift` and `scripts/ci.py`.
- **Control** The UI fixture requires `--ui-testing`, `--ui-trash-inventory` and
  a fixed mode. It uses the sample account and Space with in-memory Graph and
  DAV responses. The hosted seam requires the same sample context and an idle
  controller. It observes scene-specific task delivery and controller phase.
- **Inspection** The flag, `RaiunTrashUITestTransport-v1` and
  `RaiunTrashViewHostedTest-v1` must be present in Debug and absent from Release.
- **Verification** Six original native journeys retain their strict audits.
  Three new hosted cases cover inactive startup, stale context, cancellation
  and fixture admission. Current-source execution is pending.

## Incomplete features

Live OIDC acceptance, physical provider-copy delivery and upload, live copy/move and sharing actions, online-preview renderer/lifecycle acceptance, text editing, permission updates, guest invitation management, encrypted vaults, backup, background work and Files-provider integration remain pending. The internal-sharing account/controller integration passed hosted tests at `98009d5`; native UI and live-server acceptance remain incomplete. See [PARITY.md](PARITY.md) for current build and test results. These are partial capabilities, not release-ready substitutes. Keep unavailable actions clear and do not describe request builders as completed end-to-end behavior.

## DEV-LIMIT(IOS-014): Debug App Lock adapter fixtures

- **Location:** `DeviceAuthentication.swift`, `AppLockPreferences.swift` and their hosted tests.
- **Control:** Authentication/storage test drivers and private-root failure seams exist only inside `#if DEBUG`. Release uses the native device-owner authentication context and protected canonical preference store. No durable authentication grant is stored.
- **Scope:** Synthetic success/cancel/error, stale completion, read/write/uncertain-write checks are policy evidence. Physical Face ID/passcode, protected-data and system prompt behavior remain pending.
- **Integration:** Focused tested source34765d9 is retained; PR99 combined source has not run.

## DEV-LIMIT(IOS-015): Debug App Lock controller/service fixtures

- **Location:** `AppLockController.swift`, `AccountStorage.swift`, `AppStore.swift`, `FileLibrary.swift` and hosted tests.
- **Control:** Hosted-ready adoption, synthetic account reads and isolated Library/setting roots remain Debug-only. Production starts sealed, validates settings, and uses the same current epoch for credentials, requests, account tasks and content publication. No UI enable/lock-policy bypass is introduced.
- **Purpose:** Preserve singleflight bootstrap, exact origin/auth purpose, seal/drain/preparation, uncertainty reconciliation, late result refusal and truthful cleanup receipts. PR99 generated uploads and masked account-color projection now follow the same authority. Three new integration regressions are prepared, not executed.
- **Status:** Open. Focused hosted/unsigned validation does not establish combined-source or physical acceptance. No isolated validation workflow/helper is imported.

## DEV-LIMIT(IOS-017): Paired Debug App Lock root journeys

- **Location:** `AppLockUITestFixture.swift`, exact guarded AppStore/RaiunApp/scene-host selections and `AppLockJourneyTests.swift`.
- **Control:** Exactly one paired `--ui-testing --ui-app-lock <enabled-success|enabled-cancel-then-success|disabled>` request selects private canonical settings and a controlled auth driver. Invalid/conflicting requests stay sealed. No Keychain or live network fallback; ordinary sample fixture admission remains separate. All fixture branches are Debug-only.
- **Observer:** The opt-in fixed cover-reason/rejection-stage observer is bounded/deduplicated and admits only the paired enabled-success fixture. It records no user strings, IDs, paths or raw frames. `--ui-app-lock`/`RaiunAppLockUITestFixture-v1` and `--ui-observe-app-lock-cover`/`RaiunAppLockCoverObservation-v2` are required in Debug and absent in Release by main bundle inspection.
- **Evidence.** All five focused SE journeys passed at `34765d9`. The combined source retains their original assertions and strict `.all` audits. The Settings activation route is connected in source. Combined native tests, actual authentication and physical privacy snapshots remain pending.


## DEV-LIMIT(IOS-019) Saved folder shortcut requires an admitted scene

- The latest shortcut can wait in memory for up to 20 seconds through launch
  and unlock. A single admitted scene can claim it. Expiry, a cancelled unlock,
  a conflicting presentation or a change away from the account cancels it.
  No documents or identifiers are handed to the launcher.
- Quick note starts an ordinary draft using the format chosen in Drafts.
  Offline creation needs a previously verified Personal folder. Save locally
  before filing. Search, Drafts and Transfers open their own screens.
  Scan to Inbox checks Workflow setup and the destination before capture.
  New opens the Personal Add menu. Saved Items still asks the user to choose.
- The Quick actions widget uses four configurable foreground commands. It
  does not read an account or display transfer counts on the lock screen.
  Device signing requires the additional app ID `app.raiun.ios.actions`.
- The system entry has fixed metadata and requires the local device to be
  unlocked. The device lock and the app lock are separate.
- Native verification is pending. Check action discovery, Home Screen
  placement, warm and cold launches, device lock and App Lock on iPhone and
  iPad. Check account changes, replaced folders, and interrupted requests
  with synthetic server data.

## DEV-LIMIT(IOS-020) Bounded encrypted vault access

- **Control** The Files menu, browser and hosted tests require
  `RAIUN_VAULT_LINKED`. The unlinked iOS preflight keeps this control disabled.
- **Scope** One process-local encrypted Space presentation and one codec
  owner at a time. The app closes the presentation on App Lock, account or
  browser-generation changes, scene inactivity, scene disconnect, device
  protected-data loss or sheet close. An inactive secondary scene also
  revokes the open vault.
- **Text preview** An eligible `.txt` file opens a read-only UTF-8 preview
  inside the admitted vault browser. It fetches one complete nonempty object
  up to 256 KiB of text, verifies the version, exact length and all
  authenticated blocks, and rechecks admission before display. The view
  clears its text on close or revocation.
- **Verification** Hosted source tests cover sealed admission, sample account
  refusal, revoke-before-drain and the stale-sheet callback. The isolated build passed native linking and the synthetic codec test.
  Full encrypted fixtures in the app, secure keyboard, lock-cover
  capture, physical backgrounding and live-server acceptance remain pending.
- **Content transport** The candidate content client accepts epoch-bound,
  directly listed files with a strong ETag and an encoded length that fits
  the 256 KiB text limit. Online JPEG, HEIC, PNG, WebP and PDF previews
  and encrypted scan uploads use separate 32 MiB limits. JPEG and supported
  HEIC stills allow up to 6,144 pixels per edge and 25 million pixels total.
  PNG and WebP retain 4,096-pixel and 8,388,608-pixel ceilings. PDFs retain
  a 100-page limit. Individual offline media downloads allow 32 MiB.
  The client returns ciphertext in memory for the separate authenticated decoder.

- **Editing** The linked development candidate edits saved nonempty text
  and Markdown up to 256 KiB. Source pages target 32 KiB and retain
  the full document when saving a draft. iOS can submit a version-bound
  replacement in the foreground. Larger online edits support up to 32 MiB
  with sufficient free memory. Their separate protected drafts require a
  live vault and support page preview and verified replacement. Save as
  and offline editing remain limited to the smaller format. A draft needs
  fresh online verification before replacing its original.
- **Photos in encrypted backup** Full Photos access, an active scene and an
  unlocked vault are required. The app indexes up to 20,000 eligible captures
  after setup. It stops if the index is incomplete. Each page admits up to
  eight original resources, one at a time. It skips unavailable
  originals without requesting iCloud downloads. The session-only watch ends when
  the review closes. The separate saved opt-in restarts after online unlock
  and requires an active vault to prepare new files. A continuation of up
  to 20 seconds covers one encrypted upload
  already in progress under a unique name, with App Lock off. Test actual PhotoKit permission changes, memory, storage,
  cancellation and Live Photo recovery before raising these bounds.
- **Files in encrypted backup** iOS checks stable direct media against a selected vault
  subfolder. Original-name uploads need verified create-only server behavior. The
  descriptor writer checks regular files against storage and framing limits. The sealed account-bound camera setup
  persists across launches and rechecks the exact saved Files grant, folder
  identity and vault destination. A dedicated Files choice uses a protected
  record of at most 112 KiB including the bookmark. An existing profile
  reference or Photos setup allows 1 KiB, or 4 KiB with the optional
  destination chain and approval. To switch back, forget the dedicated
  setup and select the existing profile. This resets the cutoff. Older setups retain the profile-list
  revision rule until explicitly replaced. A review can inspect up to 2,048 eligible files in pages
  of 16. A page change checks the source and destination again. Users may approve one page for foreground upload using unique encrypted names. The vault must stay unlocked.

- **Encrypted transfers** Files import, copies in the same vault, camera uploads and exports support
  nonempty originals with signed 64-bit framed lengths and a 16 MiB staging reserve. Allow space for multiple copies while
  preparing or exporting. Only one download checkpoint per account survives.
  A different selection can replace it. Files exports require a provider that
  supports exclusive publication. Interrupted uploads use readback only after
  submission. There is no byte-offset upload resume or unattended vault unlock.
- **Vault folders** Moves and renames require a stable ID, a strong version
  tag and the same vault. Concurrent changes can still race the server.
  Move to Raiun Trash is a reviewed move within one vault. Permanent
  deletion, folder copying and moving between vaults remain unavailable.
- **Vault roots** Creation and proof storage are two server operations.
  Check any partial result before starting again. Folder rename needs an
  unused name, unchanged parent and proof, no related biometric enrollment
  and no possible private records for the account. Legacy opaque records
  from a different vault can also block this operation. Project metadata
  editing requires a confirmed vault project with matching drive and root
  IDs. A simultaneous manager edit can still race the Graph update.
- **Selection** Bulk changes handle up to 20 ordinary entries in one folder.
  Changes are sequential. Another client could change an item between the
  final check and a move or deletion. Save copies to Files handles files up
  to 16 MiB each and requires an exclusive write in the chosen destination.
- **Version restore** Verified historical contents can replace an existing
  writable ordinary file. This requires an eligible resource ID and strong
  current and historical tags. Empty or unknown-length versions and
  versions above 100 MiB cannot be restored through this action.
- **Snapshot** One foreground snapshot per vault can cover one supported file or a folder including hidden
  descendants, capped at 128 files, 64 directories and 512 MiB of ciphertext.
  Text and Markdown allow 256 KiB per file. JPEG, HEIC, PNG, WebP and PDF allow 32 MiB each.
  New captures keep ciphertext members on disk with a sealed manifest. Legacy
  inline envelopes remain limited to 8 MiB. Verify peak memory during native decoding. Browsing normally requires a fresh
  online unlock. Separate opt-in permits password-only access to one
  exact generation per sign-in through Settings with an active account. The
  device-only Keychain approval retains the vault proof. It contains no password or vault key.
  Replacement or removal revokes approval. Offline access cannot detect unseen
  password or revocation changes. The route makes no DAV requests, though
  normal startup may refresh. Individual downloads and drafts remain separate.
  Background capture is unavailable. Native acceptance remains pending.
- **Markdown** Preview parses pages of up to 16 KiB within the 256 KiB text
  limit. Formatting can differ across page boundaries. Links and images
  are disabled.
- **Automatic folder creation** Separate default-off consent allows empty
  ordinary folders on the device only, with matching subfolders enabled.
  Checks include up to 256 matching or proposed descendants and create
  at most 32 folders in a pass without file transfers.
  Contents wait for the next check. An uncertain creation suspends the pair
  until explicit review and re-enabling. Cloud creation, restores and deletes
  stay manual. Edits require separate consent. Foreground scheduling requires an unlocked session and unmetered network.
  Optional background checks require the same process, App Lock off and available
  protected data. iOS decides when to run and can stop a pass before 25 seconds. Native and physical acceptance remain pending.

## DEV-LIMIT(IOS-021) Shared with me inventory

One foreground check accepts up to 32 pages, 10,000 rows and 16 MiB of
response data. Each page has a 4 MiB limit. A failed check discards its partial
inventory. Opening a folder requires a current server permission and an
explicit same-origin DAV address with the selected resource ID. Each folder
listing accepts up to 500 children and 4 MiB of DAV response data. Navigation
can open folders up to eight levels below a shared root. DAV folder addresses
can be up to 16 KiB. Addressless shares, file preview and visibility changes
remain pending.

## DEV-LIMIT(IOS-022) Received plain-text preview

- **Purpose:** Read ordinary text from a verified received folder without creating a file, draft, recents entry or transfer.
- **Trigger:** Open an eligible row under **Shared with me**. The current integration supports plain UTF-8 text up to 256 KiB and requires OpenCloud's full resource ID, strong ETag and exact content length. Other files remain visible in listings.
- **Data:** The scene owns the text in memory. The download uses the current account's verified share and child permission. Background, App Lock, account changes and dismissal withdraw the preview.
- **Acceptance:** Scripted metadata/body tests cover the protocol and late cancellation. Native and live acceptance are separate.

## DEV-LIMIT(IOS-023) Synthetic project Space creation sheet

- **Type:** placeholder.
- **Purpose:** Test native name entry, explicit review, editing and cancellation.
- **Location:** `App/ProjectSpaceCreationUITestFixture.swift` and the Debug root route.
- **Control:** Both `--ui-testing` and `--ui-project-space-sheet-test` are required.
- **Data:** The fixture uses the fixed synthetic account and the production sheet and name validator. The callback records names in memory. It does not use the production creation host, network transport, credentials or journal. Product sample-account and network admission checks are unchanged.
- **Release behaviour:** Both the fixture and its root route are excluded by `#if DEBUG`. Release builds use the normal root.
- **Verification:** Run `ProjectSpaceCreationUITests` on an iPhone and iPad. Build Release and verify that the paired flags cannot open this route. This does not verify server permission, account changes, discovery, persistence or live creation.
- **Tested build and result:** Scratch proposal only; Xcode execution and Release artifact checks are pending.
- **Status:** open.

## DEV-LIMIT(IOS-024) Synthetic text copy review

- **Purpose:** Check the native Markdown Save as form, exact filename, original-name refusal, and explicit confirmation. Check folder selection and cancellation in the note Save as form.
- **Control:** The Debug root requires both `--ui-testing` and `--ui-text-copy-review-test`.
- **Data:** The form uses the built-in synthetic account and folders. It records the checked name and note destination in memory. The fixture has no access to credentials, drafts, or the network.
- **Release behaviour:** The fixture and its root route are excluded from Release. The archive check looks for the launch flag in the app binary.
- **Status:** Native execution and Release inspection are pending.


## DEV-LIMIT(IOS-025) Synthetic file-opening choice

The paired `--ui-testing --ui-file-opening-choice-test` route exists only in
Debug. It uses a fixed synthetic PDF and the same native choice view as Files.
Its callback records the selected action in memory after dismissal. The check
covers Cancel, Preview, and Share a copy without loading, writing, or sharing
any file. The unsigned Release verifier checks that the route marker is absent.
Production file-copy admission and the system activity sheet require separate
native testing.

## DEV-LIMIT(IOS-026) Synthetic Storm transfer summary

The paired `--ui-testing --ui-storm-transfers-test` arguments supply two
fixed in-memory transfer rows in Debug. The selected account has one
quarter-complete download and the second account provides an isolation
check. The fixture sends no request, writes no transfer history and
stays out of Release. The test captures the Files layout and verifies
that the summary opens Transfers.

## DEV-LIMIT(IOS-027) Synthetic text-editor history controls

The paired `--ui-testing --ui-document-editor-history-test` launch arguments
open a Debug-only screen. It exercises the real text tools using a fixed
in-memory sample. It has no account context, filesystem access, or network
operations. The production account and draft admission checks remain in
force in the rest of the app. Release builds omit the fixture and its route.
