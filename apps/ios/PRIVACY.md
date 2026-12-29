# Raiun iOS privacy

This describes the iOS candidate source. The app is in development. Its distribution disclosures and signed archive have not been validated.

Raiun connects to the OpenCloud server you select. That server receives sign-in requests, file requests and the changes you make. Its administrator and identity provider control their own data practices. Raiun has no developer-operated file service, advertising, analytics or telemetry endpoint.

Account names and server addresses stay in the app's protected local storage. App passwords and bound browser authorization sessions stay in separate services in this device's Keychain, accessible only while unlocked and not synchronized to other devices. Browser sign-in uses the system browser authentication session; the selected server and identity provider receive its requests. Ordinary files you save offline stay in the app's protected storage and are excluded from device backup. These are ordinary file copies, not encrypted vault files. Removing an offline copy does not delete the server file.

**Transfer diagnostics** shows the start time, direction and status of up to 100 recent transfers for the selected account. It reads the protected transfer history without creating a separate log or sending a report. Clearing finished entries in Transfers removes them from this view.

When the selected server supplies an authenticated profile, Raiun keeps the user ID and any display name in protected local storage. It uses the verified ID to confirm that a later browser sign-in belongs to the same saved account. The app also remembers the selected account in protected storage for the next launch.

One-way backup stores your folder permission and selected settings in protected local storage. If you choose **New files only**, Raiun records hashes of existing relative file paths or Photos identifiers on this device. Camera backup needs full Photos access to set and use that starting point. **Skip identical files** may download a temporary copy of the existing cloud file and read the local original twice to compare contents. Backed-up originals can include location metadata. Removing the profile or saved camera settings clears the corresponding starting point.

Scheduled checks and automatic uploads are separate choices. The app keeps a
deadline and, for scheduled Photos checks, a hash marking its progress. Checks
need full Photos access. With upload enabled, Raiun can send originals while an
authorized session is open or during an eligible iOS background refresh. A unique
suffix is added to new cloud names. A protected record helps prevent duplicate
uploads after interruption. Turn off both scheduled checks and
automatic uploads to stop new checks. The record stays until account removal. If you enable **Create missing backup
folders**, scheduled uploads can also create date folders and subfolders in
your chosen destination. Raiun keeps protected hashes of those paths and folder
identities until account removal to avoid repeating an unconfirmed request.

For selected cloud reads, a client identity can be held in memory and presented
to the selected server. This includes file browsing, Search, server thumbnails,
Gallery access checks and offline downloads. Choosing a client identity does not
apply it to browser sign-in, uploads or vault requests.

Two-way sync remembers access to the folder you select in Files. Protected local storage holds the cloud folder, folder name, hashes of the local folder identity and path prefixes, and a history of filenames, content hashes and server versions. Comparing folders reads filenames, metadata and eligible device files. Manual copies require confirmation. If you enable automatic downloads, Raiun can copy new cloud files while active and unlocked on an unmetered connection. With **Allow background sync**, iOS can also wake the current signed-in session to run the same checks when the device is unlocked and App Lock is off. This option starts off. It does not authorize new cloud files or deletion. If you also enable Sync edits, Raiun can upload stable device changes to previously synced files and save cloud edits as separate files beside unchanged device originals. Checks retain temporary fingerprints of device files in memory. Protected sync history records consent and pending edits so interrupted writes require review. If you enable Include matching subfolders, these checks can also read eligible files and folder identities in matching subfolders on both sides. The optional charging restriction checks the battery state during a scheduled pass. Removing the pair clears its saved history and permission record. Copies already in either folder remain there.

For cloud videos without a server thumbnail, Raiun can request up to 2 MiB of the video in memory on an unmetered connection to generate a poster. Those requests can cover all of a small clip. They do not save a video to Offline.

Favorites keeps a protected, backup-excluded local copy of resource locations for the selected account. Recents keeps up to 100 local preview-presentation entries per account, including file names, remote locations and opening times. These records contain no credentials or local file paths. Removing an entry from Recents does not remove the file.

Removing an account cancels and awaits its pending work, then removes its credentials, offline files, staged uploads, recorded picker copies, temporary previews, Favorites cache, Recents and local transfer history. Interrupted removal is completed through a recovery journal. A server operation already accepted by the server cannot be undone by removing the local account. The current app does not delete your server account.

QuickLook previews saved files on the device. Choosing Preview for an ordinary online file downloads a separate temporary copy, up to 100 MiB, with protected and backup-excluded storage. It does not save the file Offline. The app removes that copy after the viewer finishes dismissal. Failed cleanup remains retryable, and startup/account-removal recovery handles interrupted copies. If you choose a system sharing or file-opening action, the selected destination can receive a copy. The app cannot recall copies exported to another app or service.

The appearance preference uses this app's UserDefaults. The privacy manifest declares reason `CA92.1` for that use. No tracking is performed. Private local-file validation inspects metadata including type, size, link count and modification/change timestamps to detect a changed source. The manifest declares `C617.1` for metadata access within the app container. This follows [Apple’s required-reason API definitions](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype). Metadata is not used for tracking. Check the complete archive's required-reason API report before distribution, including dependencies and any later features.

Browser authorization and token persistence are connected in source and synthetic native session tests pass; live server/device acceptance is pending. The upload transport operates on caller-owned private immutable staging and does not delete the source or automatically retry. The native picker requests a copy. Raiun accepts private temporary or Inbox copies, records their identity for cleanup, and prepares an opaque account-scoped protected staging file. It removes these owned temporary copies after use or cancellation, leaving the provider original intact. Failed local cleanup remains retryable; interrupted transfers do not automatically resume. This integration awaits native and physical provider acceptance. Update these disclosures as background transfers, photo backup, scanning or Files integration are implemented.

Report a security problem through the repository's [security policy](../../SECURITY.md). Review the [platform and distribution gates](docs/PLATFORM-SUPPORT.md) before preparing a release.

Public-link drafts keep the password in memory for the confirmed operation and discard form input on close. The sharing list does not retain public URLs. Copy link retrieves and checks a fresh URL, then writes it only after the explicit action. The clipboard item is local to this device and expires after five minutes. The app does not open or fetch a public URL with account credentials.


**Send draft** includes the name and current contents of an ordinary document,
including unsaved edits. Confirming **Create encrypted copy** stores an
encrypted file with a random name in Personal. The server sees the size,
location and timing. The code stays separate and can be used again. Anyone
with the code, encrypted file and account binding information can open the
copy. Keep the code private. Raiun clears the displayed code when you close
the sheet or leave the app. An interrupted transfer can leave a file in
Personal without a recoverable code. Remove the file from Personal when
finished. Imported drafts remain on receiving devices.

Encrypted text editing keeps a draft only after you choose to save it.
Drafts contain vault-encrypted content and protected file and version
information on this device. Closing or locking the vault clears the active
editor. A confirmed save can replace the file in the same vault after
the app checks the current version. The camera backup review reads file
names, sizes and dates from the selected Files folder. Reviewing alone
does not send originals. Removing an account removes its encrypted drafts and saved copies.

Encrypted folder snapshots include hidden descendants only after confirmation.
Raiun stores authenticated encrypted content and opaque paths in private,
backup-excluded account storage. By default, browsing requires an online vault unlock.
Individual downloads and drafts remain separate. Removing a snapshot does not
delete the cloud files.

Saving a vault camera review setup keeps a destination fingerprint and
activation date in protected account storage. A folder chosen directly
from Files also stores its name and permission bookmark in the encrypted
setup. Choosing an existing backup stores a reference to that profile.
Forgetting the setup removes the dedicated permission record and leaves
ordinary backups and media unchanged.
If you choose Photos as the encrypted backup source, Raiun needs full Photos
access. It checks visible photos and videos taken after setup and saves a
hashed position in the list on this device. It reads local originals only.
To encrypt a file, Raiun opens a protected temporary file and removes its name
before writing any photo or video data. It closes the original before upload.
Originals can include location data. A Live Photo has separate image and video
files. The server receives encrypted names and contents and can see file sizes.
For a Files source, review reads folder metadata and checks vault names.
You can approve a single page or choose **Back up while open** to check every
15 minutes until you leave the review. **Finish manual uploads in the background**
is a separate choice for that review.

**Back up on vault unlock** is off by default. Turning it on saves approval
and fingerprints of the destination folders in your encrypted setup on this
device. Raiun checks after you leave the review, each time you unlock this
vault online and every 15 minutes while it stays open in the foreground.
Uploads can use mobile data. New names include a random suffix inside the
encryption. Pause stops this run. Turn off the switch to stop future runs.

Leaving the vault or losing access stops new work. With App Lock off and
protected data available, a manual upload with continuation enabled or a
scheduled upload can finish sending one encrypted file already in progress
for up to 20 seconds after you leave the app. Reopen the vault to verify
the result. Raiun keeps protected records of attempts to avoid repeating
an uncertain upload. Neither choice saves a vault key for unattended use.

**Upload file** keeps an encrypted copy in private storage for your review.
If an upload stops after submission, verification reads the encrypted file
back from the server. **Save to Files** can keep part of an encrypted
download on this device to resume later. It writes an unencrypted copy
to the folder you choose. The provider may sync it elsewhere. Other apps
and people with access to that folder can read it. Locking Raiun or
removing your account cannot recall an exported copy.

**Copy to cloud folder** sends a separate unencrypted file to the ordinary folder you confirm. People with access to that folder can read it. **Copy from cloud folder** prepares an encrypted copy on this device for your review. The original stays in its existing location in both cases.

When you open a local OpenCloud note from Files, Raiun uses the file permission that iOS provides. Saving creates a copy. The original file stays unchanged. Saved item shortcuts use a random code to look up a saved location on this device. If you choose **Copy shortcut code**, the code goes to the local clipboard. Removing the saved item invalidates its code.

If your server does not provide an app identifier and you leave the optional client ID blank, Raiun can ask the identity provider to register the app. That request describes the app and its sign-in callback. It does not include your password or files.

**Local address on Wi-Fi** is optional. You can use it with a client certificate for supported reads. In this mode file changes are disabled. During setup, iOS may ask for
precise location access while using the app and for local network access.
Raiun reads the Wi-Fi name to check for a match during setup and before
routing supported file requests. It does not request your coordinates or
send the Wi-Fi name to the server. The chosen network and local address
stay in memory for the current sign-in. The server certificate must still
match the usual HTTPS name. Without a network match, new requests use the
usual server address. The separate **Use local address for file changes**
switch starts off and lasts only for this route and sign-in. It covers Files
picker uploads, ordinary folder creation, rename, copy, move and single-file
deletion. Raiun never retries an uncertain change on another connection.
Sign-in, vaults, sync and backups keep their own connection settings.

A vault scan uses the system document camera. Raiun encodes the pages in memory
and stages only encrypted data for upload. Copying within a vault preserves the
encrypted bytes. The server can tell that the original and copy match and sees
their locations, sizes and transfer times.

**Restore with a unique name** asks the server to move a deleted file to its
original folder with the confirmed new name. This operation reads metadata and
does not download the file contents.

Automatic device-folder creation, when separately enabled, can create empty
local folders. It does not create cloud folders.

Offline unlock is a separate opt-in for one snapshot generation per sign-in.
The device-only Keychain approval contains a sealed vault proof. It contains
no password or vault decryption key. The offline vault route makes no DAV requests. It can save local encrypted drafts. It cannot
detect password changes or revocations that occurred while offline. Replacing
or removing the snapshot revokes approval. Normal startup can still refresh
the account.

Opening **OpenCloud apps** or checking a supported file for web apps reads the selected server’s public app configuration. Raiun may also check the Document Workflow service status. These checks send no account credentials or file contents. Opening an app or a file in the browser uses the browser’s session. The browser receives the destination address, which can include a private file identifier. A web editor may send drawings to another service. **Preview drawing** requests an image from the selected server with your account. Saving a scan to your workflow Inbox allows that server to process it under its configured rules.

If you choose Document Workflow folders, Raiun keeps their locations and identifiers for that account in the device Keychain. Removing the account clears those choices. Raiun uses your signed-in connection to check the folders and send scans you approve.

Choosing **Processing & review** and then **Connect** lets Document Workflow use your active OpenCloud sign-in at the same server. It selects the Inbox Space on the server. Existing processing and backup rules can resume, including any external services configured in Workflow. These rules can keep running after you close Raiun.

The review screen reads file names, extracted text, suggestions and possible duplicates into memory. Raiun sends the document identifier and your chosen action to Workflow. Approval also sends the filing plan and a check that ties it to the document you reviewed. The server records decisions and may retain processing history. Raiun keeps no separate on-device review history.

Opening server Notes in Raiun uses your account to read the list of note titles, categories and favorites from your selected server. Opening a note requests its text. Saving sends a new title, category and Markdown text to that server. Raiun reads the new note back to check the save. These edits stay in memory during your session and are separate from offline file drafts. Save before switching apps or locking your phone.

**Preview in Raiun** reads the selected file from your server into memory when you choose **Load preview**. Raiun displays archive names and sizes, form questions or a simplified drawing. Previewing alone does not extract files, submit answers or fetch linked content.

**Save a copy** reads the archive again and writes one selected file outside Raiun. The destination you choose may sync that file to another service. The Files provider may briefly hold a temporary file while Raiun saves the copy. Raiun cannot revoke access to an exported copy.

**Answer a form** uses a public link you paste from your account’s server. Opening the link sends its token to that server. Raiun sends your answers only after you review them and select **Send response**. This request uses no account credentials. The form owner can read your answers, and the server can see connection information such as your IP address. Avoid including identifying details if you want to remain anonymous. Answers are kept in memory for this session and cleared on exit.

## Selected files and encrypted locations

**Save copies to Files** downloads the ordinary files you select and saves
them in the folder you confirm. The destination may be another cloud service.
Its copies remain outside Raiun’s lock and account removal.

**Restore version** reads the selected historical contents into protected
temporary storage. If you confirm replacement, Raiun can send those contents
back to the server as the current version.

The server can read the vault root name, Space details and membership.
Keep passwords out of those fields. Vault creation sends an encrypted
integrity proof. Share the password separately with people you trust.
**Move to Raiun Trash** keeps the item encrypted in the same vault.
Anyone who can unlock the vault and access that folder can recover it.
The app does not automatically empty this folder.

Larger online text edits can be saved as separate encrypted drafts on
this device. Reopen the vault online to continue. Save before leaving
the editor, as unsaved changes can disappear when the app locks.
