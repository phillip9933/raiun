# Verified vault codec bridge

This Rust static library reuses `apps/desktop/crates/raiun-vault`.
The linked iOS development target calls the bridge for password verification,
name decoding, bounded encryption and session disposal. The Swift app owns network and storage
access. The [C header](include/raiun_vault_bridge.h) declares the bridge functions.

`raiun_vault_unlock` derives the existing rclone-compatible keys with
`VaultCipher::from_password`, then requires `verify_and_unlock` to authenticate
the existing vault UUID integrity token. Only that success publishes a boxed
`VerifiedVaultSession`. Wrong passwords, malformed proofs and header-only
files do not produce a session. Only the verified session can decode names and content. The C API has no
access to unverified ciphers, key material or creation proofs.

`raiun_vault_decode_name` accepts one encoded filename component and copies
UTF-8 bytes into caller-owned output. It reuses the verified session's portable
name rules. It does not decode paths or make a filesystem name safe for every
iOS destination. rclone EME filenames have no authentication tag: an
authenticated session establishes the retained key's relationship to the UUID
proof, not authenticity, freshness or membership of each returned filename.
The proof also does not establish server authority or an atomic snapshot.

## Seal a verified key for later biometric enrollment

The C bridge can seal a live verified session into an authenticated record
using a caller-owned 32-byte wrapping key. It binds the record to a bounded,
length-framed account, server, Space and root identity and the exact authenticated
UUID token. Opening verifies the wrapping key, the identity and the freshly
proved token before it returns a new opaque verified session. The vault key
stays in Rust. The bridge wipes admitted wrapping-key inputs and protects the
decrypted record in zeroizing storage.

In the iOS candidate, the device-only Keychain item and foreground admission
flow own enrollment and unlock. The bridge checks the record and proof. The
synthetic Apple owner smoke exercises the linked key-seal round trip and
rejection of a different DAV root. That smoke does not establish the native
Keychain prompt or physical Touch ID and Face ID behavior.

## Required ownership before Swift integration

- Exactly one Swift actor must own each opaque pointer. Do not expose, copy,
  send or cache the raw pointer outside that owner. Calls, including close,
  are synchronous and must be serialized. A copied pointer has no ownership.
- The owner must bind the session to its exact account, server, Space, vault
  root and lifecycle epoch. Revalidate that context before admission and after
  any asynchronous boundary. This bridge does not supply app authorization.
- Unlock uses synchronous memory-hard scrypt. Bound concurrent attempts at
  the application layer and run them away from UI-critical work. Caller task
  cancellation does not interrupt the C call. If an attempt becomes stale,
  close any returned session before it can be published. Do not close a
  handle while a decode call is in flight.
- On seal, invalidate the owner's epoch first, deny new work, await in-flight
  calls, discard caller-owned decoded output, and close the sole handle slot.
  Close nulls that slot before dropping the existing zeroizing key owner.
  A second close of the same null slot is harmless; using a freed alias is
  undefined behavior. No global handle table can repair ownership violations.
- Supply separately owned mutable UTF-8 password bytes, not a borrowed Swift
  string buffer. Bounds are checked before raw slicing. A nonnull password
  with length 1 through 4,096 is admitted and wiped on every normal return,
  including other invalid arguments. Null or out-of-range password inputs
  are not touched; the caller must wipe them. The caller must also release
  any earlier Swift password copies. Physical or forensic erasure is not proved.
- Each pointer must designate a live, aligned, disjoint range of its admitted
  length. No concurrent mutation or pointer aliasing is permitted. A foreign,
  stale or incorrectly sized nonnull allocation is not validated by an integer
  check. These are `unsafe` caller obligations, not recoverable input errors.

Name output capacity is at most 255 bytes. Output is not NUL-terminated. A null
output with zero capacity is a size query. On buffer refusal, `written` gives
the required size and output is unchanged; other errors set it to zero. The
caller must protect and wipe successful output. The bridge wraps its returned
temporary name in `Zeroizing<String>` immediately and never logs content or
upstream error descriptions. The reused codec can allocate intermediate name
strings, including before a portable-name error, without explicit wiping;
this slice does not change or claim full erasure of those upstream allocations.
Recoverable Rust unwinds map to a fixed internal status; invalid pointers,
process aborts and out-of-memory termination are outside the normal-return
contract. The bridge installs no process-global panic hook or mutable registry.

## Decode a complete file

`raiun_vault_decode_content` takes one complete rclone ciphertext object and
its expected plaintext length. Obtain the length from metadata that the app
has already admitted for the exact object and version. Never calculate this
expectation from the bytes received in the decode call. The bridge requires a
canonical ciphertext length before decoding and verifies all content tags
with the existing codec. An object of zero plaintext bytes has no tag in
the rclone format, so the bridge rejects it. The limits are 262,144 bytes
of plaintext and 262,240 bytes of ciphertext. This bounds the buffers for
the candidate preview use under `DEV-LIMIT(IOS-020)`.

The separate `raiun_vault_decode_media` entry point authenticates an online
media preview or same-vault file copy. Its limits are 33,554,432 plaintext
bytes and 33,562,656 ciphertext bytes. `raiun_vault_encrypt_scan` accepts an
in-memory scan up to the same plaintext limit. Neither path changes the
original text, draft or saved-file contract.

The bridge clears the full admitted output buffer on entry. It copies
plaintext only after all checks pass and leaves the unused tail at zero.
It sets the written length to zero on error. Oversized and null output
ranges are outside this clearing contract. The Rust plaintext buffer
zeroizes on drop. A C caller must clear its own successful output after use.
The Swift actor uses a synchronous callback with a borrow-only byte view.
It clears its output on success, failure or cancellation. Any copies made
by the callback require separate ownership and clearing. Neither layer
creates a file or sends data.

The checks authenticate content under the verified key and detect a
truncated input against the admitted length. Object identity, the expected
version and account or scene admission belong to the app. The format alone
cannot prove that the server returned the current requested object. The
candidate browser checks the encrypted object's version and reported size
before opening an eligible text preview in memory.

## Validation and provenance

`Cargo.lock` retains the resolved versions and registry checksums from the
Desktop lock for this dependency closure. A lock refresh must be reviewed
with that source; it must not silently update shared crypto dependencies.
The crate declares Rust 1.88 to accommodate that dependency closure; the
current host checks use Rust 1.100. Minimum-version compilation is not verified.
The codec's existing EME attribution remains at
`apps/desktop/crates/raiun-vault/EME-MIT-LICENSE`. All upstream notices and
distribution requirements need to be included before any iOS binary links
this library; this source-only crate makes no App Store acceptance claim.

The tests use the bundled Web-v8 UUID proof and exact Web/Android filename
vectors. They exercise the real KDF and verified codec through the C functions,
failed proof/password refusal, wiping, numeric limits, output ownership and
one-slot close. Pinned Web and rclone file fixtures also cover successful
content decoding and refusal of corrupt and truncated objects. `tests/header_smoke.c` checks the actual C ABI and refusal path.
These tests use only synthetic fixture data.

Run from this directory in an approved isolated environment:

```sh
cargo fmt --check
cargo test --offline --locked
cargo clippy --offline --locked --all-targets -- -D warnings
cargo build --offline --locked
clang -std=c11 -Wall -Wextra -Werror -Iinclude tests/header_smoke.c \
  "${CARGO_TARGET_DIR:-target}/debug/libraiun_ios_vault_bridge.a" \
  -lpthread -ldl -lm -o /tmp/header-smoke
/tmp/header-smoke
```

Linux host results do not validate an Apple target, Swift import, static linking,
scene/account lifecycle, native key disposal, real server or physical device.
Those integration and acceptance stages remain pending.

The Apple ABI check builds the locked bridge for arm64 devices and arm64/x86_64
simulators. It imports the C header into a small Swift library and links it
against each built archive. The check also reads back the device and simulator
slices of an XCFramework and records their hashes. The check exports the validated static libraries and build manifest to the
explicit output directory.
It exercises the [Rust iOS targets](https://doc.rust-lang.org/rustc/platform-support/apple-ios.html)
and [Apple's XCFramework layout](https://developer.apple.com/documentation/xcode/creating-a-multi-platform-binary-framework-bundle).
The App target and verified-session lifecycle are separate integration steps.

`Swift/VaultCodecOwner.swift` supplies an actor-owned handle for one exact
vault and epoch. Its Apple host smoke exercises the real synthetic proof,
filename and content. It checks that the owner refuses corrupt content, a
scope mismatch and access after sealing. The linked app link map checks the
bridge functions the app calls. The content decoder can be removed from the
app binary by dead stripping until the app calls it.

The app must revoke its own account and scene admission before awaiting the
owner, and recheck the epoch before publishing an unlock or decoded output.
The smoke cannot establish these app boundaries.

## Export the validated Apple SDK

On the isolated macOS build host, use Python 3.11 or newer and Xcode 26.6.
Install Rust 1.100.0 and its three iOS targets. Fetch the locked dependencies
before the offline build.

```sh
rustup toolchain install 1.100.0 --target aarch64-apple-ios,aarch64-apple-ios-sim,x86_64-apple-ios
export DEVELOPER_DIR=/Applications/Xcode_26.6.app/Contents/Developer
(cd apps/ios/VaultBridge && cargo +1.100.0 fetch --locked)
python3 apps/ios/scripts/check_vault_bridge_apple.py --output /tmp/raiun-vault-sdk
```

Run these commands from the repository root. Give `--output` a new directory
under an existing directory outside the repository. Use a task-owned parent.
The command refuses an existing output path and preserves it. It writes the
manifest after all other files pass readback checks. Use only a completed
export with a matching manifest.

- `RaiunVaultBridge.xcframework` contains the static arm64 device slice and
  the separate arm64/x86_64 Simulator slice.
- `Notices-v1/` contains the exact registry license and copyright files,
  the project license and notice, the EME MIT notice, and the matching
  Rust toolchain library notices. Its index records the locked versions,
  license expressions, registry checksums and file digests.
- `manifest.json` records the source revision and input digests, Cargo and
  Rust versions, Swift and Xcode versions, iOS SDK versions, slice hashes
  and file digests. It records whether the inputs differ from the commit.

The linked workflow verifies the SDK manifest before staging its notices at
`VaultBridge/Generated/VaultBridgeNotices`, relative to the iOS project.
Xcode's Copy Bundle Resources phase packages that folder. The post-build
check compares each bundled notice with the SDK manifest and verifies that
the link map identifies the vault archive and C entry points. Local linked
development builds use the same generated folder and library build settings
as the workflow.
[Xcode build phases](https://developer.apple.com/documentation/xcode/customizing-the-build-phases-of-a-target)

### Build the linked app for Simulator

On a Mac with Apple silicon, run the following from the repository root after
generating the SDK above. Use the same Xcode for both steps. The generated
notices directory must be fresh for the SDK being used.

```sh
raiun_vault_sdk=/tmp/raiun-vault-sdk
raiun_vault_libraries=$(python3 apps/ios/scripts/verify_linked_vault.py --sdk "$raiun_vault_sdk") &&
  mkdir -p apps/ios/VaultBridge/Generated &&
  test ! -e apps/ios/VaultBridge/Generated/VaultBridgeNotices &&
  ditto "$raiun_vault_sdk/Notices-v1" apps/ios/VaultBridge/Generated/VaultBridgeNotices &&
  xcodebuild -project apps/ios/Raiun.xcodeproj -scheme Raiun -configuration Debug \
    -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO ARCHS=arm64 \
    "RAIUN_VAULT_SIMULATOR_LIBRARY=$(printf '%s\n' "$raiun_vault_libraries" | sed -n '2p')" \
    build-for-testing
```

The same Simulator archive path can be set as `RAIUN_VAULT_SIMULATOR_LIBRARY`
in the Raiun target's local Xcode build settings before selecting a Simulator
and running the app. Keep local build setting changes out of source control.

The optional notices-only command works offline on a development host with
the pinned Rust toolchain and a populated cache. Its toolchain texts come
from that host. It produces no Apple linkage or build evidence.

```sh
python3 apps/ios/scripts/vault_bridge_notices.py --output /tmp/raiun-vault-notices
```


## Encrypt with the verified owner

The writer exposes the existing codec's portable name encoder and
transactional file writer. The edit entry point wipes its admitted input
and creates a new private ciphertext file. It accepts one through 262,144
plaintext bytes. The descriptor entry point borrows a regular source and
accepts an exact length whose ciphertext fits in a signed 64-bit file offset.
The bridge reads one block at a time and creates no plaintext staging file.
Both entry points refuse a destination that already exists. The descriptor
entry point stops between reads on cancellation and removes the incomplete
ciphertext. The Swift owner also checks cancellation after the bridge returns.
The app checks available staging space and session access before upload.
The descriptor entry point has synthetic codec coverage.

## Decrypt to private staging with the verified owner

The file reader authenticates a complete local ciphertext with a trusted,
nonzero plaintext length and a ciphertext length that fits in a signed 64-bit
file offset. It reads a private regular input one block at a time
and writes to a distinct empty, unlinked regular file with permissions
`0600`. The caller keeps both descriptors live and private. The owner
returns only after complete authentication, a size and source stability check,
and its own cancellation check. The app must separately admit the current
account, scene and vault before it reads or publishes any output.

An authentication, cancellation or staging failure discards the admitted plaintext by
truncation. Close the unpublished descriptor on every failure, including
when the app withdraws admission. Unlinked staging and file protection
limit access to partial plaintext. The reader does not promise erasure of
physical disk blocks. A header-only empty object has no authenticated
content block.
