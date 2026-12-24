#!/bin/bash
# Xcode Cloud starts each action in a fresh checkout. Keep the toolchain
# private to this action and give Xcode only verified libraries and notices.
set -euo pipefail
umask 077
cd "${CI_PRIMARY_REPOSITORY_PATH:?Missing Xcode Cloud checkout}/apps/ios"
test -f Raiun.xcodeproj/project.pbxproj
test -f VaultBridge/Cargo.lock
test "$(uname -s)" = Darwin
scratch=$(mktemp -d /tmp/raiun-cloud.XXXXXXXX)
export CARGO_HOME="$scratch/cargo" RUSTUP_HOME="$scratch/rustup"
export PATH="$CARGO_HOME/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export HOMEBREW_NO_AUTO_UPDATE=1 PYTHONDONTWRITEBYTECODE=1

find_python() {
    local py
    for py in python3 python3.14 python3.13 python3.12 python3.11; do
        if "$py" -c 'import tomllib, hashlib; assert hasattr(hashlib, "file_digest")' 2>/dev/null; then
            command -v "$py"
            return
        fi
    done
    return 1
}
if ! python=$(find_python); then
    brew install python@3.13
    python=$(find_python)
fi

case "$(uname -m)" in
    arm64)
        host=aarch64-apple-darwin
        digest=20ef5516c31b1ac2290084199ba77dbbcaa1406c45c1d978ca68558ef5964ef5 ;;
    x86_64)
        host=x86_64-apple-darwin
        digest=9c331076f62b4d0edeae63d9d1c9442d5fe39b37b05025ec8d41c5ed35486496 ;;
    *) echo 'Unsupported macOS build architecture' >&2; exit 1 ;;
esac
curl -fsSL --retry 2 --connect-timeout 20 --max-time 180 --proto '=https' \
    "https://static.rust-lang.org/rustup/archive/1.28.2/$host/rustup-init" -o "$scratch/rustup-init"
printf '%s  %s\n' "$digest" "$scratch/rustup-init" | shasum -a 256 -c -
chmod 700 "$scratch/rustup-init"
RUSTUP_INIT_SKIP_PATH_CHECK=yes "$scratch/rustup-init" -y --no-modify-path --profile minimal --default-toolchain none

toolchain=$("$python" -c 'import sys; sys.path.insert(0, "scripts"); from vault_bridge_notices import TOOLCHAIN; print(TOOLCHAIN)')
rustup toolchain install "$toolchain" --profile minimal
rustup target add --toolchain "$toolchain" aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
cargo "+$toolchain" fetch --locked --manifest-path VaultBridge/Cargo.toml
"$python" scripts/check_vault_bridge_apple.py --output "$scratch/sdk"
"$python" ci_scripts/stage_vault.py "$scratch/sdk"
