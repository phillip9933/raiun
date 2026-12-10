#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

if [[ $# -ne 2 && ($# -ne 3 || "${3:-}" != --observe-overflow && "${3:-}" != --observe-edit && "${3:-}" != --preview-document) ]]; then
  echo 'Pass a fresh disposable booted simulator UUID and a new absolute evidence directory.' >&2
  exit 2
fi
device="$1"
evidence="$2"
mode="${3:-}"
test_name=testEnableFixtureLocation
time_allowance=360
if [[ "$mode" == --observe-overflow ]]; then
  test_name=testObserveFilesOverflow
fi
if [[ "$mode" == --preview-document ]]; then
  test_name=testPreviewSyntheticDocumentFromFiles
fi
if [[ "$mode" == --observe-edit ]]; then
  test_name=testObserveFilesAfterEdit
  time_allowance=600
fi
if [[ ! "$device" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ || "$evidence" != /* || -e "$evidence" ]]; then
  echo 'Expected a simulator UUID and a new absolute evidence directory.' >&2
  exit 2
fi

mkdir -p "$evidence"
python3 verify.py
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/raiun-files-opt-in.XXXXXX")"
printf 'Scratch build directory: %s\n' "$build_dir"
test_status=0
capture_pid=""
if [[ "$mode" == --observe-edit ]]; then
  python3 capture-post-edit.py "$device" "$evidence" &
  capture_pid=$!
fi
xcodebuild -project FilesFixture.xcodeproj -scheme FilesFixtureOptIn -configuration Debug \
  -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO \
  "-only-testing:FilesFixtureUITests/FilesFixtureOptInTests/$test_name" \
  -test-timeouts-enabled YES -default-test-execution-time-allowance "$time_allowance" \
  -maximum-test-execution-time-allowance "$time_allowance" \
  -testLanguage en -testRegion US -resultBundlePath "$evidence/FilesOptIn.xcresult" \
  -derivedDataPath "$build_dir" -disableAutomaticPackageResolution \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO test \
  2>&1 | tee "$evidence/opt-in-xcodebuild.log" || test_status=$?

if [[ -n "$capture_pid" ]]; then
  touch "$evidence/post-edit-xcodebuild-finished"
  wait "$capture_pid"
fi
if [[ "$mode" == --preview-document ]]; then
  observation_status=0
  python3 observe-files-activation.py "$device" "$evidence" || observation_status=$?
  printf 'XCUI result: %s\nActivation log result: %s\n' "$test_status" "$observation_status"
  if [[ "$test_status" != 0 ]]; then
    exit "$test_status"
  fi
  exit "$observation_status"
fi
if [[ "$mode" == --observe-overflow || "$mode" == --observe-edit ]]; then
  printf 'Files %s observation XCTest result: %s\n' "$mode" "$test_status"
  exit "$test_status"
fi

observation_status=0
python3 probe-hydration-simulator.py "$device" "$evidence" --observe-ui-opt-in \
  2>&1 | tee "$evidence/opt-in-observer.log" || observation_status=$?
printf 'XCUI result: %s\nExtension evidence result: %s\n' "$test_status" "$observation_status"
[[ "$test_status" == 0 && "$observation_status" == 0 ]]
