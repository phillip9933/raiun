//! Closed payload dispatch for authenticated format-3 records. Unknown kinds
//! refuse the whole fold; no skipped/unrecognized record can become healthy.
use crate::recovery_journal::{RecordKey, VerifiedRecord};
use crate::streamed_store::StoreError;
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

const MAGIC: &[u8; 8] = b"RJ3REC\0\x03";
const HEADER: usize = MAGIC.len() + 1;

#[derive(Clone, Copy, Eq, PartialEq)]
pub(super) enum RecordKind {
    Entry,
    Escrow,
    ImportVerified,
}

impl RecordKind {
    fn byte(self) -> u8 {
        match self {
            Self::Entry => 1,
            Self::Escrow => 2,
            Self::ImportVerified => 3,
        }
    }
    fn parse(byte: u8) -> Result<Self, StoreError> {
        match byte {
            1 => Ok(Self::Entry),
            2 => Ok(Self::Escrow),
            3 => Ok(Self::ImportVerified),
            _ => Err(StoreError::CorruptEvidence),
        }
    }
}

pub(super) fn encode(kind: RecordKind, payload: &[u8]) -> Result<Zeroizing<Vec<u8>>, StoreError> {
    let length = HEADER
        .checked_add(payload.len())
        .ok_or(StoreError::ScanLimit)?;
    if payload.is_empty() || length > crate::streamed_snapshot::MAX_SNAPSHOT_MANIFEST_BYTES {
        return Err(StoreError::ScanLimit);
    }
    let mut bytes = Zeroizing::new(Vec::with_capacity(length));
    bytes.extend_from_slice(MAGIC);
    bytes.push(kind.byte());
    bytes.extend_from_slice(payload);
    Ok(bytes)
}

pub(super) fn decode(record: &VerifiedRecord) -> Result<(RecordKind, &[u8]), StoreError> {
    let bytes = record.payload();
    if bytes.len() <= HEADER
        || bytes.len() > crate::streamed_snapshot::MAX_SNAPSHOT_MANIFEST_BYTES
        || &bytes[..MAGIC.len()] != MAGIC
    {
        return Err(StoreError::CorruptEvidence);
    }
    Ok((RecordKind::parse(bytes[MAGIC.len()])?, &bytes[HEADER..]))
}

/// Escrow records are immutable events, not overwritten aggregate credit.
/// The semantic book independently validates each grant/claim revision and
/// denies duplicate/replayed identities; this key supplies no write permit.
pub(super) fn escrow_key(payload: &[u8]) -> RecordKey {
    let mut hash = Sha256::new();
    hash.update(b"raiun/recovery-journal/escrow-event/format3\0");
    hash.update(payload);
    hash.finalize().into()
}

pub(super) fn import_key() -> RecordKey {
    Sha256::digest(b"raiun/recovery-journal/complete-import/format3\0").into()
}
