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
- **Purpose:** Allow the synthetic Files destination to open the upload confirmation and real system document picker, cancel it, and reopen it. New-folder submission and Upload remain disabled in fixture mode. No file is selected or injected, and the test makes no explicit picker screenshots or hierarchy attachments. Existing strict accessibility audits remain unchanged.
- **Verification:** At `2c48cd5`, system-picker open/cancel/reopen passed on iOS 18.5 phone, iOS 18.5 tablet and iOS 26.5 phone. Release bundle inspection passed. At current run `46645428400`, the journey passes the same three configurations; the SE journey is incomplete after its unchanged 120-second allowance. This journey does not establish provider-copy delivery or successful upload acceptance.
- **Status:** Open until native validation confirms the boundary.

## DEV-LIMIT(IOS-009): Debug in-memory search journey

- **Type:** Test-only protocol responses and native UI journey.
- **Location:** `App/SearchUITestFixture.swift`, `App/UITestFixtures.swift`, `App/AppStoreSearch.swift`, `UITests/SearchJourneyTests.swift`.
- **Control:** Both `--ui-testing` and `--ui-search-results` are required. The argument parser, transport type, fixture data and AppStore override are inside `#if DEBUG`. Normal `--ui-testing` launches keep the sample-account Search boundary. Release has no override.
- **Purpose:** Exercise the real `SearchClient`, REPORT parser and `SearchHydrator` with the existing fixed account, Space and five synthetic items. Native tests capture matching and empty results. The matching journey leaves Personal for Spaces, searches, and restores the verified Personal folder through Show in folder. Strict `.all` accessibility audits remain active.
- **Data:** The in-memory transport admits only the fixed `.invalid` server and exact read-only GET, REPORT and PROPFIND routes. It uses a fixed public sentinel for the core credential parameter, without credential lookup, Keychain, sockets or a network fallback. Responses, patterns and results remain in memory; native attachments contain synthetic data only. No preview, transfer, account change or mutation is enabled.
- **Verification:** Account-search protocol/hydration coverage passed in the 299 core cases at `62a0aa2`. Standard Search UI ran on iOS 18.5 phone/tablet but strict audits failed. Maximum-text Search failed before audit on the phone because native Select All was unavailable for query replacement; the tablet reached and failed the strict audit. iOS 26 app tests failed compilation and iOS 27 app/test compilation failed. The bundle inspector verified `--ui-search-results` and `RaiunSearchUITestTransport-v1` present in Debug and absent from Release at `2c48cd5`; current iOS 26 Release bundle inspection also passed. In primary run `46645428400`, all four Release Simulator/device builds and bundle inspections pass. Maximum Search fails result visibility before audit on the iOS 18.5 phone; tablet, iOS 26.5 phone and SE reach and fail the strict audit. In the separate focused run `46654814831` at `16cfb7`, the phone lane fails a keyboard-absence assertion before centering or audit; later recording frames show populated input, empty results and a dismissed keyboard, so its observation timing remains unresolved. The tablet lane completes in 87.403 seconds and reaches the strict audit, which reports nine findings: three without issue elements and six Dynamic Type findings. No allowance failure or runner recovery is recorded for that tablet lane. These isolated experiment results do not replace the primary results.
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

## DEV-LIMIT(IOS-014): Debug app-lock adapter tests

- **Type:** Hosted-test private-root, protected-data and authentication-context drivers.
- **Purpose:** Exercise strict persisted settings and request cancellation/stale-result boundaries without touching the real settings path or presenting device authentication. The explicit Debug test initializer can also report failure after a real private write to check unresolved-state recovery.
- **Location:** `App/AppLockPreferences.swift`, `App/DeviceAuthentication.swift`, `AppTests/AppLockPreferencesTests.swift`, `AppTests/DeviceAuthenticationTests.swift`.
- **Control:** Override properties, initializers, driver type and branches exist entirely under `#if DEBUG`. There is no launch argument or environment override. Default construction uses the canonical Application Support path, actual protected-data availability and a fresh real LAContext. The Stage 3 controller uses the real adapters; enable UI and per-scene lifecycle activation remain pending.
- **Release behaviour:** No controlled context, private-root/protection injection or reported-failure-after-write override. Default construction disables that Debug fault; it has no launch or environment switch. Literal Debug markers `RaiunAppLockPreferencesTestRoot-v1` and `RaiunAppLockAuthenticationTestDriver-v1` must be absent from the Release app and its companion binaries. Native adapter source uses the fixed Face ID purpose string.
- **Verification:** Stage 2 run `46710883429` at `62897f5` passed all eleven hosted cases, formatting, Debug build and positive Debug markers, with no skip/allowance/recovery. This includes the private immutable-file replacement-denial fixture. Release compilation timed out at its remaining 409.08-second allocation (409.34 seconds elapsed); inspection did not run. Later run `46730233650` at `ca82d479` passed unsigned Release Simulator compilation and exclusion of all three Debug-driver markers. Its complete hosted suite passed 228 cases with 2 explicit physical skips; the overall services job still failed during Simulator shutdown. Historical failures remain separate. A2 run `46750975392` at `7d86fb32` passed all fourteen settings methods within the complete 259-pass/two-physical-skip hosted suite, including the real private replacement followed by reported failure and fresh read-only reconciliation. Formatting, Debug inspection and cleanup passed; its independent unsigned Release job passed bundle/purpose inspection and all three marker exclusions. Test-driver success is not device authentication. The existing complete-protection helper may have no observable protection class on Simulator; physical locked-device storage denial remains unverified. No authentication grant or unlocked state is persisted.
- **Resolution:** Retain only while isolated adapter tests need controlled dependencies; review actual Release artifact exclusion before distribution. Complete controller/service enforcement before exposing enable UI.
- **Status:** Adapter/fault-driver hosted boundaries and Release exclusion verified at `7d86fb32`; physical/native authentication acceptance remains open. Scene/privacy/root and enabled Settings UI need separate validation. No completed app-lock or device-security acceptance is claimed.

## DEV-LIMIT(IOS-015): Debug app-lock controller/service fixtures

- **Type:** Hosted-test controller, local content and verified removal-receipt fixtures.
- **Location:** `App/AppLockController.swift`, `App/AppStore.swift`, `App/AccountStorage.swift`, `App/FileLibrary.swift` and their app-lock hosted tests.
- **Control:** Test initializers, root/loader/context inputs, fixture state, explicit hosted preparation/commit and synthetic receipt reader exist only inside `#if DEBUG`. Production FileLibrary requires the same controller owned by AppStore; there is no nil-access or ready-disabled Release fallback. The explicit private-root library convenience creates one ready-disabled hosted controller. Existing `adoptUITest` can configure only a fresh controller and cannot reopen a sealed or failed one. Repeated ready fixture account changes retain their assertions and rotate browser generation.
- **Release behaviour:** Canonical protected settings, one private policy owner, actual storage/native authentication and sealed bootstrap. No fixture factory, alternate content loader or synthetic journal reader survives Release. Debug literal marker `RaiunAppLockControllerHostedFixture-v1` must be absent from the app and companion binaries.
- **Purpose:** Verify complete service denial and readmission ordering without real credentials, user files, native authentication or a live server. The synthetic receipt path uses the actual journal replay/commit contract; it does not test Keychain deletion.
- **Verification:** Run `46730233650` at `ca82d479` passed all 228 executable hosted cases, with 2 explicit physical-protection skips and no incomplete cases, allowance errors or runner recoveries. The services job failed only at its 30-second Simulator shutdown phase; subsequent exact owned Simulator deletion succeeded. The independent Release job passed compilation and all three driver-marker exclusions. Both jobs retain 25/23-minute job/script limits, a 600-second phase ceiling and 120-second case cap. Seven helper regressions are separate from these native results. No failure, timeout or audit was waived. A1 run `46740970166` at `86d700e` passed 245 hosted cases with two explicit physical skips, all 17 new scene regressions, formatting, Debug compilation and cleanup. It had no failed/incomplete cases, allowance errors or recoveries. Its independent unsigned Release job passed compilation and all three exclusions. The lifecycle candidate uses the existing Debug storage/authentication seams and real scene-registration methods; it adds no Release test entry. A2 run `46750975392` at `7d86fb32` completed 261 exact hosted cases: 259 passes and two explicit physical-protection skips, including all fourteen settings transaction methods. There were no failed/incomplete cases, allowance errors or recoveries. Formatting, Debug markers, attachment export, owned Simulator cleanup and unchanged source/dependency checks passed. The independent unsigned Release Simulator build, bundle/Face ID purpose inspection and all three marker exclusions passed. These settings tests use controlled authentication and concrete private storage, not real device authentication.
- **Status:** Controlled hosted boundaries, scene-controller/settings regressions and Release exclusion verified at `7d86fb32`. No enable UI or per-scene production observer was connected at that source. A3 scene/privacy/root integration remains unvalidated; Settings activation, snapshot privacy, screen-reader and physical authentication acceptance remain open. Complete these checks before app-lock acceptance.

## DEV-LIMIT(IOS-017): Paired Debug app-lock UI fixture

The enabled Details journey now selects the product's in-root **Actions**
control instead of a long press. Its Details, background/return, locked, fresh
unlock, old-modal absence and strict `.all` assertions remain. The SE clip
comparison at `910a9ff`, run `47218715040`, still reported `leaf-bounds` on the
native long-press context menu; that failure remains evidence. The new input
path has not run. Disabled-mode context-menu journeys remain separately required.

- **Location:** `App/AppLockUITestFixture.swift`, Debug branches in `AppStore.swift`, `AppLockSceneHost.swift` and `RaiunApp.swift`, fixed result metadata in `AppLockModalVisibility.swift`, `AppTests/AppLockUITestFixtureTests.swift`, `AppTests/AppLockSceneHostTests.swift`, and `UITests/AppLockJourneyTests.swift`.
- **Control:** Exactly one `--ui-testing --ui-app-lock <enabled-success|enabled-cancel-then-success|disabled>` pair selects a private fixture. Missing, duplicate, malformed or conflicting fixture options remain sealed; they never fall through to ordinary sample adoption or saved accounts. An absent option preserves normal initialization. All fixture code and selection branches are inside `#if DEBUG`.
- **Data and authority:** A unique private temporary root holds real canonical settings. The existing controlled authentication driver supplies fixed success/cancellation results, while actual bootstrap, scene registration, preparation, admission and Store publication remain required. Fixed synthetic file metadata is seeded only inside a current admitted publication. No Keychain, live account or network fallback is used. Each launch starts fresh; Home/activate retains that process. This is not force-quit persistence acceptance.
- **Release boundary:** `--ui-app-lock`, `RaiunAppLockUITestFixture-v1`, `--ui-observe-app-lock-cover` and `RaiunAppLockCoverObservation-v2` must be present in Debug and absent from Release alongside the existing three app-lock controls. Source projection checks preserve normal Release initialization; exact native binary inspection remains required.
- **Verification:** Nine hosted fixture methods and five actual-touch UI journeys are prepared. The UI lane fixes SE3/iOS27.2, light appearance and default-large text with readback, requires thirteen named PNG/hierarchy pairs, and keeps every strict `.all` audit and existing time limit. Seventeen validation-helper regressions passed in a read-only, credential-free, networkless disposable environment. No new Swift/native/UI acceptance is claimed from these checks. Same-source services and unsigned Release run separately.
- **Status:** Open. Real Face ID/passcode, system-prompt lifecycle, first-frame/app-switcher privacy, VoiceOver, physical protected-data denial and actual multiple-scene acceptance remain pending. The Settings enable control is still disconnected.

The isolated cover diagnostic adds one exact `--ui-observe-app-lock-cover` option,
admitted only with the paired `enabled-success` fixture. Ordinary launches omit it.
The runner's explicit `--observe-cover` option passes a test-runner environment
value; only the original Details journey appends the app flag. This isolated
branch opts in on push; manual UI runs default to observation off. All five
journeys, actions, assertions, strict audits and case limits remain required.

After the first actual host admission, at most sixteen distinct reason/stage pairs
emit public OSLog notices in the synthetic subsystem/category. Each notice has
one allowlisted controller phase, a fixed rejection stage and seventeen boolean facts. The cap and
deduplication run before view-state reads. No account/file strings, identifiers,
paths, credentials, arbitrary descriptions, asynchronous tasks or view-lifecycle
file/network writes are added. Diagnostic notices can affect timing and do not
establish a product fix. Actual decisions, service barriers and Release behavior
remain unchanged. Unavailable results carry the stage of the existing failed
guard; Release ignores that metadata and still denies admission. The assessment
is not repeated. Stage values cover containment, ownership, presentation graph,
transition state and leaf attachment/geometry/visibility. Only unavailable
observations can carry such a stage; all other events use `none`. The v1 evidence
is retained with its original source, and the v2 validator rejects mixed schemas.

The owned-Simulator log query runs once after required attachment export, with
the exact subsystem/category, a thirty-second cap and the existing evidence
budget, preserving the cleanup reserve. Missing, malformed or oversized notices
fail diagnostic evidence collection; native failures remain failures. The
native notice collection and the new Swift fixture-gating check remain unverified.
SE source `10da03f` still has four UI passes and one Details-menu precondition
failure, with the privacy surface directly visible before the failed wait. The
earlier hosted partial-sheet result does not establish this native guard's cause.
At source `c0b2abd`, run `47152815353` observed modal-unavailable while controller,
Store, scene, epoch and root physical facts remained current. It did not name
the internal return stage. That run has three UI passes, one Details failure and
one Cold termination allowance/incomplete case with runner recovery. Hosted
compilation timed out before any case ran; unsigned Release passed separately.
These failures remain failures. The new return-stage metadata and focused hosted
cases are prepared; no native result for this refinement is claimed.

## Incomplete features

Live OIDC acceptance, physical provider-copy delivery and upload, live copy/move and sharing actions, online-preview renderer/lifecycle acceptance, text editing, permission updates, guest invitation management, encrypted vaults, backup, background work and Files-provider integration remain pending. The internal-sharing account/controller integration passed hosted tests at `98009d5`; native UI and live-server acceptance remain incomplete. See [PARITY.md](PARITY.md) for current build and test results. These are partial capabilities, not release-ready substitutes. Keep unavailable actions clear and do not describe request builders as completed end-to-end behavior.
