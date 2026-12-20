//! Reuse of already authenticated small metadata opens inside one live
//! recovery namespace. The key covers the exact associated data and the exact
//! sealed bytes just read from storage, so changed or moved ciphertext always
//! reaches the real protector. Failures are never retained. Callers keep every
//! digest, token, parent, phase and head comparison on each use.

use crate::{EditRecordProtector, JournalError};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};
use zeroize::Zeroizing;

/// Descriptor-sized evidence only. Larger metadata is opened every time.
const MAX_SEALED: usize = 4096;
/// Charge for each of the two retained generations, plaintext plus map slot.
/// The startup history decode reopens the same small records many times per
/// pass; once their working set outgrew two 4 MiB generations (~4,600 rows)
/// every reopen missed and startup went from ~200 s to hours. 32 MiB per
/// generation (at most ~64 MiB of zeroized plaintext) keeps it resident.
const GENERATION_BYTES: usize = 32 * 1024 * 1024;
const SLOT_BYTES: usize = 96;

type Key = [u8; 32];
type Opened = HashMap<Key, Arc<Zeroizing<Vec<u8>>>>;

#[derive(Default)]
struct Memo {
    current: Opened,
    previous: Opened,
    bytes: usize,
}

impl Memo {
    fn get(&mut self, key: &Key) -> Option<Arc<Zeroizing<Vec<u8>>>> {
        if let Some(plain) = self.current.get(key) {
            return Some(Arc::clone(plain));
        }
        let plain = self.previous.remove(key)?;
        self.insert(*key, Arc::clone(&plain));
        Some(plain)
    }

    fn insert(&mut self, key: Key, plain: Arc<Zeroizing<Vec<u8>>>) {
        let bytes = plain.len() + SLOT_BYTES;
        if self.bytes + bytes > GENERATION_BYTES {
            self.previous = std::mem::take(&mut self.current);
            self.bytes = 0;
        }
        if self.current.insert(key, plain).is_none() {
            self.bytes += bytes;
        }
    }
}

pub(super) struct OpenMemo {
    inner: Arc<dyn EditRecordProtector>,
    memo: Mutex<Memo>,
}

impl OpenMemo {
    pub(super) fn new(inner: Arc<dyn EditRecordProtector>) -> Arc<Self> {
        Arc::new(Self {
            inner,
            memo: Mutex::default(),
        })
    }
}

impl EditRecordProtector for OpenMemo {
    fn seal(&self, associated_data: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, JournalError> {
        self.inner.seal(associated_data, plaintext)
    }

    fn open(&self, associated_data: &[u8], sealed: &[u8]) -> Result<Vec<u8>, JournalError> {
        if sealed.len() > MAX_SEALED {
            return self.inner.open(associated_data, sealed);
        }
        let mut digest = Sha256::new();
        digest.update((associated_data.len() as u64).to_le_bytes());
        digest.update(associated_data);
        digest.update(sealed);
        let key: Key = digest.finalize().into();
        if let Some(plain) = self.memo.lock().ok().and_then(|mut memo| memo.get(&key)) {
            return Ok(plain.to_vec());
        }
        let plain = self.inner.open(associated_data, sealed)?;
        if let Ok(mut memo) = self.memo.lock() {
            memo.insert(key, Arc::new(Zeroizing::new(plain.clone())));
        }
        Ok(plain)
    }

    fn protect_directory(&self, path: &std::path::Path) -> Result<(), JournalError> {
        self.inner.protect_directory(path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[derive(Default)]
    struct Binding(AtomicUsize);
    impl EditRecordProtector for Binding {
        fn seal(&self, aad: &[u8], plain: &[u8]) -> Result<Vec<u8>, JournalError> {
            Ok([&Sha256::digest([aad, plain].concat())[..], plain].concat())
        }
        fn open(&self, aad: &[u8], sealed: &[u8]) -> Result<Vec<u8>, JournalError> {
            self.0.fetch_add(1, Ordering::Relaxed);
            let (tag, plain) = sealed
                .split_at_checked(32)
                .ok_or(JournalError::ProtectionFailed)?;
            if tag != &Sha256::digest([aad, plain].concat())[..] {
                return Err(JournalError::ProtectionFailed);
            }
            Ok(plain.to_vec())
        }
    }

    #[test]
    fn reuse_is_bound_to_exact_associated_data_and_ciphertext() {
        let inner = Arc::new(Binding::default());
        let memo = OpenMemo::new(inner.clone());
        let sealed = memo.seal(b"row-a", b"plain").unwrap();
        assert_eq!(memo.open(b"row-a", &sealed).unwrap(), b"plain");
        assert_eq!(memo.open(b"row-a", &sealed).unwrap(), b"plain");
        assert_eq!(inner.0.load(Ordering::Relaxed), 1);
        // A moved row, a shifted boundary and a changed byte all reauthenticate.
        assert!(memo.open(b"row-b", &sealed).is_err());
        let shifted = [b"a".as_slice(), &sealed].concat();
        assert!(memo.open(b"row-", &shifted).is_err());
        let mut changed = sealed.clone();
        *changed.last_mut().unwrap() ^= 1;
        assert!(memo.open(b"row-a", &changed).is_err());
        // Failures are never retained.
        assert!(memo.open(b"row-a", &changed).is_err());
        assert_eq!(inner.0.load(Ordering::Relaxed), 5);
        assert_eq!(memo.open(b"row-a", &sealed).unwrap(), b"plain");
        assert_eq!(inner.0.load(Ordering::Relaxed), 5);
    }

    #[test]
    fn retained_bytes_stay_bounded_and_large_evidence_is_never_retained() {
        let inner = Arc::new(Binding::default());
        let memo = OpenMemo::new(inner.clone());
        for index in 0u32..6_000 {
            let aad = index.to_le_bytes();
            let sealed = memo.seal(&aad, &[7; 2_000]).unwrap();
            memo.open(&aad, &sealed).unwrap();
        }
        let retained = memo.memo.lock().unwrap();
        assert!(retained.bytes <= GENERATION_BYTES);
        let slots = retained.current.len() + retained.previous.len();
        assert!(slots <= 2 * GENERATION_BYTES / (2_000 + SLOT_BYTES));
        drop(retained);
        let before = inner.0.load(Ordering::Relaxed);
        let large = memo.seal(b"large", &[1; MAX_SEALED]).unwrap();
        memo.open(b"large", &large).unwrap();
        memo.open(b"large", &large).unwrap();
        assert_eq!(inner.0.load(Ordering::Relaxed), before + 2);
    }
}
