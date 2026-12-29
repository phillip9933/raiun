# Raiun Copies in Files

This is a separate simulator experiment. The normal app project has no Files provider or Files app group. It still supports importing and exporting individual files. Keep this experiment out of signed builds until Files can enumerate and open a child on a clean installation.

## Try it with synthetic data

From the iOS source directory, run `python3 -B FilesLocation/rehearse.py /tmp/raiun-files-rehearsal` with a fresh output path outside the source tree. The script copies the app and adds the host, provider, shared store, privacy manifest and a separate app group to the copy. It refuses an existing output or an unexpected project structure.

1. Open the generated Raiun project in Xcode. Use the Debug simulator configuration on a new simulator without an account. Check that the host and extension have access to the same simulated group. Neither the signing team nor the production app groups should change.
2. Launch with both `--ui-testing` and `--ui-files-location`. Tap **Publish sample files**. This uses the real protected store and registration flow. A successful registration only proves that the domain exists.
3. In Files, enable **Raiun Copies** in Browse. Confirm three children. Open Demo.txt and Guide.md, check the exact strings “Raiun sample” and “# Guide” with one trailing newline each, and verify Empty.txt has length zero. Check that rename, delete and modification are unavailable. Materialize through a second document picker.
4. Return to Raiun and choose **Remove sample files**. Check that the location disappears and old identifiers cannot open new reads. Test interruption during registration, an active fetch and retirement. Repeat on both supported simulator lanes. Never substitute a personal account for the sample.
5. Separately test the ordinary file selection and export against a synthetic account before considering distribution. Check complete protection, backup exclusion, account change while preparing, storage limits, cleanup after a crash, and stale materialization after retirement on an entitled physical build.

This is a read-only snapshot of explicitly exported ordinary files. Up to 20 files, 16 MiB each and 128 MiB combined are allowed. The extension receives no server credentials or vault keys. It cannot browse a live cloud account. Completed exports are external copies. Withdrawing the location cannot recall bytes that other apps have already copied. A live account browser would require a separate authorization and revocation design.

Portable storage tests and project checks cover different boundaries. Run `python3 -B -m unittest discover -s scripts/tests` for target wiring. Files enumeration, native protection and opening a child still require Apple runtime checks.
