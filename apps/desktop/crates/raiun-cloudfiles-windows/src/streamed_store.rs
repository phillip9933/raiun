//! Preserve-only ordinary v2 snapshots. This store grants local storage
//! verification only, never native capture, upload, clean-state or deletion
//! authority. The Windows adapter adds known legacy recovery metadata usage
//! to the conservative v2 accounting. Every legacy producer must ALSO use the
//! same persistent admission lock before production activation; an inventory
//! hook alone cannot coordinate an unmodified writer.
use crate::streamed_snapshot::{
    AuthenticatedSnapshotReader, EncodedSnapshot, LocalSnapshotCheck, MAX_SNAPSHOT_MANIFEST_BYTES,
    MAX_SNAPSHOT_SEALED_CHUNK_BYTES, SNAPSHOT_CHUNK_BYTES, SnapshotBinding, SnapshotError,
    SnapshotLimits, SnapshotManifest, encode_snapshot, open_manifest, recheck_container,
    verify_container,
};
use crate::{EditJournalScope, EditRecordProtector};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    io::{self, Read, Seek, Write},
    sync::Arc,
};
use zeroize::Zeroizing;

#[path = "namespace_file_delete_store.rs"]
pub mod namespace_file_delete_store;

#[path = "namespace_file_store.rs"]
pub mod namespace_file_store;

#[path = "namespace_rename_store.rs"]
pub mod namespace_rename_store;

#[path = "namespace_store.rs"]
pub mod namespace_store;

#[cfg(windows)]
#[allow(dead_code)] // Decoded/unbound until the packed owner binds its exact authenticated head.
#[path = "recovery_history_index.rs"]
pub(crate) mod recovery_history_index;

#[cfg(windows)]
#[allow(dead_code)] // Read-only/unbound original decoder view; no production writer.
#[path = "packed_decoder_directory.rs"]
pub(crate) mod packed_decoder_directory;

#[cfg(windows)]
#[allow(dead_code)] // Routed only once a Live packed owner is installed.
#[path = "packed_runtime_directory.rs"]
pub(crate) mod packed_runtime_directory;

// The SQLite modules have no production entry point until recovery migration
// and the independently authenticated checkpoint are integrated.
#[cfg(windows)]
#[path = "sqlite_quota_gate.rs"]
mod sqlite_quota_gate;
#[cfg(windows)]
pub(crate) use sqlite_quota_gate::{clear_quota_wakeup, wait_for_quota_wakeup};
#[cfg(windows)]
pub(crate) use sqlite_recovery_directory::release_parked_quota;
#[cfg(windows)]
#[allow(dead_code)]
#[path = "sqlite_recovery_body.rs"]
mod sqlite_recovery_body;
#[cfg(windows)]
#[allow(dead_code)]
#[path = "sqlite_recovery_directory.rs"]
mod sqlite_recovery_directory;
#[cfg(windows)]
pub(crate) use sqlite_recovery_directory::with_completion_quota;
#[cfg(windows)]
#[allow(dead_code)]
#[path = "sqlite_recovery_namespace.rs"]
mod sqlite_recovery_namespace;
#[cfg(windows)]
pub use sqlite_recovery_namespace::import::precheck_sqlite_recovery;
#[cfg(windows)]
pub use sqlite_recovery_namespace::{SQLITE_RECOVERY_HEAD_BYTES, SqliteRecoveryWitness};
#[cfg(windows)]
#[path = "sqlite_recovery_runtime.rs"]
pub(crate) mod sqlite_recovery_runtime;
#[cfg(windows)]
#[path = "sqlite_recovery_witness_native.rs"]
mod sqlite_recovery_witness_native;
#[cfg(windows)]
pub use sqlite_recovery_runtime::{
    SQLITE_RECOVERY_RUNTIME_READY, SqliteRecoveryHandle, SqliteRecoverySelection,
    VerifiedSqliteRecoverySelection, installed_sqlite_recovery, open_selected_sqlite_recovery,
    prepare_sqlite_recovery_activation, verify_unselected_sqlite_recovery,
};

#[path = "streamed_events.rs"]
mod events;
#[path = "streamed_retention.rs"]
mod retention;
#[cfg(windows)]
pub(crate) use events::CreateSnapshotAcknowledged;
#[cfg(windows)]
#[path = "streamed_metadata_memo.rs"]
mod metadata_memo;
#[cfg(windows)]
#[path = "streamed_validation.rs"]
mod validation;
#[cfg(windows)]
mod windows;
pub use events::{
    MAX_STREAMED_HISTORY, StreamedAttemptOutcome, StreamedAttemptState, StreamedDispatchLease,
    StreamedRecordKey, StreamedRecoveryMetadata,
};
pub use retention::{RetainedRecordObservation, RetainedRecordsInspection};
#[cfg(windows)]
pub(crate) const V2_STORE_ROOT: &str = "cloud-files-edit-journal-v2";
pub(crate) const V2_QUOTA_LOCK: &str = "quota.lock";
const META_LIMIT: usize = MAX_SNAPSHOT_MANIFEST_BYTES;
const SCOPE_DOMAIN: &[u8] = b"raiun/snapshot-store/scope/v2\0";
const RESERVE_DOMAIN: &[u8] = b"raiun/snapshot-store/reservation/v2\0";

/// Explicit logical ciphertext accounting, not physical disk reservation.
/// Retained reservation maxima AND actual bytes are charged conservatively.
#[derive(Clone, Copy, Debug)]
pub struct StorePolicy {
    pub max_content_bytes: u64,
    pub max_state_bytes: u64,
    pub max_entries: usize,
    pub max_metadata_bytes_per_scan: u64,
}
/// Hard ceilings for one COMPLETE history decode/fold whose allowance is
/// derived from what the owner policy legitimately retains (see
/// `StorePolicy::retained_history`). Owner-configured scan policies are
/// validated far below these, so ordinary per-operation scans are unchanged.
/// 4 x the validator's largest `max_state_bytes` (16 TiB): the effective
/// bound is always 4 x the store's own `max_state_bytes` (see below), so a
/// pass is never tighter than what the write path let the store accumulate.
pub(crate) const HISTORY_SCAN_BYTES_CEILING: u64 = 64 * 1024 * 1024 * 1024 * 1024;
/// Entry reads for one complete pass. Finished rows stay in the store after
/// their terminal receipts (they are not charged against `max_entries`) and a
/// complete pass must still read them, so this is sized for retained raw rows,
/// not live entries: the old 4 x 40,000 refused every startup once ~72,000 raw
/// rows were retained. The byte allowance remains the effective work bound.
pub(crate) const HISTORY_SCAN_ENTRIES_CEILING: usize =
    100 * raiun_core::windows_recovery_policy::MAX_STATE_ENTRIES_LIMIT;
/// Complete-history passes read every current record a bounded number of
/// times (namespace + snapshot + catalog joins, directory listings).
pub(crate) const HISTORY_SCAN_FACTOR: u64 = 4;

impl StorePolicy {
    /// Allowance for ONE complete pass over the retained packed history:
    /// at least the configured per-scan bound, scaled to the authenticated
    /// journal length / current record count, and never above the policy's
    /// own retained state (`max_state_bytes`, `max_entries`) times a fixed
    /// factor or the hard ceilings. A fixed 64 MiB per complete pass made
    /// every open/connect fail once history outgrew it.
    pub(crate) fn retained_history(self, journal_bytes: u64, records: usize) -> Self {
        let bytes = journal_bytes
            .saturating_mul(HISTORY_SCAN_FACTOR)
            .min(self.max_state_bytes.saturating_mul(HISTORY_SCAN_FACTOR))
            .min(HISTORY_SCAN_BYTES_CEILING);
        // Scaled to the authenticated raw record count (finished rows
        // included), not to `max_entries`, which bounds live entries only.
        let entries = records
            .saturating_mul(HISTORY_SCAN_FACTOR as usize)
            .min(HISTORY_SCAN_ENTRIES_CEILING);
        Self {
            max_metadata_bytes_per_scan: self.max_metadata_bytes_per_scan.max(bytes),
            max_entries: self.max_entries.max(entries),
            ..self
        }
    }
    fn codec(self) -> Result<SnapshotLimits, StoreError> {
        SnapshotLimits::new(
            self.max_content_bytes,
            self.max_state_bytes,
            self.max_content_bytes / SNAPSHOT_CHUNK_BYTES as u64
                + u64::from(self.max_content_bytes % SNAPSHOT_CHUNK_BYTES as u64 != 0),
        )
        .map_err(Into::into)
    }
    pub(crate) fn validate(self) -> Result<(), StoreError> {
        if self.max_entries < 4 || self.max_metadata_bytes_per_scan < META_LIMIT as u64 {
            return Err(StoreError::Invalid);
        }
        self.codec()?;
        Ok(())
    }
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum StoreError {
    Io,
    Busy,
    Invalid,
    Quota,
    ScanLimit,
    IncompleteEvidence,
    CorruptEvidence,
    PublicationUncertain,
    Snapshot(SnapshotError),
}
impl From<SnapshotError> for StoreError {
    fn from(value: SnapshotError) -> Self {
        Self::Snapshot(value)
    }
}
impl std::fmt::Display for StoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "local v2 snapshot store: {self:?}")
    }
}
impl std::error::Error for StoreError {}
fn io_error(_: io::Error) -> StoreError {
    StoreError::Io
}

/// Only for a failed nonblocking OS lock operation. fs2 documents its native
/// contention error separately; on Windows its raw code need not be WouldBlock.
#[cfg(windows)]
pub(crate) fn lock_error(error: io::Error) -> StoreError {
    if error.kind() == io::ErrorKind::WouldBlock
        || error.raw_os_error() == fs2::lock_contended_error().raw_os_error()
    {
        StoreError::Busy
    } else {
        StoreError::Io
    }
}

/// Map only a Windows sharing violation from opening the persistent quota
/// file to contention. This defers admission; it grants no recovery authority.
#[cfg(windows)]
pub(crate) fn quota_lock_open_error(error: io::Error) -> StoreError {
    if error.raw_os_error() == Some(32) {
        StoreError::Busy
    } else {
        io_error(error)
    }
}

#[cfg(all(windows, test))]
#[test]
fn native_lock_contention_is_busy_but_other_lock_errors_are_not() {
    assert_eq!(lock_error(fs2::lock_contended_error()), StoreError::Busy);
    assert_eq!(
        lock_error(io::Error::from(io::ErrorKind::WouldBlock)),
        StoreError::Busy
    );
    assert_eq!(
        lock_error(io::Error::from(io::ErrorKind::PermissionDenied)),
        StoreError::Io
    );
    assert_eq!(
        lock_error(io::Error::from(io::ErrorKind::Other)),
        StoreError::Io
    );
}

// Private, injected storage boundary. Only the Windows implementation is a
// production adapter. Test filesystem handles do not assert immutable parity.
#[derive(Clone, Copy, Eq, PartialEq)]
enum Identity {
    Native {
        volume: u64,
        file: u64,
    },
    #[cfg(windows)]
    Packed {
        store_id: [u8; 16],
        object_id: [u8; 32],
    },
    #[cfg(windows)]
    Sqlite {
        store_id: [u8; 16],
        object_id: [u8; 32],
    },
}
trait PinnedRead: Read + Seek + Send {
    fn identity(&self) -> Identity;
    fn len(&self) -> Result<u64, StoreError>;
    fn verify(&self) -> Result<(), StoreError>;
    fn lock_exclusive(&mut self) -> Result<(), StoreError>;
}
trait StageWrite: Write {
    fn sync(&self) -> Result<(), StoreError>;
}
// Persistent lock entries carry identity only and never accept data.
#[cfg(windows)]
struct EmptyStage;
#[cfg(windows)]
impl Write for EmptyStage {
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        if buffer.is_empty() {
            Ok(0)
        } else {
            Err(io::Error::other(StoreError::Invalid))
        }
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
#[cfg(windows)]
impl StageWrite for EmptyStage {
    fn sync(&self) -> Result<(), StoreError> {
        Ok(())
    }
}
#[cfg(windows)]
struct FileJoinRevision {
    store_id: [u8; 16],
    membership: [u8; 32],
}

#[cfg(windows)]
struct FileJoinReadSet<'a> {
    scope_key: &'a str,
    join_id: &'a str,
    original_id: &'a str,
    successor_id: Option<&'a str>,
}

/// A fresh COMPLETE FileJoin walk, with only the requested record's names
/// retained. The caller still debits every visible entry before decoding it.
#[cfg(windows)]
struct ScopedFileJoinEntries {
    names: Vec<String>,
    visible_entries: usize,
}

#[cfg(windows)]
#[derive(Clone, Copy, Eq, PartialEq)]
struct RemoteVerifiedDirectoryIdentity {
    store_id: [u8; 16],
    token: [u8; 32],
    object: [u8; 32],
    owner: usize,
    source: usize,
}

/// One new immutable member of an atomically published group.
#[cfg_attr(not(windows), allow(dead_code))]
enum NewMember<'a> {
    Metadata { name: &'a str, sealed: &'a [u8] },
    Lock { name: &'a str },
}

/// Consecutive publication steps of ONE record that no native, remote or
/// cancellation check separates. A crash leaves either none or all of them.
#[cfg_attr(not(windows), allow(dead_code))]
struct MemberGroup<'a> {
    /// Finished stage, final name and original stage identity.
    body: Option<(&'a str, &'a str, Identity)>,
    members: &'a [NewMember<'a>],
}

trait Directory: Send + Sync {
    /// Only the nonescaping, quota-held fresh-create query opts in.
    fn parallel_metadata_verification(&self) -> bool {
        false
    }
    /// Only production adapters with no-write/no-delete-sharing reader pins
    /// may reuse authenticated metadata within one retained quota observation.
    fn immutable_metadata_reads(&self) -> bool {
        false
    }
    /// Opt in only while the caller retains the quota lease for one query.
    /// The returned directory and all of its children must drop before that
    /// lease; injected adapters preserve their original checked reads.
    #[cfg(windows)]
    fn with_query_metadata_reads(&self) -> Option<Arc<dyn Directory>> {
        None
    }
    fn verify(&self) -> Result<(), StoreError>;
    /// Metadata-only accounting; default is for injected synthetic storage.
    fn external_recovery_usage(&self, _policy: StorePolicy) -> Result<(u64, usize), StoreError> {
        Ok((0, 0))
    }
    /// Only the Live packed owner answers: its complete typed accounting
    /// charge (bootstrap + every escrow grant maximum). When Some, it REPLACES
    /// the per-call v2 tree walk; escrow grants are the capacity enforcement
    /// and each new grant performs the full original inventory.
    fn packed_usage(&self) -> Option<Result<(u64, usize), StoreError>> {
        None
    }
    /// A backend may account for stored and in-flight bytes without proving
    /// the packed store's catalog or history invariants.
    fn accounted_usage(&self) -> Option<Result<(u64, usize), StoreError>> {
        self.packed_usage()
    }
    /// Scope registration for packed refold binding; no-op elsewhere.
    fn note_scope(&self, _key: &str, _scope: &EditJournalScope) -> Result<(), StoreError> {
        Ok(())
    }
    /// Body stage creation bound to its observed local file (packed round
    /// grants charge the body to that observed target). Default: create().
    fn create_stage_for(
        &self,
        name: &str,
        _target: crate::LocalFileIdentity,
    ) -> Result<(Box<dyn StageWrite>, Identity), StoreError> {
        self.create(name)
    }
    fn entries(&self, limit: usize) -> Result<Vec<String>, StoreError>;
    /// Complete FileJoin listing with the same bounds as entries().
    fn file_join_entries(&self, limit: usize) -> Result<Vec<String>, StoreError> {
        self.entries(limit)
    }
    /// Optional full-walk adapter, never indexed/remembered membership. Every
    /// current descriptor and unrelated visible name retains its original
    /// validation; None preserves the original complete-name decoder path.
    #[cfg(windows)]
    fn scoped_file_join_entries(
        &self,
        _record_id: &str,
        _limit: usize,
    ) -> Result<Option<ScopedFileJoinEntries>, StoreError> {
        Ok(None)
    }
    /// Only a verified v3 owner may return the COMPLETE immediate children
    /// whose exact prefix is record_id + '.'. Never a substring/filter hint.
    /// Native/injected adapters keep the original full-name validation path.
    fn selected_record_entries(
        &self,
        _record_id: &str,
        _limit: usize,
    ) -> Result<Option<Vec<String>>, StoreError> {
        Ok(None)
    }
    fn child(&self, name: &str, create: bool) -> Result<Arc<dyn Directory>, StoreError>;
    fn create(&self, name: &str) -> Result<(Box<dyn StageWrite>, Identity), StoreError>;
    /// Only an active v3 typed owner may handle this create-only metadata
    /// publication. true means exact original sealed bytes were synchronously
    /// committed AND the matching durable head/readback verified. No generic
    /// payload, replace, grant/claim injection or quota bypass is admitted.
    /// Native/injected adapters return false and retain their EXACT old path.
    fn persist_metadata_atomic(&self, _name: &str, _sealed: &[u8]) -> Result<bool, StoreError> {
        Ok(false)
    }
    /// Publish one record's group in a single durable transaction, in order and
    /// with every check of the separate steps. Returns the member identities.
    /// None means nothing was written and the caller keeps its separate steps.
    fn persist_group_atomic(
        &self,
        _group: &MemberGroup<'_>,
    ) -> Result<Option<Vec<Identity>>, StoreError> {
        Ok(None)
    }
    /// Capture the selected FileJoin and snapshot authority before their proofs are read.
    #[cfg(windows)]
    fn file_join_revision(
        &self,
        _selection: &FileJoinReadSet<'_>,
    ) -> Result<Option<FileJoinRevision>, StoreError> {
        Ok(None)
    }
    /// Publish a typed terminal event and settle its matching obligations together.
    #[cfg(windows)]
    fn persist_file_join_terminal(
        &self,
        _terminal: &namespace_file_store::SealedFileJoinSettlement<'_>,
    ) -> Result<(), StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    #[cfg(windows)]
    fn remote_verified_group_identity(&self) -> Option<RemoteVerifiedDirectoryIdentity> {
        None
    }
    /// Publish checked ordinary RemoteVerified events and confirm the complete
    /// group in a fresh committed view while retaining the same owner custody.
    #[cfg(windows)]
    fn persist_remote_verified_group(
        &self,
        _requests: &[namespace_file_store::PreparedRemoteVerified<'_>],
        _external_usage: (u64, usize),
    ) -> Result<(), StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    /// Persist a checked capture reservation together with its capacity hold.
    /// The caller retains the same quota lease used for capture admission.
    #[cfg(windows)]
    fn persist_capture_reservation(
        &self,
        _reservation: &SealedCaptureReservation<'_>,
    ) -> Result<bool, StoreError> {
        Ok(false)
    }
    #[cfg(windows)]
    fn has_atomic_capture_admission(&self) -> bool {
        false
    }
    /// Only the complete exact-head packed owner may answer this original
    /// duplicate predicate. None keeps the native/injected full decoder path;
    /// unavailable or incomplete packed evidence is an error, never Some(false).
    fn file_create_duplicate(
        &self,
        _scope: &EditJournalScope,
        _snapshot_commitment: &[u8; 32],
        _file: crate::LocalFileIdentity,
        _parent: crate::LocalFileIdentity,
        _name: &str,
    ) -> Result<Option<bool>, StoreError> {
        Ok(None)
    }
    /// Indexed folder-publication duplicate rule for `scope`'s records:
    /// Some(Some(id)) names the first owning record, Some(None) proves there is
    /// none, and None keeps the caller's original complete decode.
    fn directory_create_owner(
        &self,
        _scope: &EditJournalScope,
        _native_file: crate::LocalFileIdentity,
        _parent_file: crate::LocalFileIdentity,
        _name: &str,
    ) -> Result<Option<Option<String>>, StoreError> {
        Ok(None)
    }
    fn open(&self, name: &str) -> Result<Box<dyn PinnedRead>, StoreError>;
    /// One bounded metadata read. The default preserves the original injected
    /// adapter's open/length/debit/read/EOF/verify sequence exactly.
    fn read_metadata_checked(
        &self,
        name: &str,
        metadata_limit: u64,
        remaining: &mut u64,
    ) -> Result<Vec<u8>, StoreError> {
        let mut file = self.open(name)?;
        let length = file.len()?;
        if length == 0 || length > metadata_limit {
            return Err(StoreError::CorruptEvidence);
        }
        *remaining = (*remaining)
            .checked_sub(length)
            .ok_or(StoreError::ScanLimit)?;
        let mut bytes = vec![0; length as usize];
        file.read_exact(&mut bytes).map_err(io_error)?;
        let mut end = [0];
        if file.read(&mut end).map_err(io_error)? != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        file.verify()?;
        Ok(bytes)
    }
    /// The shared allowance is debited after length validation, before any
    /// allocation or data read. No independent worker byte allowance exists.
    #[cfg(windows)]
    fn read_metadata_with_debit(
        &self,
        name: &str,
        metadata_limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), StoreError>,
    ) -> Result<Vec<u8>, StoreError> {
        let mut file = self.open(name)?;
        let length = file.len()?;
        if length == 0 || length > metadata_limit {
            return Err(StoreError::CorruptEvidence);
        }
        debit(length)?;
        let mut bytes = vec![0; length as usize];
        file.read_exact(&mut bytes).map_err(io_error)?;
        let mut end = [0];
        if file.read(&mut end).map_err(io_error)? != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        file.verify()?;
        Ok(bytes)
    }
    /// Only backends with a single verified read snapshot opt in. None
    /// means use the original individual reads, never retry a failed pair.
    fn read_metadata_pair(
        &self,
        _names: [&str; 2],
        _budget: &mut Budget,
    ) -> Result<Option<[Vec<u8>; 2]>, StoreError> {
        Ok(None)
    }
    /// Complete metadata-only size observation. Injected adapters keep the
    /// original per-file open/length path, with no partial result.
    fn metadata_sizes(&self, names: &[String]) -> Result<Vec<u64>, StoreError> {
        names.iter().map(|name| self.open(name)?.len()).collect()
    }
    /// Open only the persistent admission lock. Injected stores retain the
    /// previous generic-open behavior unless they provide a native adapter.
    fn open_quota_lock(&self) -> Result<Box<dyn PinnedRead>, StoreError> {
        self.open(V2_QUOTA_LOCK)
    }
    /// Serialize a read-only inspection. This lock grants no storage capacity.
    #[cfg(windows)]
    fn open_quota_lock_for_inspection(&self) -> Result<Box<dyn PinnedRead>, StoreError> {
        self.open_quota_lock()
    }
    fn publish(&self, stage: &str, final_name: &str, identity: Identity) -> Result<(), StoreError>;
}

fn metadata_sizes_checked(
    directory: &dyn Directory,
    names: &[String],
) -> Result<Vec<u64>, StoreError> {
    let sizes = directory.metadata_sizes(names)?;
    if sizes.len() != names.len() {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(sizes)
}

/// Owns the admitted state's entire v2 root. It cannot open arbitrary paths.
pub struct SnapshotStore {
    root: Arc<dyn Directory>,
    scope: EditJournalScope,
    key: String,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
}
impl SnapshotStore {
    #[cfg(windows)]
    pub(crate) fn supports_worker_completion(&self) -> bool {
        self.root.has_atomic_capture_admission()
    }
    #[cfg(windows)]
    pub fn create_or_open(
        admitted_state: Arc<raiun_control_windows::PrivateDirectory>,
        scope: EditJournalScope,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
    ) -> Result<Arc<Self>, StoreError> {
        Self::create_or_open_admitted(
            crate::recovery_state::RecoveryStateRoot::modern(admitted_state),
            scope,
            protector,
            policy,
        )
    }
    #[cfg(windows)]
    pub(crate) fn create_or_open_admitted(
        admitted_state: Arc<crate::recovery_state::RecoveryStateRoot>,
        scope: EditJournalScope,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
    ) -> Result<Arc<Self>, StoreError> {
        Self::from_directory(
            windows::root(admitted_state, V2_STORE_ROOT, true)?,
            scope,
            protector,
            policy,
        )
    }
    #[cfg(windows)]
    pub fn open_existing(
        admitted_state: Arc<raiun_control_windows::PrivateDirectory>,
        scope: EditJournalScope,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
    ) -> Result<Arc<Self>, StoreError> {
        Self::open_existing_admitted(
            crate::recovery_state::RecoveryStateRoot::modern(admitted_state),
            scope,
            protector,
            policy,
        )
    }
    #[cfg(windows)]
    pub(crate) fn open_existing_admitted(
        admitted_state: Arc<crate::recovery_state::RecoveryStateRoot>,
        scope: EditJournalScope,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
    ) -> Result<Arc<Self>, StoreError> {
        Self::from_directory(
            windows::root(admitted_state, V2_STORE_ROOT, false)?,
            scope,
            protector,
            policy,
        )
    }
    /// Read-only authenticated v2 scope catalogs. No selected/dummy scope,
    /// body reads, directory creation or recovery/dispatch authority.
    #[cfg(windows)]
    pub fn discover_state_scopes(
        admitted_state: Arc<raiun_control_windows::PrivateDirectory>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
    ) -> Result<Vec<EditJournalScope>, StoreError> {
        Self::discover_state_scopes_bounded(
            crate::recovery_state::RecoveryStateRoot::modern(admitted_state),
            protector,
            policy,
            &mut DiscoveryBudget::new(policy),
        )
    }
    /// Share this budget across global catalogs and every selected scope.
    #[cfg(windows)]
    pub(crate) fn discover_state_scopes_bounded(
        admitted_state: Arc<crate::recovery_state::RecoveryStateRoot>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        budget: &mut DiscoveryBudget,
    ) -> Result<Vec<EditJournalScope>, StoreError> {
        policy.validate()?;
        let Some(root) = windows::existing_root(admitted_state, V2_STORE_ROOT)? else {
            return Ok(Vec::new());
        };
        discover_scope_catalogs_bounded(&*root, &*protector, policy, budget)
    }
    /// Metadata-only namespace history for an exact admitted provider/root.
    /// Missing state stays absent; this cannot create storage or grant dispatch.
    #[cfg(windows)]
    pub(crate) fn namespace_history_summary_existing(
        admitted_state: Arc<crate::recovery_state::RecoveryStateRoot>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        provider: &crate::ProviderScope,
        root: crate::ConfiguredRootIdentity,
    ) -> Result<namespace_rename_store::NamespaceHistorySummary, StoreError> {
        policy.validate()?;
        namespace_rename_store::history_summary_existing(
            windows::existing_root(admitted_state, V2_STORE_ROOT)?,
            protector,
            policy,
            provider,
            root,
        )
    }

    /// Explicit support inspection only; adds bounded static pending phases.
    /// Ordinary guards keep using the lighter summary without these reads.
    #[cfg(windows)]
    pub(crate) fn namespace_history_diagnostic_existing(
        admitted_state: Arc<crate::recovery_state::RecoveryStateRoot>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        provider: &crate::ProviderScope,
        root: crate::ConfiguredRootIdentity,
    ) -> Result<namespace_rename_store::NamespaceHistorySummary, StoreError> {
        policy.validate()?;
        namespace_rename_store::history_summary_diagnostic_existing(
            windows::existing_root(admitted_state, V2_STORE_ROOT)?,
            protector,
            policy,
            provider,
            root,
        )
    }

    /// Point-in-time content health for one authenticated provider/root. The
    /// existing v2 quota lease spans global catalog validation, v2 metadata
    /// discovery and the caller's bounded legacy scan. Namespace record bodies
    /// are not opened or counted as content. `scan_legacy` receives the same
    /// remaining work budget and must not mutate state. Its read policy is
    /// selected explicitly by the caller: strict metadata-only classification
    /// or the separately named bounded full-authentication legacy compatibility
    /// query. There is no silent fallback between those policies. This read
    /// does not replace the native callback admission fence required before
    /// callers later perform remote work.
    #[cfg(windows)]
    pub(crate) fn content_history_pending_existing(
        admitted_state: Arc<crate::recovery_state::RecoveryStateRoot>,
        protector: Arc<dyn EditRecordProtector>,
        mut policy: StorePolicy,
        provider: &crate::ProviderScope,
        physical_root: crate::ConfiguredRootIdentity,
        scan_legacy: impl FnOnce(&mut DiscoveryBudget) -> Result<bool, StoreError>,
    ) -> Result<bool, StoreError> {
        policy.validate()?;
        if physical_root.file_index == 0
            || [
                provider.profile_id(),
                provider.account_id(),
                provider.server_origin(),
            ]
            .iter()
            .any(|value| {
                value.is_empty() || value.len() > 4096 || value.chars().any(char::is_control)
            })
            || raiun_opencloud::validate_captured_server_origin(provider.server_origin()).is_err()
        {
            return Err(StoreError::Invalid);
        }
        policy.max_entries = policy
            .max_entries
            .min(crate::streamed_store::HISTORY_SCAN_ENTRIES_CEILING);
        policy.max_metadata_bytes_per_scan = policy
            .max_metadata_bytes_per_scan
            .min(crate::streamed_store::HISTORY_SCAN_BYTES_CEILING);
        let mut budget = DiscoveryBudget::new(policy);
        let Some(root) = windows::existing_root(Arc::clone(&admitted_state), V2_STORE_ROOT)? else {
            // There is no v2 tree/quota to lock. The legacy reader remains
            // existing-only and can report evidence or refuse; it cannot
            // create a missing v2 lock just to make the scan appear healthy.
            let legacy_pending = scan_legacy(&mut budget)?;
            admitted_state.verify_path().map_err(io_error)?;
            if windows::existing_root(Arc::clone(&admitted_state), V2_STORE_ROOT)?.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            return Ok(legacy_pending);
        };

        root.verify()?;
        let names = root.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        if !names.iter().any(|name| name == V2_QUOTA_LOCK) {
            return Err(StoreError::IncompleteEvidence);
        }
        let mut lock = root.open_quota_lock_for_inspection()?;
        if lock.len()? != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        lock.lock_exclusive()?;
        lock.verify()?;
        root.verify()?;
        admitted_state.verify_path().map_err(io_error)?;

        // Re-enumerate after acquiring the existing lock. The same budget
        // covers these names, every authenticated format, record metadata,
        // and the legacy scanner callback.
        let names = root.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        let catalogs = validate_root_catalog_scope_union(&*root, &*protector, &names, &mut budget)?;
        let mut pending = false;
        let mut record_count = 0usize;
        let mut seen = std::collections::HashSet::new();
        for scope in catalogs.snapshots.into_iter().filter(|scope| {
            scope.profile_id == provider.profile_id()
                && scope.server_origin == provider.server_origin()
                && scope.account_subject == provider.account_id()
                && scope.root_volume_serial == physical_root.volume_serial
                && scope.root_file_index == physical_root.file_index
        }) {
            // Reuse the already pinned root handle; no second root open and no
            // account/root guessed from a record body.
            let store = SnapshotStore::from_directory(
                Arc::clone(&root),
                scope,
                Arc::clone(&protector),
                policy,
            )?;
            let records = store.discover_recovery_records_bounded(&mut budget)?;
            if !records.held.is_empty() {
                pending = true;
            }
            for binding in records.held {
                record_count = record_count.checked_add(1).ok_or(StoreError::ScanLimit)?;
                if record_count > raiun_core::windows_recovery_policy::MAX_STATE_ENTRIES_LIMIT
                    || !seen.insert((binding.record_id, binding.generation))
                {
                    return Err(StoreError::ScanLimit);
                }
            }
            for record in records.complete {
                record_count = record_count.checked_add(1).ok_or(StoreError::ScanLimit)?;
                if record_count > raiun_core::windows_recovery_policy::MAX_STATE_ENTRIES_LIMIT
                    || !seen.insert((record.key.record_id().to_owned(), record.key.generation()))
                {
                    return Err(StoreError::ScanLimit);
                }
                if !matches!(
                    record.state,
                    StreamedAttemptState::LocallyAcknowledged { .. }
                        | StreamedAttemptState::Superseded { .. }
                ) {
                    pending = true;
                }
            }
        }

        let legacy_pending = scan_legacy(&mut budget)?;
        root.verify()?;
        lock.verify()?;
        admitted_state.verify_path().map_err(io_error)?;
        Ok(pending || legacy_pending)
    }

    /// Bind the original namespace decoder to the selected SQLite head during connect.
    #[cfg(windows)]
    pub(crate) fn sqlite_namespace_summary(
        state: &crate::recovery_state::RecoveryStateRoot,
        owner: &sqlite_recovery_runtime::SqliteRecoveryHandle,
        provider: &crate::ProviderScope,
        physical: crate::ConfiguredRootIdentity,
    ) -> Result<namespace_rename_store::NamespaceHistorySummary, StoreError> {
        state.verify_path().map_err(io_error)?;
        let root = owner.root()?;
        let mut lock = root.open_quota_lock_for_inspection()?;
        if lock.len()? != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        lock.lock_exclusive()?;
        let summary =
            owner
                .namespace()
                .with_history(owner.source(), provider, physical, None, |index| {
                    index
                        .namespace_summary()
                        .ok_or(StoreError::IncompleteEvidence)
                })?;
        lock.verify()?;
        state.verify_path().map_err(io_error)?;
        Ok(summary)
    }

    /// Joint fresh-create custody health, never historical replay or native
    /// completion proof. The existing quota lease and one allowance span both
    /// namespace and content history plus the caller's existing legacy policy.
    #[cfg(windows)]
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn fresh_create_space_pending_existing(
        admitted_state: Arc<crate::recovery_state::RecoveryStateRoot>,
        protector: Arc<dyn EditRecordProtector>,
        mut policy: StorePolicy,
        provider: &crate::ProviderScope,
        physical_root: crate::ConfiguredRootIdentity,
        candidate_scope: &EditJournalScope,
        candidate_target: Option<&crate::fresh_create_target::FreshCreateTarget>,
        namespace_configured: bool,
        trace: Option<&crate::creation_preparation::Trace>,
        scan_legacy: impl FnOnce(&mut DiscoveryBudget) -> Result<bool, StoreError>,
    ) -> Result<bool, StoreError> {
        (|| {
            policy.validate()?;
            validate_scope(candidate_scope)?;
            if physical_root.file_index == 0
                || candidate_scope.profile_id != provider.profile_id()
                || candidate_scope.account_subject != provider.account_id()
                || candidate_scope.server_origin != provider.server_origin()
                || candidate_scope.root_volume_serial != physical_root.volume_serial
                || candidate_scope.root_file_index != physical_root.file_index
                || raiun_opencloud::validate_captured_server_origin(provider.server_origin())
                    .is_err()
            {
                return Err(StoreError::Invalid);
            }
            policy.max_entries = policy
                .max_entries
                .min(crate::streamed_store::HISTORY_SCAN_ENTRIES_CEILING);
            policy.max_metadata_bytes_per_scan = policy
                .max_metadata_bytes_per_scan
                .min(crate::streamed_store::HISTORY_SCAN_BYTES_CEILING);
            let mut budget = DiscoveryBudget::new(policy);
            let packed = packed_runtime_directory::installed_for(admitted_state.identity());
            let sqlite = sqlite_recovery_runtime::installed_for(admitted_state.identity());
            if packed.is_some() || sqlite.is_some() {
                // Packed mode: the SAME in-process quota serialization, then the
                // owner's bound complete-decoder history (refolded, or rebuilt
                // only when a refold is impossible). No per-call history walk.
                let root = match (&packed, &sqlite) {
                    (Some(owner), None) => {
                        packed_runtime_directory::packed_root(Arc::clone(owner))?
                    }
                    (None, Some(owner)) => owner.root()?,
                    _ => return Err(StoreError::IncompleteEvidence),
                };
                if let Some(trace) = trace {
                    trace.enter(crate::creation_preparation::Stage::RecoveryQuotaLock);
                }
                let mut lock = root.open_quota_lock_for_inspection()?;
                if lock.len()? != 0 {
                    return Err(StoreError::CorruptEvidence);
                }
                lock.lock_exclusive()?;
                if let Some(trace) = trace {
                    trace.enter(crate::creation_preparation::Stage::NamespaceScan);
                }
                let classification = if let Some(owner) = sqlite {
                    owner.namespace().with_history(
                        owner.source(),
                        provider,
                        physical_root,
                        Some(candidate_scope),
                        |index| {
                            index.classify_v2(
                                provider,
                                physical_root,
                                candidate_scope,
                                candidate_target,
                                namespace_configured,
                            )
                        },
                    )?
                } else {
                    packed
                        .ok_or(StoreError::IncompleteEvidence)?
                        .classify_fresh(
                            provider,
                            physical_root,
                            candidate_scope,
                            candidate_target,
                            namespace_configured,
                            &mut budget,
                        )?
                };
                if let Some(trace) = trace {
                    trace.enter(crate::creation_preparation::Stage::LegacyScan);
                }
                let legacy_pending = scan_legacy(&mut budget)?;
                lock.verify()?;
                admitted_state.verify_path().map_err(io_error)?;
                // Same pending labels as the loose path (namespace, then
                // snapshot, then legacy); never mislabel decoded history as
                // the legacy scan.
                if let Some(trace) = trace {
                    use crate::creation_preparation::Stage;
                    use recovery_history_index::SnapshotBlocker;
                    let pending_stage = if classification.namespace_pending() {
                        Some(crate::creation_preparation::Stage::NamespacePending)
                    } else if let Some(blocker) = classification.snapshot_blocker() {
                        Some(match blocker {
                            SnapshotBlocker::HeldCapture => Stage::UnfinishedCapturePending,
                            SnapshotBlocker::UnjoinedNotAttempted => Stage::UnjoinedCapturePending,
                            SnapshotBlocker::OtherPending => Stage::SnapshotPending,
                        })
                    } else if legacy_pending {
                        Some(crate::creation_preparation::Stage::LegacyPending)
                    } else {
                        None
                    };
                    if let Some(stage) = pending_stage {
                        trace.enter(stage);
                        trace.category(crate::creation_preparation::Category::Pending);
                    }
                }
                return Ok(classification.pending() || legacy_pending);
            }
            let Some(root) = windows::existing_root(Arc::clone(&admitted_state), V2_STORE_ROOT)?
            else {
                if let Some(trace) = trace {
                    trace.enter(crate::creation_preparation::Stage::LegacyScan);
                }
                let pending = scan_legacy(&mut budget)?;
                if let Some(trace) = trace {
                    trace.enter(crate::creation_preparation::Stage::RecoveryFinal);
                }
                admitted_state.verify_path().map_err(io_error)?;
                if windows::existing_root(Arc::clone(&admitted_state), V2_STORE_ROOT)?.is_some() {
                    return Err(StoreError::IncompleteEvidence);
                }
                if pending && let Some(trace) = trace {
                    trace.enter(crate::creation_preparation::Stage::LegacyPending);
                    trace.category(crate::creation_preparation::Category::Pending);
                }
                return Ok(pending);
            };
            root.verify()?;
            let names = root.entries(budget.remaining_entries())?;
            budget.entries(names.len())?;
            if !names.iter().any(|name| name == V2_QUOTA_LOCK) {
                return Err(StoreError::IncompleteEvidence);
            }
            if let Some(trace) = trace {
                trace.enter(crate::creation_preparation::Stage::RecoveryQuotaOpen);
            }
            let mut lock = root.open_quota_lock()?;
            if lock.len()? != 0 {
                return Err(StoreError::CorruptEvidence);
            }
            if let Some(trace) = trace {
                trace.enter(crate::creation_preparation::Stage::RecoveryQuotaLock);
            }
            lock.lock_exclusive()?;
            lock.verify()?;
            root.verify()?;
            admitted_state.verify_path().map_err(io_error)?;

            // This shadow is declared after the quota lease: all query-owned
            // immutable reader pins drop first, including on every error exit.
            // Neither this directory nor its children escape this query.
            let root = root.with_query_metadata_reads().unwrap_or(root);

            // This one retained-quota v2 metadata traversal may reread the same
            // sealed scope, manifest, reservation or event several times. Keep
            // every current identity/budget/join check. Immutable reader pins
            // retain exact sealed bytes; this protector reuses only successful
            // decodes of byte-identical ciphertext + AAD.
            // The legacy callback captures its original protector separately.
            let protector = metadata_memo::MetadataOpenMemo::scoped(protector);

            if let Some(trace) = trace {
                trace.enter(crate::creation_preparation::Stage::NamespaceScan);
            }
            let (summary, exemptions) =
                namespace_rename_store::history_summary_for_fresh_create_space_existing_locked(
                    Arc::clone(&root),
                    Arc::clone(&protector),
                    policy,
                    provider,
                    physical_root,
                    candidate_scope,
                    candidate_target,
                    &mut budget,
                )?;
            // Keep every unknown/unconfigured-format and summary-bound refusal.
            // Exact-target independence is considered only in this joint scan;
            // generic pending observations never become clean or replayable.
            if let Some(trace) = trace {
                trace.enter(crate::creation_preparation::Stage::NamespaceValidation);
            }
            let _ = namespace_rename_store::history_unresolved_for_fresh_create(
                &summary,
                namespace_configured,
            )
            .map_err(|_| StoreError::IncompleteEvidence)?;
            let excluded_files = summary
                .file_acknowledged_join_gaps
                .checked_add(exemptions.len())
                .ok_or(StoreError::ScanLimit)?;
            let remaining_files = summary
                .file_unresolved
                .checked_sub(excluded_files)
                .ok_or(StoreError::CorruptEvidence)?;
            // The generic unresolved count stays intact. Only this exact new
            // SDK-qualified target can exclude a fully authenticated verified
            // directory whose child is outside its complete fresh ancestry.
            let remaining_directories = summary
                .directory_unresolved
                .checked_sub(summary.directory_fresh_create_additive)
                .ok_or(StoreError::CorruptEvidence)?;
            let namespace_pending = summary.unresolved != 0
                || remaining_directories != 0
                || summary.delete_unresolved != 0
                || remaining_files != 0;
            let mut matched = vec![false; exemptions.len()];

            // The same retained root/quota lease covers the content view. Preserve
            // its existing body length/pin checks and legacy read policy; no body
            // bytes are decoded by this v2 metadata traversal.
            if let Some(trace) = trace {
                trace.enter(crate::creation_preparation::Stage::SnapshotScan);
            }
            let mut snapshot_pending = false;
            let names = root.entries(budget.remaining_entries())?;
            budget.entries(names.len())?;
            let catalogs =
                validate_root_catalog_scope_union(&*root, &*protector, &names, &mut budget)?;
            let mut record_count = 0usize;
            let mut seen = std::collections::HashSet::new();
            for scope in catalogs.snapshots.into_iter().filter(|scope| {
                scope.profile_id == provider.profile_id()
                    && scope.server_origin == provider.server_origin()
                    && scope.account_subject == provider.account_id()
                    && scope.root_volume_serial == physical_root.volume_serial
                    && scope.root_file_index == physical_root.file_index
            }) {
                let store = SnapshotStore::from_directory(
                    Arc::clone(&root),
                    scope,
                    Arc::clone(&protector),
                    policy,
                )?;
                for record in store.discover_records_bounded(&mut budget)? {
                    record_count = record_count.checked_add(1).ok_or(StoreError::ScanLimit)?;
                    if record_count > raiun_core::windows_recovery_policy::MAX_STATE_ENTRIES_LIMIT
                        || !seen
                            .insert((record.key.record_id().to_owned(), record.key.generation()))
                    {
                        return Err(StoreError::ScanLimit);
                    }
                    if let Some(index) = exemptions.iter().position(|key| key == &record.key) {
                        if matched[index] || record.state != StreamedAttemptState::NotAttempted {
                            return Err(StoreError::CorruptEvidence);
                        }
                        matched[index] = true;
                    } else if !matches!(
                        record.state,
                        StreamedAttemptState::LocallyAcknowledged { .. }
                            | StreamedAttemptState::Superseded { .. }
                    ) {
                        snapshot_pending = true;
                    }
                }
            }
            if let Some(trace) = trace {
                trace.enter(crate::creation_preparation::Stage::ExemptionMatch);
            }
            if matched.iter().any(|matched| !matched) {
                return Err(StoreError::IncompleteEvidence);
            }
            // No decoded v2 metadata survives into the separate legacy/full-body
            // authentication callback, which retains its original protector.
            drop(protector);
            if let Some(trace) = trace {
                trace.enter(crate::creation_preparation::Stage::LegacyScan);
            }
            let legacy_pending = scan_legacy(&mut budget)?;
            if let Some(trace) = trace {
                trace.enter(crate::creation_preparation::Stage::RecoveryFinal);
            }
            root.verify()?;
            lock.verify()?;
            admitted_state.verify_path().map_err(io_error)?;
            if let Some(trace) = trace {
                let pending_stage = if namespace_pending {
                    Some(crate::creation_preparation::Stage::NamespacePending)
                } else if snapshot_pending {
                    Some(crate::creation_preparation::Stage::SnapshotPending)
                } else if legacy_pending {
                    Some(crate::creation_preparation::Stage::LegacyPending)
                } else {
                    None
                };
                if let Some(stage) = pending_stage {
                    trace.enter(stage);
                    trace.category(crate::creation_preparation::Category::Pending);
                }
            }
            Ok(namespace_pending || snapshot_pending || legacy_pending)
        })()
        .inspect_err(|error| {
            if let Some(trace) = trace {
                trace.store(*error);
            }
        })
    }

    fn from_directory(
        root: Arc<dyn Directory>,
        scope: EditJournalScope,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
    ) -> Result<Arc<Self>, StoreError> {
        policy.validate()?;
        validate_scope(&scope)?;
        root.verify()?;
        let key = scope_key(&scope)?;
        root.note_scope(&key, &scope)?;
        Ok(Arc::new(Self {
            root,
            scope,
            key,
            protector,
            policy,
        }))
    }

    #[cfg(windows)]
    fn validate_native_capture(
        &self,
        binding: &SnapshotBinding,
        target: &crate::native::native_file_create::NativeStorageCaptureTarget<'_>,
    ) -> Result<(), StoreError> {
        let root = target.root();
        let components = target
            .components()
            .iter()
            .map(String::as_str)
            .collect::<Vec<_>>();
        let (name, parent) = components.split_last().ok_or(StoreError::Invalid)?;
        if target.scope() != &self.scope
            || binding.scope != self.scope
            || target.scope().root_volume_serial != root.volume_serial
            || target.scope().root_file_index != root.file_index
            || target.local_file().volume_serial != root.volume_serial
            || target.local_file().file_index == 0
            || target.positive_usn() <= 0
            || binding.local_file != target.local_file()
            || binding.generation != target.generation()
            || target.generation() == 0
            || binding.content_len != target.content_len()
            || binding.relative_path != target.relative_path()
            || crate::personal_create_relative(parent, name).as_deref()
                != Some(target.relative_path())
            || binding.remote.is_some()
        {
            return Err(StoreError::Invalid);
        }
        target
            .reverify()
            .map_err(|_| StoreError::IncompleteEvidence)?;
        Ok(())
    }

    // Only bounded SQLite captures can cross the worker/owner boundary.
    // An encoded reply owns neither a reservation nor permission to send.
    #[cfg(windows)]
    pub(crate) fn prepare_native_capture(
        self: &Arc<Self>,
        binding: SnapshotBinding,
        target: &crate::native::native_file_create::NativeStorageCaptureTarget<'_>,
        source: &mut dyn Read,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<PreparedCapture, StoreError> {
        if !self.supports_worker_completion() || binding.content_len > MAX_PREPARED_CAPTURE_BYTES {
            return Err(StoreError::Invalid);
        }
        self.validate_native_capture(&binding, target)?;
        let (binding, reserved_bytes) = self.prepare_capture_binding(binding)?;
        // v3 uses a 60-byte header and 40 bytes per 64 KiB frame. A fixed
        // slice bounds allocation even if a future codec changes that format.
        let capacity = binding.content_len as usize + 64 * 1024;
        let mut bytes = Vec::new();
        bytes
            .try_reserve_exact(capacity)
            .map_err(|_| StoreError::Quota)?;
        bytes.resize(capacity, 0);
        let mut output = io::Cursor::new(bytes.as_mut_slice());
        let encoded = encode_snapshot(
            source,
            &mut output,
            &*self.protector,
            &binding,
            self.policy.codec()?,
            cancelled,
        )?;
        let written = output.position();
        if written != encoded.manifest().container_len() || written > reserved_bytes {
            return Err(StoreError::CorruptEvidence);
        }
        bytes.truncate(written as usize);
        let check = verify_container(
            &mut io::Cursor::new(bytes.as_slice()),
            &*self.protector,
            encoded.manifest(),
            self.policy.codec()?,
            cancelled,
        )?;
        target
            .reverify()
            .map_err(|_| StoreError::IncompleteEvidence)?;
        Ok(PreparedCapture {
            store: Arc::clone(self),
            usn: target.positive_usn(),
            encoded,
            bytes,
            check,
        })
    }

    #[cfg(windows)]
    pub(crate) fn try_stage_prepared(
        self: &Arc<Self>,
        prepared: PreparedCapture,
        target: &crate::native::native_file_create::NativeStorageCaptureTarget<'_>,
    ) -> Result<Option<StagedSnapshot>, StoreError> {
        let PreparedCapture {
            store,
            usn,
            encoded,
            bytes,
            check,
        } = prepared;
        if !Arc::ptr_eq(self, &store)
            || !self.supports_worker_completion()
            || usn != target.positive_usn()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let binding = encoded.manifest().binding();
        self.validate_native_capture(binding, target)?;
        let reserved_bytes = reservation_bound(binding.content_len)?;
        let Some(reservation) = self.reserve_native(binding.clone(), reserved_bytes, target)?
        else {
            return Ok(None);
        };
        target
            .reverify()
            .map_err(|_| StoreError::IncompleteEvidence)?;
        let name = format!("{}.body.stage", binding.record_id);
        let (mut writer, identity) = reservation
            .directory
            .create_stage_for(&name, binding.local_file)?;
        for chunk in bytes.chunks(SNAPSHOT_CHUNK_BYTES) {
            target
                .original_job()
                .check()
                .map_err(|_| StoreError::IncompleteEvidence)?;
            if target.is_stopped() {
                return Err(StoreError::IncompleteEvidence);
            }
            writer.write_all(chunk).map_err(io_error)?;
        }
        writer.sync()?;
        drop(writer);
        Ok(Some(StagedSnapshot {
            reservation,
            identity,
            encoded,
            prechecked: Some(check),
        }))
    }

    #[cfg(windows)]
    pub(crate) fn try_begin_native_capture(
        self: &Arc<Self>,
        binding: SnapshotBinding,
        target: &crate::native::native_file_create::NativeStorageCaptureTarget<'_>,
    ) -> Result<Option<CaptureReservation>, StoreError> {
        self.validate_native_capture(&binding, target)?;
        let (binding, reserved_bytes) = self.prepare_capture_binding(binding)?;
        self.reserve_native(binding, reserved_bytes, target)
    }

    #[cfg(windows)]
    fn reserve_native(
        self: &Arc<Self>,
        binding: SnapshotBinding,
        reserved_bytes: u64,
        target: &crate::native::native_file_create::NativeStorageCaptureTarget<'_>,
    ) -> Result<Option<CaptureReservation>, StoreError> {
        let lease = match self.acquire_lock() {
            Ok(lease) => lease,
            // No scope or reservation work has started. Only this boundary
            // lets the native owner defer and recheck the original candidate.
            Err(StoreError::Busy) => return Ok(None),
            Err(error) => return Err(error),
        };
        // Waiting for a writer turn is not evidence that the source or the
        // original job is still current. Check both before the first write.
        target
            .reverify()
            .map_err(|_| StoreError::IncompleteEvidence)?;
        self.begin_capture_locked(binding, reserved_bytes, lease)
            .map(Some)
    }

    /// Generate a new record ID. Caller-supplied binding.record_id is ignored.
    /// The nonblocking state-global OS lock remains held through commit/drop.
    /// Dropping any state preserves every file and retained quota reservation.
    pub fn try_begin_capture(
        self: &Arc<Self>,
        binding: SnapshotBinding,
    ) -> Result<CaptureReservation, StoreError> {
        let (binding, reserved_bytes) = self.prepare_capture_binding(binding)?;
        let lease = self.acquire_lock()?;
        self.begin_capture_locked(binding, reserved_bytes, lease)
    }

    fn prepare_capture_binding(
        &self,
        mut binding: SnapshotBinding,
    ) -> Result<(SnapshotBinding, u64), StoreError> {
        if binding.scope != self.scope {
            return Err(StoreError::Invalid);
        }
        let mut random = [0u8; 16];
        getrandom::fill(&mut random).map_err(|_| StoreError::Io)?;
        binding.record_id = hex(&random);
        validate_binding(&binding)?;
        let reserved_bytes = reservation_bound(binding.content_len)?;
        if binding.content_len > self.policy.max_content_bytes {
            return Err(StoreError::Quota);
        }
        Ok((binding, reserved_bytes))
    }

    fn begin_capture_locked(
        self: &Arc<Self>,
        binding: SnapshotBinding,
        reserved_bytes: u64,
        lease: Box<dyn PinnedRead>,
    ) -> Result<CaptureReservation, StoreError> {
        #[cfg(windows)]
        let atomic_admission = self.root.has_atomic_capture_admission();
        #[cfg(not(windows))]
        let atomic_admission = false;
        if !atomic_admission {
            let inventory = self.inventory()?;
            let required = reserved_bytes
                .checked_mul(2)
                .and_then(|n| n.checked_add((META_LIMIT * 2) as u64))
                .and_then(|n| n.checked_add(inventory.bytes))
                .ok_or(StoreError::Quota)?;
            if required > self.policy.max_state_bytes {
                return Err(StoreError::Quota);
            }
            // Two catalog entries, reservation, body stage/final, manifest stage/final.
            if inventory
                .entries
                .checked_add(7)
                .is_none_or(|n| n > self.policy.max_entries)
            {
                return Err(StoreError::ScanLimit);
            }
        }
        let directory = self.ensure_scope()?;
        let reservation = Reservation {
            version: 2,
            binding: binding.clone(),
            reserved_bytes,
        };
        let aad = reservation_aad(&self.key, &binding.record_id);
        let sealed = self.seal_metadata(&aad, &reservation)?;
        #[cfg(windows)]
        let persisted = directory.persist_capture_reservation(&SealedCaptureReservation {
            scope_key: &self.key,
            record: &reservation,
            sealed: &sealed,
        })?;
        #[cfg(not(windows))]
        let persisted = false;
        if !persisted {
            if atomic_admission {
                return Err(StoreError::IncompleteEvidence);
            }
            persist_metadata(
                &*directory,
                &format!("{}.reserve", binding.record_id),
                &sealed,
            )?;
        }
        Ok(CaptureReservation {
            store: Arc::clone(self),
            directory,
            binding,
            _lease: lease,
            reserved_bytes,
        })
    }

    /// Read-only bounded discovery. Never opens or decrypts body files.
    /// Incomplete/corrupt evidence is an error, never a healthy empty result.
    /// Returned metadata is PENDING full body authentication: size and the
    /// current private immutable entry are checked without reading body bytes.
    pub fn discover_metadata(&self) -> Result<Vec<SnapshotManifest>, StoreError> {
        Ok(self
            .discover_records()?
            .into_iter()
            .map(|record| record.manifest)
            .collect())
    }
    fn discover_metadata_budgeted(
        &self,
        budget: &mut Budget,
    ) -> Result<(Vec<SnapshotManifest>, Vec<String>), StoreError> {
        let names = self
            .root
            .entries(self.policy.max_entries.min(budget.remaining_entries()))?;
        budget.entries(names.len())?;
        self.validate_root_catalogs(&names, budget)?;
        let catalog = format!("{}.scope", self.key);
        if !names.contains(&catalog) {
            return Ok((Vec::new(), Vec::new()));
        }
        let directory = self.root.child(&self.key, false)?;
        let names = directory.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        // Membership only: retain the charged listing's original order and
        // duplicates for every check/read below.
        let membership: std::collections::HashSet<&str> =
            names.iter().map(String::as_str).collect();
        let mut manifests = Vec::new();
        for name in &names {
            let (id, suffix) = split_record_name(name)?;
            match suffix {
                "manifest" => {
                    if !membership.contains(format!("{id}.body").as_str())
                        || !membership.contains(format!("{id}.reserve").as_str())
                    {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    let bytes = read_metadata(&*directory, name, budget)?;
                    let manifest = open_manifest(
                        &bytes,
                        &*self.protector,
                        &self.scope,
                        id,
                        self.policy.codec()?,
                    )?;
                    let reservation =
                        self.authenticate_reservation(&*directory, id, &self.scope, budget)?;
                    if reservation.binding != *manifest.binding() {
                        return Err(StoreError::CorruptEvidence);
                    }
                    // Open metadata on an immutable regular/private handle only.
                    // This pin validates current OS entry identity, not original
                    // storage provenance or content; full authentication is later.
                    let body = directory.open(&format!("{id}.body"))?;
                    if body.len()? != manifest.container_len() {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    body.verify()?;
                    manifests.push(manifest);
                }
                "reserve" => {
                    self.authenticate_reservation(&*directory, id, &self.scope, budget)?;
                    if !membership.contains(format!("{id}.manifest").as_str()) {
                        return Err(StoreError::IncompleteEvidence);
                    }
                }
                "body" => {
                    if !membership.contains(format!("{id}.manifest").as_str()) {
                        return Err(StoreError::IncompleteEvidence);
                    }
                }
                "dispatch.lock" => {
                    let lock = directory.open(name)?;
                    if lock.len()? != 0 || !membership.contains(format!("{id}.manifest").as_str()) {
                        return Err(StoreError::CorruptEvidence);
                    }
                    lock.verify()?;
                }
                suffix if suffix.starts_with("event.") => {
                    let (_, stage) =
                        events::event_suffix(suffix).ok_or(StoreError::CorruptEvidence)?;
                    if stage || !membership.contains(format!("{id}.manifest").as_str()) {
                        return Err(StoreError::IncompleteEvidence);
                    }
                }
                _ => return Err(StoreError::IncompleteEvidence),
            }
        }
        Ok((manifests, names))
    }

    pub fn open_verified(
        &self,
        record_id: &str,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<VerifiedPinnedSnapshot, StoreError> {
        self.open_verified_body(record_id, None, cancelled)
    }

    /// Pin the body of a snapshot this process has just captured, decoded and
    /// committed. Scope, reserve and manifest are authenticated again and all
    /// body bytes are read again; only their repeated decryption is omitted.
    pub(super) fn open_committed(
        &self,
        committed: &CommittedSnapshot,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<VerifiedPinnedSnapshot, StoreError> {
        if !std::ptr::eq(Arc::as_ptr(&committed.store), self) {
            return Err(StoreError::Invalid);
        }
        self.open_verified_body(
            &committed.manifest.binding().record_id,
            Some(&committed.check),
            cancelled,
        )
    }

    fn open_verified_body(
        &self,
        record_id: &str,
        decoded: Option<&LocalSnapshotCheck>,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<VerifiedPinnedSnapshot, StoreError> {
        if !valid_id(record_id) {
            return Err(StoreError::Invalid);
        }
        let mut budget = Budget::new(self.policy);
        self.authenticate_scope(&self.key, &mut budget)?;
        let directory = self.root.child(&self.key, false)?;
        let manifest =
            self.authenticated_manifest(&*directory, record_id, &self.scope, &mut budget)?;
        let mut body = directory.open(&format!("{record_id}.body"))?;
        if body.len()? != manifest.container_len() {
            return Err(StoreError::CorruptEvidence);
        }
        let limits = self.policy.codec()?;
        let check = match decoded {
            Some(decoded) => recheck_container(&mut *body, decoded, &manifest, limits, cancelled)?,
            None => verify_container(&mut *body, &*self.protector, &manifest, limits, cancelled)?,
        };
        body.verify()?;
        Ok(VerifiedPinnedSnapshot {
            body,
            manifest,
            check,
            protector: Arc::clone(&self.protector),
            limits: self.policy.codec()?,
        })
    }

    fn validate_root_catalogs(
        &self,
        names: &[String],
        budget: &mut Budget,
    ) -> Result<(), StoreError> {
        self.validate_root_catalogs_with_scope_union(names, budget)
            .map(|_| ())
    }

    fn validate_root_catalogs_with_scope_union(
        &self,
        names: &[String],
        budget: &mut Budget,
    ) -> Result<RootCatalogScopes, StoreError> {
        validate_root_catalog_scope_union(&*self.root, &*self.protector, names, budget)
    }

    // Publication callers hold the existing shared quota lease. Authenticate
    // all formats before adding the prospective key, and before any catalog
    // or directory is created. A shared key counts once across store types.
    fn validate_requested_catalog_scope(&self) -> Result<(), StoreError> {
        let mut budget = Budget::new(self.policy);
        let names = self.root.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        // Packed root whose snapshot catalog for THIS key already exists: the
        // key is already in the authenticated union (validated when it was
        // created and by the complete decoders at open), so inserting it
        // cannot change the union or its limit. Authenticate this catalog only.
        if self.root.packed_usage().is_some() && names.contains(&format!("{}.scope", self.key)) {
            self.authenticate_scope(&self.key, &mut budget)?;
            return Ok(());
        }
        let mut catalogs = self.validate_root_catalogs_with_scope_union(&names, &mut budget)?;
        catalogs.keys.insert(self.key.clone());
        check_scope_union(&catalogs.keys)
    }

    /// Same capacity rule as the separate dispatch-lock creation. Caller
    /// retains the quota lease. Only a grouped backend answers true.
    fn can_create_lock_with_manifest(&self) -> bool {
        #[cfg(windows)]
        if self.root.has_atomic_capture_admission() {
            return self.inventory().is_ok_and(|usage| {
                usage.entries < self.policy.max_entries
                    && usage.bytes <= self.policy.max_state_bytes
            });
        }
        false
    }

    fn acquire_lock(&self) -> Result<Box<dyn PinnedRead>, StoreError> {
        self.root.verify()?;
        // Create-only: an existing lock is retained forever. No replacement.
        match self.root.create(V2_QUOTA_LOCK) {
            Ok((file, _)) => {
                file.sync()?;
                drop(file);
            }
            Err(_) => { /* existing lock is validated by immutable reopen */ }
        }
        let mut file = self.root.open_quota_lock()?;
        if file.len()? != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        file.lock_exclusive()?;
        file.verify()?;
        Ok(file)
    }
    fn ensure_scope(&self) -> Result<Arc<dyn Directory>, StoreError> {
        self.validate_requested_catalog_scope()?;
        let names = self.root.entries(self.policy.max_entries)?;
        let catalog = format!("{}.scope", self.key);
        if names.contains(&catalog) {
            let mut budget = Budget::new(self.policy);
            self.authenticate_scope(&self.key, &mut budget)?;
            return self.root.child(&self.key, false);
        }
        if names.contains(&self.key) {
            return Err(StoreError::IncompleteEvidence);
        }
        let sealed = self.seal_metadata(&scope_aad(&self.key), &self.scope)?;
        persist_metadata(&*self.root, &catalog, &sealed)?;
        self.root.child(&self.key, true)
    }
    fn seal_metadata<T: Serialize>(&self, aad: &[u8], value: &T) -> Result<Vec<u8>, StoreError> {
        let bytes = Zeroizing::new(serde_json::to_vec(value).map_err(|_| StoreError::Invalid)?);
        if bytes.len() > META_LIMIT / 2 {
            return Err(StoreError::Invalid);
        }
        let sealed = self
            .protector
            .seal(aad, &bytes)
            .map_err(|_| StoreError::CorruptEvidence)?;
        if sealed.is_empty() || sealed.len() > META_LIMIT {
            return Err(StoreError::Quota);
        }
        Ok(sealed)
    }
    fn authenticate_scope(
        &self,
        key: &str,
        budget: &mut Budget,
    ) -> Result<EditJournalScope, StoreError> {
        let scope = authenticate_scope_catalog(&*self.root, &*self.protector, key, budget)?;
        if key == self.key && scope != self.scope {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(scope)
    }
    fn authenticated_manifest(
        &self,
        directory: &dyn Directory,
        id: &str,
        scope: &EditJournalScope,
        budget: &mut Budget,
    ) -> Result<SnapshotManifest, StoreError> {
        let name = format!("{id}.manifest");
        let (sealed, reserve) =
            match directory.read_metadata_pair([&name, &format!("{id}.reserve")], budget)? {
                Some([manifest, reservation]) => (manifest, Some(reservation)),
                None => (read_metadata(directory, &name, budget)?, None),
            };
        let manifest = open_manifest(&sealed, &*self.protector, scope, id, self.policy.codec()?)?;
        let reservation = match reserve {
            Some(bytes) => {
                decode_reservation_record(&*self.protector, &scope_key(scope)?, id, scope, &bytes)?
            }
            None => self.authenticate_reservation(directory, id, scope, budget)?,
        };
        if reservation.binding != *manifest.binding() {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(manifest)
    }
    fn authenticate_reservation(
        &self,
        directory: &dyn Directory,
        id: &str,
        scope: &EditJournalScope,
        budget: &mut Budget,
    ) -> Result<Reservation, StoreError> {
        authenticate_reservation_record(directory, &*self.protector, id, scope, budget)
    }
    /// Scope-independent protected v2 usage. Caller MUST hold the SAME
    /// persistent V2_QUOTA_LOCK. Never creates, relocks, reads a body or adds
    /// legacy usage. No dummy profile/account/Space scope is constructed.
    #[cfg(windows)]
    pub(crate) fn accounted_state_usage_while_locked(
        admitted_state: Arc<crate::recovery_state::RecoveryStateRoot>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
    ) -> Result<(u64, usize), StoreError> {
        policy.validate()?;
        // Admission inventory of the LOOSE preserved tree only. Never routed
        // to the packed owner: the admission adds packed usage separately and
        // the reserving caller may already hold the owner lock.
        let Some(root) = windows::existing_loose_root(admitted_state, V2_STORE_ROOT)? else {
            return Ok((0, 0));
        };
        let inventory = v2_inventory_state(&*root, &*protector, policy, None, false)?;
        Ok((inventory.bytes, inventory.entries))
    }
    /// Compaction import ONLY (callers hold a marker-derived exemption or
    /// dry-run an export-verified staged tree): the loose tree is a frozen,
    /// completed import source, so it is charged its ACTUAL file bytes; the
    /// per-`.reserve` reservation bound is not re-charged. Refuses unless
    /// every reserved snapshot is completed (reserve + body + manifest
    /// present, no stage name for that id). Same walk and authentication.
    #[cfg(windows)]
    pub(crate) fn accounted_frozen_import_usage_while_locked(
        admitted_state: Arc<crate::recovery_state::RecoveryStateRoot>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
    ) -> Result<(u64, usize), StoreError> {
        policy.validate()?;
        let Some(root) = windows::existing_loose_root(admitted_state, V2_STORE_ROOT)? else {
            return Ok((0, 0));
        };
        let inventory = v2_inventory_state(&*root, &*protector, policy, None, true)?;
        Ok((inventory.bytes, inventory.entries))
    }
    /// Caller MUST retain the same persistent V2_QUOTA_LOCK OS lease. Returns
    /// protected v2 accounting ONLY, without recursive lock or legacy usage.
    /// This is accounting, never body/native/remote authority.
    pub(crate) fn accounted_usage_while_locked(&self) -> Result<(u64, usize), StoreError> {
        if let Some(usage) = self.root.accounted_usage() {
            return usage;
        }
        let inventory = self.v2_inventory()?;
        Ok((inventory.bytes, inventory.entries))
    }
    fn inventory(&self) -> Result<Inventory, StoreError> {
        if let Some(usage) = self.root.accounted_usage() {
            let (bytes, entries) = usage?;
            if entries > self.policy.max_entries {
                return Err(StoreError::ScanLimit);
            }
            return Ok(Inventory { bytes, entries });
        }
        let (bytes, entries) = self.accounted_usage_while_locked()?;
        let mut inventory = Inventory { bytes, entries };
        let (bytes, entries) = self.root.external_recovery_usage(self.policy)?;
        inventory.add(bytes)?;
        inventory.entries = inventory
            .entries
            .checked_add(entries)
            .ok_or(StoreError::ScanLimit)?;
        if inventory.entries > self.policy.max_entries {
            return Err(StoreError::ScanLimit);
        }
        Ok(inventory)
    }
    fn v2_inventory(&self) -> Result<Inventory, StoreError> {
        v2_inventory_state(
            &*self.root,
            &*self.protector,
            self.policy,
            Some(&self.scope),
            false,
        )
    }
}

/// `frozen_import`: see `accounted_frozen_import_usage_while_locked`. Every
/// other caller passes false (today's rule, unchanged).
fn v2_inventory_state(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    policy: StorePolicy,
    expected_scope: Option<&EditJournalScope>,
    frozen_import: bool,
) -> Result<Inventory, StoreError> {
    policy.validate()?;
    root.verify()?;
    let expected_key = expected_scope.map(scope_key).transpose()?;
    let mut budget = Budget::new(policy);
    let root_names = root.entries(policy.max_entries)?;
    budget.entries(root_names.len())?;
    let mut pinned_catalogs = std::collections::BTreeMap::new();
    validate_root_catalog_scope_union_with_pins(
        root,
        protector,
        &root_names,
        &mut budget,
        root.immutable_metadata_reads()
            .then_some(&mut pinned_catalogs),
    )?;
    let authenticated_scope =
        |key: &str, budget: &mut Budget| -> Result<EditJournalScope, StoreError> {
            let scope = if let Some(catalog) = pinned_catalogs.get(key) {
                catalog.reuse(budget)?
            } else {
                authenticate_scope_catalog(root, protector, key, budget)?
            };
            if expected_key.as_deref() == Some(key) && expected_scope != Some(&scope) {
                return Err(StoreError::CorruptEvidence);
            }
            Ok(scope)
        };
    let mut result = Inventory {
        bytes: 0,
        entries: root_names.len(),
    };
    let mut unique = std::collections::HashSet::new();
    for name in &root_names {
        if !unique.insert(name) {
            return Err(StoreError::CorruptEvidence);
        }
        if name == V2_QUOTA_LOCK {
            let lock = root.open(name)?;
            if lock.len()? != 0 {
                return Err(StoreError::CorruptEvidence);
            }
            lock.verify()?;
            continue;
        }
        if name == namespace_file_store::ROOT {
            let usage = namespace_file_store::accounted_usage(
                &*root.child(name, false)?,
                protector,
                &mut budget,
            )?;
            result.add(usage.bytes)?;
            result.entries = result
                .entries
                .checked_add(usage.entries)
                .ok_or(StoreError::ScanLimit)?;
            continue;
        }
        if name == namespace_store::ROOT {
            let usage = namespace_store::accounted_usage(&*root.child(name, false)?, &mut budget)?;
            result.add(usage.bytes)?;
            result.entries = result
                .entries
                .checked_add(usage.entries)
                .ok_or(StoreError::ScanLimit)?;
            continue;
        }
        if name == namespace_file_delete_store::ROOT {
            if !root_names.iter().any(|entry| entry == V2_QUOTA_LOCK) {
                return Err(StoreError::IncompleteEvidence);
            }
            let usage = namespace_file_delete_store::accounted_usage(
                &*root.child(name, false)?,
                protector,
                &mut budget,
            )?;
            result.add(usage.bytes)?;
            result.entries = result
                .entries
                .checked_add(usage.entries)
                .ok_or(StoreError::ScanLimit)?;
            continue;
        }
        if name == namespace_rename_store::ROOT {
            if !root_names.iter().any(|entry| entry == V2_QUOTA_LOCK) {
                return Err(StoreError::IncompleteEvidence);
            }
            let usage = namespace_rename_store::accounted_usage(
                &*root.child(name, false)?,
                protector,
                &mut budget,
            )?;
            result.add(usage.bytes)?;
            result.entries = result
                .entries
                .checked_add(usage.entries)
                .ok_or(StoreError::ScanLimit)?;
            continue;
        }
        if let Some(key) = name.strip_suffix(".scope") {
            if !valid_key(key) {
                return Err(StoreError::CorruptEvidence);
            }
            authenticated_scope(key, &mut budget)?;
            result.add(root.open(name)?.len()?)?;
            if !root_names.contains(&key.to_owned()) {
                return Err(StoreError::IncompleteEvidence);
            }
            continue;
        }
        if !valid_key(name) || !root_names.contains(&format!("{name}.scope")) {
            return Err(StoreError::IncompleteEvidence);
        }
        let scope = authenticated_scope(name, &mut budget)?;
        let directory = root.child(name, false)?;
        let names = directory.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        result.entries = result
            .entries
            .checked_add(names.len())
            .ok_or(StoreError::ScanLimit)?;
        for child in &names {
            let (id, suffix) = split_record_name(child)?;
            if suffix == "reserve.stage"
                || (suffix != "reserve" && !names.contains(&format!("{id}.reserve")))
            {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        let lengths = metadata_sizes_checked(&*directory, &names)?;
        for (child, length) in names.iter().zip(lengths) {
            let (id, suffix) = split_record_name(child)?;
            result.add(length)?;
            if suffix == "reserve" {
                let reservation = authenticate_reservation_record(
                    &*directory,
                    protector,
                    id,
                    &scope,
                    &mut budget,
                )?;
                if frozen_import {
                    // Completed, sealed snapshot only: its real bytes are
                    // the record files already summed above.
                    let prefix = format!("{id}.");
                    if !names.contains(&format!("{id}.body"))
                        || !names.contains(&format!("{id}.manifest"))
                        || names
                            .iter()
                            .any(|other| other.starts_with(&prefix) && other.ends_with(".stage"))
                    {
                        return Err(StoreError::IncompleteEvidence);
                    }
                } else {
                    result.add(reservation.reserved_bytes)?;
                }
            }
        }
    }
    for catalog in pinned_catalogs.values() {
        catalog.verify()?;
    }
    root.verify()?;
    Ok(result)
}
fn authenticate_reservation_record(
    directory: &dyn Directory,
    protector: &dyn EditRecordProtector,
    id: &str,
    scope: &EditJournalScope,
    budget: &mut Budget,
) -> Result<Reservation, StoreError> {
    let sealed = read_metadata(directory, &format!("{id}.reserve"), budget)?;
    let key = scope_key(scope)?;
    decode_reservation_record(protector, &key, id, scope, &sealed)
}

fn decode_reservation_record(
    protector: &dyn EditRecordProtector,
    key: &str,
    id: &str,
    scope: &EditJournalScope,
    sealed: &[u8],
) -> Result<Reservation, StoreError> {
    let plain = Zeroizing::new(
        protector
            .open(&reservation_aad(key, id), sealed)
            .map_err(|_| StoreError::CorruptEvidence)?,
    );
    if plain.len() > META_LIMIT / 2 {
        return Err(StoreError::CorruptEvidence);
    }
    let record: Reservation =
        serde_json::from_slice(&plain).map_err(|_| StoreError::CorruptEvidence)?;
    validate_binding(&record.binding)?;
    if record.version != 2
        || record.binding.record_id != id
        || &record.binding.scope != scope
        || record.reserved_bytes != reservation_bound(record.binding.content_len)?
    {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(record)
}

#[derive(Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Reservation {
    version: u32,
    binding: SnapshotBinding,
    reserved_bytes: u64,
}

#[cfg(windows)]
struct SealedCaptureReservation<'a> {
    scope_key: &'a str,
    record: &'a Reservation,
    sealed: &'a [u8],
}
pub struct CaptureReservation {
    store: Arc<SnapshotStore>,
    directory: Arc<dyn Directory>,
    binding: SnapshotBinding,
    _lease: Box<dyn PinnedRead>,
    reserved_bytes: u64,
}
impl CaptureReservation {
    pub fn binding(&self) -> &SnapshotBinding {
        &self.binding
    }
    pub fn capture(
        self,
        source: &mut dyn Read,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<StagedSnapshot, StoreError> {
        let stage_name = format!("{}.body.stage", self.binding.record_id);
        let (mut writer, identity) = self
            .directory
            .create_stage_for(&stage_name, self.binding.local_file)?;
        let encoded = encode_snapshot(
            source,
            &mut *writer,
            &*self.store.protector,
            &self.binding,
            self.store.policy.codec()?,
            cancelled,
        )?;
        writer.sync()?;
        drop(writer);
        Ok(StagedSnapshot {
            reservation: self,
            identity,
            encoded,
            prechecked: None,
        })
    }
}
#[cfg(windows)]
pub(crate) const MAX_PREPARED_CAPTURE_BYTES: u64 = 8 * 1024 * 1024;

#[cfg(windows)]
pub(crate) struct PreparedCapture {
    store: Arc<SnapshotStore>,
    usn: i64,
    bytes: Vec<u8>,
    encoded: EncodedSnapshot,
    check: LocalSnapshotCheck,
}

#[cfg(windows)]
impl PreparedCapture {
    pub(crate) fn digest(&self) -> &[u8; 32] {
        self.encoded.manifest().content_sha256()
    }
}

pub struct StagedSnapshot {
    prechecked: Option<LocalSnapshotCheck>,
    reservation: CaptureReservation,
    identity: Identity,
    encoded: EncodedSnapshot,
}
impl StagedSnapshot {
    /// Call ONLY after the caller revalidates its held native source handle.
    /// Success is durable local storage evidence, not source/remote authority.
    pub fn verify_and_commit(
        self,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<CommittedSnapshot, StoreError> {
        self.commit(cancelled)
    }

    /// Keep the original quota lease through fresh FileJoin publication on this thread.
    #[cfg(windows)]
    pub(crate) fn verify_and_commit_retained(
        self,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<RetainedCommittedSnapshot, StoreError> {
        let committed = self.commit(cancelled)?;
        Ok(RetainedCommittedSnapshot {
            committed,
            lease: self.reservation._lease,
            _thread_bound: std::marker::PhantomData,
        })
    }

    fn commit(&self, cancelled: &mut dyn FnMut() -> bool) -> Result<CommittedSnapshot, StoreError> {
        let r = &self.reservation;
        let id = &r.binding.record_id;
        let stage_name = format!("{id}.body.stage");
        let body_name = format!("{id}.body");
        let manifest_name = format!("{id}.manifest");
        let mut stage = r.directory.open(&stage_name)?;
        if stage.identity() != self.identity {
            return Err(StoreError::CorruptEvidence);
        }
        let stage_len = stage.len()?;
        if stage_len != self.encoded.manifest().container_len() || stage_len > r.reserved_bytes {
            return Err(StoreError::CorruptEvidence);
        }
        // Authenticate the complete durable stage against the exact container
        // decoded on the worker. The streaming path still decodes from disk.
        let check = match &self.prechecked {
            Some(proof) => recheck_container(
                &mut *stage,
                proof,
                self.encoded.manifest(),
                r.store.policy.codec()?,
                cancelled,
            )?,
            None => verify_container(
                &mut *stage,
                &*r.store.protector,
                self.encoded.manifest(),
                r.store.policy.codec()?,
                cancelled,
            )?,
        };
        stage.verify()?;
        drop(stage);
        // The dispatch lock grants nothing by existing. Create it with the
        // manifest when the capacity its later creator requires is available.
        let lock_name = format!("{id}.dispatch.lock");
        let mut members = vec![NewMember::Metadata {
            name: &manifest_name,
            sealed: self.encoded.sealed_manifest(),
        }];
        if r.store.can_create_lock_with_manifest() {
            members.push(NewMember::Lock { name: &lock_name });
        }
        let grouped = r
            .directory
            .persist_group_atomic(&MemberGroup {
                body: Some((&stage_name, &body_name, self.identity)),
                members: &members,
            })
            .map_err(|_| StoreError::PublicationUncertain)?
            .is_some();
        if !grouped {
            r.directory
                .publish(&stage_name, &body_name, self.identity)
                .map_err(|_| StoreError::PublicationUncertain)?;
        }
        let mut body = r
            .directory
            .open(&body_name)
            .map_err(|_| StoreError::PublicationUncertain)?;
        if body.identity() != self.identity {
            return Err(StoreError::PublicationUncertain);
        }
        // Publication renames the same immutable body. Read every published
        // byte again against the ciphertext just authenticated above.
        let check = recheck_container(
            &mut *body,
            &check,
            self.encoded.manifest(),
            r.store.policy.codec()?,
            cancelled,
        )?;
        body.verify()?;
        if !grouped {
            persist_metadata(
                &*r.directory,
                &manifest_name,
                self.encoded.sealed_manifest(),
            )
            .map_err(|_| StoreError::PublicationUncertain)?;
        }
        let mut budget = Budget::new(r.store.policy);
        let bytes = read_metadata(&*r.directory, &manifest_name, &mut budget)
            .map_err(|_| StoreError::PublicationUncertain)?;
        let manifest = open_manifest(
            &bytes,
            &*r.store.protector,
            &r.store.scope,
            id,
            r.store.policy.codec()?,
        )?;
        if manifest.binding() != &r.binding
            || manifest.content_sha256() != self.encoded.manifest().content_sha256()
            || manifest.container_sha256() != self.encoded.manifest().container_sha256()
            || manifest.container_len() != self.encoded.manifest().container_len()
        {
            return Err(StoreError::PublicationUncertain);
        }
        body.verify()?;
        if cancelled() {
            return Err(StoreError::Snapshot(SnapshotError::Cancelled));
        }
        Ok(CommittedSnapshot {
            manifest,
            check,
            store: Arc::clone(&r.store),
        })
    }
}
pub struct CommittedSnapshot {
    manifest: SnapshotManifest,
    // Minted only by this process's full decode of the same ciphertext.
    check: LocalSnapshotCheck,
    // Ephemeral origin only; never serialized or reconstructed from discovery.
    store: Arc<SnapshotStore>,
}
impl CommittedSnapshot {
    pub fn manifest(&self) -> &SnapshotManifest {
        &self.manifest
    }
}

#[cfg(windows)]
pub(crate) struct RetainedCommittedSnapshot {
    committed: CommittedSnapshot,
    lease: Box<dyn PinnedRead>,
    _thread_bound: std::marker::PhantomData<*const ()>,
}

#[cfg(windows)]
impl RetainedCommittedSnapshot {
    pub(crate) fn manifest(&self) -> &SnapshotManifest {
        self.committed.manifest()
    }
}

/// Owns the immutable body pin. No path or raw file escapes; conversion
/// retains the same pin in a bounded authenticated plaintext reader.
pub struct VerifiedPinnedSnapshot {
    body: Box<dyn PinnedRead>,
    manifest: SnapshotManifest,
    check: LocalSnapshotCheck,
    protector: Arc<dyn EditRecordProtector>,
    limits: SnapshotLimits,
}
impl VerifiedPinnedSnapshot {
    pub fn manifest(&self) -> &SnapshotManifest {
        &self.manifest
    }
    pub fn local_check(&self) -> &LocalSnapshotCheck {
        &self.check
    }
    pub fn verify_pin(&self) -> Result<(), StoreError> {
        self.body.verify()
    }
    /// Reverify and stream through the SAME owned immutable pin. This grants
    /// local byte authentication only; transport/native authority is separate.
    pub fn into_reader(
        self,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<impl Read + Send, StoreError> {
        self.body.verify()?;
        // `check` came from verify_container (or a recheck chained to one) on
        // this same pinned body and manifest in this process.
        Ok(AuthenticatedSnapshotReader::after_check(
            self.body,
            self.manifest,
            &self.check,
            self.protector,
            self.limits,
            cancelled,
        )?)
    }
}

struct Inventory {
    bytes: u64,
    entries: usize,
}
impl Inventory {
    fn add(&mut self, n: u64) -> Result<(), StoreError> {
        self.bytes = self.bytes.checked_add(n).ok_or(StoreError::Quota)?;
        Ok(())
    }
}
/// One aggregate metadata-discovery budget. Counters are never reset by a
/// bounded scope call; each call also retains its own StorePolicy ceiling.
pub(crate) struct DiscoveryBudget {
    entries: usize,
    bytes: u64,
    #[cfg(windows)]
    shared: Option<Arc<validation::SharedAllowance>>,
}
type Budget = DiscoveryBudget;
struct PolicyBudget<'a> {
    outer: &'a mut DiscoveryBudget,
    local: DiscoveryBudget,
    before_entries: usize,
    before_bytes: u64,
}
impl Drop for PolicyBudget<'_> {
    fn drop(&mut self) {
        // Local allowances only decrease. Settle their actual consumption on
        // success, failure or unwind; shared workers already debited their one
        // shared pool, so this updates only the enclosing local policy ceiling.
        self.outer.entries = self
            .outer
            .entries
            .saturating_sub(self.before_entries.saturating_sub(self.local.entries));
        self.outer.bytes = self
            .outer
            .bytes
            .saturating_sub(self.before_bytes.saturating_sub(self.local.bytes));
    }
}
impl DiscoveryBudget {
    pub(crate) fn new(policy: StorePolicy) -> Self {
        Self {
            entries: policy.max_entries,
            bytes: policy.max_metadata_bytes_per_scan,
            #[cfg(windows)]
            shared: None,
        }
    }
    fn within_policy<T>(
        &mut self,
        policy: StorePolicy,
        work: impl FnOnce(&mut Self) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let local = Self {
            entries: self.remaining_entries().min(policy.max_entries),
            bytes: self
                .remaining_bytes()
                .min(policy.max_metadata_bytes_per_scan),
            #[cfg(windows)]
            shared: self.shared.clone(),
        };
        let mut scope = PolicyBudget {
            before_entries: local.entries,
            before_bytes: local.bytes,
            outer: self,
            local,
        };
        work(&mut scope.local)
    }
    pub(crate) fn remaining_entries(&self) -> usize {
        #[cfg(windows)]
        if let Some(shared) = &self.shared {
            return self
                .entries
                .min(shared.remaining().map_or(0, |value| value.0));
        }
        self.entries
    }
    fn remaining_bytes(&self) -> u64 {
        #[cfg(windows)]
        if let Some(shared) = &self.shared {
            return self
                .bytes
                .min(shared.remaining().map_or(0, |value| value.1));
        }
        self.bytes
    }
    #[cfg(windows)]
    pub(crate) fn remaining_metadata_bytes(&self) -> u64 {
        self.remaining_bytes()
    }
    #[cfg(windows)]
    pub(crate) fn charge_external_scan(
        &mut self,
        entries: usize,
        metadata_bytes: u64,
    ) -> Result<(), StoreError> {
        self.entries(entries)?;
        self.charge_bytes(metadata_bytes)?;
        Ok(())
    }
    fn entries(&mut self, count: usize) -> Result<(), StoreError> {
        let next = self
            .entries
            .checked_sub(count)
            .ok_or(StoreError::ScanLimit)?;
        #[cfg(windows)]
        if let Some(shared) = &self.shared {
            shared.debit(count, 0)?;
        }
        self.entries = next;
        Ok(())
    }
    fn charge_bytes(&mut self, count: u64) -> Result<(), StoreError> {
        let next = self.bytes.checked_sub(count).ok_or(StoreError::ScanLimit)?;
        #[cfg(windows)]
        if let Some(shared) = &self.shared {
            shared.debit(0, count)?;
        }
        self.bytes = next;
        Ok(())
    }
    /// Four descriptors at most. Nested use remains serial on the same shared
    /// allowance; this is neither a new executor lane nor a reset scan budget.
    fn validation_batch<T: Send>(
        &mut self,
        count: usize,
        enabled: bool,
        work: impl Fn(usize, &mut Self) -> Result<T, StoreError> + Sync,
    ) -> Result<Vec<T>, StoreError> {
        if count > 4 {
            return Err(StoreError::ScanLimit);
        }
        #[cfg(windows)]
        if enabled && count > 1 && self.shared.is_none() {
            return validation::map_with_budget(self, count, work);
        }
        let _ = enabled;
        (0..count).map(|index| work(index, self)).collect()
    }
}
// This boundary is portable only for injected tests. The production Windows
// opener supplies already validated private directory/ancestor capabilities.
#[cfg(all(test, unix))]
fn discover_scope_catalogs(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    policy: StorePolicy,
) -> Result<Vec<EditJournalScope>, StoreError> {
    discover_scope_catalogs_bounded(root, protector, policy, &mut Budget::new(policy))
}
#[cfg(any(windows, test))]
fn discover_scope_catalogs_bounded(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    policy: StorePolicy,
    budget: &mut DiscoveryBudget,
) -> Result<Vec<EditJournalScope>, StoreError> {
    budget.within_policy(policy, |budget| {
        discover_scope_catalogs_inner(root, protector, policy, budget)
    })
}
#[cfg(any(windows, test))]
fn discover_scope_catalogs_inner(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    policy: StorePolicy,
    budget: &mut Budget,
) -> Result<Vec<EditJournalScope>, StoreError> {
    policy.validate()?;
    root.verify()?;
    let names = root.entries(policy.max_entries.min(budget.remaining_entries()))?;
    budget.entries(names.len())?;
    Ok(validate_root_catalog_scope_union(root, protector, &names, budget)?.snapshots)
}

struct RootCatalogScopes {
    snapshots: Vec<EditJournalScope>,
    rename: Vec<EditJournalScope>,
    delete: Vec<EditJournalScope>,
    directories: Vec<EditJournalScope>,
    keys: std::collections::HashSet<String>,
}

/// Original immutable catalog observation, retained only by one inventory.
/// It is neither a healthy-state cache nor authority to mutate storage.
struct AuthenticatedScopeCatalog {
    scope: EditJournalScope,
    reader: Box<dyn PinnedRead>,
    sealed_len: u64,
}
impl AuthenticatedScopeCatalog {
    fn verify(&self) -> Result<(), StoreError> {
        if self.reader.len()? != self.sealed_len {
            return Err(StoreError::CorruptEvidence);
        }
        self.reader.verify()
    }
    fn reuse(&self, budget: &mut Budget) -> Result<EditJournalScope, StoreError> {
        self.verify()?;
        // Preserve the original repeated metadata debits and failure bounds,
        // even though this exact immutable catalog needs no second decryption.
        budget.charge_bytes(self.sealed_len)?;
        Ok(self.scope.clone())
    }
}

fn check_scope_union(keys: &std::collections::HashSet<String>) -> Result<(), StoreError> {
    if keys.len() > 256 {
        return Err(StoreError::ScanLimit);
    }
    Ok(())
}

// Every catalog is authenticated under the caller's single remaining budget,
// even when another format already contributed the same scope key. Returning
// snapshot/rename groups separately never reinterprets another format's data.
fn validate_root_catalog_scope_union(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    names: &[String],
    budget: &mut Budget,
) -> Result<RootCatalogScopes, StoreError> {
    validate_root_catalog_scope_union_with_pins(root, protector, names, budget, None)
}

fn validate_root_catalog_scope_union_with_pins(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    names: &[String],
    budget: &mut Budget,
    mut pinned_catalogs: Option<&mut std::collections::BTreeMap<String, AuthenticatedScopeCatalog>>,
) -> Result<RootCatalogScopes, StoreError> {
    root.verify()?;
    let mut unique = std::collections::HashSet::new();
    let mut result = RootCatalogScopes {
        snapshots: Vec::new(),
        rename: Vec::new(),
        delete: Vec::new(),
        directories: Vec::new(),
        keys: std::collections::HashSet::new(),
    };
    for name in names {
        if !unique.insert(name) {
            return Err(StoreError::CorruptEvidence);
        }
        if name == V2_QUOTA_LOCK {
            let lock = root.open_quota_lock()?;
            if lock.len()? != 0 {
                return Err(StoreError::CorruptEvidence);
            }
            lock.verify()?;
        } else if name == namespace_file_store::ROOT {
            result
                .keys
                .extend(namespace_file_store::validated_catalog_scope_keys(
                    &*root.child(name, false)?,
                    protector,
                    budget,
                )?);
        } else if name == namespace_file_delete_store::ROOT {
            if !names.iter().any(|entry| entry == V2_QUOTA_LOCK) {
                return Err(StoreError::IncompleteEvidence);
            }
            result.delete = namespace_file_delete_store::validate_catalogs(
                &*root.child(name, false)?,
                protector,
                budget,
            )?;
            for scope in &result.delete {
                result.keys.insert(scope_key(scope)?);
            }
        } else if name == namespace_rename_store::ROOT {
            if !names.iter().any(|entry| entry == V2_QUOTA_LOCK) {
                return Err(StoreError::IncompleteEvidence);
            }
            result.rename = namespace_rename_store::validate_catalogs(
                &*root.child(name, false)?,
                protector,
                budget,
            )?;
            for scope in &result.rename {
                result.keys.insert(scope_key(scope)?);
            }
        } else if name == namespace_store::ROOT {
            result.directories = namespace_store::validated_catalog_scopes(
                &*root.child(name, false)?,
                protector,
                budget,
            )?;
            for scope in &result.directories {
                result.keys.insert(scope_key(scope)?);
            }
        } else if let Some(key) = name.strip_suffix(".scope") {
            if !valid_key(key) || !names.contains(&key.to_owned()) {
                return Err(StoreError::IncompleteEvidence);
            }
            let scope = if let Some(catalogs) = pinned_catalogs.as_deref_mut() {
                // The existing scope-union limit also bounds simultaneously
                // retained immutable readers; an over-limit union still fails.
                if catalogs.len() >= 256 {
                    return Err(StoreError::ScanLimit);
                }
                let (sealed, reader) = read_metadata_pinned(root, name, budget)?;
                let scope = decode_scope_catalog(protector, key, &sealed)?;
                let catalog = AuthenticatedScopeCatalog {
                    scope: scope.clone(),
                    reader,
                    sealed_len: sealed.len() as u64,
                };
                if catalogs.insert(key.to_owned(), catalog).is_some() {
                    return Err(StoreError::CorruptEvidence);
                }
                scope
            } else {
                authenticate_scope_catalog(root, protector, key, budget)?
            };
            root.child(key, false)?.verify()?;
            result.keys.insert(key.to_owned());
            result.snapshots.push(scope);
        } else if !valid_key(name) || !names.contains(&format!("{name}.scope")) {
            return Err(StoreError::IncompleteEvidence);
        }
    }
    root.verify()?;
    check_scope_union(&result.keys)?;
    Ok(result)
}
fn authenticate_scope_catalog(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    key: &str,
    budget: &mut Budget,
) -> Result<EditJournalScope, StoreError> {
    if !valid_key(key) {
        return Err(StoreError::Invalid);
    }
    let sealed = read_metadata(root, &format!("{key}.scope"), budget)?;
    decode_scope_catalog(protector, key, &sealed)
}

fn decode_scope_catalog(
    protector: &dyn EditRecordProtector,
    key: &str,
    sealed: &[u8],
) -> Result<EditJournalScope, StoreError> {
    let plain = Zeroizing::new(
        protector
            .open(&scope_aad(key), sealed)
            .map_err(|_| StoreError::CorruptEvidence)?,
    );
    if plain.len() > META_LIMIT / 2 {
        return Err(StoreError::CorruptEvidence);
    }
    let scope: EditJournalScope =
        serde_json::from_slice(&plain).map_err(|_| StoreError::CorruptEvidence)?;
    validate_scope(&scope)?;
    if scope_key(&scope)? != key {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(scope)
}

fn read_metadata(
    directory: &dyn Directory,
    name: &str,
    budget: &mut Budget,
) -> Result<Vec<u8>, StoreError> {
    #[cfg(windows)]
    if budget.shared.is_some() {
        return directory.read_metadata_with_debit(name, META_LIMIT as u64, &mut |length| {
            budget.charge_bytes(length)
        });
    }
    directory.read_metadata_checked(name, META_LIMIT as u64, &mut budget.bytes)
}

fn read_metadata_pinned(
    directory: &dyn Directory,
    name: &str,
    budget: &mut Budget,
) -> Result<(Vec<u8>, Box<dyn PinnedRead>), StoreError> {
    let mut file = directory.open(name)?;
    let length = file.len()?;
    if length == 0 || length > META_LIMIT as u64 {
        return Err(StoreError::CorruptEvidence);
    }
    budget.charge_bytes(length)?;
    let mut bytes = vec![0; length as usize];
    file.read_exact(&mut bytes).map_err(io_error)?;
    let mut end = [0];
    if file.read(&mut end).map_err(io_error)? != 0 {
        return Err(StoreError::CorruptEvidence);
    }
    file.verify()?;
    Ok((bytes, file))
}
fn persist_metadata(
    directory: &dyn Directory,
    final_name: &str,
    bytes: &[u8],
) -> Result<(), StoreError> {
    if directory.persist_metadata_atomic(final_name, bytes)? {
        return Ok(());
    }
    let stage = format!("{final_name}.stage");
    let (mut file, identity) = directory.create(&stage)?;
    file.write_all(bytes).map_err(io_error)?;
    file.sync()?;
    drop(file);
    directory.publish(&stage, final_name, identity)?;
    let mut reopened = directory.open(final_name)?;
    if reopened.identity() != identity || reopened.len()? != bytes.len() as u64 {
        return Err(StoreError::PublicationUncertain);
    }
    let mut actual = vec![0; bytes.len()];
    reopened.read_exact(&mut actual).map_err(io_error)?;
    if actual != bytes {
        return Err(StoreError::PublicationUncertain);
    }
    reopened.verify()
}
/// Exact maximum sealed snapshot CONTAINER length for `length` plaintext
/// bytes (the reservation bound without its metadata allowance). Used to
/// size observed-round body claims; never smaller than the encoded body.
#[cfg(windows)]
pub(crate) fn packed_body_bound(length: u64) -> Result<u64, StoreError> {
    let count =
        length / SNAPSHOT_CHUNK_BYTES as u64 + u64::from(length % SNAPSHOT_CHUNK_BYTES as u64 != 0);
    count
        .checked_mul((24 + MAX_SNAPSHOT_SEALED_CHUNK_BYTES) as u64)
        .and_then(|n| n.checked_add(60))
        .ok_or(StoreError::Quota)
}
fn reservation_bound(length: u64) -> Result<u64, StoreError> {
    let count =
        length / SNAPSHOT_CHUNK_BYTES as u64 + u64::from(length % SNAPSHOT_CHUNK_BYTES as u64 != 0);
    count
        .checked_mul((24 + MAX_SNAPSHOT_SEALED_CHUNK_BYTES) as u64)
        .and_then(|n| n.checked_add(60 + META_LIMIT as u64 * 3))
        .ok_or(StoreError::Quota)
}
fn valid_id(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn valid_key(key: &str) -> bool {
    key.len() == 64
        && key
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn split_record_name(name: &str) -> Result<(&str, &str), StoreError> {
    let (id, suffix) = name.split_once('.').ok_or(StoreError::IncompleteEvidence)?;
    if !valid_id(id)
        || !matches!(
            suffix,
            "reserve"
                | "reserve.stage"
                | "body"
                | "body.stage"
                | "manifest"
                | "manifest.stage"
                | "dispatch.lock"
        ) && events::event_suffix(suffix).is_none()
    {
        return Err(StoreError::IncompleteEvidence);
    }
    Ok((id, suffix))
}
fn validate_scope(scope: &EditJournalScope) -> Result<(), StoreError> {
    if [
        &scope.profile_id,
        &scope.server_origin,
        &scope.account_subject,
        &scope.space_id,
        &scope.root_resource_id,
    ]
    .iter()
    .any(|s| s.is_empty() || s.len() > 4096 || s.chars().any(char::is_control))
        || scope.root_file_index == 0
    {
        return Err(StoreError::Invalid);
    }
    let (scheme, authority) = scope
        .server_origin
        .split_once("://")
        .ok_or(StoreError::Invalid)?;
    if !matches!(scheme, "http" | "https")
        || authority.is_empty()
        || authority
            .bytes()
            .any(|b| matches!(b, b'/' | b'?' | b'#' | b'@') || b.is_ascii_whitespace())
    {
        return Err(StoreError::Invalid);
    }
    Ok(())
}
fn validate_binding(b: &SnapshotBinding) -> Result<(), StoreError> {
    validate_scope(&b.scope)?;
    if !valid_id(&b.record_id)
        || b.generation == 0
        || b.local_file.file_index == 0
        || b.local_file.volume_serial != b.scope.root_volume_serial
        || b.relative_path.is_empty()
        || b.relative_path.len() > 32 * 1024
        || b.relative_path.contains('\\')
        || b.relative_path.chars().any(char::is_control)
        || b.relative_path
            .split('/')
            .any(|s| matches!(s, "" | "." | ".."))
    {
        return Err(StoreError::Invalid);
    }
    if let Some(remote) = &b.remote
        && (remote.resource_id.is_empty()
            || remote.resource_id.len() > 4096
            || remote.resource_id.chars().any(char::is_control)
            || remote.etag.len() > 4096
            || remote.etag.chars().any(char::is_control))
    {
        return Err(StoreError::Invalid);
    }
    Ok(())
}
/// The exact scope directory name every v2 store uses (retirement paths).
#[cfg(windows)]
pub(crate) fn scope_directory_name(scope: &EditJournalScope) -> Result<String, StoreError> {
    scope_key(scope)
}
fn scope_key(scope: &EditJournalScope) -> Result<String, StoreError> {
    Ok(hex(&Sha256::digest(
        serde_json::to_vec(scope).map_err(|_| StoreError::Invalid)?,
    )))
}
fn scope_aad(key: &str) -> Vec<u8> {
    [SCOPE_DOMAIN, key.as_bytes()].concat()
}
fn reservation_aad(key: &str, id: &str) -> Vec<u8> {
    [RESERVE_DOMAIN, key.as_bytes(), b"/", id.as_bytes()].concat()
}
fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

#[cfg(all(test, unix))]
#[path = "streamed_store_tests.rs"]
mod tests;

#[cfg(all(
    test,
    windows,
    debug_assertions,
    feature = "synthetic-agent-integration"
))]
#[path = "scope_union_native_test.rs"]
mod scope_union_native_proof;

/// Synthetic disk fixture only: no Unix/Windows immutable parity claim.
#[cfg(all(test, unix))]
pub(crate) fn synthetic_test_store(policy: StorePolicy) -> (tempfile::TempDir, Arc<SnapshotStore>) {
    let (directory, _observe, store) = tests::fixture_with(policy);
    (directory, store)
}

#[cfg(test)]
mod retained_history_tests {
    use super::*;

    fn default_policy() -> StorePolicy {
        StorePolicy {
            max_content_bytes: 64 * 1024 * 1024,
            max_state_bytes: 8 * 1024 * 1024 * 1024,
            max_entries: raiun_core::windows_recovery_policy::MAX_STATE_ENTRIES_LIMIT,
            max_metadata_bytes_per_scan: 4 * 1024 * 1024,
        }
    }

    #[test]
    fn a_complete_pass_reads_every_retained_raw_row_beyond_the_live_entry_limit() {
        let policy = default_policy();
        // The store that refused to connect: 72,443 raw rows, 4,631 live.
        let pass = policy.retained_history(125_349_605, 72_443);
        assert_eq!(pass.max_entries, 72_443 * HISTORY_SCAN_FACTOR as usize);
        assert!(pass.max_entries > 4 * policy.max_entries);
        // The byte allowance is unchanged: journal bytes x factor.
        assert_eq!(
            pass.max_metadata_bytes_per_scan,
            125_349_605 * HISTORY_SCAN_FACTOR
        );
        // Small stores keep at least the configured per-scan bounds.
        let small = policy.retained_history(1024, 10);
        assert_eq!(small.max_entries, policy.max_entries);
        assert_eq!(
            small.max_metadata_bytes_per_scan,
            policy.max_metadata_bytes_per_scan
        );
        // A hard ceiling still applies.
        let huge = policy.retained_history(u64::MAX, usize::MAX);
        assert_eq!(huge.max_entries, HISTORY_SCAN_ENTRIES_CEILING);
    }
}
