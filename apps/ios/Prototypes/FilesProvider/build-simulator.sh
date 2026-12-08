#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

python3 verify.py
if ! command -v xcodebuild >/dev/null; then
  echo 'The simulator build requires Xcode on macOS.' >&2
  exit 2
fi

build_dir="$(mktemp -d "${TMPDIR:-/tmp}/raiun-files-fixture.XXXXXX")"
printf 'Scratch build directory: %s\n' "$build_dir"
xcodebuild -version
xcodebuild -project FilesFixture.xcodeproj -scheme FilesFixture -configuration Debug \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$build_dir" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build \
  | tee "$build_dir/build.log"
app="$build_dir/Build/Products/Debug-iphonesimulator/FilesFixture.app"
python3 verify.py --app "$app"
printf 'Built application: %s\n' "$app"
