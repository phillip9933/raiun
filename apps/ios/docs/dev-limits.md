# Development limits

## DEV-LIMIT(IOS-001): synthetic UI-test fixtures

- **Type:** functional test fixture.
- **Purpose:** Native UI journeys without a server account.
- **Location:** `App/UITestFixtures.swift`, `App/AppStore.swift`, `App/RaiunApp.swift`.
- **Release behaviour:** No synthetic account or capture overrides.
- **Control:** Fixture entry points and arguments are compiled inside `#if DEBUG`.
- **Verification:** Initial CI Release Simulator build passed at `c85388b`; artifact inspection remains pending.
- **Status:** Open; Debug-only.

`--ui-testing` installs a fixed synthetic account, Space and file list using the reserved `.invalid` domain. Fixture mode skips saved-account restoration and blocks account refresh network work. UI fixtures do not use a personal server or Keychain credential. `--ui-theme light|dark` selects Debug capture conditions only. Text size is controlled by the Simulator system setting, so accessibility audits can change it. The earlier forced large-text modifier has been removed. Fixtures are not server responses and do not establish protocol acceptance. The initial CI large-text audit timed out; the accessibility audit reported Dynamic Type unsupported.

## DEV-LIMIT(IOS-002): Offline and Transfers screens

- **Type:** Previously placeholder screens; source implementation now exists.
- **Location:** `App/LibraryViews.swift`, `App/FileLibrary.swift`, `Sources/RaiunCore/FileDownload.swift`, `Sources/RaiunCore/OfflineCatalog.swift`.
- **Resolution:** Implemented foreground ordinary-file download, account-scoped Offline catalog, local QuickLook, transfer progress/history/cancellation and interrupted-state restoration.
- **Verification:** Source and test cases exist, but the changes are newer than CI commit `c85388b`; compile, test and device verification are pending.
- **Status:** Resolved in source; unverified.

This is a foreground flow only. It does not implement uploads, background transfer, automatic resume, vault files, online QuickLook, or Files-provider integration. Offline removal deletes the local saved copy only.

## DEV-LIMIT(IOS-003): Debug URLProtocol adapter

- **Type:** Test transport injection seam.
- **Location:** `Sources/RaiunCore/HTTPTransport.swift`, `URLSessionTransport.init(testProtocolClass:)`.
- **Control:** The stored protocol-class list, initializer, and URLSession configuration injection are all inside `#if DEBUG`. Release has no initializer or injection branch.
- **Purpose:** Allow deterministic transport tests through Foundation `URLProtocol` fixtures.
- **Verification:** Source marker and conditional compilation reviewed; current local transport changes have not been compiled. Release artifact inspection is pending.
- **Status:** Open until current Debug/Release builds and artifact inspection confirm the boundary.

## Incomplete features

OIDC, uploads, copy/move UI, online file preview/editing, sharing and guest invitation management, encrypted vaults, backup, background work and Files integration are not implemented. These are product gaps, not approved mocks or release-ready substitutes. Keep unavailable actions clear. Do not describe navigation entries or request builders as completed behavior.
