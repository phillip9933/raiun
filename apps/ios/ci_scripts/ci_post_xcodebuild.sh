#!/bin/bash
# Do not hide Xcode's original failure or inspect a non-archive action.
set -euo pipefail
if [[ "${CI_XCODEBUILD_EXIT_CODE:-0}" != 0 || "${CI_XCODEBUILD_ACTION:-}" != archive ]]; then
    exit 0
fi
app="${CI_ARCHIVE_PATH:?Missing Xcode Cloud archive}/Products/Applications/Raiun.app"
extension="$app/PlugIns/RaiunShareExtension.appex"
check_bundle() {
    local actual
    actual=$(plutil -extract CFBundleIdentifier raw -o - "$1/Info.plist")
    if [[ "$actual" != "$2" ]]; then
        echo "Unexpected archived bundle identifier for $2" >&2
        exit 1
    fi
    test -s "$1/PrivacyInfo.xcprivacy"
}
check_bundle "$app" app.raiun.ios
check_bundle "$extension" app.raiun.ios.share
check_bundle "$app/PlugIns/RaiunQuickActions.appex" app.raiun.ios.actions
test -s "$app/PlugIns/RaiunQuickActions.appex/RaiunQuickActions"
test -s "$app/VaultBridgeNotices/inventory.json"
test -s "$app/Raiun"
echo "Verified Raiun archive identities, privacy manifests and vault notice inventory."
