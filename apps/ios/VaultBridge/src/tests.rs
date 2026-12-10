use super::*;

const TOKEN: &str =
    include_str!("../../../desktop/crates/raiun-vault/tests/fixtures/web-integrity-token.b64");

struct Owned(*mut RaiunVaultSession);

impl Drop for Owned {
    fn drop(&mut self) {
        // SAFETY: tests retain one owning slot and finish all synchronous uses before drop.
        assert_eq!(unsafe { raiun_vault_close(&mut self.0) }, OK);
    }
}

fn unlocked() -> Owned {
    let mut password = *b"potato";
    let mut session = ptr::null_mut();
    let token = TOKEN.trim().as_bytes();
    // SAFETY: fixed disjoint test buffers and an exclusively owned initialized null slot.
    assert_eq!(
        unsafe {
            raiun_vault_unlock(
                password.as_mut_ptr(),
                6,
                token.as_ptr(),
                token.len() as u32,
                &mut session,
            )
        },
        OK
    );
    assert_eq!(password, [0; 6]);
    assert!(!session.is_null());
    Owned(session)
}

fn decode(session: &Owned, encrypted: &[u8], output: &mut [u8], written: &mut u32) -> i32 {
    // SAFETY: the sole live session is retained, with disjoint fixed-size caller-owned buffers.
    unsafe {
        raiun_vault_decode_name(
            session.0,
            encrypted.as_ptr(),
            encrypted.len() as u32,
            output.as_mut_ptr(),
            output.len() as u32,
            written,
        )
    }
}

fn biometric_scope() -> &'static [u8] {
    b"version=1\0account=synthetic\0server=https://cloud.invalid\0space=drive\0root=vault"
}

fn seal_biometric(session: &Owned, key: &mut [u8; 32], output: &mut [u8]) -> (i32, u32) {
    let scope = biometric_scope();
    let token = TOKEN.trim().as_bytes();
    let mut written = 0;
    // SAFETY: one live session and disjoint bounded synthetic test buffers; key/output are mutable.
    let result = unsafe {
        raiun_vault_seal_biometric_key(
            session.0,
            key.as_mut_ptr(),
            key.len() as u32,
            scope.as_ptr(),
            scope.len() as u32,
            token.as_ptr(),
            token.len() as u32,
            output.as_mut_ptr(),
            output.len() as u32,
            &mut written,
        )
    };
    (result, written)
}

fn open_biometric(
    envelope: &[u8],
    key: &mut [u8; 32],
    scope: &[u8],
    token: &[u8],
) -> (*mut RaiunVaultSession, i32) {
    let mut opened = ptr::null_mut();
    // SAFETY: test inputs are bounded, immutable, disjoint from the mutable key and NULL output slot.
    let result = unsafe {
        raiun_vault_open_biometric_key(
            envelope.as_ptr(),
            envelope.len() as u32,
            key.as_mut_ptr(),
            key.len() as u32,
            scope.as_ptr(),
            scope.len() as u32,
            token.as_ptr(),
            token.len() as u32,
            &mut opened,
        )
    };
    (opened, result)
}

#[test]
fn biometric_seal_reopens_only_exact_scope_and_current_token() {
    let session = unlocked();
    let mut key = [0x4b; 32];
    let mut output = [0; MAX_BIOMETRIC_ENVELOPE_BYTES];
    let (result, written) = seal_biometric(&session, &mut key, &mut output);
    assert_eq!(result, OK);
    assert_eq!(key, [0; 32]);
    assert!((1..=MAX_BIOMETRIC_ENVELOPE_BYTES as u32).contains(&written));
    let envelope = &output[..written as usize];

    let mut restore_key = [0x4b; 32];
    let (opened, result) = open_biometric(
        envelope,
        &mut restore_key,
        biometric_scope(),
        TOKEN.trim().as_bytes(),
    );
    assert_eq!(result, OK);
    assert_eq!(restore_key, [0; 32]);
    assert!(!opened.is_null());
    let reopened = Owned(opened);
    let mut name = [0; 255];
    let mut name_len = 0;
    assert_eq!(
        decode(
            &session,
            b"9cmn80lns8obm4t3koceogil20",
            &mut name,
            &mut name_len
        ),
        OK
    );
    assert_eq!(&name[..name_len as usize], b"1");
    name.zeroize();
    assert_eq!(
        decode(
            &reopened,
            b"9cmn80lns8obm4t3koceogil20",
            &mut name,
            &mut name_len
        ),
        OK
    );
    assert_eq!(&name[..name_len as usize], b"1");
    name.zeroize();
    drop(reopened);
    output.zeroize();
}

#[test]
fn biometric_open_rejects_wrong_key_scope_token_and_tampered_record() {
    let session = unlocked();
    let mut key = [0x31; 32];
    let mut output = [0; MAX_BIOMETRIC_ENVELOPE_BYTES];
    let (result, written) = seal_biometric(&session, &mut key, &mut output);
    assert_eq!(result, OK);
    assert_eq!(key, [0; 32]);
    let envelope = &output[..written as usize];

    for (attempt_key, scope, token) in [
        ([0x30; 32], biometric_scope(), TOKEN.trim().as_bytes()),
        (
            [0x31; 32],
            b"another-root".as_slice(),
            TOKEN.trim().as_bytes(),
        ),
        (
            [0x31; 32],
            biometric_scope(),
            b"different-current-token".as_slice(),
        ),
    ] {
        let mut attempt_key = attempt_key;
        let (opened, result) = open_biometric(envelope, &mut attempt_key, scope, token);
        assert_eq!(result, VERIFICATION_FAILED);
        assert!(opened.is_null());
        assert_eq!(attempt_key, [0; 32]);
    }

    let mut tampered = envelope.to_vec();
    let last = tampered.len() - 1;
    tampered[last] ^= 1;
    let mut attempt_key = [0x31; 32];
    let (opened, result) = open_biometric(
        &tampered,
        &mut attempt_key,
        biometric_scope(),
        TOKEN.trim().as_bytes(),
    );
    assert_eq!(result, VERIFICATION_FAILED);
    assert!(opened.is_null());
    assert_eq!(attempt_key, [0; 32]);
    tampered.zeroize();
    output.zeroize();
}

#[test]
fn biometric_seal_wipes_key_even_when_output_is_too_small() {
    let session = unlocked();
    let mut key = [0x72; 32];
    let mut output = [0xa5; 4];
    let (result, written) = seal_biometric(&session, &mut key, &mut output);
    assert_eq!(result, BUFFER_TOO_SMALL);
    assert!(written > output.len() as u32);
    assert_eq!(key, [0; 32]);
    assert_eq!(output, [0xa5; 4]);
}

#[test]
fn authenticated_web_session_decodes_pinned_names_into_caller_buffer() {
    let session = unlocked();
    // Exact existing Web-v8 manifest and Android known-answer names, including Unicode bytes.
    for (encrypted, plain) in [
        ("9cmn80lns8obm4t3koceogil20", "1"),
        ("m9t62nq5a92ncslf90dorqurss", "写真🗃️"),
        ("um9jr7t436jbmsgpub5sfni4qk", "folder"),
        ("ap8un5letkkhetgjpn9528qi4c", "école.txt"),
    ] {
        let mut output = [0xa5; 255];
        let mut written = 99;
        assert_eq!(
            decode(&session, encrypted.as_bytes(), &mut output, &mut written),
            OK
        );
        assert_eq!(&output[..written as usize], plain.as_bytes());
        assert!(output[written as usize..].iter().all(|byte| *byte == 0xa5));
        output.zeroize();
    }
}

#[test]
fn wrong_password_bad_proof_and_header_only_never_publish_session() {
    for (password, token) in [
        (b"wrong!".as_slice(), TOKEN.trim()),
        (b"potato".as_slice(), "not-base64"),
        // Exact pinned Web-v8 web-0.bin: no authenticated UUID means no proof.
        (
            b"potato".as_slice(),
            "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxg=",
        ),
    ] {
        let mut password = password.to_vec();
        let mut session = ptr::null_mut();
        // SAFETY: initialized disjoint input buffers and null output slot.
        let result = unsafe {
            raiun_vault_unlock(
                password.as_mut_ptr(),
                password.len() as u32,
                token.as_ptr(),
                token.len() as u32,
                &mut session,
            )
        };
        assert_eq!(result, VERIFICATION_FAILED);
        assert!(session.is_null());
        assert!(password.iter().all(|byte| *byte == 0));
    }
}

#[test]
fn invalid_utf8_and_invalid_other_arguments_wipe_admitted_password() {
    let token = TOKEN.trim().as_bytes();
    let mut password = [0xff, 0x80];
    let mut session = ptr::null_mut();
    // SAFETY: fixed live buffers, with deliberately invalid UTF-8 content only.
    assert_eq!(
        unsafe {
            raiun_vault_unlock(
                password.as_mut_ptr(),
                2,
                token.as_ptr(),
                token.len() as u32,
                &mut session,
            )
        },
        VERIFICATION_FAILED
    );
    assert_eq!(password, [0, 0]);
    assert!(session.is_null());
    for bad_token_length in [0, MAX_TOKEN_BYTES + 1] {
        let mut password = *b"potato";
        // SAFETY: rejected token lengths are checked without dereferencing the unused pointer.
        assert_eq!(
            unsafe {
                raiun_vault_unlock(
                    password.as_mut_ptr(),
                    6,
                    ptr::NonNull::<u8>::dangling().as_ptr(),
                    bad_token_length,
                    &mut session,
                )
            },
            INVALID_ARGUMENT
        );
        assert_eq!(password, [0; 6]);
    }
    let mut password = *b"potato";
    // SAFETY: a null output slot is rejected; the admitted password range remains live/writable.
    assert_eq!(
        unsafe {
            raiun_vault_unlock(
                password.as_mut_ptr(),
                6,
                token.as_ptr(),
                token.len() as u32,
                ptr::null_mut(),
            )
        },
        INVALID_ARGUMENT
    );
    assert_eq!(password, [0; 6]);
}

#[test]
fn rejected_numeric_bounds_do_not_slice_unadmitted_ranges() {
    let mut output = ptr::null_mut();
    for password_len in [0, MAX_PASSWORD_BYTES + 1, u32::MAX] {
        let pointer = ptr::NonNull::<u8>::dangling().as_ptr();
        // SAFETY: invalid password lengths must be refused before touching the unused pointer.
        assert_eq!(
            unsafe { raiun_vault_unlock(pointer, password_len, ptr::null(), 0, &mut output) },
            INVALID_ARGUMENT
        );
        assert!(output.is_null());
    }
    let mut written = 99;
    // SAFETY: null handles and oversized lengths are rejected before any input slice is made.
    assert_eq!(
        unsafe {
            raiun_vault_decode_name(
                ptr::null(),
                ptr::NonNull::<u8>::dangling().as_ptr(),
                u32::MAX,
                ptr::null_mut(),
                0,
                &mut written,
            )
        },
        INVALID_ARGUMENT
    );
    assert_eq!(written, 0);
}

#[test]
fn insufficient_output_reports_exact_size_without_writing_and_session_stays_usable() {
    let session = unlocked();
    let name = b"m9t62nq5a92ncslf90dorqurss";
    let mut output = [0xa5; 1];
    let mut written = 0;
    assert_eq!(
        decode(&session, name, &mut output, &mut written),
        BUFFER_TOO_SMALL
    );
    assert_eq!(written as usize, "写真🗃️".len());
    assert_eq!(output, [0xa5]);
    // SAFETY: a zero-capacity null output is the documented size-only query.
    assert_eq!(
        unsafe {
            raiun_vault_decode_name(
                session.0,
                name.as_ptr(),
                name.len() as u32,
                ptr::null_mut(),
                0,
                &mut written,
            )
        },
        BUFFER_TOO_SMALL
    );
    let mut exact = vec![0; written as usize];
    assert_eq!(decode(&session, name, &mut exact, &mut written), OK);
    assert_eq!(exact, "写真🗃️".as_bytes());
    exact.zeroize();
}

#[test]
fn malformed_and_path_names_never_write_output() {
    let session = unlocked();
    for length in [0, MAX_ENCRYPTED_NAME_BYTES + 1, u32::MAX] {
        let mut output = [0xa5; 255];
        let mut written = 99;
        // SAFETY: this live session must reject invalid lengths before touching the unused input.
        assert_eq!(
            unsafe {
                raiun_vault_decode_name(
                    session.0,
                    ptr::NonNull::<u8>::dangling().as_ptr(),
                    length,
                    output.as_mut_ptr(),
                    255,
                    &mut written,
                )
            },
            INVALID_ARGUMENT
        );
        assert_eq!(output, [0xa5; 255]);
        assert_eq!(written, 0);
    }
    for name in [
        b"bad!".as_slice(),
        b"\xff",
        b"um9jr7t436jbmsgpub5sfni4qk/ap8un5letkkhetgjpn9528qi4c",
    ] {
        let mut output = [0xa5; 255];
        let mut written = 99;
        assert_eq!(
            decode(&session, name, &mut output, &mut written),
            INVALID_NAME
        );
        assert_eq!(output, [0xa5; 255]);
        assert_eq!(written, 0);
    }
    let mut output = [0xa5; 256];
    let mut written = 99;
    assert_eq!(
        decode(
            &session,
            b"9cmn80lns8obm4t3koceogil20",
            &mut output,
            &mut written
        ),
        INVALID_ARGUMENT
    );
    assert_eq!(output, [0xa5; 256]);
    assert_eq!(written, 0);
}

#[test]
fn close_consumes_owned_slot_once_and_failed_unlock_does_not_overwrite_live_owner() {
    let mut session = unlocked();
    let before = session.0;
    let mut password = *b"potato";
    let token = TOKEN.trim().as_bytes();
    // SAFETY: a live nonnull output slot is refused, never replaced or freed.
    assert_eq!(
        unsafe {
            raiun_vault_unlock(
                password.as_mut_ptr(),
                6,
                token.as_ptr(),
                token.len() as u32,
                &mut session.0,
            )
        },
        INVALID_ARGUMENT
    );
    assert_eq!(session.0, before);
    assert_eq!(password, [0; 6]);
    // SAFETY: this is the sole owned handle, with all synchronous calls completed.
    assert_eq!(unsafe { raiun_vault_close(&mut session.0) }, OK);
    assert!(session.0.is_null());
    // SAFETY: repeated closure of the now-null owning slot does not reuse the old pointer.
    assert_eq!(unsafe { raiun_vault_close(&mut session.0) }, OK);
}

const EMPTY_FILE: &[u8] =
    include_bytes!("../../../desktop/crates/raiun-vault/tests/fixtures/rclone-0.bin");
const ONE_BYTE: &[u8] =
    include_bytes!("../../../desktop/crates/raiun-vault/tests/fixtures/rclone-1.bin");
const TWO_BLOCKS: &[u8] =
    include_bytes!("../../../desktop/crates/raiun-vault/tests/fixtures/web-65537.bin");

fn decode_content(
    session: &Owned,
    encrypted: &[u8],
    expected_len: u32,
    output: &mut [u8],
    written: &mut u32,
) -> i32 {
    // SAFETY: the live session, input, output and length slot are disjoint and valid.
    unsafe {
        raiun_vault_decode_content(
            session.0,
            encrypted.as_ptr(),
            encrypted.len() as u32,
            expected_len,
            output.as_mut_ptr(),
            output.len() as u32,
            written,
        )
    }
}

#[test]
fn authenticates_whole_rclone_and_web_content_before_copying() {
    let session = unlocked();
    for (encrypted, length) in [(ONE_BYTE, 1usize), (TWO_BLOCKS, 65_537)] {
        let mut output = vec![0xa5; length + 1];
        let mut written = 99;
        assert_eq!(
            decode_content(
                &session,
                encrypted,
                length as u32,
                &mut output,
                &mut written
            ),
            OK
        );
        assert_eq!(written as usize, length);
        assert!(
            output[..length]
                .iter()
                .enumerate()
                .all(|(index, byte)| *byte == (index * 31 + 7) as u8)
        );
        assert_eq!(output[length], 0);
        output.zeroize();
        assert!(output.iter().all(|byte| *byte == 0));
    }
}

#[test]
fn corrupt_or_incomplete_content_clears_all_output() {
    let session = unlocked();
    let mut corrupt_header = TWO_BLOCKS.to_vec();
    corrupt_header[0] ^= 1;
    let mut corrupt_final_block = TWO_BLOCKS.to_vec();
    *corrupt_final_block.last_mut().unwrap() ^= 1;
    let mut appended = TWO_BLOCKS.to_vec();
    appended.push(0);
    for input in [
        corrupt_header.as_slice(),
        corrupt_final_block.as_slice(),
        appended.as_slice(),
        &TWO_BLOCKS[..TWO_BLOCKS.len() - 1],
        &TWO_BLOCKS[..TWO_BLOCKS.len() - 17],
    ] {
        let mut output = vec![0xa5; 65_538];
        let mut written = 99;
        assert_eq!(
            decode_content(&session, input, 65_537, &mut output, &mut written),
            INVALID_CONTENT
        );
        assert_eq!(written, 0);
        assert!(output.iter().all(|byte| *byte == 0));
    }
}

#[test]
fn content_bounds_clear_only_admitted_output() {
    let session = unlocked();
    for (input, expected_len, capacity, error) in [
        (EMPTY_FILE, 0, 2, INVALID_ARGUMENT),
        (ONE_BYTE, MAX_PLAINTEXT_BYTES + 1, 2, INVALID_ARGUMENT),
        (ONE_BYTE, 2, 2, INVALID_CONTENT),
        (TWO_BLOCKS, 65_537, 2, BUFFER_TOO_SMALL),
        (ONE_BYTE, 1, 0, INVALID_ARGUMENT),
        (ONE_BYTE, 1, MAX_PLAINTEXT_BYTES + 1, INVALID_ARGUMENT),
        (
            &[0; MAX_CIPHERTEXT_BYTES as usize + 1][..],
            1,
            2,
            INVALID_ARGUMENT,
        ),
    ] {
        let mut output = vec![0xa5; capacity as usize + 1];
        let mut written = 99;
        assert_eq!(
            decode_content(
                &session,
                input,
                expected_len,
                &mut output[..capacity as usize],
                &mut written,
            ),
            error
        );
        assert_eq!(written, 0);
        let cleared = if capacity <= MAX_PLAINTEXT_BYTES {
            capacity as usize
        } else {
            0
        };
        assert!(output[..cleared].iter().all(|byte| *byte == 0));
        assert!(output[cleared..].iter().all(|byte| *byte == 0xa5));
    }
}
