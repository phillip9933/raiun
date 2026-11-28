# Development limits

## DEV-LIMIT(IOS-001): synthetic UI-test fixtures

- **Type:** functional test fixture.
- **Purpose:** Native layout and accessibility checks without a server account.
- **Location:** `App/UITestFixtures.swift`, `App/AppStore.swift`, `App/RaiunApp.swift`.
- **Release behaviour:** No synthetic account or capture overrides.
- **Resolution:** Verify the Release artifact excludes the fixture entry points.
- **Verification:** Default launch requires sign-in; Release artifact inspection remains pending.
- **Tested build and result:** No native run yet.
- **Status:** open. Scope: Debug builds only.

`--ui-testing` installs a fixed synthetic account, Space and file list for native UI tests. Its host uses the reserved `.invalid` domain. Fixture mode skips saved-account restoration and blocks account refresh network work; UI tests do not use a personal server or Keychain credential. The UI-test fixtures and configuration branches are compiled inside `#if DEBUG` blocks.

The `--ui-theme light|dark` and `--ui-large-text` arguments select capture conditions in Debug. They do not alter Release behavior. UI fixtures are not server responses and do not establish network or protocol acceptance. Offline and Transfers screens remain empty placeholders in normal app mode; their fixture captures are not feature evidence.

**Control:** release configurations compile without these Debug-only fixture branches. The CI job also disables code signing and uses synthetic data on disposable iOS Simulators.

**Review:** remove this limit when the UI-test journey can use an isolated, deterministic test seam that cannot reach production accounts, or retain it with an updated scope and review date when capture needs remain.

## Incomplete features

Offline files, transfer execution/history, OIDC, vaults, backups, guest invitations, background work and Files integration are not implemented. These are product gaps, not approved mocks or release-ready development substitutes. Keep their UI clearly empty or unavailable until real behavior and tests exist. Do not describe their presence in navigation or request builders as completed features.

## IOS-002: Offline and Transfers empty screens

- **Type:** placeholder.
- **Purpose:** Establish navigation while storage and transfer execution are developed.
- **Location:** `App/SettingsView.swift`.
- **Release behaviour:** Real account-scoped offline inventory and transfer queue.
- **Resolution:** Replace empty screens with implemented storage and transfer flows.
- **Verification:** Download, cancellation, relaunch, account removal and disk-error tests.
- **Tested build and result:** Not implemented or tested.
- **Status:** open. Reachable in all builds; blocks a complete release.
