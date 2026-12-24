use super::*;

thread_local! {
    static TRANSFER_READS: std::cell::Cell<u32> = const { std::cell::Cell::new(0) };
}

extern "C" fn stop_after_two_reads() -> i32 {
    TRANSFER_READS.with(|reads| {
        let count = reads.get();
        reads.set(count + 1);
        i32::from(count >= 2)
    })
}

#[test]
fn new_integrity_proof_authenticates_and_wipes_the_password() {
    let mut token = [0_u8; MAX_TOKEN_BYTES as usize];
    let mut written = 0;
    let original = b"synthetic new vault password";
    let mut password = *original;
    // SAFETY: arrays and the count are live and disjoint.
    let result = unsafe {
        raiun_vault_make_integrity_proof(
            password.as_mut_ptr(),
            password.len() as u32,
            token.as_mut_ptr(),
            token.len() as u32,
            &mut written,
        )
    };
    assert_eq!(result, OK);
    assert!(password.iter().all(|byte| *byte == 0));
    let proof = str::from_utf8(&token[..written as usize]).unwrap();
    let mut verification_password = *original;
    assert!(
        VaultCipher::from_password(&mut verification_password)
            .unwrap()
            .verify_integrity_token(proof)
    );
    let mut wrong_password = *b"other synthetic password";
    assert!(
        !VaultCipher::from_password(&mut wrong_password)
            .unwrap()
            .verify_integrity_token(proof)
    );
    let mut password = *original;
    let mut small = [42_u8];
    // SAFETY: arrays and the count are live and disjoint.
    let result = unsafe {
        raiun_vault_make_integrity_proof(
            password.as_mut_ptr(),
            password.len() as u32,
            small.as_mut_ptr(),
            small.len() as u32,
            &mut written,
        )
    };
    assert_eq!(result, BUFFER_TOO_SMALL);
    assert_eq!(small, [42]);
    assert_eq!(written, 0);
    assert!(password.iter().all(|byte| *byte == 0));
}

#[test]
fn framed_file_lengths_fit_signed_offsets() {
    let previous_limit = 512 * 1024 * 1024;
    let maximum = 9_221_120_786_662_719_439;
    assert_eq!(framed_file_len(previous_limit + 1), Some(537_002_033));
    assert_eq!(framed_file_len(maximum), Some(i64::MAX as u64));
    assert_eq!(framed_file_len(maximum + 1), None);
    assert_eq!(framed_file_len(u64::MAX), None);
}

#[test]
fn scanner_encrypts_memory_and_wipes_on_success_or_rejected_destination() {
    use std::{
        fs,
        time::{SystemTime, UNIX_EPOCH},
    };

    struct Scratch(std::path::PathBuf);
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let unique = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let scratch = Scratch(
        std::env::temp_dir().join(format!("raiun-vault-scan-{}-{unique}", std::process::id())),
    );
    fs::create_dir(&scratch.0).unwrap();
    let destination = scratch.0.join("scan.ciphertext");
    let path = destination.to_str().unwrap().as_bytes();
    let session = unlocked();
    let bytes: Vec<u8> = (0..1_048_577).map(|index| (index % 251) as u8).collect();
    let mut written = 99;
    let mut encrypt = |input: &mut [u8], session| {
        // SAFETY: all passed slices and the session are live and disjoint.
        unsafe {
            raiun_vault_encrypt_scan(
                session,
                input.as_mut_ptr(),
                input.len() as u32,
                path.as_ptr(),
                path.len() as u32,
                &mut written,
            )
        }
    };
    let mut input = bytes.clone();
    assert_eq!(encrypt(&mut input, ptr::null()), INVALID_ARGUMENT);
    assert!(input.iter().all(|byte| *byte == 0));
    assert!(!destination.exists());
    input.copy_from_slice(&bytes);
    assert_eq!(encrypt(&mut input, session.0), OK);
    assert!(input.iter().all(|byte| *byte == 0));
    let encrypted = fs::read(&destination).unwrap();
    assert_eq!(fs::read_dir(&scratch.0).unwrap().count(), 1);
    let mut reader = Cursor::new(&encrypted);
    // SAFETY: successful unlock retains the session for the entire operation.
    let decoded = unsafe { &*session.0 }
        .session
        .decrypt_file_to_bytes(&mut reader, bytes.len() as u64, bytes.len() as u64)
        .unwrap();
    assert_eq!(&*decoded, &bytes);
    input.copy_from_slice(&bytes);
    assert_ne!(encrypt(&mut input, session.0), OK);
    assert!(input.iter().all(|byte| *byte == 0));
    let mut oversized = vec![7; MAX_SCAN_PLAINTEXT_BYTES as usize + 1];
    assert_eq!(encrypt(&mut oversized, session.0), INVALID_ARGUMENT);
    assert!(oversized.iter().all(|byte| *byte == 7));
    assert_eq!(written, 0);
    assert_eq!(fs::read(destination).unwrap(), encrypted);
}

#[test]
fn streamed_writer_borrows_descriptor_and_rejects_changed_size_or_collision() {
    use std::{
        fs,
        io::{Seek, SeekFrom},
        os::fd::AsRawFd,
        time::{SystemTime, UNIX_EPOCH},
    };

    struct Scratch(std::path::PathBuf);
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let unique = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "raiun-vault-stream-{}-{unique}",
        std::process::id()
    ));
    fs::create_dir(&dir).unwrap();
    let scratch = Scratch(dir);
    let source = scratch.0.join("source");
    let destination = scratch.0.join("ciphertext");
    let bytes: Vec<u8> = (0..1_048_577).map(|index| (index % 251) as u8).collect();
    fs::write(&source, &bytes).unwrap();
    let mut file = File::options().read(true).write(true).open(source).unwrap();
    let session = unlocked();
    let path = destination.to_str().unwrap().as_bytes();
    let mut written = 99;
    let mut encrypt = |size, cancelled| {
        // SAFETY: file stays open, path and length are disjoint, session is serialized.
        unsafe {
            raiun_vault_encrypt_file(
                session.0,
                file.as_raw_fd(),
                size,
                path.as_ptr(),
                path.len() as u32,
                cancelled,
                &mut written,
            )
        }
    };
    assert_eq!(encrypt(bytes.len() as u64 + 1, None), INVALID_ARGUMENT);
    assert!(!destination.exists());
    assert_eq!(encrypt(i64::MAX as u64, None), INVALID_ARGUMENT);
    // Grow only the logical source size. The callback lets the writer process
    // two real chunks before it stops, without allocating hundreds of MiB.
    let large = 512 * 1024 * 1024 + 1;
    file.set_len(large).unwrap();
    TRANSFER_READS.set(0);
    assert_eq!(encrypt(large, Some(stop_after_two_reads)), INTERNAL_ERROR);
    assert_eq!(TRANSFER_READS.get(), 3);
    assert!(!destination.exists());
    assert_eq!(fs::read_dir(&scratch.0).unwrap().count(), 1);
    file.set_len(bytes.len() as u64).unwrap();
    assert_eq!(encrypt(bytes.len() as u64, None), OK);
    assert_ne!(encrypt(bytes.len() as u64, None), OK);
    assert_eq!(written, 0);
    assert_eq!(file.stream_position().unwrap(), 0);
    let encrypted = fs::read(&destination).unwrap();
    let mut input = Cursor::new(&encrypted);
    let decoded = unsafe { &*session.0 }
        .session
        .decrypt_file_to_bytes(&mut input, bytes.len() as u64, bytes.len() as u64)
        .unwrap();
    assert_eq!(&*decoded, &bytes);
    let mut media = vec![0xa5; bytes.len()];
    let mut media_len = 0;
    let decode = |input: &[u8], output: &mut [u8], count: &mut u32| {
        // SAFETY: test-owned disjoint buffers and live serialized handle.
        unsafe {
            raiun_vault_decode_media(
                session.0,
                input.as_ptr(),
                input.len() as u32,
                bytes.len() as u32,
                output.as_mut_ptr(),
                output.len() as u32,
                count,
            )
        }
    };
    assert_eq!(decode(&encrypted, &mut media, &mut media_len), OK);
    assert_eq!(media_len as usize, bytes.len());
    assert_eq!(media, bytes);
    let mut damaged = encrypted.clone();
    *damaged.last_mut().unwrap() ^= 1;
    assert_eq!(
        decode(&damaged, &mut media, &mut media_len),
        INVALID_CONTENT
    );
    assert_eq!(media_len, 0);
    assert!(media.iter().all(|&byte| byte == 0));
    file.seek(SeekFrom::Start(1)).unwrap();
    // SAFETY: the borrowed descriptor remains live but has a nonzero position.
    assert_eq!(
        unsafe {
            raiun_vault_encrypt_file(
                session.0,
                file.as_raw_fd(),
                bytes.len() as u64,
                path.as_ptr(),
                path.len() as u32,
                None,
                &mut written,
            )
        },
        INVALID_ARGUMENT
    );
    assert_eq!(file.stream_position().unwrap(), 1);
    assert_eq!(fs::read(destination).unwrap(), encrypted);
}

#[test]
fn streamed_writer_round_trips_beyond_the_previous_camera_limit() {
    use std::{
        fs,
        io::{Read, Seek, SeekFrom, Write},
        os::fd::AsRawFd,
        time::{SystemTime, UNIX_EPOCH},
    };

    struct Scratch(std::path::PathBuf);
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let unique = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let scratch = Scratch(
        std::env::temp_dir().join(format!("raiun-vault-large-{}-{unique}", std::process::id())),
    );
    fs::create_dir(&scratch.0).unwrap();
    let source = scratch.0.join("original");
    let ciphertext = scratch.0.join("ciphertext");
    let recovered = scratch.0.join("recovered");
    let length = 64 * 1024 * 1024 + 1;
    let mut original = File::create(&source).unwrap();
    original.seek(SeekFrom::Start(length - 1)).unwrap();
    original.write_all(&[117]).unwrap();
    drop(original);
    let mut original = File::open(source).unwrap();
    let path = ciphertext.to_str().unwrap().as_bytes();
    let session = unlocked();
    let mut written = 0;
    // SAFETY: all handles and buffers are live and owned by this test.
    let status = unsafe {
        raiun_vault_encrypt_file(
            session.0,
            original.as_raw_fd(),
            length,
            path.as_ptr(),
            path.len() as u32,
            None,
            &mut written,
        )
    };
    assert_eq!(status, OK);
    assert_eq!(
        written,
        length + 32 + length.div_ceil(u64::from(CONTENT_BLOCK_BYTES)) * 16
    );
    assert_eq!(fs::metadata(&ciphertext).unwrap().len(), written);
    assert_eq!(original.stream_position().unwrap(), 0);
    let mut encrypted = File::open(ciphertext).unwrap();
    let mut recovered = unlinked_output(&recovered);
    // SAFETY: the session and the caller-owned descriptors are live and distinct.
    let status = unsafe {
        raiun_vault_decrypt_file(
            session.0,
            encrypted.as_raw_fd(),
            length,
            recovered.as_raw_fd(),
            None,
            &mut written,
        )
    };
    assert_eq!(status, OK);
    assert_eq!(written, length);
    assert_eq!(encrypted.stream_position().unwrap(), 0);
    assert_eq!(recovered.stream_position().unwrap(), 0);
    assert_eq!(recovered.metadata().unwrap().len(), length);
    let mut original_chunk = [0; CONTENT_BLOCK_BYTES as usize];
    let mut recovered_chunk = [0; CONTENT_BLOCK_BYTES as usize];
    let mut remaining = length;
    while remaining > 0 {
        let count = remaining.min(u64::from(CONTENT_BLOCK_BYTES)) as usize;
        original.read_exact(&mut original_chunk[..count]).unwrap();
        recovered.read_exact(&mut recovered_chunk[..count]).unwrap();
        assert_eq!(original_chunk[..count], recovered_chunk[..count]);
        remaining -= count as u64;
    }
}

fn unlinked_output(path: &Path) -> File {
    use std::os::unix::fs::OpenOptionsExt;
    let file = File::options()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .unwrap();
    std::fs::remove_file(path).unwrap();
    file
}

#[test]
fn streamed_decrypt_rejects_late_damage_and_refuses_inadmissible_outputs() {
    use std::{
        fs,
        io::SeekFrom,
        os::unix::fs::{OpenOptionsExt, PermissionsExt},
        time::{SystemTime, UNIX_EPOCH},
    };

    struct Scratch(std::path::PathBuf);
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let unique = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let scratch = Scratch(std::env::temp_dir().join(format!(
        "raiun-vault-decode-{}-{unique}",
        std::process::id()
    )));
    fs::create_dir(&scratch.0).unwrap();
    let path = scratch.0.join("ciphertext");
    let original = vec![9; CONTENT_BLOCK_BYTES as usize + 7];
    let expected = original.len() as u64;
    let session = unlocked();
    // SAFETY: the verified session remains live and exclusively owned by this test.
    unsafe { &*session.0 }
        .session
        .encrypt_file_transactional(&mut Cursor::new(&original), &path, expected, expected)
        .unwrap();
    let input = File::options().read(true).write(true).open(&path).unwrap();
    let mut written = 99;
    let mut decrypt = |source, length, output| {
        // SAFETY: the session and length slot remain live and exclusive. All
        // admitted descriptors are held open and unchanged through each call.
        let status = unsafe {
            raiun_vault_decrypt_file(session.0, source, length, output, None, &mut written)
        };
        if status == OK {
            assert_eq!(written, expected);
        } else {
            assert_eq!(written, 0);
        }
        status
    };

    let mut output = unlinked_output(&scratch.0.join("unlinked"));
    let source = input.as_raw_fd();
    let output_fd = output.as_raw_fd();
    assert_eq!(decrypt(source, expected, source), INVALID_ARGUMENT);
    assert_eq!(decrypt(-1, expected, output_fd), INVALID_ARGUMENT);
    assert_eq!(decrypt(source, expected, -1), INVALID_ARGUMENT);
    assert_eq!(decrypt(source, 0, output_fd), INVALID_ARGUMENT);
    assert_eq!(decrypt(source, expected - 1, output_fd), INVALID_ARGUMENT);
    assert_eq!(
        decrypt(source, i64::MAX as u64, output_fd),
        INVALID_ARGUMENT
    );

    let named_path = scratch.0.join("named");
    let named = File::options()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&named_path)
        .unwrap();
    assert_eq!(
        decrypt(source, expected, named.as_raw_fd()),
        INVALID_ARGUMENT
    );
    assert_eq!(named.metadata().unwrap().len(), 0);
    let readonly = File::open(&named_path).unwrap();
    fs::remove_file(&named_path).unwrap();
    assert_eq!(
        decrypt(source, expected, readonly.as_raw_fd()),
        INVALID_ARGUMENT
    );

    let nonempty_path = scratch.0.join("nonempty");
    let mut nonempty = unlinked_output(&nonempty_path);
    nonempty.write_all(b"existing").unwrap();
    nonempty.seek(SeekFrom::Start(0)).unwrap();
    assert_eq!(
        decrypt(source, expected, nonempty.as_raw_fd()),
        INVALID_ARGUMENT
    );
    assert_eq!(nonempty.metadata().unwrap().len(), 8);

    let append_path = scratch.0.join("append");
    let append = File::options()
        .append(true)
        .create_new(true)
        .mode(0o600)
        .open(&append_path)
        .unwrap();
    fs::remove_file(&append_path).unwrap();
    assert_eq!(
        decrypt(source, expected, append.as_raw_fd()),
        INVALID_ARGUMENT
    );
    output
        .set_permissions(fs::Permissions::from_mode(0o644))
        .unwrap();
    assert_eq!(decrypt(source, expected, output_fd), INVALID_ARGUMENT);
    output
        .set_permissions(fs::Permissions::from_mode(0o600))
        .unwrap();
    output.seek(SeekFrom::Start(1)).unwrap();
    assert_eq!(decrypt(source, expected, output_fd), INVALID_ARGUMENT);
    output.seek(SeekFrom::Start(0)).unwrap();
    let alias = scratch.0.join("linked-ciphertext");
    fs::hard_link(&path, &alias).unwrap();
    assert_eq!(decrypt(source, expected, output_fd), INVALID_ARGUMENT);
    fs::remove_file(&alias).unwrap();

    let tail = input.metadata().unwrap().len() - 1;
    let mut last = [0u8; 1];
    input.read_exact_at(&mut last, tail).unwrap();
    input.write_all_at(&[last[0] ^ 1], tail).unwrap();
    assert_eq!(decrypt(source, expected, output_fd), INVALID_CONTENT);
    assert_eq!(output.metadata().unwrap().len(), 0);
    assert_eq!(output.stream_position().unwrap(), 0);
    let mut first = [0u8; 1];
    assert_eq!(output.read_at(&mut first, 0).unwrap(), 0);
    input.write_all_at(&last, tail).unwrap();
    assert_eq!(decrypt(source, expected, output_fd), OK);
    let mut restored = Vec::new();
    output.read_to_end(&mut restored).unwrap();
    assert_eq!(restored, original);

    let cancelled = unlinked_output(&scratch.0.join("cancelled"));
    TRANSFER_READS.set(0);
    // SAFETY: the session, both descriptors and the exclusive output count are live.
    let status = unsafe {
        raiun_vault_decrypt_file(
            session.0,
            source,
            expected,
            cancelled.as_raw_fd(),
            Some(stop_after_two_reads),
            &mut written,
        )
    };
    assert_eq!(status, INVALID_CONTENT);
    assert_eq!(TRANSFER_READS.get(), 3);
    assert_eq!(written, 0);
    assert_eq!(cancelled.metadata().unwrap().len(), 0);
}

#[test]
fn writer_round_trips_and_never_replaces_existing_content() {
    use std::{
        fs,
        time::{SystemTime, UNIX_EPOCH},
    };

    struct Scratch(std::path::PathBuf);
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let unique = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "raiun-vault-writer-{}-{unique}",
        std::process::id()
    ));
    fs::create_dir(&dir).unwrap();
    let scratch = Scratch(dir);
    let session = unlocked();
    let name = "école.txt".as_bytes();
    let mut encoded = [0u8; MAX_ENCRYPTED_NAME_BYTES as usize];
    let mut written = 0;
    // SAFETY: live session and disjoint fixed-size caller buffers.
    assert_eq!(
        unsafe {
            raiun_vault_encode_name(
                session.0,
                name.as_ptr(),
                name.len() as u32,
                encoded.as_mut_ptr(),
                encoded.len() as u32,
                &mut written,
            )
        },
        OK
    );
    let mut decoded = [0u8; MAX_NAME_BYTES as usize];
    let mut decoded_len = 0;
    assert_eq!(
        decode(
            &session,
            &encoded[..written as usize],
            &mut decoded,
            &mut decoded_len
        ),
        OK
    );
    assert_eq!(&decoded[..decoded_len as usize], name);

    let path = scratch.0.join("ciphertext");
    let path_bytes = path.to_str().unwrap().as_bytes();
    let mut plaintext = vec![42u8; MAX_PLAINTEXT_BYTES as usize];
    let mut length = 0;
    // SAFETY: all buffers are disjoint and the destination is in the test-owned directory.
    assert_eq!(
        unsafe {
            raiun_vault_encrypt_content(
                session.0,
                plaintext.as_mut_ptr(),
                plaintext.len() as u32,
                path_bytes.as_ptr(),
                path_bytes.len() as u32,
                &mut length,
            )
        },
        OK
    );
    assert!(plaintext.iter().all(|byte| *byte == 0));
    let encrypted = fs::read(&path).unwrap();
    assert_eq!(encrypted.len() as u64, length);
    let mut result = vec![0u8; MAX_PLAINTEXT_BYTES as usize];
    let mut result_len = 0;
    // SAFETY: bounded disjoint buffers and the same serialized live session.
    assert_eq!(
        unsafe {
            raiun_vault_decode_content(
                session.0,
                encrypted.as_ptr(),
                encrypted.len() as u32,
                MAX_PLAINTEXT_BYTES,
                result.as_mut_ptr(),
                result.len() as u32,
                &mut result_len,
            )
        },
        OK
    );
    assert!(result.iter().all(|byte| *byte == 42));
    let mut second = [9u8; 1];
    assert_ne!(
        unsafe {
            raiun_vault_encrypt_content(
                session.0,
                second.as_mut_ptr(),
                1,
                path_bytes.as_ptr(),
                path_bytes.len() as u32,
                &mut length,
            )
        },
        OK
    );
    assert_eq!(second, [0]);
    assert_eq!(length, 0);
    assert_eq!(fs::read(path).unwrap(), encrypted);
}

#[test]
fn writer_wipes_admitted_input_on_invalid_arguments() {
    let mut plaintext = [7u8; 3];
    let mut length = 99;
    // SAFETY: the mutable input and length are disjoint; null arguments are rejected.
    assert_eq!(
        unsafe {
            raiun_vault_encrypt_content(
                ptr::null(),
                plaintext.as_mut_ptr(),
                3,
                ptr::null(),
                0,
                &mut length,
            )
        },
        INVALID_ARGUMENT
    );
    assert_eq!(plaintext, [0; 3]);
    assert_eq!(length, 0);
}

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
