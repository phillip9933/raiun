# iOS Files provider rehearsal

This standalone Debug iOS Simulator project embeds a replicated Apple File Provider extension. The host can add, check, and remove a single synthetic Files location. It uses separate local bundle IDs and has no runtime network, accounts, credential access, shared container, signing configuration, or link to the Raiun application.

The location contains **Sample Folder → Synthetic.txt**. The file contains the UTF-8 bytes of `Raiun File Provider synthetic rehearsal.` followed by one newline. The extension enumerates its fixed tree, supplies an immutable working-set snapshot, and rejects unknown IDs, unknown cursors, stale versions, and mutations. Hydration creates a unique protected file in the domain manager's temporary directory on the correct volume and hands it to Apple. The same-volume and protection behavior requires a native run. [Apple's replicated File Provider sample](https://developer.apple.com/documentation/fileprovider/synchronizing-files-using-file-provider-extensions) · [Apple content handoff](https://developer.apple.com/documentation/fileprovider/nsfileproviderreplicatedextension/fetchcontents(for:version:request:completionhandler:))

## Build

Run the following from this directory on a macOS runner with Xcode 16 or later and the iOS Simulator SDK.

```sh
./build-simulator.sh
```

The script creates a unique temporary build directory and prints its path. Keep `build.log` with the check results. It checks the embedded extension, bundle metadata, executable files and supported platform after Xcode builds. It does not install or launch the app. The project can be copied to an isolated GitHub macOS job as-is. It has no package downloads, Xcode project generator, Git dependency or need for the production checkout. Both target source sets require Debug simulator compilation.

`python3 verify.py` checks source wiring and the extension plist on Linux or macOS. `bash -n build-simulator.sh` checks the build script syntax. Both passed on the Linux authoring host. That host has no Swift compiler or Xcode. The isolated Xcode 26.6 workflow at d68b7c5 built and inspected the unsigned Simulator bundle and confirmed exact-domain registration and removal on iOS 26.5. Extension activation and document delivery have separate checks.

## Native check

Use a disposable simulator on the oldest available supported iOS runtime and one current runtime. Install the resulting `FilesFixture.app` using Xcode or `xcrun simctl install <disposable-simulator-id> <path-to-FilesFixture.app>`.

1. Launch **FilesFixture** and select **Add Files Location**. Check for **Synthetic location registered**. Open Files → Browse → Locations. If needed, use Edit to enable **Raiun Files Rehearsal**.
2. Open **Sample Folder → Synthetic.txt** and verify the displayed text. With a second app's system document picker, choose **Synthetic.txt** and verify the imported copy's exact bytes. Test that the remote file cannot be renamed, edited or deleted and that a new file cannot be saved to the location.
3. Close the host and reopen the file from Files. Capture whether the system reuses a hydrated copy. Reopen the host and select **Remove Files Location**. Check for **Synthetic location absent**, then return to Files and the picker. Try to reopen the previously held provider location. Check an imported copy separately because the other app owns that copy.
4. Re-add the domain and repeat the open, then remove the domain. Record each outcome, simulator runtime, Xcode/SDK version, and any extension-load or File Provider error domain and code. Keep synthetic source and payload identities with the evidence.

The built extension declares `com.apple.fileprovider-nonui` and enumeration support. Apple's current iOS sample also uses a team-configured document App Group. This rehearsal shares no files between host and extension and ships without that key or entitlement. Unsigned simulator packaging can be checked independently. Simulator registration and localization in Files depend on the selected runtime accepting that extension configuration. If installation, `NSFileProviderManager.add`, or first extension activation fails, preserve that stage and the Apple error separately. A provisioned device test with a unique document group would be a separate step. The rehearsal does not use the development-only File Provider testing entitlement or request App ID registration. [Apple sample provisioning](https://developer.apple.com/documentation/fileprovider/synchronizing-files-using-file-provider-extensions) · [Apple extension point](https://developer.apple.com/documentation/bundleresources/information-property-list/nsextension/nsextensionpointidentifier)

## Automated synthetic document request

The isolated workflow accepts both `[files-fixture-registration]` and
`[files-fixture-hydration]` on the commit to enable this optional check. It
uses a fresh simulator and completes the independent registration and removal
probe first. Then the host uses the File Provider manager to request
`fixture-document-v1`. The extension records entry and exact staged-byte
verification through OSLog. A separate launch removes the exact domain and
verifies absence. The artifact keeps independent manager, extension and
cleanup observations. Files UI, picker-client access and physical-device
behavior require separate checks.

## Direct Files observation

The `[files-fixture-direct-preview]` workflow uses a fresh disposable
simulator and opens the exact fixture location in Files. It waits up to
25 seconds for **Sample Folder** and separately checks the document
preview and exact-domain removal. It does not press Continue or issue an
explicit manager download.

The runner starts a live log stream on the disposable simulator before
XCTest. It collects fixed synthetic messages for registration, provider
initialization, root metadata, enumeration, hydration and cleanup. The
artifact keeps the callback timestamps and the relative times within a
verified registration-to-Cancel window. It also keeps captured messages
when the window is incomplete. The collector stops after a bounded drain
when XCTest exits and enforces time, byte and event limits.

A completion callback shows that the extension passed its batch to the
observer. The separate XCTest receipt records whether Files displayed the
folder. An empty list inside a verified window means that the stream
captured no matching callback. An incomplete stream or missing boundary
leaves the observation unverified. The artifact stores only timestamps
and fixed stage names.

The direct preview trace also records enumerator invalidation, sync-anchor
availability, and change enumeration. These events distinguish a requested
root enumerator from actual item or change delivery.

## Simulator document-group comparison

Use `[files-fixture-signed-control]` for the ad-hoc signed fixture with no
document group. Use `[files-fixture-document-group]` for the same native
journey with the synthetic group on the fixture host and provider. Both
runs keep the original Files result and exact-domain cleanup evidence.
The separate document-group observation records whether each process
could resolve its container on that disposable simulator.

## Root sentinel observation

Use the `[files-fixture-root-sentinel]` CI marker on a fresh disposable
simulator. This uses the ungrouped signed control and adds one fixed
plain-text file beside **Sample Folder**. The original nested
**Synthetic.txt** stays in **Sample Folder**. This test records fixed
registration stages, the item batches that the provider submits, exact
root row visibility, the nested preview, and exact domain removal. It
does not take screenshots. The test result, callback checks, and cleanup
receipts are separate. A submitted batch shows that the provider called
the observer. It gives no proof that Files displayed the items.

The root file and folder checks use the same root view. If only the root
file appears, investigate the folder metadata or its publication. If
neither item appears and the provider submitted both, inspect root
publication and Files routing. If the folder appears, the test still
requires its child enumeration and exact nested preview. The test keeps
the existing post-failure metadata check when the folder is absent.

## Public Files domain enablement

The [files-fixture-domain-enablement] marker runs the existing signed
Simulator fixture on a new disposable device. The test reads the exact
domain before Files and in Browse → Locations → Edit. When that domain
is disabled, the test verifies an off baseline on its own exact switch
before the measured on transition. If the switch starts on, the test
first verifies that the same fixture switch turns off. An already
enabled domain requires no toggle.

After Done, Files stays in the foreground while the test opens the
location and waits up to 25 seconds for **Sample Folder**. The fixture
reads its exact domain once during the final observation action, before
metadata diagnostics or removal. A pass requires both the visible folder
and an enabled domain receipt. The test retains its original visibility
failure, any metadata results, and independent exact cleanup evidence.

### Opt-in task deadline and boot receipt

The workflow uploads the boot state, source hashes, and Xcode version
before it starts XCTest. This artifact can confirm a completed boot when
the later task is cancelled. It contains no simulator identifier. The
main artifact still carries the separate exact cleanup result.

The opt-in runner gives its xcodebuild process group 9 minutes in the
normal modes, or 15 minutes for Locations edit and domain enablement.
This outer command limit leaves time to collect evidence. The existing
XCTest execution limits stay in effect. If the command exceeds its
deadline, the runner stops only the process group it started. It records
the cause, raw xcodebuild return code when available, and wrapper status
in `opt-in-xcodebuild-process.json`. Status 124 with outcome `deadline`
indicates the inner deadline. The native log remains separate.

### iOS 26.5 fallback

To run a probe on the fallback host, add `[files-fixture-ios26-fallback]`
to the same commit message as an existing opt-in probe marker. For
example, pair it with `[files-fixture-domain-enablement]`. The fallback
uses the GitHub `macos-26` host, Xcode 26.6, and the same iPhone SE
(3rd generation) model. The job checks that the iOS 26.5 runtime is
available and supports that model before creating the simulator. Boot
and test artifact names end in `-ios26-5`. Without the fallback marker,
the opt-in job uses Xcode 27.2 and iOS 27.2.

The fallback runs the same native test, time limits, exact fixture
checks, and cleanup. It uses the existing English Files accessibility
labels and control identifiers. A label or control mismatch remains a
probe failure with its existing diagnostic evidence. Keep that result
as evidence for iOS 26.5 only.

For domain enablement, if the sample folder is absent, the test saves
the Files screenshot before it returns to the fixture host. It checks
the user-visible URL and reverse identifier for the exact registered
root, sample folder, and root sentinel. Each callback has a three-second
limit. The receipt reports fixed results or an error domain and code
from an allowlist. It contains no URL. This check issues no download.
The test then checks cleanup and keeps the original visibility failure.

## Stock document picker visibility

The [files-fixture-document-picker] marker selects a separate test on a
fresh disposable iPhone SE simulator. It defaults to iOS 27.2. Include the
[files-fixture-ios26-fallback] marker to repeat the iOS 26.5 control.
It uses the existing signed control and the same public Edit/Done
enablement. The host presents the
system document picker. The test proves Locations and the fixture root
before waiting up to 25 seconds for the exact Sample Folder and root
sentinel. It does not select or import any item. If the public controls
cannot prove the picker location, the result is unverified. Picker
visibility, exact-domain removal, and callback collection have separate
receipts. The original Files app visibility assertion stays in its own
existing test.

## Picker starting at the verified synthetic root

The [files-fixture-document-picker-root] marker selects a separate test
with the same signed simulator fixture. The host checks that the exact
domain is enabled, obtains its root URL from File Provider and verifies
the URL maps back to the same domain and root identifier. It passes that
URL unchanged to the stock picker's starting-directory property. The host
holds it only in memory and never reads or logs it.

The starting directory is a hint. The test still requires proof of the
actual picker root before interpreting its rows. A blank sheet or fallback
location leaves visibility unverified. The test selects no item and keeps
the same visibility and exact-domain removal assertions.

## One synthetic root refresh signal

The [files-fixture-document-group-picker-root-signal] marker selects a
single diagnostic in a fresh disposable Simulator using the fixture's
synthetic document-group signing mode. It first proves the exact root in
synthetic root in the stock picker, then posts one no-payload Darwin
notification whose exact name includes a fresh run UUID. The host accepts
it only while that picker is presented, calls
`signalEnumerator(for: .rootContainer)` once, and posts a nonce-matched
acknowledgment. The host observer is removed on completion, picker close,
or bounded cleanup; a late notification is rejected. The signal callback
is bounded to eight seconds and the test waits at most 15 seconds for the
acknowledgment. The test keeps the actual root open, then requires exactly
one visible **Sample Folder** and one visible root sentinel. It never
selects or reads an item and does not retry the signal.

The callback result does not imply that File Provider enumerated rows;
the provider activation log remains the evidence for enumeration.
Preserve both the `enumerateItems` batch/completion and
`enumerateChanges` start/completion events. A completed changes callback
without a new items batch is a separate result, not evidence that the rows
were supplied or visible.

This diagnostic uses a twelve-second bound for the exact fixture-domain
removal callback and bounded exact-domain readbacks. A timeout is reported
as unverified; it is not retried or converted to cleanup success. The
runner must still dispose the task-owned Simulator.

## Direct synthetic root-child hydration

The [files-fixture-direct-root-hydration] marker selects a separate host-only
test on a fresh disposable simulator with the same grouped fixture as the
root signal probe. The test requires the exact synthetic domain to be enabled
and rechecks that domain at request time. It requests only the root sentinel
through the public File Provider manager. The host opens no picker or file.

The manager result and exact-domain removal have separate receipts. A complete
activation log must show a single request followed by the sentinel's own fetch
and exact byte-stage events. A missing or incomplete log cannot confirm
hydration. This test does not establish whether Files displays the sentinel.
