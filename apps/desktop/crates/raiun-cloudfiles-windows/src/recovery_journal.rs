//! Unwired format-3 METADATA storage foundation. No dispatch, ACK or deletion.
//! Raw already-encrypted snapshot/body bytes belong in a second owned-exclusive
//! bodies.pack, referenced by authenticated extents; never DPAPI-replay bodies
//! here or raise the metadata scan bound. Atomic multi-key frames are required
//! before event/projection/dependency/escrow integration; not implemented yet.
//!
//! The exclusive native owner prevents external data writes/replacement while
//! open. Bootstrap authenticates every frame, but a valid prefix does NOT prove
//! the latest committed tail: reopen requires an independently verified exact
//! durable head witness. Missing/partial/extra/unwitnessed data is retained and
//! refused, never truncated, repaired, replayed or adopted here.
use crate::recovery_escrow::{
    BOOTSTRAP_BYTES, BOOTSTRAP_ENTRIES, CreatedBodyIdentity, PrechargedAppend, PrechargedWitness,
    WITNESS_BYTES,
};
use crate::streamed_store::{StoreError, StorePolicy};
use crate::{EditRecordProtector, streamed_snapshot::MAX_SNAPSHOT_MANIFEST_BYTES};
use raiun_control_windows::{OwnedExclusiveLedgerFile, PinnedFileIdentity};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};
use zeroize::Zeroizing;

const MAGIC: &[u8; 8] = b"RAIUNRJ3";
const END: &[u8; 4] = b"END3";
const DOMAIN: &[u8] = b"raiun/recovery-journal/format3\0";
const PREFIX: usize = 68;
const SUFFIX: usize = 40;
const ITEM_HEADER: usize = 77;
const MAX_BATCH: usize = 64;
/// Retirement (stage 1, inert: nothing writes it yet). A delete item removes
/// one EXISTING current key at its exact prior revision; its payload is this
/// fixed marker. Older binaries refuse such frames (accepted by owner).
pub(super) const KIND_DELETE: u8 = 3;
pub(super) const DELETE_MARKER: &[u8] = b"raiun/recovery-journal/retired/v1";
const _: () =
    assert!(MAX_BATCH <= raiun_control_windows::PrivateDirectory::MAX_METADATA_SIZE_BATCH);
const MAX_FRAME: usize = OwnedExclusiveLedgerFile::MAX_IO_BYTES;
pub(super) type RecordKey = [u8; 32];

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct JournalContext {
    scope_digest: [u8; 32],
    owner_context_digest: [u8; 32],
    original_state: PinnedFileIdentity,
}
impl JournalContext {
    /// Storage AAD domain ONLY, derived from actual original state identity.
    /// Native/path/current SID policy is separately verified by the caller.
    /// This grants no account, migration, capacity or Live authority.
    pub(super) fn from_original_state_identity(
        original: PinnedFileIdentity,
    ) -> Result<Self, StoreError> {
        if original.file_index == 0 {
            return Err(StoreError::Invalid);
        }
        let mut scope = Sha256::new();
        scope.update(b"raiun/original-recovery-state/scope/format3\0");
        scope.update(original.volume_serial.to_le_bytes());
        scope.update(original.file_index.to_le_bytes());
        let scope_digest: [u8; 32] = scope.finalize().into();
        let mut owner = Sha256::new();
        owner.update(b"raiun/original-recovery-state/owner-context/format3\0");
        owner.update(scope_digest);
        Self::from_verified_context(scope_digest, owner.finalize().into(), original)
    }
    /// Parent supplies digests of its already verified canonical full scope
    /// and original owner context. This constructor grants no runtime authority.
    pub(super) fn from_verified_context(
        scope_digest: [u8; 32],
        owner_context_digest: [u8; 32],
        original_state: PinnedFileIdentity,
    ) -> Result<Self, StoreError> {
        if original_state.file_index == 0
            || scope_digest == [0; 32]
            || owner_context_digest == [0; 32]
        {
            return Err(StoreError::Invalid);
        }
        Ok(Self {
            scope_digest,
            owner_context_digest,
            original_state,
        })
    }
    /// Registry2 itself is nonsecret private-ACL metadata. Only this sealed
    /// head is DPAPI protected; neither plaintext manifest fields nor these
    /// helper outputs prove persistence, freshness or import activation.
    pub const MAX_SEALED_WITNESS_BYTES: usize = 4096;

    pub fn seal_witness(
        &self,
        protector: &dyn EditRecordProtector,
        head: &[u8; 84],
    ) -> Result<Vec<u8>, StoreError> {
        let _ = JournalHead::from_verified_witness_bytes(head)?;
        let plain = Zeroizing::new(head.to_vec());
        let sealed = protector
            .seal(&self.witness_aad(), &plain)
            .map_err(|_| StoreError::CorruptEvidence)?;
        if sealed.is_empty() || sealed.len() > Self::MAX_SEALED_WITNESS_BYTES {
            return Err(StoreError::ScanLimit);
        }
        Ok(sealed)
    }

    pub fn open_witness(
        &self,
        protector: &dyn EditRecordProtector,
        sealed: &[u8],
    ) -> Result<[u8; 84], StoreError> {
        if sealed.is_empty() || sealed.len() > Self::MAX_SEALED_WITNESS_BYTES {
            return Err(StoreError::ScanLimit);
        }
        let plain = Zeroizing::new(
            protector
                .open(&self.witness_aad(), sealed)
                .map_err(|_| StoreError::CorruptEvidence)?,
        );
        if plain.len() != 84 {
            return Err(StoreError::CorruptEvidence);
        }
        let head = array_at::<84>(&plain, 0)?;
        let _ = JournalHead::from_verified_witness_bytes(&head)?;
        Ok(head)
    }

    fn witness_aad(&self) -> Vec<u8> {
        let mut aad = b"raiun/recovery-journal/head-witness/format3\0".to_vec();
        aad.extend_from_slice(&self.scope_digest);
        aad.extend_from_slice(&self.owner_context_digest);
        aad.extend_from_slice(&self.original_state.volume_serial.to_le_bytes());
        aad.extend_from_slice(&self.original_state.file_index.to_le_bytes());
        aad
    }

    pub fn scope_digest(&self) -> [u8; 32] {
        self.scope_digest
    }
    pub fn owner_context_digest(&self) -> [u8; 32] {
        self.owner_context_digest
    }
    pub fn original_state(&self) -> PinnedFileIdentity {
        self.original_state
    }

    fn aad(&self, prefix: &[u8], native_file: PinnedFileIdentity) -> Vec<u8> {
        let mut aad = Vec::with_capacity(DOMAIN.len() + 88 + prefix.len());
        aad.extend_from_slice(DOMAIN);
        aad.extend_from_slice(&self.scope_digest);
        aad.extend_from_slice(&self.owner_context_digest);
        aad.extend_from_slice(&self.original_state.volume_serial.to_le_bytes());
        aad.extend_from_slice(&self.original_state.file_index.to_le_bytes());
        aad.extend_from_slice(&native_file.volume_serial.to_le_bytes());
        aad.extend_from_slice(&native_file.file_index.to_le_bytes());
        aad.extend_from_slice(prefix);
        aad
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) struct JournalHead {
    native_file: PinnedFileIdentity,
    store_id: [u8; 16],
    sequence: u64,
    digest: [u8; 32],
    length: u64,
}
impl JournalHead {
    /// This value must come from a separately authenticated durable witness,
    /// never from scanning this same potentially truncated file. A stale
    /// witness with an extra complete tail also refuses activation.
    pub(super) fn from_verified_durable_witness(
        native_file: PinnedFileIdentity,
        store_id: [u8; 16],
        sequence: u64,
        digest: [u8; 32],
        length: u64,
    ) -> Result<Self, StoreError> {
        if native_file.file_index == 0
            || store_id == [0; 16]
            || digest == [0; 32]
            || length < (PREFIX + SUFFIX + 1) as u64
        {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(Self {
            native_file,
            store_id,
            sequence,
            digest,
            length,
        })
    }
    /// Fixed84-byte private witness representation. It must be authenticated
    /// externally under the SAME context; these bytes alone prove no freshness.
    pub(super) fn to_witness_bytes(self) -> [u8; 84] {
        let mut bytes = [0; 84];
        bytes[..8].copy_from_slice(b"RJ3HEAD\0");
        bytes[8..12].copy_from_slice(&self.native_file.volume_serial.to_le_bytes());
        bytes[12..20].copy_from_slice(&self.native_file.file_index.to_le_bytes());
        bytes[20..36].copy_from_slice(&self.store_id);
        bytes[36..44].copy_from_slice(&self.sequence.to_le_bytes());
        bytes[44..76].copy_from_slice(&self.digest);
        bytes[76..84].copy_from_slice(&self.length.to_le_bytes());
        bytes
    }
    pub(super) fn from_verified_witness_bytes(bytes: &[u8]) -> Result<Self, StoreError> {
        if bytes.len() != 84 || &bytes[..8] != b"RJ3HEAD\0" {
            return Err(StoreError::IncompleteEvidence);
        }
        Self::from_verified_durable_witness(
            PinnedFileIdentity {
                volume_serial: u32_at(bytes, 8)?,
                file_index: u64_at(bytes, 12)?,
            },
            array_at(bytes, 20)?,
            u64_at(bytes, 36)?,
            array_at(bytes, 44)?,
            u64_at(bytes, 76)?,
        )
    }
    pub(super) fn native_file(self) -> PinnedFileIdentity {
        self.native_file
    }
    pub(super) fn store_id(self) -> [u8; 16] {
        self.store_id
    }
    pub(super) fn sequence(self) -> u64 {
        self.sequence
    }
    pub(super) fn digest(self) -> [u8; 32] {
        self.digest
    }
    pub(super) fn length(self) -> u64 {
        self.length
    }
}

/// Trusted persistence boundary, analogous to EditRecordProtector. Registry2
/// is NONSECRET private-ACL metadata: production must authenticate its DPAPI
/// sealed_head with JournalContext::open_witness, validate ALL expected context
/// fields, and preserve every unrelated profile/reservation field. Plain head,
/// phase or source-commitment fields never grant import/live authority.
///
/// CAS must atomically persist and freshly read back the ENTIRE expected
/// registry candidate through existing native private-file guards, compare
/// that complete candidate, then freshly DPAPI-open its sealed_head and compare
/// the exact84 returned bytes. An in-memory echo is not durable proof. Import
/// activation additionally requires the independent sealed-journal import fold.
/// The implementation releases RegistryStateMutex before returning; no pack,
/// CFAPI, root probe or HTTP wait may run while it holds that mutex. Its own
/// required local registry persistence/readback is the trusted native operation.
pub trait WitnessPersistence: Send + Sync {
    /// Trusted existing-only startup boundary. Fresh physical Registry2/whole
    /// candidate/context/DPAPI checks must require Live and matching planned /
    /// imported source. Cached plaintext phase/head/Boolean is insufficient.
    /// No registry write or default implicit promotion is permitted.
    fn read_live_authenticated(
        &self,
        _context: &JournalContext,
    ) -> Result<([u8; 84], [u8; 32]), StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    fn read_authenticated(&self, context: &JournalContext) -> Result<Option<[u8; 84]>, StoreError>;
    fn compare_exchange_and_readback(
        &self,
        context: &JournalContext,
        expected: Option<&[u8; 84]>,
        next: &[u8; 84],
        permit: PrechargedWitness,
    ) -> Result<[u8; 84], StoreError>;
    /// Trusted phase-only Importing -> Live promotion of this exact sealed
    /// completion. Consume the one-use prepaid registry permit BEFORE save;
    /// preserve the whole candidate and freshly DPAPI-authenticate readback.
    /// No implementation/default may treat plain registry phase as authority.
    fn activate_import_and_readback(
        &self,
        _context: &JournalContext,
        _activation: crate::recovery_pack_driver::VerifiedRecoveryActivation,
        _permit: PrechargedWitness,
    ) -> Result<[u8; 84], StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    // ---- Offline compaction (S5b), inert while COMPACTION_ENABLED is false.
    // Every default refuses; only the registry broker implements them, and
    // each re-authenticates the exact head, the sealed marker and the bound
    // native identities with a full-image readback.
    /// Exact authenticated Live head -> Pending(marker at Exported).
    fn begin_compaction(
        &self,
        _context: &JournalContext,
        _live_head: &[u8; 84],
        _marker: &crate::RecoveryCompactionMarker,
    ) -> Result<(), StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    /// Write-ahead: Pending(`current`) -> Pending(`current.advanced()`), after
    /// the move recorded by `current` (if any) is proven done by identity.
    fn advance_compaction(
        &self,
        _context: &JournalContext,
        _current: &crate::RecoveryCompactionMarker,
    ) -> Result<crate::RecoveryCompactionMarker, StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    /// Write-ahead REVERSE step: forward(p) -> reverting(p) (record intent to
    /// undo move p), or reverting(p) -> reverting(p-1) after the undo of move
    /// p is proven done by identity. Never returns to forward.
    fn revert_compaction(
        &self,
        _context: &JournalContext,
        _current: &crate::RecoveryCompactionMarker,
    ) -> Result<crate::RecoveryCompactionMarker, StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    /// Pending(Exported, nothing moved) -> the exact original Live state;
    /// requires proof the original store verified at exactly that head.
    fn abort_compaction(
        &self,
        _context: &JournalContext,
        _current: &crate::RecoveryCompactionMarker,
        _proof: crate::RecoveryCompactionAbortProof,
    ) -> Result<(), StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    /// READ-ONLY verification view of a Pending state: the exact
    /// authenticated original head and source commitment (as
    /// `read_live_authenticated` returns for Live). Used only to reopen the
    /// original store for checks / the abort proof; grants no write.
    fn read_pending_compaction_head(
        &self,
        _context: &JournalContext,
    ) -> Result<([u8; 84], [u8; 32]), StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    /// The authenticated current state's `compacted_from` summary (None when
    /// this store was never produced by a compaction). Read-only.
    fn read_compacted_from(
        &self,
        _context: &JournalContext,
    ) -> Result<Option<crate::RecoveryCompactionSummary>, StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    /// The authenticated pending marker, or None when no compaction is
    /// pending. Refuses when the registry has no journal state at all.
    fn read_compaction(
        &self,
        _context: &JournalContext,
    ) -> Result<Option<crate::RecoveryCompactionMarker>, StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
}

/// Minted only by this module after the trusted persistence boundary returns
/// exact authenticated context-bound bytes. No Clone, Deserialize or exported
/// constructor; parsing a head or supplying a Boolean cannot activate rows.
struct DurableWitnessAttestation {
    context: JournalContext,
    head: JournalHead,
}

/// Authenticated genesis metadata. This is an expected original body binding
/// and permanent capacity liability, NOT a live body proof or import activation.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) struct BootstrapDescriptor {
    original_state: PinnedFileIdentity,
    bodies_native: PinnedFileIdentity,
    planned_source: [u8; 32],
    bootstrap_bytes: u64,
    bootstrap_entries: usize,
    witness_bytes: u64,
}
impl BootstrapDescriptor {
    pub(super) fn original_state(&self) -> PinnedFileIdentity {
        self.original_state
    }
    pub(super) fn bodies_native_identity(&self) -> PinnedFileIdentity {
        self.bodies_native
    }
    pub(super) fn planned_source_commitment(&self) -> [u8; 32] {
        self.planned_source
    }
    pub(super) fn bootstrap_bytes(&self) -> u64 {
        self.bootstrap_bytes
    }
    pub(super) fn bootstrap_entries(&self) -> usize {
        self.bootstrap_entries
    }
    pub(super) fn witness_bytes(&self) -> u64 {
        self.witness_bytes
    }
    fn validate(
        &self,
        context: JournalContext,
        metadata: PinnedFileIdentity,
    ) -> Result<(), StoreError> {
        if self.original_state != context.original_state
            || self.original_state.file_index == 0
            || self.bodies_native.file_index == 0
            || self.bodies_native == metadata
            || self.bodies_native == self.original_state
            || metadata == self.original_state
            || self.bodies_native.volume_serial != self.original_state.volume_serial
            || metadata.volume_serial != self.original_state.volume_serial
            || self.planned_source == [0; 32]
            || self.bootstrap_bytes != BOOTSTRAP_BYTES
            || self.bootstrap_entries != BOOTSTRAP_ENTRIES
            || self.bootstrap_entries != 8
            || self.witness_bytes != WITNESS_BYTES
        {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(())
    }
    fn encode(&self) -> [u8; 88] {
        let mut bytes = [0; 88];
        bytes[..8].copy_from_slice(b"RJ3BOOT\0");
        bytes[8..12].copy_from_slice(&self.original_state.volume_serial.to_le_bytes());
        bytes[12..20].copy_from_slice(&self.original_state.file_index.to_le_bytes());
        bytes[20..24].copy_from_slice(&self.bodies_native.volume_serial.to_le_bytes());
        bytes[24..32].copy_from_slice(&self.bodies_native.file_index.to_le_bytes());
        bytes[32..64].copy_from_slice(&self.planned_source);
        bytes[64..72].copy_from_slice(&self.bootstrap_bytes.to_le_bytes());
        bytes[72..80].copy_from_slice(&(self.bootstrap_entries as u64).to_le_bytes());
        bytes[80..88].copy_from_slice(&self.witness_bytes.to_le_bytes());
        bytes
    }
    fn decode(bytes: &[u8]) -> Result<Self, StoreError> {
        if bytes.len() != 88 || &bytes[..8] != b"RJ3BOOT\0" {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(Self {
            original_state: PinnedFileIdentity {
                volume_serial: u32_at(bytes, 8)?,
                file_index: u64_at(bytes, 12)?,
            },
            bodies_native: PinnedFileIdentity {
                volume_serial: u32_at(bytes, 20)?,
                file_index: u64_at(bytes, 24)?,
            },
            planned_source: array_at(bytes, 32)?,
            bootstrap_bytes: u64_at(bytes, 64)?,
            bootstrap_entries: usize::try_from(u64_at(bytes, 72)?)
                .map_err(|_| StoreError::CorruptEvidence)?,
            witness_bytes: u64_at(bytes, 80)?,
        })
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) struct EntryExpectation {
    revision: u64,
    frame_digest: [u8; 32],
}
impl EntryExpectation {
    pub(super) fn revision(self) -> u64 {
        self.revision
    }
    pub(super) fn frame_digest(self) -> [u8; 32] {
        self.frame_digest
    }
}
#[derive(Clone, Copy)]
struct IndexedEntry {
    offset: u64,
    total: usize,
    item_index: usize,
    kind: u8,
    prior_record: [u8; 32],
    expected: EntryExpectation,
}
pub(super) struct VerifiedRecord {
    key: RecordKey,
    expected: EntryExpectation,
    payload: Zeroizing<Vec<u8>>,
    /// Only a batch-advance visit can report a delete (the key is no longer
    /// current); complete/current visits only ever see live rows.
    deleted: bool,
}
impl VerifiedRecord {
    pub(super) fn is_deleted(&self) -> bool {
        self.deleted
    }
    pub(super) fn key(&self) -> RecordKey {
        self.key
    }
    pub(super) fn expectation(&self) -> EntryExpectation {
        self.expected
    }
    pub(super) fn payload(&self) -> &[u8] {
        &self.payload
    }
}

/// Completion proof for an unfiltered once-per-open typed fold. Private fields,
/// no Clone/Deserialize/constructor: count or a filtered visitor cannot mint it.
/// It binds metadata observation only, never migration/live/dispatch authority.
pub(super) struct CompleteRecordVisit {
    context: JournalContext,
    head: JournalHead,
    count: usize,
    key_commitment: [u8; 32],
}
impl CompleteRecordVisit {
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn head(&self) -> JournalHead {
        self.head
    }
    pub(super) fn count(&self) -> usize {
        self.count
    }
    pub(super) fn key_commitment(&self) -> [u8; 32] {
        self.key_commitment
    }
}

/// Unfiltered proof that EVERY item of exactly the next witnessed transaction
/// was delivered to one typed fold. Private fields and no aggregate constructor;
/// this proves a batch join, not semantic correctness or live/dispatch authority.
pub(super) struct VerifiedBatchAdvance {
    context: JournalContext,
    previous_head: JournalHead,
    head: JournalHead,
    count: usize,
    key_commitment: [u8; 32],
    current_record_count: usize,
    current_key_commitment: [u8; 32],
}
impl VerifiedBatchAdvance {
    /// Current COMPLETE index metadata, distinct from this frame's delta.
    /// The owner authenticated bootstrap and every full atomic change; this
    /// adds no per-old-record DPAPI/health/replay or dispatch authority.
    pub(super) fn current_key_commitment(&self) -> [u8; 32] {
        self.current_key_commitment
    }
    pub(super) fn current_record_count(&self) -> usize {
        self.current_record_count
    }
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn previous_head(&self) -> JournalHead {
        self.previous_head
    }
    pub(super) fn head(&self) -> JournalHead {
        self.head
    }
    pub(super) fn count(&self) -> usize {
        self.count
    }
    pub(super) fn key_commitment(&self) -> [u8; 32] {
        self.key_commitment
    }
}

/// Exact sealed append description. Parent escrow must reserve these physical
/// bytes and one entry before issuing the one-shot precharged grant.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) struct AppendRequirement {
    native_file: PinnedFileIdentity,
    expected_offset: u64,
    physical_bytes: u64,
    entry_charge: usize,
    expected_head_digest: [u8; 32],
    frame_digest: [u8; 32],
}
impl AppendRequirement {
    pub(super) fn native_file(self) -> PinnedFileIdentity {
        self.native_file
    }
    pub(super) fn expected_offset(self) -> u64 {
        self.expected_offset
    }
    pub(super) fn physical_bytes(self) -> u64 {
        self.physical_bytes
    }
    pub(super) fn expected_head_digest(self) -> [u8; 32] {
        self.expected_head_digest
    }
    pub(super) fn frame_digest(self) -> [u8; 32] {
        self.frame_digest
    }
    pub(super) fn entry_charge(self) -> usize {
        self.entry_charge
    }
}

pub(super) struct PreparedCreate {
    owner_nonce: [u8; 32],
    context: JournalContext,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    frame: Vec<u8>,
    head: JournalHead,
    requirement: AppendRequirement,
    bootstrap: BootstrapDescriptor,
}
impl PreparedCreate {
    pub(super) fn bootstrap_descriptor(&self) -> BootstrapDescriptor {
        self.bootstrap
    }
    pub(super) fn initial_frame_length(&self) -> u64 {
        self.head.length
    }
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn prepared_head(&self) -> JournalHead {
        self.head
    }
    pub(super) fn requirement(&self) -> AppendRequirement {
        self.requirement
    }
}
/// Keep the native exclusion capability after uncertain initial publication.
/// No extraction/retry API; parent retains this capsule while the workflow is
/// held, or deliberately drops it during a normal preserving shutdown.
pub(super) struct JournalCreateFailure {
    _file: OwnedExclusiveLedgerFile,
    error: StoreError,
}
impl JournalCreateFailure {
    pub(super) fn error(&self) -> StoreError {
        self.error
    }
}

/// Failed read-only reopen retains its native exclusion capability. No
/// extraction, reopen or repair API exists; the runtime keeps RootHold sticky.
pub(super) struct JournalOpenFailure {
    error: StoreError,
    _file: Option<OwnedExclusiveLedgerFile>,
    _owner: Option<Box<RecoveryJournal>>,
}
impl JournalOpenFailure {
    pub(super) fn error(&self) -> StoreError {
        self.error
    }
}

/// Exact trusted Live read joined to this successfully bootstrapped owner.
/// Still requires complete typed/import/semantic proofs before runtime use.
pub(super) struct VerifiedLiveWitness {
    context: JournalContext,
    head: JournalHead,
    source: [u8; 32],
}
impl VerifiedLiveWitness {
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn head(&self) -> JournalHead {
        self.head
    }
    pub(super) fn source_commitment(&self) -> [u8; 32] {
        self.source
    }
}

/// Metadata mutations only; raw body ciphertext belongs in bodies.pack.
/// Payload borrows last only through preparation, never into the index.
pub(super) struct JournalMutation<'a> {
    key: RecordKey,
    expected: Option<EntryExpectation>,
    payload: &'a [u8],
    delete: bool,
}
impl<'a> JournalMutation<'a> {
    pub(super) fn insert(key: RecordKey, payload: &'a [u8]) -> Self {
        Self {
            key,
            expected: None,
            payload,
            delete: false,
        }
    }
    pub(super) fn replace(key: RecordKey, expected: EntryExpectation, payload: &'a [u8]) -> Self {
        Self {
            key,
            expected: Some(expected),
            payload,
            delete: false,
        }
    }
    /// Remove one existing current key at its exact current expectation.
    /// Stage 1: format support only; no production caller exists yet.
    pub(super) fn delete(key: RecordKey, expected: EntryExpectation) -> Self {
        Self {
            key,
            expected: Some(expected),
            payload: DELETE_MARKER,
            delete: true,
        }
    }
    fn wire_kind(&self) -> u8 {
        match (self.delete, self.expected) {
            (true, _) => KIND_DELETE,
            (false, Some(_)) => 2,
            (false, None) => 1,
        }
    }
    /// Effect on the live current-row count: insert +1, replace 0, delete -1.
    fn row_delta(&self) -> i8 {
        match self.wire_kind() {
            KIND_DELETE => -1,
            1 => 1,
            _ => 0,
        }
    }
}
/// Live current rows after one batch (stage 3 quota). A delete below zero
/// saturates; the exact CAS/prior checks refuse such a batch separately.
fn live_rows_after(rows: usize, deltas: impl Iterator<Item = i8>) -> Option<usize> {
    deltas
        .into_iter()
        .try_fold(rows, |rows, delta| match delta {
            1 => rows.checked_add(1),
            -1 => Some(rows.saturating_sub(1)),
            _ => Some(rows),
        })
}
struct PreparedChange {
    key: RecordKey,
    expected: Option<EntryExpectation>,
    next: EntryExpectation,
    kind: u8,
    prior_record: [u8; 32],
    payload_digest: [u8; 32],
}
pub(super) struct PreparedMutation {
    expected_head: JournalHead,
    changes: Vec<PreparedChange>,
    frame: Vec<u8>,
    requirement: AppendRequirement,
}
impl PreparedMutation {
    pub(super) fn requirement(&self) -> AppendRequirement {
        self.requirement
    }
    /// Bind an issuer's exact insert envelope to the payload used to seal this
    /// private immutable prepared frame. No plaintext payload is retained.
    pub(super) fn is_single_insert(&self, key: RecordKey, payload: &[u8]) -> bool {
        self.matches_inserts(&[(key, payload)])
    }
    /// The issuer's complete ordered batch must match every sealed change.
    /// Empty, partial, oversized, reordered and replace-containing batches refuse.
    pub(super) fn matches_inserts(&self, entries: &[(RecordKey, &[u8])]) -> bool {
        !entries.is_empty()
            && entries.len() <= MAX_BATCH
            && entries.len() == self.changes.len()
            && self
                .changes
                .iter()
                .zip(entries)
                .all(|(change, (key, payload))| {
                    change.expected.is_none()
                        && change.kind == 1
                        && change.next.revision == 1
                        && change.prior_record == [0; 32]
                        && change.key == *key
                        && change.payload_digest == hash(payload)
                })
    }
    /// Mixed insert/replace binding for the runtime issuer: the sealed frame
    /// must contain EXACTLY these ordered keys, CAS expectations and payloads.
    pub(super) fn matches_mutations(&self, mutations: &[JournalMutation<'_>]) -> bool {
        !mutations.is_empty()
            && mutations.len() <= MAX_BATCH
            && mutations.len() == self.changes.len()
            && self
                .changes
                .iter()
                .zip(mutations)
                .all(|(change, mutation)| {
                    let kind = mutation.wire_kind();
                    let (revision, prior) = match mutation.expected {
                        Some(old) => (old.revision.checked_add(1), old.frame_digest),
                        None => (Some(1), [0; 32]),
                    };
                    if mutation.delete && mutation.expected.is_none() {
                        return false;
                    }
                    change.key == mutation.key
                        && change.expected == mutation.expected
                        && change.kind == kind
                        && Some(change.next.revision) == revision
                        && change.prior_record == prior
                        && change.payload_digest == hash(mutation.payload)
                })
    }
}
/// Borrow-scoped current pack observation. Its exclusive journal borrow forbids
/// append/head changes during the caller's retained-quota inventory callback.
/// Native/policy changes remain possible externally, so grant issuance must
/// call reverify after its fresh inventory before using these sampled values.
pub(super) struct VerifiedPackUsage<'a> {
    journal: &'a mut RecoveryJournal,
    remaining: &'a mut u64,
}
impl VerifiedPackUsage<'_> {
    pub(super) fn live_owner_nonce(&self) -> [u8; 32] {
        self.journal.live_owner_nonce()
    }
    pub(super) fn context(&self) -> JournalContext {
        self.journal.context
    }
    pub(super) fn head(&self) -> JournalHead {
        self.journal.head
    }
    pub(super) fn physical_bytes(&self) -> u64 {
        self.journal.head.length
    }
    pub(super) fn native_file_identity(&self) -> PinnedFileIdentity {
        self.journal.head.native_file
    }
    pub(super) fn original_state(&self) -> PinnedFileIdentity {
        self.journal.context.original_state
    }
    pub(super) fn store_id(&self) -> [u8; 16] {
        self.journal.head.store_id
    }
    pub(super) fn bootstrap_descriptor(&self) -> Result<BootstrapDescriptor, StoreError> {
        self.journal.bootstrap_descriptor()
    }
    pub(super) fn initial_frame_length(&self) -> u64 {
        self.journal.initial_frame_length
    }
    pub(super) fn reverify(&mut self) -> Result<(), StoreError> {
        let remaining = &mut *self.remaining;
        self.journal.operation(|owner| {
            if owner.witnessed_head != Some(owner.head) {
                return Err(StoreError::IncompleteEvidence);
            }
            owner.verify_head(remaining)
        })
    }
}

/// Borrow-scoped proof for a witness-slot permit. No count/Boolean factory:
/// exact pending head is freshly authenticated while both journal and original
/// read allowance remain exclusively borrowed. Drop before the head CAS call.
pub(super) struct PendingWitness<'a> {
    journal: &'a mut RecoveryJournal,
    remaining: &'a mut u64,
}
impl PendingWitness<'_> {
    pub(super) fn context(&self) -> JournalContext {
        self.journal.context
    }
    pub(super) fn expected_head(&self) -> Option<JournalHead> {
        self.journal.witnessed_head
    }
    pub(super) fn next_head(&self) -> JournalHead {
        self.journal.head
    }
    pub(super) fn reverify(&mut self) -> Result<(), StoreError> {
        self.journal.verify_pending_head(self.remaining)
    }
}

struct OpenedItem {
    kind: u8,
    key: RecordKey,
    revision: u64,
    prior_record: [u8; 32],
    payload: Zeroizing<Vec<u8>>,
}
struct WireItem<'a> {
    kind: u8,
    key: RecordKey,
    revision: u64,
    prior_record: [u8; 32],
    payload: &'a [u8],
}
struct OpenedFrame {
    store_id: [u8; 16],
    sequence: u64,
    previous: [u8; 32],
    digest: [u8; 32],
    total: usize,
    is_header: bool,
    bootstrap: Option<BootstrapDescriptor>,
    items: Vec<OpenedItem>,
}

pub(super) struct RecoveryJournal {
    file: OwnedExclusiveLedgerFile,
    owner_nonce: [u8; 32],
    context: JournalContext,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    head: JournalHead,
    head_offset: u64,
    index: HashMap<RecordKey, IndexedEntry>,
    charged_entries: usize,
    /// Delete items in the witnessed journal (diagnostic count only).
    retired_items: usize,
    bootstrap: Option<BootstrapDescriptor>,
    initial_frame_length: u64,
    pending_witness: bool,
    witnessed_head: Option<JournalHead>,
    held: bool,
}
impl RecoveryJournal {
    /// Ephemeral binding to THIS native owner lifetime only. Stable across
    /// typed refolds, fresh after open/restart; not persisted or authority.
    pub(super) fn live_owner_nonce(&self) -> [u8; 32] {
        self.owner_nonce
    }
    pub(super) fn charged_entries(&self) -> usize {
        self.charged_entries
    }
    pub(super) fn retired_items(&self) -> usize {
        self.retired_items
    }
    pub(super) fn prepare_create(
        file: &mut OwnedExclusiveLedgerFile,
        context: JournalContext,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        created_body: CreatedBodyIdentity,
        planned_source_commitment: [u8; 32],
    ) -> Result<PreparedCreate, StoreError> {
        policy.validate()?;
        let bootstrap = BootstrapDescriptor {
            original_state: created_body.original_state(),
            bodies_native: created_body.native_identity(),
            planned_source: planned_source_commitment,
            bootstrap_bytes: BOOTSTRAP_BYTES,
            bootstrap_entries: BOOTSTRAP_ENTRIES,
            witness_bytes: WITNESS_BYTES,
        };
        bootstrap.validate(context, file.identity())?;
        if policy.max_entries < BOOTSTRAP_ENTRIES || policy.max_state_bytes < BOOTSTRAP_BYTES {
            return Err(StoreError::Quota);
        }
        if file.checked_len().map_err(|_| StoreError::Io)? != 0 {
            return Err(StoreError::IncompleteEvidence);
        }
        // Mint before any create append; the prepared capability carries it
        // unchanged into the one owner, never into the sealed wire format.
        let owner_nonce = fresh_owner_nonce()?;
        let mut store_id = [0; 16];
        getrandom::fill(&mut store_id).map_err(|_| StoreError::Io)?;
        if store_id == [0; 16] {
            return Err(StoreError::Io);
        }
        let frame = seal_frame(
            &*protector,
            context,
            file.identity(),
            store_id,
            0,
            [0; 32],
            FrameContents::Bootstrap(bootstrap),
        )?;
        if frame.len() as u64 > policy.max_state_bytes {
            return Err(StoreError::Quota);
        }
        let digest = hash(&frame);
        let head = JournalHead {
            native_file: file.identity(),
            store_id,
            sequence: 0,
            digest,
            length: frame.len() as u64,
        };
        let requirement = AppendRequirement {
            native_file: file.identity(),
            expected_offset: 0,
            physical_bytes: head.length,
            entry_charge: 1,
            expected_head_digest: [0; 32],
            frame_digest: digest,
        };
        Ok(PreparedCreate {
            owner_nonce,
            context,
            protector,
            policy,
            frame,
            head,
            requirement,
            bootstrap,
        })
    }
    #[cfg_attr(
        windows,
        expect(
            clippy::result_large_err,
            reason = "Return ownership of retained recovery state on failure without requiring an allocation on the error path"
        )
    )]
    pub(super) fn create(
        mut file: OwnedExclusiveLedgerFile,
        prepared: PreparedCreate,
        grant: PrechargedAppend,
    ) -> Result<Self, JournalCreateFailure> {
        let result = (|| {
            if file.identity() != prepared.requirement.native_file
                || file.checked_len().map_err(|_| StoreError::Io)? != 0
            {
                return Err(StoreError::IncompleteEvidence);
            }
            consume_grant(grant, prepared.requirement)?;
            file.append_and_sync(0, &prepared.frame)
                .map_err(|_| StoreError::PublicationUncertain)
        })();
        if let Err(error) = result {
            return Err(JournalCreateFailure { _file: file, error });
        }
        Ok(Self {
            file,
            owner_nonce: prepared.owner_nonce,
            context: prepared.context,
            protector: prepared.protector,
            policy: prepared.policy,
            head: prepared.head,
            head_offset: 0,
            index: HashMap::new(),
            charged_entries: BOOTSTRAP_ENTRIES,
            retired_items: 0,
            bootstrap: Some(prepared.bootstrap),
            initial_frame_length: prepared.head.length,
            pending_witness: true,
            witnessed_head: None,
            held: false,
        })
    }
    /// Trusted Registry2 load runs before bootstrap; all pack/native checks
    /// happen after its callback releases the registry state mutex.
    pub(super) fn open_existing(
        file: OwnedExclusiveLedgerFile,
        context: JournalContext,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        persistence: &dyn WitnessPersistence,
    ) -> Result<Self, StoreError> {
        let bytes = persistence
            .read_authenticated(&context)?
            .ok_or(StoreError::IncompleteEvidence)?;
        let head = JournalHead::from_verified_witness_bytes(&bytes)?;
        Self::open(
            file,
            context,
            protector,
            policy,
            DurableWitnessAttestation { context, head },
        )
    }

    fn open(
        file: OwnedExclusiveLedgerFile,
        context: JournalContext,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        witness: DurableWitnessAttestation,
    ) -> Result<Self, StoreError> {
        policy.validate()?;
        // Historical foundation API preserves its original read-error drop
        // behavior; production Live reopen below retains every failed owner.
        if witness.context != context {
            return Err(StoreError::IncompleteEvidence);
        }
        let owner_nonce = fresh_owner_nonce()?;
        let mut owner = Self::unverified_open_owner(
            file,
            context,
            protector,
            policy,
            witness.head,
            owner_nonce,
        );
        let mut remaining = policy.max_metadata_bytes_per_scan;
        owner.bootstrap_existing(witness.head, &mut remaining, false)?;
        owner.held = false;
        Ok(owner)
    }

    fn unverified_open_owner(
        file: OwnedExclusiveLedgerFile,
        context: JournalContext,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        required_head: JournalHead,
        owner_nonce: [u8; 32],
    ) -> Self {
        Self {
            file,
            owner_nonce,
            context,
            protector,
            policy,
            head: required_head,
            head_offset: 0,
            index: HashMap::new(),
            charged_entries: 0,
            retired_items: 0,
            bootstrap: None,
            initial_frame_length: 0,
            pending_witness: false,
            witnessed_head: Some(required_head),
            held: true,
        }
    }

    /// Existing-only production bootstrap: the original caller's allowance
    /// spans this full frame pass and later typed/semantic reconstruction.
    #[cfg_attr(
        windows,
        expect(
            clippy::result_large_err,
            reason = "Return ownership of retained recovery state on failure without requiring an allocation on the error path"
        )
    )]
    pub(super) fn open_existing_live(
        file: OwnedExclusiveLedgerFile,
        context: JournalContext,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        persistence: &dyn WitnessPersistence,
        remaining: &mut u64,
        verify_only: bool,
    ) -> Result<(Self, VerifiedLiveWitness), JournalOpenFailure> {
        let observed = (|| {
            policy.validate()?;
            let (bytes, source) = persistence.read_live_authenticated(&context)?;
            let head = JournalHead::from_verified_witness_bytes(&bytes)?;
            if source == [0; 32] || head.native_file != file.identity() {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok((head, source, fresh_owner_nonce()?))
        })();
        let (head, source, owner_nonce) = match observed {
            Ok(value) => value,
            Err(error) => {
                return Err(JournalOpenFailure {
                    error,
                    _file: Some(file),
                    _owner: None,
                });
            }
        };
        let mut owner =
            Self::unverified_open_owner(file, context, protector, policy, head, owner_nonce);
        // The complete reopen (every frame once, then every current frame
        // once) scales with the authenticated witnessed length, bounded by
        // policy; a fixed per-scan bound would refuse any grown store.
        *remaining = (*remaining).min(full_pass_allowance(policy, head));
        let checked = (|| {
            owner.bootstrap_existing(head, remaining, verify_only)?;
            if owner
                .bootstrap
                .ok_or(StoreError::IncompleteEvidence)?
                .planned_source_commitment()
                != source
            {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok(())
        })();
        if let Err(error) = checked {
            owner.held = true;
            return Err(JournalOpenFailure {
                error,
                _file: None,
                _owner: Some(Box::new(owner)),
            });
        }
        owner.held = false;
        Ok((
            owner,
            VerifiedLiveWitness {
                context,
                head,
                source,
            },
        ))
    }

    /// `verify_only` (compaction verification/executor opens): strictly
    /// no-write, so a never-witnessed tail refuses instead of being discarded.
    fn bootstrap_existing(
        &mut self,
        required_head: JournalHead,
        remaining: &mut u64,
        verify_only: bool,
    ) -> Result<(), StoreError> {
        let physical = self.file.checked_len().map_err(|_| StoreError::Io)?;
        if self.file.identity() != required_head.native_file {
            crate::recovery_pack_runtime::open_stage("journal_identity");
            return Err(StoreError::IncompleteEvidence);
        }
        if physical > self.policy.max_state_bytes {
            crate::recovery_pack_runtime::open_stage("journal_capacity");
            return Err(StoreError::IncompleteEvidence);
        }
        // The durable witness is the ONLY commit point: a frame is committed
        // when its head was witnessed. Bytes past the witnessed length are
        // one interrupted append (complete or torn; a new append is never
        // issued while a witness is pending) and were never committed. They
        // are removed below only after the complete witnessed chain verifies.
        if physical < required_head.length {
            crate::recovery_pack_runtime::open_stage("journal_shorter_than_witness");
            return Err(StoreError::IncompleteEvidence);
        }
        if physical - required_head.length > MAX_FRAME as u64 {
            crate::recovery_pack_runtime::open_stage("journal_tail_oversize");
            return Err(StoreError::IncompleteEvidence);
        }
        let length = required_head.length;
        let identity = self.file.identity();
        crate::recovery_pack_runtime::open_stage("journal_scan");
        // ONE complete native proof before and after the whole contiguous
        // pass (exclusive owner, no writer can run while it is borrowed),
        // instead of four per frame. Every frame is still read, checksummed,
        // DPAPI-authenticated and chain-checked exactly as before.
        let mut scan = self.file.begin_read_scan().map_err(|_| StoreError::Io)?;
        let mut offset = 0;
        let mut sequence = 0;
        let mut previous = [0; 32];
        loop {
            // The frame count is bounded by the authenticated witnessed head
            // (and the witnessed length / byte allowance), not by the row
            // quota: replacement frames never add retained rows.
            if sequence > required_head.sequence {
                crate::recovery_pack_runtime::open_stage("journal_sequence_past_witness");
                return Err(StoreError::CorruptEvidence);
            }
            let frame = decode_frame_at(
                &mut |offset, length| scan.read_at(offset, length),
                &*self.protector,
                self.context,
                identity,
                offset,
                remaining,
            )?;
            if frame.store_id != required_head.store_id
                || frame.sequence != sequence
                || frame.previous != previous
            {
                return Err(StoreError::CorruptEvidence);
            }
            if sequence == 0 {
                if !frame.is_header || !frame.items.is_empty() {
                    return Err(StoreError::CorruptEvidence);
                }
                let bootstrap = frame.bootstrap.ok_or(StoreError::CorruptEvidence)?;
                bootstrap.validate(self.context, identity)?;
                if bootstrap.bootstrap_entries > self.policy.max_entries
                    || bootstrap.bootstrap_bytes > self.policy.max_state_bytes
                {
                    return Err(StoreError::Quota);
                }
                self.charged_entries = bootstrap.bootstrap_entries;
                self.bootstrap = Some(bootstrap);
                self.initial_frame_length = frame.total as u64;
            } else {
                Self::apply_bootstrap(
                    &mut self.index,
                    &mut self.charged_entries,
                    &mut self.retired_items,
                    self.policy,
                    &frame,
                    offset,
                )?;
            }
            let end = offset
                .checked_add(frame.total as u64)
                .ok_or(StoreError::ScanLimit)?;
            previous = frame.digest;
            self.head_offset = offset;
            if end == length {
                if sequence != required_head.sequence || previous != required_head.digest {
                    return Err(StoreError::IncompleteEvidence);
                }
                break;
            }
            if end > length {
                return Err(StoreError::CorruptEvidence);
            }
            offset = end;
            sequence = sequence.checked_add(1).ok_or(StoreError::ScanLimit)?;
        }
        scan.finish().map_err(|_| StoreError::Io)?;
        if physical > length && verify_only {
            crate::recovery_pack_runtime::open_stage("journal_tail_verify_only");
            return Err(StoreError::IncompleteEvidence);
        }
        if physical > length {
            // Every witnessed frame authenticated and chained exactly to the
            // witnessed head; only the never-witnessed tail is removed.
            crate::recovery_pack_runtime::open_stage("journal_tail_discard");
            self.file
                .discard_unwitnessed_tail(length)
                .map_err(|_| StoreError::Io)?;
        }
        Ok(())
    }
    fn apply_bootstrap(
        index: &mut HashMap<RecordKey, IndexedEntry>,
        charged_entries: &mut usize,
        retired_items: &mut usize,
        policy: StorePolicy,
        frame: &OpenedFrame,
        offset: u64,
    ) -> Result<(), StoreError> {
        if frame.is_header || frame.items.is_empty() || frame.items.len() > MAX_BATCH {
            return Err(StoreError::CorruptEvidence);
        }
        // Items ever written: integrity counter only (the scan itself is
        // bounded by the witnessed length). Quota is the LIVE row count.
        let charged = charged_entries
            .checked_add(frame.items.len())
            .ok_or(StoreError::ScanLimit)?;
        if live_rows_after(
            index.len(),
            frame.items.iter().map(|item| match item.kind {
                KIND_DELETE => -1,
                1 => 1,
                _ => 0,
            }),
        )
        .is_none_or(|rows| rows > policy.max_entries)
        {
            return Err(StoreError::ScanLimit);
        }
        let mut seen = HashSet::with_capacity(frame.items.len());
        // Validate the WHOLE committed transaction against its prior state.
        // No item from a failing batch is ever applied or exposed.
        for item in &frame.items {
            if item.key == [0; 32] || item.payload.is_empty() || !seen.insert(item.key) {
                return Err(StoreError::CorruptEvidence);
            }
            match (item.kind, index.get(&item.key)) {
                (1, None) if item.revision == 1 && item.prior_record == [0; 32] => {}
                (2, Some(old))
                    if old.expected.revision.checked_add(1) == Some(item.revision)
                        && old.expected.frame_digest == item.prior_record => {}
                // A delete names an EXISTING current key at its exact prior
                // revision and frame; anything else is corrupt history.
                (KIND_DELETE, Some(old))
                    if old.expected.revision.checked_add(1) == Some(item.revision)
                        && old.expected.frame_digest == item.prior_record
                        && item.payload.as_slice() == DELETE_MARKER => {}
                _ => return Err(StoreError::CorruptEvidence),
            }
        }
        for (item_index, item) in frame.items.iter().enumerate() {
            if item.kind == KIND_DELETE {
                index.remove(&item.key);
                *retired_items = retired_items.saturating_add(1);
                continue;
            }
            index.insert(
                item.key,
                IndexedEntry {
                    offset,
                    total: frame.total,
                    item_index,
                    kind: item.kind,
                    prior_record: item.prior_record,
                    expected: EntryExpectation {
                        revision: item.revision,
                        frame_digest: frame.digest,
                    },
                },
            );
        }
        *charged_entries = charged;
        Ok(())
    }
    /// Expected sealed genesis facts only. A current bodies handle and a
    /// complete typed import proof must independently match before activation.
    pub(super) fn bootstrap_descriptor(&self) -> Result<BootstrapDescriptor, StoreError> {
        let descriptor = self.bootstrap.ok_or(StoreError::IncompleteEvidence)?;
        descriptor.validate(self.context, self.file.identity())?;
        if self.initial_frame_length == 0 || self.initial_frame_length > self.head.length {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(descriptor)
    }
    pub(super) fn initial_frame_length(&self) -> u64 {
        self.initial_frame_length
    }

    /// Exact head to publish as an external witness. Available while pending,
    /// but not a fresh health proof or permission to use any committed row.
    pub(super) fn head(&self) -> Result<JournalHead, StoreError> {
        if self.held || self.file.is_poisoned() {
            Err(StoreError::IncompleteEvidence)
        } else {
            Ok(self.head)
        }
    }
    pub(super) fn is_held(&self) -> bool {
        self.held || self.pending_witness || self.file.is_poisoned()
    }
    pub(super) fn is_pending_witness(&self) -> bool {
        self.pending_witness
    }

    /// Authority-reducing only. An external witness write/readback error must
    /// invoke this; no receipt or caller Boolean can restore the owner.
    pub(super) fn hold_for_witness_failure(&mut self) {
        self.held = true;
    }

    /// Perform the durable Registry2 head CAS and authenticated readback.
    /// Both pack verifications are outside the native callback/registry mutex.
    pub(super) fn persist_pending_witness(
        &mut self,
        persistence: &dyn WitnessPersistence,
        permit: PrechargedWitness,
        remaining: &mut u64,
    ) -> Result<(), StoreError> {
        if self.held || self.file.is_poisoned() || !self.pending_witness {
            return Err(StoreError::IncompleteEvidence);
        }
        let result = (|| {
            self.verify_head(remaining)?;
            let expected = self.witnessed_head.map(JournalHead::to_witness_bytes);
            let next = self.head.to_witness_bytes();
            let readback = crate::recovery_checkpoint_timing::measure_packed(|| {
                persistence.compare_exchange_and_readback(
                    &self.context,
                    expected.as_ref(),
                    &next,
                    permit,
                )
            })?;
            if readback != next {
                return Err(StoreError::PublicationUncertain);
            }
            let head = JournalHead::from_verified_witness_bytes(&readback)?;
            self.confirm_witness(
                DurableWitnessAttestation {
                    context: self.context,
                    head,
                },
                remaining,
            )
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    fn verify_pending_head(&mut self, remaining: &mut u64) -> Result<(), StoreError> {
        if self.held || self.file.is_poisoned() || !self.pending_witness {
            return Err(StoreError::IncompleteEvidence);
        }
        let result = self.verify_head(remaining);
        if result.is_err() {
            self.held = true;
        }
        result
    }

    pub(super) fn pending_witness<'a>(
        &'a mut self,
        remaining: &'a mut u64,
    ) -> Result<PendingWitness<'a>, StoreError> {
        self.verify_pending_head(remaining)?;
        Ok(PendingWitness {
            journal: self,
            remaining,
        })
    }

    pub(super) fn verified_pack_usage<'a>(
        &'a mut self,
        remaining: &'a mut u64,
    ) -> Result<VerifiedPackUsage<'a>, StoreError> {
        self.operation(|owner| {
            if owner.witnessed_head != Some(owner.head) {
                return Err(StoreError::IncompleteEvidence);
            }
            owner.verify_head(remaining)
        })?;
        Ok(VerifiedPackUsage {
            journal: self,
            remaining,
        })
    }

    fn confirm_witness(
        &mut self,
        witness: DurableWitnessAttestation,
        remaining: &mut u64,
    ) -> Result<(), StoreError> {
        if self.held || self.file.is_poisoned() || !self.pending_witness {
            return Err(StoreError::IncompleteEvidence);
        }
        let result = (|| {
            if witness.context != self.context || witness.head != self.head {
                return Err(StoreError::IncompleteEvidence);
            }
            self.verify_head(remaining)?;
            self.witnessed_head = Some(self.head);
            self.pending_witness = false;
            Ok(())
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }
    /// Immutable expected binding only, never a fresh crypto/native authority.
    /// Read-only decoder views must compare their context to this value as well
    /// as matching the exact head, body owner and original state.
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }

    /// Native continuity ONLY for an unbound, non-writing decoder view built
    /// from a completed authenticated visit. No DPAPI read, hidden byte budget,
    /// health/capacity/activation authority, or permission to mutate is granted.
    pub(super) fn verify_owned_view(
        &mut self,
        expected_head: JournalHead,
    ) -> Result<(), StoreError> {
        self.operation(|owner| {
            if owner.head != expected_head || owner.witnessed_head != Some(owner.head) {
                return Err(StoreError::IncompleteEvidence);
            }
            if owner.file.checked_len().map_err(|_| StoreError::Io)? != owner.head.length {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok(())
        })
    }

    /// In-memory continuity ONLY (no native IO): not held/poisoned and still
    /// exactly at the witnessed `expected_head`. Used between the complete
    /// native `verify_owned_view` proofs that open and close a read-only pass
    /// over an immutable, already-authenticated descriptor snapshot.
    pub(super) fn matches_owned_view(&self, expected_head: JournalHead) -> Result<(), StoreError> {
        if self.is_held() || self.head != expected_head || self.witnessed_head != Some(self.head) {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    }

    fn operation<T>(
        &mut self,
        run: impl FnOnce(&mut Self) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        if self.is_held() {
            return Err(StoreError::IncompleteEvidence);
        }
        let result = run(self);
        if result.is_err() {
            self.held = true;
        }
        result
    }
    fn read_frame(&mut self, offset: u64, remaining: &mut u64) -> Result<OpenedFrame, StoreError> {
        let identity = self.file.identity();
        let file = &mut self.file;
        decode_frame_at(
            &mut |offset, length| file.read_at(offset, length),
            &*self.protector,
            self.context,
            identity,
            offset,
            remaining,
        )
    }
    fn read_verified_head(&mut self, remaining: &mut u64) -> Result<OpenedFrame, StoreError> {
        if self.file.checked_len().map_err(|_| StoreError::Io)? != self.head.length {
            return Err(StoreError::IncompleteEvidence);
        }
        let frame = self.read_frame(self.head_offset, remaining)?;
        if frame.store_id != self.head.store_id
            || frame.sequence != self.head.sequence
            || frame.digest != self.head.digest
            || self.head_offset.checked_add(frame.total as u64) != Some(self.head.length)
        {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(frame)
    }
    fn verify_head(&mut self, remaining: &mut u64) -> Result<(), StoreError> {
        self.read_verified_head(remaining).map(|_| ())
    }
}

/// Allowance for ONE complete pass over the witnessed journal: a frame scan
/// reads exactly `head.length` bytes, and a current-row visit reads each
/// referenced frame once plus two head frames. Derived only from the
/// authenticated witnessed head (itself bounded by `max_state_bytes` when it
/// was written), never below the configured per-scan bound. Invariant: any
/// store whose commits were admitted can be fully re-read at open.
pub(super) fn full_pass_allowance(policy: StorePolicy, head: JournalHead) -> u64 {
    head.length
        .saturating_add(2 * MAX_FRAME as u64)
        .max(policy.max_metadata_bytes_per_scan)
}

impl RecoveryJournal {
    /// Fresh allowance for one complete pass at the CURRENT witnessed head.
    pub(super) fn full_pass_allowance(&self) -> u64 {
        full_pass_allowance(self.policy, self.head)
    }
}

/// Read, checksum and DPAPI-authenticate ONE complete frame through `read`
/// (a per-range-verified `read_at` or one range of a verified scan). The
/// caller's metadata allowance is debited before each allocation/read.
fn decode_frame_at(
    read: &mut dyn FnMut(u64, usize) -> std::io::Result<Vec<u8>>,
    protector: &dyn EditRecordProtector,
    context: JournalContext,
    identity: PinnedFileIdentity,
    offset: u64,
    remaining: &mut u64,
) -> Result<OpenedFrame, StoreError> {
    {
        debit(remaining, PREFIX as u64)?;
        let prefix = read(offset, PREFIX).map_err(|_| StoreError::Io)?;
        if &prefix[..8] != MAGIC {
            return Err(StoreError::CorruptEvidence);
        }
        let total = u32_at(&prefix, 8)? as usize;
        if !(PREFIX + SUFFIX + 1..=MAX_FRAME).contains(&total) {
            return Err(StoreError::CorruptEvidence);
        }
        debit(remaining, (total - PREFIX) as u64)?;
        let tail = read(
            offset
                .checked_add(PREFIX as u64)
                .ok_or(StoreError::ScanLimit)?,
            total - PREFIX,
        )
        .map_err(|_| StoreError::Io)?;
        let mut bytes = Vec::with_capacity(total);
        bytes.extend_from_slice(&prefix);
        bytes.extend_from_slice(&tail);
        let checksum_offset = total - SUFFIX;
        if bytes[total - 8..total - 4] != END[..]
            || u32_at(&bytes, total - 4)? as usize != total
            || hash(&bytes[..checksum_offset]) != array_at::<32>(&bytes, checksum_offset)?
        {
            return Err(StoreError::CorruptEvidence);
        }
        let mut aad_prefix = prefix.clone();
        aad_prefix[8..12].fill(0);
        let plain = Zeroizing::new(
            protector
                .open(
                    &context.aad(&aad_prefix, identity),
                    &bytes[PREFIX..checksum_offset],
                )
                .map_err(|_| StoreError::CorruptEvidence)?,
        );
        let (bootstrap, items) = decode_items(&plain)?;
        if let Some(descriptor) = bootstrap {
            descriptor.validate(context, identity)?;
        }
        let is_header = bootstrap.is_some();
        let sequence = u64_at(&prefix, 28)?;
        if is_header != (sequence == 0) {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(OpenedFrame {
            store_id: array_at(&prefix, 12)?,
            sequence,
            previous: array_at(&prefix, 36)?,
            digest: hash(&bytes),
            total,
            is_header,
            bootstrap,
            items,
        })
    }
}

impl RecoveryJournal {
    fn get_indexed_current(
        &mut self,
        key: RecordKey,
        remaining: &mut u64,
    ) -> Result<Option<VerifiedRecord>, StoreError> {
        let Some(indexed) = self.index.get(&key).copied() else {
            return Ok(None);
        };
        let mut frame = self.read_frame(indexed.offset, remaining)?;
        if frame.is_header
            || frame.digest != indexed.expected.frame_digest
            || frame.total != indexed.total
            || frame.store_id != self.head.store_id
        {
            return Err(StoreError::CorruptEvidence);
        }
        let item = frame
            .items
            .get_mut(indexed.item_index)
            .ok_or(StoreError::CorruptEvidence)?;
        if item.key != key
            || item.revision != indexed.expected.revision
            || item.kind != indexed.kind
            || item.prior_record != indexed.prior_record
        {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(Some(VerifiedRecord {
            key,
            expected: indexed.expected,
            payload: std::mem::replace(&mut item.payload, Zeroizing::new(Vec::new())),
            deleted: false,
        }))
    }
    fn get_current(
        &mut self,
        key: RecordKey,
        remaining: &mut u64,
    ) -> Result<Option<VerifiedRecord>, StoreError> {
        self.verify_head(remaining)?;
        self.get_indexed_current(key, remaining)
    }
    pub(super) fn get(
        &mut self,
        key: RecordKey,
        remaining: &mut u64,
    ) -> Result<Option<VerifiedRecord>, StoreError> {
        self.operation(|owner| owner.get_current(key, remaining))
    }
    fn current_index_entries(&self) -> Result<Vec<(RecordKey, IndexedEntry)>, StoreError> {
        if self.index.len() > self.policy.max_entries {
            return Err(StoreError::ScanLimit);
        }
        let mut entries = self
            .index
            .iter()
            .map(|(key, indexed)| (*key, *indexed))
            .collect::<Vec<_>>();
        entries.sort_unstable_by_key(|(key, indexed)| (indexed.offset, indexed.item_index, *key));
        Ok(entries)
    }
    /// Visit EVERY current key in deterministic physical frame/item/key order.
    /// Decode one referenced frame once, then drop all its plaintext before the
    /// next. Repeating a64-item frame for every key would silently multiply the
    /// unchanged metadata read budget. No body bytes or plaintext cache added.
    pub(super) fn visit_current(
        &mut self,
        remaining: &mut u64,
        mut visitor: impl FnMut(&VerifiedRecord) -> Result<(), StoreError>,
    ) -> Result<CompleteRecordVisit, StoreError> {
        self.operation(|owner| {
            owner.verify_head(remaining)?;
            let expected_head = owner.head;
            let entries = owner.current_index_entries()?;
            // A visitor unwind cannot leave a partially rebuilt typed fold
            // eligible for a later witness confirmation or another operation.
            owner.held = true;
            let identity = owner.file.identity();
            // One complete native proof pair spans every referenced frame
            // read (between the two authenticated head reads), not four per
            // frame; each frame is still checksummed and DPAPI-authenticated.
            let mut scan = owner.file.begin_read_scan().map_err(|_| StoreError::Io)?;
            let mut cursor = 0usize;
            while cursor < entries.len() {
                let offset = entries[cursor].1.offset;
                let mut frame = decode_frame_at(
                    &mut |offset, length| scan.read_at(offset, length),
                    &*owner.protector,
                    owner.context,
                    identity,
                    offset,
                    remaining,
                )?;
                if frame.is_header || frame.store_id != owner.head.store_id {
                    return Err(StoreError::CorruptEvidence);
                }
                while cursor < entries.len() && entries[cursor].1.offset == offset {
                    let (key, indexed) = entries[cursor];
                    if frame.total != indexed.total || frame.digest != indexed.expected.frame_digest
                    {
                        return Err(StoreError::CorruptEvidence);
                    }
                    let item = frame
                        .items
                        .get_mut(indexed.item_index)
                        .ok_or(StoreError::CorruptEvidence)?;
                    if item.key != key
                        || item.revision != indexed.expected.revision
                        || item.kind != indexed.kind
                        || item.prior_record != indexed.prior_record
                    {
                        return Err(StoreError::CorruptEvidence);
                    }
                    let record = VerifiedRecord {
                        key,
                        expected: indexed.expected,
                        payload: std::mem::replace(&mut item.payload, Zeroizing::new(Vec::new())),
                        deleted: false,
                    };
                    visitor(&record)?;
                    cursor += 1;
                }
            }
            scan.finish().map_err(|_| StoreError::Io)?;
            if cursor != owner.index.len() || owner.head != expected_head {
                return Err(StoreError::CorruptEvidence);
            }
            owner.verify_head(remaining)?;
            let complete = CompleteRecordVisit {
                context: owner.context,
                head: owner.head,
                count: cursor,
                key_commitment: current_index_commitment(owner.context, expected_head, &entries),
            };
            owner.held = false;
            Ok(complete)
        })
    }

    /// Advance an already complete typed fold by ALL items of exactly one
    /// next transaction, in wire order. The prior expectation is supplied for
    /// exact typed CAS; None means insert, never an omitted/unknown prior row.
    /// The same original allowance covers both fresh sealed-head observations.
    pub(super) fn visit_advance(
        &mut self,
        expected_previous_head: JournalHead,
        remaining: &mut u64,
        mut visitor: impl FnMut(&VerifiedRecord, Option<EntryExpectation>) -> Result<(), StoreError>,
    ) -> Result<VerifiedBatchAdvance, StoreError> {
        self.operation(|owner| {
            if owner.witnessed_head != Some(owner.head)
                || expected_previous_head.native_file != owner.head.native_file
                || expected_previous_head.store_id != owner.head.store_id
                || expected_previous_head.sequence.checked_add(1) != Some(owner.head.sequence)
                || expected_previous_head.length != owner.head_offset
            {
                return Err(StoreError::IncompleteEvidence);
            }
            // A protector/visitor unwind or a partial fold must never leave the
            // journal usable. Only a complete post-verified visit clears this.
            owner.held = true;
            let expected_head = owner.head;
            let offset = owner.head_offset;
            let mut frame = owner.read_verified_head(remaining)?;
            if frame.is_header
                || frame.previous != expected_previous_head.digest
                || frame.items.is_empty()
                || frame.items.len() > MAX_BATCH
            {
                return Err(StoreError::CorruptEvidence);
            }
            let count = frame.items.len();
            // Check the WHOLE latest frame against its current index before
            // exposing any item. No filtered subset or superseded row qualifies.
            for (item_index, item) in frame.items.iter().enumerate() {
                if item.kind == KIND_DELETE {
                    // Applied at commit: the key must no longer be current.
                    if owner.index.contains_key(&item.key)
                        || item.revision < 2
                        || item.prior_record == [0; 32]
                        || item.payload.as_slice() != DELETE_MARKER
                    {
                        return Err(StoreError::CorruptEvidence);
                    }
                    continue;
                }
                let indexed = owner
                    .index
                    .get(&item.key)
                    .ok_or(StoreError::CorruptEvidence)?;
                if indexed.offset != offset
                    || indexed.item_index != item_index
                    || indexed.total != frame.total
                    || indexed.kind != item.kind
                    || indexed.prior_record != item.prior_record
                    || indexed.expected.revision != item.revision
                    || indexed.expected.frame_digest != expected_head.digest
                    || !match item.kind {
                        1 => item.revision == 1 && item.prior_record == [0; 32],
                        2 => item.revision > 1 && item.prior_record != [0; 32],
                        _ => false,
                    }
                {
                    return Err(StoreError::CorruptEvidence);
                }
            }
            let mut digest = Sha256::new();
            digest.update(b"raiun/recovery-journal/verified-batch-advance/v3\0");
            digest.update(owner.context.scope_digest);
            digest.update(owner.context.owner_context_digest);
            digest.update(owner.context.original_state.volume_serial.to_le_bytes());
            digest.update(owner.context.original_state.file_index.to_le_bytes());
            digest.update(expected_previous_head.to_witness_bytes());
            digest.update(expected_head.to_witness_bytes());
            for (item_index, item) in frame.items.iter_mut().enumerate() {
                let prior = match item.kind {
                    1 => None,
                    2 | KIND_DELETE => Some(EntryExpectation {
                        revision: item.revision - 1,
                        frame_digest: item.prior_record,
                    }),
                    _ => return Err(StoreError::CorruptEvidence),
                };
                let record = VerifiedRecord {
                    key: item.key,
                    expected: EntryExpectation {
                        revision: item.revision,
                        frame_digest: expected_head.digest,
                    },
                    payload: std::mem::replace(&mut item.payload, Zeroizing::new(Vec::new())),
                    deleted: item.kind == KIND_DELETE,
                };
                visitor(&record, prior)?;
                digest.update(item.key);
                digest.update([item.kind]);
                digest.update(item.revision.to_le_bytes());
                digest.update(item.prior_record);
                digest.update(offset.to_le_bytes());
                digest.update((item_index as u64).to_le_bytes());
            }
            if owner.head != expected_head || owner.witnessed_head != Some(expected_head) {
                return Err(StoreError::IncompleteEvidence);
            }
            owner.verify_head(remaining)?;
            digest.update((count as u64).to_le_bytes());
            let current_entries = owner.current_index_entries()?;
            let complete = VerifiedBatchAdvance {
                context: owner.context,
                previous_head: expected_previous_head,
                head: expected_head,
                count,
                key_commitment: digest.finalize().into(),
                current_record_count: current_entries.len(),
                current_key_commitment: current_index_commitment(
                    owner.context,
                    expected_head,
                    &current_entries,
                ),
            };
            owner.held = false;
            Ok(complete)
        })
    }

    pub(super) fn prepare_insert(
        &mut self,
        key: RecordKey,
        payload: &[u8],
        remaining: &mut u64,
    ) -> Result<PreparedMutation, StoreError> {
        self.prepare_batch(&[JournalMutation::insert(key, payload)], remaining)
    }
    pub(super) fn prepare_replace(
        &mut self,
        key: RecordKey,
        expected: EntryExpectation,
        payload: &[u8],
        remaining: &mut u64,
    ) -> Result<PreparedMutation, StoreError> {
        self.prepare_batch(
            &[JournalMutation::replace(key, expected, payload)],
            remaining,
        )
    }
    /// Non-holding shape precheck with the SAME limits prepare_batch enforces,
    /// so a caller-side oversize/duplicate refusal does not hold the owner.
    /// It is not CAS/head authority: prepare_batch still re-checks everything.
    pub(super) fn precheck_batch(
        &self,
        mutations: &[JournalMutation<'_>],
    ) -> Result<(), StoreError> {
        if self.is_held() {
            return Err(StoreError::IncompleteEvidence);
        }
        if mutations.is_empty() || mutations.len() > MAX_BATCH {
            return Err(StoreError::Invalid);
        }
        self.charged_entries
            .checked_add(mutations.len())
            .ok_or(StoreError::ScanLimit)?;
        if live_rows_after(
            self.index.len(),
            mutations.iter().map(JournalMutation::row_delta),
        )
        .is_none_or(|rows| rows > self.policy.max_entries)
        {
            return Err(StoreError::ScanLimit);
        }
        let mut plain_length = 3usize;
        let mut seen = HashSet::with_capacity(mutations.len());
        for mutation in mutations {
            if mutation.key == [0; 32] || mutation.payload.is_empty() || !seen.insert(mutation.key)
            {
                return Err(StoreError::Invalid);
            }
            plain_length = plain_length
                .checked_add(ITEM_HEADER)
                .and_then(|n| n.checked_add(mutation.payload.len()))
                .ok_or(StoreError::ScanLimit)?;
            if plain_length > MAX_SNAPSHOT_MANIFEST_BYTES {
                return Err(StoreError::ScanLimit);
            }
        }
        Ok(())
    }
    pub(super) fn prepare_batch(
        &mut self,
        mutations: &[JournalMutation<'_>],
        remaining: &mut u64,
    ) -> Result<PreparedMutation, StoreError> {
        self.operation(|owner| {
            if mutations.is_empty() || mutations.len() > MAX_BATCH {
                return Err(StoreError::Invalid);
            }
            owner
                .charged_entries
                .checked_add(mutations.len())
                .ok_or(StoreError::ScanLimit)?;
            if live_rows_after(
                owner.index.len(),
                mutations.iter().map(JournalMutation::row_delta),
            )
            .is_none_or(|rows| rows > owner.policy.max_entries)
            {
                return Err(StoreError::ScanLimit);
            }
            let mut plain_length = 3usize;
            let mut seen = HashSet::with_capacity(mutations.len());
            for mutation in mutations {
                if mutation.key == [0; 32]
                    || mutation.payload.is_empty()
                    || !seen.insert(mutation.key)
                {
                    return Err(StoreError::Invalid);
                }
                plain_length = plain_length
                    .checked_add(ITEM_HEADER)
                    .and_then(|n| n.checked_add(mutation.payload.len()))
                    .ok_or(StoreError::ScanLimit)?;
                if plain_length > MAX_SNAPSHOT_MANIFEST_BYTES {
                    return Err(StoreError::ScanLimit);
                }
            }
            owner.verify_head(remaining)?;
            let sequence = owner
                .head
                .sequence
                .checked_add(1)
                .ok_or(StoreError::ScanLimit)?;
            let mut wire = Vec::with_capacity(mutations.len());
            let mut changes = Vec::with_capacity(mutations.len());
            for mutation in mutations {
                let actual = owner
                    .get_indexed_current(mutation.key, remaining)?
                    .map(|record| record.expected);
                if actual != mutation.expected {
                    return Err(StoreError::IncompleteEvidence);
                }
                let revision = match mutation.expected {
                    Some(old) => old.revision.checked_add(1).ok_or(StoreError::ScanLimit)?,
                    None => 1,
                };
                if mutation.delete
                    && (mutation.expected.is_none() || mutation.payload != DELETE_MARKER)
                {
                    return Err(StoreError::Invalid);
                }
                let kind = mutation.wire_kind();
                let prior_record = mutation.expected.map_or([0; 32], |v| v.frame_digest);
                wire.push(WireItem {
                    kind,
                    key: mutation.key,
                    revision,
                    prior_record,
                    payload: mutation.payload,
                });
                changes.push(PreparedChange {
                    key: mutation.key,
                    expected: mutation.expected,
                    next: EntryExpectation {
                        revision,
                        frame_digest: [0; 32],
                    },
                    kind,
                    prior_record,
                    payload_digest: hash(mutation.payload),
                });
            }
            let frame = seal_frame(
                &*owner.protector,
                owner.context,
                owner.file.identity(),
                owner.head.store_id,
                sequence,
                owner.head.digest,
                FrameContents::Batch(&wire),
            )?;
            let end = owner
                .head
                .length
                .checked_add(frame.len() as u64)
                .ok_or(StoreError::Quota)?;
            if end > owner.policy.max_state_bytes {
                return Err(StoreError::Quota);
            }
            let digest = hash(&frame);
            for change in &mut changes {
                change.next.frame_digest = digest;
            }
            Ok(PreparedMutation {
                expected_head: owner.head,
                changes,
                requirement: AppendRequirement {
                    native_file: owner.file.identity(),
                    expected_offset: owner.head.length,
                    physical_bytes: frame.len() as u64,
                    entry_charge: mutations.len(),
                    expected_head_digest: owner.head.digest,
                    frame_digest: digest,
                },
                frame,
            })
        })
    }
    /// Storage commit only. Parent must durably publish the returned exact head
    /// witness before claiming restart activation; this is not a native ACK.
    pub(super) fn commit(
        &mut self,
        prepared: PreparedMutation,
        grant: PrechargedAppend,
        remaining: &mut u64,
    ) -> Result<JournalHead, StoreError> {
        self.operation(|owner| {
            if prepared.expected_head != owner.head
                || prepared.requirement.native_file != owner.file.identity()
                || prepared.changes.is_empty()
                || prepared.changes.len() > MAX_BATCH
                || prepared.requirement.entry_charge != prepared.changes.len()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            // Monotonic item counter: integrity/scan bound only, never quota.
            let charged = owner
                .charged_entries
                .checked_add(prepared.changes.len())
                .ok_or(StoreError::ScanLimit)?;
            if live_rows_after(
                owner.index.len(),
                prepared.changes.iter().map(|change| match change.kind {
                    KIND_DELETE => -1,
                    _ if change.expected.is_none() => 1,
                    _ => 0,
                }),
            )
            .is_none_or(|rows| rows > owner.policy.max_entries)
            {
                return Err(StoreError::ScanLimit);
            }
            owner.verify_head(remaining)?;
            for change in &prepared.changes {
                let actual = owner
                    .get_indexed_current(change.key, remaining)?
                    .map(|record| record.expected);
                if actual != change.expected {
                    return Err(StoreError::IncompleteEvidence);
                }
            }
            let offset = owner.head.length;
            consume_grant(grant, prepared.requirement)?;
            owner
                .file
                .append_and_sync(offset, &prepared.frame)
                .map_err(|_| StoreError::PublicationUncertain)?;
            // Close every authority path before touching any part of the index.
            // Even unwinding during allocation leaves the durable batch pending.
            owner.pending_witness = true;
            owner.held = true; // If an unwind interrupts index application, no witness may clear it.
            let length = offset
                .checked_add(prepared.frame.len() as u64)
                .ok_or(StoreError::PublicationUncertain)?;
            owner.head = JournalHead {
                native_file: owner.file.identity(),
                store_id: owner.head.store_id,
                sequence: owner
                    .head
                    .sequence
                    .checked_add(1)
                    .ok_or(StoreError::PublicationUncertain)?,
                digest: prepared.requirement.frame_digest,
                length,
            };
            for (item_index, change) in prepared.changes.into_iter().enumerate() {
                if change.kind == KIND_DELETE {
                    // CAS checked above against the exact current expectation.
                    owner.index.remove(&change.key);
                    owner.retired_items = owner.retired_items.saturating_add(1);
                    continue;
                }
                owner.index.insert(
                    change.key,
                    IndexedEntry {
                        offset,
                        total: prepared.frame.len(),
                        item_index,
                        kind: change.kind,
                        prior_record: change.prior_record,
                        expected: change.next,
                    },
                );
            }
            owner.charged_entries = charged;
            owner.head_offset = offset;
            owner.held = false; // Whole index transaction completed, still witness-pending.
            Ok(owner.head)
        })
    }
}
fn consume_grant(
    grant: PrechargedAppend,
    requirement: AppendRequirement,
) -> Result<(), StoreError> {
    grant
        .consume(
            requirement.native_file,
            requirement.expected_offset,
            requirement.physical_bytes,
            requirement.entry_charge,
            requirement.expected_head_digest,
            requirement.frame_digest,
        )
        .map_err(|_| StoreError::IncompleteEvidence)
}
fn debit(remaining: &mut u64, count: u64) -> Result<(), StoreError> {
    *remaining = remaining.checked_sub(count).ok_or(StoreError::ScanLimit)?;
    Ok(())
}
// One exact encoding for both the fully reread boot/current visit and the
// retained authenticated current-index observation after a witnessed delta.
fn current_index_commitment(
    context: JournalContext,
    head: JournalHead,
    entries: &[(RecordKey, IndexedEntry)],
) -> [u8; 32] {
    let mut digest = Sha256::new();
    digest.update(b"raiun/recovery-journal/complete-current-visit/v3\0");
    digest.update(context.scope_digest);
    digest.update(context.owner_context_digest);
    digest.update(context.original_state.volume_serial.to_le_bytes());
    digest.update(context.original_state.file_index.to_le_bytes());
    digest.update(head.to_witness_bytes());
    for (key, indexed) in entries {
        digest.update(key);
        digest.update(indexed.expected.revision.to_le_bytes());
        digest.update(indexed.expected.frame_digest);
        digest.update(indexed.offset.to_le_bytes());
        digest.update((indexed.item_index as u64).to_le_bytes());
    }
    digest.update((entries.len() as u64).to_le_bytes());
    digest.finalize().into()
}

fn fresh_owner_nonce() -> Result<[u8; 32], StoreError> {
    let mut nonce = [0; 32];
    getrandom::fill(&mut nonce).map_err(|_| StoreError::Io)?;
    if nonce == [0; 32] {
        return Err(StoreError::Io);
    }
    Ok(nonce)
}
fn hash(bytes: &[u8]) -> [u8; 32] {
    Sha256::digest(bytes).into()
}
fn array_at<const N: usize>(bytes: &[u8], offset: usize) -> Result<[u8; N], StoreError> {
    bytes
        .get(offset..offset.checked_add(N).ok_or(StoreError::CorruptEvidence)?)
        .ok_or(StoreError::CorruptEvidence)?
        .try_into()
        .map_err(|_| StoreError::CorruptEvidence)
}
fn u32_at(bytes: &[u8], offset: usize) -> Result<u32, StoreError> {
    Ok(u32::from_le_bytes(array_at(bytes, offset)?))
}
fn u64_at(bytes: &[u8], offset: usize) -> Result<u64, StoreError> {
    Ok(u64::from_le_bytes(array_at(bytes, offset)?))
}
fn decode_items(
    plain: &[u8],
) -> Result<(Option<BootstrapDescriptor>, Vec<OpenedItem>), StoreError> {
    if plain.is_empty() || plain.len() > MAX_SNAPSHOT_MANIFEST_BYTES {
        return Err(StoreError::CorruptEvidence);
    }
    if plain[0] == 0 {
        return Ok((Some(BootstrapDescriptor::decode(&plain[1..])?), Vec::new()));
    }
    if plain.len() < 3 || plain[0] != 3 {
        return Err(StoreError::CorruptEvidence);
    }
    let count = u16::from_le_bytes(array_at(plain, 1)?) as usize;
    if count == 0 || count > MAX_BATCH {
        return Err(StoreError::CorruptEvidence);
    }
    let mut items = Vec::with_capacity(count);
    let mut cursor = 3usize;
    let mut seen = HashSet::with_capacity(count);
    for _ in 0..count {
        let header_end = cursor
            .checked_add(ITEM_HEADER)
            .ok_or(StoreError::CorruptEvidence)?;
        let header = plain
            .get(cursor..header_end)
            .ok_or(StoreError::CorruptEvidence)?;
        let kind = header[0];
        let key = array_at(header, 1)?;
        let revision = u64_at(header, 33)?;
        let prior_record = array_at(header, 41)?;
        let length = u32_at(header, 73)? as usize;
        let end = header_end
            .checked_add(length)
            .ok_or(StoreError::CorruptEvidence)?;
        let payload = plain
            .get(header_end..end)
            .ok_or(StoreError::CorruptEvidence)?;
        if !matches!(kind, 1 | 2 | KIND_DELETE)
            || (kind == KIND_DELETE && (payload != DELETE_MARKER || revision < 2))
            || key == [0; 32]
            || revision == 0
            || payload.is_empty()
            || !seen.insert(key)
        {
            return Err(StoreError::CorruptEvidence);
        }
        items.push(OpenedItem {
            kind,
            key,
            revision,
            prior_record,
            payload: Zeroizing::new(payload.to_vec()),
        });
        cursor = end;
    }
    if cursor != plain.len() {
        return Err(StoreError::CorruptEvidence);
    }
    Ok((None, items))
}

enum FrameContents<'a> {
    Bootstrap(BootstrapDescriptor),
    Batch(&'a [WireItem<'a>]),
}

#[allow(clippy::too_many_arguments)]
fn seal_frame(
    protector: &dyn EditRecordProtector,
    context: JournalContext,
    native_file: PinnedFileIdentity,
    store_id: [u8; 16],
    sequence: u64,
    previous: [u8; 32],
    contents: FrameContents<'_>,
) -> Result<Vec<u8>, StoreError> {
    let mut plain = Zeroizing::new(Vec::new());
    match contents {
        FrameContents::Bootstrap(descriptor) if sequence == 0 => {
            descriptor.validate(context, native_file)?;
            plain.push(0);
            plain.extend_from_slice(&descriptor.encode());
        }
        FrameContents::Batch(items)
            if sequence != 0 && !items.is_empty() && items.len() <= MAX_BATCH =>
        {
            let mut length = 3usize;
            for item in items {
                length = length
                    .checked_add(ITEM_HEADER)
                    .and_then(|n| n.checked_add(item.payload.len()))
                    .ok_or(StoreError::ScanLimit)?;
            }
            if length > MAX_SNAPSHOT_MANIFEST_BYTES {
                return Err(StoreError::ScanLimit);
            }
            plain.reserve_exact(length);
            plain.push(3);
            plain.extend_from_slice(&(items.len() as u16).to_le_bytes());
            for item in items {
                plain.push(item.kind);
                plain.extend_from_slice(&item.key);
                plain.extend_from_slice(&item.revision.to_le_bytes());
                plain.extend_from_slice(&item.prior_record);
                plain.extend_from_slice(&(item.payload.len() as u32).to_le_bytes());
                plain.extend_from_slice(item.payload);
            }
        }
        _ => return Err(StoreError::Invalid),
    }
    let mut prefix = Vec::with_capacity(PREFIX);
    prefix.extend_from_slice(MAGIC);
    prefix.extend_from_slice(&0u32.to_le_bytes());
    prefix.extend_from_slice(&store_id);
    prefix.extend_from_slice(&sequence.to_le_bytes());
    prefix.extend_from_slice(&previous);
    // Length is unknown before sealing: normalized0 is part of format3 AAD;
    // the exact physical length is still committed by the fullframe hash chain
    // and independently authenticated durable head witness.
    let sealed = protector
        .seal(&context.aad(&prefix, native_file), &plain)
        .map_err(|_| StoreError::CorruptEvidence)?;
    let total = PREFIX
        .checked_add(sealed.len())
        .and_then(|n| n.checked_add(SUFFIX))
        .ok_or(StoreError::ScanLimit)?;
    if sealed.is_empty() || total > MAX_FRAME {
        return Err(StoreError::ScanLimit);
    }
    prefix[8..12].copy_from_slice(&(total as u32).to_le_bytes());
    let mut frame = prefix;
    frame.extend_from_slice(&sealed);
    let digest = hash(&frame);
    frame.extend_from_slice(&digest);
    frame.extend_from_slice(END);
    frame.extend_from_slice(&(total as u32).to_le_bytes());
    Ok(frame)
}
