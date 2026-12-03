# First iPhone test candidate

No signed phone build has been delivered yet. This checklist is for a later
candidate after its native build checks and the authorized signing setup.
The planned phone is an iPhone SE running iOS 27; its generation is not yet recorded. CI requests the third-generation SE with iOS 27.2, which does not establish an exact hardware match. Record results against the installed version and build number. See
[PARITY.md](PARITY.md) for implemented features and verified revisions.

## Signing readiness — 1 December 2026

Read-only account checks found no Raiun entry in the visible App Store Connect
app list and no repository or environment secrets on GitHub's Actions settings
page. No credentials were read or created and no account settings changed.
The provisional identity is `app.raiun.ios`, version `0.1.0`, build `1`.
The Apple team, app registration and encryption-compliance answers still need
confirmation. No signed build or TestFlight upload exists.

Use a separate manually triggered distribution workflow for a reviewed commit,
with protected signing access and an ephemeral macOS runner. Keep PR validation
unsigned. The current unsigned archive inspector intentionally rejects signing;
retain it and add separate signed-export checks when distribution is authorized.
Use an increasing build number for each later uploaded candidate. Select the
intended internal testers separately from public App Store publication.

## Prepare the candidate

- Complete the native test matrix and inspect the Release archive. Keep failed
  or skipped checks visible in the handoff; an unsigned archive cannot be installed.
- Register Raiun's approved app identity and configure signing and the intended
  TestFlight delivery. Confirm the archive's encryption-compliance answers.
- Use a controlled OpenCloud account with ordinary test files and an empty test
  folder. Keep another test account available for account-isolation checks.
- For browser login, the server's discovered iOS client must accept
  `app.raiun.ios:/oauth`. Follow [AUTHENTICATION.md](AUTHENTICATION.md); do not
  replace another client's callback or change deployment-wide discovery casually.
  App-password login is an alternative only where the server enables it.
- Record the iPhone model, iOS version, app version/build and server version.
  Confirm installation from the intended TestFlight build before testing.

## First pass

| Check | Expected result |
| --- | --- |
| Launch and sign in | The account and server are clear. Browser cancellation returns safely; successful authorization returns to Raiun and lists the account's Spaces. |
| Browse Personal and another available Space | Names, file sizes, breadcrumbs and navigation match the selected account and folder. Refresh does not move to another location. |
| Open a small text file, image and PDF | A primary file tap opens a temporary preview. Closing returns to the same folder. Previewing does not silently save an Offline copy or create a transfer-history entry. |
| Save a small ordinary file for Offline | The completed copy appears under Offline. With networking unavailable, the saved copy opens; an uncached online file does not appear to be available offline. |
| Upload into the empty test folder | Add → Upload file opens a destination confirmation and the system picker. Cancel and reopen work. A completed upload is visible in Raiun and the server web client. An existing name is refused rather than overwritten. |
| Rename, copy and move test items | Cancel leaves the item unchanged. Confirmation shows the intended source and destination; the resulting server state matches the accepted operation. |
| Search, Favorites and Recents | Search submits without a newline or trapped keyboard. Favorites reflect explicit add/remove actions. A successfully presented ordinary preview enters Recents; Show in folder opens its checked current location or reports that it cannot. |
| Cancel a transfer | Transfers reports cancellation or an already-completed outcome honestly. A failed cleanup remains visible and retryable. No provider original is removed. |
| Switch between the two test accounts | Files, Offline, transfers, Favorites and Recents remain scoped to the selected account. A delayed response must not replace the other account's screen. |
| Remove one test account | The confirmation identifies the account. Its credentials and local data are removed or cleanup remains explicitly pending. Other accounts and server originals remain available. |

## Interruptions and presentation

Run these with disposable test data after the first pass:

- Start an upload/download, leave the app, then return. Repeat with network loss
  and app termination. Transfers are currently foreground-only; interrupted work
  must not be reported as complete and automatic background continuation is not
  promised. Check the server before retrying an operation with an uncertain result.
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

Encrypted locations, backup, background sync, Files-provider integration, app
lock, guest management and full localization remain outside this first candidate's
implemented coverage. Do not use their absence as evidence that they passed.

## Report a result

Provide the build number, phone/iOS version, step, expected result and observed
result. Note whether it repeats and whether the server shows the action as
completed. Use synthetic filenames in screenshots. Do not include passwords,
tokens or private sharing URLs. Keep each failure open until a replacement build
and the same check establish the outcome.
