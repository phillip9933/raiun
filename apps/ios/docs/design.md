# Raiun iOS design

## Status and audience

This document describes the current SwiftUI source and the design direction for an iOS companion to the Android OpenCloud client. The intended users and product priorities are assumed to match the current Android client until confirmed. The initial CI baseline at `c85388b` (run `46147792229`) compiled Debug app/tests and an unsigned Release Simulator app, passed 14 core tests and two of four UI tests. Its Dynamic Type audit failed as unsupported and large-text audit timed out. Captures were exported but have no visual review pass. The later local download, offline catalog and account-removal source remains uncompiled and untested. Do not treat source or fixtures as proof of a working interface.

## Platform approach

Use native SwiftUI controls, navigation, typography, sheets, context menus, focus, VoiceOver, Dynamic Type and system appearance. Keep the Raiun visual identity and semantic color intent shared with Android, while allowing iOS layouts and interactions to follow iOS conventions. Do not reproduce Compose/Material controls as a web-like skin.

## Information architecture

The current iOS shell uses four native tabs: **Files**, **Offline**, **Transfers** and **Settings**. **Files** contains account context and discovered Spaces, then browses a Space with list/grid display, current-folder search, folder creation and deletion. Sign-in uses a server app password. **Offline** lists files saved for the selected account, opens the local copy with QuickLook, and allows its removal. **Transfers** shows foreground download progress and per-account history, with cancellation; restored in-progress entries become interrupted. Account removal clears that account's offline files and transfer history after cancelling active work. These latest behaviors are source-only, uncompiled and unverified. Keep native tab/stack navigation and visible account/server context.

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

1. **Connect:** current source enters a server, username and app password. OIDC/PKCE is planned, not implemented. When added, use browser OIDC/PKCE, return to Raiun, and select an account. Include cancellation, invalid server, browser-return failure and expired-session recovery.
2. **Browse and act:** browse available account/Space content and search the current folder. Current local implementation downloads ordinary files to Offline, shows progress/history, supports cancellation, and previews saved local copies with QuickLook. Upload, copy/move UI, online preview and conflict resolution are not implemented.
3. **Share:** inspect current permissions; create or manage an explicitly requested guest invitation; show the recipient path through the server web client. Opening management must not send an invitation.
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

## Accessibility and privacy

- Meet WCAG 2.2 AA mapped to native iOS behavior. Review VoiceOver labels/order, Dynamic Type and reflow, contrast, visible focus for keyboard use, and touch target size.
- Pair status color with text or an icon/shape cue. Announce validation and transfer changes accessibly.
- Keep labels persistent; do not use placeholders as the only field labels. Put validation beside the affected field.
- Keep destructive actions explicit and confirm irreversible changes. Keep account and resource scope visible at decision points.
- Avoid sensitive file names or content in notifications, screenshots, diagnostics and error text unless the user explicitly chooses that exposure.
- Store OAuth credentials and encryption material in the appropriate iOS protected storage. Never persist a vault password or unlocked key as a convenience fallback. Document iOS storage and backup boundaries before implementing these flows.
- External-app export of decrypted content must be a deliberate, explained handoff with a clear cleanup limitation.

## Capture and review plan

The first CI run exported screenshots, but they were not visually reviewed and no visual pass is claimed. Do not use Android captures as iOS evidence. Once the current source builds, capture the actual candidate with synthetic account/file data:

1. Sign-in, account choice and server-connection settings.
2. Personal list, file preview, empty state, error state, and search results.
3. Spaces and shares, including guest sender management without a native recipient-opening path.
4. Offline saved-file list and QuickLook preview; transfer progress, cancellation, interrupted history, and failure/recovery.
5. Encrypted-location unlock, locked/offline state and decrypted preview, with synthetic content only.
6. Backup setup, exclusions and paused/failed state.
7. Settings and account-color selection.

Review light and dark appearance on a compact iPhone and a larger iPhone. Check default and large Dynamic Type, and perform VoiceOver and keyboard/focus passes. The initial audit reported Dynamic Type unsupported; treat that as an open design/accessibility issue. Record device/simulator, OS version, build identity, route, state and capture path with each review. Mark unrun combinations pending. Screenshots are visual evidence only; they do not prove network, TLS, credential, encryption, backup or accessibility behavior by themselves.

## Evidence and related sources

- Android feature baseline: [`apps/android/README.md`](../../android/README.md).
- Android architecture and trust boundaries: [`apps/android/docs/CURRENT-ARCHITECTURE.md`](../../android/docs/CURRENT-ARCHITECTURE.md).
- Android mapped shared design: [`apps/android/docs/SHARED-DESIGN.md`](../../android/docs/SHARED-DESIGN.md).
- Android connection policy: [`apps/android/docs/SERVER-CONNECTIONS.md`](../../android/docs/SERVER-CONNECTIONS.md).
- Android sender-only guest boundary: [`apps/android/docs/OPENCLOUD-9.md`](../../android/docs/OPENCLOUD-9.md).
- Android encrypted storage limits: [`apps/android/docs/ENCRYPTED-VAULTS-PLAN.md`](../../android/docs/ENCRYPTED-VAULTS-PLAN.md) and [`apps/android/docs/ENCRYPTED-SECURITY-REVIEW.md`](../../android/docs/ENCRYPTED-SECURITY-REVIEW.md).
- Android backup behavior: `apps/android/feature/files` and `apps/android/core/sync`.

Visual references in the repository root (`docs/screenshots/android-files-list.png`, `android-files-grid.png`, `android-light.png`, and `android-dark.png`) show Android only. They help identify information hierarchy and visual tone; they are not iOS captures or a pixel-level target.
