#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

if [[ $# -ne 2 && ($# -ne 3 || "${3:-}" != --observe-overflow && "${3:-}" != --observe-edit && "${3:-}" != --preview-document && "${3:-}" != --observe-root-sentinel && "${3:-}" != --observe-domain-enablement && "${3:-}" != --observe-document-picker && "${3:-}" != --observe-document-picker-root && "${3:-}" != --observe-document-picker-root-focused && "${3:-}" != --observe-document-group-picker-root-focused && "${3:-}" != --observe-document-group-picker-root-children && "${3:-}" != --observe-document-group-picker-root-signal && "${3:-}" != --observe-direct-root-hydration) ]]; then
  echo 'Pass a fresh disposable booted simulator UUID and a new absolute evidence directory.' >&2
  exit 2
fi
device="$1"
evidence="$2"
mode="${3:-}"
signing_mode="${RAIUN_FILES_SIMULATOR_SIGNING:-unsigned}"
if [[ ("$mode" == --observe-root-sentinel || "$mode" == --observe-domain-enablement || "$mode" == --observe-document-picker || "$mode" == --observe-document-picker-root || "$mode" == --observe-document-picker-root-focused) && "$signing_mode" != signed-control ]]; then
  echo 'The existing root and picker probes require the ungrouped signed control.' >&2
  exit 2
fi
if [[ ("$mode" == --observe-document-group-picker-root-focused || "$mode" == --observe-document-group-picker-root-children || "$mode" == --observe-document-group-picker-root-signal || "$mode" == --observe-direct-root-hydration) && "$signing_mode" != document-group ]]; then
  echo 'The focused group picker probe requires the synthetic document-group signing mode.' >&2
  exit 2
fi
case "$signing_mode" in
  unsigned) ;;
  signed-control|document-group)
    if [[ "$mode" != --preview-document && "$mode" != --observe-root-sentinel && "$mode" != --observe-domain-enablement && "$mode" != --observe-document-picker && "$mode" != --observe-document-picker-root && "$mode" != --observe-document-picker-root-focused && "$mode" != --observe-document-group-picker-root-focused && "$mode" != --observe-document-group-picker-root-children && "$mode" != --observe-document-group-picker-root-signal && "$mode" != --observe-direct-root-hydration ]]; then
      echo 'Local simulator signing is only available for direct preview.' >&2
      exit 2
    fi
    ;;
  *) echo 'Unknown synthetic simulator signing mode.' >&2; exit 2 ;;
esac
test_name=testEnableFixtureLocation
time_allowance=360
xcode_deadline=540
if [[ "$mode" == --observe-overflow ]]; then
  test_name=testObserveFilesOverflow
fi
if [[ "$mode" == --preview-document ]]; then
  test_name=testPreviewSyntheticDocumentFromFiles
elif [[ "$mode" == --observe-root-sentinel ]]; then
  test_name=testObserveRootSentinel
elif [[ "$mode" == --observe-domain-enablement ]]; then
  test_name=testObserveDomainEnablement
  xcode_deadline=900
elif [[ "$mode" == --observe-document-picker ]]; then
  test_name=testObserveDocumentPickerVisibility
  xcode_deadline=900
elif [[ "$mode" == --observe-document-picker-root ]]; then
  test_name=testObserveExactRootDocumentPickerVisibility
  xcode_deadline=900
elif [[ "$mode" == --observe-document-group-picker-root-children ]]; then
  test_name=testObserveFocusedExactRootPickerWithRegisteredDomainAndChildURLDiagnostic
  xcode_deadline=900
elif [[ "$mode" == --observe-direct-root-hydration ]]; then
  test_name=testRequestDirectRootSentinelHydration
  xcode_deadline=900
elif [[ "$mode" == --observe-document-group-picker-root-signal ]]; then
  test_name=testObserveFocusedExactRootPickerAfterOneRootSignal
  xcode_deadline=900
elif [[ "$mode" == --observe-document-picker-root-focused || "$mode" == --observe-document-group-picker-root-focused ]]; then
  test_name=testObserveFocusedExactRootPickerWithRegisteredDomain
  xcode_deadline=900
fi
if [[ "$mode" == --observe-edit ]]; then
  test_name=testObserveFilesAfterEdit
  time_allowance=600
  xcode_deadline=900
fi
if [[ ! "$device" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ || "$evidence" != /* || -e "$evidence" ]]; then
  echo 'Expected a simulator UUID and a new absolute evidence directory.' >&2
  exit 2
fi

mkdir -p "$evidence"
python3 verify.py
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/raiun-files-opt-in.XXXXXX")"
printf 'Scratch build directory: %s\n' "$build_dir"
signing_settings=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO)
if [[ "$signing_mode" != unsigned ]]; then
  printf '%s\n' "$signing_mode" > "$evidence/files-simulator-signing-mode.txt"
  signing_settings=(
    CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES CODE_SIGN_STYLE=Manual
    CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= PROVISIONING_PROFILE=
    PROVISIONING_PROFILE_SPECIFIER= REGISTER_APP_GROUPS=NO
    RAIUN_FIXTURE_GROUP_PROBE=RAIUN_FIXTURE_GROUP_PROBE
  )
  if [[ "$signing_mode" == document-group ]]; then
    python3 document-group.py prepare "$build_dir"
    signing_settings+=(
      "RAIUN_FIXTURE_ENTITLEMENTS=$build_dir/FixtureDocumentGroup.entitlements"
      "RAIUN_FIXTURE_PROVIDER_PLIST=$build_dir/FixtureProviderGroup-Info.plist"
    )
  fi
fi
if [[ "$mode" == --observe-root-sentinel || "$mode" == --observe-domain-enablement || "$mode" == --observe-document-picker || "$mode" == --observe-document-picker-root || "$mode" == --observe-document-picker-root-focused || "$mode" == --observe-document-group-picker-root-focused || "$mode" == --observe-document-group-picker-root-children || "$mode" == --observe-document-group-picker-root-signal || "$mode" == --observe-direct-root-hydration ]]; then
  signing_settings+=(RAIUN_FIXTURE_ROOT_SENTINEL=RAIUN_FIXTURE_ROOT_SENTINEL)
fi
test_status=0
capture_pid=""
if [[ "$mode" == --observe-edit ]]; then
  python3 capture-post-edit.py "$device" "$evidence" &
  capture_pid=$!
fi
activation_pid=""
if [[ "$mode" == --preview-document || "$mode" == --observe-root-sentinel || "$mode" == --observe-domain-enablement || "$mode" == --observe-document-picker || "$mode" == --observe-document-picker-root || "$mode" == --observe-document-picker-root-focused || "$mode" == --observe-document-group-picker-root-focused || "$mode" == --observe-document-group-picker-root-children || "$mode" == --observe-document-group-picker-root-signal || "$mode" == --observe-direct-root-hydration ]]; then
  stop_activation_collector() {
    if [[ -n "$activation_pid" ]]; then
      kill -TERM "$activation_pid" 2>/dev/null || true
      wait "$activation_pid" || true
    fi
  }
  trap stop_activation_collector EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  python3 observe-files-activation.py "$device" "$evidence" &
  activation_pid=$!
  # Allow the owned stream to start before xcodebuild. Only a received BEGIN
  # record verifies that registration happened inside the observation window.
  for attempt in {1..30}; do
    if [[ -f "$evidence/.activation-stream-ready" || -f "$evidence/files-activation-events.json" ]]; then
      break
    fi
    sleep 0.1
  done
fi
python3 run-owned-xcodebuild.py --seconds "$xcode_deadline" \
  --receipt "$evidence/opt-in-xcodebuild-process.json" --log "$evidence/opt-in-xcodebuild.log" \
  -- xcodebuild -project FilesFixture.xcodeproj -scheme FilesFixtureOptIn -configuration Debug \
  -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO \
  "-only-testing:FilesFixtureUITests/FilesFixtureOptInTests/$test_name" \
  -test-timeouts-enabled YES -default-test-execution-time-allowance "$time_allowance" \
  -maximum-test-execution-time-allowance "$time_allowance" \
  -testLanguage en -testRegion US -resultBundlePath "$evidence/FilesOptIn.xcresult" \
  -derivedDataPath "$build_dir" -disableAutomaticPackageResolution \
  "${signing_settings[@]}" test || test_status=$?

if [[ -n "$capture_pid" ]]; then
  touch "$evidence/post-edit-xcodebuild-finished"
  wait "$capture_pid"
fi
if [[ "$mode" == --preview-document || "$mode" == --observe-root-sentinel || "$mode" == --observe-domain-enablement || "$mode" == --observe-document-picker || "$mode" == --observe-document-picker-root || "$mode" == --observe-document-picker-root-focused || "$mode" == --observe-document-group-picker-root-focused || "$mode" == --observe-document-group-picker-root-children || "$mode" == --observe-document-group-picker-root-signal || "$mode" == --observe-direct-root-hydration ]]; then
  observation_status=0
  touch "$evidence/.activation-xcodebuild-finished"
  wait "$activation_pid" || observation_status=$?
  activation_pid=""
  printf '%s\n' "$test_status" > "$evidence/opt-in-native-exit-code.txt"
  printf '%s\n' "$observation_status" > "$evidence/files-activation-collector-exit-code.txt"
  if [[ "$signing_mode" != unsigned ]]; then
    python3 document-group.py report "$build_dir" "$evidence" "$signing_mode" \
      || echo 'Document group evidence could not be written.' >&2
  fi
  grep -m 1 '^FILES_METADATA_ROUND_TRIP_V[12] ' "$evidence/opt-in-xcodebuild.log" \
    > "$evidence/files-metadata-round-trip.txt" || true
  if [[ "$mode" == --observe-domain-enablement ]]; then
    grep '^FILES_ENABLEMENT_V1 ' "$evidence/opt-in-xcodebuild.log" \
      > "$evidence/files-domain-enablement-receipts.txt" || true
  fi
  if [[ "$mode" == --observe-document-picker || "$mode" == --observe-document-picker-root || "$mode" == --observe-document-picker-root-focused || "$mode" == --observe-document-group-picker-root-focused || "$mode" == --observe-document-group-picker-root-children || "$mode" == --observe-document-group-picker-root-signal ]]; then
    grep -E '^FILES_(PICKER|PICKER_FOCUSED|PICKER_CHILD_URL_DIAGNOSTIC|PICKER_ROOT_SIGNAL|ENABLEMENT)_V1 ' "$evidence/opt-in-xcodebuild.log" \
      > "$evidence/files-document-picker-receipts.txt" || true
  fi
  sentinel_status=0
  if [[ "$mode" == --observe-direct-root-hydration ]]; then
    grep '^FILES_ROOT_HYDRATION_V1 ' "$evidence/opt-in-xcodebuild.log" \
      > "$evidence/files-root-hydration-manager.txt" || true
    python3 observe-files-activation.py --verify-root-hydration "$evidence" || sentinel_status=$?
    printf '%s\n' "$sentinel_status" > "$evidence/files-root-hydration-verification-exit-code.txt"
  fi
  if [[ "$mode" == --observe-root-sentinel ]]; then
    grep '^FILES_ROOT_SENTINEL_V1 ' "$evidence/opt-in-xcodebuild.log" \
      > "$evidence/files-root-sentinel-visibility.txt" || true
    python3 observe-files-activation.py --verify-root-sentinel "$evidence" || sentinel_status=$?
    printf '%s\n' "$sentinel_status" > "$evidence/files-root-sentinel-verification-exit-code.txt"
  fi
  printf 'XCUI result: %s\nActivation log result: %s\n' "$test_status" "$observation_status"
  if [[ "$test_status" != 0 ]]; then
    exit "$test_status"
  fi
  if [[ "$observation_status" != 0 ]]; then
    exit "$observation_status"
  fi
  exit "$sentinel_status"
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
