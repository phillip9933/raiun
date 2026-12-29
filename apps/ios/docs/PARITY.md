# Android feature parity

The published baseline is [Android 1.7.1](https://github.com/phillip9933/raiun/releases/tag/android-v1.7.1), source `361fdb7`. The December 21 comparison also uses Android’s local 2.0.0-beta.14 changes on that base. Android source and test paths identify each feature. The iOS source includes native account and Space browsing, foreground transfers, an account-scoped offline catalog, Quick Look and journaled account removal.

## Current iOS validation

### Mobile 2.0 follow-up after iOS build 7

These changes are in local source. They replace the earlier limits below where they differ. Portable tests exercise the storage, protocol and decision rules. The last installed builds predate this work.

| Journey | Behavior to verify on both platforms |
| --- | --- |
| Resume an edit | Open **Drafts** without service after relaunch. Text, Markdown and supported OpenCloud notes keep the saved version. iOS saves to the device. Use **Show original folder** online to compare or upload. A previous upload and a newer edit remain distinct. |
| Keep a folder offline | Review the whole ordinary tree, then process up to 20 downloads at a time. Retry after interruption. Unchanged saved files count toward progress. A failed refresh keeps the old copy. Expand **Moved files** to check changed paths. Clean up interrupted saves in **Transfers** before resuming. Try 20, 21 and 250 files. |
| View a camera photo | Open a 4,032 × 3,024 JPEG and an eligible HEIC from an encrypted location, a saved file and a folder snapshot. Lock during decoding. Check the on-screen image disappears. |
| Use a received share | Preview eligible text, images and PDFs, or save a separate copy to Files. A writable received folder can accept an explicitly confirmed new file with a unique name. Test read-only grants, revocation and a missing parent proof on a direct share. |
| Sign in | Test an advertised iOS client, an administrator-provided ID, public native registration and a server refusing registration. A browser sign-in uses the issuer's advertised code flow. |
| Recover a missing cloud file | Compare first. If the device copy still matches the previously verified version, review **Save device copy to cloud**. Check the resulting unique name and unchanged sync history. Interrupt after submission and check there is no automatic replay. |
| Work between locations | Open an unlocked vault. Prepare an encrypted copy from an ordinary folder or confirm an unencrypted export to one. Both leave the original in place. Check the warning, exact destination and cancellation. |
| Find and reopen items | Search downloaded text, visible note text and optional PDF OCR. Open a local .ocnote from Files and save a copy. Add a saved item through Shortcuts and verify its code survives re-saving, then stops working after removal. |
| Use local Wi-Fi with a certificate | Verify the original HTTPS name on the selected network, then leave that network. Confirm a fresh read uses the normal address with the same identity. Paired file changes stay unavailable. |

The [Files provider rehearsal](../FilesLocation/README.md) has a separate simulator-only target. The shipping project still lacks Android-style live roots in the system file browser. Background timing, device unlock policy, backup names and certificate scope vary by platform. Never enable unattended creation of new two-way upload names to mimic a one-way backup.

### OpenCloud apps

From an ordinary folder, choose **OpenCloud apps**. **In this folder** offers **New note**, **Find duplicates** and filters for Notes, Archives, Forms and Drawings. These actions use Raiun’s own file tools. **Find duplicates** selects Cloud files when available. The regular **File checks** entry starts on Downloaded files. Both wait for an explicit check. The server’s duplicate finder remains separate.

If the server advertises Notes, open **Server apps → Notes** to search titles and categories, filter favorites, read Markdown and choose **Edit a copy**. Review the unique title before **Save as new**. The original stays unchanged. **Check save** verifies an uncertain save without submitting the note again. Refreshing the list alone does not resolve an uncertain save. Save before leaving the app. These notes use an online session separate from ordinary offline `.ocnote` and Markdown files.

When the server lists Document Workflow, browse to the configured folder in Files and choose **Use current folder as Inbox**. Repeat with **Use current folder as Documents**. The Inbox must allow new files. Documents can be read-only and in another Space. Open either folder in Files or choose **Scan to Inbox** and review the scan. The scan destination stays fixed. Saving these shortcuts leaves the web configuration unchanged.

For native **Processing & review**, use your OpenCloud provider sign-in and choose **Connect** after checking the server, account and folders. Selecting this Space can resume existing server processing and backups. Refresh to check Inbox activity, then open a job to inspect extracted pages, suggestions, evidence and possible duplicates. Confirm **Approve filing** to save a plan, then confirm **File document** to move the PDF. **Reject** leaves the original in place. If the reply is lost, use **Verify outcome** when available. Check Documents or Activity before trying again.

Both clients restrict manual filing to a single PDF directly under the configured, writable Documents folder. The ordinary Inbox and Documents folders must be separate, non-overlapping and in the same Space. The saved policy must allow moving and, for a different file name, renaming. No suggested tags are applied. App passwords, automated plans, other destinations, conflicts and full history still need the web app. A real iPhone run against an isolated companion remains a separate check.

On iOS choose **Preview in Raiun → Load preview** from the file menu. On Android start in **Details**. Read-only previews cover ZIP, TAR, TGZ, TAR.GZ and single-member GZ archives up to 8 MiB and 1,024 entries. The expanded gzip stream is also limited to 8 MiB. Choose **Save a copy** to take out one regular file up to 8 MiB. iOS asks for a folder and a final confirmation. Android asks for a new document. Both read the same version again and save just the file, without recreating the folder structure. Search questions, descriptions and choices in version 1 `.ocform` files and filter required questions. Drawing previews cover simplified `.excalidraw` files and the first page of supported `.drawio` files. Forms and drawings are limited to 2 MiB. Some shapes, styles and embedded images may be omitted.

When the server advertises Forms, choose **OpenCloud apps → Answer a form** and paste a public link from that server. Check the host and questions, fill in your answers, then choose **Review answers → Send response**. The form owner can read what you send. Leaving the screen clears your answers. If delivery is uncertain, check with the owner before sending again.

This flow supports public links of the form `https://cloud.example/forms-api/p/<token>` on the same HTTPS host and port as the active account. Use the plain link without language parameters. Use the web app for signed-in forms, attachments, deployments under a subpath or forms that exceed the mobile limits of 100 questions, 2 MiB of form data or 128 KiB of encoded answers. Opening an `.ocform` file previews the questions separately.

**Open in web app** offers **Open file in browser** for a matching advertised extension. **Preview drawing** remains a separate server image request. Before release, check a real scan and batch of JPEGs, revoked and replaced folders, read-only Documents, changed files, missing renderers, the browser account and dismissal on lock or account changes.

### Local mobile 2.0 additions

* **Allow background sync** is a separate choice after comparing a folder pair. iOS can wake the current session for a short check on an unmetered network while protected data is available and App Lock is off. Existing sync preferences still apply. A background check cannot create new cloud files or folders, restore files or propagate deletions. Timing depends on iOS. After quitting Raiun, reopen it to resume checks.

* **Offline editing** opens a saved text or Markdown file from an approved vault snapshot, even after a disconnected restart. You can also save just one document when other files in its folder cannot be pinned. Choose **Allow offline unlock** after saving. You can edit and save an encrypted draft without a server session. Reopen the original online to review and apply it. A newer snapshot cannot silently change the draft’s starting version. Only older snapshots missing a draft binding need a new capture to enable editing.
* **Backup & sync** has separate, default-off switches for checking and uploading. Ordinary uploads use existing folders by default and append a random suffix before the extension. A separate opt-in permits missing date folders and subfolders below the chosen backup destination. An unconfirmed creation blocks that branch for review. Transfers shows the original name. New names in two-way sync still require confirmation. The next scheduled check survives relaunch. Scheduled Photos checks page through up to 20,000 asset identifiers. Manual review still accepts up to 500 assets.
* **Encrypted camera backup** accepts Photos or a Files source in a nested vault folder. Choose **Use Photos** to include local photos and videos taken after setup. Full Photos access is required. Review up to eight originals from Photos or 16 files from Files, then approve unique encrypted names. **Back up while open** lasts for the review. **Back up on vault unlock** separately approves checks on later online unlocks and every 15 minutes while the vault stays open. Pause stops this run. Closing the vault stops new uploads. With App Lock off, a scheduled upload or a manual upload with **Finish manual uploads in the background** enabled can finish sending one encrypted file already in progress for up to 20 seconds. After a lost reply, **Check interrupted uploads** verifies the encrypted file without sending it again. Native acceptance is pending.
* **Scan** in an unlocked online vault saves a PDF or a single JPEG in the current folder. Save pending text edits before opening the camera. Online JPEG, HEIC, PNG, WebP and PDF previews accept up to 32 MiB. Individual offline media also allow 32 MiB. **Save snapshot** allows up to 512 MiB of ciphertext on disk across eligible files.
* **Copy within vault** opens the folder picker in the current vault. Choose **Copy here** and review the proposed name. The source stays in place. Copies use the selected cloud revision and accept nonempty originals when there is enough temporary storage. Local draft text stays on this device. Copying folders and copying between vaults remain unavailable.
* In an unlocked online vault use **New folder** or hold an item and choose **Move within vault** or **Rename**. Review the full name, including its unique ending. Another client could still change the source or destination during the operation. If the result is uncertain, check both locations. Snapshots and drafts retain their original paths.
* **Upload file** prepares a single encrypted copy per folder from Files. Reopen the folder after an interruption to approve a prepared copy or verify a submitted one. **Save to Files** exports an unencrypted copy after a warning. A partial download can resume for the same version. Both actions support nonempty files larger than 512 MiB when space permits. Offline pin and preview limits are separate.
* **Recover a version** saves a checked earlier text or Markdown revision to a separate local draft. **Save as** in an unlocked online vault can create a new encrypted sibling from a saved draft. Both leave the original file untouched.
* **Deleted files** can select a full list or the first 20 entries for explicit review. A second confirmation is required. A refresh clears the selection. For eligible individual files, **Restore with a unique name** shows a proposed filename in the original folder. Confirm once. Check the original folder after an uncertain result. Restoring under the original name remains unavailable.
* **Wi-Fi & certificates** offers a memory-only client certificate and a cellular switch for Files listings, previews, Search, server thumbnails and reviewed offline downloads. Gallery also applies these choices when rechecking a folder or opening an item. Sign-in and unrelated requests retain their own settings. For one sign-in, **Local address on Wi-Fi** can route supported reads over a chosen network while keeping the public HTTPS name. **Use local address for file changes** separately enables Files picker uploads, folder creation, rename, copy, move and single-file deletion. When both are enabled, only eligible file reads use the paired connection. File changes stay disabled. Native testing is pending.

* **Select** up to 20 ordinary items from one folder to review a copy, move or deletion. Occupied names are skipped. Stop leaves earlier changes in place. **Save copies to Files** exports supported files up to 16 MiB each. Choose a folder and confirm. Files manages the exported copies independently.
* **Restore version** replaces an eligible ordinary file with the selected historical contents after confirmation. It requires a nonempty revision up to 100 MiB, a verified current version and an eligible resource ID. Saving a local draft remains a separate action.
* **Encrypted Spaces** and **Encrypted Folders** offer Add in their online lists. Creation checks an empty root and reads back its integrity proof. If setup stops, inspect the proposed location before trying again. Unlock a project Space to manage members, name, description or storage limit where supported. The server sees these details. Use **Share encrypted folder** to grant view and download access to an internal user or revoke a direct grant. Send the password separately. An encrypted folder root can be renamed only when Raiun can rule out saved data tied to the old path.
* **Move to Raiun Trash** shows the exact new name. The trash folder is inside the same vault. To recover an item, open that folder and choose **Move within vault**. This is independent of Deleted files and has no automatic expiry.
* **Edit text online** handles eligible encrypted text and Markdown up to 32 MiB. Larger drafts require an online vault to reopen. The offline editor and snapshot text limit stays at 256 KiB.

The [mobile screen comparison](MOBILE-SCREENS.md) covers 43 user journeys. A Raiun browsing location in Apple Files still needs separate extension and materialization checks. The existing picker and export flow works on explicitly selected copies.

The local tests use synthetic files and platform adapters. Native acceptance is pending. See [backup and vault behavior](architecture.md) and [phone checks](PHONE-TESTING.md).

### December 20 two-way sync upload safeguard

The native two-way sync transport supplies a verified upload body stream
once and refuses replacement and resumed streams. The conditional write,
readback and pending edit rules still apply. Ordinary one-way backups keep
their file-backed upload transport. Local tests cover a single body read,
a replaced stage, a nonzero resume offset and an empty file.
[Simulator run 50605135231](https://github.com/phillip9933/raiun/actions/runs/50605135231)
passed 95 focused core tests on each of iOS 18.5 and 27.2 at `dddcd3d5`.
The disposable HTTPS fixture verified one empty create, one empty replacement
and one nonempty replacement per simulator with the expected preconditions.
The successful responses do not establish retry behavior after a lost reply.

### December 20 local changes following the simulator candidate

Against Android’s local beta 14, manual review starts empty. **Select
changes** and **Select changes in subfolders** include new files, verified
device edits that will replace the original cloud file, and eligible cloud
edits saved under a separate local name. Check the paths, sizes and direction
before **Apply changes**. All selected parents pass preflight before transfer.
Each file is checked again. A delayed credential refresh or read cannot
extend the comparison’s three-minute deadline. Submitted writes still need
verification. Unconfirmed replacements retain a pending marker. Recompare
before proceeding. Conflicts and restores are separate actions.

**Select folders** reviews up to eight proposals under the same parent.
Only empty folders are created. A fresh comparison is required for the
contents. Two-way sync requires manual confirmation for new cloud names on both platforms.
Ordinary one-way backups keep their own rules.

Gallery refresh reauthorizes the visible page first. Unverified tiles, old
counts and navigation stay hidden while the global order is recalculated.
The encrypted editor offers to save before closing. Compact keyboards have
a **Done** action and the paged editor retains the full draft. Camera review
can use a dedicated Files folder. Equivalent source names block the scan.
Encrypted camera uploads with unique names are a later addition described above.

**Send draft** includes unsaved changes from named new drafts and existing
ordinary text, Markdown and OpenCloud notes. Creating a copy is a separate
confirmation. The sender verifies the encrypted bytes before showing the
code. A package saved from the Personal root can be opened from **Offline**
with its code, even after a disconnected launch. The app checks the saved
account, location and local copy again before creating a separate draft.
A request to sign in or an ambiguous Personal Space blocks import. Older
copies without an origin require a current Personal listing. Native and
cross-device acceptance remain open. Android v1 excludes vault drafts.

The portable tests covered a missing or changed root, account and access
changes, removal, replacement, repeat import and offline reopening. Local
tests also checked that account removal releases its share of background
time before transfer cleanup and that a second account keeps its transfer.
The camera planner withdraws a stale folder selection and retains the saved
setup. A temporary provider failure allows another review. These checks use
platform adapters. The current Apple app and provider behavior need native
verification.

The local Linux suites passed 248 sync, Gallery and backup tests, 157 linked
vault, DAV and related tests, and nine separate v1 codec tests. The harnesses
use synthetic data and platform adapters. All 60 Android automatic decisions,
six capacity rows and eleven large-file rows matched. These revisions need
native compilation and UI checks. Earlier results below describe their
respective candidates.

### December 20 paged vault editing and camera source binding

The encrypted source editor supports pages of about 32 KiB within the
existing 256 KiB total. Saving combines all pages, keeps the original draft
base and seals the complete source. A pending edit prevents discarding the
saved draft. New camera review setups preserve their original activation
when another backup changes. A moved or replaced source folder requires
a new setup. The older format still checks the full backup profile revision.

Local checks covered the source model, a linked-vault save and reopen, a
re-pin to a newer cloud version, protected camera activation and the
camera review controller. The later session backup option is described above.
Larger encrypted edits, unattended encrypted uploads, native layout and Files
provider validation remain open.

### December 20–21 local vault and automatic folder follow-up

An unlocked vault can save one complete encrypted snapshot of the selected
folder and its descendants, including hidden files. It replaces the previous
snapshot for that vault. The foreground capture holds at most 128 files,
64 directories and 512 MiB of ciphertext on disk. Supported text and Markdown
are limited to 256 KiB per file. JPEG, HEIC, PNG, WebP and PDF allow 32 MiB each within that total. Browse saved
versions after a fresh online unlock. A separate **Allow offline unlock**
opt-in permits password-only access to one snapshot per sign-in
through Settings with an active account. Approval is tied to the exact
generation and revoked on replacement or removal. Offline access cannot detect
unseen password or revocation changes. Individual downloads and drafts remain
separate. Capture runs in the foreground.

For up to 256 eligible changes in matching subfolders, **Select changes
in subfolders** lists relative paths, sizes and directions. Each confirmed
selection can contain up to eight files and 128 MiB combined. The picker
disables additions that exceed either limit. No copy starts until confirmation.
The app checks all selected folders before the first transfer and checks
each file again before copying. A new scan invalidates the previous selection.
Conflicts, restores and uncertain transfers require individual review.

Camera review now retains the selected Files source, vault destination and
activation date in protected account storage. Reopening requires the same
source settings and verified vault destination. It reviews stable direct media
in pages of 16. Each page checks the source and destination again.
Original-name encrypted uploads still need verified create-only support. The reader
and editor preview Markdown in 16 KiB pages within the 256 KiB file limit. Page boundaries can affect formatting.

Automatic sync offers a separate, default-off option to create empty folders
on the device when matching subfolders are enabled after a fresh root
comparison. Contents wait for the next check. No automatic cloud folder
creation, restores or deletions are enabled. Edits require separate consent.
An uncertain folder creation pauses the pair until the user checks both
folders, disables automation, compares and explicitly enables it again.
The local Swift test harness passed 169 sync and backup cases and 126
vault, reader, DAV and related cases. The latter linked the real Rust vault
bridge. It used synthetic identities, a test Keychain and Linux file metadata.
The controller check confirmed that Back during a PDF page change returns to
the listing and that a revoked approval prevents the listing from reopening.
The PDF renderer was simulated. The 77 shared Android planning, capacity and
large-file rows matched. The native Swift package still requires Apple
CryptoKit. SwiftUI compilation, Keychain access, real Files providers,
physical devices and live transfers remain unverified for this follow-up.

### December 20 encrypted text and camera review

After a live vault unlock, iOS can open a saved text or Markdown file
with encrypted drafts, local Markdown preview and explicit
conditional replacement. The edit limit is 256 KiB. The draft retains its
base version if the cloud file changes. Confirmed writes require matching
identity, version and ciphertext before the original is replaced, then
readback before draft removal.

Encrypted camera backup review can select a saved Files folder and look
for stable new media in a verified vault subfolder. The protected setup
persists across launches and is revalidated before review. Opening the review starts no uploads. The iOS editor now supports saving
a draft as an encrypted sibling. Android also offers larger online page edits
and background operation. Both limit offline encrypted drafts to 256 KiB. Exact-name creation requires a verified server guarantee. Native, Files
provider and live-server testing remain pending.

### December 20 File checks

The drawer and folder menu now open **File checks** with **Duplicates** and
**Search text**. Duplicates starts with downloaded files. Choose **Cloud
files** for server checksum candidates. An optional subfolder scope applies
to either mode. Cloud checks list ordinary descendants and recheck versions.
Local checks use exact saved copies from previously browsed subfolders.
The persisted Gallery catalog keeps media metadata only, so local text
search in other subfolders requires browsing them in the current session.
The check begins only on request.

Scripted DAV tests passed for cross-folder grouping, hidden and encrypted
exclusions, version changes, duplicate identities and access revocation.
Local catalog tests verify descendant selection and removal of old paths.
Native navigation, layout, Files access and live acceptance remain pending.

### December 20 automatic subfolder sync

**Include matching subfolders** extends an automatic schedule only after new
consent and a fresh root comparison. It checks matching ordinary folders on
both sides, confirms the complete bounded tree and checks the exact parent
again for each transfer. With **Sync edits** on, the same consent and
verification rules apply at all selected levels. Uploads under a new name
and cloud folder creation stay manual. Empty device folders have their own
opt-in. The Android team confirmed that the current OpenCloud code
still lacks a verified atomic create guarantee.

Local tests cover root-only consent, nested downloads and edits, shared
transfer limits, directory aliases, replacement during a download and
interrupted receipt recovery. Native SwiftUI, Apple Files providers and live
transfers remain unverified.

### December 20 local two-way sync follow-up

The working tree on `18ac9d97` adds **Sync edits** as a separate opt-in
after comparing the paired root. Existing automatic downloads retain their
scope. Stable, nonempty device edits to previously synced files use a
conditional replacement and readback. Changed cloud files save beside an
unchanged local original. Both-edited conflicts, interrupted writes and
restores require review. No automatic new-name upload is enabled. The Android
team still lacks evidence for atomic create across concurrent writers on
OpenCloud 9.2.0.

Local Linux checks passed 144 policy, controller and file tests, 78 scripted
DAV and comparison tests, and 34 project script tests. The synthetic paths
cover lost responses, interrupted publication, renewed consent, revocation
just before replacement, provider identity changes and conflict handling.
The shared planner, capacity and streaming outputs matched all 77 Android
fixture rows. The planner comparison uses both directions for new files.
The live controller still requires manual creation of new cloud names.
Native compilation, SwiftUI, Files and live transfers remain unverified.

### December 20 local backup follow-up

The local iOS changes on top of `18ac9d97` implement the four one-way
initial backup choices from Android issue #103 for folders and camera
originals. New and legacy profiles start with **All files**. **New files
only** uses a local starting point, including for a folder saved paused.
**Only upload missing files** skips occupied names without fetching their
contents. **Skip identical files** requires a version-bound comparison,
a second source read and fresh destination checks. Neither permits an
overwrite. **Cancel all conflicts** ends the remaining reviewed run on iOS.
Automatic one-way uploads can be disabled independently of scheduled checks. Manual transfer
history and two-way sync remain separate.

Opt-in foreground automatic downloads now offer **Only while charging**.
Unknown power defers the pass. Power loss cancels it. Server-side atomic
creation is still unverified, so new device files need manual upload.

Linux synthetic tests passed 124 local policy, controller and file cases
and 78 scripted DAV and comparison cases. The 34 Python project checks
also passed. Apple frameworks, Files grants, Photos access, battery
notifications and real uploads were simulated or omitted. SwiftUI,
accessibility, native compilation and phone acceptance are pending.
No new install was made in this pass.

### December 14 local follow-up to Android beta 12

The local changes after `18ac9d97` have synthetic Linux coverage only.
The 11 shared file lengths and SHA-256 values, 60 planner decisions and
six batch-capacity cases agree with the Android fixtures. Synthetic app
checks cover disabling downloads and losing foreground or account access
during a transfer.

A synthetic same-size change to a private stage reached the upload transport
for both creation and replacement when the damage preceded the file metadata
snapshot. The uploader now verifies the staged SHA-256 again before PUT.
Both cases stopped before transmission. A damaged server copy also left
the original file intact and no partial copy. These checks used scripted
transports and temporary directories.

The installed SE build remains `21541d90`. Native SwiftUI, Apple Files provider
behavior, AVFoundation metadata and on-device transfers with the new
features still need verification.

| Area | Local evidence | Remaining work |
| --- | --- | --- |
| Manual two-way sync | Compare matching subfolders recursively on request. Open a result to review its files. The 257th untracked history branch stays read-only. A synthetic nested transfer copied one file in each direction, verified both and refused replay. The grouped review also passed for two different parent folders. Scripted DAV and local tests reject changed ancestors and changed sources before PUT. | Real provider, server and provider alias checks remain open. |
| Large transfers | Local hashing and staged transfers use 64 KiB chunks. Manual groups keep the eight-file, 128 MiB limit. Larger files can run individually. | Native URLSession, protected storage, provider capacity and interruptions on hardware. |
| Automatic sync | Root comparison and consent required. Foreground, unlocked, unmetered checks support new cloud downloads. Separate options cover charging, matching subfolders, verified edits and empty device folders. | New-name uploads need atomic creation evidence. Cloud folder creation and background schedules remain unavailable. Ambiguous local creation requires manual review and renewed consent. Native power, network and cancellation checks are pending. |
| Missing folders | All 56 proposal decisions matched the Android fixtures. Manual confirmation creates up to eight selected empty folders in one parent. Tests checked exact names, stale sources, prior history and a fresh review before any contents move. | Test with real Files providers and a live server. The server cannot atomically bind MKCOL to the parent ID. |
| Matching originals | Explicit byte checks on pages of up to eight, independent of whether a conflict-copy name is free. Equal files advance history together. Android and Swift agreed on 60 base decisions, 18 filename comparisons and 10 conflict-copy names. | Native review, cancellation and larger real folders. |
| Account Gallery | All Spaces, Current folder and Selected Spaces, hidden-file policy, videos off by default, refresh, scene and version checks, saved and cloud posters. Swift and Android matched 40 synthetic Gallery outputs across two time zones. Grouping before pagination matched the full 141-photo Android order in 12-item windows. A protected per-sign-in cache now retains ordinary media and ancestor metadata. | Native cache protection, layout, large offline collections and real saved-media metadata still need verification. |
| Other parity | Ordinary foreground transfers, bounded encrypted Markdown editing, paged preview, encrypted snapshots and durable camera review setup are in local source. | Larger vault edits, unattended encrypted uploads, Files provider, durable background transfers, Share extension signing and device acceptance remain open. |

The [earlier batch-copy build](https://github.com/phillip9933/raiun/actions/runs/49092702965)
at `18ac9d97` passed on iOS 18.5 and 27.2. Each ran 1,016 core tests and
passed 172 app and 20 UI tests, with one physical-only check skipped.
The local recursive comparison, folder creation and Gallery changes came later.

The [conditional upload matrix](https://github.com/phillip9933/raiun/actions/runs/49089632971)
passed on both simulator versions at `d1ecdce3`, including the unmodified
drawer regression. Each passed 172 hosted and 20 UI cases with a single
physical-only skip. The earlier timeout at `5bcad861` remains recorded.

### December 13 follow-up to Android beta 11

Android's local beta 11 fixes on `361fdb7` are the interaction reference.
[Development build 21541d90](https://github.com/phillip9933/raiun/commit/21541d90f114622f3e7b8ff4c57e4227966db650)
was installed in place on the second-generation SE running iOS 27.2.1.
The [GitHub matrix](https://github.com/phillip9933/raiun/actions/runs/49069252902)
passed 995 core and 190 focused app and UI tests on each toolchain. One
physical file protection check was skipped on each simulator. The 27.2 job
needed a new runner because the first had only the Duo-specific runtime.
The development package includes the main app only.

| Area | Checked on the SE with synthetic data | Still to check or implement |
| --- | --- | --- |
| Backup & sync | Selected an empty On My iPhone folder and an isolated Personal subfolder. Save & review left the server file available for explicit download. Apple Files showed the 70-byte copy. Duplicating it locally produced a new upload with a space in its name. OpenCloud showed both names after reload. After renaming one local file, Restore to device brought back the original. Both linked files compared up to date and the renamed file stayed local. | Other Files providers, concurrent creates, nested folders, uploading edits and scheduling remain open. |
| Cloud video | A new cloud-only H.264 MP4 changed from an icon on 9f9ccfe6 to a poster. It appeared alongside the saved MP4 and JPEG in all six samples after launch and navigation. | Large media, MOV, metered and interrupted playback cases on device. The screen checks do not identify which network response supplied a frame. |
| Bottom navigation | Recents moved from first to third during a draft drag. Other row borders remained visible. Cancel kept the original five-tab order. | The simulator showed clipped outer corners. A local adjustment needs a native build and a visual recheck. |

Returning from Apple Files reopened the Backups tab on 21541d90. The saved
pair and its last verified copy were intact. The follow-up keeps the tab
selection in the current scene for the same account, while discarding the
old comparison. It lists available actions first and checks directory
identity as well as path when reserving a local folder.

The follow-up after 21541d90 adds explicit **Save server copy** for
conflicts and remote edits. It creates a new device file, verifies its
contents and records separate evidence. It leaves both originals in place.
The **Restore to cloud** path is exercised only against a synthetic server
with atomic create support. Live accounts have no verified guarantee of
that behavior. The existing create-only upload still depends on the server
honoring If-None-Match throughout publication. Avoid concurrent writers.
These follow-ups have local test coverage and are outside the installed build.

**Upload device edits** requires confirmation and the previous cloud
resource ID, strong ETag and SHA-256. A conditional PUT and readback must
pass before history advances. This is a foreground action. Cancel, server
precondition failures and a successful replacement need native acceptance.

**Review new files** groups two to eight new files for an explicit foreground
copy after showing the user the name and direction of each transfer. The local
tests cover a mixed upload and download, changed pending files, an interrupted
batch and preview expiry. The SE still needs a mixed batch check.
Manual subfolder navigation followed this build. The December 14 candidate
adds opt-in foreground downloads for new files in the paired root.
Deletion propagation remains disabled.

### December 13 local review

The iOS candidate refreshes Backup & sync when account loading finishes
or the selected account changes. A brief inactive interval keeps the local
setup form and completed scan review. A previous picker destination needs
a fresh selection. Foreground copies still stop on interruption. The
comparison planner rejects inventories with
unusable names because another name could refer to the same file.

Cloud duplicate checks leave empty files out, prefer SHA-256 over SHA-1
and MD5 for overlapping matches, and show the algorithm beside each
group. An empty checksum means missing evidence. Malformed nonempty
checksums still stop the comparison. All matches are for manual review.

Local synthetic Swift tests cover the session, scan state, comparison
and checksum parsing. App Lock recovery has separate synthetic coverage.
The new hosted, simulator and iPhone checks remain pending.

### December 12 Android follow-up

The comparison includes the Android beta 9 working copy. The iOS
**Find cloud duplicates** command compares the displayed files in one
ordinary Personal or project folder. It asks for checksums only during
that check and reports possible matches without downloading or changing
the files. The comparison requires the same file ID, path, size and
strong version tag. Matching checksums must agree with every other
algorithm shared by the group. Missing or incomparable evidence can
leave results incomplete. A check accepts at most 2,048 files and a
16 MiB DAV response. The existing local check still hashes downloaded
copies on the device. Android can compare files in different folders.
See the December 20 follow-up for iOS cross-folder checks. Live folder
acceptance and native UI validation remain open.

[Android design reference](../../android/docs/SHARED-DESIGN.md)

[0ef5ce95](https://github.com/phillip9933/raiun/actions/runs/48936811596)
passed 148 of 148 focused tests on each of iOS 18.5 and 27.2. The matching
[development build](https://github.com/phillip9933/raiun/actions/runs/48936811517)
was installed in place on an iPhone SE running 27.2.1. Across nine transitions
through Accounts, Search, the drawer, Settings and Appearance, none of 193
readable samples showed the startup message. The Add menu showed Scan and
closed normally. No physical capture or upload was attempted.

The SE drawer followed the finger through 30 distinct intermediate positions.
One reverse drag over a live row also opened Encrypted Spaces. The follow-up
disables row actions while sliding and rechecks the drawer state at activation.
The new regression starts the closing swipe on Transfers. Verify the live
drawer separately because the hosted test fixture does not offer Vaults.

| Android reference | Current iOS implementation | Remaining checks |
| --- | --- | --- |
| Personal on launch | Home is retired. Saved Home actions route to Personal. Remaining pins keep their order. | Check an upgrade from a custom three-item dock on a phone. |
| RaiunShortcutsWidget | Four configurable Quick actions, the app icon menu and App Shortcuts open generic destinations after unlock. A single authorized window can accept the latest request for up to 20 seconds. | Verify cold and warm launch, timeout, cancelled unlock, account switch, multiple windows, widget editing and existing unsaved work. The widget requires its own provisioning profile. |
| Search filters | Type, size and modification date refine the current server page. The size filter requires a file with a known positive size. Saved copies have their own section. | Check the native controls and the server metadata on a test account. Device copies do not form a complete offline search index. |
| Folder display preferences | Keep the last 256 customized folders. Store a digest of account, Space and folder identifiers with layout and sort choices. Reset one folder from Sort. | Check sibling folders and relaunch on a device. |
| Backup & sync | Drawer and iPad sidebar open one destination with Backups and Two-way sync tabs. Manual sync uses a separate pair list and explicit foreground copies. | See the December 13 follow-up for limits and pending checks. |
| Backup health | Foreground folder backup reports the reviewed file count and the current upload. Known byte totals permit determinate progress. | Historical counts by profile, scheduled scans and durable background progress still need work. A completed transfer does not verify remote integrity. |
| Photo and media timelines | Group photos or photos and videos in the current folder by local modification day. Show elapsed time on saved MP4 and MOV tiles when the poster reader can load it. Invalidation and eviction remove the duration with the poster. | Verify duration, playback, touch targets and return to the previous view on SE. A server thumbnail alone carries no duration. The timeline does not use EXIF capture dates. |
| Duplicate files and text search | Check visible, version-matched downloads on request. Compare contents by SHA-256 or search decoded text. Opening a result uses the normal file preview. | See the December 20 follow-up for optional subfolders. Test real saved copies and cancellation during App Lock. Vault files remain outside this scan. |
| On-device recognition | Optional English and Japanese text recognition in downloaded JPEG, PNG and PDF files. The switch starts off. | The synthetic recognition checks passed in both simulators on `725c5a9c`. Physical testing with synthetic files remains open. Encrypted documents are excluded. |
| DraftContinuation and DraftHandoffCodec | Send draft includes current edits from new and existing ordinary text, Markdown and OpenCloud notes in an encrypted copy in Personal. Open the package in Personal or its saved copy in Offline and enter the code to create a new local draft. | Twelve native checks passed per simulator, including a Java v1 fixture. Test the native screens and transfers between signed-in devices in both directions. Verify pending edits and readback on Apple platforms. Vault drafts are excluded from v1. |

The [compact text run](https://github.com/phillip9933/raiun/actions/runs/48931302166)
at `725c5a9c` passed 135 of 136 focused cases on each simulator. The iOS 18.5
failure was in the positive Search results accessibility audit. On iOS 27.2,
the recording showed Personal after relaunching Home and tapping the shortcut,
but the location predicate timed out. Both runs passed the Add menu checks
and synthetic scan review. The simulator does not exercise the camera.

Draft transfer uses the Android v1 server and Personal drive binding. The
sender checks the saved revision and creates a random .raiundraft file with
a create-only upload. The code appears after acknowledgement and verified byte readback. Closing the
sheet, losing activity or starting capture drops the displayed code. Keep it
separate from the file. A code can open the same file again. Each import
creates a new local draft. The app never removes the remote file automatically.
An interrupted upload can leave an encrypted file without a recoverable code.
On iOS the original folder must be open to send. A received name outside the
local editor’s rules gets a unique basename. The editor checks the document
contents before saving.

Recognition shares a budget of eight files, 32 MiB, 32 million pixels and
20 seconds per search. A still image may use up to 8 MiB and six seconds. PDFs
are limited to 32 MiB and 20 pages with up to three million pixels per rendered page.
Cancellation waits for a synchronous Core Graphics call to return. The
raster size limit does not bound all internal PDF processing memory.

The folder Add menu starts with New file, Upload file, Scan and Create folder.
New file opens the three format choices inline with their extensions. Back
returns to Add without creating a draft. The compact menu uses the selected
menu background. Check the ordering, wrapping and return path on the SE.

The scan action goes straight to the document camera. The save form allows
changing the destination after capture. JPEG batches offer an explicit
foreground retry for pages known to be unsent after a preflight failure.
The Linux harness covered 168 combinations with a simulated transfer service.
Camera capture, folder selection and actual transfers still need an SE check.
Recovery of an interrupted scan after relaunch remains open. The later vault scanner is described above.

The Android work following beta 6 also covers manual two-way folder sync,
encrypted camera backup, offline encrypted editing and additional cross-device
continuity. Track these separately while the Android
implementation evolves. None has passed iOS acceptance.

**Permanent link** requests the selected item's private link from the server.
Copy keeps it on this device for five minutes. With App Lock off, **Share link**
offers only its text to the system share sheet. **Open permanent link** checks
for one matching ID in the current folder and verifies the entire address
against the server response before opening. The pasted address is never
requested directly. Android can look up other folders in its local account
catalog. The iOS lookup is limited to the current folder. Ten protocol cases
and one synthetic share response passed in a portable harness. Live retrieval,
the clipboard, the system share sheet and handoff still need device checks.

The [Home and search run](https://github.com/phillip9933/raiun/actions/runs/48916827302)
at `0d194a78` passed 43 of 45 focused tests on iOS 18.5. The Search
journey reported contrast and text scaling issues in results and after
returning to Personal. Deleted files still reported eight Dynamic Type
issues and three clipping issues with unlimited wrapping. The next
candidate uses preferred system font sizes and multiline labels in
these views. Both strict audits remain required.

Android 1.7.1 is the released feature baseline. The Android 2.0 beta design
handoff adds the balanced Storm mark, light and dark teal roles, horizontal
breadcrumbs, quiet file row dividers and a compact transfer summary.
iOS uses the matching artwork and palette with native toolbar, tab and
sidebar controls.

### Android 2.0 beta comparison

The original Android comparison used local 2.0.0-beta.4 source above
Android 1.7.1 revision `361fdb7f`. Glass and bottom navigation now use
the December 12 local follow-up to 2.0.0-beta.5, including the rendered
`glass_settings.png` and `navigation_settings_reordered.png` references.
Earlier screen comparisons include beta.3 renders. Native results below refer to specific
simulator revisions or the installed iPhone SE build.

| Area | iOS implementation and verification |
| --- | --- |
| Personal toolbar and search | Files layout and history controls appear when there is an open folder. Space refresh and sign-in recovery remain available on the locations screen. Personal can retry its pending route after native admission and browser reauthentication. The folder search opens under the top bar. Search account uses the typed query and stays inline on iPhone. Android starts the account-wide lookup from its main search field. |
| Collection appearance | Recents, Favorites, Shares, received folders and Offline use the account-admitted wallpaper and file layout settings. Rows keep a readable backing and use the divider preference. Grid tiles honor Reduce Transparency. Both runtimes passed the Recents wallpaper check. In-view Recents row actions passed in list and grid on both runtimes at `87be02cf`. Both runtimes passed populated Favorites list and grid actions at `702aad79`. Matched Shares captures remain pending. [Wallpaper tests](https://github.com/phillip9933/raiun/actions/runs/48846722891) · [Recents actions tests](https://github.com/phillip9933/raiun/actions/runs/48872635626) |
| Glass controls | `GlassSettings.kt` and `AppearanceSurfaces.kt` in the local design reference provide separate 0–100% adjustments. The iOS candidate groups the switches and sliders in Appearance → Glass. Native toolbars use material steps. Existing saved presets remain readable. The extracted preference and tint logic passed three local Swift tests. Native visual comparison is pending. |
| Drawer | The drawer follows the leading-edge drag to open and a reverse drag to close. A short drag returns it to its starting position. Reduce Motion uses a proportional fade. Both runtimes passed the focused drawer checks at `a8ba2d16`. On the second-generation SE at `1f3e7a61`, the drawer edge crossed 47, 190, 344 and 515 pixels during a single slow swipe, then settled at 614 of 750 pixels. A reverse swipe returned to Files. The nested-folder Back gesture still needs a device check. [Simulator tests](https://github.com/phillip9933/raiun/actions/runs/48846722891) |
| Protected presentation | The compact upload review and native picker fill the screen. Both runtimes passed two native picker cancellation cycles and the return to Files on `47d80305`. Two separate App Lock cases passed on both runtimes. Offline and Recents reproduced the privacy cover when opening native row menus on the iOS 27.2 simulator. Their visible actions now stay inside the app's active view. On `1f3e7a61`, nine of 24 physical SE frames after Back from Appearance showed the cover between 221 and 633 ms. No other cover was sampled across eight more transitions. [Back regression tests](https://github.com/phillip9933/raiun/actions/runs/48899999736) [Picker and App Lock tests](https://github.com/phillip9933/raiun/actions/runs/48852632820) |
| Account settings | Account information and Server connection open inside the active settings navigation on iPhone. The regular-width iPad layout keeps its sheets. Profile opened Accounts and closed back to Files on the SE at `1f3e7a61`. The separate account detail routes still need native validation. |
| Encrypted preferences | Settings can clear the selected account's saved vault biometric unlocks on this device while offline. The confirmation names the account and requires current App Lock and scene admission. The vault browser still offers removal for an individual identified vault. Twelve hosted Keychain tests passed on both runtimes at `87be02cf`, using a fake driver. The confirmation and real biometric Keychain deletion still need on-device acceptance. [Hosted tests](https://github.com/phillip9933/raiun/actions/runs/48872635626) |
| Personal media | The installed build rendered the synthetic JPEG in Personal on the iPhone SE. It rendered a poster for the synthetic MP4 after Save offline. The cloud-only MP4 used the file icon. Both mobile clients request a server preview for cloud-only videos. Candidate `702aad79` retries HTTP 425 once after checking the active request and can render an exact saved copy in Recents. A cloud-only MP4 poster remains unverified. The installed build also includes still GIF thumbnails and full-width media in Tiles. |
| Offline files | Offline Tiles use a full-width preview area and the protected local video renderer for saved MP4 and MOV files up to 64 MiB. A visible action opens refresh and removal inline. Both runtimes passed list and grid cancellation at `345f4bde`. Both simulator runtimes passed confirmation reachability and cancellation on `4f2ac5cc`. [Earlier cancellation tests](https://github.com/phillip9933/raiun/actions/runs/48865434609) · [Updated confirmation recheck](https://github.com/phillip9933/raiun/actions/runs/48877524308) |
| Platform equivalents | App lock uses the iOS device authentication prompt and its configured biometric and passcode options. iOS also uses the system document picker and TestFlight or App Store distribution. Continuous Android sync still needs iOS background scheduling and device validation. An Android APK updater has no iOS in-app equivalent. |

On `702aad79`, both [focused jobs](https://github.com/phillip9933/raiun/actions/runs/48897814987)
passed 20 hosted and 11 UI cases per simulator, plus 11 macOS thumbnail
tests per job. The [device build](https://github.com/phillip9933/raiun/actions/runs/48897814994)
was development-signed for the main app only and installed over the previous
app on the second-generation SE running iOS 27.2.1. It opened Personal with
all five dock destinations. Profile reached Accounts and Search stayed inline.
The Back flash reproduced in nine of 24 sampled frames between 223 and
631 ms. The Share extension, live account renewal, remote browsing through
the iOS Files app and sustained background transfers remain unverified.

A [native Back probe](https://github.com/phillip9933/raiun/actions/runs/48899999736)
at `5730e4b2` reproduced a cover during the Appearance round trip on iOS 27.2.
UIKit had removed the outgoing controller from its parent while its view
was still in the navigation animation container. The follow-up remembers
the last adjacent controllers weakly and clears that evidence on cover.
The same run passed the three File Details preference checks, shared layout
rendering and the Deleted files background comparison. Deleted files
contrast, Dynamic Type and the detail journey time limit need rechecking.
The iOS 18.5 build stopped at the File Details initializer, made explicit
in `7a00a508`.

The [combined check at `36c0fa6b`](https://github.com/phillip9933/raiun/actions/runs/48910754448)
passed 67 of 68 tests on iOS 18.5. Both Back checks, tab persistence,
glass controls, grid selection and Deleted files details passed. The list
audit reported eight Dynamic Type issues and three clipping issues without
identifying individual elements. The candidate lets names and original
locations wrap without a two-line limit. A repeat audit is pending.
The iOS 27.2 simulator runtime became unavailable before test launch.
No cases ran on that lane. The physical SE still needs a Back recheck.

On [the next run](https://github.com/phillip9933/raiun/actions/runs/48915238630)
at `1312e9a8`, iOS 18.5 passed 66 of 68 checks. The same list audit failed.
The second failure was a queue assertion in the synthetic MP4 writer's
completion handler. The fixture now resumes the waiting task from a
sendable closure. Both poster tests still require an actual decoded frame.

An earlier in-place USB install of `9c76e64e` on the second-generation
iPhone SE running iOS 27.2.1 launched Files and showed all five
dock tabs. The saved sign-in problem was still visible. On the same source, the
iOS 26.5 SE simulator passed pin customization, saved dock reordering across
relaunch, and the combined Folder & camera backup entry from Settings.
[Device archive](https://github.com/phillip9933/raiun/actions/runs/48703744466)
· [Exact SE simulator results](https://github.com/phillip9933/raiun/actions/runs/48703744639)

The iOS 18.5 and 27.2 simulators each passed 57 focused backup and transfer
cases, including unmetered upload admission and cached sign-in. The iOS 18.5
device tests passed File Details and required a fresh unlock after opening
Details and backgrounding. Favorites and Recents completed their return to
Files during that run. Their strict text-size audits still reported failures.
A later SE run passed both audits at the default size. The largest-size run
stopped before reaching either collection, so a separate check now opens them
directly at that size.
[Backup results](https://github.com/phillip9933/raiun/actions/runs/48709178804)
· [iOS 18.5 Files and App Lock](https://github.com/phillip9933/raiun/actions/runs/48709523431)
· [SE text-size audits](https://github.com/phillip9933/raiun/actions/runs/48710424112)

Camera backup now uses the same media choices and date-folder picker as
Folder backup. A new camera setup starts with Photos, no date subfolders,
and an unmetered connection. An older saved setup retains both media types
and its year/month folders. The reviewed selection fixes both the eligible
originals and their destination paths before Start backup.
On iOS 18.5 and 27.2, all 58 selected hosted tests passed, including the
media-filter and root-destination review. The overall run failed in a
separate public-link package test because it used the wrong test accessor.
That accessor is fixed. The Camera backup setup still needs a native
signed-in journey and a physical backup of test media.
[Simulator results](https://github.com/phillip9933/raiun/actions/runs/48715153651)

Tapping a recent file now resolves its current ordinary server location and
opens it through the same Files action as a normal file row. **Show in folder**
and **Open saved copy** remain available in Actions, with the saved copy
offered when it has an exact match. Earlier native tests passed the saved-copy
and preview lifetime checks. The iOS 26.5 direct-open journey reached the
normal sample preview boundary from the dock and View and history. A hosted
test found that its fixture could also admit ordinary sample history. The
fixture now admits only the explicitly selected synthetic account.
[Simulator results](https://github.com/phillip9933/raiun/actions/runs/48714609495)
[Saved-copy results](https://github.com/phillip9933/raiun/actions/runs/48704288297)

A development-signed USB smoke build at `3264842` installed and opened on
a second-generation iPhone SE running iOS 27.2.1. The dark Welcome screen
matched the previously verified Storm capture. The 120-pixel launcher icon
was verified against the Android-derived artwork on `3ad8435`. The USB
package omitted the Share extension. Complete Share signing, real-server
sign-in and physical browser, transfer and vault acceptance are pending.
[Device archive](https://github.com/phillip9933/raiun/actions/runs/48527818973)

The Xcode 16.4 simulator build at `3264842` could not type-check the Files
view in time. The next candidate separates its layout, toolbar, change
handlers and sheets into smaller expressions. The Xcode 16.4 rerun is
pending. [Xcode 16.4 build result](https://github.com/phillip9933/raiun/actions/runs/48527819029/job/149097199238)

On iOS 26.5, the same source passed all 229 selected simulator cases and
skipped one physical-only case. The file-opening preference, PDF filter,
size sort, View and history and upload picker tests passed.
[iOS 26.5 simulator results](https://github.com/phillip9933/raiun/actions/runs/48527819029/job/149097198798)

The development build at `7304d43` passed the Xcode 26.6 arm64 build and
bundle inspection. It installed through USB and launched on the same iPhone
SE. The build includes the new Appearance pages and customizable dock.
Physical dock interaction and visual acceptance are pending.
[Redesigned iPhone build](https://github.com/phillip9933/raiun/actions/runs/48538494455)

The older SE simulator at `3264842` passed 227 selected cases, failed two,
and skipped one physical-only case. The transfer card file was outside the
hittable area, and the note editor failed to return its second snapshot.
Three separate App Lock journeys stopped at initial file reachability. The
Details capture shows the test row below the start of the dock. Upper
Settings reported contrast findings. Lower Settings timed out while acquiring
a Simulator background assertion. The final job was cancelled after diagnostic
export. [Older SE simulator log](https://github.com/phillip9933/raiun/actions/runs/48527819029/job/149097199276)

The updated Files layout uses an inline title on compact screens. Its tests
keep hit-testing and privacy checks and use measured drags within the visible
list. The note fixture uses a visible key window with the same snapshot
assertions and time limits. The first run stopped at obsolete calls to the
navigation shell in the Debug accessibility probes. The follow-up reconnects
the two probes to the actual dock with synthetic content. Current-source
simulator results are pending.
[Initial Simulator build](https://github.com/phillip9933/raiun/actions/runs/48542389572)
· [Corrected native validation](https://github.com/phillip9933/raiun/actions/runs/48548114769)

The `3636ab5` Debug build passed compilation on all three Xcode versions.
The selected iOS 26.5 suite passed 235 cases, failed three and skipped one.
The iOS 18.5 suite passed 230, failed eight and skipped one. The OpenCloud note
snapshot regression passed on both. The remaining cases included Settings
reachability from the former menu, the expanded transfer action overlapping
bottom navigation, and the iOS 26.5 Appearance audit. On iOS 18.5, the upload
form also failed to appear after choosing the action. The follow-up uses the
new drawer, gives the transfer card and dock one bottom layout, and applies
explicit scaling and contrast to the Appearance rows. The upload journey now
records the exact action and the UI snapshot if the form remains unavailable.
[iOS 26.5 result](https://github.com/phillip9933/raiun/actions/runs/48548114769/job/149159405679)
· [iOS 18.5 result](https://github.com/phillip9933/raiun/actions/runs/48548114769/job/149159405133)

The development build at `40bd976` compiled and passed the arm64 Xcode 27.2
archive checks. It installed through USB and launched on the second-generation
iPhone SE with iOS 27.2.1. The phone showed Search account and the five
default dock destinations. It displayed the configured account and
“No Spaces available.” The device touch control returned success without a
visible tab change, so the physical drawer gesture and pull-to-refresh remain
unverified. The follow-up gives the drawer a leading touch zone at each
root, and Spaces has an inline refresh action and separate failed and empty
states. The USB package contains the main app. Share extension signing,
live file browsing, and physical photo import remain open.
[Installed arm64 build](https://github.com/phillip9933/raiun/actions/runs/48558739886)
· [Exact simulator validation](https://github.com/phillip9933/raiun/actions/runs/48558739879)

The exact iOS 18.5 Simulator build of `40bd976` stopped before tests. Its
Photos picker label read a main-actor object from a sendable closure. The
same error stopped the iOS 26.5 Simulator build, and GitHub cancelled its
iOS 27.2 job before it started. The follow-up captures only whether a
background exists. Xcode 27.2 built the earlier source for the phone.

The older `3636ab5` SE simulator passed 234 selected cases, failed four and
skipped one. Its App Lock Details check restored Files after a fresh unlock,
then timed out during the final assertions. The disabled App Lock menu
control stopped before tapping the menu because the Project plan row was
partly under the dock. The next test uses fewer accessibility queries and
keeps the lock, modal and row reachability assertions.
[SE diagnostics](https://github.com/phillip9933/raiun/actions/runs/48548114769/job/149159405804)

The iOS 26.5 run at `2567f9c` passed 234 selected cases, failed 17 and skipped
one. Several Files and Settings controls existed but could not be tapped.
The follow-up gives compact Files and the dock distinct layout regions.
Native checks keep the original touch and visibility assertions.
[iOS 26.5 result](https://github.com/phillip9933/raiun/actions/runs/48567975456/job/149233123904)

The newer `5e65223` arm64 development build installed and launched on the SE.
Both tapping Menu and swiping from the left opened the drawer. Files showed
an existing saved sign-in error during Spaces discovery. Fresh browser
sign-in and the live file rows still need device acceptance. The follow-up
adds an action that opens a new sign-in for the same server.
[Verified SE build](https://github.com/phillip9933/raiun/actions/runs/48566377827)

The account follow-up remembers the last selected account in protected local
storage. New browser sign-ins can record the server's verified user ID when
the profile endpoint is available. That lets a later sign-in renew the saved
session only when it verifies the same server, OAuth configuration and user
ID. Existing accounts without that record use Add account. The live sign-in
and device relaunch still need acceptance.
Add account and Sign in again now open a full-screen form from Files or
Settings. Cancel returns to the originating screen. The full-screen form
keeps the same App Lock checks. Native reruns are pending.

The follow-up Shares screen adds read-only outgoing grants and public link
metadata. It requests the account-level OCS list used by Android and labels
the results as server-returned metadata. Opening resources and changing
shares still use the existing item-specific checks. Native and live-server
acceptance are pending.

Appearance groups Theme and Language at the top. File layout and the five
file display switches are on the same page. Language opens the app’s iOS
Settings page. Settings also opens Camera backup with an ordinary folder
chooser for the selected account. With first-time Photos permission, tap
Camera backup again after responding to the system prompt. Folder choice
and review keep the browser’s current location. Camera backup runs in the
foreground and requires explicit review before uploading. Native acceptance
of the revised Appearance and Camera backup entry is pending.
When creating or editing a folder backup, each exclusion now has its own
field and Remove action. The existing parser validates the draft before
Save profile. Native and live setup checks remain pending.

On compact screens, Settings occupies the active Raiun window. Raiun retains
the account, folder, file sort and selected dock destination. Closing Settings
recreates the visible controls for that destination. This removes the covered
controls from the accessibility tree while Settings is open. Appearance shows
the language Raiun is currently using, with language changes in iOS Settings.
Theme, Language and the file display switches use the same leading icon
categories as Android. The labels keep their full width at accessibility
text sizes.
Bottom navigation keeps the pin switches visible while the native reorder
handles are active. Save applies the draft and Cancel discards it.
In the updated editor, tapping a pinned tab name also opens Move up and
Move down. The paired iPhone showed the handles and switches together.
Automated drags did not establish a draft move on that build. The tap
controls and unchanged saved order need verification on the next build.
Appearance gives the background picker and file-list header explicit
scaling and text colors. Settings gives the account name and Close
control explicit scalable text. The native accessibility rerun is pending.

The Files top bar finish now spans the search header, breadcrumbs and
sort controls. The status area keeps a solid theme color. Unselected
grid tiles over wallpaper use a lighter tint when Reduce Transparency
is off. Selected tiles retain a stronger surface.

Account-wide Search can find saved ordinary copies while an online search
runs or the server is unavailable. Results under **Saved on this device**
use the current account's offline catalog. Raiun checks the exact active
scene and the current saved item before opening Quick Look. Saved results
are separate from the online search used to locate shared items. Native
preview and accessibility acceptance are pending.

The ordinary TXT and Markdown editor offers **Save a copy to Files**.
It snapshots the reviewed text, preserves its UTF-8 encoding mark and
line endings, and lets the user select an iOS Files folder and confirm the
name. It creates a separate file and asks for a different name when the
destination is occupied. The choice belongs to the original active scene
and account. Native picker, provider, and device acceptance are pending.

The editor toolbar candidate follows Android's order for plain text and
Markdown. It uses the space available above the editor and keeps the
remaining commands in More editor actions. Each editor remembers its own
order. Rearrange actions has Save, Cancel and Reset. Reordering keeps the
document and selection intact. The first SE test found the toolbar had
assigned its own identifier to all six controls. The follow-up keeps each
action's own identifier and gives each button a separate 44-point hit area.
The native menu and reorder rerun is pending.

The biometric unlock candidate offers per-vault enrollment after a password
unlock. iOS protects the saved wrapping key with the enrolled device
biometrics and a device passcode. The record stays on this device. Each
biometric unlock is started by a tap, and Raiun checks the exact vault root
and its proof again before displaying files. The password remains available.
Changes to biometric enrollment invalidate access to the saved key. Native
Keychain and physical prompt acceptance are pending.
[Apple biometric item access](https://developer.apple.com/documentation/localauthentication/accessing-keychain-items-with-face-id-or-touch-id)
[Apple enrollment invalidation](https://developer.apple.com/documentation/security/secaccesscontrolcreateflags/biometrycurrentset)

Unlocked vault listings place folders before files and sort by name. They
use the file display preferences for hidden files, filename extensions,
and size. The displayed size is an estimate derived from the encrypted
listing length. A bottom pager shows up to 128 visible entries at a time,
matching the Android control. The existing one-directory limit remains 512
entries and 4 MiB. Native coverage of the paged list is pending.
Supported still image previews in a vault can pinch or use buttons to zoom from
1× to 5×. Panning stays inside the preview, and leaving it clears
the magnification. The preview uses the existing memory and image
size limits. Native gesture and accessibility checks are pending.

The encrypted PDF preview candidate renders a single page at a time in
memory. It offers page navigation and the same zoom controls as image
previews. The online reader now accepts up to 32 MiB of authenticated PDF content and up to
100 pages. Each displayed bitmap is limited to 2,048 pixels per edge and
four million pixels total. Raiun keeps the encrypted snapshot for page
changes and releases the decrypted input after rendering. Password-protected
PDFs and larger documents are outside the current preview scope. All six
earlier native Quartz tests passed on iOS 27.2 at the 128 KiB limit, including rotated authenticated
content and tamper rejection. Physical page navigation is pending.
[Simulator results](https://github.com/phillip9933/raiun/actions/runs/48676479972)

Offline uses Detailed list, Condensed list and Grid from the shared file
display preference. Date created sorts on the metadata supplied with each
saved file. Size, date, extension and row-divider settings carry through.
Offline actions also opens the active account's temporary-file cleanup
screen, which shows whether a protected copy still needs cleanup.

An ordinary folder menu can review a foreground offline download
in successive batches of up to 20 files. Raiun verifies the folder and completes its review before
starting the first file. Each download checks the file version again. The
review shows file count and size, and the result shows saved, failed,
cancelled and pending files. Native and live-server acceptance are pending.

The Spaces list offers a confirmed name change for an ordinary project
Space. Raiun checks the exact project and its current name before
submitting the change. It refreshes the account's Spaces and displays
success after verifying the result. Another server rename can occur
between the preflight check and submission. An uncertain result requires
a fresh review.

The second-generation iPhone SE running iOS 27.2.1 launched the
Xcode 27.2 development build at `f96a3748`. Files showed the five dock
destinations. The leading-edge gesture opened the drawer, and Settings
opened Appearance, including Theme, Language, Bottom navigation and
Top bar appearance. The build still showed the saved-account sign-in
error, so live folders and files need a fresh browser sign-in.
[Arm64 development archive](https://github.com/phillip9933/raiun/actions/runs/48638646353)

The follow-up uses inline Settings and Appearance titles on compact
screens. Its light and dark Storm Settings card fills use the Android
reference tones on native Form rows. Theme and accent contrast are
covered in the Swift package. The development build at `89c0fb34` confirmed
the inline titles and dark card color on the paired iPhone SE. All seven bottom navigation choices fit,
and Cancel returned to Appearance from reorder mode without saving changes.
The light appearance and maximum text size still need native checks.

Ordinary project Spaces also offer **Edit description**, including an
explicit confirmation when clearing an existing description. The client
checks the exact Space and previous description, then sends only the new
description. Success follows a fresh Graph read. Another server update can
occur between the check and the write. An uncertain result requires a
fresh review. Native and live verification remain pending.

For project Spaces that report a storage limit, **Edit storage limit** reviews
the old and new limits and the account before submitting a positive GiB
amount. The request updates only the quota. Raiun verifies the Space and quota
again before reporting success. OpenCloud does not advertise a conditional
quota write, so a concurrent server update between the check and write can
change the outcome. Live permission and update checks are pending.

Inside received shared folders, **Details** shows the name, type and available
size from the existing folder listing. Changing the page or losing access
dismisses the details.

Ordinary file **Details** also shows the folder breadcrumb and the file type
reported in the listing. Opening Details does not download file content.

Folder Backup profiles can organize copies by year and month, by year,
month and day, by one date folder, or by a custom pattern using date tokens.
Existing profiles can change the pattern. A changed pattern clears the earlier
file review and requires a fresh review before starting a manual backup.

While setting up a folder backup, **Change folder** opens the ordinary
Personal and Project Space picker. The draft keeps its local source,
date pattern and exclusions while you browse. **Create folder** requires
an exact parent check. The picker reloads that folder after creation and
waits for **Use this folder** before setting the destination. Raiun verifies
the selected folder again when saving the profile. If the creation outcome
is uncertain, refresh the location before trying again. Shared destinations
and live backup acceptance remain open.

Folder backups in Settings has a floating Add button. It opens the same
setup form and asks for a verified destination before enabling the local
source picker. The Profiles list refreshes after saving. The hosted scope
tests passed on iOS 18.5 and 27.2. Opening the Settings picker and saving
against a signed-in account still need phone verification.
[Backup simulator results](https://github.com/phillip9933/raiun/actions/runs/48752695022)

The Spaces screen offers **Disabled Spaces** after account discovery. It shows
ordinary project Spaces that the server marks disabled and lets the active
account list. **Enable Space** and **Disable Space** each ask for confirmation
and verify the exact Space before and after the request. Disabling suspends
member access and retains the files. Live administrator verification is
pending. [OpenCloud Spaces API](https://docs.opencloud.eu/docs/dev/server/apis/http/graph/spaces/)

**Test HTTPS connection** shows the HTTP status if the configured endpoint
responds with a non-success code. Transport failures and invalid responses
retain the generic failure message. The check uses verified HTTPS without
signing in.

The plain-text and Markdown editor tools include **Undo** and **Redo** for
typing and formatting changes. The editor keeps up to 20 changes in memory
while its scene remains active, within a fixed byte budget. Undo and redo
restore the text and selection. The controls share the existing editor tools
row. Synthetic Swift tests passed for the history model. Native toolbar
and account-backed document journeys still need verification.

The Offline file menu offers **Refresh saved copy** for one downloaded
ordinary file. Raiun checks the current server file and publishes a new
local copy only after the download verifies. If the saved copy was removed
or replaced while the refresh was running, the newer local state wins.
Selecting the action starts a foreground refresh for that file only.
Native and live-server acceptance remain pending.

From a reviewed ordinary folder, **Pin and download** saves the pin and
starts the reviewed download. Open **Pinned folders** in Offline to review
the exact folder again and refresh its downloads while Raiun is active. The pin lives
in the existing protected offline catalog. Unpinning leaves saved files on
this device. Each refresh retains the existing tree and 20-file review
bounds. It stops when the folder identity changes or when a newer local
copy takes over. Automatic scheduling and native acceptance remain open.

### Android redesign screen comparison

The current comparison uses Android's rendered references from the
`android-offline-editors` worktree. The references cover Personal and nested
folders, all three file layouts, search results and failures, the drawer,
navigation settings, Spaces, Shares, transfers, offline storage, account
settings, backup and encrypted locations. The current iPhone observation
covers the compact Search account header and dock. The prior iPhone capture
covers Welcome. The matching iPhone screen states still need fresh captures.

| Screen | Current iPhone changes | Validation or feature work remaining |
| --- | --- | --- |
| Personal and search | Raiun wordmark, Menu, notifications and account controls. The local folder filter opens from its own button. Account search stays separate. Detailed list, condensed list and grid follow Android's sequence and save the choice. Rows and tiles use the file-detail preferences. The iPhone Add button sits above the dock. | Small-screen and large-text captures, live search and upload picker acceptance. |
| Drawer and Appearance | Leading-edge drawer, editable dock, matching surface finishes and presets, plus a device-local background from Photos. The follow-up groups Settings, Community discussions, storage and app version at the bottom. | Physical gestures, image import, display and file protection. |
| Spaces and Shares | Description, owner and storage use when present. Shares labels match Android, including Shared by me. | Live account inventory, direct management from outgoing inventory and missing Android actions. |
| Transfers and Offline | Grouped active work and history with direction, file type, status, and preset or custom start-date filters. Offline has search, sort, list/grid views, saved storage totals and confirmed removal of selected device downloads. | Automatic background scheduling, removal checks on the phone, grouped temporary and kept offline storage, and encrypted offline storage. |
| Welcome, Settings and editors | Shared crest and palette, Personalization first, and a Permissions screen showing iOS camera and photo access. The editor follow-up adds OpenCloud Note formatting buttons and toolbar order, plus selection-based Markdown tools and Select all. | Paired screen captures across text sizes and both appearances, native and protected editor journeys, Undo/Redo native acceptance and live sign-in. |
| Vault, backup and platform integrations | Native vault unlock and ordinary foreground backup remain available. | Broader vault and backup capability, incoming Share extension, Files provider and durable background transfers. |

The Files action menu can enter selection for ordinary files. The
selection header shows a count and offers **Keep offline** and **Add to
Favorites**. Each file must still match its listed identity, version,
parent folder and owner scene before starting. The actions process one
file at a time and report confirmed results.
**Clear local** removes reviewed downloads for those same item identities
from this device, including earlier saved revisions. Folder selection,
bulk placement and deletion, and iPhone acceptance remain open.

Bulk Copy and Move require a server that checks source version and
destination availability during the write. The reviewed OpenCloud 9
implementation checks the destination earlier in the request, so the
bulk actions remain unavailable.

Selected Files grid tiles use Android's Storm container and foreground
colors. The other palettes derive a contrasting selection color from their
secondary seed. Unselected tiles keep the lighter wallpaper tint when a
translucent appearance is active.

Favorites and Recents use the shared detailed, condensed, or grid layout
and hide dot-prefixed names when **Hidden files** is off. Search matches the
original names. Recents also honors **File extensions** without changing
the saved names. Favorites keeps unresolved titles intact until a resource
can be identified. Both retain **Show in folder** and removal actions.

Favorites can sort by name and file type. A refreshed list also offers
modified date, creation date and size when the server's Favorites response
supplies those values. Unknown values stay at the end in either direction.
The saved inventory retains its existing format, so date and size sorting
may become available after the first successful refresh. Filtering and
sorting run off the main thread. Actions still resolve the exact item in
its folder before use. The native inventory, sorting and Favorites
journey checks passed. The same run timed out in the separate Recents
journey. Live sorting still depends on the server response.
[Favorites simulator results](https://github.com/phillip9933/raiun/actions/runs/48751572641)

The iPhone Add menu anchors to its lower-right button while keeping the
list visible. Rows and tiles show the current filtered folder and file
counts. Account information opens from the account menu or Settings and
shows the selected account's read-only profile, group labels and quota
when supplied by the server. The screen can display its profile photo
for the active scene and edit the local account color. Use the Photos
picker to prepare a square JPEG without the original image metadata.
The app previews the image before sending it and asks before removing
the current photo. If the server outcome is uncertain, the app reloads
the account information without retrying the write. Native and live
iPhone acceptance remain open.

The Files header uses the active account's monogram and an optional
server photo. Photo pixels are held in memory only for the current
account and scene. The bell shows an account-scoped inbox count while
the Files screen is active. It refreshes every 30 seconds while the screen stays
open and pauses while the inbox is presented. It retains only the
count in memory. No push notifications or background polling are used.

Transfers groups failed and interrupted work under **Needs attention**.
A failed or interrupted ordinary download can be retried after the app
rechecks its exact source identity, version and size. Retry preserves the
original result, and an exact version already saved on the device does not
start a second download. The action is available in the active account
and scene. The lower-right **Upload files** action opens the existing
Files Add menu for the current ordinary folder. It keeps the existing
picker and upload review. Upload retry and native acceptance remain open.

Server connection Settings shows the selected server and offers an
explicit HTTPS reachability check. The check uses the server's status
endpoint, sends no credentials, and keeps results inside the active
account and scene. Network routing and certificate configuration remain
open.

Compact Files uses one custom wordmark header. The locations heading
includes Refresh. The folder toolbar has Up for nested folders and a
separate account search action. The iPad detail column uses its native
navigation bar. The account-color editor previews the same choice in
light and dark appearance.

Scan review can choose an ordinary Personal or project Space and one of
its nested folders within the admitted account. Each upload verifies the
destination again. Scanner picker appearance, upload integration and
phone acceptance still need native verification.

Foreground folder backup profiles offer **Photos**, **Videos** and
**All files**. They use the source provider's file type and keep the
existing exclusions and date rules. Earlier saved profiles open as
**All files**. Automatic backup and validation with physical Files
providers remain open.

An unlocked vault can open an eligible JPEG, HEIC, PNG or WebP on tap. The preview
uses authenticated content up to 32 MiB online and produces a bitmap up to
512 pixels per side for the owning active scene. JPEG and supported HEIC stills can use up to 25 million source pixels
with a maximum side of 6,144 pixels. Inline thumbnails remain separate. Individual offline media now allow 32 MiB. Native rendering
and device acceptance are pending.

The iOS 18.5, 26.5 and 27.2 simulators each passed the selected
189 tests at `f995eda`, with one physical-only skip per lane.
The native All spaces and Save as journeys passed on all three.
The iPhone SE App Lock return-from-background journey also passed.
The separate large-text Settings phase retained issues on iOS 18.5 and SE.
Native compilation passed on all three simulator runners at `5d93498`.
Each lane passed 212 selected cases and skipped one physical-only case.
Welcome and the folder breadcrumb passed. The file-opening preference
and divider tests failed. The iPhone SE audit also found the floating tab
bar covered part of the Language row at maximum text size.

The later `9925182` Xcode 26.6 run found a filename sort collation failure
and a Swift actor mismatch in the expanded transfer card. The candidate
corrects both and adds scrollable room below the last compact Settings row
on iOS 26 and later at accessibility text sizes. The file preference
tests now wait for the changed value, filter state or row order.
The corrected `91afdd9` standalone core and Simulator build steps passed
on Xcode 16.4 and 26.6. The iOS 26.5 suite passed 217 selected cases,
including the divider toggle. It skipped one physical-only case.
Three menu checks failed before reaching their intended option. The
transfer check stopped at initial file reachability. The iOS 18.5 suite
passed 218, including file-opening preference persistence and dividers.
It failed the filter, sort and transfer-card checks and skipped one
physical-only case. The iOS 26.5 recordings show the privacy cover
after menu taps and excess vertical space in the filter row. The
follow-up uses in-place options for opening files, folder filters
and sort. It also checks compact layout, file reachability and the
accessible progress value before and after expansion. The compact
Settings and updated UI reruns are pending.
[Navigation and Settings evidence](https://github.com/phillip9933/raiun/actions/runs/48489817388)
· [Native repair matrix](https://github.com/phillip9933/raiun/actions/runs/48517911416)
· [iPhone development handoff](https://github.com/phillip9933/raiun/actions/runs/48517310569)
· [iOS 26 native results](https://github.com/phillip9933/raiun/actions/runs/48517310542/job/149052257013)

The native background transport rehearsal verified a fixed 4,096-byte
HTTPS object through foreground and background URLSession configurations
on active iOS 18.5 and 27.2 simulators. Suspension, relaunch and a production
endpoint suitable for daemon custody remain open. A separate Files
rehearsal confirmed the synthetic domain root, while the child URL lookup
returned a permission error and the Files view showed an empty location.
The app's File Provider remains in development.
[iOS 18.5 HTTPS control](https://github.com/phillip9933/raiun/actions/runs/48502266905)
· [iOS 27.2 HTTPS control](https://github.com/phillip9933/raiun/actions/runs/48497097173)
· [Files metadata check](https://github.com/phillip9933/raiun/actions/runs/48499821440)

Ordinary private downloads use an authenticated WebDAV GET. The documented
`oc:downloadURL` property is unimplemented. The OpenCloud 9.2 Graph route
registration omits the DriveItem `/content` route. A durable private download
needs an authorization design for the iOS transfer service. A server-supported
short-lived URL would bind the GET to the exact file version. The simulator
rehearsal used a synthetic HTTPS object.
[OpenCloud WebDAV API](https://docs.opencloud.eu/docs/dev/server/apis/http/webdav/)
· [OpenCloud 9.2 Graph routes](https://github.com/opencloud-eu/opencloud/blob/v9.2.0/services/graph/pkg/service/v0/service.go)

The durable iOS 27.2 Simulator control completed the HTTPS transfer. The
protected write returned, but the file attribute lookup did not include
the file-protection key. The probe rejected staging and published no verified
payload. Physical protection and background lifecycle checks remain open.
[Durable staging diagnostic](https://github.com/phillip9933/raiun/actions/runs/48533263195)

On iOS 26.5, the isolated Files fixture opened an enabled location and
finished root enumeration. Files displayed the location as empty and the
sample-folder assertion failed. Exact domain and simulator cleanup passed.
[iOS 26.5 Files diagnostic](https://github.com/phillip9933/raiun/actions/runs/48572394168)

For ordinary downloads, the follow-up can request a short iOS continuation
period after the server response passes validation and protected staging
has started. The initiating scene must still be active, and App Lock must
be off. The normal offline commit checks still apply. Expiry cancels the
transfer. Durable restart recovery remains open. One-way backup scheduling is separate. Native and physical validation are pending.

At `8521b02`, iOS 18.5, iOS 26.5 and iOS 27.2 iPhone SE each passed 695 core
and 187 selected native tests. Each simulator reported one physical-only
skip. The SE passed the separate App Lock journey from file Details. The two
strict Settings checks ran at the verified accessibility-extra-large system
text size and failed on iOS 18.5 and SE. The iOS 18.5 audits reported contrast,
Dynamic Type and clipping findings. On SE, each check reported one contrast
finding, including Theme under the tab bar in the Lower case. Unsigned iPhone
Release compilation and inspection passed on all three SDKs. The SE job ended
during archive creation. Physical acceptance for that candidate remained pending.
[Combined simulator run](https://github.com/phillip9933/raiun/actions/runs/48449585410)

At `0bc657c`, iOS 18.5 and iOS 27.2 SE each passed 623 core tests and
127 selected app-hosted tests, with one physical-only skip apiece. The tests
include local Markdown preview, the private Saved Items shelf and picker upload
name review. Both unsigned iPhone Release checks passed. The SE also passed the
unsigned arm64 archive inspection and the App Lock journey from file Details.
The strict Settings audit still reported an unnamed contrast finding on SE.
The iOS 18.5 Settings audit also retained findings. A broader native acceptance
run and signed phone build remain open. [Native results](https://github.com/phillip9933/raiun/actions/runs/48111852559)

At `3b24223`, each of the iOS 18.5, iOS 26.5 and iOS 27.2 SE simulators
passed all 88 selected app-hosted cases. All three Keychain-backed shortcut
cases passed on each simulator. The unsigned iPhone Release passed on all
three SDKs. The SE job also passed the unsigned arm64 archive checks and the
App Lock journey that backgrounds the app from file Details and requires a
fresh unlock. Archive inspection verified all four linked VaultBridge symbols
and 145 dependency notices. The three core suites stopped at the same Swift
test fixture argument-order error. The candidate fixes that call.

The iOS 18.5 Settings test reported 15 strict findings. The Language clipping
finding cleared. On SE, the required group missed the visible area during the
scroll test. The strict audit still reported one unidentified contrast finding,
and the app did not terminate cleanly. Slower held drags now address measured
overshoot in the test. The full-visibility and strict audit checks remain in
place. [Verified archive and simulator run](https://github.com/phillip9933/raiun/actions/runs/48106106958)

The redesigned Vault unlock field measured 6.24:1 light and 8.88:1 dark on
iOS 18.5. The iOS 26.5 capture measured 6.27:1 light and 8.93:1 dark at
`3b24223`. These are rendered synthetic unlock-form observations, with
physical entry, keyboard behavior and the full vault journey still open.
[Earlier iOS 18.5 evidence](https://github.com/phillip9933/raiun/actions/runs/48099232552)

Later candidates add Keep Both, file shortcuts, Markdown preview, and small
received text previews and folder visibility controls. Their checks are in
GitHub. The current USB smoke scope is described above. [Candidate branch](https://github.com/phillip9933/raiun/tree/work/ios-vault-combined-20261204)

The local text draft candidate verifies the selected ordinary Space and folder
before opening the editor. An explicit save survives offline relaunch and can
be reopened from Offline → Drafts for the selected account. The candidate
keeps the local draft origin and checks the draft revision before replacing or
deleting it. The first Xcode 16.4 preflight passed 646 package cases and the
unsigned Simulator app and test build. Strict formatting found issues, and its
patch informed the next candidate. Offline journeys and device file protection
remain open. [Draft preflight](https://github.com/phillip9933/raiun/actions/runs/48127533275)

The existing server note Save as form can select another ordinary folder in
the same Space. It checks the folder and uses the protected create-only upload.
A reopened copy draft keeps the selected destination. Native and live checks
are pending.

An isolated iOS 26.5 rehearsal built, registered and removed a synthetic
Files provider. A separate probe checks whether iOS requests a document and
whether the extension stages its exact bytes. App integration and Files or
picker acceptance remain open. [Registration result](https://github.com/phillip9933/raiun/actions/runs/48121016844)

On compact iPhone layouts, file long-press and the row Actions button now open the same in-app panel over the current Files page. The panel keeps the selected file and dismisses before dispatching an action. Native iPad sheets and the existing App Lock action controls remain available. The new compact journey checks long-press, Preview, Cancel and returning to the file list. Native validation is pending.

## Prior iOS validation

The combined source at `f78e8af` passed 571 core tests with Xcode 27.2.
Both app builds stopped at the Saved Folders phrase, which used the wrong
Swift interpolation. The correction uses Apple's application-name token.
The replacement compile and hosted SE run is pending.
[Core and compile run](https://github.com/phillip9933/raiun/actions/runs/47259456570) · [Corrected candidate](https://github.com/phillip9933/raiun/actions/runs/47264138530)

On the earlier `a042871` version, the iOS 27.2 SE lane passed unsigned
device archive inspection and both maximum-text journeys. Ordinary UI
and large-text failures and incomplete cases remain. The new Actions
sheet passed formatting. The isolated draft needed an escaping dispatcher
to compile. Verification of the repaired source is pending.
[SE archive and native run](https://github.com/phillip9933/raiun/actions/runs/47246455723) · [Actions retest](https://github.com/phillip9933/raiun/actions/runs/47264222841)

The Share extension was present in both unsigned iPhone Release builds at
`e3b3658`. Separate linked vault source `d5d36ee` passed 572 core cases,
one linked-codec test on the iOS 26.5 simulator, and unsigned iPhone
Release compilation. Link-map inspection verified all four vault symbols
and the dependency notices in both native builds. Full vault journeys,
App Group delivery and signed installation remain pending.
[Share builds](https://github.com/phillip9933/raiun/actions/runs/47251461329) · [Linked vault build](https://github.com/phillip9933/raiun/actions/runs/47264107688)

## Earlier native matrices

[Run 47213348623](https://github.com/phillip9933/raiun/actions/runs/47213348623)
validated the identical iOS subtree at PR head `b298940` and merge `b49eac2`.
All four configurations passed strict formatting, 337 core tests, both
account-color storage tests and unsigned Simulator and device Release builds.
The SE also passed unsigned archive inspection.

| Native phase | iOS 18.5 phone | iOS 18.5 tablet | iOS 26.5 phone | SE / iOS 27.2 |
| --- | --- | --- | --- | --- |
| Hosted | 199 passed, 2 physical skips | 199 passed, 2 physical skips | 198 passed, 1 failed, 2 physical skips | 198 passed, 1 failed, 2 physical skips |
| Ordinary UI | 17 passed, 21 failed | 17 passed, 21 failed | 24 passed, 14 failed | 24 passed, 12 failed, 2 incomplete |
| Large text | 2 failed | 2 failed | 2 failed | 2 failed |
| Maximum text | Files passed, Search failed | Files passed, Search failed | Files passed, Search failed | Files and Search passed |

The hosted Favorites positive render failed on iOS 26.5. The native preview
dismissal and receipt test failed on the SE. The SE upload-picker and Recents
journeys did not complete. The six named maximum-text Search findings on the
iOS 18.5 phone still require investigation. A comparison with the earlier
passing source found pixel-identical pre-audit captures and identical final
passive element frames.

[Run 47141598337, attempt 2](https://github.com/phillip9933/raiun/actions/runs/47141598337/attempts/2) validated the iOS subtree at PR head `715af3d` via merge `1cdb8d7`. The iOS 18.5 phone and SE each passed 336 core and 197 hosted cases, with two physical-protection skips each. Maximum-text Files and Search passed on both devices. Ordinary UI ended with 17 passes and 21 failures on the iOS 18.5 phone, and 22 passes, 10 failures and six incomplete cases on SE. Both large-text cases failed on each device. The SE unsigned arm64 device archive passed inspection. GitHub cancelled the iPad and iOS 26.5 jobs before assigning runners.

The previous four-configuration matrix is [run 46856758720](https://github.com/phillip9933/raiun/actions/runs/46856758720), PR head `1132d47`, tested merge `f8b95a5`. Those revisions contain the same iOS subtree. Each configuration passed strict formatting, 336 core tests, and the unsigned Simulator and device Release builds and bundle checks. The original SE job was cancelled before any steps. Its [targeted retry](https://github.com/phillip9933/raiun/actions/runs/46856758720/attempts/2) also passed the unsigned arm64 device archive inspection.

| Native phase | iOS 18.5 phone | iOS 18.5 tablet | iOS 26.5 phone | SE / iOS 27.2 |
| --- | --- | --- | --- | --- |
| Hosted | 197 passed, 2 physical-protection skips | 197 passed, 2 physical-protection skips | 196 passed, 1 failed, 2 physical-protection skips | 197 passed, 2 physical-protection skips |
| Ordinary UI | 17 passed, 21 failed | 17 passed, 21 failed | 23 passed, 15 failed | 24 passed, 9 failed, 5 incomplete |
| Large text | 2 failed | 2 failed | 2 failed | 2 failed |
| Maximum text | Files passed, Search failed | Files passed, Search failed | Files and Search passed | Files passed, Search failed |

Every started case reached a terminal result within the individual allowance on the first three configurations. The SE had five allowance violations and runner recoveries during ordinary UI: Favorites, share revocation, link form cancellation, protected link creation/copy, and Recents. All three native preview lifetime cases passed in all four configurations. The iOS 26.5 hosted Favorites dark render timed out while the loading state remained visible. Maximum Search still has six Dynamic Type findings on the iOS 18.5 phone and three unnamed potentially inaccessible text findings on iPad. The SE shows the complete query and result, and the same named account contrast finding under the blurred navigation bar despite the hard top edge. Ordinary Search clipping and other Files, Settings and sharing audit failures remain open.

On the iOS 26.5 phone, protected-link Copy displayed its staged confirmation, and Copy and Revoke both reached the final Files and Transfers checks. Each case failed its strict audit. Both iOS 18.5 lanes reported a password mismatch in the isolated fixture before protected-link creation. All 12 hosted public-link controller cases passed per completed lane. Live-server and physical phone checks remain pending.

The preceding [run 46755492214](https://github.com/phillip9933/raiun/actions/runs/46755492214), at `b644d35` / `f95dd14`, passed 336 core and 193 hosted tests per lane with two physical-protection skips. All four unsigned Release build and bundle checks passed, including the SE archive. The SE targeted retry passed all three native preview lifetime cases, with UI failures and four incomplete ordinary journeys (Favorites, share revocation, the upload picker and Recents). The SE maximum Search audit reported one contrast finding on the account name blurred under the navigation bar. Earlier SE preview receipt and Recents failures in [run 46725739936](https://github.com/phillip9933/raiun/actions/runs/46725739936) at `91b2af0` retain an unknown cause.

The preceding [run 46702761945, attempt 2](https://github.com/phillip9933/raiun/actions/runs/46702761945/attempts/2), at head `8c29eda0`, passed the same 336 core tests and 193 hosted tests with two physical skips per configuration. All four UI lanes failed, including maximum Search. Its results remain historical evidence; neither a later pass nor a later failure changes them.

Foreground upload byte progress is integrated in this tested source. Three core progress/dispatch cases and two hosted queue/lifetime cases passed per lane. Progress remains ephemeral and best effort; sent bytes, including a full-body count, do not acknowledge server success. These synthetic tests and native compilation do not prove real-network `didSendBodyData` delivery, live upload success or physical staging protection. Public-link and internal-sharing UI failures remain open, including iOS 18.5 password entry and SE copy/revoke completion; hosted account/controller passes do not establish live recipient or grant acceptance.

The combined run validates the read-only deleted-file and version-history clients, strict parsers and account/controller layers together. Per configuration, the new core cases comprise 16 deleted-file and 16 version-history tests. The new hosted cases comprise 15 deleted-file and 16 version-history admission/controller tests. Version history and Deleted files now use these services from the primary Files screen. Integrated screen validation, restoration, permanent deletion and historical-content retrieval remain pending. The version snapshot can change after its preflight ETag check.

The current Version history integration reuses the reviewed read-only view,
fixture and Actions boundaries. It excludes the hit-owner observation probe and
isolated validation runners. It preserves the original ten functional/lifetime
and strict-audit journeys. The existing client/controller and parser files are
unchanged. No new test or build result is claimed for this integration. In the
later isolated notice check, run `47135642946` at `d9ec65c`, recovered native AX
measured the notice at 519.3 points instead of 643.3 at maximum text. The empty
message and Close remained visible. Both audit cases still failed, with two
allowance violations and a runner recovery; populated final captures were not
recovered. This is a copy-density improvement, not an accessibility fix.

The isolated File Actions source `007f380` passed seven hosted guard cases and three functional iOS 18.5 journeys in [run 46853103177](https://github.com/phillip9933/raiun/actions/runs/46853103177). Those journeys cover grid context, grid Actions cancellation and reopening, and list refresh and close. The two strict history audits failed. [Run 47130788149](https://github.com/phillip9933/raiun/actions/runs/47130788149) ran both audits at the verified maximum system text size. Both failed, each retaining its final native image and hierarchy. The empty message wraps fully. The populated image shows the first record partly under the navigation bar at the captured scroll position. The reports still include unidentified findings.

The isolated app-lock source `a5838f1` passed four of five SE journeys in [run 46854066491, attempt 2](https://github.com/phillip9933/raiun/actions/runs/46854066491/attempts/2). In the Details journey, the privacy cover appeared while the context menu was opening, before the test could open Details or background the app. The hosted diagnostic at `faff6a0` passed 284 cases with two physical skips and reproduced the cover over a settled medium sheet whose presenting root was still visible in its own window. The scoped app-lock correction is in [run 47137114196](https://github.com/phillip9933/raiun/actions/runs/47137114196). The diagnostic establishes the partial-sheet behavior; the exact SE context-menu path awaits native verification. Primary integration and physical authentication checks remain pending.

Historical isolated checks remain scoped to their sources. Deleted-file core `3b3614c` passed 320 package cases in [run 46651261520, attempt 2](https://github.com/phillip9933/raiun/actions/runs/46651261520/attempts/2); its first attempt failed without acquiring a runner. Controller `386ff9` passed formatting and 320 core cases but failed setup before app build or hosted tests. The follow-up `c6b21cf` passed 320 core and 177 hosted cases, including the 15 deleted-file cases, with two physical-protection skips in [run 46660599062](https://github.com/phillip9933/raiun/actions/runs/46660599062). Version core `bf88cbb` passed 320 package cases in [run 46688071310](https://github.com/phillip9933/raiun/actions/runs/46688071310), and its 16 admission/controller cases passed at `98dc2ea` in [run 46696226944](https://github.com/phillip9933/raiun/actions/runs/46696226944). That separate screen recorded five passes, two failures, one incomplete and one unstarted case; it is not imported. The combined core/controller checks do not establish either screen's acceptance.

The isolated copy-feedback candidate `721220` passed 12 hosted cases in [run 46685393385](https://github.com/phillip9933/raiun/actions/runs/46685393385). Its native journey exceeded its allowance during the strict audit before Copy. Later visible inline feedback does not establish a passing journey. The independent Search native-field investigation at `8b47875` has two focused hosted passes per device, but its maximum-text phone case fails on one named query-clipping finding and its tablet case on three unnamed inaccessible-text findings. Input and result visibility pass in these focused cases; no finding is waived or integrated fix claimed.

Further focused checks retain unresolved failures. Search sizing comparison `fdefee1c`, run `46693694820`, passed its two hosted checks but failed the same query-clipping audit. All 53 native measurement records and the screenshot body match its control; this sizing change provides no measured improvement. A separate displayed-prompt comparison is pending and is not a product fix.

Trash screen `535905e`, run `46689869084`, failed both device lanes. Phone18 has two terminal failures and two incomplete invocations; SE has five incomplete invocations across light and dark phases. Native captures show the Close control, but menu/animation waits and strict audits remain unresolved. Maximum-text and current Release checks did not run. These results do not invalidate the earlier core/controller passes or establish screen acceptance.

The split copy check at `6d8f6fe`, run `46692467342`, passed all 12 hosted cases. Its functional journey displayed inline feedback but its command ended before the final assertions; the separate audit then failed to terminate the prior app. A focused test correction reduces redundant captures, corrects the first scroll direction and accounts for measured command startup while retaining the 120-second case limit. Password diagnostic `24ea2ba`, run `46691428251` attempt 2, passed two hosted checks but failed a test launch-argument assertion before password typing. Its corrected capture check is pending. Neither result proves a password-input cause or a complete copy journey.

Historical [run 46645428400](https://github.com/phillip9933/raiun/actions/runs/46645428400), head `13261e7` / tested PR merge `a32ed02`, passed 304 core and 162 hosted tests plus two physical-protection skips per configuration. Its UI failures remain historical evidence; later core/controller passes do not resolve them.

For comparison, [run 46630296597](https://github.com/phillip9933/raiun/actions/runs/46630296597), head `78b28e5` / tested merge `48ccdfd`, passed 301 core and 160 hosted tests per lane with two physical-protection skips. Its ordinary UI counts (passed/failed) were 17/21, 17/21, 24/14 and SE 22/13 with three incomplete journeys; its iOS 26.5 large-text Files journey passed, while SE maximum Files failed. Its three allowance failures/recoveries remain historical failures. The isolated minimal Menu/sheet diagnostic at `f3a4aab` ([run 46636470018](https://github.com/phillip9933/raiun/actions/runs/46636470018)) reproduced animation-idle waits without account/model work and exceeded its allowance; it did not identify the original platform root cause. Historical `98009d5` feature results below do not replace the current failure record.

| Android feature | Android evidence | iOS implementation and tests |
| --- | --- | --- |
| OpenCloud sign-in, browser-based OIDC/PKCE, saved accounts and account switching | `feature/auth`, `feature/account`; `docs/AUTHENTICATION.md` | Partial source: app-password connection, account storage and AppAuth/PKCE flow. Hosted auth/session cases are included in the 158 passes per completed lane at 98009d5; live sign-in and Keychain acceptance remain pending. |
| Wi-Fi-specific server routing and scoped TLS client certificates | `feature/settings` and `docs/SERVER-CONNECTIONS.md` | Server connection can test one selected PKCS#12 certificate against the active account server. It imports the identity into memory, uses system trust, and checks the active account and scene. The iOS 26.5 simulator passed eight tests, including the synthetic TLS 1.3 exchange and server-side checks for requests that must carry no identity. The local candidate extends certificate use to selected Files reads. Chosen-network routing is in local source. Device picker, live server, Wi-Fi routing acceptance and other certificate-bound requests remain open. [Native TLS run](https://github.com/phillip9933/raiun/actions/runs/48684983645) |
| Account identity and per-account color; app lock; appearance, language and file-opening preferences | `feature/account`, `feature/settings`, `core/security`; `docs/SHARED-DESIGN.md` | iOS has account colors, light/dark/system appearance and native app-language settings. The palette candidate brings Android's five named presets and three custom colors to Settings. System color pickers and optional hex input edit a draft that applies on Save. The selected palette retains separate light and dark contrast. The focused App Lock source passed five SE simulator journeys. The combined source adds the Settings activation and delay controls through device authentication. Updated palette, combined native and physical acceptance are pending. |
| Ordinary folder file display | `feature/settings`, `feature/files`, `core/ui` | iOS has local switches for size, modification date, extensions and dot-prefixed names in Files. The size and date controls apply to the list. Name and visibility controls apply to list and grid. Native acceptance is pending. |
| Current-folder quick filters | `feature/files/FolderQuickFilters.kt`, `core/database/ResourceDirectoryPaging.kt` | iOS uses the current DAV listing to filter ordinary files in list and grid by media type and modification date. Name search suspends the filters until the query is cleared. Refresh keeps the filter for the same admitted account, Space and folder. Native acceptance is pending. |
| Navigation customization | `feature/settings/NavigationPinEditor.kt`, `feature/files/FileBrowserDock.kt` | The iPhone dock supports three to five of Android's seven destinations. Unpinned destinations and Settings remain in Menu. The app keeps a native iPad sidebar. Bottom navigation shows native drag handles by default. Use arrows trades those handles for separate up and down buttons while keeping the pin switches visible. At accessibility text sizes the buttons sit below the switch. Native acceptance of the updated controls and physical Save and drag checks are pending. |
| Ordinary folder sorting | `feature/files/FileBrowserScreen.kt`, `core/database/ResourceDirectoryPaging.kt` | The iOS list and grid share ascending and descending Name, Date modified, Date created, Size and File type options. Folders stay first. Date created uses the optional DAV creation date. File type uses the filename extension with a media-type fallback. Native and live acceptance are pending. |
| Personal files and Spaces browsing, including encrypted Spaces | `feature/files`, `feature/spaces`; `app` route composition | Graph Space discovery and ordinary DAV browsing are present. The Spaces list can create one ordinary project Space when Graph confirms create permission. The app sends a reviewed name once. It stores the operation before sending and checks the returned ID in the current account’s Spaces list before it shows success. The focused macOS checks passed for the Graph client and the operation journal in [run 48168476120](https://github.com/phillip9933/raiun/actions/runs/48168476120). Native creation, live server and phone checks remain pending. The linked vault supports password-gated encrypted Space navigation. |
| Search, favorites, recents and offline inventories | `feature/search`, `feature/files` | Partial source: current-folder search, account-wide REPORT search, Favorites, protected per-account Recents, and the Offline catalog are implemented. Maximum Files and Maximum Search passed on the iOS 18.5 phone and SE in run 47141598337, attempt 2. Earlier tablet and ordinary UI findings remain open. Physical acceptance remains pending. |
| Upload, download, copy, move, conflict handling, cancellation and transfer history | `feature/files`, `feature/transfers`, `core/sync` | Partial source: foreground ordinary-file downloads use protected staging and ETag/size checks before offline publication. Uploads use conditional PUT, create-only HEAD preflight, bounded responses and private staging. Picker receipts, per-account preparation/upload history, cancellation and local-cleanup retry are connected. In the run above, all 10 upload queue/recovery cases and 14 picker boundary cases passed per device; one picker and one staging physical-protection observation were skipped per device. System-picker open/cancel/reopen passed on iOS 18.5 phone/tablet and iOS 26.5 phone; the SE journey is incomplete after its individual allowance. Copy/move has a native destination browser and confirmation, checks source version and destination before sending the request, and refuses encrypted descendants. Mutation-time guarantees depend on the server. All nine core placement and seven hosted relocation cases passed per runner. Synthetic rename and copy/move edit/cancel UI cases passed in all four configurations. These tests do not prove live mutation or physical protection. Interrupted transfers are marked on restore and do not resume. Measured byte progress is integrated; three core and two hosted progress cases passed per lane, without proving real-network delegate callbacks or live server success. Local source adds confirmed cancellation of the selected account’s active uploads and downloads while keeping transfer history. The hosted regression and native interface checks remain unrun. A separate confirmed clear waits for captured work and removes completed, already-present and cancelled-download history. A new local confirmation marks only captured, settled, confirmed preflight conflicts as cancelled. Clear can then remove their history. Uncertain uploads and recovery cases stay visible. The three new hosted conflict cases passed on iOS 18.5; native interface checks remain pending. Picker PUTs can request a short iOS continuation period when App Lock is off. The app must be active when it submits the PUT. Native and physical validation of the continuation remains pending. The picker upload form now offers one alternate name after confirming the original name is occupied. It checks the destination again and stops if the alternate is also occupied. You can enter another name from the review without choosing the file again. Native and live verification, recovery after an uncertain upload, and scheduled or durable background transfers remain pending. |
| Deleted-file inventory, restoration and permanent deletion | `feature/files/DeletedFilesScreen.kt`, `DeletedFilesBinTest.kt` | The read-only inventory passed 16 core and 15 hosted cases per lane at `8c29eda`. View and history exposes the native list and detail sheet. The local source adds confirmed permanent deletion for up to 20 individually checked items and a refresh barrier after an uncertain result. Current-source acceptance and clearing the entire bin remain pending. A safe restore needs an atomic no-overwrite server operation. OpenCloud 9 checks the destination before its Trash MOVE reaches the default POSIX driver, where rename may replace a file created after the check. Android 1.7.1 sends the same header. iOS offers a confirmed, single-file restore using a randomized leaf in the same verified folder. It refuses known collisions. The server race remains, so the original name is unavailable. |
| Account removal and local-data cleanup | `feature/account`, `core/security` | Partial source: iOS has a durable removal journal, cancels and awaits active transfers, then removes Keychain credential, offline files, upload staging/picker copies and transfer history. Core journal and hosted recovery tests passed. Physical Keychain and active live-download removal remain pending. |
| Shared with me inventory | `feature/shares`; `core/network/IncomingSharesClient.kt`, `SharedFolderAccessClient.kt` | The Files menu opens the selected account's Graph inventory. It shows folder, file and hidden status. Selecting a folder with a verified DAV address and current browsing permission lists its entries. Select an ordinary child folder to navigate up to eight levels below the share root. Rows stay in memory while the scene and account have access. Confirm Hide or Unhide to change the selected ordinary folder’s visibility for the current account. The list has a Show hidden folders switch. iOS refreshes server state before displaying the result. Native and live checks remain pending. |
| Ordinary sharing, public links, shared folders, and guest invitation management | `feature/shares`; `docs/OPENCLOUD-9.md` | Native Sharing provides protected public links and ordinary user/group creation and revocation. The edit form can change a verified direct ordinary grant. It checks the grant before sending the requested permissions and checks the list again afterward. View and download remain enabled. Files can grant edit and reshare. Folders also offer add and delete. Guest invitation creation, role and expiry changes, and revocation use a separate capability-gated flow. Guest recipients use the server web client. Current native UI, live use and confirmation of server permission mapping remain pending. |
| File and folder previews, text editing, version history, file activity and server document-app handoff | `feature/files`; `docs/SERVER-DOCUMENT-APPS.md` | Partial source: saved ordinary files and temporary online copies use QuickLook. The earlier full matrix passed the three native preview lifetime cases; the later SE dismissal/receipt case failed. Recents and preview testing on a physical device remain open. Read-only version core/admission/controller passed combined validation at `8c29eda` on all four configurations: 16 new core and 16 new hosted cases per lane. Version history can save eligible earlier revisions as local drafts or replace verified ordinary files after confirmation. It has a native sheet and guarded visible Actions/context-menu entry in source, with ten native journeys and seven Actions guard cases. Integrated native, strict accessibility and Release validation remain pending; prior isolated results do not establish acceptance. Activity has a native read-only sheet and a bounded item-scoped Libre Graph client in source. Native and live checks are pending. Files can also offer Share a copy for an ordinary file up to 16 MiB. The app checks the DAV identity, version and length before opening the system share sheet. The iOS 18.5 focused checks passed for the data handoff and revocation in [run 48170073114](https://github.com/phillip9933/raiun/actions/runs/48170073114). System recipient choice and device tests remain pending. Ordinary text editing, protected per-account drafts and conditional replacement are connected in local source. iOS adds a native Markdown preview in the ordinary editor. It formats headings, lists and text locally. Links and images have no actions. New local table layout uses Foundation’s table attributes. Columns scroll at ordinary sizes and rows wrap at accessibility text sizes. Hosted and native verification of the table layout remains open. Files can start an ordinary plain-text or Markdown draft in a verified folder. The Offline tab can reopen either format and the editor previews Markdown locally. The user reviews the exact saved revision and its original ordinary folder before submitting it through the create-only queue. An interrupted send records the filename and requires a destination check before a new attempt. Existing ordinary `.txt` and `.md` files offer Save as for the text shown in the editor. The copy uses a different name in the same reviewed folder and keeps an independent protected draft. Native and live verification remain pending. The editor for an existing ordinary OpenCloud note can use Save as to create an independent copy with a distinct name in the same reviewed folder. The focused iOS 18.5 checks passed for typed storage, replay protection and copy naming in [run 48184967139](https://github.com/phillip9933/raiun/actions/runs/48184967139). Live and phone checks remain pending. The offline iOS viewer imports one local OpenCloud note and opens read-only. Source adds explicit editing and create-only Save a copy to a folder chosen in the system Files picker, preserving original bytes when the snapshot is unchanged. An isolated iOS 27.2 SE fixture verified the pinned Android editor handshake. Native app, file provider and physical acceptance remain pending. Existing ordinary server notes now open read-only through the same viewer after a version-checked read. New OpenCloud note drafts can be edited and saved on this device, using typed protected storage and the same rich editor. A saved note draft can be explicitly uploaded to its original ordinary folder through the create-only queue. An uncertain send requires a separate destination check before another upload. Existing ordinary server notes now offer Edit and keep a protected local draft. The editor checks the current file version before it queues a replacement. When a newer server version exists, the user must review it before continuing with the draft. The focused iOS 18.5 checks passed for the editor bridge, reader and local import. The Swift core checks passed for versioned draft recovery. The end-to-end conditional replacement, Save as to another server folder, live and phone checks remain open. Ordinary file Details shows dimensions and available camera metadata from a matching protected offline image up to 32 MiB. The read requires the same account, Space, current revision and scene. It performs no network access and does not display location or device identifiers. Native checks of this feature are pending. Historical read preflight and a native temporary Quick Look handoff are connected in source, with strict revision/body validation and no Offline, Transfers or Recents entry. New hosted boundaries are prepared, not executed; native historical presentation, document-app handoff and current-source acceptance remain pending. The OpenCloud 9.0 and 9.2 in-place restore endpoint drops the conditional request that protects newer edits, so iOS leaves that action unavailable. |
| Encrypted folders and Spaces: password unlock, optional biometric access, browsing, preview, editing, scanning, copy/move and management | `app` vault route; `core/crypto`, `core/security`, `core/sync`; `docs/ENCRYPTED-VAULTS-PLAN.md`, `docs/ENCRYPTED-SECURITY-REVIEW.md` | The linked app contains the Apple codec and notices. The isolated native codec check passed in [run 47264107688](https://github.com/phillip9933/raiun/actions/runs/47264107688). The latest source adds **Encrypted Folders** to the current folder's menu. Whole Spaces and nested folder vaults use password unlock, authenticated previews, local drafts and checked replacement of eligible text files. Nested entry confirms Graph, the ordinary parent and the selected child's DAV identity and integrity token. Physical acceptance of the biometric unlock flow, legacy proof fallback and encrypted writes remain pending. |
| Encrypted offline access and prepared background transfers | `core/sync` and encrypted-vault docs | Source adds explicit retention of eligible individual files and a bounded recursive snapshot. After a fresh online root check, directory listing and unlock, the current saved revision can open locally. Individual image and PDF downloads are limited to 128 KiB. Snapshots allow JPEG, PNG and PDF files within the shared 8 MiB ciphertext limit. Text editing supports 256 KiB. The app stores authenticated ciphertext in its private account storage and removes it with the account. Native tests and device acceptance are pending. A bounded recursive encrypted snapshot supports separately opted-in password-only offline reading and encrypted draft editing of one generation per sign-in. No background snapshot or safe upload resume is available. Offline reading cannot detect unseen revocations. |
| Folder and camera backup with date-based destinations, exclusions and pause controls | `feature/files`, `core/sync` | Source connects foreground folder backup with protected Files grants, dates, exclusions, pause controls, a reminder to review again after an interruption, and confirmed create-only upload. Camera backup adds a date-range review and confirmed foreground copy of locally available originals under full or limited Photos access. The iOS app can save a date range and an unmetered-network preference for each account. Reopen the same folder to use the saved settings in a new review. The unmetered preference also applies to foreground folder backup. Live Photo components use separate transfers. Saved folder profiles can edit their exclusions with revision-checked local persistence and a new review before upload. Native validation of this editor remains pending. Scheduled checks and optional unique-name uploads are in local source. Encrypted backup from Photos has its own source approval, capture cutoff and foreground-only checks. Background delivery, live transfers and physical acceptance remain pending. |
| PDF/JPEG scan to ordinary or encrypted locations | `feature/files`; pinned scanner artifact in `apps/android/third_party` | Add → Scan opens the camera, then offers the format, filename and folder. Multipage PDF, single JPEG and a foreground batch of up to 20 JPEG files use protected create-only uploads. Four portable flow tests passed. Camera, destination changes and batch upload need device checks. The vault scanner separately accepts PDF and single JPEG with a reviewed unique encrypted name. Restart recovery and native acceptance remain pending. |
| Android file picker/provider access and incoming shared-file workflows | `core:documentsprovider`, `feature/files`, `feature/shares` | iOS uses the native Files picker. Local source stages incoming shares privately, reviews the ordinary destination and queues an explicit upload. The Share extension target and App Group need signing and device acceptance. A Files provider for browsing server files from other apps remains pending. |
| Video thumbnails, server notifications, Space membership and home-screen folder shortcuts | `feature/files`, `feature/spaces`, `app` | Source displays bounded server thumbnails in the Files list and grid, supports confirmed dismissal of one notification or the selected snapshot of notifications and lists project Space members. The focused iOS 18.5 tests covered the dismissal controller and account authorization. Saved Items holds up to 16 ordinary files and folders per account. The same private shelf opens from Files or the generic iOS App Shortcut. A saved file is rechecked and opens through Quick Look in the admitted scene. Existing Saved Folders entries remain readable. Source adds confirmed role changes for existing members when the server advertises permission to update and both roles are supported. The app refreshes and verifies the role before reporting success. A second candidate adds a confirmed invitation for one ordinary user or group. It verifies the canonical Graph identity, checks for an existing grant, and reads back the exact new grant. Member removal also requires explicit confirmation and a fresh permission check. Native invitation, removal, role and shortcut tests remain pending. |
| In-app Android release checks and verified APK installation | Android `README.md`, `feature/settings`, `apps/android/docs/APP-UPDATES.md` | iOS distribution and updates are planned through TestFlight for beta and the App Store for release. A signed candidate and physical update acceptance remain pending. |
| English, German, French, Spanish, European Portuguese and Japanese; independent app-language selection | Android `README.md`, `feature/settings`, Android localized resources | The iOS catalog includes translations across all six languages, including Camera backup, Share ingestion, transfer controls, JPEG batches, Saved Items, share permission forms, Shared with me and encrypted folder entry. Permission texts and the Share extension use separate catalogs. Settings opens the native per-app language choice. The remaining translations and native localized layout and device acceptance remain pending. |

The local received-folder candidate can display eligible plain UTF-8 text in memory.
It refreshes the original share, proves its ordinary ancestry, checks the file's
own content permission, and verifies the current GET response against fresh
DAV identity, strong ETag and size. Other rows remain available for browsing.
OpenCloud 9.0 DAV supplies the read's identity and ETag, but does not enforce
the conditional read across the data gateway. No historical version or atomic
snapshot guarantee is made. Source-level scripted cases are included. Native
and controlled-server validation remain pending.

An ordinary JPEG or PNG inside a folder shared with this account can
also open on tap when the item is small enough for the preview. The
app rechecks the share, folder ancestry and file permissions, then
reads up to 2 MiB for the verified item version. It downsamples
eligible still images to 512 pixels per side and keeps the result
in memory while the owning scene remains active. Native and
controlled-server validation remain pending.

**Shared by me** and **Public links** can open details for an exact
outgoing share. The app reloads the account inventory and verifies
the share, its resource and its kind before displaying permissions
and expiry. Records missing an exact identity can still display in
the inventory. **Shared by me** can revoke an eligible direct user or
group grant after confirmation. Raiun rechecks the reviewed grant and
refreshes the inventory to verify that the grant is gone. If the
outcome is uncertain, the detail screen offers a fresh check.
Eligible public links and ordinary outgoing user or group shares offer
**Locate shared item**. Raiun rechecks the reviewed share, looks for one
exact resource identity in search and verifies the containing folder before
opening it in Files. Public link **Revoke share** uses the
same location check, then verifies the exact link and reloads the public
links list to confirm its removal. Inventory editing, native testing and live
acceptance remain open.

Ordinary folders can be added to and removed from Favorites. Raiun checks
the folder's identity, type and version before submitting the change. The
account-level Favorites list reloads after acknowledgment. The separate file
selection batch still applies to ordinary files. Native and live checks are
pending. [OpenCloud Favorites](https://docs.opencloud.eu/docs/user/files-and-folders/organize/favorites/)

Recents and Favorites show a trailing Actions menu on each row, with the
existing Remove command. The main row still opens its folder. Native checks
with populated lists remain pending.

## Parity status rules

- Keep full parity pending until the iOS behavior exists and has named tests and current-source verification, or an explicit platform-specific reason that a behavior does not apply.
- Record iOS test status separately from Android evidence. Android tests do not validate iOS behavior.
- Mark platform equivalents as **adapted** only when the user journey and security outcome remain clear. Explain native differences in `design.md`.
- Do not claim visual parity from shared tokens or Android screenshots. Review real iOS captures from the candidate build.
- Record unimplemented features, unsupported server paths and unavailable device acceptance as gaps, not passes.
