# iOS architecture

## Status

This map describes source only. The current app and package have not been compiled or tested for this baseline. The Swift package has unit-test source and the Xcode project has UI-test source; test code is not execution evidence.

**Documentation review gap:** These new English documents have not yet had a full ASD-STE100 Issue 9 terminology review.

## Components

| Component | Location | Current role |
| --- | --- | --- |
| SwiftUI host and screens | `App/` | App lifecycle, sign-in, account/Space browser, settings and four-tab shell. |
| App state and storage | `App/AppStore.swift`, `App/AccountStorage.swift` | Main-actor state, account routing, generation checks, metadata file and Keychain password access. |
| Shared native contracts and protocol | `Sources/RaiunCore/` | Swift models, OpenCloud Graph and WebDAV requests/parsing, URL policy, bounded ephemeral transport. |
| Package tests | `Tests/RaiunCoreTests/` | Protocol and policy fixtures; not a server integration. |
| UI tests | `UITests/` | Explicit Debug-only synthetic UI journeys and screenshot attachments. |

`RaiunCore` is the shared Swift contract for the iOS host and future Swift modules. Android remains a separate Kotlin/Compose application with its own implementation. Do not require an Android runtime refactor or shared runtime to evolve the iOS app.

## Current request and trust boundaries

1. `LoginView` accepts an HTTPS server URL, username and app password. `AppStore` calls Space discovery with Basic credentials before storing the account. This is not OIDC. Browser authorization, PKCE and a native OAuth library such as AppAuth are deferred; do not add a hand-written OIDC flow.
2. Account metadata (ID, server URL, username and display name) is written to an atomically replaced, complete-file-protected Application Support file. The directory is excluded from device backup. The app password is stored separately in Keychain with `WhenUnlockedThisDeviceOnly` and synchronization disabled. Removing an account removes its Keychain item and metadata entry. Do not log credentials or server response bodies.
3. `AppStore` selects an account and creates an `OpenCloudClient` bound to that account's server origin. The client uses account-scoped Basic authorization for its request. `URLSessionTransport` uses an ephemeral session with cookie storage, URL credential storage, disk cache and redirects disabled; it bounds response bytes and returns generic network errors.
4. `EndpointPolicy` accepts HTTPS only, checks exact server origin, constrains Graph pagination to the expected API path, and constrains DAV resources to the discovered Space root. XML parsing validates response paths and metadata before the browser uses them. The server remains the authorization authority.
5. Mutations refresh item identity/version before delete or move, use strong ETags, and prohibit MOVE overwrite. Upload creation/replacement conditions are request builders only; no uploader currently executes them. They do not prove the server has an atomic conditional finalization contract.
6. Vault roots/items are excluded or refused. The app has no vault cipher, offline store, background transfer executor, share workflow or Files extension. These features need an explicit storage, lifecycle and trust-boundary design before implementation.

## Native contracts and modularity

Keep portable value types and server protocol rules in `Sources/RaiunCore/`. Keep SwiftUI lifecycle, Keychain and Apple frameworks in `App/`. Inject `HTTPTransport` for deterministic protocol tests; do not let test fixtures bypass release endpoint policy. Add new protocol capabilities to the Swift contracts with focused tests, then connect them through `AppStore` and native screens.

Use Apple platform services for authentication, protected credentials, file access and background work. AppAuth/OIDC integration is a later stage. If encrypted folders are implemented, first assess whether a narrow, independently tested Swift-compatible rclone-crypt codec can be used; keep it optional and isolated. Do not port broad Android runtime layers or claim compatibility before cross-client fixtures and server/device acceptance.

## Staged implementation and acceptance

1. Compile and run current package and UI tests on the pinned macOS/Xcode/Simulator environment. Review captured light, dark and large-text states.
2. Add OIDC with authorization code + PKCE using an established library, with an isolated return flow and Keychain token lifecycle. Test cancellation, expiry, account switching, logout and origin separation.
3. Complete ordinary browsing, preview, upload/download, conflict and cancellation journeys. Enforce server-origin and Space-root scope at the protocol boundary. Test against a controlled OpenCloud server as well as fixtures.
4. Design offline and background transfer storage before implementation. Use account-bound protected staging, cancellation and recovery rules; exercise interruptions and relaunch on physical devices. Add Files integration only with explicit provider lifecycle and access controls.
5. Treat vault encryption as a separate optional project stage. Require cross-client cryptographic fixtures, protected key lifecycle, offline verification, and explicit plaintext export limits before acceptance.

Simulator UI, package tests and an unsigned Release compile do not establish real OIDC, Keychain, server, TLS, background execution, Files or physical-device acceptance. Do not claim feature parity until the relevant native journeys are exercised.
