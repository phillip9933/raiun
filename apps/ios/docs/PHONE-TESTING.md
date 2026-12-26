# iPhone test candidates

The second-generation iPhone SE running iOS 27.2.1 runs the USB development
build at `a0c372c2` (`app.raiun.ios`, version `0.1.0`, build `1`). An
in-place install returned to Files with the Raiun wordmark and all five
dock tabs. A leading-edge swipe opened the drawer and a leftward swipe
closed it. The toolbar tap did not open the drawer in the physical smoke
test. The app showed a saved sign-in problem.
[Verified arm64 archive](https://github.com/phillip9933/raiun/actions/runs/48719723218)
· [Exact SE simulator results](https://github.com/phillip9933/raiun/actions/runs/48719723238)

All 12 selected native tests on the same source passed on the iOS 26.5 SE
simulator, including the compact file actions, Details and strict Files
accessibility audit. The native hamburger button follow-up at `e9a9fd61`
has a separate iOS 27.2 check.
[Menu simulator follow-up](https://github.com/phillip9933/raiun/actions/runs/48727069351)

The preceding USB build at `9c76e64e` used the same bundle, version and build
number. After an in-place upgrade it launched Files with Recents, Favorites, Personal, Shares,
and Spaces visible. The left-edge drawer opened Settings, Appearance, and
Bottom navigation. Entering reorder mode retained all five pinned rows.
All seven destinations fit on the standard portrait screen, with 52 points
between row centers. Cancel returned to Files with saved preferences untouched.
A separate check moved the first tab down, saved, and verified the new order
on the Files dock. It then restored and verified the original order. Raiun
showed a saved sign-in problem. Authenticated file access, native drag, and
retaining changes across a physical relaunch still need phone acceptance.
[Verified arm64 archive](https://github.com/phillip9933/raiun/actions/runs/48703744466)

The iOS 26.5 SE simulator on the same source passed pin toggles and cancel,
inline dock reorder with save and persistence after relaunch, restoration of the
default order, and opening Folder & camera backup from Settings. These paths
still need a fresh run on the currently installed build.
[Exact SE simulator results](https://github.com/phillip9933/raiun/actions/runs/48703744639)

On the preceding `69c9d120`, Files showed all five destinations. A swipe
from the left opened the drawer, then Settings and Appearance opened. The
screen showed English and the check returned to Files without saving changes.
Raiun reported a saved sign-in problem, so authenticated file access still
needs acceptance on the phone.
[Previous arm64 archive](https://github.com/phillip9933/raiun/actions/runs/48687197107)

On `33e2de35`, Move down moved Personal below Favorites and Recents in the
Bottom navigation draft.
After Cancel, reopening the screen showed the original order. Closing Settings
returned to Personal.
[Navigation archive](https://github.com/phillip9933/raiun/actions/runs/48679062697)

The preceding `35b92885` build launched to Files with the five pinned tabs.
The left-edge drawer opened Settings. Appearance showed English and all four
choices for Dock, Top bar, and Menu. Bottom navigation showed five active
switches alongside their reorder handles. The phone check used the move menu
to verify the reorder draft in `33e2de35`. The physical Save check followed
on `9c76e64e`. Native dragging still needs phone acceptance.
[Appearance archive](https://github.com/phillip9933/raiun/actions/runs/48675038979)

On the earlier `6008ecc1`, **Add account** opened the prefilled connection
form. **Cancel** returned to Personal. The smoke check did not submit
sign-in or change the saved account.
[Connection form build](https://github.com/phillip9933/raiun/actions/runs/48659703901)

The earlier build at `39dec090` opened Dock, Top bar, and Menu appearance.
Each showed Opaque, Clear, Blurred, and Glass. Closing Settings returned to
Personal with the saved choices intact. Build `8661285b` introduced
individual backup exclusion rows. Build `39dec090` added Android's date-folder
presets. The current build also allows changing the pattern later. Editing
a live backup profile still needs acceptance.
[Appearance archive](https://github.com/phillip9933/raiun/actions/runs/48654204675)

The preceding build at `4a47e2be` opened Offline's storage summary and the
empty Pinned folders screen. A real saved-copy refresh and pin or unpin with
live data still need acceptance.
[Offline folder-pin build](https://github.com/phillip9933/raiun/actions/runs/48650684522)

The earlier build at `89c0fb34` verified the leading-edge drawer, Settings,
Appearance and all seven navigation choices. Cancel returned from reorder
mode to Appearance without saving changes.
[Appearance build](https://github.com/phillip9933/raiun/actions/runs/48645975708)

The phone displayed a saved sign-in problem. **Add account** on the installed
build opened the recovery form with the expected server prefilled. The smoke
check canceled from that form and returned to Files. To test cloud access,
open **Add account** and choose **Sign in with browser**.
After sign-in, confirm that Raiun reopens and lists the expected Personal and
shared Spaces. Live contents and device editing still need acceptance.

The USB build contains the main app. TestFlight distribution and cross-app
Files integration have separate signing and verification steps. The iOS 27.2
Simulator lane uses a third-generation SE. See [PARITY.md](PARITY.md) for the
native and physical checks on each candidate.

## Signing readiness — 1 December 2026

Read-only account checks found no Raiun entry in the visible App Store Connect
app list and no repository or environment secrets on GitHub's Actions settings
page. No credentials were read or created and no account settings changed.
The provisional identity was `app.raiun.ios`, version `0.1.0`, build `1`.
At that point the Apple team, app registration and encryption-compliance
answers needed confirmation. Development signing has since been used on the
paired iPhone.

## Current launch candidate

The existing internal TestFlight build is 0.1.0 (2). The 2.0.0 source
uses the same app and Share extension identities. The unsigned validation
lane uses the source build number. Check the cloud build number and verify
both signed bundles, the shared group and Wi-Fi capability before testing.
An earlier build cannot validate the new backup and sync behavior.

Use a separate manually triggered distribution workflow for a reviewed commit,
with protected signing access and an ephemeral macOS runner. Keep PR validation
unsigned. The current unsigned archive inspector intentionally rejects signing;
retain it and add separate signed-export checks when distribution is authorized.
Use an increasing build number for each later uploaded candidate. Select the
intended internal testers separately from public App Store publication.

## Prepare the candidate

- Complete the native test matrix and inspect the Release archive. Keep failed
  or skipped checks visible in the handoff; an unsigned archive cannot be installed.
- Verify development signing for the enrolled iPhone before installing a USB
  candidate. Prepare App Store Connect compliance and distribution signing
  separately when a TestFlight upload is authorized.
- For a candidate that embeds the Share extension, verify provisioning for
  both bundle identifiers and their shared App Group before export.
- Use a controlled OpenCloud account with ordinary test files and an empty test
  folder. Keep another test account available for account-isolation checks.
- For browser login, the server's discovered iOS client must accept
  `app.raiun.ios:/oauth`. Follow [AUTHENTICATION.md](AUTHENTICATION.md); do not
  replace another client's callback or change deployment-wide discovery casually.
  App-password login is an alternative only where the server enables it.
- Record the iPhone model, iOS version, app version/build, source revision and
  server version. Verify the installed build came from the intended USB or
  TestFlight candidate.

## First pass

| Check | Expected result |
| --- | --- |
| Launch and sign in | The account and server are clear. Browser cancellation returns safely; successful authorization returns to Raiun and lists the account's Spaces. |
| Browse Personal and another available Space | Names, file sizes, breadcrumbs and navigation match the selected account and folder. Refresh does not move to another location. |
| Filter and sort a test folder | A PDF filter shows only ordinary PDF files. Name search pauses the filter and clearing the query restores it. Sorting by Size changes direction when selected again and keeps folders first. |
| Open a small text file, image and PDF | A primary file tap opens a temporary preview. Closing returns to the same folder. Previewing does not silently save an Offline copy or create a transfer-history entry. |
| Save a small ordinary file for Offline | The completed copy appears under Offline. With networking unavailable, the saved copy opens; an uncached online file does not appear to be available offline. |
| Upload into the empty test folder | Add → Upload file opens a destination confirmation and the system picker. Cancel and reopen work. A completed upload is visible in Raiun and the server web client. An existing name is refused rather than overwritten. |
| Rename, copy and move test items | Cancel leaves the item unchanged. Confirmation shows the intended source and destination; the resulting server state matches the accepted operation. |
| Search, Favorites and Recents | Search submits without a newline or trapped keyboard. Favorites reflect explicit add/remove actions. A successfully presented ordinary preview enters Recents; Show in folder opens its checked current location or reports that it cannot. |
| Cancel a transfer | Transfers reports cancellation or an already-completed outcome honestly. A failed cleanup remains visible and retryable. No provider original is removed. |
| Expand the transfer summary in Files | The card shows known progress, keeps folder actions reachable, and opens the selected account's Transfers screen. |
| Switch between the two test accounts | Files, Offline, transfers, Favorites and Recents remain scoped to the selected account. A delayed response must not replace the other account's screen. |
| Remove one test account | The confirmation identifies the account. Its credentials and local data are removed or cleanup remains explicitly pending. Other accounts and server originals remain available. |

## Interruptions and presentation

Run these with disposable test data after the first pass:

- Start an upload or download, leave the app, then return. Repeat with network
  loss and app termination. For a build with picker upload continuation, leave
  during both preparation and an active upload. Check that preparation does
  not begin an upload in the background, and compare any completion or
  expiration with the server before retrying an uncertain result.
- While a preview is open, switch away and return, lock/unlock the phone, then
  close the preview. Record any blank viewer, stale content or cleanup error.
  Physical protected-storage behavior requires these device observations; the
  Simulator's protection skips do not establish a pass.
- Check light/dark appearance, the largest system text setting and VoiceOver.
  Read every file row by scrolling. Search, Add, sheet Close/Cancel controls and
  error messages must remain reachable; labels must identify their actions.
- Check portrait and landscape, including the keyboard. Compare Raiun's visual
  hierarchy with Android while retaining native iOS navigation and controls.
- Once sharing's native gates pass, use test items for protected-link create,
  explicit copy and revoke. Confirm the outcome in the server web client and
  confirm unrelated shares remain unchanged. Simulator sharing uses an in-memory
  fixture and does not establish this live-server acceptance.

## Feature checks for builds that include them

| Check | Expected result |
| --- | --- |
| Offline refresh and folder pins | In a build that includes them, save a disposable file and update it from the web client. From Offline, refresh the saved copy and verify the new version. Pin and download a small ordinary folder, relaunch, review it from Pinned folders, and refresh after adding a test file on the server. Unpin and confirm its downloaded files still open. |
| Compact text-editor history | In a disposable plain-text file or Markdown draft, type text and try Undo and Redo. In Markdown, apply Bold to a selection, undo, and redo. Check that both the text and selection are restored before saving. |
| App Lock and temporary preview | Enable App Lock with device authentication. Open a file, switch away, and return. The lock screen covers the previous contents and the preview requires fresh admission. |
| Local photo details | Save a disposable ordinary JPEG with known camera metadata offline, then open **Details** for the same revision in Files. Check the dimensions and camera data. Replace the source file in the web client and refresh Files. The previous saved copy’s camera data should disappear from Details until the matching revision is saved. |
| Recents saved copy | Save a disposable ordinary file offline and open it. In Recents, choose **Open saved copy** from its row actions. Close the preview and open the same copy again. Removing it from Offline removes the preview action, while **Show in folder** remains available. |
| Share from Files or Photos | Share one synthetic file to Raiun. Review it in Raiun, choose an ordinary folder and explicitly start upload. Cancelling the review causes no server write. |
| Camera backup with limited access | Save the camera backup settings with a date range and **Unmetered network only** enabled. Reopen Camera backup from the same folder and check that both settings return. From another destination, check the defaults. Allow a small Photos selection with a local photo or video. Review, change the network preference and confirm that a new review is required. Review and confirm backup. Change the Photos selection in system Settings and check that Raiun requires another review. |
| Backup drawer entry | Open **Backup & sync** from the drawer. Check **Camera backup**, saved profiles, **Manage** and **+**. Choose **Two-way sync**. Check the saved pairs and **Add sync**. Ensure no backup actions appear. Return to **Backups**. Confirm that Settings has no duplicate entry. |
| Review a two-way selection | Use disposable folders. Confirm **Save & review** writes no files. Compare nine new files, including an empty file and one with the same name in another folder. Check that selection starts empty. Choose eight and verify the ninth is disabled. Deselect one, choose the ninth and check each path, size and direction. Back out without copying. Confirm only the selected files on a second run. Verify the unselected file stays untouched and a fresh comparison is required. |
| Grouped sync changes | With disposable paired folders, compare new files and a verified device edit. Confirm the selection starts empty. Check exact paths, directions and the cloud replacement warning in **Review**. Change a selected source before **Apply changes** and check that preflight stops the batch. Verify completed receipts after an interruption and compare again. Check the eight-change and 128 MiB limits, including the larger replacement size. |
| Grouped missing folders | In one disposable paired parent, select up to eight missing folders. Review both destination directions. Change a selected source folder before confirmation and check that no folder is created. On a fresh review, create empty folders and confirm that contents wait for another comparison. Inspect an interrupted result before retrying. |
| Gallery refresh and settings | Browse ordinary synthetic folders and open **Photo gallery**. Refresh with a changed listing and check that unverified tiles stay hidden. Change the source and video setting, then use **Done** with the keyboard open on a compact phone. Switch sign-ins and check that each retains its own preferences. |
| Vault editor and camera review | Edit a synthetic paged Markdown file and check preview, save and back navigation. In a dedicated vault folder, review a synthetic Files camera source with equivalent destination names. Check that Raiun refuses the ambiguous inventory and starts no upload. |
| Account and connection controls | Tap the profile icon. Check that **Add account** appears first and the selected card has a filled circle. Cancel removal. Confirm that Settings has no duplicate accounts list and that **Wi-Fi & certificates** opens from Security. |
| Encrypted Spaces | Open **Encrypted Spaces** from Settings and close the inventory. Expect an immediate return to Settings. Confirm that locking the phone still conceals content. |
| Temporary files | Open **Clear temporary copies now**. Cancel. With synthetic copies only, confirm the action and verify that offline files still open.  |
| Foreground folder backup | Confirm a backup into an empty ordinary folder. Stop during a second run and check completed, occupied and stopped entries against actual server files. Relaunch and confirm **Review again** starts a new review. On a disposable profile, replace its destination folder at the same path and check that Raiun asks you to confirm the new folder before writing. |
| Share an ordinary file copy | With App Lock disabled, choose **Share a copy** for a small disposable PDF. Cancel once during preparation and once in the iOS share sheet. Repeat and use a local test destination. Check the filename and contents there, and switch accounts during another preparation to verify the old file cannot reopen. Check the popover on iPad if available. |
| Edit an existing OpenCloud Note | In a disposable ordinary folder, open a small .ocnote file, choose **Edit note**, format a short line, and save on this device. Reopen and confirm the draft. Edit the same note in the web client and refresh Raiun. Verify Raiun shows the updated file before offering to use the older draft. Review and save the intended version once, then reopen in both clients. |
| Save an existing text file as an independent copy | Open a disposable ordinary `.txt` or `.md` file, choose Edit text, change a line, then choose **Save as**. Review the account, Space and folder. Try Cancel, the original name and a different name already in use. Then save with an unused name. Verify the original and its existing local draft. Open the new file and its separate local draft to check the reviewed content. |
| Save an existing note as an independent copy | Open a disposable ordinary `.ocnote`, choose **Edit note**, change a line, and use **Save as**. Confirm the source folder and enter a distinct name. Reopen both server files and check that the original retains its previous text and the copy contains the reviewed edit. Try Cancel, a name matching the original, and a different name already in use. Verify the original and the occupied file after each attempt. |
| Create a project Space | Use a disposable test account with project creation permission. In Files Locations, open View and history and choose **Create Space**. Confirm the account and server, enter a unique synthetic name, and use **Review** and **Create Space**. Confirm exactly one Space appears in Raiun and the server web client. Switch to a separate read-only test account and verify permission denial. |
| Shared with me | From Files, open View and history → **Shared with me**. Open a nested ordinary folder and a small plain-text file. If the folder supports visibility changes, hide it, enable **Show hidden folders**, and unhide it. Confirm the state in OpenCloud and check that a revoked share or previous account cannot reopen from an old list. |
| Edit a direct share | Open Sharing for a synthetic item. Review the current recipient and permissions, then change a supported bit and save. Compare the refreshed row with OpenCloud. Cancel a second edit and confirm that the server keeps the last saved permissions. |
| Change a project Space member’s role | In a disposable project Space, open **Space members** and select an eligible existing member with a distinct label. Review the member and target role, then confirm. Compare the refreshed row with the server. Cancel a second edit and check that the role stays the same. For an interrupted result, refresh before trying another change. |
| Add a project Space member | Use a disposable project with an eligible ordinary user and group. Search the directory, select a recipient and role, then review the project, name and role before confirming. Compare the exact new grant to the server. Cancel one review and verify the list stays the same. Refresh before trying again after an interrupted result. |
| Remove a direct project Space grant | In a disposable project, open **Space members** and select a test group or user with a direct Viewer or Editor grant. Confirm the exact member, project and account, then compare the grant list with the server. First cancel once and check the original grant is still present. After confirmed removal, verify unrelated grants still appear. Refresh before trying again if the result is uncertain. |
| Multi-page JPEG scan | Scan three test pages and review all three filenames. Start the batch with the second name already present. Verify that the first page uploads, the second is shown as occupied, and the third is unsent. Repeat with Stop and check the files and Transfers. |
| Transfer cancellation and clearing | Use two accounts and a filter. Check that Stop and Clear name the account and count hidden items. Clear finished history while a transfer runs. Check that active work, unresolved uploads, a later completion and the other account survive. Stop active work separately and verify its history remains. |
| Search and navigation | Switch from This folder to Account and back with a query. Check Shares selection at large text, Gallery with no Spaces selected and a failed preview after changing folders. |
| Recovery before sending | Use a disposable vault. Interrupt scan preparation before sending and check the pages are recoverable. After a lost upload response, verify the destination without sending a second copy. Navigate Photos forward and back, then interrupt a page load. |
| Backup and sync review | Check candidate paths before backup. Select part of a comparison, interrupt after one copy and check verified and remaining counts. Review automation with maximum text and a long translation. |
| Glass and touch targets | Compare 0%, 50% and 100% blur with one photo in both modes. Check the dock edge, last row and toolbar with VoiceOver and Reduce Transparency. Repeat on iPad. |
| Picker upload name conflict | Pick a file whose destination name already exists. Check the alternate name. Cancel once and confirm neither server file changed. Repeat with **Keep Both** and verify the original file and the contents of the alternate file. Repeat where the alternate already exists. Confirm neither file changes and a third name does not appear unless you explicitly enter another name. |
| Confirmed upload conflicts | For an upload whose final destination check finds an existing file, select **Cancel upload conflicts** and confirm the row stays in history as cancelled. Clear eligible history and check the original server file and any uncertain uploads. |
| Grouped subfolder review | On an isolated test pair, put one new file on the device in one matching child and a different new file in the cloud in a second child. Check the path and direction for each. Cancel and confirm zero writes. Repeat, replace the second source before confirming and check that neither was copied. Compare again, approve and verify both copies and the unchanged originals. |
| Automatic device folders | Turn on matching subfolders alone. A new cloud folder must stay absent on the device. Disable, compare and opt in separately to device folder creation. Check for an empty folder on the first pass and contents only on the next. Interrupt a creation and confirm no automatic retry after an uncertain outcome. |
| Paged encrypted editor | Keep a synthetic UTF-8 Markdown file of about 100 KiB offline. Include non-ASCII text and CRLF line endings. Edit two source pages, reopen the first and verify both edits. Save an encrypted draft, close and reopen it. Re-pin a newer revision and confirm the draft keeps the original base and cannot replace the new version. Try to discard the saved draft while another edit is unsaved. The saved draft should remain available. |
| Vault snapshot | Use a dedicated synthetic vault. Save a nested text file, JPEG and multipage PDF. Attempt a replacement with an unsupported file and confirm the original saved set survives. Confirm hidden media stays hidden with Show hidden files off. |
| Offline vault unlock | Save a snapshot and confirm Settings shows no offline approval. Enable offline unlock in the vault and relaunch disconnected. After startup settles, try the wrong password and then the right one. Verify the saved names and content. Press Back during PDF paging. Check the listing returns. Lock the app, switch accounts, relaunch and disable offline unlock. Verify the snapshot remains available only after online unlock. |
| Disconnected encrypted draft | Save one Markdown document in a folder with an unsupported sibling. Enable offline unlock. Disconnect, restart, unlock and edit two pages. Save the draft, close and reopen. Check the original online before applying. Change the original from another client and save a fresh snapshot. The draft must remain retrievable and must not replace the changed file. |
| Encrypted camera upload | Approve one reviewed page with unique names. Verify a second client can decrypt each copy. Check the original is unchanged. Repeat after lock and a lost response. Do not replay an unresolved upload. |
| Scheduled backup | Start with checks only and confirm no uploads. Enable automatic uploads for a disposable folder and the selected Photos range. Confirm original labels in Transfers and distinct cloud names. Check date folders, missing parents, revoked permissions, App Lock and cancellation. A lost response must not send the same body again. Confirm separately whether iOS delivers a background refresh. |
| Scheduled folders | Start with an existing backup and a missing date folder. Confirm no creation until **Create missing backup folders** is on. Try a nested path for both Photos and Files. Interrupt after creation and before confirmation. Relaunch and toggle the switch. No automatic retry or upload into the uncertain path is allowed. Replace the parent during a later run and check that the upload stops. |
| File connection preferences | On a dedicated test server, enable a client certificate for Files. Verify Space and folder listings, preview, one saved download and refusal of a redirected request. Check cellular restriction and certificate removal on lock and account switch. |
| Deleted files batch | Use a disposable Space with 21 test items. Select the first 20, deselect one, review and cancel. Refresh must clear selection. Verify an item added later is not included in an older review. |
| Encrypted Photos source | In a nested test vault choose **Camera backup review → Use Photos**. Cancel first, then try limited access. Confirm the previous setup is unchanged. Grant full access and confirm setup. Reopen and check the saved date. Capture a photo, a video and a Live Photo. Check that older and hidden assets stay out. Approve a page, then verify the separate files from another compatible client. Check for repeated uploads after relaunch. |
| Photos interruptions | Try nine originals, an iCloud-only item and originals at 512 MiB and one byte over. With enough space, confirm both sizes succeed. Verify paging and skip feedback. Try **Back up while open**. Stop during a read and between Live Photo components. Revoke access, lock or change accounts. Verify no further uploads and no duplicate submission after a lost response. Confirm temporary storage protection and cleanup. |
| Vault changes | Create a folder, rename a file and move a folder inside a disposable vault. Review the unique name and cancel once. Confirm the original ID after moving. Change the source before confirmation and try moving into a descendant. Neither should send a move. A lost reply must not trigger another attempt. |
| Files to vault | Prepare a file, relaunch and check the name before approving. Interrupt immediately after submission. Reopen, verify and check for exactly one upload. Change accounts and check that the old package is inaccessible. |
| Vault to Files | Test both a provider that supports exclusive creation and one that refuses it. Interrupt a large download, reopen and select the same version. Verify the output bytes. Repeat with a changed version, an occupied name, a second window, lock and cancellation. Make sure a failed authentication publishes nothing. |
| Selected Wi-Fi | Check there is no location prompt at launch. During setup try denied, approximate and precise access. Test the chosen network, another network, revocation, an invalid server certificate and a switch during download. Check public HTTPS host, no fallback after local dispatch, clearing on sign-out and default-off routing for file changes. Enable it and check Files picker uploads, new folder, rename, copy, move and single-file delete. Check large-upload throughput while monitoring Wi-Fi rechecks. Interrupt each write after submission. Refresh before retrying and confirm no public replay. |
| Background sync | Check existing pairs stay foreground-only. Opt in, then test a due wake, early wake, charging loss, lock, sign-out, revoked permission and cold launch. Reopen during a read and after a write reservation. Only the uncertain write requires review. Verify no new cloud names, deletes or restores. |
| Camera backup on unlock | Upgrade an older setup and confirm the switch is off. Test Photos and a Files source separately. Enable the switch, close setup and stay at the vault root. Check only new eligible media reaches the saved nested folder. Browse a sibling, pause, unlock again, then disable and reopen. Verify the source and receipts survive. |
| Vault window ownership | In two windows, close the inactive sibling and verify the active vault stays open. Then close the owner, switch apps or lock the phone. Confirm the vault closes. Interrupt an upload during preflight and confirm an unsent item remains eligible. |
| Camera approval boundaries | With disposable media, switch account, open a different vault, unlock offline, revoke access or replace a saved ancestor with a same-name folder. None may start a new upload. Interrupt the reply after submission. Verify the ciphertext without another upload. Test switching from manual continuation to automatic checks. |
| Scheduled backup recovery | With two due sources, interrupt a read, return to the app and check that the other source gets a turn. A file over 8 GiB needs review and must leave later small files eligible. Check a saved wake cannot start work after the account, lock or permission changes. |
| Sync fairness | Let two pairs become due together. Keep browsing busy for a wake, then allow both turns. Expiring a read should leave the next check possible. Interrupt a write after reservation and confirm it requires review instead of replay. |
| Encrypted camera continuation | Start a unique-name upload with the switch off and again with it on. Test App Lock, device lock, normal backgrounding and early expiry. Only the current encrypted transfer may continue briefly. Reopen, verify the interrupted upload and check no duplicate or next file was sent. |
| Encrypted download recovery | On a disposable fixture, interrupt a download. Return a full response to a range request after space runs low. Make room and check the next request still resumes the saved prefix. |
| Larger encrypted snapshot | Save a JPEG and a multipage PDF over 128 KiB separately and in a snapshot exceeding 8 MiB. Check 32 MiB individual media and 512 MiB total ciphertext boundaries. Enable offline unlock and reopen both disconnected. Check memory, closing, and new approval after replacement. Confirm that an oversized replacement preserves the prior snapshot. |
| Dedicated camera source | From a nested vault folder choose a synthetic Files folder without creating an ordinary backup. Cancel, then pick again. Verify that no setup changes before Save. Replace the folder before Save and require another pick. Confirm a fresh selection, reopen, and check the cutoff and name. Forget the setup and verify the folder, test media and ordinary backups remain. |
| Encrypted camera session | Save a Files source. Activate **Back up while open** using disposable files. Confirm original labels, unique encrypted names and a second check after 15 minutes. Stop, lock and leave the review during separate checks. No later pass may start without new approval. |
| Restore to a draft | In Version history choose **Save as local draft** for a text file. Compare bytes, including line endings, and confirm that the server file is unchanged. Change the revision before confirmation and check that recovery is refused. |
| Encrypted Save as | Confirm a new name from a saved online vault draft. Verify both files and the draft remain. Interrupt the response and confirm the same revision cannot be uploaded again. |
| Encrypted camera review | With a saved source and nested vault destination, add 17 synthetic images after activation. Occupy the first 16 names in the vault. Verify that the next page shows the remaining file. Replace it before switching pages and check that stale results are refused. No upload should start. |
| Linked vault text preview | Open a dedicated encrypted Space and a nested encrypted folder, each with a small UTF-8 file. Preview a file, then lock the app or change account. The preview closes and requires a fresh vault unlock. |
| Saved Items | Save an ordinary folder and a file from their Files actions. Open the shelf from Files and from the system shortcut. The folder opens in Files and the file opens in Quick Look. Remove one shortcut and check the other and both server originals. A locked or starting scene requires an explicit retry. |
| Markdown preview | Open a synthetic Markdown file in the editor. Check headings, lists and inline formatting. Swipe across a wide table, then check its wrapped rows at an accessibility text size. Confirm that links and images cannot launch an external action. Switch back to the source and verify that your edits and existing save controls are available. |
| Continue an ordinary draft | Try a pending new draft and edits to disposable existing text, Markdown and OpenCloud notes in Personal and a project Space. In the text editor use **Done** then **More editor actions**. Tap **Send draft**. Cancel before confirmation and verify no package. Confirm once, open the package from the other device, enter the code and check exact pending edits and a separate local draft. Repeat in reverse. Never record the code. Check lock, scene loss and screen capture hide it. Verify the original remains unchanged. |
| Open a saved draft after relaunch | Keep a synthetic Android draft package offline from the Personal root. Relaunch iOS disconnected. In **Offline**, tap the package and enter the code privately. Verify the text and filename, import again and confirm two independent local drafts. Try a wrong code, remove the saved package and switch accounts. None of those actions should create another draft. Reconnect to the original account, review a fresh destination and upload a copy. Check the source and previous drafts are intact. |
| Replace a camera source | After review, replace the selected test folder in Files. A fresh selection must be required. Keep the saved setup until explicitly replaced. Repeat with a temporary interruption and check that retry remains available. No encrypted upload should start. |
| Revoke one active transfer | Use two disposable accounts with App Lock off. Start separate slow transfers. Remove one test account and check that the other transfer can finish. Check the server before retrying an interrupted upload. Keep both original files. |
| Local text drafts | In an ordinary folder, select Add → **New text draft** and let Raiun verify the folder. Disconnect, enter a name and some text, and select **Save on this device**. Relaunch offline, unlock, then reopen the draft from Offline → **Drafts**. Check the exact text and original folder label. Change accounts and confirm the draft is absent there. |
| Publish a Markdown draft | Open an empty ordinary folder and choose Add → **New Markdown draft**. Enter a name, write a heading and a list, and check the local preview. Save on this device, quit and reopen offline, then confirm the source under Offline → **Drafts**. Reconnect, review the original destination, and upload. Check that the server has exactly one matching `.md` file with the same source and that the local draft still opens. Check an occupied name with a synthetic file before retrying. |
| Local OpenCloud note draft | In an ordinary folder, choose Add → **New OpenCloud note draft**. Enter a name and format a checklist, then save on this device. Relaunch offline and reopen the same `.ocnote` through **Drafts**. Edit it again and wait for the recovery indicator. Lock and reopen Raiun. Check the saved revision is unchanged and **Recover edits** restores the later change. Try an oversized paste, check the failure indicator, undo, and verify recovery resumes. |
| Upload a saved note draft | In a disposable ordinary folder, save a note, review its filename and destination, then choose **Upload saved draft**. Confirm the server note opens and the local draft remains available. Repeat with an occupied name and verify the existing server file stays intact. If an interrupted send has an uncertain result, reopen the draft and check the destination before confirming another upload. |
| Unsaved draft and App Lock | Open an existing local draft, make an unsaved edit, and lock Raiun. After unlocking, reopen both the saved text and the separate recovery copy. Edit the saved version in another window and verify that recovering the older edits leaves it intact. Try Close with another unsaved edit, then exercise Cancel, Discard and Save separately. Confirm that the ordinary server folder did not receive a file. |
| Local OpenCloud note | In Offline actions, open a synthetic `.ocnote` from Files. Check formatted text, inert links and image placeholders with networking off. Cancel a later picker attempt. Return from the background after reopening and verify that the previous note is no longer presented. Verify that the source file remains unchanged. |
| Open a server note | Tap an existing synthetic `.ocnote` from Personal files or a project Space. Verify the document opens in the read-only Notes viewer. Replace the test file from the server before reopening from the old listing and check that Raiun refuses the stale selection. |
| Edit and save a local note copy | Open a disposable note, tap **Edit**, and type a change using a composed keyboard input method. Apply a numbered list and a checklist, then verify Undo and Redo. Use **Save a copy** to choose a new name and folder. Verify the final content in the copy and the unchanged original. Repeat with an occupied name, a cancelled folder picker, and an unchanged note. The occupied file stays intact, cancellation preserves the current edits, and unchanged bytes are preserved in a successful copy. |

Record which optional features and entitlements the installed build includes.
Background scheduling and cross-app Files browsing have separate platform and
server requirements.

## Mobile 2.0 follow-up checks

Use a disposable account and synthetic files. These checks are pending.

- In an unlocked vault, scan a multipage PDF larger than 256 KiB. Check the name, reopen it and turn pages. Try a single JPEG. Cancel a scan and return to the same editor. Check that unsaved edits prevent starting a scan. Interrupt an upload after it starts and inspect the folder before trying again.
- Choose **Copy within vault**, browse to a sibling folder, then cancel. Repeat and confirm the new name. Verify both copies open and the original draft is unchanged. Change the original before confirming another copy. No new file should appear.
- Delete a test file and create another file under the original name. In **Deleted files**, choose the deleted file, review the proposed unique name and cancel. Repeat and confirm. Verify both files and refresh the bin. An interrupted response must never cause another automatic restore.
- Enable scheduled checks on a test Photos library with more than 500 items. Verify checks alone send no originals. Grant upload separately and verify that later pages progress across a relaunch. Interrupt a Live Photo pass and revoke Photos access. Check that no new body starts while denied and that completed uploads do not repeat.
- In Search, Gallery and folder downloads, check switching off cellular and changing the client identity mid-read. Verify old requests stop, protected thumbnails disappear when access changes, and a fresh authorized request succeeds.

### Selection, restore and vault checks for the next candidate

Use disposable items in a test account. Keep a separate copy of the originals.

1. Select a file and a folder together. Review Copy, choose a destination with one occupied name, and check the result for each item. Stop a second batch and verify which changes finished. Repeat with Move and Delete on disposable copies. Confirm a folder containing a vault is refused.
2. Choose **Save copies to Files** with two ordinary files. Cancel once, then pick a folder with an existing copy. Check for no replacement and compare saved bytes. Test provider refusal, lock and sign-out.
3. In **Version history**, save a draft first. Restore a different revision, compare the server contents and confirm the draft remains available. Change the original from another client before confirming. Verify that a lost reply never triggers a second write.
4. Create a vault folder and an encrypted project Space. Reopen both in the web client. Check that the project name, description and membership require a current unlock. Grant a test user view access to an encrypted folder and revoke it. Check the recipient cannot reopen it online. Try renaming an encrypted root with protected local records and check that they stay accessible.
5. In an unlocked vault, move a file and a folder to **Raiun Trash**. Verify both from a second client. Choose **Move within vault** to bring them back. Repeat with an existing trash folder, a changed original and an interrupted response.
6. Edit a Markdown file above 256 KiB. Check page boundaries, save an encrypted draft, lock and reopen. Change the server version and confirm Apply refuses it while retaining edits. Recheck a smaller draft offline.

## Report a result

Provide the build number, phone/iOS version, step, expected result and observed
result. Note whether it repeats and whether the server shows the action as
completed. Use synthetic filenames in screenshots. Do not include passwords,
tokens or private sharing URLs. Keep each failure open until a replacement build
and the same check establish the outcome.
