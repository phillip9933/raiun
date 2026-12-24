//! Narrow C boundary around the existing verified vault codec. No app admission is implied.

use raiun_vault::{MAX_BIOMETRIC_ENVELOPE_BYTES, VaultCipher, VerifiedVaultSession};
use std::{
    fs::{File, Metadata},
    io::{self, Cursor, Read, Seek, Write},
    mem::MaybeUninit,
    os::{
        fd::{AsRawFd, BorrowedFd, FromRawFd},
        unix::fs::{FileExt, MetadataExt},
    },
    panic::{AssertUnwindSafe, catch_unwind},
    path::Path,
    ptr, slice, str,
};
use zeroize::{Zeroize, Zeroizing};

const OK: i32 = 0;
const INVALID_ARGUMENT: i32 = 1;
const VERIFICATION_FAILED: i32 = 2;
const INVALID_NAME: i32 = 3;
const BUFFER_TOO_SMALL: i32 = 4;
const INTERNAL_ERROR: i32 = 5;
const INVALID_CONTENT: i32 = 6;
const MAX_BIOMETRIC_SCOPE_BYTES: u32 = 4096;
const MAX_BIOMETRIC_WRAPPING_KEY_BYTES: u32 = 32;
const MAX_PASSWORD_BYTES: u32 = 4096;
const MAX_TOKEN_BYTES: u32 = 256;
const MAX_ENCRYPTED_NAME_BYTES: u32 = 3277;
const MAX_NAME_BYTES: u32 = 255;
const CONTENT_HEADER_BYTES: u32 = 32;
const CONTENT_BLOCK_BYTES: u32 = 65_536;
const CONTENT_TAG_BYTES: u32 = 16;
// DEV-LIMIT(IOS-020): bounded in-memory decoding for the candidate preview path.
const MAX_PLAINTEXT_BYTES: u32 = 4 * CONTENT_BLOCK_BYTES;
const MAX_CIPHERTEXT_BYTES: u32 =
    CONTENT_HEADER_BYTES + MAX_PLAINTEXT_BYTES + 4 * CONTENT_TAG_BYTES;
const MAX_SCAN_PLAINTEXT_BYTES: u32 = 32 * 1024 * 1024;

/// Opaque to C. Only successful authenticated unlock can construct this handle.
pub struct RaiunVaultSession {
    session: VerifiedVaultSession,
}

struct PasswordWiper<'a>(&'a mut [u8]);

impl Drop for PasswordWiper<'_> {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

struct WrappingKeyWiper<'a>(&'a mut [u8]);

impl Drop for WrappingKeyWiper<'_> {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

fn status(operation: impl FnOnce() -> Result<(), i32>) -> i32 {
    match catch_unwind(AssertUnwindSafe(operation)) {
        Ok(Ok(())) => OK,
        Ok(Err(code)) => code,
        Err(_) => INTERNAL_ERROR,
    }
}

/// Creates the codec's Web-compatible encrypted integrity proof without returning a key.
///
/// # Safety
/// The admitted password and output ranges and written pointer must be live,
/// writable and disjoint. Admitted password bytes are wiped on every normal return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_make_integrity_proof(
    password: *mut u8,
    password_len: u32,
    output: *mut u8,
    capacity: u32,
    written: *mut u32,
) -> i32 {
    if password.is_null() || !(1..=MAX_PASSWORD_BYTES).contains(&password_len) {
        return INVALID_ARGUMENT;
    }
    // SAFETY: the caller supplies the exclusive writable range of the admitted length.
    let password =
        PasswordWiper(unsafe { slice::from_raw_parts_mut(password, password_len as usize) });
    status(|| {
        if output.is_null() || written.is_null() || !(1..=MAX_TOKEN_BYTES).contains(&capacity) {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: the caller supplies an aligned, independent writable count.
        unsafe { *written = 0 };
        let draft = VaultCipher::from_password(password.0)
            .and_then(VaultCipher::initialize_new_vault)
            .map_err(|_| INTERNAL_ERROR)?;
        let token = draft.integrity_token().as_bytes();
        if token.len() > capacity as usize {
            return Err(BUFFER_TOO_SMALL);
        }
        // SAFETY: the independent caller buffer has capacity for the complete proof.
        unsafe {
            ptr::copy_nonoverlapping(token.as_ptr(), output, token.len());
            *written = token.len() as u32;
        }
        Ok(())
    })
}

/// Derive and authenticate before publishing an opaque owned handle.
///
/// # Safety
/// For admitted lengths, password must be writable for password_len bytes, token readable
/// for token_len bytes and output an aligned writable pointer slot initially containing null.
/// These ranges must not overlap. They must remain live and exclusively owned for this call.
/// Password lengths outside 1..=4096 or null password pointers are rejected without access;
/// the caller must wipe those unadmitted inputs. All admitted password bytes are wiped on
/// normal returns (including other invalid arguments and failed verification).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_unlock(
    password: *mut u8,
    password_len: u32,
    token: *const u8,
    token_len: u32,
    output: *mut *mut RaiunVaultSession,
) -> i32 {
    if password.is_null() || !(1..=MAX_PASSWORD_BYTES).contains(&password_len) {
        return INVALID_ARGUMENT;
    }
    // SAFETY: numeric admission precedes slicing; caller supplies the exclusive writable range.
    let password =
        PasswordWiper(unsafe { slice::from_raw_parts_mut(password, password_len as usize) });
    status(|| {
        if output.is_null() || token.is_null() || !(1..=MAX_TOKEN_BYTES).contains(&token_len) {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: the caller supplies an aligned initialized pointer slot disjoint from inputs.
        if !unsafe { *output }.is_null() {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: token length is bounded and caller supplies the readable immutable range.
        let token = unsafe { slice::from_raw_parts(token, token_len as usize) };
        let token = str::from_utf8(token).map_err(|_| INVALID_ARGUMENT)?;
        let cipher = VaultCipher::from_password(password.0).map_err(|_| VERIFICATION_FAILED)?;
        let session = cipher
            .verify_and_unlock(token)
            .map_err(|_| VERIFICATION_FAILED)?;
        let owned = Box::new(RaiunVaultSession { session });
        // SAFETY: output remains exclusively writable; no fallible work follows ownership transfer.
        unsafe {
            *output = Box::into_raw(owned);
        }
        Ok(())
    })
}

/// Seal the verified session key inside Rust using an ephemeral caller-owned wrapping key.
///
/// # Safety
/// The session must be live and serialized by its single owner. The wrapping key must be a
/// writable 32-byte range; it is wiped on every normal return, including other argument errors.
/// Scope and token are immutable bounded byte ranges; output is a writable range up to the
/// documented envelope maximum; written is a disjoint aligned writable u32. Every range and
/// the session must be live and mutually disjoint. The output is ciphertext and need not be
/// treated as secret. This operation establishes no app, account, scene, or Keychain policy.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_seal_biometric_key(
    session: *const RaiunVaultSession,
    wrapping_key: *mut u8,
    wrapping_key_len: u32,
    scope: *const u8,
    scope_len: u32,
    token: *const u8,
    token_len: u32,
    output: *mut u8,
    output_capacity: u32,
    written: *mut u32,
) -> i32 {
    if !written.is_null() {
        // SAFETY: caller supplies a disjoint aligned writable length slot.
        unsafe { *written = 0 };
    }
    if wrapping_key.is_null() || wrapping_key_len != MAX_BIOMETRIC_WRAPPING_KEY_BYTES {
        return INVALID_ARGUMENT;
    }
    // SAFETY: exact admitted key length; caller supplies the exclusive writable range.
    let wrapping_key = WrappingKeyWiper(unsafe {
        slice::from_raw_parts_mut(wrapping_key, wrapping_key_len as usize)
    });
    status(|| {
        if written.is_null()
            || session.is_null()
            || scope.is_null()
            || !(1..=MAX_BIOMETRIC_SCOPE_BYTES).contains(&scope_len)
            || token.is_null()
            || !(1..=MAX_TOKEN_BYTES).contains(&token_len)
            || output.is_null()
            || output_capacity == 0
            || output_capacity as usize > MAX_BIOMETRIC_ENVELOPE_BYTES
        {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: lengths are bounded and caller guarantees input ranges are disjoint/live.
        let scope = unsafe { slice::from_raw_parts(scope, scope_len as usize) };
        let token = unsafe { slice::from_raw_parts(token, token_len as usize) };
        let token = str::from_utf8(token).map_err(|_| INVALID_ARGUMENT)?;
        // SAFETY: the sole live session is retained and serialized by its owner.
        let session = unsafe { &*session };
        let envelope = session
            .session
            .seal_biometric_key(wrapping_key.0, scope, token)
            .map_err(|_| VERIFICATION_FAILED)?;
        unsafe { *written = envelope.len() as u32 };
        if envelope.len() > output_capacity as usize {
            return Err(BUFFER_TOO_SMALL);
        }
        // SAFETY: output capacity was checked; ciphertext does not alias admitted inputs.
        unsafe { ptr::copy_nonoverlapping(envelope.as_ptr(), output, envelope.len()) };
        Ok(())
    })
}

/// Open a sealed verified session after an external protected-key read.
///
/// # Safety
/// The wrapping key must be a writable 32-byte range and is wiped on every normal return,
/// including other argument errors. Envelope, scope and token are immutable bounded byte
/// ranges; output is an aligned writable pointer slot initially containing NULL. All ranges
/// must be live, disjoint and exclusive where writable. Success transfers one opaque handle.
/// This operation does not establish app, account, scene, or Keychain policy.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_open_biometric_key(
    envelope: *const u8,
    envelope_len: u32,
    wrapping_key: *mut u8,
    wrapping_key_len: u32,
    expected_scope: *const u8,
    scope_len: u32,
    token: *const u8,
    token_len: u32,
    output: *mut *mut RaiunVaultSession,
) -> i32 {
    if wrapping_key.is_null() || wrapping_key_len != MAX_BIOMETRIC_WRAPPING_KEY_BYTES {
        return INVALID_ARGUMENT;
    }
    // SAFETY: exact admitted key length; caller supplies the exclusive writable range.
    let wrapping_key = WrappingKeyWiper(unsafe {
        slice::from_raw_parts_mut(wrapping_key, wrapping_key_len as usize)
    });
    status(|| {
        if envelope.is_null()
            || envelope_len as usize > MAX_BIOMETRIC_ENVELOPE_BYTES
            || expected_scope.is_null()
            || !(1..=MAX_BIOMETRIC_SCOPE_BYTES).contains(&scope_len)
            || token.is_null()
            || !(1..=MAX_TOKEN_BYTES).contains(&token_len)
            || output.is_null()
        {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: output is the caller's initialized exclusive slot.
        if !unsafe { *output }.is_null() {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: lengths are bounded and caller guarantees input ranges are disjoint/live.
        let envelope = unsafe { slice::from_raw_parts(envelope, envelope_len as usize) };
        let scope = unsafe { slice::from_raw_parts(expected_scope, scope_len as usize) };
        let token = unsafe { slice::from_raw_parts(token, token_len as usize) };
        let token = str::from_utf8(token).map_err(|_| INVALID_ARGUMENT)?;
        let session =
            VerifiedVaultSession::open_biometric_key(envelope, wrapping_key.0, scope, token)
                .map_err(|_| VERIFICATION_FAILED)?;
        let owned = Box::new(RaiunVaultSession { session });
        // SAFETY: successful verification is complete and no fallible work follows ownership transfer.
        unsafe { *output = Box::into_raw(owned) };
        Ok(())
    })
}

/// Decode one component, never a path. The session and encoded name are not mutated.
///
/// # Safety
/// session must be a live handle returned by unlock, not being closed or used concurrently.
/// For admitted lengths, encrypted must be readable for encrypted_len bytes. written must be
/// an aligned writable u32. If output_capacity is nonzero, output must be writable for that
/// many bytes; it may be null only at capacity zero. All ranges must be live and disjoint
/// from each other and the session. A successful output is UTF-8, not NUL-terminated.
/// The caller owns and must protect/wipe output. No output bytes change on failure.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_decode_name(
    session: *const RaiunVaultSession,
    encrypted: *const u8,
    encrypted_len: u32,
    output: *mut u8,
    output_capacity: u32,
    written: *mut u32,
) -> i32 {
    if written.is_null() {
        return INVALID_ARGUMENT;
    }
    // SAFETY: the caller supplies the disjoint aligned writable length slot.
    unsafe {
        *written = 0;
    }
    status(|| {
        if session.is_null()
            || encrypted.is_null()
            || !(1..=MAX_ENCRYPTED_NAME_BYTES).contains(&encrypted_len)
            || output_capacity > MAX_NAME_BYTES
            || (output.is_null() && output_capacity != 0)
        {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: bounded input length and live immutable session are caller guarantees.
        let encrypted = unsafe { slice::from_raw_parts(encrypted, encrypted_len as usize) };
        let encrypted = str::from_utf8(encrypted).map_err(|_| INVALID_NAME)?;
        // SAFETY: only unlock creates the live session; the owning actor serializes use/close.
        let session = unsafe { &*session };
        let name = Zeroizing::new(
            session
                .session
                .decrypt_name(encrypted)
                .map_err(|_| INVALID_NAME)?,
        );
        if name.len() > MAX_NAME_BYTES as usize {
            return Err(INVALID_NAME);
        }
        // SAFETY: written remains exclusively writable, even for a size-only query.
        unsafe {
            *written = name.len() as u32;
        }
        if name.len() > output_capacity as usize {
            return Err(BUFFER_TOO_SMALL);
        }
        // SAFETY: capacity was checked and output is disjoint from the temporary UTF-8 bytes.
        unsafe {
            ptr::copy_nonoverlapping(name.as_ptr(), output, name.len());
        }
        Ok(())
    })
}

/// Decode a complete nonempty rclone file after it passes every authentication check.
///
/// # Safety
/// The session must be live and exclusively serialized by its owner. The admitted input
/// and output ranges, session and aligned written slot must be live and disjoint.
/// The output may be uninitialized. The caller must wipe successful plaintext after use.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_decode_content(
    session: *const RaiunVaultSession,
    encrypted: *const u8,
    encrypted_len: u32,
    expected_plaintext_len: u32,
    output: *mut u8,
    output_capacity: u32,
    written: *mut u32,
) -> i32 {
    // SAFETY: forward the caller's disjoint ranges and serialized session unchanged.
    unsafe {
        decode_bounded::<MAX_PLAINTEXT_BYTES>(
            session,
            encrypted,
            encrypted_len,
            expected_plaintext_len,
            output,
            output_capacity,
            written,
        )
    }
}

/// Decode a bounded online PDF or image with the same authentication and wipe rules.
///
/// # Safety
/// The caller must meet the requirements of `raiun_vault_decode_content`, with
/// live output storage for the entire declared media capacity (up to 32 MiB).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_decode_media(
    session: *const RaiunVaultSession,
    encrypted: *const u8,
    encrypted_len: u32,
    expected_plaintext_len: u32,
    output: *mut u8,
    output_capacity: u32,
    written: *mut u32,
) -> i32 {
    // SAFETY: forward the caller's disjoint ranges and serialized session unchanged.
    unsafe {
        decode_bounded::<MAX_SCAN_PLAINTEXT_BYTES>(
            session,
            encrypted,
            encrypted_len,
            expected_plaintext_len,
            output,
            output_capacity,
            written,
        )
    }
}

unsafe fn decode_bounded<const LIMIT: u32>(
    session: *const RaiunVaultSession,
    encrypted: *const u8,
    encrypted_len: u32,
    expected_plaintext_len: u32,
    output: *mut u8,
    output_capacity: u32,
    written: *mut u32,
) -> i32 {
    let maximum_ciphertext = if LIMIT == MAX_PLAINTEXT_BYTES {
        MAX_CIPHERTEXT_BYTES
    } else {
        CONTENT_HEADER_BYTES + LIMIT + LIMIT.div_ceil(CONTENT_BLOCK_BYTES) * CONTENT_TAG_BYTES
    };
    let output_admitted = !output.is_null() && (1..=LIMIT).contains(&output_capacity);
    if output_admitted {
        // SAFETY: the caller supplies the exclusive range. Its initial bytes need not be initialized.
        let output_bytes = unsafe {
            slice::from_raw_parts_mut(output.cast::<MaybeUninit<u8>>(), output_capacity as usize)
        };
        output_bytes.zeroize();
    }
    if written.is_null() {
        return INVALID_ARGUMENT;
    }
    // SAFETY: the caller supplies a disjoint aligned writable length slot.
    unsafe { *written = 0 };
    status(|| {
        if !output_admitted
            || session.is_null()
            || encrypted.is_null()
            || encrypted_len > maximum_ciphertext
            || !(1..=LIMIT).contains(&expected_plaintext_len)
        {
            return Err(INVALID_ARGUMENT);
        }

        let blocks = expected_plaintext_len.div_ceil(CONTENT_BLOCK_BYTES);
        let expected_encrypted_len =
            CONTENT_HEADER_BYTES + expected_plaintext_len + blocks * CONTENT_TAG_BYTES;
        if encrypted_len != expected_encrypted_len {
            return Err(INVALID_CONTENT);
        }
        if expected_plaintext_len > output_capacity {
            return Err(BUFFER_TOO_SMALL);
        }

        // SAFETY: lengths are bounded and the caller supplies a live readable range and session.
        let mut encrypted = unsafe { slice::from_raw_parts(encrypted, encrypted_len as usize) };
        let session = unsafe { &*session };
        let expected_len = u64::from(expected_plaintext_len);
        let plaintext = session
            .session
            .decrypt_file_to_bytes(&mut encrypted, expected_len, expected_len)
            .map_err(|_| INVALID_CONTENT)?;

        // SAFETY: the complete authenticated output fits the disjoint caller range. Publication
        // starts only after full verification, and no fallible work follows the copy.
        unsafe {
            ptr::copy_nonoverlapping(plaintext.as_ptr(), output, plaintext.len());
            *written = expected_plaintext_len;
        }
        Ok(())
    })
}

/// Encode one portable filename component without publishing partial output.
///
/// # Safety
/// The live session and bounded input, output and written ranges must be
/// disjoint. The owner serializes all calls. Output may be null at capacity zero.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_encode_name(
    session: *const RaiunVaultSession,
    name: *const u8,
    name_len: u32,
    output: *mut u8,
    output_capacity: u32,
    written: *mut u32,
) -> i32 {
    if written.is_null() {
        return INVALID_ARGUMENT;
    }
    // SAFETY: caller owns the aligned length slot.
    unsafe { *written = 0 };
    status(|| {
        if session.is_null()
            || name.is_null()
            || !(1..=MAX_NAME_BYTES).contains(&name_len)
            || output_capacity > MAX_ENCRYPTED_NAME_BYTES
            || (output.is_null() && output_capacity != 0)
        {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: caller supplies a live bounded range and serialized session.
        let name = unsafe { slice::from_raw_parts(name, name_len as usize) };
        let name = str::from_utf8(name).map_err(|_| INVALID_NAME)?;
        let session = unsafe { &*session };
        let encoded = session
            .session
            .encrypt_name(name)
            .map_err(|_| INVALID_NAME)?;
        if encoded.len() > MAX_ENCRYPTED_NAME_BYTES as usize {
            return Err(INTERNAL_ERROR);
        }
        // SAFETY: written is the exclusive caller-owned slot.
        unsafe { *written = encoded.len() as u32 };
        if encoded.len() > output_capacity as usize {
            return Err(BUFFER_TOO_SMALL);
        }
        // SAFETY: caller supplies sufficient disjoint writable output.
        unsafe { ptr::copy_nonoverlapping(encoded.as_ptr(), output, encoded.len()) };
        Ok(())
    })
}

/// Encrypt a bounded plaintext buffer into a new transactional destination.
///
/// # Safety
/// Admitted plaintext is exclusive and is wiped on every normal return.
/// All other ranges must be live, disjoint and of the declared sizes. The
/// caller owns the private destination directory and serializes session use.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_encrypt_content(
    session: *const RaiunVaultSession,
    plaintext: *mut u8,
    plaintext_len: u32,
    path: *const u8,
    path_len: u32,
    written: *mut u64,
) -> i32 {
    // SAFETY: preserve the bounded text writer's existing input contract.
    unsafe {
        encrypt_memory(
            session,
            plaintext,
            plaintext_len,
            path,
            path_len,
            written,
            MAX_PLAINTEXT_BYTES,
        )
    }
}

/// Encrypt a bounded scanner buffer without a plaintext source file.
///
/// # Safety
/// The ranges and caller-owned directory obey the same contract as
/// `raiun_vault_encrypt_content`. An admitted plaintext buffer is wiped.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_encrypt_scan(
    session: *const RaiunVaultSession,
    plaintext: *mut u8,
    plaintext_len: u32,
    path: *const u8,
    path_len: u32,
    written: *mut u64,
) -> i32 {
    // SAFETY: the caller owns the buffer and all ranges; use the scanner's output bound.
    unsafe {
        encrypt_memory(
            session,
            plaintext,
            plaintext_len,
            path,
            path_len,
            written,
            MAX_SCAN_PLAINTEXT_BYTES,
        )
    }
}

unsafe fn encrypt_memory(
    session: *const RaiunVaultSession,
    plaintext: *mut u8,
    plaintext_len: u32,
    path: *const u8,
    path_len: u32,
    written: *mut u64,
    maximum: u32,
) -> i32 {
    if plaintext.is_null() || !(1..=maximum).contains(&plaintext_len) {
        if !written.is_null() {
            // SAFETY: caller supplies the exclusive aligned length slot.
            unsafe { *written = 0 };
        }
        return INVALID_ARGUMENT;
    }
    // SAFETY: admitted plaintext is a live exclusive caller-owned range.
    let plaintext =
        PasswordWiper(unsafe { slice::from_raw_parts_mut(plaintext, plaintext_len as usize) });
    if written.is_null() {
        return INVALID_ARGUMENT;
    }
    // SAFETY: caller supplies the exclusive aligned length slot.
    unsafe { *written = 0 };
    status(|| {
        if session.is_null() || path.is_null() || !(1..=4096).contains(&path_len) {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: caller supplies a live bounded path and serialized session.
        let path = unsafe { slice::from_raw_parts(path, path_len as usize) };
        let path = str::from_utf8(path).map_err(|_| INVALID_ARGUMENT)?;
        if path.contains('\0') || !Path::new(path).is_absolute() {
            return Err(INVALID_ARGUMENT);
        }
        let session = unsafe { &*session };
        let mut input = Cursor::new(&*plaintext.0);
        session
            .session
            .encrypt_file_transactional(
                &mut input,
                Path::new(path),
                u64::from(plaintext_len),
                u64::from(maximum),
            )
            .map_err(|_| INTERNAL_ERROR)?;
        let length = u64::from(CONTENT_HEADER_BYTES)
            + u64::from(plaintext_len)
            + u64::from(plaintext_len.div_ceil(CONTENT_BLOCK_BYTES) * CONTENT_TAG_BYTES);
        // SAFETY: caller owns the aligned length slot.
        unsafe { *written = length };
        Ok(())
    })
}

/// Reads without changing the borrowed descriptor's shared file position.
struct PositionedReader {
    file: File,
    offset: u64,
    expected: u64,
    is_cancelled: Option<extern "C" fn() -> i32>,
}

fn framed_file_len(plaintext_len: u64) -> Option<u64> {
    let tags = plaintext_len
        .div_ceil(u64::from(CONTENT_BLOCK_BYTES))
        .checked_mul(u64::from(CONTENT_TAG_BYTES))?;
    let framed = u64::from(CONTENT_HEADER_BYTES)
        .checked_add(plaintext_len)?
        .checked_add(tags)?;
    (framed <= i64::MAX as u64).then_some(framed)
}

impl Read for PositionedReader {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if buffer.is_empty() {
            return Ok(0);
        }
        if self.is_cancelled.is_some_and(|check| check() != 0) {
            // Interrupted would instruct the caller to retry the read.
            return Err(io::Error::other("vault transfer cancelled"));
        }
        if self.offset == self.expected {
            // The codec checks for EOF after the declared bytes. Reject a
            // changed size before the transactional writer can publish.
            if self.file.metadata()?.len() != self.expected {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "source size changed",
                ));
            }
            return Ok(0);
        }
        let count = (self.expected - self.offset).min(buffer.len() as u64) as usize;
        let read = self.file.read_at(&mut buffer[..count], self.offset)?;
        self.offset += read as u64;
        Ok(read)
    }
}

/// Encrypt a regular file through a borrowed descriptor into a new destination.
///
/// # Safety
/// The descriptor must remain open and refer to the same file until return.
/// The caller serializes session use and owns the private destination directory.
/// Path and written ranges must be live and disjoint.
/// The optional callback must not make other calls on this session or unwind.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_encrypt_file(
    session: *const RaiunVaultSession,
    descriptor: i32,
    expected_len: u64,
    path: *const u8,
    path_len: u32,
    is_cancelled: Option<extern "C" fn() -> i32>,
    written: *mut u64,
) -> i32 {
    if written.is_null() {
        return INVALID_ARGUMENT;
    }
    // SAFETY: caller supplies the exclusive aligned length slot.
    unsafe { *written = 0 };
    status(|| {
        if session.is_null() || descriptor < 0 || path.is_null() || !(1..=4096).contains(&path_len)
        {
            return Err(INVALID_ARGUMENT);
        }
        let length = framed_file_len(expected_len).ok_or(INVALID_ARGUMENT)?;
        // SAFETY: caller supplies a live bounded path and serialized session.
        let path = unsafe { slice::from_raw_parts(path, path_len as usize) };
        let path = str::from_utf8(path).map_err(|_| INVALID_ARGUMENT)?;
        if path.contains('\0') || !Path::new(path).is_absolute() {
            return Err(INVALID_ARGUMENT);
        }
        // SAFETY: the caller keeps the descriptor live for the entire call.
        // Duplicate it so the caller retains ownership on every return.
        let borrowed = unsafe { BorrowedFd::borrow_raw(descriptor) };
        let owned = borrowed
            .try_clone_to_owned()
            .map_err(|_| INVALID_ARGUMENT)?;
        let mut file = File::from(owned);
        let metadata = file.metadata().map_err(|_| INVALID_ARGUMENT)?;
        if !metadata.is_file()
            || metadata.len() != expected_len
            || file.stream_position().map_err(|_| INVALID_ARGUMENT)? != 0
        {
            return Err(INVALID_ARGUMENT);
        }
        let mut input = PositionedReader {
            file,
            offset: 0,
            expected: expected_len,
            is_cancelled,
        };
        let session = unsafe { &*session };
        session
            .session
            .encrypt_file_transactional(&mut input, Path::new(path), expected_len, expected_len)
            .map_err(|_| INTERNAL_ERROR)?;
        // SAFETY: caller owns the aligned length slot.
        unsafe { *written = length };
        Ok(())
    })
}

struct PrivateOutput {
    file: File,
    offset: u64,
    verified: bool,
}

impl Write for PrivateOutput {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let count = self.file.write_at(bytes, self.offset)?;
        self.offset += count as u64;
        Ok(count)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

impl Drop for PrivateOutput {
    fn drop(&mut self) {
        if !self.verified {
            // Only admitted, unlinked staging can reach this guard. The
            // caller must close both descriptors after any failure.
            let _ = self.file.set_len(0);
        }
    }
}

fn duplicate_file(descriptor: i32) -> Result<File, i32> {
    // SAFETY: fcntl validates the integer descriptor and returns a new owned one.
    let duplicate = unsafe { libc::fcntl(descriptor, libc::F_DUPFD_CLOEXEC, 0) };
    if duplicate < 0 {
        return Err(INVALID_ARGUMENT);
    }
    // SAFETY: the successful fcntl returned a new descriptor owned by this call.
    Ok(unsafe { File::from_raw_fd(duplicate) })
}

fn descriptor_flags(file: &File) -> Result<i32, i32> {
    // SAFETY: the file owns a live descriptor for this read-only flag query.
    let flags = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETFL) };
    if flags < 0 {
        Err(INVALID_ARGUMENT)
    } else {
        Ok(flags)
    }
}

fn owner_only_regular(metadata: &Metadata, owner: u32) -> bool {
    metadata.is_file() && metadata.uid() == owner && metadata.mode() & 0o7077 == 0
}

fn unchanged_ciphertext(before: &Metadata, current: &Metadata) -> bool {
    before.len() == current.len()
        && before.ctime() == current.ctime()
        && before.ctime_nsec() == current.ctime_nsec()
        && before.mtime() == current.mtime()
        && before.mtime_nsec() == current.mtime_nsec()
}

/// Authenticate the complete ciphertext before releasing its private plaintext stage.
///
/// # Safety
/// The caller keeps the session, both descriptors and the exclusive aligned
/// length slot live for the whole call. It serializes use of the session
/// and does not read, publish or share the private output while decoding.
/// The optional callback must not make other calls on this session or unwind.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_decrypt_file(
    session: *const RaiunVaultSession,
    ciphertext: i32,
    expected_len: u64,
    private_output: i32,
    is_cancelled: Option<extern "C" fn() -> i32>,
    written: *mut u64,
) -> i32 {
    if written.is_null() {
        return INVALID_ARGUMENT;
    }
    // SAFETY: caller supplies the exclusive aligned length slot.
    unsafe { *written = 0 };
    status(|| {
        if session.is_null() || ciphertext == private_output || expected_len == 0 {
            return Err(INVALID_ARGUMENT);
        }
        let ciphertext_len = framed_file_len(expected_len).ok_or(INVALID_ARGUMENT)?;
        let mut input = duplicate_file(ciphertext)?;
        let mut output = duplicate_file(private_output)?;
        let input_stat = input.metadata().map_err(|_| INVALID_ARGUMENT)?;
        let output_stat = output.metadata().map_err(|_| INVALID_ARGUMENT)?;
        let input_flags = descriptor_flags(&input)?;
        let output_flags = descriptor_flags(&output)?;
        // SAFETY: geteuid requires no arguments and accesses no caller memory.
        let owner = unsafe { libc::geteuid() };
        if !owner_only_regular(&input_stat, owner)
            || input_stat.nlink() > 1
            || input_stat.len() != ciphertext_len
            || input_flags & libc::O_ACCMODE == libc::O_WRONLY
            || !owner_only_regular(&output_stat, owner)
            || output_stat.mode() & 0o777 != 0o600
            || output_stat.nlink() != 0
            || output_stat.len() != 0
            || output_flags & libc::O_ACCMODE == libc::O_RDONLY
            || output_flags & libc::O_APPEND != 0
            || (input_stat.dev(), input_stat.ino()) == (output_stat.dev(), output_stat.ino())
            || input.stream_position().map_err(|_| INVALID_ARGUMENT)? != 0
            || output.stream_position().map_err(|_| INVALID_ARGUMENT)? != 0
        {
            return Err(INVALID_ARGUMENT);
        }
        let mut input = PositionedReader {
            file: input,
            offset: 0,
            expected: ciphertext_len,
            is_cancelled,
        };
        let mut output = PrivateOutput {
            file: output,
            offset: 0,
            verified: false,
        };
        // SAFETY: the caller keeps the verified session live and serializes its use.
        let session = unsafe { &*session };
        let count = session
            .session
            .decrypt_file_to_private_writer(&mut input, &mut output, expected_len, expected_len)
            .map_err(|_| INVALID_CONTENT)?;
        let ciphertext_after = input.file.metadata().map_err(|_| INVALID_CONTENT)?;
        let output_after = output.file.metadata().map_err(|_| INTERNAL_ERROR)?;
        if count != expected_len
            || output.offset != count
            || output_after.len() != count
            || output_after.nlink() != 0
            || !owner_only_regular(&output_after, owner)
            || output_after.mode() & 0o777 != 0o600
            || !unchanged_ciphertext(&input_stat, &ciphertext_after)
        {
            return Err(INVALID_CONTENT);
        }
        output.verified = true;
        // SAFETY: caller supplies the exclusive aligned length slot.
        unsafe { *written = count };
        Ok(())
    })
}

/// Consume the sole owned handle. Closing the same now-null slot again is harmless.
///
/// # Safety
/// owned must be an aligned exclusively writable pointer slot. Its value must be null or
/// exactly one still-live pointer from unlock, with no concurrent/in-flight operation.
/// The actor must clear all aliases before closing; copying a handle does not copy ownership.
/// Passing a freed or foreign nonnull pointer is undefined behavior, not a recoverable status.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn raiun_vault_close(owned: *mut *mut RaiunVaultSession) -> i32 {
    if owned.is_null() {
        return INVALID_ARGUMENT;
    }
    status(|| {
        // SAFETY: caller owns the slot and its unique live allocation. Clear the slot first.
        let value = unsafe { ptr::replace(owned, ptr::null_mut()) };
        if !value.is_null() {
            // SAFETY: every nonnull owned value came from Box::into_raw exactly once.
            drop(unsafe { Box::from_raw(value) });
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests;
