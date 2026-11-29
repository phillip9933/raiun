# Favorites, search and Recents contract

## Status

This is an implementation map from Android source in the same checkout, reviewed 29 November 2026. Account-wide search is now in source and awaits native CI and live-server acceptance. Favorites and Recents remain unimplemented. Keep the four primary iOS destinations; expose these features within Files.

## Server contracts

Android `core/network/GraphFavoriteClient.kt` uses Graph POST `/graph/v1.0/me/drive/items/{remoteId}/follow` with an empty body and DELETE `/graph/v1.0/me/drive/following/{remoteId}`. The resource ID is one opaque encoded segment, including when its value contains a slash. Its tests include `storage$id!/folder name`. These are metadata actions without a server If-Match condition. Keep current account/resource admission checks and report server errors; do not imply atomic source-version protection.

The current iOS generic endpoint validator rejects encoded separators. Do not weaken DAV path validation to support Graph opaque identifiers. A dedicated Graph-action builder and narrowly admitted transport path are needed; validate the fixed action path, origin, method and encoded identifier together. Redirect refusal, bounded responses and redacted errors remain required.

Search support comes from authenticated OCS capabilities at `/ocs/v1.php/cloud/capabilities?format=json`, requiring `ocs.data.capabilities.dav.reports` to include `search-files`. Search uses DAV REPORT at `/remote.php/dav/spaces/` with XML `oc:search-files`. General search requests 51 results and displays 50 with an explicit capped state. Escape XML pattern text and cancel superseded queries. Never treat general search as a complete snapshot.

Favorites inventory uses the same REPORT mechanism with pattern `is:favorite`, requests only `oc:fileid`, and sets a limit of 100,001. Require HTTP 207, bounded entity-safe XML, unique hrefs, exactly one discovered owning Space, a single nonblank successful file ID and unique IDs per Space. A nonempty response needs a valid Content-Range total equal to its returned count, at most 100,000; empty may omit it. Failed/partial responses cannot establish favorite absence. The iOS HTTP response model currently omits headers, so completeness checks need a bounded header representation first.

Normalize only the documented `/remote.php/dav/spaces/` alias to `/dav/spaces/`. Preserve literal plus signs and reject foreign origins, sibling-prefix collisions, traversal and encoded path separators. Current iOS `DavMultistatus` expects a self row and direct children; REPORT requires a separate parser with its own geometry and completeness rules.

## Admission and local history

A search/favorite result is a locator, not a fabricated browser item. Hydrate it through ordinary ancestor folder listings, verify the final ID/path and refuse encrypted boundaries before enabling actions. Android bounds hydration to 32 requests and 256 targets and preserves an incomplete state. A future iOS implementation should also bound work and expose retry/incomplete states without discarding a prior valid result on failure.

Android Recents stores up to 100 per-account MRU `(spaceId,resourceId)` references after successful file opening, and resolves them against its resource index. There is no server Recents endpoint. iOS lacks that index: a small protected, account-removal-aware locator store and a stale-location resolution strategy are needed. Session-only history would not match Android restart persistence. Do not record a mere failed download or failed preview as a successful opening.

## Existing Android verification references

- `core/network/.../GraphFavoriteClientTest.kt`: methods, opaque-ID encoding, headers, redacted errors and redirects.
- `core/network/.../FavoriteSnapshotClientTest.kt`: complete/empty snapshots, partial totals, failed properties, duplicates, foreign/sibling paths, entities, DAV alias and encoded separators.
- `core/network/.../RemoteSearchClientTest.kt`: redirects/origins, literal plus, alternate IDs, vault exclusion and XML escaping.
- `core/sync/.../FavoriteHydratorTest.kt`: parent discovery, stale identity/path, renamed targets, bounded work, cancellation and exclusions.

These references guide the iOS contract; Android results do not validate Swift code or native UI.

## Current search implementation

`SearchClient` checks authenticated search capability and discovers the account's ordinary Spaces before each REPORT. It requests 51 matches and returns at most 50 locators. A separate parser checks origin, Space ownership, response status, duplicate paths/identities, encrypted markers and XML limits. It preserves literal plus signs and normalizes only the documented DAV alias. A capped result cannot establish inventory completeness. The current bounds are 4,096 UTF-8 query bytes, 2 MiB REPORT data, 8,192 XML nodes and 16 XML levels. Invalid or partial metadata fails visibly instead of becoming an empty result.

Files has a separate Search account action. The sheet identifies the account/server, waits 350 milliseconds after input changes, cancels superseded queries and shows loading, empty, capped, unsupported and retry states. Its result action is **Show in folder**. `SearchHydrator` rediscovers the Space and checks each ordinary ancestor plus the final resource ID, path and type, with at most 32 folder requests. Only a complete checked location can replace the normal browser context. A changed account or navigation generation rejects late results. No search locator directly authorizes a download, preview or mutation.

Normal Debug sample accounts show an explicit connected-server requirement and send no search requests. The separate IOS-009 fixture requires both `--ui-testing` and `--ui-search-results`. It sends the real search and location-check requests through an in-memory transport with fixed synthetic responses. Native tests check matching results, empty results and returning from Spaces to the verified Personal folder. No credentials, sockets or live accounts are used. Protocol, account/cancellation and native journey checks for this source are pending execution on GitHub. No live search acceptance has occurred.
