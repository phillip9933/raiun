# Synthetic iOS Notes fixture

An isolated Simulator-only Xcode application for the first WebKit gate. It bundles the four exact published Android 1.7.1 Notes files and checks all four hashes before opening WebKit. Only the HTML, CSS, and JavaScript enter the private scheme. The published notice remains bundled.

The app opens one fixed synthetic note in read-only mode, checks that the stylesheet was applied, and verifies that a formatting command cannot change the read-only document. It briefly enables editing, receives the unchanged source echo, applies the bundle's built-in heading command, and checks that the snapshot received by Swift contains the expected heading and the same bold text. It then returns to read-only. The app does not accept keyboard, pointer or document input. A fixed native label and OSLog marker report the result without logging note data.

The bridge uses a DOM MessageChannel wholly inside the one exact owned main page. Swift makes one fixed call with argument values and awaits its final result. The fixture installs no native script message handler. The rule list is compiled into a task-owned temporary directory and removed on teardown. Its only disk data is the static deny policy. The browser uses a nonpersistent website store. There are no app credentials, file provider grants, document import/export, note persistence, signing or network probes.

## Checks available on Linux

Run `python3 verify_fixture.py` from this directory. The script checks the published file hashes, project and shared scheme references, static isolation controls and bundle syntax. It then executes the fixed adapter with a local synthetic MessageChannel peer. Five cases cover the complete exchange, stale reply ID, oversized message, wrong document and subframe. The synthetic peer models the observed published Tiptap behavior where enabling editability emits an update with the unchanged original document.

These checks passed. They exercise adapter logic in Node. They do not establish that the fixture builds or runs in Apple WebKit.

## Native Simulator rehearsal

Use macOS with Xcode 16.4 or newer and an installed iOS 18 or newer Simulator runtime. Keep the sibling `SOURCE-MANIFEST.json` with this directory for independent asset checks. Prefer one disposable iOS 18.5 simulator and one current iOS simulator. Use an explicit simulator UUID for each run.

1. Record `xcodebuild -version` and the device and runtime listed by `xcrun simctl list devices available`. Boot the chosen simulator and wait for it outside Xcode. From this directory, use the following commands, with `fixture_device` set to that exact booted Simulator UUID.

   ```sh
   fixture_build="$(mktemp -d)"
   xcodebuild -project Fixture.xcodeproj -scheme Fixture -configuration Debug \
     -destination "platform=iOS Simulator,id=$fixture_device" \
     -derivedDataPath "$fixture_build" CODE_SIGNING_ALLOWED=NO build
   fixture_app="$fixture_build/Build/Products/Debug-iphonesimulator/Fixture.app"
   shasum -a 256 "$fixture_app"/OCNote/*
   xcrun simctl install "$fixture_device" "$fixture_app"
   xcrun simctl launch "$fixture_device" app.raiun.ocnote.synthetic-rehearsal
   xcrun simctl spawn "$fixture_device" log show --last 2m \
     --predicate 'subsystem == "app.raiun.ocnote.synthetic-rehearsal"'
   ```

2. Match the compiled app's four resource digests to the [source manifest](SOURCE-MANIFEST.json). Observe the native status and the single read-only heading. The fixture reports `OCNOTE_FIXTURE_PASS` only after Swift validates the echo, transformed document and read-only reset. Save the build log, this marker and a synthetic screenshot with the exact Xcode/runtime/device.
3. Capture any `OCNOTE_FIXTURE_FAIL` separately. A failure before the bridge leaves resource lookup, response MIME, initial main-frame identity, or the Deny rule compilation to inspect. A bridge failure leaves the custom-scheme `'self'` CSP interpretation, DOM MessageEvent port delivery, stylesheet application, contenteditable transitions or formatting response to inspect. Keep the exact policy and frame checks intact to reproduce the failure. If iOS requires signing to run this fixture, stop after recording the unsigned build outcome.

The next native isolation test should instrument prohibited navigation and subresource requests under a separately owned synthetic fixture. This rehearsal performs direct negative URL-policy checks without issuing outbound requests. The CSP delivery path and actual WebKit origin behavior remain unverified until native execution. No GitHub action or signing is required for this local checklist.
