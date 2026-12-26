# Favorites, search and Recents contract

## Status

This is an implementation map from Android source in the same checkout, reviewed 29 November 2026. Account-wide search passed core and hosted checks at `9872134`; native UI journeys completed functional assertions but failed accessibility checks. Favorites now has source for complete inventory, a protected cache, checked location navigation and file add/remove actions; native verification is pending. Recents remains unimplemented. Keep the four primary iOS destinations; expose these features within Files.

## Server contracts

Android `core/network/GraphFavoriteClient.kt` uses Graph POST `/graph/v1.0/me/drive/items/{remoteId}/follow` with an empty body and DELETE `/graph/v1.0/me/drive/following/{remoteId}`. The resource ID is one opaque encoded segment, including when its value contains a slash. Its tests include `storage$id!/folder name`. These are metadata actions without a server If-Match condition. Keep current account/resource admission checks and report server errors; do not imply atomic source-version protection.

The current iOS generic endpoint validator rejects encoded separators. Do not weaken DAV path validation to support Graph opaque identifiers. A dedicated Graph-action builder and narrowly admitted transport path now validate the fixed action path, origin, method and encoded identifier together. Redirect refusal, bounded responses and redacted errors remain required.

Search support comes from authenticated OCS capabilities at `/ocs/v1.php/cloud/capabilities?format=json`, requiring `ocs.data.capabilities.dav.reports` to include `search-files`. Search uses DAV REPORT at `/remote.php/dav/spaces/` with XML `oc:search-files`. General search requests 51 results and displays 50 with an explicit capped state. Escape XML pattern text and cancel superseded queries. Never treat general search as a complete snapshot.

Favorites inventory uses the same REPORT mechanism with pattern `is:favorite`, requests only `oc:fileid`, and sets a limit of 100,001. Require HTTP 207, bounded entity-safe XML, unique hrefs, exactly one discovered owning Space, a single nonblank successful file ID and unique IDs per Space. A nonempty response needs a valid Content-Range total equal to its returned count, at most 100,000; empty may omit it. Failed/partial responses cannot establish favorite absence. The iOS response model now exposes only optional `Content-Range`, bounded to 256 UTF-8 bytes without control characters before the body is read; invalid headers fail rather than becoming absent metadata.

Normalize only the documented `/remote.php/dav/spaces/` alias to `/dav/spaces/`. Preserve literal plus signs and reject foreign origins, sibling-prefix collisions, traversal and encoded path separators. Current iOS `DavMultistatus` expects a self row and direct children; REPORT requires a separate parser with its own geometry and completeness rules.

## Admission and local history

A search/favorite result is a locator, not a fabricated browser item. Hydrate it through ordinary ancestor folder listings, verify the final ID/path and refuse encrypted boundaries before enabling actions. Android bounds hydration to 32 requests and 256 targets and preserves an incomplete state. The iOS hydrator bounds ancestor requests to 32. Favorites preserves a prior saved list when a refresh fails and identifies its freshness.

Android Recents stores up to 100 per-account MRU `(spaceId,resourceId)` references and resolves them against its resource index. Its internal reading route records after copying validated preview bytes, before the preview decoder runs; external opening records after the activity launch succeeds. This is opening/handoff history, not proof of document rendering. There is no server Recents endpoint. iOS uses a protected, account-removal-aware locator store and fresh location checks. It does not have Android’s resource index; a moved or renamed stale locator remains unavailable until the file is opened again from its current location. Never substitute a same-name replacement.

## Existing Android verification references

- `core/network/.../GraphFavoriteClientTest.kt`: methods, opaque-ID encoding, headers, redacted errors and redirects.
- `core/network/.../FavoriteSnapshotClientTest.kt`: complete/empty snapshots, partial totals, failed properties, duplicates, foreign/sibling paths, entities, DAV alias and encoded separators.
- `core/network/.../RemoteSearchClientTest.kt`: redirects/origins, literal plus, alternate IDs, vault exclusion and XML escaping.
- `core/sync/.../FavoriteHydratorTest.kt`: parent discovery, stale identity/path, renamed targets, bounded work, cancellation and exclusions.

These references guide the iOS contract; Android results do not validate Swift code or native UI.

## Current core Favorites inventory

`FavoriteInventoryClient` checks authenticated search support and rediscovers ordinary Spaces before requesting the full inventory. Its dedicated XML parser accepts at most 32 MiB and 100,000 rows. It retains only one response subtree at a time, bounded to 256 nodes, with a 16-level depth limit and 2,000,001 nodes across the response. Opaque account, Space and resource identities and owning paths use exact UTF-8 comparisons. The parser rejects duplicate, malformed, partial, unowned and encrypted-Space rows as a whole response. Space-root favorites and `.vault` paths are explicitly unsupported; they cannot silently disappear and establish absence.

The verified `FavoriteSnapshot` and unknown-kind `FavoriteLocator` have no public constructors or Codable conformance. A locator contains no fabricated file/folder type or actionable version. The Favorites overload of `SearchHydrator` performs the same bounded discovery, ordinary ancestor and final ID/path checks as search, deriving the item type from the authoritative parent listing. A failed refresh must leave prior local state unchanged; persistence and UI own that boundary. New completeness, header, Unicode identity, 100,000-row, cancellation and hydration tests are in source and await native GitHub execution. No live-server Favorites acceptance is claimed.

## Current search implementation

`SearchClient` checks authenticated search capability and discovers the account's ordinary Spaces before each REPORT. It requests 51 matches and returns at most 50 locators. A separate parser checks origin, Space ownership, response status, duplicate paths/identities, encrypted markers and XML limits. It preserves literal plus signs and normalizes only the documented DAV alias. A capped result cannot establish inventory completeness. The current bounds are 4,096 UTF-8 query bytes, 2 MiB REPORT data, 8,192 XML nodes and 16 XML levels. Invalid or partial metadata fails visibly instead of becoming an empty result.

In Files, expand Search and choose **Account** to broaden a folder search. **This folder** restores the query to the folder filter. Account search uses an inline view on compact screens and a sheet on regular screens. The sheet identifies the account and server, waits 350 milliseconds after input changes, cancels superseded queries and shows loading, empty, capped, unsupported and retry states. Its result action is **Show in folder**. `SearchHydrator` rediscovers the Space and checks each ordinary ancestor plus the final resource ID, path and type, with at most 32 folder requests. Only a complete checked location can replace the normal browser context. A changed account or navigation generation rejects late results. No search locator directly authorizes a download, preview or mutation.

Normal Debug sample accounts show an explicit connected-server requirement and send no search requests. The separate IOS-009 fixture requires both `--ui-testing` and `--ui-search-results`. It sends the real search and location-check requests through an in-memory transport with fixed synthetic responses. Native tests check matching results, empty results and returning from Spaces to the verified Personal folder. No credentials, sockets or live accounts are used. At `9872134`, 27 core search/hydration cases and ten hosted account/cancellation cases passed on all three GitHub runners. The two native journeys completed their functional assertions but failed strict accessibility checks; later layout changes need another run. No live search acceptance has occurred.

## Native Favorites and cache

Files opens Favorites for the current account. The screen distinguishes an unchecked inventory, a saved list and a complete server check. It retains the last saved list on refresh failure and never infers membership from a partial response. Rows identify their Space and offer checked Show in folder navigation. File actions use explicit Add to Favorites and Remove from Favorites commands. A server acknowledgement triggers a complete refresh; until that succeeds, the list remains marked as saved and possibly out of date. Folder membership changes are unsupported.

`FavoriteInventoryStore` stores a bounded inventory beneath the private Library directory, with exact account/server/Space binding, protected files, backup exclusion and atomic replacement. It retains no credentials. Its serialized owner keeps cache work off the main actor. New work cancels and waits for its predecessor before credential, network and cache operations. Account removal drains that work before the existing durable removal journal runs cache cleanup. The journal callback creates a permanent account tombstone before removing cache leaves, so interrupted cleanup cannot admit a late write. Startup recovery repeats that cleanup.

Normal sample-account UI tests cannot access Favorites credentials, network or cache. Hosted tests use an explicit Debug-only isolated service seam (IOS-010). These tests and the new native boundary journey await GitHub execution. No live Favorites or physical storage acceptance is claimed.

## Recents implementation in progress

The core history retains at most 100 entries per account in call order, so clock changes do not reorder the most recent opening. Its private archive binds the exact account/server and stores only Space/resource identities, remote location, display name and presentation time. It stores no credentials, local paths or actionable file objects. A complete history write atomically replaces the prior file. A permanent removal marker is created only after durable account-removal intent. Payload decoding is bounded to 4 MiB; strings and URL fields have separate limits.

The native preview integration records **preview presented**. It first checks the current admitted account, ordinary offline metadata, private catalog file, protected-data availability and QuickLook support. A successful UIKit presentation completion is separate from document rendering. Late completions from a cancelled or changed account must not create history. Native lifecycle checks remain pending.

Files exposes Recents with account context, local opening dates, Show in folder and Remove from Recents. Removal affects history only. Show in folder discovers the current Space and checks ordinary ancestors, the final resource ID, exact path and file type before replacing browser state. A stale or replaced path fails visibly. Current native preview support is for saved Offline files; online preview remains pending. New core, hosted and UI tests require GitHub execution before this work is considered verified.
