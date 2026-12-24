#!/usr/bin/env bash
set -euo pipefail

mkdir -p "${EVIDENCE_DIR:?Set the evidence directory}"
git rev-parse HEAD HEAD:apps/ios > "$EVIDENCE_DIR/source.txt"
xcodebuild -version > "$EVIDENCE_DIR/xcode.txt"
runtime="com.apple.CoreSimulator.SimRuntime.iOS-${SIMULATOR_VERSION//./-}"
xcrun simctl list runtimes -j | jq -e --arg id "$runtime" \
  'any(.runtimes[]; .identifier == $id and .isAvailable)' >/dev/null
device=$(xcrun simctl list devicetypes -j | jq -er --arg name "$SIMULATOR_DEVICE" \
  '.devicetypes[] | select(.name == $name) | .identifier')
openssl="$(brew --prefix openssl@3)/bin/openssl"

umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/raiun-native-sync.XXXXXXXX")
simulator=
fixture_pid=
cleanup() {
  if [[ -n "$fixture_pid" ]]; then
    kill "$fixture_pid" 2>/dev/null || true
    wait "$fixture_pid" 2>/dev/null || true
  fi
  if [[ -f "$scratch/put.jsonl" ]]; then
    cp "$scratch/put.jsonl" "$EVIDENCE_DIR/put.jsonl"
  fi
  if [[ -n "$simulator" ]]; then
    xcrun simctl shutdown "$simulator" 2>/dev/null || true
    xcrun simctl delete "$simulator"
  fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT

# Separate the package from Raiun.xcodeproj so Xcode selects RaiunKit.
package="$scratch/package"
mkdir "$package"
git -C ../.. archive HEAD:apps/ios Package.swift Sources Tests | tar -x -C "$package"
resources="$package/Tests/RaiunCoreTests/NativeTLSFixture"
test ! -e "$resources/sync.json"
simulator=$(xcrun simctl create "Raiun sync fixture" "$device" "$runtime")
xcrun simctl boot "$simulator"
xcrun simctl bootstatus "$simulator" -b
python3 scripts/native_sync_fixture.py "$scratch" --resources "$resources" --openssl "$openssl" \
  > "$EVIDENCE_DIR/fixture.log" 2>&1 &
fixture_pid=$!
for ((attempt=0; attempt<120; attempt++)); do
  if grep -qx 'fixture ready' "$EVIDENCE_DIR/fixture.log"; then break; fi
  kill -0 "$fixture_pid"
  sleep 0.2
done
grep -qx 'fixture ready' "$EVIDENCE_DIR/fixture.log"
xcrun simctl keychain "$simulator" add-root-cert "$scratch/keys/trusted.cer"
(
  cd "$package"
  xcodebuild test -scheme RaiunKit -destination "platform=iOS Simulator,id=$simulator" \
    -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 120 \
    -maximum-test-execution-time-allowance 120 \
    -derivedDataPath "$scratch/build" \
    -resultBundlePath "$EVIDENCE_DIR/TwoWaySync.xcresult" \
    -only-testing:RaiunCoreTests/FolderSyncNativeUploadTests \
    -only-testing:RaiunCoreTests/FolderSyncTransportTests \
    -only-testing:RaiunCoreTests/FolderSyncRemoteTests \
    -only-testing:RaiunCoreTests/FolderSyncPairTests \
    -only-testing:RaiunCoreTests/FolderSyncAutomaticPlanTests \
    -only-testing:RaiunCoreTests/OfflineCatalogTests \
    -only-testing:RaiunCoreTests/NewTextDraftOriginTests \
    -only-testing:RaiunCoreTests/NewTextDraftStoreTests
) 2>&1 | tee "$EVIDENCE_DIR/xcodebuild.log"
python3 scripts/native_sync_fixture.py "$scratch" | tee "$EVIDENCE_DIR/verification.log"
