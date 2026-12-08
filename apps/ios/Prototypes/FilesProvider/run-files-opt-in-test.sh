#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

if [[ $# -ne 2 && ($# -ne 3 || "${3:-}" != --observe-overflow) ]]; then
  echo 'Pass a fresh disposable booted simulator UUID and a new absolute evidence directory.' >&2
  exit 2
fi
device="$1"
evidence="$2"
mode="${3:-}"
test_name=testEnableFixtureLocation
if [[ "$mode" == --observe-overflow ]]; then
  test_name=testObserveFilesOverflow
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
xcodebuild -project FilesFixture.xcodeproj -scheme FilesFixtureOptIn -configuration Debug \
  -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO \
  "-only-testing:FilesFixtureUITests/FilesFixtureOptInTests/$test_name" \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 240 \
  -maximum-test-execution-time-allowance 240 \
  -testLanguage en -testRegion US -resultBundlePath "$evidence/FilesOptIn.xcresult" \
  -derivedDataPath "$build_dir" -disableAutomaticPackageResolution \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO test \
  2>&1 | tee "$evidence/opt-in-xcodebuild.log" || test_status=$?

if [[ "$mode" == --observe-overflow ]]; then
  printf 'Overflow observation XCTest result: %s\n' "$test_status"
  exit "$test_status"
fi

observation_status=0
python3 probe-hydration-simulator.py "$device" "$evidence" --observe-ui-opt-in \
  2>&1 | tee "$evidence/opt-in-observer.log" || observation_status=$?
printf 'XCUI result: %s\nExtension evidence result: %s\n' "$test_status" "$observation_status"
[[ "$test_status" == 0 && "$observation_status" == 0 ]]
