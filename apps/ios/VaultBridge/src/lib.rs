//! Narrow C boundary around the existing verified vault codec. No app admission is implied.

use raiun_vault::{MAX_BIOMETRIC_ENVELOPE_BYTES, VaultCipher, VerifiedVaultSession};
use std::{
    mem::MaybeUninit,
    panic::{AssertUnwindSafe, catch_unwind},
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
const MAX_PLAINTEXT_BYTES: u32 = 2 * CONTENT_BLOCK_BYTES;
const MAX_CIPHERTEXT_BYTES: u32 =
    CONTENT_HEADER_BYTES + MAX_PLAINTEXT_BYTES + 2 * CONTENT_TAG_BYTES;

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
    let output_admitted = !output.is_null() && (1..=MAX_PLAINTEXT_BYTES).contains(&output_capacity);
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
            || encrypted_len > MAX_CIPHERTEXT_BYTES
            || !(1..=MAX_PLAINTEXT_BYTES).contains(&expected_plaintext_len)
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
