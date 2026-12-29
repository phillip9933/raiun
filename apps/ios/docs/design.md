# Raiun iOS design

## Status and audience

This document describes the SwiftUI app and the design direction for an iOS companion to the Android OpenCloud client. The intended users and product priorities are assumed to match the Android client until confirmed. See [PARITY.md](PARITY.md) for feature coverage and the latest completed test results. Historical capture reviews below retain their source identifiers. Native compilation does not establish feature parity or visual, accessibility and device acceptance. These gates remain open.

## Platform approach

Use native SwiftUI controls, navigation, typography, sheets, context menus, focus, VoiceOver, Dynamic Type and system appearance. Keep the Raiun visual identity and semantic color intent shared with Android, while allowing iOS layouts and interactions to follow iOS conventions. Do not reproduce Compose/Material controls as a web-like skin.

## Information architecture

For an existing draft, the filename opens the local editor. **Show original folder** is a separate online action. In the editor, display the original name and folder, label device-only saves, and keep the prior upload status separate. A copy that leaves a vault must name the destination, show the proposed filename and say who can read it before confirmation.

In **Saved Items**, **Copy shortcut code** gives the user an opaque reference. In Apple Shortcuts, choose Raiun’s **Open Saved Item**, paste the code, then use **Add to Home Screen**. A shortcut must pass the same account, lock and item checks as opening the saved row.

The compact dock uses the Android destination names **Recents**,
**Favorites**, **Personal**, **Shares**, **Spaces**, **Offline** and
**Transfers**.
The dock initially pins the first five. **Menu** opens a drawer from
the leading edge. On a root destination, drag from the edge of the content.
Drag the open drawer back toward the edge to dismiss it. A short drag returns
it to its starting position. With Reduce Motion, the drawer fades with the drag.
You can also tap Menu.

Personal opens on launch. A previous Home shortcut opens Personal.
Removing Home preserves the order of the other pins and fills an empty
slot only if fewer than three pins remain.

Ordinary Personal and project folders can remember separate layout and sort
choices. Open Sort and choose **Reset folder view and sort** to use the
defaults again. In account search, use **Filter server results** to narrow
the current result page by type, size or date. Saved copies stay separate.

In a folder, choose **File type → Photo timeline** to see photos grouped
by the day they were last modified. **Media timeline** also includes
videos marked with a play icon. Undated items appear last. Tap
**Show files** to return to the previous layout, sort and file type.
The date filter applies to both views.

Open **File checks** from **View and history**, or choose **Find duplicates**
in the drawer while a folder is open. **Duplicates** starts with **Downloaded
files**. Choose **Cloud files** in ordinary Personal and project folders to
compare server checksums. **Search text** checks saved text and Markdown.
Turn on **Read images and PDFs on device** to include English and Japanese
recognition on supported saved files.

Select **Include subfolders** to extend the check. Local checks use saved
copies with matching versions in previously browsed subfolders. Cloud
checks list ordinary descendants and show each match with its folder.
The check starts when you select its action. Cloud matches are hints for
manual review. Tap a downloaded result to open its saved copy, or choose
**Done** to return to the folder.

The drawer shows the other destinations, Deleted files and Vaults when
available, and Settings. In a nested folder, the Menu and Back buttons remain
available. In **Appearance → Bottom navigation**, use the switches to choose
three to five dock items. Drag the pinned rows, or select a pinned row and
use **Move up** or **Move down**. Save the new order. Regular-width
iPad layouts use a native sidebar. **Personal** and **Spaces** use the Files browser, which
shows the current account and server context. The top bar shows the Raiun
wordmark, Menu, notifications and account controls. Open the folder filter
from its search icon. Account search uses the typed folder filter when you
open it from the toolbar and stays within Files on iPhone. The compact folder
toolbar below the top bar contains Sort, Layout and View and history. The
Spaces list keeps its refresh control
while Raiun opens Personal after sign-in or when you browse locations.
Add sits above the dock on iPhone and stays in the
folder toolbar on iPad. Cycle through the detailed list, condensed
list and grid. Raiun remembers the chosen layout. Locations
shows owner, description and usage when the server returns those details.
**Shares** uses **Shared with me**, **Shared by me** and **Public links**.
**Offline** lists saved items for the selected account and shows the count
and known size of saved downloads. Select downloads and confirm removal to
free space on this device. **Transfers** groups
active work and history, with filters for direction, file type, status and
start date. Bulk actions apply to the selected account's full transfer list.
Restored unfinished transfers become interrupted. Account removal cancels
active work and clears that account's local data.

**Appearance** provides light, dark and system mode, app language, dock and
file-list controls. **Color palette** provides Storm, Ocean, Forest, Sunset,
Orchid and Custom. Custom uses three opaque sRGB colors, entered with native
color pickers or six-digit hex values. The app adjusts accents against light
and dark surfaces for contrast. Storm retains the original iOS colors, and
the privacy cover and app artwork retain their own Storm colors. The palette
applies once saved, across windows and app launches.

On iPhone, **Settings → Appearance → Glass** has independent switches for
the dock, top bar and menus. Turning one on starts at 50%. The **Blur** slider runs from
Clear at 0% to Blurred at 100%. Tap Clear, Blurred or a quarter stop for
an exact value. Changes save when the drag ends. The location, sort and
filter rows below the glass header use a solid surface for legibility. Existing
Opaque, Clear, Glass and Blurred preferences map to off, 0%, 50% and 100%.
Raiun uses the Android landscape when no other image is selected. The custom
surfaces use a continuous blur over the same contrast-protected image as the
canvas. Glass has no outline. At zero blur, the dock blends into the wallpaper.
The production list still ends above the dock so its final row stays reachable. Native navigation
bars use the closest available material. Reduce Transparency keeps the
surfaces opaque without changing the stored preferences. The native Photos picker can supply a background image for
Files, Favorites, Recents, Shares and Offline. The app stores one protected,
resized copy in its local container outside backups. The original and its
metadata stay in Photos. These collections use a tinted photo behind opaque
file rows. Grid tiles use the same tint as Files and become opaque with
Reduce Transparency. The file list divider setting also applies to the
collection rows. Layout settings apply to received shares, shared folder
contents, outgoing shares and public links. Native appearance and capture
checks for the updated collections are pending.

In **Transfers**, open **Transfer actions** to manage the selected account.
The menu shows applicable actions. Each confirmation names the account
and counts affected entries across all filters.

- **Stop active transfers** keeps history. An upload might already have
  reached its destination. Check there before trying again.
- **Cancel upload conflicts** marks confirmed conflicts as cancelled.
- **Clear finished history** removes reviewed, eligible records only.
  Active work continues. Uncertain uploads and unresolved records stay visible.

In **Drafts**, **Recover edits** opens an encrypted checkpoint on this device.
Text, Markdown and OpenCloud notes can have a checkpoint before they have a name.
Save and upload stay separate. When the original has changed, **Recover as
a separate draft** preserves the newer saved version. Only changes that reached
a successful checkpoint can be recovered after an interruption.

In encrypted locations, let people review scanned pages again after a
preparation failure while access is current. After a possible upload,
offer verification and keep any receipt. **Check interrupted uploads**
from camera backup opens recovery first and returns to the same review.
Browsing earlier Photos pages does not advance the saved backup position.

Planned screen groups from Android source:Planned screen groups from Android source:

- On iPhone, the profile button opens Accounts. On iPad, use Accounts in the sidebar. Add account appears first. Each card shows an initial, identity and server. Tap the initial to set a color. A filled circle identifies the selected account. Removal requires confirmation.
- Security includes **Wi-Fi & certificates**. It shows the active interface type and offers separate HTTPS and client certificate tests. Choose **Local address on Wi-Fi** while connected to your preferred network. Enter a private IPv4 address, choose **Test and enable on current Wi-Fi** and grant the requested permissions. Repeat the test after granting permission if needed. The selection lasts for this sign-in. Choose **Use local address for file changes** separately for picker uploads, folder creation, rename, copy, move and single-file deletion. Refresh after an uncertain result. A Files client certificate can also be tested through the selected Wi-Fi route. While both are active, supported reads remain available and file changes are disabled. Permissions explains that original media can include GPS data.
- On compact screens, Encrypted Spaces replaces the Settings stack in the same window. Closing revokes the vault before returning to Settings. The privacy window still covers inactive scenes.
- In **Bottom navigation**, each pinned row has an outline around the entire row and handle during drag editing. **Use arrows** switches to inline move controls.
- Open **Backup & sync** from the drawer or iPad sidebar. **Backups** shows the folder profiles and camera backup. Use **Add backup** or **+** for a new folder backup, **Manage** for existing profiles and **Add sync pair** on the two-way tab.
- **Initial backup** offers **All files**, **New files only**, **Skip identical files** and **Only upload missing files**. The explanation changes with the selection. A folder profile can **Start paused**. For camera backup, **Set starting point** confirms the visible library snapshot. Review and starting the run remain separate actions. The review lists eligible source paths and their proposed destinations. These are candidates. Cloud comparisons run after confirmation. The result separates identical files from occupied names.
- **Upload backups automatically** reveals **Create missing backup folders** for ordinary folder and Photos backups. Leave it off to use existing folders only. Turn it on to allow new date folders and subfolders under the chosen destination. If the result is uncertain, check the destination manually.
- During one-way backup, **Skip this file** continues the current review. **Cancel all conflicts** stops this run, including later files without conflicts. Previously uploaded files stay in place. The Transfers screen keeps its separate manual conflict controls.
- Under **Two-way sync**, choose **Add sync**, a device folder and a cloud folder. **Save & review** opens the saved pair without copying anything. **Compare files** shows the changes. Open a matching subfolder or choose **Compare matching subfolders** for a read-only overview. Select a result for a fresh review. In the change picker, start with no selection and choose up to eight changes totaling 128 MiB. A replacement counts the larger file size. Choose **Review** to check exact paths, directions and cloud replacements. Choose **Apply changes** to start. A separate device copy keeps the original. Restores and unresolved conflicts need individual review. Compare again for remaining changes.
- **Review missing folders** opens a separate selection for up to eight empty folders under the same parent. Review the destination of each folder before choosing **Create empty folders**. Compare again to review their contents. **Check for identical files** reads the listed files without copying them. **Back** goes up one level, then returns to the sync tab. Removing a pair forgets its history and keeps both folders.
- **Automatic sync** opens below the comparison results. Review download scope, device edits, changes that need explicit approval and run conditions before confirming. Interrupted batches keep verified counts and offer **Compare again**.
- **Automatic downloads** is off by default. Compare the paired folder first. With **Sync edits** off, confirming enables only new cloud downloads. Checks run every 15 minutes while Raiun is active and unlocked on an unmetered connection. **Only while charging** is optional. **Allow background sync** also lets iOS schedule short checks while the device is unlocked and App Lock is off. Both options start off. **Stop** ends the current run. Turning off automation also cancels future checks.
- To enable **Sync edits**, turn off any existing download schedule, compare the paired folder, switch on **Sync edits** and confirm **Turn on automatic sync**. Raiun waits for two matching observations of a nonempty device edit before replacing a previously verified cloud file. A cloud edit saves separately beside the unchanged device original. The pair shows when an edit is waiting or needs review. New device files, restores, conflicts and interrupted copies require review. Deletions never propagate.
- Choose **Include matching subfolders** after comparing the paired root to extend an automatic schedule to ordinary folders that already exist on both sides. Switch off an existing schedule before changing its scope. **Sync edits** controls whether eligible edits also transfer. Separately enable **Create missing folders on this device** to create empty local folders; contents wait until the next check. Cloud folder creation stays manual.
- Open **Photo gallery** in the drawer. Each tile identifies its Space and folder. Day headings use camera dates from eligible local copies and label modification dates when used. Start with photos only. Show the current source. If Selected Spaces is empty, **Choose Spaces** opens the picker. The toolbar has Refresh and Gallery settings. The settings use the same source and video preferences as **Settings → Data → Photo gallery**. Use **Done** to close the compact settings sheet.
- Temporary local files offers a confirmed cleanup for the selected account. Active previews block the action. Offline files and active import copies stay in place.
- Personal files, search, favorites, recents, offline files, trash, and file details/previews.
- Spaces list, Space members, and encrypted Space flows.
- Shares, guest invitation management, and shared-resource browsing.
- Transfers, conflict decisions, and recovery actions.
- Settings for appearance, language, app lock, encrypted preferences, backup, connections, and updates where an iOS distribution route exists.
- Encrypted-folder and encrypted-Space unlock, browser, preview/editor, offline state, and management.

This screen map is an Android-derived inventory, not a claim that every screen belongs in one iOS view hierarchy. Keep platform-specific entry points native.

## Main journeys and required states

### Return to all Spaces

In an open Files folder, choose **All spaces** above the list to open the Locations
list from any folder. The list keeps the current account. In a nested folder,
scroll the breadcrumb horizontally to see its ancestors. Choose an ancestor
to open it and clear the folder search. Use **Back** to return to the parent
folder. Native capture and VoiceOver checks for the breadcrumb are pending.

### Keep Both for a picker upload

On compact screens, **Upload file** opens a full-screen review. **Choose file**
opens the native Files picker over that review. On wider screens, both use
sheets. Canceling the picker returns to the same review.

When the destination contains the chosen filename, **Upload file** shows one
alternate filename next to **Keep Both** and **Cancel**. The user must select
**Keep Both** to upload under that exact name. If the server also has the
alternate name, the app reports the conflict without choosing another name.
**Cancel** closes the review and releases its temporary copy.

### Shared with me

Open **Shared with me** from View and history. The sheet shows the current
account and the files and folders returned by the server. Hidden shares have
a text label. Select a shared folder to check its current identity and server
permissions, then see its files and folders. Select a child folder to open
it. Use the native Back button to return to the parent. **Refresh** starts a
new check. The sheet clears the list when the account or scene loses access.
Eligible small plain-text files inside an ordinary shared folder can open in
a read-only preview after Raiun verifies the same file and its read permission.
Select Hide or Unhide to change whether an ordinary shared folder appears for
the current account. Show hidden folders restores access to those controls.

### Read-only Deleted files

View and history opens Deleted files for the selected Space. The sheet shows
the account, server, Space and the time scope of the inventory. The detail view
shows the complete literal name and original location. Missing size, deletion
time and encryption metadata appear as unknown.

Choose **Select items** to review up to 20 entries from the current list.
The review shows the Space, account, names and count. It explains that
deleting a folder also deletes its contents. The app checks every entry
again before deletion and stops if an item changes or the result is
uncertain. Refresh Deleted files before selecting another item.

The list and detail views keep Close in a dedicated footer. Loading offers
Cancel. Refresh distinguishes an empty inventory from an error. Scene or
context loss clears the rows and detail path. Native capture, accessibility,
live-server and device acceptance remain pending.

The permanent delete control opens a separate native confirmation with the
item, account and original location. For folders it also explains recursive
deletion and version loss. After a request the screen reports acknowledged or
uncertain results and requires a fresh check before another deletion.

### Item Activity

The Activity action opens a native sheet for the selected ordinary file or
folder. Recent server events show plain text and local timestamps under the
item, account and Space. Close remains visible. Refresh, Cancel check, access
denied and a successful empty feed have separate states.

### Project Space creation

View and history in Files Locations offers Create Space. The sheet shows
the account and server, takes one name and asks for review before creation.
When the server acknowledges the request, Check again looks for the exact
Space. If the earlier result is unconfirmed, Review Spaces opens Locations
so the user can investigate before clearing the local warning.

### Server notifications

View and history opens Notifications for the selected account. The native
sheet shows its account and server, recent subjects and message text, plus
Refresh, Cancel and a persistent Close button. Mark all read reviews the
number of dismissible notices currently listed. Each eligible notice also has
its own Mark as read action. Share notices can open Shared with me. The inbox
clears when the view loses its active scene or account.

### Ordinary text editing

Edit text opens the selected document with its name and account visible.
A protected local draft records edits. If the cloud file changed,
**Compare versions** shows **Changes**, **My draft** and **Cloud file**.
The Changes view labels inserted and removed lines. For a large change,
open either full version. **Save as a new file** uses the original draft as
a separate copy. **Save** queues a version-checked replacement and leaves
the editor open. **View transfer** opens that upload. The status shows
**Saved to cloud** after readback matches the uploaded bytes. For an uncertain
result, reopen the file to check the current version before another save.
**Offline → Drafts** lists protected edits to existing files. Tap an entry
to open its verified folder, then open the original editor to resume.

The text field in the file editor and in a local text draft uses an outline
and the Storm surface color. The empty field shows **Start writing**. Both
fields use the native iOS keyboard, cursor and text selection. Light and
dark captures at standard and large text sizes are pending.

Tap **Done** above the keyboard to return to the document controls.
**More editor actions** contains the copy and draft actions for ordinary
text and Markdown files. **Send draft** in a new or existing ordinary
editor takes a snapshot including pending changes. **Create encrypted
copy** uploads it to Personal. Keep the code screen open while entering
the code on the receiving device. Canceling before confirmation leaves
both the cloud file and the saved draft untouched. To continue without a
connection, keep the package offline first. Tap its entry in **Offline**
and enter the code. Opening the same package again creates another local
draft. Reconnect and review the destination before uploading.

For an existing text or Markdown file, Save as opens a form with the original
account, server, Space and folder. Enter a different name. The form shows the
full name with its extension before it enables Save a copy. It shows the result
of the upload or directs the user to check the destination. The editor remains
open with the source text.

For an existing OpenCloud note, Save as also offers **Choose folder**.
Open a folder in the same Space and select **Use this folder**. Check the
folder path and file name before selecting **Save a copy**. The Files selection
stays at the source. After an uncertain upload, open the selected folder in
Files. Then open the copy from Offline → Drafts and select **Check upload
destination**.

### Share a copy

Files actions offer Share a copy for eligible ordinary files. Raiun shows
preparation progress and Cancel, then presents the native iOS share sheet.
The system and the receiving app control the destination. iOS Files can
choose its own default app for a file type.
[Apple’s Files guide](https://support.apple.com/guide/iphone/find-and-view-files-and-folders-iphe4bff8827/ios)

### Existing OpenCloud Notes

The ordinary note viewer opens in reading mode. Edit note shows the captured
account, server, Space and filename. An admitted editor saves recovery
checkpoints as it receives valid changes. Use **Save on this device** to
check the latest snapshot. A failed checkpoint shows a retry action. After
an interruption, reopen the note to load the last saved checkpoint.
For an older draft, switch between independent read-only **Cloud file** and
**My draft** views, or save the draft as a new file. **Save** replaces a
matching cloud version and checks the result. A restored draft does not
submit a change until the user selects Save.

### Guest invitations

The supported Sharing sheet offers View invitations in a distinct section.
Guest rows show the email, role and expiry reported by the server. Refresh
checks again. Cancel clears the current inventory, and Close leaves Sharing.
After checking the inventory, the sender can enter one email address, role
and optional expiry, review the details, and explicitly send. The UI reports
an uncertain result separately from a confirmed inventory record. Editing or
revoking existing invitations remains pending.

### Scan a document

Files → Add → **Scan** opens the native camera immediately. Cancel returns
to the folder. After reviewing the pages in the camera, choose the name,
format and destination. The current folder and PDF are the defaults.
Choose **JPEG** for a single page or **JPEG batch** for separate files.
A batch shows the final file names, page count, total size
and destination before **Upload all**. Select **Edit file name** to return to
the name field and review the names again. During the upload, **Stop upload**
stays in the footer. Each file then shows whether it was uploaded, its name
was in use, it did not send, or its result is unknown.

If a page fails before submission, **Retry unsent pages** retries that page
and the remaining pages with their original names. Closing discards the
unsent pages. If the server might have received a file, check Transfers and
the destination before scanning again.

The controls stack at accessibility text sizes. **Change scan destination**
chooses another ordinary folder before batch review. Scanning to encrypted
folders and native appearance and VoiceOver checks for the batch remain pending.

### Version history and recovery

An eligible ordinary file opens Version history from its context menu or a
separate 44-point Actions button in list/grid layouts. Primary file activation
stays separate. When App Lock is off, the scrollable Actions sheet shows the
literal item name and keeps Cancel visible above the action list. The sheet closes
before the app checks the captured account, Space, folder, item and generation
and runs the selected action. Cancel, store publication and scene loss discard
the target. Context menus retain their icons and existing operations.

The secondary sheet uses an inline native title, one scrollable List and a
persistent Close footer. Literal file/account/server/Space scope precedes the
server metadata and last-check disclosure. Records show date and size, with
explicit unknown values and zero bytes; record numbers describe display order.
Native fonts and wrapping remain unrestricted. Loading has Cancel; refresh,
cancelled, failed, unavailable and successful empty states stay distinct. Initial
inactive rendering does not consume the first active idle load. Context loss or
scene inactivity clears metadata and dismisses the sheet. There is no automatic
retry from failure or cancellation.

Revision identity is not a content URL, write authority or proof of an atomic
ETag snapshot. Connected rows offer Preview only for a strong revision tag and
known length within the existing temporary-preview cap. The history sheet closes
before cancellable preview progress and native Quick Look presentation. Refresh
or reopen history if the selected metadata no longer matches. The protected
historical copy does not enter Offline, Transfers or Recents. Use **Save as local draft** for supported text if the current server file should stay intact. **Restore version** shows the current filename and the selected record before replacement. A lost reply requires a fresh check. Native presentation and accessibility checks remain pending.

Metadata-only sample fixtures retain their shorter disclosure and have no
content Preview route. Historical maximum-text evidence shows a smaller notice,
but strict audits still fail; integrated captures, dark/maximum text, iPad,
VoiceOver and live/physical acceptance remain pending. Ten native journeys retain
the original strict `.all` checkpoints and functional checks.

1. **Connect:** enter a server address and use the native browser flow, or select the app-password alternative. Current source uses AppAuth/PKCE, returns to Raiun and selects the new account; native integration acceptance is pending. Include cancellation, invalid server, browser-return failure and expired-session recovery.
2. **Browse and act:** browse account/Space content, filter the current folder, or search the account. Download ordinary files to Offline and preview saved copies with QuickLook. Use separate native forms for Rename, Copy, Move and Upload, with account/Space context, name validation and cancellation. Search, Favorites and Recents entries must pass a fresh location check before the app shows their folder. Favorites identifies saved versus checked membership; Recents identifies local preview presentation history. Synthetic UI tests cover selected edit/cancel journeys; live mutation acceptance remains pending. Online Preview now has source for a file context action, in-place cancellable progress and a shared native QuickLook viewer. It creates no Offline entry. Failed temporary cleanup remains visible and retryable. Native execution, appearance and accessibility checks are pending. Conflict resolution remains pending.
3. **Share:** the native item Sharing sheet shows ordinary/public OCS share metadata and the item and account. It provides protected view-link creation, explicit Copy, Revoke confirmation and internal user/group selection. View and download are enabled. Edit and reshare are optional. Folders also offer add and delete. The create form resets its permissions when reopened. The edit form starts with the selected direct ordinary grant's current permissions. **Save** checks the grant again. A failed or unconfirmed refresh retains read-only metadata and blocks further changes until another check. Guest invitation management has its own form. Guest recipients use the server web client. Native results and live acceptance are tracked in [PARITY.md](PARITY.md).
4. **Use an encrypted location** from the encrypted inventory. Add creates a new location. Unlock first to manage the root or its content. Show the actual destination name for every move. Keep local removal separate from moving an item to Raiun Trash.
5. **Back up:** use the current Files folder as a destination, choose a source directory in the system picker, and save date grouping and exclusion preferences. **Backups** shows the saved profiles and pause controls. After an interruption, choose **Review again** to scan the folder again, or dismiss the reminder. Camera backup uses a separate Photos permission and date review for locally available originals. Choose **Save camera backup settings** to keep the date range and network preference for the current account. Reopen Camera backup from the same folder, then review the current Photos selection. Confirm a foreground run and use Transfers to check uploaded, occupied and stopped destinations. Optional scheduled checks and uploads depend on an admitted session and iOS availability.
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

iOS uses this palette and the same automatic account-ID mapping. In Settings,
**Account color** opens a native picker with the account name, server, and a
color preview. **Save** applies the selection and **Cancel** closes the picker.
The mark appears in Settings and in the Files account header. Native picker
and physical-device checks remain pending.

### Language

Settings opens Raiun's native iOS Settings page for the per-app language
choice. The catalog covers 176 interface keys in English, German, French,
Spanish, European Portuguese and Japanese. These include the Camera backup
and Share ingestion screens. Permission descriptions and the Share extension
have separate localized catalogs. Native localized layouts and the rest of
the app's copy need further coverage.

Use the source marks [`design/raiun/cloud-crest.svg`](../../../design/raiun/cloud-crest.svg) and [`design/raiun/wordmark.svg`](../../../design/raiun/wordmark.svg). Preserve their paths and colors; do not redraw, stretch, or recolor them. The crest uses `#A9B8E8`; the wordmark uses `#405080`.

The iOS `AppIcon.appiconset` uses the unchanged crest on Android's `#182326` launcher background. It is a square, opaque 1024×1024 RGB PNG; iOS supplies the corner mask. The original 108-unit SVG canvas provides the margins. Regenerate with `python3 apps/ios/scripts/generate_app_icon.py` from the repository root, or append `--check` to compare without changes. The command uses an existing `rsvg-convert` installation; version 2.63.4 was used for this asset. Ordinary builds use the committed PNG. Local raster review is complete; native Home Screen appearance and asset compilation remain pending.

## Accessibility and privacy

- Meet WCAG 2.2 AA mapped to native iOS behavior. Review VoiceOver labels/order, Dynamic Type and reflow, contrast, visible focus for keyboard use, and touch target size.
- Pair status color with text or an icon/shape cue. Announce validation and transfer changes accessibly.
- Keep labels persistent; do not use placeholders as the only field labels. Put validation beside the affected field.
- Keep destructive actions explicit and confirm irreversible changes. Keep account and resource scope visible at decision points.
- Avoid sensitive file names or content in notifications, screenshots, diagnostics and error text unless the user explicitly chooses that exposure.
- Store OAuth credentials and encryption material in the appropriate iOS protected storage. Never persist a vault password or unlocked key as a convenience fallback. Document iOS storage and backup boundaries before implementing these flows.
- External-app export of decrypted content must be a deliberate, explained handoff with a clear cleanup limitation.

## Capture and review plan

Run `46149370538` exported native screenshots and hierarchies. The reviewed phone browser, dark settings and tablet browser retain native navigation and neutral surfaces. Large text wraps file names; the fixed icon column was too narrow. Search placeholder contrast was weak. The local revision uses a persistent search label, shared muted-text colors and a scaled icon column. Folder icons use the teal content accent, matching Android browser captures. These revisions require a new native capture and audit. Do not use Android captures as iOS evidence. Complete the following capture set with synthetic account/file data:

1. Sign-in, account choice and server-connection settings.
2. Personal list, file preview, empty state, error state, and search results.
3. Spaces and shares, including guest sender management without a native recipient-opening path.
4. Offline saved-file list and QuickLook preview; transfer progress, cancellation, interrupted history, and failure/recovery.
5. Encrypted-location unlock, locked/offline state and decrypted preview, with synthetic content only.
6. Backup setup, exclusions and paused/failed state.
7. Settings and account-color selection.

Review light and dark appearance on a compact iPhone and a larger iPhone. Check default and large Dynamic Type, and perform VoiceOver and keyboard/focus passes. The current audit reports Dynamic Type unsupported at default size and a contrast failure at large size, without identifying the element. Large-text screenshots show actual scaling, but do not establish an audit pass. Both failures remain open. Record device/simulator, OS version, build identity, route, state and capture path with each review. Mark unrun combinations pending. Screenshots are visual evidence only; they do not prove network, TLS, credential, encryption, backup or accessibility behavior by themselves.

## Evidence and related sources

- Android feature baseline: [`apps/android/README.md`](../../android/README.md).
- Android architecture and trust boundaries: [`apps/android/docs/CURRENT-ARCHITECTURE.md`](../../android/docs/CURRENT-ARCHITECTURE.md).
- Android mapped shared design: [`apps/android/docs/SHARED-DESIGN.md`](../../android/docs/SHARED-DESIGN.md).
- Android connection policy: [`apps/android/docs/SERVER-CONNECTIONS.md`](../../android/docs/SERVER-CONNECTIONS.md).
- Android sender-only guest boundary: [`apps/android/docs/OPENCLOUD-9.md`](../../android/docs/OPENCLOUD-9.md).
- Android encrypted storage limits: [`apps/android/docs/ENCRYPTED-VAULTS-PLAN.md`](../../android/docs/ENCRYPTED-VAULTS-PLAN.md) and [`apps/android/docs/ENCRYPTED-SECURITY-REVIEW.md`](../../android/docs/ENCRYPTED-SECURITY-REVIEW.md).
- Android backup behavior: `apps/android/feature/files` and `apps/android/core/sync`.

Visual references in the repository root (`docs/screenshots/android-files-list.png`, `android-files-grid.png`, `android-light.png`, and `android-dark.png`) show Android only. They help identify information hierarchy and visual tone; they are not iOS captures or a pixel-level target.

## Reviewed native capture evidence

Source: `7edf9e2e8a7ff6441088aac2c595df4063f2a35a`. Build: [GitHub run 46149370538](https://github.com/phillip9933/raiun/actions/runs/46149370538), Xcode 16.4, iOS 18.5. Use `--ui-testing --ui-theme light` or `dark` on the CI simulator; only synthetic accounts and files are present. The separate large-text phase sets the simulator's system content size.

The artifact attachment manifests map capture names to files. Reviewed names: `light-files-synthetic`, `dark-settings-synthetic`, `light-accessibility-text-files-synthetic` on phone; `light-fixture-launch-synthetic` on tablet. Review found the contrast and icon-width issues above. Tablet diagnostics show nested tab controls with identical labels and frames. Test selection now requires a hittable exact-label control and rejects different-frame ambiguity. The browser root identifier previously replaced the search field identifier; it has been removed. Search and destination assertions remain.

Android comparison uses the rendered `file_browser_DEFAULT_TABLE_0_false.png` and `settings_dark.png` in Android's `app/src/test/snapshots/rendered/`. Accessibility-tree diagrams are not visual references. Native iOS tabs, system backgrounds and large navigation titles intentionally differ from Android. Feature coverage and screen-reader acceptance are incomplete.

## Native review at 875288f

Run 46196813794 supplies actual iPhone and iPad captures, including iOS 26.5’s native rounded navigation and tab controls. Teal folder/file icons, readable metadata and native grouped settings preserve the Android visual language while using platform navigation. Search keyboard dismissal was missing on phone; the follow-up adds Search/Done dismissal and interactive scroll dismissal. Large accessibility text visibly scales and wraps; phone list tests must scroll to reach later entries. The older runtime’s nil-element Dynamic Type audit failure remains unresolved; three Debug-only semantic-text reference screens isolate plain, navigation and tab wrappers without changing or filtering the production audits. Native validation of these follow-ups is pending.

## Upload confirmation and native checks — 29 November 2026

Files now offers Add → Upload file. Confirmation shows account, server, Space and folder before opening the native single-file copy picker. A file name can be edited before admission; existing destinations are refused rather than silently overwritten. Preparation reports copied bytes. The integrated foreground-progress path reports body bytes sent and a percentage in Transfers from the native upload delegate. At 100% sent, the row says Waiting for server confirmation; only the validated response marks the upload complete. Empty bodies keep an indeterminate indicator rather than a fabricated percentage. Cancellation remains available. Keep Raiun open to prepare the file and check the destination. When App Lock is off, iOS can give an active picker upload a short time to finish after Raiun leaves the foreground. Keep Raiun open for a long upload. Failed cleanup retains an exact private-copy receipt and exposes a retry action, including after account removal. Provider originals are not removed. Run `46645428400` compiled this path and passed three core progress/dispatch cases plus two hosted queue/lifetime cases per lane. Real-network callback delivery, live progress appearance and accessibility remain unverified; physical provider and live-server acceptance remain pending.

At `c3eb012`, rename edit/cancel and search keyboard dismissal passed on iOS 18.5 phone/tablet and iOS 26.5 phone. Large-text Files navigation/auditing passed on iOS 26.5. iOS 18.5 Dynamic Type audits and Settings contrast remain failed; simple reference screens narrow the investigation but do not waive product requirements. Native captures and reports are retained in run `46199532507`.

## Copy and move confirmation

Item context menus now open separate native Copy and Move sheets. The sheet keeps source context visible, starts at the selected Space root, supports independent folder navigation and choosing another Space in the same account, and lets the user edit the destination name. A second confirmation shows the resulting destination; existing files are never silently replaced. Source navigation remains unchanged while browsing destinations. Busy/error/cancel states are explicit; completed-server operations are not presented as rolled back after cancellation. Secondary labels use the same contrast color as the corrected Settings screen. Native captures and live server acceptance for these screens remain pending.

## Adaptive iPad navigation — 29 November 2026

The iOS 18.5 tablet recording at `15684ec` shows compact tab labels that remain at the same size during the Dynamic Type audit. Regular-width iPad layouts now use a native NavigationSplitView sidebar with body-sized Files, Offline, Transfers and Settings links. Phone and compact layouts retain their native tabs. The reference audit uses the same navigation shell as the app. Native compilation, selection, large-text captures and accessibility audits for this change remain pending.

The next system-picker check waits up to 30 seconds for the same native Cancel control. The retained iOS 18 recording shows first-presentation content arriving near the previous 10-second deadline. This is a controlled readiness check, not a confirmed picker fix; it retains both cancel/reopen cycles and does not retry taps. Product accessibility audits now collect all findings without waiving any category or issue.

## Account-wide search

The Files toolbar opens one search control. Start with **This folder** and choose **Account** explicitly to broaden the search. Switching scope keeps the query. The search sheet shows its account and server, a native text field and a list of results with Space names. Empty, progress, unsupported, retry and result-limit states are explicit. Each result offers **Show in folder**; the app checks its current location before returning to the ordinary browser. Closing cancels outstanding work. Native matching/empty result captures and maximum-text checks now ran in all four configurations at `a32ed02` / iOS head `13261e7`; strict accessibility acceptance remains open. Maximum Search fails visibility before audit on the iOS 18.5 phone and reaches failed audits on tablet, iOS 26.5 phone and SE. VoiceOver and live search acceptance remain pending.

## Accessibility follow-up at e7287fb

The tablet sidebar reference no longer reports Dynamic Type failures, but it reports contrast against a title frame that includes its icon. Native captures show black title glyphs on a pale background. The follow-up separates decorative icons from title text in the sidebar and preserves native selection colors; this is a geometry investigation, not a verified contrast fix.

The full Settings audit identifies a clipped Theme value and About text during its size sweep. The follow-up uses inline native theme choices and one intrinsically sized About row with separate accessible text/link children. Server text gains a meaningful “Server” accessibility prefix. These changes await native verification. The full Files audit still reports unidentified Dynamic Type and clipping findings. Tablet video shows five visible, scaling, wrapping rows; that observation does not clear the audit failures. No category or issue is waived.

Search uses a single-line query field with the body text style and intrinsic height for Dynamic Type. Long queries scroll horizontally. Return submits without adding a newline and dismisses the keyboard. The bottom Close button also uses the body text style. Native tests retain exact query, keyboard dismissal, empty and matching result checks, plus a separately observed maximum system text size. The earlier multiline field inserted a newline instead of submitting in the iOS 18.5 run at b6ebf438. This correction requires new native visual and accessibility review.


## Compact Files toolbar

The Files toolbar keeps Search and Add directly visible. The explicit
View and history menu contains Recents, Favorites and the List/Grid choice.
The earlier five-action toolbar moved Add into an automatic overflow menu on
the iOS 18.5 phone at b6ebf438. Native journeys now require the direct Add action
and navigate through the explicit menu for history. Action permissions and
account boundaries are unchanged. New captures and accessibility checks are pending.

Files grid tiles place the name above the preview and file details below it.
An available image or video preview fills the width of the tile. The preview
preserves the image proportions and crops the edges as necessary. The file or
folder icon stays centered in the same area while the preview loads or when it
is unavailable. The grid adapts to the display width, and the preview height is
limited to leave space for the name and file details at larger text sizes.


## Settings label sizing

At b6ebf438, the isolated About section passed on all three runners. The Add
account label produced a named clipping finding on both phones. Its accessible
text frame included the symbol, while the visible text started after the symbol.
The control now separates its decorative image from body text with intrinsic
vertical sizing. Theme also has an explicit body-sized, wrapping label and
Debug geometry measurement. The iOS 18 Appearance failures remain unresolved;
this label correction requires a fresh strict audit. Picker choices, selection
and account actions are unchanged.

The recovered iPhone SE capture at `b53e38b` shows a smaller About heading than
the other Settings headings. About now uses the native section-header font,
with its existing wrapping and color. The same capture and hierarchy show
Source and support fully visible as a Link. The scrolled test had searched only
for a Button. It now accepts either observed native role with the same label,
full visibility checks and strict audit. The isolated About probe uses the same
role query. These changes need native validation;
they do not clear the separate contrast and Dynamic Type findings.

The iOS 18.5 phone audit in run `47264222841` identified the About heading
for partial Dynamic Type support. The measured heading frame stayed the same
at Extra Small, Small and Medium while the body-sized Theme text grew at each
step. The About heading now uses the body text style. It keeps the native
section header and wraps vertically. A new native audit and visual review
are pending.

The iOS 27.2 SE capture showed About content through the floating tab bar at
an accessibility text size. The audit returned a contrast finding without an
element label. On iOS 26 and later, Settings uses a solid system tab-bar
background at accessibility text sizes. The About section uses separate
native Form rows for the app name, description, source link and license.
The source link uses underlined text in the primary system color. It can
wrap to more than one line. A new check must confirm the layout and contrast
at standard and accessibility text sizes.


## Public-link form audit follow-up

The b6ebf438 captures identified low-contrast default section text and a
server-only accessibility value in the link form. Headers, footers and prompts
now use the existing adaptive muted-text color. The server value has a Server
prefix for assistive technology. Captions, the expiration label and the create
action use intrinsic vertical sizing. Create remains disabled until valid.
Native audits and light/dark captures must verify these corrections. The
creation failure remains under investigation with fixed-stage diagnostics;
password entry and system password services are unchanged.

The recovered SE hierarchy at `b53e38b` places the internal-recipient query
partly under the persistent Create action. The field was reported hittable,
but the single tap did not give it keyboard focus. The test now uses measured
scrolling to place the full field between navigation and the action area before
the tap. It checks enabled state and keyboard appearance before typing. This
corrects the test's visibility assumption; native verification remains pending.


## Primary file opening

Tapping an ordinary file in either list or grid starts the existing temporary
Preview flow by default. Settings can opt in to an explicit choice for text,
PDF and image files. The choice offers Preview or Share a copy; it does not
change a system-wide default. Share a copy is offered only when Raiun's current
App Lock-off copy admission succeeds, and the choice closes before the iOS share
sheet opens. Unsupported files keep the Preview path. Folder taps still
navigate. Details remains an explicit context action, and Save offline remains
a separate choice. The same account and resource checks govern tap and
context-menu Preview. The SE sample tap journey passes at `a32ed02`; other
configurations retain sample Preview audit failures. New settings layout,
preference persistence, physical rendering, protection and cleanup acceptance
remain pending.


## File names at maximum text size

Recordings from b6ebf438 show that the decorative file-icon column grew to
roughly 100 points at large accessibility sizes. That reduced the width for
file names and split even Documents across lines on the phone. File-row icons
now use a fixed 26-point symbol in a 34-point column. They remain decorative
and hidden from assistive technology; title and metadata text retain their
full Dynamic Type range. The entire row remains the touch target.

A separate maximum-system-text journey scrolls through the actual Files list
and checks that every title and caption becomes fully visible. It also checks
text heights and captures each row for visual review. No app font override is
used. This verifies readability separately from the existing strict audits;
it does not waive the unresolved nil-element iOS 18 findings or establish
VoiceOver acceptance. Run `46645428400` at tested PR merge `a32ed02` / iOS head
`13261e7` now supplies default-size and maximum-size captures in all four
configurations; the all-five-files maximum-text visibility journey passes in
each. These results do not clear the separate strict UI audits.

At `98009d5`, the iOS 18.5 phone maximum-text journey alternated scroll
directions around Notes despite enough viewport height for the row. The test
now uses a slow drag and a short endpoint hold, with measured navigation
attachments. The same twelve-drag bound and full row/title/caption visibility
checks remain. The current maximum-text Files journey passes all four
configurations; it does not clear the separate strict accessibility failures.

SE run `46630296597` at `48ccdfd` has a different limit: Notes is 347 points
high, while the usable list viewport is 285.5 points high. The fixed folder
search and large navigation title leave too little room above the tab bar.
In list mode, the existing folder-search label and field now scroll as the
first list row. Grid mode keeps its existing search position. The list remains
mounted for empty filter results, so editing does not replace the query field.
The maximum-text journey retains full row/title/caption checks and restores the
unchanged folder query before its final comparison. Run `46645428400` passes
that maximum-text journey on the SE and the other three configurations. The
SE sample Preview journey also now passes. However, the iOS 26.5 large-text
Files journey newly fails two anonymous SwiftUI-node contrast findings after
the header scrolls away and the title collapses. Its unobscured body colors
match the passing `48ccdfd` capture; exact failing-element attribution and the
header/navigation cause remain unresolved. No accessibility finding is waived.


## Public-link Copy feedback

Copy confirmation appears beside the selected public link. The feedback uses
that share's exact UTF-8 identity and clears on refresh, cancellation, a new
operation or loss of the account/item context. Verified retrieval and the
five-minute device-only clipboard expiry remain unchanged. In SE run
`46755492214`, the global status was absent from the visible share rows after
Copy, and its status wait failed. The inline candidate addresses that feedback
placement. Completion within 120 seconds, strict native audits and physical
phone acceptance remain unverified for this integration.

## Internal people and group sharing

Sharing now has a separate People and groups section. Share with people opens a
native form that identifies the account, server, Space and item. Search is an
explicit action and returns only its first page; the form asks users to refine
the query for other matches. A result shows its name, person/group kind, exact
recipient ID and available additional details. Selection does not create a grant.
Create share explicitly requests view/download access for the selected result.

Direct supported grants have a separate Revoke share confirmation. Public links
retain their own Create protected link, Copy link and Revoke link actions. Both
flows block competing work and require a fresh checked list after uncertain
results. Other shares and Space membership can still grant access.

The form uses native scrolling, scalable text and bottom Create/Cancel controls.
Run `46645428400` compiled this integration and passed its 19 hosted
account/controller cases per lane. Native synthetic refusal captures are
available, but strict form audits and live recipient/grant acceptance remain
incomplete. The existing public-link test fixture refuses internal recipient
search before credentials; it is
not a positive internal-sharing server fixture.

## Search columns and sheet controls — 1 December 2026

At `98009d5`, the maximum-text Search capture draws a wrapped filename to the
left of its title column. The result now uses the ordinary Files row pattern:
a compact decorative icon and an expanding text column. Text keeps its full
Dynamic Type range. Phone18 run `46617646643`, tested merge `9777d3e` with the
iOS subtree equal to `26a2c87`, shows the filename and both captions aligned
inside the text column, with no result-row clipping finding. This is scoped
iOS 18.5 phone evidence, not validation across every runtime or screen width.

The same run identifies the query field's remaining sizing error. At maximum
text size, its raw line is 65 points high and its padded frame is 91.667 points,
but the outer background is still 48 points. SwiftUI and scene categories agree
before the audit; the scaled line minimum is 67.667 points. The outer minimum
now includes that scaled line and the existing two 12-point insets, while
retaining the 48-point minimum at smaller sizes. The native navigation title
also visibly truncates Search account. It now reads Search; the account name,
server and account-search field keep the scope visible. Native font scaling,
query submission and strict audits are unchanged. Phone18 run `46630296597`,
tested merge `48ccdfd`, confirms the background now matches the 91.667-point
padded field and Search is fully visible. The query clipping finding and five
Dynamic Type findings remain; these corrections do not establish an audit pass.

The larger field reduces the fixed-header result viewport to 216.333 points,
while the result text column is 236 points high. The actual capture hides part
of Show in folder under the persistent Close panel. Search now places the
existing account/query header and results in one native List. The header keeps
its 16-point padding, with no added row inset or separator. A bounded
maximum-text journey must expose the full title, Space and action above Close,
then return to the unchanged query before the existing strict audit. Close
remains persistent. Current run `46645428400` includes the scrolling List.
The iOS 18.5 phone still fails the full-result visibility check: Show in folder
is partly under Close after the bounded gestures, before the audit can run.
The tablet, iOS 26.5 phone and SE reach and fail the strict maximum Search
audit. The query audit cause remains unresolved. Separate centering/input
experiments are not validation of this primary source.

The query now uses the shorter visible prompt Search, while its TextField title
remains Search this account. The account name and server still identify its
scope. In the isolated iOS 18.5 phone comparison at `86daad7`, run `46722066094`,
the two focused hosted tests and the maximum-text Search journey passed,
including the unchanged strict all-category audit. The native field's intrinsic
width changed from 443 to 263.667 points within its unchanged 346-point width.
Its font, line height, bounds and category samples stayed the same. Earlier
removal of vertical fixed-size changed neither the measurements nor the named
clipping finding. This candidate keeps vertical fixed-size, native typography,
minimums and padding. The comparison supports this small prompt change;
primary native validation remains pending. It does not establish a framework
audit cause or acceptance on other runtimes, widths or themes.

The maximum-text journey also has a separate bounded navigation correction.
At `8c29eda`, the phone made eight 38.7-point drags but left the result action
below the usable viewport, failing full containment before its audit. The
helper now uses half the spare viewport height as its centering cushion,
retaining the 96-point drag cap, eight-drag limit and exact containment checks.
The earlier long-prompt controls at `8b47875` and `fdefee1` used this correction
and exposed the full result with one drag, then failed only the query audit.
The short-prompt comparison also used one drag. This test correction does not
change product layout or weaken the audit. No diagnostic keyboard-wait,
observer or launch-flag changes are imported. The combined primary candidate
still requires native validation.

Run `46725739936` at `91b2af03` passes maximum Search on the iOS 18.5 phone,
but the SE lane fails its strict audit on Show in folder. The SE's centered
capture contains the full query and result above Close; restoring the complete
account/server header then moves the action below Close before the audit.
The maximum-text journey now checks that header first, then jointly reveals
the query and all result labels in the final audited viewport. Both existing
bounded navigation calls, all assertions and the strict all-category audit
remain. Invalid geometry fails navigation. Run `46755492214` verifies that the
query and all result labels fit on SE. The strict audit finds one contrast
failure on the account name. The capture shows that name blurred behind the
Search bar as the list scrolls.

With the hard top scroll edge, run `46856758720` passed maximum-text Search on
iOS 26.5. The SE retry showed the complete query and result and still found
contrast on the account name as it scrolled behind the navigation bar. On
iOS 26 and later the Search sheet
now hides the top edge effect and requests a visible system-background color
for the native bar. The account header still scrolls with the query and results.
Older SDK and iOS 18 combinations use the system default.
Check that the Search title stays legible and the account remains reachable on
the SE at maximum text size. Strict ordinary and maximum-text audits remain
part of validation. [Apple’s scroll-edge documentation](https://developer.apple.com/documentation/swiftui/scrolledgeeffectstyle)

Close controls in Search, Favorites, Recents and Sharing now use native opaque
neutral fills with inverse system text colors. Prior captures measured strong
text contrast, but only 1.52:1 between the gray control surface and its panel.
Current light/dark captures include this style, and strict audits remain
unchanged. Other named contrast and anonymous audit findings still fail;
these captures are not an accessibility acceptance claim.

## Favorites and Sharing contrast — 3 December 2026

The iOS 26.5 phone captures in run `46856758720`, PR head `1132d47` and
tested merge `f8b95a5`, show the Favorites footer at approximately 3.29:1
and the exposed Revoke link text at approximately 3.57:1. Both samples are
from the light appearance. The Favorites footer uses the app's adaptive
muted text color. Revoke link uses adaptive system label colors in the list
and retains its destructive role and explicit confirmation. Review both
appearances and repeat the strict audits on the new source.

The hosted Favorites dark render in that run shows the loading state after
its readiness check failed. The hosted render helper now names captures
with failed readiness or drawing checks as incomplete and retains them for
diagnosis. The existing assertions still fail if loading or drawing fails.

The same run's `light-files-synthetic` and `dark-settings-synthetic` captures
on iOS 26.5 were compared with the tracked Android file-browser and dark
Settings renders in the `1132d47` tree. Both platforms use teal folder icons,
a clear filename and metadata hierarchy, and grouped dark Settings surfaces.
iOS puts current-folder search under the Personal title and account search in
the toolbar. Its tab bar gives Files, Offline, Transfers and Settings distinct
destinations. Android uses a compact search header, row overflow controls and
a floating Add button. iOS uses the platform toolbar, navigation stack and
item context actions. The Android dark Settings render covers more settings;
the iOS comparison covers the implemented account and appearance sections.
Compact SE and physical VoiceOver review remain pending.

### App Lock integration scope

The integrated lock surface uses the existing native Unlock, Retry and recovery
presentation, with an opaque per-scene privacy cover while protected content is
unavailable or its old native graph is retiring. Device authentication permits
system passcode fallback. Settings lets the user choose whether to enable App
Lock and select the delay after leaving Raiun. Saving requires authentication
from the active scene that opened Settings. Native multiple-scene, privacy,
VoiceOver and physical authentication checks remain pending for the combined
source.

Enabled Files use in-root expandable Actions with a compact primary/list sibling
and a separate grid footer. They retain all PR99 choices and the focused10pt list
insets that kept captions clear of the compact native tab bar. Ordinary disabled
mode uses the Actions sheet and keeps the long-press context menu. No font scaling,
strict audit, action assertion or time allowance is changed. The focused source's
five SE journeys passed; combined native layout/accessibility remains pending.

## Encrypted Space unlock

The password form starts with a scalable **Unlock [Space name]** heading
above the native secure field. An empty password disables **Unlock**.
**Back to Spaces** returns to the available encrypted Spaces. The form
shows rejected password or proof feedback above **Unlock**.

The Android 1.7.0 Vault unlock snapshot is the hierarchy reference. The
iOS form uses the native grouped layout and sheet controls. The iOS 26.5
hosted captures in [run 48093596470](https://github.com/phillip9933/raiun/actions/runs/48093596470)
show the heading and Back action at maximum Dynamic Type. The default active
password prompt had low contrast in light and dark. The form now uses the
Raiun secondary text color for that prompt. A new capture must confirm the
result. Keyboard, VoiceOver, sheet lifecycle and live unlock acceptance
remain pending.

## Remove a project Space grant

Space members offers a confirmed removal for a verified direct Viewer or Editor
grant when the server permits it. The review names the member, project and account.
Raiun checks the grant again before sending one removal and refreshes the list
before showing success. A member may retain access through another grant.
After an uncertain response, refresh the list before trying again. Native and
live-server validation are pending.

## Encrypted Markdown preview

An unlocked vault can preview `.md` and `.markdown` files in memory. The vault
checks the encrypted version and authenticates the whole file before supplying
the text. Markdown uses the existing renderer in pages of up to 16 KiB with links and images
disabled. Formatting may differ across page boundaries. Preview access follows the vault's existing admission and scene lifecycle.
Native and physical acceptance are pending.

In a vault, keep an eligible text or Markdown file offline. Open its
file actions and choose **Edit saved text**. Longer sources open in pages
of about 32 KiB within the 256 KiB offline editor limit. Use the page buttons to move
through the source. Markdown formatting, undo and selection work on the current page. Use **Done** above the source field to dismiss the keyboard.
**Save encrypted draft** keeps all pages on this device, with the original
UTF-8 bytes outside the edited text. Markdown preview uses the whole document
and renders one page at a time. A draft can reopen after removing its offline
copy if the current listing still identifies the file. **Save to vault** asks
for confirmation before replacing the exact reviewed version. A changed cloud
version or an uncertain save leaves the draft available.

If you have unsaved edits, choose **Back to folder**. Select **Save encrypted
draft** to keep your changes on this device and return to the folder.
If the local save fails, the editor stays open. **Discard unsaved edits**
keeps the last saved draft. **Cancel** returns to the editor. To remove
the saved draft, use **More editor actions** after you save or discard
your unsaved edits. Locking Raiun or leaving the active scene clears
unsaved edits.

In an unlocked online vault, use **+** for **New folder** or **Upload file**.
Hold a file or folder to move or rename it. Choose the destination, review
the unique name and confirm. If another person is editing, wait until they
finish. Hold a supported file and choose **Save to Files** to export a
permanent unencrypted copy. Use **Check interrupted uploads** after a lost
reply. Verification downloads the full encrypted copy.

In a nested vault folder, open **Camera backup review**. Choose **Use Photos**
and confirm the source change. The saved date shows when coverage starts.
Full Photos access is required. **Review new camera files** lists up to eight
originals, including the video part of a Live Photo. Check the page before
choosing **Back up this page with unique names**. You can instead approve
**Back up while open** for this review. Choose **Stop automatic backup**,
return to the folder or lock the vault to stop. **Finish manual uploads in
the background** lets a current encrypted upload finish briefly with App Lock off.

Turn on **Back up on vault unlock** to use the same source and destination
on later visits. Checks start when you leave setup or unlock the vault online.
Keep the vault open for checks every 15 minutes. The status row shows progress
and **Pause until next unlock**. Open **Camera backup review** to turn the
setting off. New files use unique encrypted names. Mobile data may be used.
With App Lock off, an upload already in progress can finish briefly after
you leave the app. Reopen the vault to check interrupted uploads.

Use **Choose folder
in Files** for a dedicated source or select a saved folder from Backup & sync.
Choosing a folder leaves the previous setup unchanged until you select **Save
camera review setup** and confirm any replacement. A dedicated source needs
no ordinary backup. Review direct photos and videos modified after setup. Raiun compares the source twice and shows only stable files
with free encrypted names. Use **Next page** to review additional files in
groups of 16. The saved cutoff survives relaunches and edits to unrelated
backups for new setups. Moving or replacing the selected Files folder, changing
its grant, or changing the vault destination requires explicit replacement.
Older setups keep their original revision check until replaced.
Review alone does not submit uploads. Native layout and accessibility checks
are pending.

Use **Keep folder offline** or **Keep this vault offline** to save a bounded
encrypted snapshot. Confirm inclusion of all descendants and hidden files.
**Browse saved snapshot** shows saved versions after online unlock. Separately
choose **Allow offline unlock** to open one snapshot per sign-in from
**Settings → Offline vault snapshot** with the vault password and an active
account. You can save text and Markdown changes as encrypted drafts. JPEG, HEIC, PNG, WebP and PDF files up to 32 MiB each can use individual downloads or
**Save snapshot** within its 512 MiB ciphertext budget. Replacing or removing the snapshot revokes
offline approval and leaves individual downloads and drafts separate.
Offline access cannot detect unseen password or revocation changes. A pending
automatic folder creation shows a warning and requires checking both folders,
turning off automation, comparing and explicitly enabling it again.

## Raiun 2 and Storm teal

Raiun uses the balanced R, cloud and lightning mark adopted for Android.
The in-app crest follows Android's rendered vector geometry and uses the
same teal roles in light and dark. The teal controls, off-white light
canvas and deep navy dark canvas carry through Welcome, Files and
Transfers. File row dividers are quiet and visible by default. Users can
turn them off in Settings under Appearance. The same section opens File
list display. By default, Files shows sizes, modification dates and
extensions, and hides names that start with a dot. The switches apply to
folder browsing on this device. Size and date appear in the list layout.
The grid uses the same name and visibility settings. Search and file
actions use the full name. Native visual and accessibility checks for
these controls are pending.

Use File type or Date modified to filter the ordinary files in the current
folder. The choices use the file type and modification time from the
server's directory response. Choose an image, video, audio, or PDF type,
or select the past 7 or 30 days. Both choices apply when set. Selecting
Any clears that choice. While you search by name, Files suspends the
filters. Clearing the query restores them for the same folder view.
Folders and vaults do not appear when a filter is active. Native checks
are pending.

While the selected account has active transfers, Files reserves space
for a neutral status summary. It shows a percentage and progress bar when
progress for a single transfer is available. Tap the summary to expand or
collapse it. Open Transfers selects the existing Transfers destination.
The Files summary uses generic activity labels. Native checks for the
expanded view are pending.

The iPhone uses native buttons in a bottom dock and keeps native sheets, SF
typography and Dynamic Type. The compact Files screen keeps its title on one
line in the toolbar. iPad keeps its native sidebar. Account identities and
the protected editor, vault and transfer behavior follow their access rules.
Compare native light and dark captures and compact and large text before
calling the new theme complete. The launcher adapts Android's Storm
foreground and background to the iOS square asset. The cloud and
lightning cutouts remain legible at iPhone launcher sizes. Check the
native Home Screen icon on device after installing the build.

The iOS crest and launcher use the same single-outline Storm path as Android.
The launcher matches the visible mark size in Android 2.0.0-beta.4.
Android insets the mark by 22% in a 108 dp layer viewed through a
72 dp mask. The iOS asset uses the resulting 84% scale, centered on its square canvas.
The in-app light and dark crests retain their existing proportions. Run
`python3 apps/ios/scripts/generate_app_icon.py --check` from the repository
root to compare all three assets. Reproduce the recorded export with
`rsvg-convert` 2.63.4 and Cairo 1.18.6.
[Canonical outline](../scripts/storm-crest.svg)

### Appearance and bottom navigation

Open **Menu**, **Settings**, then **Appearance**. Appearance contains the
theme, the iOS language link and file list display options. The file list
display page contains the divider switch. On an iPhone, **Bottom navigation**
shows pinned items first and available items below. Drag a pinned item's
handle to reorder the dock. The same rows have VoiceOver move actions.
Select **Save** to apply the draft or **Cancel** to retain the previous dock.

Choose three to five of Recents, Favorites, Personal, Shares, Spaces, Offline
and Transfers. The default dock has the first five. Unpinned items and
Settings stay in **Menu**. **Shares** opens Received, Outgoing shares and
Public links. The outgoing and link lists show the metadata the current
server returns. To change a share, open the file or folder that has the share.
**Dock appearance**
offers **Opaque**, **Clear** and **Blurred**. Reduce Transparency uses an
opaque surface. At accessibility text sizes, dock icons keep their spoken
labels. Native compact, accessibility and physical checks are pending.

### Edit saved backup exclusions

A saved folder backup offers **Edit exclusions**. The native form keeps the
profile name, Space and folder visible. Save validates the existing bounded
pattern grammar and preserves the source grant, destination and other settings.
Cancel discards the edit. A changed account, settings revision or active backup
blocks saving. A successful edit clears the old file review and requires a new
review before upload. Native layout, accessibility and device checks are pending.

### Files toolbar actions

**View and history** and **Add** show one scrollable group of native actions in
the Files content area. Choose **Close** to return to the same folder position.
Each action closes the group before it
opens another view. Account, folder, access or activation changes clear the
group. The same permission and recovery checks still apply. Native validation,
large-text captures and accessibility acceptance remain pending.


### Selection and protected changes

For ordinary files, show the account, source, selected names and destination before a bulk operation. Label the final command with its effect. Keep Stop visible during work. Distinguish completed, skipped, unconfirmed and unstarted items. Show a separate Files location picker and a warning about external copies before export.

In an unlocked vault, **Move to Raiun Trash** explains how to recover the item. Avoid permanent deletion controls. Keep **Remove download** in the saved-copy actions. Larger documents use **Edit text online**. Explain the need to save before leaving the app and label Markdown preview with its current-page scope.

### Recovery during editing and transfers

Keep the latest save result visible above the keyboard. Pause a pending autosave while the user decides whether to keep or discard edits. If the note editor stops responding, explain which copy Retry can reopen and whether it includes the latest changes. Distinguish keeping a recovery copy from saving the current document.

Keep the filename and destination readable through confirmation and any uncertain result. If Raiun cannot queue a share, keep the inbox available and announce the failure to VoiceOver. When cleanup needs attention, name the action and where to find it. Keep Stop reachable while a comparison or transfer is running and give it time to report what finished before leaving that operation.
