//! Prepaid, owner-serialized recovery writes. Replay is bookkeeping, never
//! native write authority. Capacity minting remains private and UNWIRED until
//! RecoveryAdmission can supply its retained fresh quota lease and a verified
//! pack-usage/committed-head proof. No aggregate-count constructor is exposed.
#![allow(dead_code)] // Private prototype; production activation is not wired.

use crate::recovery_admission::{
    BODY_FILE, BootstrapAdmission, FreshPackCapacity, PACK_FILE, PACK_ROOT, RecoveryAdmissionLease,
    require_pack_absent,
};
use crate::recovery_body_pack::{BodyExtent, BodyPack, CompletedBodyAppend};
use crate::recovery_journal::{
    BootstrapDescriptor, CompleteRecordVisit, EntryExpectation, JournalContext, JournalHead,
    JournalMutation, PendingWitness, PreparedCreate, PreparedMutation, RecoveryJournal,
    VerifiedBatchAdvance, VerifiedPackUsage, VerifiedRecord, WitnessPersistence,
};
use crate::recovery_pack_entries::{BlobPurpose, EntryValue, StoredEntry};
use crate::recovery_pack_migration::ObservedMigrationPlan;
use crate::recovery_packed_owner::{CompleteTypedAccounting, VerifiedImportSemantics};
use crate::streamed_store::{StoreError, StorePolicy};
use crate::{EditJournalScope, LocalFileIdentity};
use raiun_control_windows::{
    OwnedExclusiveLedgerFile, PinnedDirectory, PinnedFileIdentity, PinnedPrivateFileAccess,
    PrivateDirectory,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::{ffi::OsStr, sync::Arc};
use zeroize::Zeroizing;

const VERSION: u32 = 1;
const RECORD_LIMIT: usize = crate::streamed_snapshot::MAX_SNAPSHOT_MANIFEST_BYTES;
// Existing registry maximum is 1 MiB. Charge destination AND temporary at
// that maximum, including the DPAPI-sealed witness field, before persistence.
pub(super) const WITNESS_BYTES: u64 = 2 * 1024 * 1024;
pub(super) const BOOTSTRAP_BYTES: u64 =
    OwnedExclusiveLedgerFile::MAX_IO_BYTES as u64 + WITNESS_BYTES;
// Directory, two native packs, logical header/bootstrap overhead, and the
// permanent registry destination+temporary slot. Unused margin is not freed.
pub(super) const BOOTSTRAP_ENTRIES: usize = 8;

/// Retained original quota.lock plus its actually admitted fixed bootstrap
/// allowance. Neither deserialization nor aggregate counts can construct it.
/// No Drop path refunds capacity, deletes a partial tree or repairs a witness.
pub(super) struct CreationCapacityLease {
    lease: RecoveryAdmissionLease,
    policy: StorePolicy,
    remaining: Charge,
    directory: Option<Arc<PrivateDirectory>>,
    native_file: Option<PinnedFileIdentity>,
    bodies: Option<OwnedExclusiveLedgerFile>,
    header: Option<(JournalContext, JournalHead)>,
    attempted_creation: bool,
    failed: bool,
}

/// Observed from this retained bootstrap lease's actual exclusive empty body
/// handle. Metadata for sealing the immutable bootstrap header, not capacity
/// or upload authority. No caller/scalar/deserialize constructor exists.
pub(super) struct CreatedBodyIdentity {
    native_identity: PinnedFileIdentity,
    original_state: PinnedFileIdentity,
}

impl CreatedBodyIdentity {
    pub(super) fn native_identity(&self) -> PinnedFileIdentity {
        self.native_identity
    }
    pub(super) fn original_state(&self) -> PinnedFileIdentity {
        self.original_state
    }
}

impl CreationCapacityLease {
    pub(super) fn from_admission(admission: BootstrapAdmission) -> Result<Self, StoreError> {
        let (lease, policy) = admission.into_parts();
        lease.verify_bootstrap_reservation()?;
        lease.verify()?;
        require_pack_absent(lease.state())?;
        Ok(Self {
            lease,
            policy,
            remaining: Charge {
                physical_bytes: BOOTSTRAP_BYTES,
                reservation_bytes: 0,
                entries: BOOTSTRAP_ENTRIES,
            },
            directory: None,
            native_file: None,
            bodies: None,
            header: None,
            attempted_creation: false,
            failed: false,
        })
    }

    /// Capacity precedes even private-directory/file creation. A failed or
    /// uncertain attempt is retained and cannot be retried through this lease.
    /// The empty bodies handle stays private until header witness completion.
    /// Body ciphertext capacity is admitted separately before later appends.
    pub(super) fn create_files(&mut self) -> Result<OwnedExclusiveLedgerFile, StoreError> {
        if self.failed || self.attempted_creation {
            return Err(StoreError::IncompleteEvidence);
        }
        self.attempted_creation = true;
        let result = (|| {
            self.lease.verify()?;
            require_pack_absent(self.lease.state())?;
            self.debit(Charge {
                physical_bytes: 0,
                reservation_bytes: 0,
                entries: 3,
            })?;
            let parent =
                PinnedDirectory::open(self.lease.state().path()).map_err(|_| StoreError::Io)?;
            if parent.identity() != self.lease.state().identity() {
                return Err(StoreError::IncompleteEvidence);
            }
            self.lease.verify()?;
            let directory = Arc::new(
                PrivateDirectory::create_or_open_under(&parent, OsStr::new(PACK_ROOT))
                    .map_err(|_| StoreError::Io)?,
            );
            // A concurrent or partial preexisting tree is never imported.
            if std::fs::read_dir(directory.path())
                .map_err(|_| StoreError::Io)?
                .next()
                .is_some()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            let file = directory
                .create_owned_exclusive_ledger(OsStr::new(PACK_FILE), self.policy.max_state_bytes)
                .map_err(|_| StoreError::Io)?;
            let bodies = directory
                .create_owned_exclusive_ledger(OsStr::new(BODY_FILE), self.policy.max_state_bytes)
                .map_err(|_| StoreError::Io)?;
            self.native_file = Some(file.identity());
            self.bodies = Some(bodies);
            self.directory = Some(directory);
            self.verify_file_binding(file.identity())?;
            Ok(file)
        })();
        if result.is_err() {
            self.failed = true;
        }
        result
    }

    /// The caller retains this lease through prepare/create/persist. The
    /// subsequent header precharge must match the actual sealed descriptor;
    /// this observed identity by itself cannot construct an append permit.
    pub(super) fn created_body_identity(&mut self) -> Result<CreatedBodyIdentity, StoreError> {
        let result = (|| {
            if self.failed || self.header.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            let journal_identity = self.native_file.ok_or(StoreError::IncompleteEvidence)?;
            self.verify_file_binding(journal_identity)?;
            let bodies = self.bodies.as_mut().ok_or(StoreError::IncompleteEvidence)?;
            if bodies.checked_len().map_err(|_| StoreError::Io)? != 0 {
                return Err(StoreError::IncompleteEvidence);
            }
            let native_identity = bodies.identity();
            self.lease.verify()?;
            Ok(CreatedBodyIdentity {
                native_identity,
                original_state: self.lease.state().identity(),
            })
        })();
        if result.is_err() {
            self.failed = true;
        }
        result
    }

    /// Exact PreparedCreate, empty native file and original physical state
    /// must match. This consumes the header allowance before native append.
    pub(super) fn precharge_header(
        &mut self,
        file: &mut OwnedExclusiveLedgerFile,
        prepared: &PreparedCreate,
    ) -> Result<PrechargedAppend, StoreError> {
        if self.failed || self.header.is_some() {
            return Err(StoreError::IncompleteEvidence);
        }
        let result = (|| {
            let requirement = prepared.requirement();
            let head = prepared.prepared_head();
            let context = prepared.context();
            self.verify_file_binding(file.identity())?;
            self.verify_bootstrap(prepared.bootstrap_descriptor())?;
            self.lease.require_pre_admitted_header(
                context,
                prepared.bootstrap_descriptor().planned_source_commitment(),
            )?;
            if file.checked_len().map_err(|_| StoreError::Io)? != 0
                || context.original_state() != self.lease.state().identity()
                || requirement.native_file() != file.identity()
                || head.native_file() != file.identity()
                || head.sequence() != 0
                || head.store_id() == [0; 16]
                || requirement.expected_offset() != 0
                || requirement.expected_head_digest() != [0; 32]
                || requirement.physical_bytes() == 0
                || requirement.physical_bytes() > OwnedExclusiveLedgerFile::MAX_IO_BYTES as u64
                || requirement.physical_bytes() != head.length()
                || prepared.initial_frame_length() != head.length()
                || requirement.frame_digest() != head.digest()
                || requirement.entry_charge() != 1
            {
                return Err(StoreError::IncompleteEvidence);
            }
            self.debit(Charge {
                physical_bytes: requirement.physical_bytes(),
                reservation_bytes: 0,
                entries: 1,
            })?;
            self.header = Some((context, head));
            Ok(PrechargedAppend {
                native_file_identity: file.identity(),
                expected_offset: 0,
                physical_bytes: requirement.physical_bytes(),
                entry_charge: 1,
                expected_head_digest: [0; 32],
                frame_digest: requirement.frame_digest(),
            })
        })();
        if result.is_err() {
            self.failed = true;
        }
        result
    }

    /// Retain quota.lock while the trusted sink atomically persists and freshly
    /// authenticates the EXACT header witness. No journal rows become usable
    /// before core confirmation; failures keep the journal terminally held.
    pub(super) fn persist_header(
        mut self,
        journal: &mut RecoveryJournal,
        persistence: &dyn WitnessPersistence,
        remaining_read_budget: &mut u64,
    ) -> Result<VerifiedCapacityAndHead, StoreError> {
        let result = (|| {
            if self.failed {
                return Err(StoreError::IncompleteEvidence);
            }
            let (context, head) = self.header.ok_or(StoreError::IncompleteEvidence)?;
            self.verify_file_binding(head.native_file())?;
            self.verify_bootstrap(journal.bootstrap_descriptor()?)?;
            self.lease.require_pre_admitted_header(
                context,
                journal.bootstrap_descriptor()?.planned_source_commitment(),
            )?;
            if self
                .bodies
                .as_mut()
                .ok_or(StoreError::IncompleteEvidence)?
                .checked_len()
                .map_err(|_| StoreError::Io)?
                != 0
            {
                return Err(StoreError::IncompleteEvidence);
            }
            if journal.head()? != head {
                return Err(StoreError::IncompleteEvidence);
            }
            // Both registry files remain charged at their maximum even when
            // readback/persistence fails or the actual registry is smaller.
            self.debit(Charge {
                physical_bytes: WITNESS_BYTES,
                reservation_bytes: 0,
                entries: 2,
            })?;
            let permit = PrechargedWitness {
                context,
                expected: None,
                next: head.to_witness_bytes(),
                maximum_destination_bytes: WITNESS_BYTES / 2,
                maximum_temporary_bytes: WITNESS_BYTES / 2,
                entry_charge: 2,
            };
            journal.persist_pending_witness(persistence, permit, remaining_read_budget)?;
            let mut usage = journal.verified_pack_usage(remaining_read_budget)?;
            self.verify_witnessed_header(&mut usage, context, head)?;
            if self
                .bodies
                .as_mut()
                .ok_or(StoreError::IncompleteEvidence)?
                .checked_len()
                .map_err(|_| StoreError::Io)?
                != 0
            {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok((context, head))
        })();
        match result {
            Ok((context, head)) => {
                let Some(bodies) = self.bodies.take() else {
                    journal.hold_for_witness_failure();
                    return Err(StoreError::IncompleteEvidence);
                };
                Ok(VerifiedCapacityAndHead {
                    _lease: self.lease,
                    _context: context,
                    _head: head,
                    bodies,
                    bootstrap_remaining: self.remaining,
                })
            }
            Err(error) => {
                journal.hold_for_witness_failure();
                Err(error)
            }
        }
    }

    fn debit(&mut self, charge: Charge) -> Result<(), StoreError> {
        self.remaining = self
            .remaining
            .debit(charge)
            .map_err(|_| StoreError::Quota)?;
        Ok(())
    }

    fn verify_file_binding(&self, identity: PinnedFileIdentity) -> Result<(), StoreError> {
        self.lease.verify()?;
        if self.native_file != Some(identity) {
            return Err(StoreError::IncompleteEvidence);
        }
        let directory = self
            .directory
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        let parent =
            PinnedDirectory::open(self.lease.state().path()).map_err(|_| StoreError::Io)?;
        if parent.identity() != self.lease.state().identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        let current = PrivateDirectory::open_under(&parent, OsStr::new(PACK_ROOT))
            .map_err(|_| StoreError::Io)?;
        if current.identity() != directory.identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        let mut names = std::fs::read_dir(current.path()).map_err(|_| StoreError::Io)?;
        let first = names
            .next()
            .ok_or(StoreError::IncompleteEvidence)?
            .map_err(|_| StoreError::Io)?
            .file_name();
        let second = names
            .next()
            .ok_or(StoreError::IncompleteEvidence)?
            .map_err(|_| StoreError::Io)?
            .file_name();
        if !((first == OsStr::new(PACK_FILE) && second == OsStr::new(BODY_FILE))
            || (first == OsStr::new(BODY_FILE) && second == OsStr::new(PACK_FILE)))
            || names.next().is_some()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let file = current
            .open_pinned_file(OsStr::new(PACK_FILE), PinnedPrivateFileAccess::ReadOnly)
            .map_err(|_| StoreError::Io)?;
        if file.identity() != identity {
            return Err(StoreError::IncompleteEvidence);
        }
        file.verify().map_err(|_| StoreError::Io)?;
        let bodies = self.bodies.as_ref().ok_or(StoreError::IncompleteEvidence)?;
        let body_file = current
            .open_pinned_file(OsStr::new(BODY_FILE), PinnedPrivateFileAccess::ReadOnly)
            .map_err(|_| StoreError::Io)?;
        if body_file.identity() != bodies.identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        body_file.verify().map_err(|_| StoreError::Io)?;
        directory.verify_path().map_err(|_| StoreError::Io)?;
        self.lease.verify()
    }

    fn verify_witnessed_header(
        &self,
        usage: &mut VerifiedPackUsage<'_>,
        context: JournalContext,
        head: JournalHead,
    ) -> Result<(), StoreError> {
        usage.reverify()?;
        self.verify_bootstrap(usage.bootstrap_descriptor()?)?;
        if usage.context() != context
            || usage.head() != head
            || usage.original_state() != self.lease.state().identity()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        self.verify_file_binding(usage.native_file_identity())?;
        usage.reverify()
    }

    fn verify_bootstrap(&self, descriptor: BootstrapDescriptor) -> Result<(), StoreError> {
        if descriptor.original_state() != self.lease.state().identity()
            || descriptor.bodies_native_identity()
                != self
                    .bodies
                    .as_ref()
                    .ok_or(StoreError::IncompleteEvidence)?
                    .identity()
            || descriptor.planned_source_commitment() == [0; 32]
            || descriptor.bootstrap_bytes() != BOOTSTRAP_BYTES
            || descriptor.bootstrap_entries() != BOOTSTRAP_ENTRIES
            || descriptor.witness_bytes() != WITNESS_BYTES
        {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum EscrowError {
    Invalid,
    Binding,
    Duplicate,
    Version,
    Limit,
    Exhausted,
}

/// In-memory sum of the unspent ENTRY allowance of every live
/// ActivatedRuntimeGrant of one owner (stage 3 live-row quota). Each grant
/// adds its remaining at activation, subtracts exactly what each frame
/// debits, and subtracts the rest when dropped; never persisted.
#[derive(Clone, Default)]
pub(super) struct LiveGrantEntries(Arc<std::sync::Mutex<usize>>);

impl LiveGrantEntries {
    fn value(&self) -> std::sync::MutexGuard<'_, usize> {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }
    pub(super) fn get(&self) -> usize {
        *self.value()
    }
    fn add(&self, entries: usize) {
        let mut value = self.value();
        *value = value.saturating_add(entries);
    }
    fn sub(&self, entries: usize) {
        let mut value = self.value();
        *value = value.saturating_sub(entries);
    }
}

/// Physical append/stage/framing bytes and retained reservation maxima are
/// separate charges, both included in the existing state-byte policy.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Charge {
    pub(crate) physical_bytes: u64,
    pub(crate) reservation_bytes: u64,
    pub(crate) entries: usize,
}

impl Charge {
    fn bytes(self) -> Result<u64, EscrowError> {
        self.physical_bytes
            .checked_add(self.reservation_bytes)
            .ok_or(EscrowError::Limit)
    }

    fn add(self, other: Self) -> Result<Self, EscrowError> {
        Ok(Self {
            physical_bytes: self
                .physical_bytes
                .checked_add(other.physical_bytes)
                .ok_or(EscrowError::Limit)?,
            reservation_bytes: self
                .reservation_bytes
                .checked_add(other.reservation_bytes)
                .ok_or(EscrowError::Limit)?,
            entries: self
                .entries
                .checked_add(other.entries)
                .ok_or(EscrowError::Limit)?,
        })
    }

    fn debit(self, other: Self) -> Result<Self, EscrowError> {
        Ok(Self {
            physical_bytes: self
                .physical_bytes
                .checked_sub(other.physical_bytes)
                .ok_or(EscrowError::Exhausted)?,
            reservation_bytes: self
                .reservation_bytes
                .checked_sub(other.reservation_bytes)
                .ok_or(EscrowError::Exhausted)?,
            entries: self
                .entries
                .checked_sub(other.entries)
                .ok_or(EscrowError::Exhausted)?,
        })
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct StoreBinding {
    pub(crate) state_volume_serial: u32,
    pub(crate) state_file_index: u64,
    pub(crate) store_id: [u8; 16],
}

impl StoreBinding {
    fn validate(&self) -> Result<(), EscrowError> {
        if self.state_file_index == 0 || self.store_id == [0; 16] {
            return Err(EscrowError::Binding);
        }
        Ok(())
    }
}

/// Persisted observations are not fresh native capture/upload authority.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ObservedTarget {
    id: [u8; 32],
    local_file: LocalFileIdentity,
    positive_usn: i64,
    content_ceiling: u64,
    maximum: Charge,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Grant {
    id: [u8; 32],
    store: StoreBinding,
    owner_epoch: u64,
    scope: EditJournalScope,
    maximum: Charge,
    targets: Vec<ObservedTarget>,
}

/// Strictly bounded runtime write purpose with NO observed upload target. It
/// fabricates no local file/USN: its single claim budget is keyed by its own
/// id. Its full maximum is charged exactly like an observed Grant and is never
/// refunded; replay restores bookkeeping only, never a spendable issuer.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct PurposeGrant {
    id: [u8; 32],
    store: StoreBinding,
    owner_epoch: u64,
    scope: EditJournalScope,
    maximum: Charge,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Claim {
    grant: [u8; 32],
    expected_revision: u64,
    operation: [u8; 32],
    step: u32,
    target: [u8; 32],
    owner_epoch: u64,
    maximum: Charge,
    body: Option<BodyAppendCommitment>,
}

/// Migration describes already protected source bytes under an observed plan.
/// It is disjoint from upload targets and never fabricates a local file/USN or
/// applies a larger content limit to an ordinary upload.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct MigrationGrant {
    id: [u8; 32],
    store: StoreBinding,
    owner_epoch: u64,
    planned_source: [u8; 32],
    source_entries: usize,
    source_bytes: u64,
    maximum: Charge,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct MigrationClaim {
    grant: [u8; 32],
    expected_revision: u64,
    operation: [u8; 32],
    owner_epoch: u64,
    planned_source: [u8; 32],
    maximum: Charge,
    body: Option<BodyAppendCommitment>,
}

/// Commitment metadata only. Constructing this description grants no capacity;
/// a whole-extent permit requires the exact claim durably committed in the
/// authenticated book, never a digest invented after a partial append.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct BodyAppendCommitment {
    volume_serial: u32,
    file_index: u64,
    offset: u64,
    length: u64,
    sha256: [u8; 32],
}
impl BodyAppendCommitment {
    pub(super) fn describe(
        native: PinnedFileIdentity,
        offset: u64,
        length: u64,
        sha256: [u8; 32],
        policy: StorePolicy,
    ) -> Result<Self, EscrowError> {
        policy.validate().map_err(|_| EscrowError::Invalid)?;
        let value = Self {
            volume_serial: native.volume_serial,
            file_index: native.file_index,
            offset,
            length,
            sha256,
        };
        value.validate(policy.max_state_bytes)?;
        Ok(value)
    }
    fn validate(&self, max_bytes: u64) -> Result<(), EscrowError> {
        if self.file_index == 0
            || self.length == 0
            || self.sha256 == [0; 32]
            || self
                .offset
                .checked_add(self.length)
                .is_none_or(|end| end > max_bytes)
        {
            return Err(EscrowError::Binding);
        }
        Ok(())
    }
    pub(super) fn native_identity(&self) -> PinnedFileIdentity {
        PinnedFileIdentity {
            volume_serial: self.volume_serial,
            file_index: self.file_index,
        }
    }
    pub(super) fn offset(&self) -> u64 {
        self.offset
    }
    pub(super) fn length(&self) -> u64 {
        self.length
    }
    pub(super) fn sha256(&self) -> [u8; 32] {
        self.sha256
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", deny_unknown_fields)]
enum Event {
    MigrationGrant {
        grant: MigrationGrant,
    },
    MigrationClaim {
        claim: MigrationClaim,
    },
    MigrationUncertain {
        grant: [u8; 32],
        expected_revision: u64,
    },
    MigrationMaterialized {
        grant: [u8; 32],
        expected_revision: u64,
        actual: Charge,
    },
    Grant {
        grant: Grant,
    },
    PurposeGrant {
        grant: PurposeGrant,
    },
    Claim {
        claim: Claim,
    },
    Uncertain {
        grant: [u8; 32],
        expected_revision: u64,
        operation: [u8; 32],
        step: u32,
    },
    Materialized {
        grant: [u8; 32],
        expected_revision: u64,
        operation: [u8; 32],
        step: u32,
        actual: Charge,
    },
}

/// The pack transaction stores these bytes as opaque authenticated metadata.
/// Decoding a record, or replaying one, cannot construct PrechargedAppend.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct EscrowRecord {
    version: u32,
    event: Event,
}

impl EscrowRecord {
    fn decode(bytes: &[u8], budget: &mut ReplayBudget) -> Result<Self, EscrowError> {
        budget.debit(bytes.len())?;
        let record: Self = serde_json::from_slice(bytes).map_err(|_| EscrowError::Invalid)?;
        if record.version != VERSION {
            return Err(EscrowError::Version);
        }
        Ok(record)
    }

    fn grant_id(&self) -> [u8; 32] {
        match &self.event {
            Event::MigrationGrant { grant } => grant.id,
            Event::MigrationClaim { claim } => claim.grant,
            Event::MigrationUncertain { grant, .. }
            | Event::MigrationMaterialized { grant, .. } => *grant,
            Event::Grant { grant } => grant.id,
            Event::PurposeGrant { grant } => grant.id,
            Event::Claim { claim } => claim.grant,
            Event::Uncertain { grant, .. } | Event::Materialized { grant, .. } => *grant,
        }
    }
    pub(crate) fn encode(&self) -> Result<Vec<u8>, EscrowError> {
        let bytes = serde_json::to_vec(self).map_err(|_| EscrowError::Invalid)?;
        if bytes.is_empty() || bytes.len() > RECORD_LIMIT {
            return Err(EscrowError::Limit);
        }
        Ok(bytes)
    }
}

/// One cumulative allowance supplied by the enclosing authenticated replay.
/// It never resets per record; failed decode/validation retains its debit.
pub(crate) struct ReplayBudget {
    pub(crate) records: usize,
    pub(crate) bytes: u64,
}

impl ReplayBudget {
    fn debit(&mut self, length: usize) -> Result<(), EscrowError> {
        if length == 0 || length > RECORD_LIMIT {
            return Err(EscrowError::Limit);
        }
        self.records = self.records.checked_sub(1).ok_or(EscrowError::Limit)?;
        self.bytes = self
            .bytes
            .checked_sub(length as u64)
            .ok_or(EscrowError::Limit)?;
        Ok(())
    }
}

enum ClaimState {
    Pending(Charge),
    Uncertain(Charge),
    Materialized { maximum: Charge, actual: Charge },
}

struct GrantState {
    grant: Grant,
    revision: u64,
    remaining: Charge,
    target_remaining: BTreeMap<[u8; 32], Charge>,
    claims: BTreeMap<([u8; 32], u32), ClaimState>,
    body_commitments: BTreeMap<([u8; 32], u32), BodyAppendCommitment>,
}

struct MigrationState {
    grant: MigrationGrant,
    revision: u64,
    remaining: Charge,
    claim: Option<MigrationClaim>,
    state: Option<ClaimState>,
}

/// Must be used by one journal owner, not cloned worker allowances. This pure
/// replay/plan state grants neither quota nor permission to perform effects.
pub(crate) struct EscrowBook {
    store: StoreBinding,
    max_bytes: u64,
    max_entries: usize,
    max_content: u64,
    charged: Charge,
    grants: BTreeMap<[u8; 32], GrantState>,
    migrations: BTreeMap<[u8; 32], MigrationState>,
    failed: bool,
    /// Ended grants whose unspent allowance was returned to `charged`.
    released: BTreeSet<[u8; 32]>,
    /// Folding authenticated history: the original admission was checked by
    /// the writer at mint time; the complete fold re-checks the final store
    /// (physical usage + live maxima) instead of order-dependent sums.
    replaying: bool,
}

/// Escrow-only part of the CLOSED outer dispatcher. This deliberately cannot
/// certify all record kinds or mint a live capacity/effect capability.
pub(super) struct EscrowAccountingFold {
    context: JournalContext,
    head: JournalHead,
    book: EscrowBook,
    keys: BTreeSet<[u8; 32]>,
    maximum_records: usize,
    failed: bool,
}

pub(super) struct EscrowBookkeeping {
    context: JournalContext,
    head: JournalHead,
    book: EscrowBook,
    event_count: usize,
}

/// Exclusive ownership overlay for ONE <=64-row already witnessed batch.
/// Existing grant/claim maps move only when touched: no history is cloned and
/// no second full allowance exists. Destination remains withheld until an
/// exact opaque core completion proof commits every staged change.
pub(super) struct EscrowAdvance<'a> {
    destination: &'a mut EscrowBookkeeping,
    scratch: EscrowBook,
    keys: BTreeSet<[u8; 32]>,
    frame_digest: Option<[u8; 32]>,
    failed: bool,
    committed: bool,
}

impl EscrowAdvance<'_> {
    pub(super) fn observed_count(&self) -> usize {
        self.keys.len()
    }

    pub(super) fn observe(
        &mut self,
        record: &VerifiedRecord,
        previous: Option<EntryExpectation>,
        budget: &mut ReplayBudget,
    ) -> Result<(), StoreError> {
        let result = (|| {
            if self.failed || self.keys.len() >= 64 {
                return Err(StoreError::ScanLimit);
            }
            let (kind, payload) = crate::recovery_pack_records::decode(record)?;
            if kind != crate::recovery_pack_records::RecordKind::Escrow
                || previous.is_some()
                || record.expectation().revision() != 1
                || record.key() != crate::recovery_pack_records::escrow_key(payload)
                || !self.keys.insert(record.key())
            {
                return Err(StoreError::CorruptEvidence);
            }
            let digest = record.expectation().frame_digest();
            if self.frame_digest.is_some_and(|expected| expected != digest) {
                return Err(StoreError::CorruptEvidence);
            }
            self.frame_digest = Some(digest);
            if self
                .destination
                .event_count
                .checked_add(self.keys.len())
                .is_none_or(|count| count > self.scratch.max_entries)
            {
                return Err(StoreError::ScanLimit);
            }
            let event =
                EscrowRecord::decode(payload, budget).map_err(|_| StoreError::CorruptEvidence)?;
            let id = event.grant_id();
            // Move ownership of only this affected grant. Its old claim maps
            // are neither copied nor replayed. Original duplicate/CAS/limit
            // checks execute unchanged against the staged owner below.
            if let Some(state) = self.destination.book.grants.remove(&id) {
                self.scratch.grants.insert(id, state);
            }
            if let Some(state) = self.destination.book.migrations.remove(&id) {
                self.scratch.migrations.insert(id, state);
            }
            self.scratch
                .apply(event)
                .map_err(|_| StoreError::CorruptEvidence)
        })();
        if result.is_err() {
            self.failed = true;
            self.destination.book.failed = true;
        }
        result
    }

    /// Parent must validate the complete CLOSED all-kind batch coverage first.
    /// This proof binds exact previous/current heads and every staged row's
    /// fresh frame digest; it is not a scalar advance or filtered completion.
    /// A metadata-only batch with zero Escrow rows still needs this proof.
    pub(super) fn commit(mut self, proof: &VerifiedBatchAdvance) -> Result<(), StoreError> {
        if self.failed
            || proof.context() != self.destination.context
            || proof.previous_head() != self.destination.head
            || proof.count() == 0
            || proof.count() > 64
            || self.keys.len() > proof.count()
            || self
                .frame_digest
                .is_some_and(|digest| digest != proof.head().digest())
            || proof.head().native_file() != self.destination.head.native_file()
            || proof.head().store_id() != self.destination.head.store_id()
            || self.destination.head.sequence().checked_add(1) != Some(proof.head().sequence())
            || proof.head().length() <= self.destination.head.length()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let count = self
            .destination
            .event_count
            .checked_add(self.keys.len())
            .ok_or(StoreError::ScanLimit)?;
        if count > self.scratch.max_entries || self.scratch.failed {
            return Err(StoreError::ScanLimit);
        }
        for id in self
            .scratch
            .grants
            .keys()
            .chain(self.scratch.migrations.keys())
        {
            if self.destination.book.grants.contains_key(id)
                || self.destination.book.migrations.contains_key(id)
            {
                return Err(StoreError::CorruptEvidence);
            }
        }
        // No operation below can expose healthy authority while a staged map
        // is partially transferred: withheld flag clears only at the very end.
        for (id, state) in std::mem::take(&mut self.scratch.grants) {
            self.destination.book.grants.insert(id, state);
        }
        for (id, state) in std::mem::take(&mut self.scratch.migrations) {
            self.destination.book.migrations.insert(id, state);
        }
        self.destination.book.charged = self.scratch.charged;
        self.destination.event_count = count;
        self.destination.head = proof.head();
        self.destination.book.failed = false;
        self.committed = true;
        Ok(())
    }
}

impl Drop for EscrowAdvance<'_> {
    fn drop(&mut self) {
        if !self.committed {
            self.destination.book.failed = true;
        }
    }
}

#[derive(Clone, Copy)]
pub(super) enum BodyClaimDisposition {
    Pending,
    Uncertain,
    Materialized { actual: Charge },
}

impl EscrowAccountingFold {
    pub(super) fn new(
        context: JournalContext,
        head: JournalHead,
        policy: StorePolicy,
    ) -> Result<Self, StoreError> {
        let state = context.original_state();
        let book = EscrowBook::new(
            StoreBinding {
                state_volume_serial: state.volume_serial,
                state_file_index: state.file_index,
                store_id: head.store_id(),
            },
            policy,
        )
        .map_err(|_| StoreError::CorruptEvidence)?;
        Ok(Self {
            context,
            head,
            book,
            keys: BTreeSet::new(),
            maximum_records: policy.max_entries,
            failed: false,
        })
    }

    /// Parent invokes this for EVERY Escrow envelope inside Corevisit_current.
    /// Immutable event keys plus revision1 forbid replacing earlier grant,
    /// claim or uncertainty events. Core order preserves transaction order.
    pub(super) fn visit(
        &mut self,
        record: &VerifiedRecord,
        budget: &mut ReplayBudget,
    ) -> Result<(), StoreError> {
        let result = (|| {
            if self.failed || self.keys.len() >= self.maximum_records {
                return Err(StoreError::ScanLimit);
            }
            let (kind, payload) = crate::recovery_pack_records::decode(record)?;
            if kind != crate::recovery_pack_records::RecordKind::Escrow
                || record.key() != crate::recovery_pack_records::escrow_key(payload)
                || record.expectation().revision() != 1
                || !self.keys.insert(record.key())
            {
                return Err(StoreError::CorruptEvidence);
            }
            self.book
                .replay(payload, budget)
                .map_err(|_| StoreError::CorruptEvidence)
        })();
        if result.is_err() {
            self.failed = true;
        }
        result
    }

    /// Core proof binds the source observation. It does NOT turn a filtered
    /// fold into complete accounting; only the parent's closed dispatcher can
    /// combine this with all Entry/ImportVerified validation and native tails.
    pub(super) fn finish(
        self,
        complete: &CompleteRecordVisit,
    ) -> Result<EscrowBookkeeping, StoreError> {
        if self.failed
            || complete.context() != self.context
            || complete.head() != self.head
            || self.keys.len() > complete.count()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        self.book
            .charged()
            .map_err(|_| StoreError::CorruptEvidence)?;
        Ok(EscrowBookkeeping {
            context: self.context,
            head: self.head,
            book: self.book,
            event_count: self.keys.len(),
        })
    }
}

impl EscrowBookkeeping {
    /// See `EscrowBook::release`; bookkeeping only, outside any advance.
    pub(super) fn release_grant(&mut self, id: [u8; 32]) -> Result<(), StoreError> {
        self.book
            .release(id)
            .map_err(|_| StoreError::CorruptEvidence)
    }
    /// Unspent allowance of every grant NOT released (live grants).
    pub(super) fn live_remaining(&self) -> Result<Charge, StoreError> {
        let book = &self.book;
        let mut total = Charge::default();
        for (id, state) in &book.grants {
            if !book.released.contains(id) {
                total = total
                    .add(state.remaining)
                    .map_err(|_| StoreError::CorruptEvidence)?;
            }
        }
        for (id, state) in &book.migrations {
            if !book.released.contains(id) {
                total = total
                    .add(state.remaining)
                    .map_err(|_| StoreError::CorruptEvidence)?;
            }
        }
        Ok(total)
    }
    /// Unspent ENTRY allowance of every unreleased migration grant (the
    /// driver's live issuer). Runtime grants are counted in memory instead
    /// (LiveGrantEntries); after the open-time release this is zero.
    pub(super) fn live_migration_entries(&self) -> Result<usize, StoreError> {
        let book = &self.book;
        let mut total = 0usize;
        for (id, state) in &book.migrations {
            if !book.released.contains(id) {
                total = total
                    .checked_add(state.remaining.entries)
                    .ok_or(StoreError::CorruptEvidence)?;
            }
        }
        Ok(total)
    }
    /// See `EscrowBook::release_all` (open-time fold only).
    pub(super) fn release_all_grants(&mut self) -> Result<(), StoreError> {
        self.book
            .release_all()
            .map_err(|_| StoreError::CorruptEvidence)
    }
    /// Folded bookkeeping row for a live runtime issuer's own cross-check.
    /// Read-only; never constructs or restores a spendable issuer.
    /// Scope of a folded upload grant (bookkeeping only, no capability).
    pub(super) fn grant_scope(&self, id: [u8; 32]) -> Result<EditJournalScope, StoreError> {
        Ok(self.runtime_grant_state(id)?.grant.scope.clone())
    }
    fn runtime_grant_state(&self, id: [u8; 32]) -> Result<&GrantState, StoreError> {
        if self.book.failed {
            return Err(StoreError::IncompleteEvidence);
        }
        self.book
            .grants
            .get(&id)
            .ok_or(StoreError::IncompleteEvidence)
    }
    pub(super) fn begin_advance(&mut self) -> Result<EscrowAdvance<'_>, StoreError> {
        if self.book.failed {
            return Err(StoreError::IncompleteEvidence);
        }
        let scratch = EscrowBook {
            store: self.book.store.clone(),
            max_bytes: self.book.max_bytes,
            max_entries: self.book.max_entries,
            max_content: self.book.max_content,
            charged: self.book.charged,
            grants: BTreeMap::new(),
            migrations: BTreeMap::new(),
            failed: false,
            released: BTreeSet::new(),
            replaying: false,
        };
        self.book.failed = true;
        Ok(EscrowAdvance {
            destination: self,
            scratch,
            keys: BTreeSet::new(),
            frame_digest: None,
            failed: false,
            committed: false,
        })
    }
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn head(&self) -> JournalHead {
        self.head
    }
    pub(super) fn event_count(&self) -> usize {
        self.event_count
    }
    /// Full grant maxima remain charged: unspent, spent and uncertain. A
    /// physical accounting fold must not mistake materialization for refund.
    pub(super) fn charged(&self) -> Result<Charge, StoreError> {
        self.book.charged().map_err(|_| StoreError::CorruptEvidence)
    }

    pub(super) fn visit_body_claims(
        &self,
        mut visitor: impl FnMut(
            [u8; 32],
            [u8; 32],
            u32,
            BodyClaimDisposition,
            &BodyAppendCommitment,
        ) -> Result<(), StoreError>,
    ) -> Result<(), StoreError> {
        if self.book.failed {
            return Err(StoreError::CorruptEvidence);
        }
        for (grant_id, grant) in &self.book.grants {
            for ((operation, step), body) in &grant.body_commitments {
                let disposition = match grant.claims.get(&(*operation, *step)) {
                    Some(ClaimState::Pending(_)) => BodyClaimDisposition::Pending,
                    Some(ClaimState::Uncertain(_)) => BodyClaimDisposition::Uncertain,
                    Some(ClaimState::Materialized { actual, .. }) => {
                        BodyClaimDisposition::Materialized { actual: *actual }
                    }
                    None => return Err(StoreError::CorruptEvidence),
                };
                visitor(*grant_id, *operation, *step, disposition, body)?;
            }
        }
        Ok(())
    }

    /// Disjoint migration stream liabilities. One claim covers the observed
    /// concatenation, not one synthetic upload target for every source file.
    pub(super) fn visit_migration_claims(
        &self,
        mut visitor: impl FnMut(
            [u8; 32],
            [u8; 32],
            usize,
            u64,
            Option<(BodyClaimDisposition, &BodyAppendCommitment)>,
        ) -> Result<(), StoreError>,
    ) -> Result<(), StoreError> {
        if self.book.failed {
            return Err(StoreError::CorruptEvidence);
        }
        for (id, state) in &self.book.migrations {
            let claim = match (&state.claim, &state.state) {
                (None, None) => None,
                (Some(claim), Some(status)) => {
                    let disposition = match status {
                        ClaimState::Pending(_) => BodyClaimDisposition::Pending,
                        ClaimState::Uncertain(_) => BodyClaimDisposition::Uncertain,
                        ClaimState::Materialized { actual, .. } => {
                            BodyClaimDisposition::Materialized { actual: *actual }
                        }
                    };
                    claim.body.as_ref().map(|body| (disposition, body))
                }
                _ => return Err(StoreError::CorruptEvidence),
            };
            visitor(
                *id,
                state.grant.planned_source,
                state.grant.source_entries,
                state.grant.source_bytes,
                claim,
            )?;
        }
        Ok(())
    }
}

impl EscrowBook {
    pub(crate) fn new(
        store: StoreBinding,
        policy: crate::streamed_store::StorePolicy,
    ) -> Result<Self, EscrowError> {
        store.validate()?;
        policy.validate().map_err(|_| EscrowError::Invalid)?;
        Ok(Self {
            store,
            max_bytes: policy.max_state_bytes,
            max_entries: policy.max_entries,
            max_content: policy.max_content_bytes,
            charged: Charge::default(),
            grants: BTreeMap::new(),
            migrations: BTreeMap::new(),
            failed: false,
            released: BTreeSet::new(),
            replaying: false,
        })
    }

    /// Return an ENDED grant's unspent allowance to capacity: its remaining
    /// allowance plus each materialized claim's (maximum - actual). Pending
    /// and Uncertain claims keep their full maximum (bytes may exist). A
    /// grant is released at most once; a live grant is never released.
    pub(crate) fn release(&mut self, id: [u8; 32]) -> Result<(), EscrowError> {
        if self.failed || self.released.contains(&id) {
            return Ok(());
        }
        let unspent = if let Some(state) = self.grants.get(&id) {
            let mut unspent = state.remaining;
            for claim in state.claims.values() {
                if let ClaimState::Materialized { maximum, actual } = claim {
                    unspent = unspent.add(maximum.debit(*actual)?)?;
                }
            }
            unspent
        } else if let Some(state) = self.migrations.get(&id) {
            let mut unspent = state.remaining;
            if let Some(ClaimState::Materialized { maximum, actual }) = &state.state {
                unspent = unspent.add(maximum.debit(*actual)?)?;
            }
            unspent
        } else {
            return Ok(());
        };
        self.charged = self.charged.debit(unspent)?;
        self.released.insert(id);
        Ok(())
    }

    /// Open-time fold: every folded grant belongs to a previous owner
    /// process and can never be spent again.
    pub(crate) fn release_all(&mut self) -> Result<(), EscrowError> {
        let ids = self
            .grants
            .keys()
            .chain(self.migrations.keys())
            .copied()
            .collect::<Vec<_>>();
        for id in ids {
            self.release(id)?;
        }
        Ok(())
    }

    /// Input must come from an authenticated committed pack record. This still
    /// yields bookkeeping only; it cannot resurrect a dropped write permit.
    pub(crate) fn replay(
        &mut self,
        bytes: &[u8],
        budget: &mut ReplayBudget,
    ) -> Result<(), EscrowError> {
        if self.failed {
            return Err(EscrowError::Invalid);
        }
        let result = (|| {
            let record = EscrowRecord::decode(bytes, budget)?;
            self.replaying = true;
            let applied = self.apply(record);
            self.replaying = false;
            applied
        })();
        if result.is_err() {
            self.failed = true;
        }
        result
    }

    fn apply(&mut self, record: EscrowRecord) -> Result<(), EscrowError> {
        match record.event {
            Event::MigrationGrant { grant } => {
                if grant.id == [0; 32]
                    || grant.store != self.store
                    || grant.owner_epoch == 0
                    || grant.planned_source == [0; 32]
                    || grant.source_entries == 0
                    || grant.source_entries > self.max_entries
                    || grant.source_bytes > self.max_bytes
                    || grant.maximum.physical_bytes < grant.source_bytes
                    || grant.maximum.physical_bytes == 0
                    || grant.maximum.entries < grant.source_entries
                    || self.grants.contains_key(&grant.id)
                    || self.migrations.contains_key(&grant.id)
                {
                    return Err(EscrowError::Binding);
                }
                let charged = self.charged.add(grant.maximum)?;
                if !self.replaying
                    // Entries are gated on LIVE rows by the owner (stage 3),
                    // never by this cumulative book sum.
                    && charged.bytes()? > self.max_bytes
                {
                    return Err(EscrowError::Limit);
                }
                self.migrations.insert(
                    grant.id,
                    MigrationState {
                        remaining: grant.maximum,
                        grant,
                        revision: 0,
                        claim: None,
                        state: None,
                    },
                );
                self.charged = charged;
                Ok(())
            }
            Event::MigrationClaim { claim } => {
                if let Some(body) = &claim.body {
                    body.validate(self.max_bytes)?;
                }
                let state = self
                    .migrations
                    .get_mut(&claim.grant)
                    .ok_or(EscrowError::Binding)?;
                if state.claim.is_some()
                    || claim.expected_revision != state.revision
                    || claim.owner_epoch != state.grant.owner_epoch
                    || claim.planned_source != state.grant.planned_source
                    || claim.operation == [0; 32]
                    || claim.maximum.entries == 0
                    || match &claim.body {
                        Some(body) => {
                            state.grant.source_bytes == 0
                                || body.volume_serial != self.store.state_volume_serial
                                || body.length != state.grant.source_bytes
                                || body.length > claim.maximum.physical_bytes
                        }
                        None => state.grant.source_bytes != 0,
                    }
                {
                    return Err(EscrowError::Binding);
                }
                let remaining = state.remaining.debit(claim.maximum)?;
                let revision = state.revision.checked_add(1).ok_or(EscrowError::Limit)?;
                state.state = Some(ClaimState::Pending(claim.maximum));
                state.remaining = remaining;
                state.revision = revision;
                state.claim = Some(claim);
                Ok(())
            }
            Event::MigrationUncertain {
                grant,
                expected_revision,
            } => self.finish_migration(grant, expected_revision, None),
            Event::MigrationMaterialized {
                grant,
                expected_revision,
                actual,
            } => self.finish_migration(grant, expected_revision, Some(actual)),
            Event::Grant { grant } => {
                if grant.id == [0; 32]
                    || grant.store != self.store
                    || grant.owner_epoch == 0
                    || self.grants.contains_key(&grant.id)
                    || self.migrations.contains_key(&grant.id)
                {
                    return Err(EscrowError::Binding);
                }
                validate_scope(&grant.scope)?;
                if grant.targets.is_empty()
                    || grant.targets.len() > self.max_entries
                    || grant.maximum.physical_bytes == 0
                    || grant.maximum.entries == 0
                {
                    return Err(EscrowError::Invalid);
                }
                let charged = self.charged.add(grant.maximum)?;
                if !self.replaying
                    // Entries are gated on LIVE rows by the owner (stage 3),
                    // never by this cumulative book sum.
                    && charged.bytes()? > self.max_bytes
                {
                    return Err(EscrowError::Limit);
                }
                let mut targets = BTreeMap::new();
                let mut target_sum = Charge::default();
                let mut local_files = std::collections::BTreeSet::new();
                for target in &grant.targets {
                    if target.id == [0; 32]
                        || target.local_file.file_index == 0
                        || target.local_file.volume_serial != grant.scope.root_volume_serial
                        || target.positive_usn <= 0
                        || target.content_ceiling > self.max_content
                        || target.maximum.physical_bytes == 0
                        || target.maximum.entries == 0
                        || !local_files.insert((
                            target.local_file.volume_serial,
                            target.local_file.file_index,
                        ))
                        || targets.insert(target.id, target.maximum).is_some()
                    {
                        return Err(EscrowError::Binding);
                    }
                    target_sum = target_sum.add(target.maximum)?;
                }
                grant.maximum.debit(target_sum)?;
                let id = grant.id;
                let remaining = grant.maximum;
                self.grants.insert(
                    id,
                    GrantState {
                        grant,
                        revision: 0,
                        remaining,
                        target_remaining: targets,
                        claims: BTreeMap::new(),
                        body_commitments: BTreeMap::new(),
                    },
                );
                self.charged = charged;
                Ok(())
            }
            Event::PurposeGrant { grant } => {
                if grant.id == [0; 32]
                    || grant.store != self.store
                    || grant.owner_epoch == 0
                    || self.grants.contains_key(&grant.id)
                    || self.migrations.contains_key(&grant.id)
                {
                    return Err(EscrowError::Binding);
                }
                validate_scope(&grant.scope)?;
                if grant.maximum.physical_bytes == 0 || grant.maximum.entries == 0 {
                    return Err(EscrowError::Invalid);
                }
                let charged = self.charged.add(grant.maximum)?;
                if !self.replaying
                    // Entries are gated on LIVE rows by the owner (stage 3),
                    // never by this cumulative book sum.
                    && charged.bytes()? > self.max_bytes
                {
                    return Err(EscrowError::Limit);
                }
                let id = grant.id;
                let remaining = grant.maximum;
                // The only claim key is the grant's own id; no observed local
                // file/USN is fabricated and Grant.targets stays empty.
                let mut targets = BTreeMap::new();
                targets.insert(id, grant.maximum);
                self.grants.insert(
                    id,
                    GrantState {
                        grant: Grant {
                            id,
                            store: grant.store,
                            owner_epoch: grant.owner_epoch,
                            scope: grant.scope,
                            maximum: grant.maximum,
                            targets: Vec::new(),
                        },
                        revision: 0,
                        remaining,
                        target_remaining: targets,
                        claims: BTreeMap::new(),
                        body_commitments: BTreeMap::new(),
                    },
                );
                self.charged = charged;
                Ok(())
            }
            Event::Claim { claim } => {
                if let Some(body) = &claim.body {
                    body.validate(self.max_bytes)?;
                    if body.volume_serial != self.store.state_volume_serial
                        || body.length > claim.maximum.physical_bytes
                    {
                        return Err(EscrowError::Binding);
                    }
                }
                let grant = self
                    .grants
                    .get_mut(&claim.grant)
                    .ok_or(EscrowError::Binding)?;
                if claim.owner_epoch != grant.grant.owner_epoch
                    || claim.expected_revision != grant.revision
                    || claim.operation == [0; 32]
                    || claim.maximum.physical_bytes == 0
                    || claim.maximum.entries == 0
                {
                    return Err(EscrowError::Version);
                }
                let key = (claim.operation, claim.step);
                if grant.claims.contains_key(&key) {
                    return Err(EscrowError::Duplicate);
                }
                let target = grant
                    .target_remaining
                    .get(&claim.target)
                    .ok_or(EscrowError::Binding)?;
                let next_target = target.debit(claim.maximum)?;
                let remaining = grant.remaining.debit(claim.maximum)?;
                let revision = grant.revision.checked_add(1).ok_or(EscrowError::Limit)?;
                grant.target_remaining.insert(claim.target, next_target);
                grant.remaining = remaining;
                grant.revision = revision;
                grant.claims.insert(key, ClaimState::Pending(claim.maximum));
                if let Some(body) = claim.body {
                    grant.body_commitments.insert(key, body);
                }
                Ok(())
            }
            Event::Uncertain {
                grant,
                expected_revision,
                operation,
                step,
            } => self.finish(grant, expected_revision, operation, step, None),
            Event::Materialized {
                grant,
                expected_revision,
                operation,
                step,
                actual,
            } => self.finish(grant, expected_revision, operation, step, Some(actual)),
        }
    }

    fn finish_migration(
        &mut self,
        id: [u8; 32],
        expected: u64,
        actual: Option<Charge>,
    ) -> Result<(), EscrowError> {
        let state = self.migrations.get_mut(&id).ok_or(EscrowError::Binding)?;
        if state.revision != expected {
            return Err(EscrowError::Version);
        }
        let maximum = match state.state.as_ref() {
            Some(ClaimState::Pending(maximum)) => *maximum,
            Some(ClaimState::Uncertain(maximum)) if actual.is_some() => *maximum,
            _ => return Err(EscrowError::Duplicate),
        };
        let next = if let Some(actual) = actual {
            maximum.debit(actual)?;
            if actual.physical_bytes
                < state
                    .claim
                    .as_ref()
                    .ok_or(EscrowError::Binding)?
                    .body
                    .as_ref()
                    .map_or(0, |body| body.length)
            {
                return Err(EscrowError::Binding);
            }
            ClaimState::Materialized { maximum, actual }
        } else {
            ClaimState::Uncertain(maximum)
        };
        let revision = state.revision.checked_add(1).ok_or(EscrowError::Limit)?;
        state.state = Some(next);
        state.revision = revision;
        Ok(())
    }

    fn finish(
        &mut self,
        id: [u8; 32],
        expected: u64,
        operation: [u8; 32],
        step: u32,
        actual: Option<Charge>,
    ) -> Result<(), EscrowError> {
        let grant = self.grants.get_mut(&id).ok_or(EscrowError::Binding)?;
        if grant.revision != expected {
            return Err(EscrowError::Version);
        }
        let key = (operation, step);
        let maximum = match grant.claims.get(&key) {
            Some(ClaimState::Pending(maximum)) => *maximum,
            Some(ClaimState::Uncertain(maximum)) if actual.is_some() => *maximum,
            _ => return Err(EscrowError::Duplicate),
        };
        let revision = grant.revision.checked_add(1).ok_or(EscrowError::Limit)?;
        let state = if let Some(actual) = actual {
            maximum.debit(actual)?;
            if grant
                .body_commitments
                .get(&key)
                .is_some_and(|body| actual.physical_bytes < body.length)
            {
                return Err(EscrowError::Binding);
            }
            ClaimState::Materialized { maximum, actual }
        } else {
            ClaimState::Uncertain(maximum)
        };
        grant.claims.insert(key, state);
        grant.revision = revision;
        // No remaining allowance or aggregate charge is ever refunded here.
        Ok(())
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Keep the caller’s ledger evidence and quota limits explicit"
    )]
    pub(crate) fn prepare_claim(
        &self,
        grant_id: [u8; 32],
        owner_epoch: u64,
        scope: &EditJournalScope,
        operation: [u8; 32],
        step: u32,
        target: [u8; 32],
        maximum: Charge,
    ) -> Result<EscrowRecord, EscrowError> {
        if self.failed {
            return Err(EscrowError::Invalid);
        }
        let grant = self.grants.get(&grant_id).ok_or(EscrowError::Binding)?;
        if owner_epoch == 0
            || owner_epoch != grant.grant.owner_epoch
            || scope != &grant.grant.scope
            || operation == [0; 32]
            || maximum.physical_bytes == 0
            || maximum.entries == 0
        {
            return Err(EscrowError::Binding);
        }
        if grant.claims.contains_key(&(operation, step)) {
            return Err(EscrowError::Duplicate);
        }
        grant.remaining.debit(maximum)?;
        grant
            .target_remaining
            .get(&target)
            .ok_or(EscrowError::Binding)?
            .debit(maximum)?;
        Ok(EscrowRecord {
            version: VERSION,
            event: Event::Claim {
                claim: Claim {
                    grant: grant_id,
                    expected_revision: grant.revision,
                    operation,
                    step,
                    target,
                    owner_epoch,
                    maximum,
                    body: None,
                },
            },
        })
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Keep the caller’s ledger evidence and quota limits explicit"
    )]
    pub(super) fn prepare_body_claim(
        &self,
        grant_id: [u8; 32],
        owner_epoch: u64,
        scope: &EditJournalScope,
        operation: [u8; 32],
        step: u32,
        target: [u8; 32],
        maximum: Charge,
        body: BodyAppendCommitment,
    ) -> Result<EscrowRecord, EscrowError> {
        body.validate(self.max_bytes)?;
        if body.volume_serial != self.store.state_volume_serial
            || body.length > maximum.physical_bytes
        {
            return Err(EscrowError::Binding);
        }
        let mut record = self.prepare_claim(
            grant_id,
            owner_epoch,
            scope,
            operation,
            step,
            target,
            maximum,
        )?;
        let Event::Claim { claim } = &mut record.event else {
            return Err(EscrowError::Invalid);
        };
        claim.body = Some(body);
        Ok(record)
    }

    /// Total conservative grant liabilities, including spent, pending,
    /// uncertain and unspent allowances. There is deliberately no refund API.
    pub(crate) fn charged(&self) -> Result<Charge, EscrowError> {
        if self.failed {
            return Err(EscrowError::Invalid);
        }
        Ok(self.charged)
    }

    /// This only prepares metadata; caller must durably commit it and replay
    /// that authenticated commit. It returns no external-effect capability.
    pub(crate) fn prepare_uncertain(
        &self,
        id: [u8; 32],
        operation: [u8; 32],
        step: u32,
    ) -> Result<EscrowRecord, EscrowError> {
        self.prepare_finish(id, operation, step, None)
    }

    pub(crate) fn prepare_materialized(
        &self,
        id: [u8; 32],
        operation: [u8; 32],
        step: u32,
        actual: Charge,
    ) -> Result<EscrowRecord, EscrowError> {
        self.prepare_finish(id, operation, step, Some(actual))
    }

    fn prepare_finish(
        &self,
        id: [u8; 32],
        operation: [u8; 32],
        step: u32,
        actual: Option<Charge>,
    ) -> Result<EscrowRecord, EscrowError> {
        if self.failed {
            return Err(EscrowError::Invalid);
        }
        let grant = self.grants.get(&id).ok_or(EscrowError::Binding)?;
        let maximum = match grant.claims.get(&(operation, step)) {
            Some(ClaimState::Pending(maximum)) => *maximum,
            Some(ClaimState::Uncertain(maximum)) if actual.is_some() => *maximum,
            _ => return Err(EscrowError::Duplicate),
        };
        let event = if let Some(actual) = actual {
            maximum.debit(actual)?;
            Event::Materialized {
                grant: id,
                expected_revision: grant.revision,
                operation,
                step,
                actual,
            }
        } else {
            Event::Uncertain {
                grant: id,
                expected_revision: grant.revision,
                operation,
                step,
            }
        };
        Ok(EscrowRecord {
            version: VERSION,
            event,
        })
    }
}

fn validate_scope(scope: &EditJournalScope) -> Result<(), EscrowError> {
    for value in [
        &scope.profile_id,
        &scope.server_origin,
        &scope.account_subject,
        &scope.space_id,
        &scope.root_resource_id,
    ] {
        if value.is_empty() || value.len() > 4096 || value.chars().any(char::is_control) {
            return Err(EscrowError::Binding);
        }
    }
    if scope.root_file_index == 0
        || raiun_opencloud::validate_captured_server_origin(&scope.server_origin).is_err()
    {
        return Err(EscrowError::Binding);
    }
    Ok(())
}

/// A one-use append capability. NOT Clone/Deserialize and no public or
/// crate-visible constructor. Its private minting bridge is not activated.
#[must_use]
pub(crate) struct PrechargedAppend {
    native_file_identity: PinnedFileIdentity,
    expected_offset: u64,
    physical_bytes: u64,
    entry_charge: usize,
    expected_head_digest: [u8; 32],
    frame_digest: [u8; 32],
}

/// Exact authenticated durable metadata-claim reference. Copies are reference
/// metadata only, never another spend capability. Only the complete committed
/// claim bridge may construct one; parsing caller fields is not proof.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct BodyClaimReference {
    kind: BodyClaimKind,
    live_owner_nonce: [u8; 32],
    context: JournalContext,
    claim_head: JournalHead,
    grant_id: [u8; 32],
    operation_id: [u8; 32],
    step: u32,
    owner_epoch: u64,
    target_id: [u8; 32],
    body_native_file: PinnedFileIdentity,
    offset: u64,
    length: u64,
    sha256: [u8; 32],
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum BodyClaimKind {
    Upload,
    Migration,
}

impl BodyClaimReference {
    pub(super) fn kind(&self) -> BodyClaimKind {
        self.kind
    }
    pub(super) fn live_owner_nonce(&self) -> [u8; 32] {
        self.live_owner_nonce
    }
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn claim_head(&self) -> JournalHead {
        self.claim_head
    }
    pub(super) fn grant_id(&self) -> [u8; 32] {
        self.grant_id
    }
    pub(super) fn operation_id(&self) -> [u8; 32] {
        self.operation_id
    }
    pub(super) fn step(&self) -> u32 {
        self.step
    }
    pub(super) fn owner_epoch(&self) -> u64 {
        self.owner_epoch
    }
    pub(super) fn target_id(&self) -> [u8; 32] {
        self.target_id
    }
    pub(super) fn body_native_file(&self) -> PinnedFileIdentity {
        self.body_native_file
    }
    pub(super) fn offset(&self) -> u64 {
        self.offset
    }
    pub(super) fn length(&self) -> u64 {
        self.length
    }
    pub(super) fn sha256(&self) -> [u8; 32] {
        self.sha256
    }
}

/// Single whole-ciphertext-extent append capability. No Clone/Deserialize or
/// scalar constructor. Native owner consumes this before any I/O, then checks
/// observed exact ciphertext length/SHA/EOF in bounded chunks before publish.
#[must_use]
pub(super) struct PrechargedBodyAppend {
    reference: BodyClaimReference,
}

impl PrechargedBodyAppend {
    pub(super) fn consume(
        self,
        native_file: PinnedFileIdentity,
        offset: u64,
        length: u64,
        sha256: [u8; 32],
        reference: &BodyClaimReference,
    ) -> Result<(), EscrowError> {
        if self.reference != *reference
            || native_file != self.reference.body_native_file
            || native_file.file_index == 0
            || offset != self.reference.offset
            || length != self.reference.length
            || length == 0
            || offset.checked_add(length).is_none()
            || sha256 != self.reference.sha256
            || sha256 == [0; 32]
        {
            return Err(EscrowError::Binding);
        }
        Ok(())
    }
}

/// One exact, precharged head-witness write. Only a retained fresh capacity
/// lease can issue this token. A sink must consume it before any registry
/// destination/temporary write; mismatch/drop never returns allowance.
#[must_use]
pub struct PrechargedWitness {
    context: JournalContext,
    expected: Option<[u8; 84]>,
    next: [u8; 84],
    maximum_destination_bytes: u64,
    maximum_temporary_bytes: u64,
    entry_charge: usize,
}

impl PrechargedWitness {
    pub fn consume(
        self,
        context: &JournalContext,
        expected: Option<&[u8; 84]>,
        next: &[u8; 84],
        actual_destination_bytes: u64,
        temp_bytes: u64,
        entry_charge: usize,
    ) -> Result<(), EscrowError> {
        if *context != self.context
            || expected.copied() != self.expected
            || *next != self.next
            || actual_destination_bytes == 0
            || actual_destination_bytes > self.maximum_destination_bytes
            || temp_bytes == 0
            || temp_bytes > self.maximum_temporary_bytes
            || entry_charge != self.entry_charge
        {
            return Err(EscrowError::Binding);
        }
        Ok(())
    }
}

impl PrechargedAppend {
    pub(crate) fn consume(
        self,
        native_file_identity: PinnedFileIdentity,
        expected_offset: u64,
        physical_bytes: u64,
        entry_charge: usize,
        expected_head_digest: [u8; 32],
        frame_digest: [u8; 32],
    ) -> Result<(), EscrowError> {
        if self.native_file_identity != native_file_identity
            || self.expected_offset != expected_offset
            || self.physical_bytes != physical_bytes
            || self.entry_charge != entry_charge
            || self.expected_head_digest != expected_head_digest
            || self.frame_digest != frame_digest
        {
            return Err(EscrowError::Binding);
        }
        Ok(())
    }
}

// Integration seam, intentionally inaccessible from aggregate metadata:
// RecoveryAdmission must retain its fresh original quota lease, complete
// current usage+unknown/liability observation and Agent2's fresh native pack
// usage proof until the durable Grant frame/head witness has been verified.
// Only then may it construct this live grant. Replay cannot construct it.
struct DurablyCommittedGrant {
    native_file_identity: PinnedFileIdentity,
    owner_epoch: u64,
    remaining: Charge,
    _capacity_and_head_proof: VerifiedCapacityAndHead,
}

pub(super) struct VerifiedCapacityAndHead {
    // Header bootstrap proof only, not an activated batch grant or upload
    // authority. The original admitted quota lock remains owned by this proof.
    _lease: RecoveryAdmissionLease,
    _context: JournalContext,
    _head: JournalHead,
    bodies: OwnedExclusiveLedgerFile,
    bootstrap_remaining: Charge,
}

impl VerifiedCapacityAndHead {
    /// The permanent slot liability is implicit in the witnessed format-3
    /// bootstrap header. It must also be included by the restart accounting
    /// fold; neither a parsed head nor aggregate counters can restore a slot.
    pub(super) fn into_slot_bodies_and_lease(
        mut self,
        usage: &mut VerifiedPackUsage<'_>,
    ) -> Result<
        (
            PrepaidWitnessSlot,
            OwnedExclusiveLedgerFile,
            BootstrapAppendBudget,
            RecoveryAdmissionLease,
        ),
        StoreError,
    > {
        self._lease.verify()?;
        usage.reverify()?;
        let bootstrap = usage.bootstrap_descriptor()?;
        if usage.context() != self._context
            || usage.head() != self._head
            || self.bodies.checked_len().map_err(|_| StoreError::Io)? != 0
            || bootstrap.original_state() != self._lease.state().identity()
            || bootstrap.bodies_native_identity() != self.bodies.identity()
            || bootstrap.bootstrap_bytes() != BOOTSTRAP_BYTES
            || bootstrap.bootstrap_entries() != BOOTSTRAP_ENTRIES
            || bootstrap.witness_bytes() != WITNESS_BYTES
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let state = Arc::clone(self._lease.state());
        self._lease.verify()?;
        // Transfer the SAME original OS quota lease after all current
        // bootstrap proofs pass. The slot's highwater is never refunded.
        let bootstrap = BootstrapAppendBudget {
            state: Arc::clone(&state),
            context: self._context,
            initial_head: self._head,
            remaining: self.bootstrap_remaining,
            used: false,
        };
        Ok((
            PrepaidWitnessSlot {
                state,
                context: self._context,
                confirmed: self._head,
                issued: None,
                held: false,
            },
            self.bodies,
            bootstrap,
            self._lease,
        ))
    }

    /// Header-only foundation convenience. The migration driver uses the
    /// retained four-tuple above and reruns full inventory under that lock.
    pub(super) fn into_slot_and_bodies(
        self,
        usage: &mut VerifiedPackUsage<'_>,
    ) -> Result<
        (
            PrepaidWitnessSlot,
            OwnedExclusiveLedgerFile,
            BootstrapAppendBudget,
        ),
        StoreError,
    > {
        let (slot, bodies, bootstrap, lease) = self.into_slot_bodies_and_lease(usage)?;
        drop(lease);
        Ok((slot, bodies, bootstrap))
    }
}

/// The still-prepaid initial metadata margin survives header confirmation.
/// No refund or scalar constructor. Its first-grant append issuer must also
/// consume the fresh typed source-plan/capacity proof; until that bridge is
/// supplied this object cannot mint an arbitrary declared grant.
pub(super) struct BootstrapAppendBudget {
    state: Arc<crate::recovery_state::RecoveryStateRoot>,
    context: JournalContext,
    initial_head: JournalHead,
    remaining: Charge,
    used: bool,
}

/// Tight fixed-batch bound derived only from an actual native-observed plan.
/// A64-row group must fit the existing frame cap or refuse; no silent split
/// may create extra frames outside this precharged maximum.
pub(super) fn migration_capacity(plan: &ObservedMigrationPlan) -> Result<Charge, StoreError> {
    let policy = plan.policy();
    policy.validate()?;
    let frames = plan
        .source_entries()
        .checked_add(63)
        .ok_or(StoreError::Quota)?
        / 64;
    let frames = frames.checked_add(8).ok_or(StoreError::Quota)?;
    let physical_bytes = u64::try_from(frames)
        .ok()
        .and_then(|n| n.checked_mul(OwnedExclusiveLedgerFile::MAX_IO_BYTES as u64))
        .and_then(|n| n.checked_add(plan.source_bytes()))
        .ok_or(StoreError::Quota)?;
    let entries = plan
        .source_entries()
        .checked_add(8)
        .ok_or(StoreError::Quota)?;
    if physical_bytes > policy.max_state_bytes || entries > policy.max_entries {
        return Err(StoreError::Quota);
    }
    Ok(Charge {
        physical_bytes,
        reservation_bytes: 0,
        entries,
    })
}

/// Not yet durable and never effect authority. It owns the actual fresh quota
/// lease and native plan until its EXACT initial Grant frame is witnessed.
pub(super) struct PlannedMigrationGrant {
    capacity: FreshPackCapacity,
    plan: Arc<ObservedMigrationPlan>,
    bootstrap: BootstrapAppendBudget,
    grant: MigrationGrant,
    body_identity: PinnedFileIdentity,
    envelope: Zeroizing<Vec<u8>>,
    key: [u8; 32],
}

pub(super) struct AwaitingMigrationGrant {
    capacity: FreshPackCapacity,
    plan: Arc<ObservedMigrationPlan>,
    grant: MigrationGrant,
    body_identity: PinnedFileIdentity,
    expected_head: JournalHead,
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum MigrationPhase {
    Claim,
    Body,
    Entries,
    Materialized,
    Complete,
}

enum MigrationStep {
    Claim(MigrationClaim),
    Entries(usize),
    Materialized,
    ImportSeal,
}
struct MigrationPending {
    head: JournalHead,
    step: MigrationStep,
}

/// One owner and ONE shared decreasing budget, retained through the complete
/// migration. Replay can never construct this live object or its body permit.
pub(super) struct ActivatedMigrationGrant {
    capacity: FreshPackCapacity,
    plan: Arc<ObservedMigrationPlan>,
    grant: MigrationGrant,
    body_identity: PinnedFileIdentity,
    current_head: JournalHead,
    remaining: Charge,
    phase: MigrationPhase,
    pending: Option<MigrationPending>,
    body_reference: Option<BodyClaimReference>,
    next_entry: usize,
    held: bool,
}

/// Exact sealed migration completion, not a raw Boolean/head activation.
/// The actual original quota lease remains inside this opaque token through
/// the parent's protected Registry Live CAS+fresh authenticated readback.
pub(super) struct SealedImportReady {
    capacity: FreshPackCapacity,
    plan: Arc<ObservedMigrationPlan>,
    context: JournalContext,
    head: JournalHead,
    body_identity: PinnedFileIdentity,
    body_bytes: u64,
    held: bool,
}

impl SealedImportReady {
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn head(&self) -> JournalHead {
        self.head
    }
    pub(super) fn source_commitment(&self) -> [u8; 32] {
        self.plan.source_commitment()
    }
    pub(super) fn plan_nonce(&self) -> [u8; 32] {
        self.plan.nonce()
    }
    pub(super) fn live_owner_nonce(&self) -> [u8; 32] {
        self.capacity.live_owner_nonce()
    }
    pub(super) fn body_identity(&self) -> PinnedFileIdentity {
        self.body_identity
    }
    pub(super) fn body_bytes(&self) -> u64 {
        self.body_bytes
    }
    pub(super) fn reverify(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<(), StoreError> {
        let result = (|| {
            if self.held {
                return Err(StoreError::IncompleteEvidence);
            }
            self.capacity.verify_retained()?;
            usage.reverify()?;
            if usage.context() != self.context
                || usage.head() != self.head
                || usage.live_owner_nonce() != self.capacity.live_owner_nonce()
                || bodies.context() != self.context
                || bodies.identity() != self.body_identity
                || bodies.live_owner_nonce() != self.capacity.live_owner_nonce()
                || bodies.checked_length()? != self.body_bytes
            {
                return Err(StoreError::IncompleteEvidence);
            }
            self.capacity.verify_retained()
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    /// Final BORROWED post-promotion check. This never consumes the capsule on
    /// error: its actual quota lease remains retained for the held failure.
    /// Driver drops/takes this capsule only after trusted Registry Live CAS,
    /// exact authenticated readback and this fresh postproof all succeed.
    pub(super) fn finish_activation(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<(), StoreError> {
        let result = (|| {
            self.reverify(usage, bodies)?;
            let bootstrap = usage.bootstrap_descriptor()?;
            if bootstrap.original_state() != self.context.original_state()
                || bootstrap.bodies_native_identity() != self.body_identity
                || bootstrap.planned_source_commitment() != self.plan.source_commitment()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            self.capacity.verify_retained()
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }
}

impl PlannedMigrationGrant {
    pub(super) fn new(
        mut capacity: FreshPackCapacity,
        plan: Arc<ObservedMigrationPlan>,
        bootstrap: BootstrapAppendBudget,
        accounting: &mut CompleteTypedAccounting,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<Self, StoreError> {
        capacity.reverify(accounting, usage, bodies)?;
        capacity.require_pre_admitted_migration(&plan)?;
        plan.verify_native_sources()?;
        let a = capacity.policy();
        let b = plan.policy();
        if (
            a.max_content_bytes,
            a.max_state_bytes,
            a.max_entries,
            a.max_metadata_bytes_per_scan,
        ) != (
            b.max_content_bytes,
            b.max_state_bytes,
            b.max_entries,
            b.max_metadata_bytes_per_scan,
        ) || capacity.reserved() != migration_capacity(&plan)?
            || capacity.context() != plan.context()
            || bootstrap.context != plan.context()
            || bootstrap.initial_head != capacity.head()
            || bootstrap.used
            || capacity.head().sequence() != 0
            || bootstrap.state.identity() != plan.original_state()
            || bodies.checked_length()? != 0
            || usage.bootstrap_descriptor()?.planned_source_commitment() != plan.source_commitment()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let mut id = [0; 32];
        getrandom::fill(&mut id).map_err(|_| StoreError::Io)?;
        let mut epoch = [0; 8];
        getrandom::fill(&mut epoch).map_err(|_| StoreError::Io)?;
        let owner_epoch = u64::from_le_bytes(epoch);
        if id == [0; 32] || owner_epoch == 0 {
            return Err(StoreError::Io);
        }
        let original = plan.original_state();
        let grant = MigrationGrant {
            id,
            store: StoreBinding {
                state_volume_serial: original.volume_serial,
                state_file_index: original.file_index,
                store_id: capacity.head().store_id(),
            },
            owner_epoch,
            planned_source: plan.source_commitment(),
            source_entries: plan.source_entries(),
            source_bytes: plan.source_bytes(),
            maximum: capacity.reserved(),
        };
        let record = EscrowRecord {
            version: VERSION,
            event: Event::MigrationGrant {
                grant: grant.clone(),
            },
        };
        let (key, envelope) = escrow_envelope(&record)?;
        capacity.reverify(accounting, usage, bodies)?;
        Ok(Self {
            capacity,
            plan,
            bootstrap,
            grant,
            body_identity: bodies.identity(),
            envelope,
            key,
        })
    }

    pub(super) fn prepare(
        mut self,
        journal: &mut RecoveryJournal,
        accounting: &mut CompleteTypedAccounting,
        bodies: &mut BodyPack,
        read_budget: &mut u64,
    ) -> Result<(PreparedMutation, PrechargedAppend, AwaitingMigrationGrant), StoreError> {
        {
            let mut usage = journal.verified_pack_usage(read_budget)?;
            self.capacity.reverify(accounting, &mut usage, bodies)?;
            self.plan.verify_native_sources()?;
        }
        self.bootstrap
            .state
            .verify_path()
            .map_err(|_| StoreError::Io)?;
        if self.bootstrap.used {
            return Err(StoreError::IncompleteEvidence);
        }
        self.bootstrap.used = true;
        let prepared = journal.prepare_insert(self.key, &self.envelope, read_budget)?;
        if !prepared.is_single_insert(self.key, &self.envelope) {
            return Err(StoreError::IncompleteEvidence);
        }
        let requirement = prepared.requirement();
        let next = next_head(self.bootstrap.initial_head, requirement)?;
        self.bootstrap.remaining = self
            .bootstrap
            .remaining
            .debit(Charge {
                physical_bytes: requirement.physical_bytes(),
                reservation_bytes: 0,
                entries: requirement.entry_charge(),
            })
            .map_err(|_| StoreError::Quota)?;
        self.capacity.verify_retained()?;
        let permit = append_permit(requirement);
        Ok((
            prepared,
            permit,
            AwaitingMigrationGrant {
                capacity: self.capacity,
                plan: self.plan,
                grant: self.grant,
                body_identity: self.body_identity,
                expected_head: next,
            },
        ))
    }
}

impl AwaitingMigrationGrant {
    pub(super) fn confirm(
        mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<ActivatedMigrationGrant, StoreError> {
        self.capacity.verify_retained()?;
        usage.reverify()?;
        if usage.context() != self.plan.context()
            || usage.head() != self.expected_head
            || usage.live_owner_nonce() != self.capacity.live_owner_nonce()
            || bodies.context() != self.plan.context()
            || bodies.identity() != self.body_identity
            || bodies.live_owner_nonce() != self.capacity.live_owner_nonce()
            || bodies.checked_length()? != 0
            || usage.bootstrap_descriptor()?.planned_source_commitment()
                != self.plan.source_commitment()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(ActivatedMigrationGrant {
            capacity: self.capacity,
            plan: self.plan,
            remaining: self.grant.maximum,
            grant: self.grant,
            body_identity: self.body_identity,
            current_head: self.expected_head,
            phase: MigrationPhase::Claim,
            pending: None,
            body_reference: None,
            next_entry: 0,
            held: false,
        })
    }
}

impl ActivatedMigrationGrant {
    pub(super) fn entries_remaining(&self) -> usize {
        self.plan.source_entries().saturating_sub(self.next_entry)
    }
    pub(super) fn is_materialized(&self) -> bool {
        !self.held && self.pending.is_none() && self.phase == MigrationPhase::Materialized
    }
    pub(super) fn hold(&mut self) {
        self.held = true;
    }

    fn verify_at(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        head: JournalHead,
        body_length: u64,
    ) -> Result<(), StoreError> {
        if self.held {
            return Err(StoreError::IncompleteEvidence);
        }
        self.capacity.verify_retained()?;
        usage.reverify()?;
        let bootstrap = usage.bootstrap_descriptor()?;
        if usage.context() != self.plan.context()
            || usage.head() != head
            || bodies.context() != self.plan.context()
            || usage.live_owner_nonce() != self.capacity.live_owner_nonce()
            || bodies.identity() != self.body_identity
            || bodies.live_owner_nonce() != self.capacity.live_owner_nonce()
            || bodies.checked_length()? != body_length
            || bootstrap.bodies_native_identity() != self.body_identity
            || bootstrap.planned_source_commitment() != self.plan.source_commitment()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        self.capacity.verify_retained()
    }

    fn spend_frame(
        &mut self,
        prepared: &PreparedMutation,
    ) -> Result<(PrechargedAppend, JournalHead), StoreError> {
        let requirement = prepared.requirement();
        let head = next_head(self.current_head, requirement)?;
        self.remaining = self
            .remaining
            .debit(Charge {
                physical_bytes: requirement.physical_bytes(),
                reservation_bytes: 0,
                entries: requirement.entry_charge(),
            })
            .map_err(|_| StoreError::Quota)?;
        self.capacity.verify_retained()?;
        Ok((append_permit(requirement), head))
    }

    pub(super) fn prepare_claim(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        read_budget: &mut u64,
    ) -> Result<(PreparedMutation, PrechargedAppend), StoreError> {
        let result = (|| {
            if self.held || self.phase != MigrationPhase::Claim || self.pending.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            {
                let mut usage = journal.verified_pack_usage(read_budget)?;
                self.verify_at(&mut usage, bodies, self.current_head, 0)?;
            }
            let body = if self.plan.source_bytes() == 0 {
                None
            } else {
                Some(
                    BodyAppendCommitment::describe(
                        self.body_identity,
                        0,
                        self.plan.source_bytes(),
                        self.plan.concatenation_sha256(),
                        self.plan.policy(),
                    )
                    .map_err(|_| StoreError::Invalid)?,
                )
            };
            let mut operation = [0; 32];
            getrandom::fill(&mut operation).map_err(|_| StoreError::Io)?;
            if operation == [0; 32] {
                return Err(StoreError::Io);
            }
            let claim = MigrationClaim {
                grant: self.grant.id,
                expected_revision: 0,
                operation,
                owner_epoch: self.grant.owner_epoch,
                planned_source: self.plan.source_commitment(),
                maximum: self.grant.maximum,
                body,
            };
            let (key, envelope) = escrow_envelope(&EscrowRecord {
                version: VERSION,
                event: Event::MigrationClaim {
                    claim: claim.clone(),
                },
            })?;
            let prepared = journal.prepare_insert(key, &envelope, read_budget)?;
            if !prepared.is_single_insert(key, &envelope) {
                return Err(StoreError::IncompleteEvidence);
            }
            let (permit, head) = self.spend_frame(&prepared)?;
            self.pending = Some(MigrationPending {
                head,
                step: MigrationStep::Claim(claim),
            });
            Ok((prepared, permit))
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    /// Only this live, newly prepared and now witnessed claim can issue one
    /// body permit. A replayed Pending record cannot construct this owner.
    pub(super) fn confirm_claim(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<Option<(BodyClaimReference, PrechargedBodyAppend)>, StoreError> {
        let result = (|| {
            let pending = self
                .pending
                .as_ref()
                .ok_or(StoreError::IncompleteEvidence)?;
            if self.phase != MigrationPhase::Claim
                || !matches!(pending.step, MigrationStep::Claim(_))
            {
                return Err(StoreError::IncompleteEvidence);
            }
            let head = pending.head;
            self.verify_at(usage, bodies, head, 0)?;
            let pending = self.pending.take().ok_or(StoreError::IncompleteEvidence)?;
            let MigrationStep::Claim(claim) = pending.step else {
                return Err(StoreError::IncompleteEvidence);
            };
            self.current_head = head;
            let Some(body) = claim.body else {
                if self.plan.source_bytes() != 0
                    || self.plan.concatenation_sha256() != <[u8; 32]>::from(Sha256::digest([]))
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                self.phase = MigrationPhase::Entries;
                return Ok(None);
            };
            self.remaining = self
                .remaining
                .debit(Charge {
                    physical_bytes: body.length,
                    reservation_bytes: 0,
                    entries: 0,
                })
                .map_err(|_| StoreError::Quota)?;
            let reference = BodyClaimReference {
                kind: BodyClaimKind::Migration,
                live_owner_nonce: self.capacity.live_owner_nonce(),
                context: self.plan.context(),
                claim_head: head,
                grant_id: self.grant.id,
                operation_id: claim.operation,
                step: 0,
                owner_epoch: self.grant.owner_epoch,
                target_id: self.plan.source_commitment(),
                body_native_file: self.body_identity,
                offset: body.offset,
                length: body.length,
                sha256: body.sha256,
            };
            let permit = PrechargedBodyAppend {
                reference: reference.clone(),
            };
            self.body_reference = Some(reference.clone());
            self.phase = MigrationPhase::Body;
            Ok(Some((reference, permit)))
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    /// Native-success token is consumed; a deserialized extent or caller
    /// Boolean cannot unlock Entry publication after a partial/failed copy.
    pub(super) fn complete_body(
        &mut self,
        completed: CompletedBodyAppend,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<(), StoreError> {
        let result = (|| {
            if self.held
                || self.phase != MigrationPhase::Body
                || self.pending.is_some()
                || completed.context() != self.plan.context()
                || self.body_reference.as_ref() != Some(completed.reference())
            {
                return Err(StoreError::IncompleteEvidence);
            }
            let extent = completed.extent();
            if extent.native_identity() != self.body_identity
                || extent.offset() != 0
                || extent.length() != self.plan.source_bytes()
                || extent.ciphertext_sha256() != self.plan.concatenation_sha256()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            self.verify_at(usage, bodies, self.current_head, self.plan.source_bytes())?;
            let _ = completed.into_extent();
            self.phase = MigrationPhase::Entries;
            Ok(())
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    /// Each frame is EXACTLY the next observed source range, up to64 rows.
    /// No extra grant, unobserved entry, smaller silent group or retry path.
    pub(super) fn prepare_entries(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        read_budget: &mut u64,
    ) -> Result<(PreparedMutation, PrechargedAppend), StoreError> {
        let result = (|| {
            if self.held
                || self.phase != MigrationPhase::Entries
                || self.pending.is_some()
                || self.next_entry >= self.plan.source_entries()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            {
                let mut usage = journal.verified_pack_usage(read_budget)?;
                self.verify_at(
                    &mut usage,
                    bodies,
                    self.current_head,
                    self.plan.source_bytes(),
                )?;
            }
            let count = (self.plan.source_entries() - self.next_entry).min(64);
            let entries =
                self.plan
                    .entries_for_body_range(self.body_identity, self.next_entry, count)?;
            if entries.len() != count {
                return Err(StoreError::IncompleteEvidence);
            }
            let rows = entries
                .iter()
                .map(|entry| Ok((entry.path().key()?, entry.encode()?)))
                .collect::<Result<Vec<_>, StoreError>>()?;
            let bindings = rows
                .iter()
                .map(|(key, payload)| (*key, payload.as_slice()))
                .collect::<Vec<_>>();
            let mutations = bindings
                .iter()
                .map(|(key, payload)| JournalMutation::insert(*key, payload))
                .collect::<Vec<_>>();
            let prepared = journal.prepare_batch(&mutations, read_budget)?;
            if !prepared.matches_inserts(&bindings) {
                return Err(StoreError::IncompleteEvidence);
            }
            let (permit, head) = self.spend_frame(&prepared)?;
            self.pending = Some(MigrationPending {
                head,
                step: MigrationStep::Entries(
                    self.next_entry
                        .checked_add(count)
                        .ok_or(StoreError::Quota)?,
                ),
            });
            Ok((prepared, permit))
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    pub(super) fn confirm_entries(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<(), StoreError> {
        let result = (|| {
            let pending = self
                .pending
                .as_ref()
                .ok_or(StoreError::IncompleteEvidence)?;
            let MigrationStep::Entries(next) = pending.step else {
                return Err(StoreError::IncompleteEvidence);
            };
            let head = pending.head;
            if self.phase != MigrationPhase::Entries {
                return Err(StoreError::IncompleteEvidence);
            }
            self.verify_at(usage, bodies, head, self.plan.source_bytes())?;
            self.next_entry = next;
            self.current_head = head;
            self.pending = None;
            Ok(())
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    /// Data-copy completion FIRST, without an ImportVerified or Live seal.
    /// The parent's complete ALL-scope semantic validation follows this head.
    pub(super) fn prepare_materialized(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        read_budget: &mut u64,
    ) -> Result<(PreparedMutation, PrechargedAppend), StoreError> {
        let result = (|| {
            if self.held
                || self.phase != MigrationPhase::Entries
                || self.pending.is_some()
                || self.next_entry != self.plan.source_entries()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            {
                let mut usage = journal.verified_pack_usage(read_budget)?;
                self.verify_at(
                    &mut usage,
                    bodies,
                    self.current_head,
                    self.plan.source_bytes(),
                )?;
            }
            self.plan.verify_native_sources()?;
            let actual = Charge {
                physical_bytes: self.plan.source_bytes(),
                reservation_bytes: 0,
                entries: self.plan.source_entries(),
            };
            let (key, envelope) = escrow_envelope(&EscrowRecord {
                version: VERSION,
                event: Event::MigrationMaterialized {
                    grant: self.grant.id,
                    expected_revision: 1,
                    actual,
                },
            })?;
            let prepared = journal.prepare_insert(key, &envelope, read_budget)?;
            if !prepared.is_single_insert(key, &envelope) {
                return Err(StoreError::IncompleteEvidence);
            }
            let (permit, head) = self.spend_frame(&prepared)?;
            self.pending = Some(MigrationPending {
                head,
                step: MigrationStep::Materialized,
            });
            Ok((prepared, permit))
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    pub(super) fn confirm_materialized(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<(), StoreError> {
        let result = (|| {
            let pending = self
                .pending
                .as_ref()
                .ok_or(StoreError::IncompleteEvidence)?;
            if self.phase != MigrationPhase::Entries
                || !matches!(pending.step, MigrationStep::Materialized)
            {
                return Err(StoreError::IncompleteEvidence);
            }
            let head = pending.head;
            self.verify_at(usage, bodies, head, self.plan.source_bytes())?;
            self.current_head = head;
            self.pending = None;
            self.phase = MigrationPhase::Materialized;
            Ok(())
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    /// Seal authority requires the ACTUAL original all-scope decoder proof,
    /// after data materialization. Encoding an import payload is not authority.
    pub(super) fn prepare_import_seal(
        &mut self,
        semantics: VerifiedImportSemantics,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        read_budget: &mut u64,
    ) -> Result<(PreparedMutation, PrechargedAppend), StoreError> {
        let result = (|| {
            if self.held
                || self.phase != MigrationPhase::Materialized
                || self.pending.is_some()
                || semantics.context() != self.plan.context()
                || semantics.head() != self.current_head
                || semantics.source_commitment() != self.plan.source_commitment()
                || semantics.body_identity() != self.body_identity
                || semantics.body_bytes() != self.plan.source_bytes()
                || semantics.plan_nonce() != self.plan.nonce()
                || semantics.live_owner_nonce() != self.capacity.live_owner_nonce()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            {
                let mut usage = journal.verified_pack_usage(read_budget)?;
                self.verify_at(
                    &mut usage,
                    bodies,
                    self.current_head,
                    self.plan.source_bytes(),
                )?;
            }
            self.plan.verify_native_sources()?;
            let envelope = crate::recovery_packed_owner::migration_import_payload(
                &self.plan,
                self.body_identity,
            )?;
            let key = crate::recovery_pack_records::import_key();
            let prepared = journal.prepare_insert(key, &envelope, read_budget)?;
            if !prepared.is_single_insert(key, &envelope) {
                return Err(StoreError::IncompleteEvidence);
            }
            let (permit, head) = self.spend_frame(&prepared)?;
            self.pending = Some(MigrationPending {
                head,
                step: MigrationStep::ImportSeal,
            });
            Ok((prepared, permit))
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    pub(super) fn confirm_import_seal(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<(), StoreError> {
        let result = (|| {
            let pending = self
                .pending
                .as_ref()
                .ok_or(StoreError::IncompleteEvidence)?;
            if self.phase != MigrationPhase::Materialized
                || !matches!(pending.step, MigrationStep::ImportSeal)
            {
                return Err(StoreError::IncompleteEvidence);
            }
            let head = pending.head;
            self.verify_at(usage, bodies, head, self.plan.source_bytes())?;
            self.current_head = head;
            self.pending = None;
            self.phase = MigrationPhase::Complete;
            Ok(())
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    /// Resource completion only. Native/runtime Live conversion still needs
    /// its separately bound full-accounting/activation proof and root guards.
    /// Keep this owner alive until the parent's cutover is complete: its
    /// FreshPackCapacity still owns the original migration quota lease.
    pub(super) fn is_complete(&self) -> bool {
        !self.held && self.pending.is_none() && self.phase == MigrationPhase::Complete
    }

    pub(super) fn sealed_import_ready(
        mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<SealedImportReady, StoreError> {
        if !self.is_complete() {
            return Err(StoreError::IncompleteEvidence);
        }
        self.verify_at(usage, bodies, self.current_head, self.plan.source_bytes())?;
        self.plan.verify_native_sources()?;
        let mut ready = SealedImportReady {
            context: self.plan.context(),
            head: self.current_head,
            body_identity: self.body_identity,
            body_bytes: self.plan.source_bytes(),
            plan: self.plan,
            capacity: self.capacity,
            held: false,
        };
        ready.reverify(usage, bodies)?;
        Ok(ready)
    }
}

fn escrow_envelope(record: &EscrowRecord) -> Result<([u8; 32], Zeroizing<Vec<u8>>), StoreError> {
    let payload = Zeroizing::new(record.encode().map_err(|_| StoreError::CorruptEvidence)?);
    let key = crate::recovery_pack_records::escrow_key(&payload);
    let envelope = crate::recovery_pack_records::encode(
        crate::recovery_pack_records::RecordKind::Escrow,
        &payload,
    )?;
    Ok((key, envelope))
}

fn next_head(
    previous: JournalHead,
    requirement: crate::recovery_journal::AppendRequirement,
) -> Result<JournalHead, StoreError> {
    if requirement.native_file() != previous.native_file()
        || requirement.expected_offset() != previous.length()
        || requirement.expected_head_digest() != previous.digest()
        || requirement.physical_bytes() == 0
        || requirement.physical_bytes() > OwnedExclusiveLedgerFile::MAX_IO_BYTES as u64
        || requirement.entry_charge() == 0
        || requirement.entry_charge() > 64
    {
        return Err(StoreError::IncompleteEvidence);
    }
    JournalHead::from_verified_durable_witness(
        previous.native_file(),
        previous.store_id(),
        previous
            .sequence()
            .checked_add(1)
            .ok_or(StoreError::Quota)?,
        requirement.frame_digest(),
        previous
            .length()
            .checked_add(requirement.physical_bytes())
            .ok_or(StoreError::Quota)?,
    )
}

fn append_permit(requirement: crate::recovery_journal::AppendRequirement) -> PrechargedAppend {
    PrechargedAppend {
        native_file_identity: requirement.native_file(),
        expected_offset: requirement.expected_offset(),
        physical_bytes: requirement.physical_bytes(),
        entry_charge: requirement.entry_charge(),
        expected_head_digest: requirement.expected_head_digest(),
        frame_digest: requirement.frame_digest(),
    }
}

/// One fixed registry destination+temporary highwater, prepaid exactly once.
/// This owns no generic write API. Each permit is one exact pending-head CAS;
/// a dropped/failed permit leaves the slot held instead of issuing a retry.
pub(super) struct PrepaidWitnessSlot {
    state: Arc<crate::recovery_state::RecoveryStateRoot>,
    context: JournalContext,
    confirmed: JournalHead,
    issued: Option<JournalHead>,
    held: bool,
}

impl PrepaidWitnessSlot {
    /// Restore ONLY the permanent fixed witness-slot liability, never an old
    /// grant/claim/body write credit. Driver separately requires the trusted
    /// existing-Live callback and complete original semantic bootstrap.
    pub(super) fn restore_existing_live(
        lease: &RecoveryAdmissionLease,
        accounting: &mut CompleteTypedAccounting,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<Self, StoreError> {
        lease.verify()?;
        if lease.reserved() != (0, 0) || !accounting.has_import_seal() {
            return Err(StoreError::IncompleteEvidence);
        }
        accounting.reverify(usage, bodies)?;
        let bootstrap = usage.bootstrap_descriptor()?;
        let charge = accounting.capacity_charge()?;
        if usage.original_state() != lease.state().identity()
            || usage.context() != accounting.context()
            || usage.head() != accounting.head()
            || bootstrap.original_state() != lease.state().identity()
            || bootstrap.bodies_native_identity() != bodies.identity()
            || bootstrap.bootstrap_bytes() != BOOTSTRAP_BYTES
            || bootstrap.bootstrap_entries() != BOOTSTRAP_ENTRIES
            || bootstrap.witness_bytes() != WITNESS_BYTES
            || charge.physical_bytes < BOOTSTRAP_BYTES
            || charge.entries < BOOTSTRAP_ENTRIES
        {
            return Err(StoreError::IncompleteEvidence);
        }
        accounting.reverify(usage, bodies)?;
        lease.verify()?;
        Ok(Self {
            state: Arc::clone(lease.state()),
            context: accounting.context(),
            confirmed: usage.head(),
            issued: None,
            held: false,
        })
    }

    /// Registry phase-only promotion uses this SAME permanently prepaid slot
    /// and exact SAME witnessed head. No new ledger head, entry credit or
    /// per-frame witness charge is minted. The trusted importing-only CAS and
    /// opaque activation token are separately required by the sink.
    pub(super) fn prepare_promotion(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
    ) -> Result<PrechargedWitness, StoreError> {
        let result = (|| {
            if self.held || self.issued.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            self.state.verify_path().map_err(|_| StoreError::Io)?;
            usage.reverify()?;
            if usage.context() != self.context
                || usage.head() != self.confirmed
                || usage.original_state() != self.state.identity()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            self.state.verify_path().map_err(|_| StoreError::Io)?;
            self.issued = Some(self.confirmed);
            let head = self.confirmed.to_witness_bytes();
            Ok(PrechargedWitness {
                context: self.context,
                expected: Some(head),
                next: head,
                maximum_destination_bytes: WITNESS_BYTES / 2,
                maximum_temporary_bytes: WITNESS_BYTES / 2,
                entry_charge: 2,
            })
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    pub(super) fn prepare(
        &mut self,
        pending: &mut PendingWitness<'_>,
    ) -> Result<PrechargedWitness, StoreError> {
        let result = (|| {
            if self.held || self.issued.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            self.state.verify_path().map_err(|_| StoreError::Io)?;
            pending.reverify()?;
            let next = pending.next_head();
            if pending.context() != self.context
                || pending.expected_head() != Some(self.confirmed)
                || self.context.original_state() != self.state.identity()
                || next.native_file() != self.confirmed.native_file()
                || next.store_id() != self.confirmed.store_id()
                || Some(next.sequence()) != self.confirmed.sequence().checked_add(1)
                || next.length() <= self.confirmed.length()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            self.state.verify_path().map_err(|_| StoreError::Io)?;
            self.issued = Some(next);
            Ok(PrechargedWitness {
                context: self.context,
                expected: Some(self.confirmed.to_witness_bytes()),
                next: next.to_witness_bytes(),
                maximum_destination_bytes: WITNESS_BYTES / 2,
                maximum_temporary_bytes: WITNESS_BYTES / 2,
                entry_charge: 2,
            })
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    /// Only a fresh core proof of the exact successfully persisted issued head
    /// makes the next serialized slot use available. No Boolean acknowledgement.
    pub(super) fn confirm(&mut self, usage: &mut VerifiedPackUsage<'_>) -> Result<(), StoreError> {
        let result = (|| {
            if self.held {
                return Err(StoreError::IncompleteEvidence);
            }
            let issued = self.issued.ok_or(StoreError::IncompleteEvidence)?;
            self.state.verify_path().map_err(|_| StoreError::Io)?;
            usage.reverify()?;
            if usage.context() != self.context
                || usage.head() != issued
                || usage.original_state() != self.state.identity()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            self.state.verify_path().map_err(|_| StoreError::Io)?;
            self.confirmed = issued;
            self.issued = None;
            Ok(())
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }

    pub(super) fn hold(&mut self) {
        self.held = true;
    }
}

// The future pack bridge must prove either a distinct already-durable claim
// before an external effect, or that this exact sealed append atomically
// contains its unique claim AND effect. A generic prepared payload/hash is not
// sufficient. No constructor exists until that integration is reviewed.
struct VerifiedAppendClaim {
    _not_yet_wired: std::convert::Infallible,
}

impl DurablyCommittedGrant {
    #[cfg_attr(
        windows,
        expect(
            clippy::too_many_arguments,
            reason = "Each independent capture or reservation input must come from the caller"
        )
    )]
    fn precharge_append(
        &mut self,
        _claim: VerifiedAppendClaim,
        owner_epoch: u64,
        expected_offset: u64,
        physical_bytes: u64,
        entry_charge: usize,
        expected_head_digest: [u8; 32],
        frame_digest: [u8; 32],
    ) -> Result<PrechargedAppend, EscrowError> {
        if owner_epoch == 0
            || owner_epoch != self.owner_epoch
            || self.native_file_identity.file_index == 0
            || physical_bytes == 0
            || entry_charge == 0
            || frame_digest == [0; 32]
            || expected_offset.checked_add(physical_bytes).is_none()
        {
            return Err(EscrowError::Binding);
        }
        let remaining = self.remaining.debit(Charge {
            physical_bytes,
            reservation_bytes: 0,
            entries: entry_charge,
        })?;
        self.remaining = remaining;
        // Dropping/mismatching the returned token cannot credit this grant.
        Ok(PrechargedAppend {
            native_file_identity: self.native_file_identity,
            expected_offset,
            physical_bytes,
            entry_charge,
            expected_head_digest,
            frame_digest,
        })
    }
}

// ---------------------------------------------------------------------------
// Runtime grant issuer (Live format-3 owner). Mirrors the migration typestate:
// Planned (owns FreshPackCapacity, nothing durable) -> prepare (exact grant
// frame paid out of the SAME fresh reservation) -> commit+witness+advance by
// the caller -> Awaiting::confirm -> Activated (the capacity and its
// quota.lock are released once the grant row is durable and folded). Replay can reconstruct only
// bookkeeping: there is no constructor from a folded Grant/PurposeGrant row,
// so a grant issued before restart stays charged and is never spendable again.
// Unspent allowance stays charged on drop; there is no Drop-based release.
// ---------------------------------------------------------------------------

/// Per-frame tolerance over a measured worst-case probe frame. A real frame
/// larger than its precharged bound refuses BEFORE commit, never enlarges.
pub(super) const RUNTIME_FRAME_SLACK: u64 = 4096;

/// Caller-observed upload target for one round. Persisted only as escrow
/// bookkeeping; this is not fresh native capture or upload authority.
#[derive(Clone, Copy, Debug)]
pub(super) struct RuntimeTargetObservation {
    pub(super) local_file: LocalFileIdentity,
    pub(super) positive_usn: i64,
    pub(super) content_bytes: u64,
    /// Maximum protected ciphertext bytes one body claim may append for it.
    pub(super) maximum_body_bytes: u64,
}

/// A finite observed round (Event::Grant, >=1 target, unchanged validator)
/// or a strictly bounded purpose grant with ZERO targets (Event::PurposeGrant).
#[derive(Clone, Copy)]
pub(super) enum RuntimeRound<'a> {
    Observed(&'a [RuntimeTargetObservation]),
    BoundedPurpose,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum RuntimeGrantError {
    /// The live (or book target/grant) allowance cannot cover the prepared
    /// frame/body. Returned BEFORE any append; nothing is refunded or held.
    Exhausted,
    /// Any other refusal. The issuer is held when this occurs inside a step.
    Failed(StoreError),
}
impl From<StoreError> for RuntimeGrantError {
    fn from(error: StoreError) -> Self {
        Self::Failed(error)
    }
}

fn probe_store() -> StoreBinding {
    StoreBinding {
        state_volume_serial: u32::MAX,
        state_file_index: u64::MAX,
        store_id: [255; 16],
    }
}
fn probe_charge() -> Charge {
    Charge {
        physical_bytes: u64::MAX,
        reservation_bytes: u64::MAX,
        entries: usize::MAX,
    }
}

/// Worst-case-width encoding (every integer/byte at maximum decimal width)
/// of the grant record a real round would write. Measurement data only.
pub(super) fn runtime_grant_probe(
    scope: &EditJournalScope,
    round: RuntimeRound<'_>,
) -> Result<([u8; 32], Zeroizing<Vec<u8>>), StoreError> {
    let event = match round {
        RuntimeRound::Observed(targets) => Event::Grant {
            grant: Grant {
                id: [255; 32],
                store: probe_store(),
                owner_epoch: u64::MAX,
                scope: scope.clone(),
                maximum: probe_charge(),
                targets: targets
                    .iter()
                    .map(|_| ObservedTarget {
                        id: [255; 32],
                        local_file: LocalFileIdentity {
                            volume_serial: u32::MAX,
                            file_index: u64::MAX,
                        },
                        positive_usn: i64::MAX,
                        content_ceiling: u64::MAX,
                        maximum: probe_charge(),
                    })
                    .collect(),
            },
        },
        RuntimeRound::BoundedPurpose => Event::PurposeGrant {
            grant: PurposeGrant {
                id: [255; 32],
                store: probe_store(),
                owner_epoch: u64::MAX,
                scope: scope.clone(),
                maximum: probe_charge(),
            },
        },
    };
    escrow_envelope(&EscrowRecord {
        version: VERSION,
        event,
    })
}

/// Worst-case-width body claim record. Measurement data only.
pub(super) fn runtime_claim_probe() -> Result<([u8; 32], Zeroizing<Vec<u8>>), StoreError> {
    escrow_envelope(&EscrowRecord {
        version: VERSION,
        event: Event::Claim {
            claim: Claim {
                grant: [255; 32],
                expected_revision: u64::MAX,
                operation: [255; 32],
                step: u32::MAX,
                target: [255; 32],
                owner_epoch: u64::MAX,
                maximum: probe_charge(),
                body: Some(BodyAppendCommitment {
                    volume_serial: u32::MAX,
                    file_index: u64::MAX,
                    offset: u64::MAX,
                    length: u64::MAX,
                    sha256: [255; 32],
                }),
            },
        },
    })
}

/// Worst-case-width Uncertain record. Measurement data only.
pub(super) fn runtime_uncertain_probe() -> Result<([u8; 32], Zeroizing<Vec<u8>>), StoreError> {
    escrow_envelope(&EscrowRecord {
        version: VERSION,
        event: Event::Uncertain {
            grant: [255; 32],
            expected_revision: u64::MAX,
            operation: [255; 32],
            step: u32::MAX,
        },
    })
}

/// Worst-case-width Materialized record. Measurement data only.
pub(super) fn runtime_materialized_probe() -> Result<([u8; 32], Zeroizing<Vec<u8>>), StoreError> {
    escrow_envelope(&EscrowRecord {
        version: VERSION,
        event: Event::Materialized {
            grant: [255; 32],
            expected_revision: u64::MAX,
            operation: [255; 32],
            step: u32::MAX,
            actual: probe_charge(),
        },
    })
}

fn fresh_nonzero_id() -> Result<[u8; 32], StoreError> {
    let mut id = [0; 32];
    getrandom::fill(&mut id).map_err(|_| StoreError::Io)?;
    if id == [0; 32] {
        return Err(StoreError::Io);
    }
    Ok(id)
}

/// Not yet durable and never effect authority. Owns the actual fresh quota
/// lease until its EXACT grant frame is committed, witnessed and folded.
pub(super) struct PlannedRuntimeGrant {
    capacity: FreshPackCapacity,
    id: [u8; 32],
    owner_epoch: u64,
    scope: EditJournalScope,
    targets: BTreeMap<(u32, u64), [u8; 32]>,
    purpose: bool,
    maximum: Charge,
    frame_bound: u64,
    body_identity: PinnedFileIdentity,
    key: [u8; 32],
    envelope: Zeroizing<Vec<u8>>,
}

pub(super) struct AwaitingRuntimeGrant {
    capacity: FreshPackCapacity,
    id: [u8; 32],
    owner_epoch: u64,
    scope: EditJournalScope,
    targets: BTreeMap<(u32, u64), [u8; 32]>,
    purpose: bool,
    maximum: Charge,
    remaining: Charge,
    body_identity: PinnedFileIdentity,
    expected_head: JournalHead,
}

struct RuntimeClaimPlan {
    operation: [u8; 32],
    target: [u8; 32],
    commitment: BodyAppendCommitment,
    maximum: Charge,
    follow_on: u64,
}

enum RuntimeStep {
    /// Uncertain row for an interrupted claim of ANOTHER (pre-restart) grant.
    Resolve([u8; 32], [u8; 32], u32),
    Entries,
    Claim(RuntimeClaimPlan),
    Materialized,
    Uncertain,
}

struct RuntimePending {
    head: JournalHead,
    step: RuntimeStep,
}

struct RuntimeBodyInFlight {
    plan: RuntimeClaimPlan,
    reference: BodyClaimReference,
    completed: Option<BodyExtent>,
}

/// One serialized live issuer. Its FreshPackCapacity (and therefore the OS
/// quota.lock) is RELEASED at activation: by then the full maximum is a
/// committed, witnessed and folded escrow liability that every later
/// inventory charges, so the lease has served its purpose (serializing the
/// reservation against concurrent inventories until the liability is
/// durable). Later spends are bound by the live owner nonce, journal head,
/// body tail and folded book row instead. Dropping never refunds allowance.
pub(super) struct ActivatedRuntimeGrant {
    live_owner_nonce: [u8; 32],
    context: JournalContext,
    id: [u8; 32],
    owner_epoch: u64,
    scope: EditJournalScope,
    targets: BTreeMap<(u32, u64), [u8; 32]>,
    purpose: bool,
    policy: StorePolicy,
    body_identity: PinnedFileIdentity,
    current_head: JournalHead,
    body_length: u64,
    remaining: Charge,
    pending: Option<RuntimePending>,
    body: Option<RuntimeBodyInFlight>,
    held: bool,
    /// This grant's `remaining.entries` is always included here exactly.
    live: LiveGrantEntries,
}

impl Drop for ActivatedRuntimeGrant {
    fn drop(&mut self) {
        // A dropped grant can never spend again: its unspent entries leave
        // the live charge (rows it wrote are counted as current rows).
        self.live.sub(self.remaining.entries);
    }
}

impl PlannedRuntimeGrant {
    /// `frame_bound` is the caller's measured worst-case grant frame length
    /// (plus slack); it is paid out of `capacity.reserved()` itself, because
    /// a Live store has no bootstrap margin left. Observed target maxima must
    /// fit in what remains after that frame.
    pub(super) fn new(
        mut capacity: FreshPackCapacity,
        scope: &EditJournalScope,
        round: RuntimeRound<'_>,
        frame_bound: u64,
        accounting: &mut CompleteTypedAccounting,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<Self, StoreError> {
        capacity.reverify(accounting, usage, bodies)?;
        let maximum = capacity.reserved();
        let policy = capacity.policy();
        policy.validate()?;
        if !capacity.is_runtime()
            || !accounting.has_import_seal()
            || capacity.context() != accounting.context()
            || capacity.head() != accounting.head()
            || maximum.reservation_bytes != 0
            || frame_bound == 0
            || frame_bound > OwnedExclusiveLedgerFile::MAX_IO_BYTES as u64 + RUNTIME_FRAME_SLACK
            || maximum.physical_bytes <= frame_bound
            || maximum.entries < 2
        {
            return Err(StoreError::IncompleteEvidence);
        }
        validate_scope(scope).map_err(|_| StoreError::Invalid)?;
        let id = fresh_nonzero_id()?;
        let mut epoch = [0; 8];
        getrandom::fill(&mut epoch).map_err(|_| StoreError::Io)?;
        let owner_epoch = u64::from_le_bytes(epoch);
        if owner_epoch == 0 {
            return Err(StoreError::Io);
        }
        let original = capacity.context().original_state();
        let store = StoreBinding {
            state_volume_serial: original.volume_serial,
            state_file_index: original.file_index,
            store_id: capacity.head().store_id(),
        };
        let mut targets = BTreeMap::new();
        let purpose = matches!(round, RuntimeRound::BoundedPurpose);
        let event = match round {
            RuntimeRound::Observed(observed) => {
                if observed.is_empty() {
                    return Err(StoreError::Invalid);
                }
                let mut sum = Charge::default();
                let mut list = Vec::with_capacity(observed.len());
                for target in observed {
                    let target_id = fresh_nonzero_id()?;
                    let target_maximum = Charge {
                        physical_bytes: target.maximum_body_bytes,
                        reservation_bytes: 0,
                        entries: 1,
                    };
                    sum = sum.add(target_maximum).map_err(|_| StoreError::Quota)?;
                    if targets
                        .insert(
                            (
                                target.local_file.volume_serial,
                                target.local_file.file_index,
                            ),
                            target_id,
                        )
                        .is_some()
                    {
                        return Err(StoreError::Invalid);
                    }
                    list.push(ObservedTarget {
                        id: target_id,
                        local_file: target.local_file,
                        positive_usn: target.positive_usn,
                        content_ceiling: target.content_bytes,
                        maximum: target_maximum,
                    });
                }
                maximum
                    .debit(Charge {
                        physical_bytes: frame_bound,
                        reservation_bytes: 0,
                        entries: 1,
                    })
                    .and_then(|spendable| spendable.debit(sum))
                    .map_err(|_| StoreError::Quota)?;
                Event::Grant {
                    grant: Grant {
                        id,
                        store,
                        owner_epoch,
                        scope: scope.clone(),
                        maximum,
                        targets: list,
                    },
                }
            }
            RuntimeRound::BoundedPurpose => Event::PurposeGrant {
                grant: PurposeGrant {
                    id,
                    store,
                    owner_epoch,
                    scope: scope.clone(),
                    maximum,
                },
            },
        };
        let record = EscrowRecord {
            version: VERSION,
            event,
        };
        // Dry-run the ORIGINAL apply validator on a staged book exactly like
        // EscrowAdvance does, before any effect. Mismatch never commits.
        {
            // Stage 3 entry quota: LIVE rows + every live grant's unspent
            // entries (the owner's one definition) plus this full maximum.
            let live = accounting.capacity_charge()?.entries;
            let book = &accounting.escrow_bookkeeping().book;
            if book.failed || book.grants.contains_key(&id) || book.migrations.contains_key(&id) {
                return Err(StoreError::IncompleteEvidence);
            }
            if live
                .checked_add(maximum.entries)
                .is_none_or(|entries| entries > book.max_entries)
            {
                crate::recovery_pack_runtime::native_note_detail(
                    "grant_mint_quota",
                    Some("entries".to_owned()),
                );
                return Err(StoreError::Quota);
            }
            let mut scratch = EscrowBook {
                store: book.store.clone(),
                max_bytes: book.max_bytes,
                max_entries: book.max_entries,
                max_content: book.max_content,
                charged: book.charged,
                grants: BTreeMap::new(),
                migrations: BTreeMap::new(),
                failed: false,
                released: BTreeSet::new(),
                replaying: false,
            };
            scratch.apply(record.clone()).map_err(|error| match error {
                EscrowError::Limit | EscrowError::Exhausted => {
                    // Fixed dimension label only.
                    let over_bytes = book
                        .charged
                        .add(maximum)
                        .and_then(|next| next.bytes())
                        .map_or(true, |bytes| bytes > book.max_bytes);
                    crate::recovery_pack_runtime::native_note_detail(
                        "grant_mint_quota",
                        Some(if over_bytes { "bytes" } else { "entries" }.to_owned()),
                    );
                    StoreError::Quota
                }
                _ => StoreError::Invalid,
            })?;
        }
        let (key, envelope) = escrow_envelope(&record)?;
        capacity.reverify(accounting, usage, bodies)?;
        Ok(Self {
            capacity,
            id,
            owner_epoch,
            scope: scope.clone(),
            targets,
            purpose,
            maximum,
            frame_bound,
            body_identity: bodies.identity(),
            key,
            envelope,
        })
    }

    /// The grant frame is debited from the SAME fresh reservation (live
    /// remaining = reserved - grant frame). No bootstrap/aggregate budget.
    pub(super) fn prepare(
        mut self,
        journal: &mut RecoveryJournal,
        accounting: &mut CompleteTypedAccounting,
        bodies: &mut BodyPack,
        read_budget: &mut u64,
    ) -> Result<(PreparedMutation, PrechargedAppend, AwaitingRuntimeGrant), StoreError> {
        {
            let mut usage = journal.verified_pack_usage(read_budget)?;
            self.capacity.reverify(accounting, &mut usage, bodies)?;
        }
        let prepared = journal.prepare_insert(self.key, &self.envelope, read_budget)?;
        if !prepared.is_single_insert(self.key, &self.envelope) {
            return Err(StoreError::IncompleteEvidence);
        }
        let requirement = prepared.requirement();
        if requirement.physical_bytes() > self.frame_bound {
            return Err(StoreError::Quota);
        }
        let next = next_head(self.capacity.head(), requirement)?;
        let remaining = self
            .maximum
            .debit(Charge {
                physical_bytes: requirement.physical_bytes(),
                reservation_bytes: 0,
                entries: requirement.entry_charge(),
            })
            .map_err(|_| StoreError::Quota)?;
        self.capacity.verify_retained()?;
        let permit = append_permit(requirement);
        Ok((
            prepared,
            permit,
            AwaitingRuntimeGrant {
                capacity: self.capacity,
                id: self.id,
                owner_epoch: self.owner_epoch,
                scope: self.scope,
                targets: self.targets,
                purpose: self.purpose,
                maximum: self.maximum,
                remaining,
                body_identity: self.body_identity,
                expected_head: next,
            },
        ))
    }
}

impl AwaitingRuntimeGrant {
    /// After commit, witness AND the caller's accounting.advance_metadata of
    /// this exact grant frame. Cross-checks the folded book row.
    pub(super) fn confirm(
        mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
    ) -> Result<ActivatedRuntimeGrant, StoreError> {
        self.capacity.verify_retained()?;
        usage.reverify()?;
        let context = self.capacity.context();
        let nonce = self.capacity.live_owner_nonce();
        let body_length = bodies.checked_length()?;
        if usage.context() != context
            || usage.head() != self.expected_head
            || accounting.context() != context
            || accounting.head() != self.expected_head
            || usage.live_owner_nonce() != nonce
            || accounting.live_owner_nonce() != nonce
            || bodies.context() != context
            || bodies.identity() != self.body_identity
            || bodies.live_owner_nonce() != nonce
            || body_length != accounting.body_bytes()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let state = accounting
            .escrow_bookkeeping()
            .runtime_grant_state(self.id)?;
        if state.revision != 0
            || state.grant.maximum != self.maximum
            || state.grant.owner_epoch != self.owner_epoch
            || state.grant.scope != self.scope
            || state.remaining != self.maximum
            || !state.claims.is_empty()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        self.capacity.verify_retained()?;
        let policy = self.capacity.policy();
        // Counted live BEFORE quota.lock is released, so no later inventory
        // can observe the folded grant without its unspent entries.
        let live = accounting.live_grant_entries();
        live.add(self.remaining.entries);
        // Release quota.lock now; see ActivatedRuntimeGrant.
        drop(self.capacity);
        Ok(ActivatedRuntimeGrant {
            live,
            policy,
            live_owner_nonce: nonce,
            context,
            id: self.id,
            owner_epoch: self.owner_epoch,
            scope: self.scope,
            targets: self.targets,
            purpose: self.purpose,
            body_identity: self.body_identity,
            current_head: self.expected_head,
            body_length,
            remaining: self.remaining,
            pending: None,
            body: None,
            held: false,
        })
    }
}

impl ActivatedRuntimeGrant {
    /// The folded grant id (bookkeeping key for release after it ends).
    pub(super) fn id(&self) -> [u8; 32] {
        self.id
    }
    /// Live unspent allowance (bytes, entries). Informational only: it is
    /// never refunded, and the caller decides whether to mint another grant.
    pub(super) fn remaining(&self) -> (u64, usize) {
        (self.remaining.physical_bytes, self.remaining.entries)
    }
    pub(super) fn is_purpose(&self) -> bool {
        self.purpose
    }
    pub(super) fn scope(&self) -> &EditJournalScope {
        &self.scope
    }
    pub(super) fn is_held(&self) -> bool {
        self.held
    }
    /// No pending frame and no body claim in flight.
    pub(super) fn is_idle(&self) -> bool {
        !self.held && self.pending.is_none() && self.body.is_none()
    }
    pub(super) fn hold(&mut self) {
        self.held = true;
    }
    pub(super) fn has_target(&self, local_file: LocalFileIdentity) -> bool {
        self.targets
            .contains_key(&(local_file.volume_serial, local_file.file_index))
    }

    fn run<T>(
        &mut self,
        step: impl FnOnce(&mut Self) -> Result<T, RuntimeGrantError>,
    ) -> Result<T, RuntimeGrantError> {
        if self.held {
            return Err(RuntimeGrantError::Failed(StoreError::IncompleteEvidence));
        }
        let result = step(self);
        if matches!(result, Err(RuntimeGrantError::Failed(_))) {
            self.held = true;
        }
        result
    }

    fn run_store<T>(
        &mut self,
        step: impl FnOnce(&mut Self) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        if self.held {
            return Err(StoreError::IncompleteEvidence);
        }
        let result = step(self);
        if result.is_err() {
            self.held = true;
        }
        result
    }

    fn verify_at(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
        head: JournalHead,
        body_length: u64,
    ) -> Result<(), StoreError> {
        if self.held {
            return Err(StoreError::IncompleteEvidence);
        }
        usage.reverify()?;
        let nonce = self.live_owner_nonce;
        let bootstrap = usage.bootstrap_descriptor()?;
        if usage.context() != self.context
            || usage.head() != head
            || accounting.context() != self.context
            || accounting.head() != head
            || accounting.live_owner_nonce() != nonce
            || usage.live_owner_nonce() != nonce
            || bodies.context() != self.context
            || bodies.identity() != self.body_identity
            || bodies.live_owner_nonce() != nonce
            || bodies.checked_length()? != body_length
            || bootstrap.bodies_native_identity() != self.body_identity
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let state = accounting
            .escrow_bookkeeping()
            .runtime_grant_state(self.id)?;
        if state.grant.owner_epoch != self.owner_epoch || state.grant.scope != self.scope {
            return Err(StoreError::IncompleteEvidence);
        }
        usage.reverify()
    }

    /// Debit one prepared frame. Exhaustion is detected BEFORE any state change.
    fn spend_frame(
        &mut self,
        prepared: &PreparedMutation,
    ) -> Result<(PrechargedAppend, JournalHead), RuntimeGrantError> {
        let requirement = prepared.requirement();
        let head = next_head(self.current_head, requirement)?;
        let remaining = self
            .remaining
            .debit(Charge {
                physical_bytes: requirement.physical_bytes(),
                reservation_bytes: 0,
                entries: requirement.entry_charge(),
            })
            .map_err(|_| RuntimeGrantError::Exhausted)?;
        self.live
            .sub(self.remaining.entries.saturating_sub(remaining.entries));
        self.remaining = remaining;
        Ok((append_permit(requirement), head))
    }

    fn ready(&self) -> Result<(), RuntimeGrantError> {
        if self.held || self.pending.is_some() || self.body.is_some() {
            return Err(RuntimeGrantError::Failed(StoreError::IncompleteEvidence));
        }
        Ok(())
    }

    /// One typed Entry-only metadata frame (<=64 rows, insert or CAS replace).
    /// Only StoredEntry encodings are accepted: no escrow/import payloads.
    pub(super) fn prepare_entries(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
        read_budget: &mut u64,
        rows: &[(StoredEntry, Option<EntryExpectation>)],
    ) -> Result<(PreparedMutation, PrechargedAppend), RuntimeGrantError> {
        self.ready()?;
        let encoded = rows
            .iter()
            .map(|(entry, expected)| Ok((entry.path().key()?, entry.encode()?, *expected)))
            .collect::<Result<Vec<_>, StoreError>>()?;
        let mutations = encoded
            .iter()
            .map(|(key, payload, expected)| match expected {
                Some(expected) => JournalMutation::replace(*key, *expected, payload.as_slice()),
                None => JournalMutation::insert(*key, payload.as_slice()),
            })
            .collect::<Vec<_>>();
        // Non-holding shape refusal first; prepare_batch would hold the core.
        journal.precheck_batch(&mutations)?;
        self.run(|grant| {
            {
                let mut usage = journal.verified_pack_usage(read_budget)?;
                let (head, length) = (grant.current_head, grant.body_length);
                grant.verify_at(&mut usage, bodies, accounting, head, length)?;
            }
            let prepared = journal.prepare_batch(&mutations, read_budget)?;
            if !prepared.matches_mutations(&mutations) {
                return Err(StoreError::IncompleteEvidence.into());
            }
            let (permit, head) = grant.spend_frame(&prepared)?;
            grant.pending = Some(RuntimePending {
                head,
                step: RuntimeStep::Entries,
            });
            Ok((prepared, permit))
        })
    }

    /// Retirement frame: ONLY exact-CAS deletes of current Entry rows, paid
    /// from this grant exactly like an Entries frame (same confirm step).
    pub(super) fn prepare_entry_deletes(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
        read_budget: &mut u64,
        deletes: &[(crate::recovery_journal::RecordKey, EntryExpectation)],
    ) -> Result<(PreparedMutation, PrechargedAppend), RuntimeGrantError> {
        self.ready()?;
        let mutations = deletes
            .iter()
            .map(|(key, expected)| JournalMutation::delete(*key, *expected))
            .collect::<Vec<_>>();
        journal.precheck_batch(&mutations)?;
        self.run(|grant| {
            {
                let mut usage = journal.verified_pack_usage(read_budget)?;
                let (head, length) = (grant.current_head, grant.body_length);
                grant.verify_at(&mut usage, bodies, accounting, head, length)?;
            }
            let prepared = journal.prepare_batch(&mutations, read_budget)?;
            if !prepared.matches_mutations(&mutations) {
                return Err(StoreError::IncompleteEvidence.into());
            }
            let (permit, head) = grant.spend_frame(&prepared)?;
            grant.pending = Some(RuntimePending {
                head,
                step: RuntimeStep::Entries,
            });
            Ok((prepared, permit))
        })
    }

    pub(super) fn confirm_entries(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
    ) -> Result<(), StoreError> {
        self.run_store(|grant| {
            let head = match &grant.pending {
                Some(RuntimePending {
                    head,
                    step: RuntimeStep::Entries,
                }) => *head,
                _ => return Err(StoreError::IncompleteEvidence),
            };
            let length = grant.body_length;
            grant.verify_at(usage, bodies, accounting, head, length)?;
            grant.current_head = head;
            grant.pending = None;
            Ok(())
        })
    }

    /// Claim frame for ONE upload body of exactly known ciphertext length and
    /// SHA-256 at the current body tail. The whole sequence (this frame +
    /// body + `follow_on` materialization frame bound, 3 entries) must fit the
    /// live allowance, else Exhausted before any effect. A purpose grant has
    /// no observed target (`target` must be None); a round grant requires one
    /// of its observed local files. The row goes through EscrowBook validators.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn prepare_body_claim(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
        read_budget: &mut u64,
        target: Option<LocalFileIdentity>,
        length: u64,
        sha256: [u8; 32],
        follow_on: u64,
    ) -> Result<(PreparedMutation, PrechargedAppend), RuntimeGrantError> {
        self.ready()?;
        let target_id = match (self.purpose, target) {
            (true, None) => self.id,
            (false, Some(file)) => *self
                .targets
                .get(&(file.volume_serial, file.file_index))
                .ok_or(RuntimeGrantError::Failed(StoreError::Invalid))?,
            _ => return Err(StoreError::Invalid.into()),
        };
        if follow_on == 0 {
            return Err(StoreError::Invalid.into());
        }
        let commitment = BodyAppendCommitment::describe(
            self.body_identity,
            self.body_length,
            length,
            sha256,
            self.policy,
        )
        .map_err(|_| RuntimeGrantError::Failed(StoreError::Invalid))?;
        let maximum = Charge {
            physical_bytes: length,
            reservation_bytes: 0,
            entries: 1,
        };
        let operation = fresh_nonzero_id()?;
        let record = accounting
            .escrow_bookkeeping()
            .book
            .prepare_body_claim(
                self.id,
                self.owner_epoch,
                &self.scope,
                operation,
                0,
                target_id,
                maximum,
                commitment.clone(),
            )
            .map_err(|error| match error {
                EscrowError::Exhausted => RuntimeGrantError::Exhausted,
                _ => RuntimeGrantError::Failed(StoreError::IncompleteEvidence),
            })?;
        let (key, envelope) = escrow_envelope(&record)?;
        self.run(|grant| {
            {
                let mut usage = journal.verified_pack_usage(read_budget)?;
                let (head, tail) = (grant.current_head, grant.body_length);
                grant.verify_at(&mut usage, bodies, accounting, head, tail)?;
            }
            let prepared = journal.prepare_insert(key, &envelope, read_budget)?;
            if !prepared.is_single_insert(key, &envelope) {
                return Err(StoreError::IncompleteEvidence.into());
            }
            let requirement = prepared.requirement();
            let whole = Charge {
                physical_bytes: requirement
                    .physical_bytes()
                    .checked_add(length)
                    .and_then(|n| n.checked_add(follow_on))
                    .ok_or(RuntimeGrantError::Exhausted)?,
                reservation_bytes: 0,
                entries: requirement
                    .entry_charge()
                    .checked_add(2)
                    .ok_or(RuntimeGrantError::Exhausted)?,
            };
            if grant.remaining.debit(whole).is_err() {
                return Err(RuntimeGrantError::Exhausted);
            }
            let (permit, head) = grant.spend_frame(&prepared)?;
            grant.pending = Some(RuntimePending {
                head,
                step: RuntimeStep::Claim(RuntimeClaimPlan {
                    operation,
                    target: target_id,
                    commitment,
                    maximum,
                    follow_on,
                }),
            });
            Ok((prepared, permit))
        })
    }

    /// Only this live, newly prepared, witnessed and folded claim can issue
    /// one body permit. A replayed Pending row cannot construct this owner.
    pub(super) fn confirm_claim(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
    ) -> Result<(BodyClaimReference, PrechargedBodyAppend), StoreError> {
        self.run_store(|grant| {
            let head = match &grant.pending {
                Some(RuntimePending {
                    head,
                    step: RuntimeStep::Claim(_),
                }) => *head,
                _ => return Err(StoreError::IncompleteEvidence),
            };
            let tail = grant.body_length;
            grant.verify_at(usage, bodies, accounting, head, tail)?;
            let pending = grant.pending.take().ok_or(StoreError::IncompleteEvidence)?;
            let RuntimeStep::Claim(plan) = pending.step else {
                return Err(StoreError::IncompleteEvidence);
            };
            {
                let state = accounting.escrow_bookkeeping().runtime_grant_state(grant.id)?;
                let key = (plan.operation, 0);
                if !matches!(state.claims.get(&key), Some(ClaimState::Pending(maximum)) if *maximum == plan.maximum)
                    || state.body_commitments.get(&key) != Some(&plan.commitment)
                {
                    return Err(StoreError::IncompleteEvidence);
                }
            }
            grant.current_head = head;
            grant.remaining = grant
                .remaining
                .debit(Charge {
                    physical_bytes: plan.commitment.length,
                    reservation_bytes: 0,
                    entries: 0,
                })
                .map_err(|_| StoreError::Quota)?;
            let reference = BodyClaimReference {
                kind: BodyClaimKind::Upload,
                live_owner_nonce: grant.live_owner_nonce,
                context: grant.context,
                claim_head: head,
                grant_id: grant.id,
                operation_id: plan.operation,
                step: 0,
                owner_epoch: grant.owner_epoch,
                target_id: plan.target,
                body_native_file: grant.body_identity,
                offset: plan.commitment.offset,
                length: plan.commitment.length,
                sha256: plan.commitment.sha256,
            };
            let permit = PrechargedBodyAppend {
                reference: reference.clone(),
            };
            grant.body = Some(RuntimeBodyInFlight {
                plan,
                reference: reference.clone(),
                completed: None,
            });
            Ok((reference, permit))
        })
    }

    /// Native-success token is consumed; a deserialized extent or caller
    /// Boolean cannot unlock Entry publication after a partial/failed copy.
    pub(super) fn complete_body(
        &mut self,
        completed: CompletedBodyAppend,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
    ) -> Result<BodyExtent, StoreError> {
        self.run_store(|grant| {
            if grant.pending.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            let (end, matches) = {
                let flight = grant.body.as_ref().ok_or(StoreError::IncompleteEvidence)?;
                let extent = completed.extent();
                let commitment = &flight.plan.commitment;
                (
                    commitment
                        .offset
                        .checked_add(commitment.length)
                        .ok_or(StoreError::Quota)?,
                    flight.completed.is_none()
                        && completed.context() == grant.context
                        && completed.reference() == &flight.reference
                        && extent.native_identity() == grant.body_identity
                        && extent.native_identity() == commitment.native_identity()
                        && extent.offset() == commitment.offset
                        && extent.offset() == grant.body_length
                        && extent.length() == commitment.length
                        && extent.ciphertext_sha256() == commitment.sha256,
                )
            };
            if !matches {
                return Err(StoreError::IncompleteEvidence);
            }
            let head = grant.current_head;
            grant.verify_at(usage, bodies, accounting, head, end)?;
            let extent = completed.into_extent();
            grant
                .body
                .as_mut()
                .ok_or(StoreError::IncompleteEvidence)?
                .completed = Some(extent.clone());
            Ok(extent)
        })
    }

    /// ONE frame: the `<name>.stage` ProtectedSnapshot Blob for the completed
    /// extent plus the Materialized row (actual == claimed maximum). This is
    /// the frame CompleteTypedAccounting::advance_body folds. Exhaustion here
    /// is a failure (the body already exists), never a silent enlargement.
    pub(super) fn prepare_materialized(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
        read_budget: &mut u64,
        stage: &StoredEntry,
    ) -> Result<(PreparedMutation, PrechargedAppend), StoreError> {
        self.run_store(|grant| {
            if grant.pending.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            let (operation, maximum, follow_on, extent) = {
                let flight = grant.body.as_ref().ok_or(StoreError::IncompleteEvidence)?;
                let extent = flight.completed.clone().ok_or(StoreError::IncompleteEvidence)?;
                (flight.plan.operation, flight.plan.maximum, flight.plan.follow_on, extent)
            };
            if stage.origin().is_some()
                || !stage.path().name().is_some_and(|name| name.ends_with(".stage"))
                || !matches!(stage.value(), EntryValue::Blob { purpose: BlobPurpose::ProtectedSnapshot, extent: staged } if *staged == extent)
            {
                return Err(StoreError::Invalid);
            }
            let end = extent.end()?;
            {
                let mut usage = journal.verified_pack_usage(read_budget)?;
                let head = grant.current_head;
                grant.verify_at(&mut usage, bodies, accounting, head, end)?;
            }
            let record = accounting
                .escrow_bookkeeping()
                .book
                .prepare_materialized(grant.id, operation, 0, maximum)
                .map_err(|_| StoreError::IncompleteEvidence)?;
            let (escrow_key, envelope) = escrow_envelope(&record)?;
            let stage_key = stage.path().key()?;
            let stage_payload = stage.encode()?;
            let mutations = [
                JournalMutation::insert(stage_key, stage_payload.as_slice()),
                JournalMutation::insert(escrow_key, envelope.as_slice()),
            ];
            journal.precheck_batch(&mutations)?;
            let prepared = journal.prepare_batch(&mutations, read_budget)?;
            if !prepared.matches_inserts(&[
                (stage_key, stage_payload.as_slice()),
                (escrow_key, envelope.as_slice()),
            ]) {
                return Err(StoreError::IncompleteEvidence);
            }
            if prepared.requirement().physical_bytes() > follow_on {
                return Err(StoreError::Quota);
            }
            let (permit, head) = grant.spend_frame(&prepared).map_err(|error| match error {
                RuntimeGrantError::Exhausted => StoreError::Quota,
                RuntimeGrantError::Failed(error) => error,
            })?;
            grant.pending = Some(RuntimePending {
                head,
                step: RuntimeStep::Materialized,
            });
            Ok((prepared, permit))
        })
    }

    /// After commit, witness AND accounting.advance_body of that exact frame.
    pub(super) fn confirm_materialized(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
    ) -> Result<(), StoreError> {
        self.run_store(|grant| {
            let head = match &grant.pending {
                Some(RuntimePending {
                    head,
                    step: RuntimeStep::Materialized,
                }) => *head,
                _ => return Err(StoreError::IncompleteEvidence),
            };
            let (operation, maximum, end) = {
                let flight = grant.body.as_ref().ok_or(StoreError::IncompleteEvidence)?;
                let extent = flight.completed.as_ref().ok_or(StoreError::IncompleteEvidence)?;
                (flight.plan.operation, flight.plan.maximum, extent.end()?)
            };
            grant.verify_at(usage, bodies, accounting, head, end)?;
            let state = accounting.escrow_bookkeeping().runtime_grant_state(grant.id)?;
            if !matches!(state.claims.get(&(operation, 0)),
                Some(ClaimState::Materialized { maximum: claimed, actual }) if *claimed == maximum && *actual == maximum)
                || accounting.body_bytes() != end
            {
                return Err(StoreError::IncompleteEvidence);
            }
            grant.current_head = head;
            grant.body_length = end;
            grant.pending = None;
            grant.body = None;
            Ok(())
        })
    }

    /// Mark an in-flight claim (permit issued, body NOT completed) Uncertain.
    /// Allowance is never refunded. Requires an un-held body pack at the SAME
    /// tail: after a failed/partial append the body owner is held, so this
    /// cannot run then and the claim stays Pending (still fully charged).
    pub(super) fn prepare_uncertain(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
        read_budget: &mut u64,
    ) -> Result<(PreparedMutation, PrechargedAppend), StoreError> {
        self.run_store(|grant| {
            if grant.pending.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            let operation = {
                let flight = grant.body.as_ref().ok_or(StoreError::IncompleteEvidence)?;
                if flight.completed.is_some() {
                    return Err(StoreError::IncompleteEvidence);
                }
                flight.plan.operation
            };
            {
                let mut usage = journal.verified_pack_usage(read_budget)?;
                let (head, tail) = (grant.current_head, grant.body_length);
                grant.verify_at(&mut usage, bodies, accounting, head, tail)?;
            }
            let record = accounting
                .escrow_bookkeeping()
                .book
                .prepare_uncertain(grant.id, operation, 0)
                .map_err(|_| StoreError::IncompleteEvidence)?;
            let (key, envelope) = escrow_envelope(&record)?;
            let prepared = journal.prepare_insert(key, &envelope, read_budget)?;
            if !prepared.is_single_insert(key, &envelope) {
                return Err(StoreError::IncompleteEvidence);
            }
            let (permit, head) = grant.spend_frame(&prepared).map_err(|error| match error {
                RuntimeGrantError::Exhausted => StoreError::Quota,
                RuntimeGrantError::Failed(error) => error,
            })?;
            grant.pending = Some(RuntimePending {
                head,
                step: RuntimeStep::Uncertain,
            });
            Ok((prepared, permit))
        })
    }

    pub(super) fn confirm_uncertain(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
    ) -> Result<(), StoreError> {
        self.run_store(|grant| {
            let head = match &grant.pending {
                Some(RuntimePending {
                    head,
                    step: RuntimeStep::Uncertain,
                }) => *head,
                _ => return Err(StoreError::IncompleteEvidence),
            };
            let operation = grant
                .body
                .as_ref()
                .ok_or(StoreError::IncompleteEvidence)?
                .plan
                .operation;
            let tail = grant.body_length;
            grant.verify_at(usage, bodies, accounting, head, tail)?;
            let state = accounting
                .escrow_bookkeeping()
                .runtime_grant_state(grant.id)?;
            if !matches!(
                state.claims.get(&(operation, 0)),
                Some(ClaimState::Uncertain(_))
            ) {
                return Err(StoreError::IncompleteEvidence);
            }
            grant.current_head = head;
            grant.pending = None;
            grant.body = None;
            Ok(())
        })
    }
}

impl ActivatedRuntimeGrant {
    /// Restart resolution of an interrupted append: ONE frame recording the
    /// exact Pending upload claim (of a pre-restart grant, folded in the book)
    /// as Uncertain via the original EscrowBook::prepare_uncertain validator.
    /// Paid from THIS live grant; nothing is refunded, truncated or trusted.
    pub(super) fn prepare_resolve_uncertain(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
        read_budget: &mut u64,
        claim: ([u8; 32], [u8; 32], u32),
    ) -> Result<(PreparedMutation, PrechargedAppend), StoreError> {
        self.run_store(|grant| {
            if grant.pending.is_some()
                || grant.body.is_some()
                || !accounting.is_unresolved_claim(claim)
            {
                return Err(StoreError::IncompleteEvidence);
            }
            {
                let mut usage = journal.verified_pack_usage(read_budget)?;
                let (head, tail) = (grant.current_head, grant.body_length);
                grant.verify_at(&mut usage, bodies, accounting, head, tail)?;
            }
            let (grant_id, operation, step) = claim;
            let record = accounting
                .escrow_bookkeeping()
                .book
                .prepare_uncertain(grant_id, operation, step)
                .map_err(|_| StoreError::IncompleteEvidence)?;
            let (key, envelope) = escrow_envelope(&record)?;
            let prepared = journal.prepare_insert(key, &envelope, read_budget)?;
            if !prepared.is_single_insert(key, &envelope) {
                return Err(StoreError::IncompleteEvidence);
            }
            let (permit, head) = grant.spend_frame(&prepared).map_err(|error| match error {
                RuntimeGrantError::Exhausted => StoreError::Quota,
                RuntimeGrantError::Failed(error) => error,
            })?;
            grant.pending = Some(RuntimePending {
                head,
                step: RuntimeStep::Resolve(grant_id, operation, step),
            });
            Ok((prepared, permit))
        })
    }

    /// After commit, witness and advance_metadata (which re-runs the complete
    /// layout and must now report no unresolved tail).
    pub(super) fn confirm_resolve(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        accounting: &CompleteTypedAccounting,
    ) -> Result<(), StoreError> {
        self.run_store(|grant| {
            let (head, claim) = match &grant.pending {
                Some(RuntimePending {
                    head,
                    step: RuntimeStep::Resolve(g, o, s),
                }) => (*head, (*g, *o, *s)),
                _ => return Err(StoreError::IncompleteEvidence),
            };
            let tail = grant.body_length;
            grant.verify_at(usage, bodies, accounting, head, tail)?;
            let state = accounting
                .escrow_bookkeeping()
                .runtime_grant_state(claim.0)?;
            if !matches!(
                state.claims.get(&(claim.1, claim.2)),
                Some(ClaimState::Uncertain(_))
            ) || accounting.is_unresolved_claim(claim)
            {
                return Err(StoreError::IncompleteEvidence);
            }
            grant.current_head = head;
            grant.pending = None;
            Ok(())
        })
    }
}
