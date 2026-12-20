//! Ciphertext extents owned by the same serialized format-3 recovery owner.
//!
//! This file contains protected snapshot bytes, never plaintext. Metadata replay
//! does not read it. A selected body still goes through the original snapshot
//! authentication before upload. No capability here grants dispatch or ACK.
use crate::recovery_escrow::{BodyClaimReference, PrechargedBodyAppend};
use crate::recovery_journal::JournalContext;
use crate::streamed_store::{StoreError, StorePolicy};
use raiun_control_windows::{OwnedExclusiveLedgerFile, PinnedFileIdentity};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::io::{Read, Seek, SeekFrom};
use std::sync::{Arc, Mutex};
use zeroize::Zeroizing;

const IO_BYTES: usize = 64 * 1024;
const VERSION: u32 = 3;

/// Logical immutable extent; offset/revision are not fabricated NTFS IDs.
/// Only an authenticated metadata record may supply this descriptor at open.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct BodyExtent {
    version: u32,
    volume_serial: u32,
    file_index: u64,
    offset: u64,
    length: u64,
    ciphertext_sha256: [u8; 32],
}

impl BodyExtent {
    pub(super) fn validate(&self) -> Result<(), StoreError> {
        self.end().map(|_| ())
    }
    /// Descriptor only, never read/write authority. The complete metadata
    /// dispatcher must bind this range to the actual owned body file and claim.
    pub(super) fn describe(
        native: PinnedFileIdentity,
        offset: u64,
        length: u64,
        sha256: [u8; 32],
    ) -> Result<Self, StoreError> {
        let extent = Self {
            version: VERSION,
            volume_serial: native.volume_serial,
            file_index: native.file_index,
            offset,
            length,
            ciphertext_sha256: sha256,
        };
        extent.validate()?;
        Ok(extent)
    }
    pub(super) fn offset(&self) -> u64 {
        self.offset
    }
    pub(super) fn length(&self) -> u64 {
        self.length
    }
    pub(super) fn ciphertext_sha256(&self) -> [u8; 32] {
        self.ciphertext_sha256
    }
    pub(super) fn native_identity(&self) -> PinnedFileIdentity {
        PinnedFileIdentity {
            volume_serial: self.volume_serial,
            file_index: self.file_index,
        }
    }
    pub(super) fn end(&self) -> Result<u64, StoreError> {
        if self.version != VERSION
            || self.file_index == 0
            || self.length == 0
            || self.ciphertext_sha256 == [0; 32]
        {
            return Err(StoreError::CorruptEvidence);
        }
        self.offset
            .checked_add(self.length)
            .ok_or(StoreError::CorruptEvidence)
    }
}

/// Exclusive native writer never escapes. Readers borrow this owner by Arc;
/// the short mutex covers bounded local IO, never SDK/network or registry IO.
pub(super) struct BodyPack {
    context: JournalContext,
    live_owner_nonce: [u8; 32],
    file: OwnedExclusiveLedgerFile,
    policy: StorePolicy,
    held: bool,
}

/// Failed attachment retains the actual exclusive native capability. It has
/// no extraction, reopen, retry, truncation or repair conversion.
pub(super) struct BodyAttachFailure {
    error: StoreError,
    _retained: OwnedExclusiveLedgerFile,
}
impl BodyAttachFailure {
    pub(super) fn error(&self) -> StoreError {
        self.error
    }
}

/// Minted only after the owned native append, exact SHA/EOF and final sync
/// succeed. Unlike BodyExtent this is not deserializable or cloneable and may
/// be consumed once by the typed materialization transaction.
pub(super) struct CompletedBodyAppend {
    context: JournalContext,
    extent: BodyExtent,
    reference: BodyClaimReference,
}
impl CompletedBodyAppend {
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn extent(&self) -> &BodyExtent {
        &self.extent
    }
    pub(super) fn reference(&self) -> &BodyClaimReference {
        &self.reference
    }
    pub(super) fn into_extent(self) -> BodyExtent {
        self.extent
    }
}

impl BodyPack {
    /// Reduce-only root failure. Bytes and native exclusion remain retained.
    pub(super) fn hold(&mut self) {
        self.held = true;
    }
    /// Storage attachment only. The enclosing complete metadata fold must
    /// authenticate the expected bodies native identity AND exact tail before
    /// exposing this owner or any extent. This never proves a Live cutover.
    #[cfg_attr(
        windows,
        expect(
            clippy::result_large_err,
            reason = "Return ownership of retained recovery state on failure without requiring an allocation on the error path"
        )
    )]
    pub(super) fn attach_retained(
        mut file: OwnedExclusiveLedgerFile,
        context: JournalContext,
        live_owner_nonce: [u8; 32],
        policy: StorePolicy,
        expected_identity: PinnedFileIdentity,
        expected_length: u64,
    ) -> Result<Arc<Mutex<Self>>, BodyAttachFailure> {
        let validation = (|| {
            policy.validate()?;
            if live_owner_nonce == [0; 32]
                || expected_identity.file_index == 0
                || file.identity() != expected_identity
                || expected_length > policy.max_state_bytes
                || file.checked_len().map_err(|_| StoreError::Io)? != expected_length
            {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok(())
        })();
        if let Err(error) = validation {
            return Err(BodyAttachFailure {
                error,
                _retained: file,
            });
        }
        Ok(Arc::new(Mutex::new(Self {
            context,
            live_owner_nonce,
            file,
            policy,
            held: false,
        })))
    }

    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn live_owner_nonce(&self) -> [u8; 32] {
        self.live_owner_nonce
    }
    pub(super) fn identity(&self) -> PinnedFileIdentity {
        self.file.identity()
    }

    fn operation<T>(
        &mut self,
        run: impl FnOnce(&mut Self) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        if self.held || self.file.is_poisoned() {
            return Err(StoreError::IncompleteEvidence);
        }
        let result = run(self);
        if result.is_err() {
            self.held = true;
        }
        result
    }

    pub(super) fn checked_length(&mut self) -> Result<u64, StoreError> {
        self.operation(|owner| owner.file.checked_len().map_err(|_| StoreError::Io))
    }

    /// Whole extent capacity/claim is irrevocably spent BEFORE the first read
    /// or write. Any partial append or wrong EOF preserves the bytes and holds
    /// this owner; no truncate, repair, auto retry or capacity refund exists.
    pub(super) fn append_ciphertext(
        &mut self,
        source: &mut dyn Read,
        expected_offset: u64,
        length: u64,
        ciphertext_sha256: [u8; 32],
        reference: &BodyClaimReference,
        permit: PrechargedBodyAppend,
    ) -> Result<CompletedBodyAppend, StoreError> {
        self.operation(|owner| {
            let end = expected_offset
                .checked_add(length)
                .ok_or(StoreError::Quota)?;
            if reference.context() != owner.context
                || reference.live_owner_nonce() != owner.live_owner_nonce
                || length == 0
                || ciphertext_sha256 == [0; 32]
                || end > owner.policy.max_state_bytes
                || owner.file.checked_len().map_err(|_| StoreError::Io)? != expected_offset
            {
                return Err(StoreError::IncompleteEvidence);
            }
            permit
                .consume(
                    owner.file.identity(),
                    expected_offset,
                    length,
                    ciphertext_sha256,
                    reference,
                )
                .map_err(|_| StoreError::Quota)?;
            owner
                .file
                .append_stream_and_sync(expected_offset, length, ciphertext_sha256, source)
                .map_err(|_| StoreError::PublicationUncertain)?;
            if owner
                .file
                .checked_len()
                .map_err(|_| StoreError::PublicationUncertain)?
                != end
            {
                return Err(StoreError::PublicationUncertain);
            }
            let identity = owner.file.identity();
            let extent = BodyExtent {
                version: VERSION,
                volume_serial: identity.volume_serial,
                file_index: identity.file_index,
                offset: expected_offset,
                length,
                ciphertext_sha256,
            };
            Ok(CompletedBodyAppend {
                context: owner.context,
                extent,
                reference: reference.clone(),
            })
        })
    }

    fn verify_extent(&mut self, extent: &BodyExtent) -> Result<(), StoreError> {
        self.operation(|owner| {
            if extent.native_identity() != owner.file.identity()
                || extent.end()? > owner.file.checked_len().map_err(|_| StoreError::Io)?
            {
                return Err(StoreError::IncompleteEvidence);
            }
            owner.file.verify().map_err(|_| StoreError::Io)
        })
    }

    fn read_extent(
        &mut self,
        extent: &BodyExtent,
        position: u64,
        count: usize,
    ) -> Result<Vec<u8>, StoreError> {
        self.operation(|owner| {
            if count > IO_BYTES
                || extent.native_identity() != owner.file.identity()
                || extent.end()? > owner.file.checked_len().map_err(|_| StoreError::Io)?
                || position
                    .checked_add(count as u64)
                    .is_none_or(|end| end > extent.length)
            {
                return Err(StoreError::IncompleteEvidence);
            }
            let offset = extent
                .offset
                .checked_add(position)
                .ok_or(StoreError::CorruptEvidence)?;
            owner
                .file
                .read_at(offset, count)
                .map_err(|_| StoreError::Io)
        })
    }

    pub(super) fn reader(
        owner: Arc<Mutex<Self>>,
        extent: BodyExtent,
    ) -> Result<BodyExtentReader, StoreError> {
        owner
            .lock()
            .map_err(|_| StoreError::Io)?
            .verify_extent(&extent)?;
        Ok(BodyExtentReader {
            owner,
            extent,
            position: 0,
        })
    }
}

/// A bounded logical extent. Seeking cannot reach another body's bytes. The
/// real native file remains owned by BodyPack and never escapes through File.
pub(super) struct BodyExtentReader {
    owner: Arc<Mutex<BodyPack>>,
    extent: BodyExtent,
    position: u64,
}

impl BodyExtentReader {
    pub(super) fn extent(&self) -> &BodyExtent {
        &self.extent
    }
    pub(super) fn verify(&self) -> Result<(), StoreError> {
        self.owner
            .lock()
            .map_err(|_| StoreError::Io)?
            .verify_extent(&self.extent)
    }
    /// Explicit selected-body authentication; health accounting never invokes
    /// this. Position is retained, and the original snapshot crypto still runs.
    pub(super) fn verify_ciphertext(&mut self) -> Result<(), StoreError> {
        let mut position = 0;
        let mut hash = Sha256::new();
        while position < self.extent.length {
            let count = (self.extent.length - position).min(IO_BYTES as u64) as usize;
            let bytes =
                Zeroizing::new(self.owner.lock().map_err(|_| StoreError::Io)?.read_extent(
                    &self.extent,
                    position,
                    count,
                )?);
            hash.update(&*bytes);
            position += count as u64;
        }
        if <[u8; 32]>::from(hash.finalize()) != self.extent.ciphertext_sha256 {
            self.owner.lock().map_err(|_| StoreError::Io)?.held = true;
            return Err(StoreError::CorruptEvidence);
        }
        self.verify()
    }
}

fn io_error(error: StoreError) -> std::io::Error {
    std::io::Error::other(error)
}

impl Read for BodyExtentReader {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        let count = (self.extent.length - self.position)
            .min(buffer.len() as u64)
            .min(IO_BYTES as u64) as usize;
        if count == 0 {
            self.verify().map_err(io_error)?;
            return Ok(0);
        }
        let bytes = Zeroizing::new(
            self.owner
                .lock()
                .map_err(|_| io_error(StoreError::Io))?
                .read_extent(&self.extent, self.position, count)
                .map_err(io_error)?,
        );
        buffer[..count].copy_from_slice(&bytes);
        self.position += count as u64;
        Ok(count)
    }
}

impl Seek for BodyExtentReader {
    fn seek(&mut self, from: SeekFrom) -> std::io::Result<u64> {
        let next = match from {
            SeekFrom::Start(value) => i128::from(value),
            SeekFrom::End(delta) => i128::from(self.extent.length) + i128::from(delta),
            SeekFrom::Current(delta) => i128::from(self.position) + i128::from(delta),
        };
        if next < 0 || next > i128::from(self.extent.length) {
            return Err(io_error(StoreError::Invalid));
        }
        self.verify().map_err(io_error)?;
        self.position = next as u64;
        Ok(self.position)
    }
}
