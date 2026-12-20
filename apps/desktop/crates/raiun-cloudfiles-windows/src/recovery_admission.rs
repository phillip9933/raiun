//! Windows state-wide v1/v2 local recovery quota admission. No replay, cleanup,
//! credential, upload, healthy-record or native completion authority.
#![cfg(windows)]

use crate::recovery_body_pack::BodyPack;
use crate::recovery_escrow::{
    BOOTSTRAP_BYTES, BOOTSTRAP_ENTRIES, Charge, CreationCapacityLease, migration_capacity,
};
use crate::recovery_journal::{JournalContext, JournalHead, VerifiedPackUsage};
use crate::recovery_pack_migration::ObservedMigrationPlan;
use crate::recovery_packed_owner::CompleteTypedAccounting;
use crate::recovery_state::RecoveryStateRoot;
use crate::streamed_store::{SnapshotStore, StoreError, StorePolicy, V2_QUOTA_LOCK, V2_STORE_ROOT};
use crate::{EditJournalScope, EditRecordProtector};
use raiun_control_windows::{
    LegacyRecoveryMetadataDirectory, OwnedExclusiveLedgerFile, OwnedPrivateReader, PinnedDirectory,
    PinnedPrivateFileAccess, PrivateDirectory,
};
use std::{ffi::OsStr, io, sync::Arc};

const LEGACY_JOURNAL: &str = "cloud-files-edit-journal-v1";
const LEGACY_SCOPES: &str = "cloud-files-edit-scopes-v1";
pub(super) const PACK_ROOT: &str = "cloud-files-edit-journal-v3";
pub(super) const PACK_FILE: &str = "journal.pack";
pub(super) const BODY_FILE: &str = "bodies.pack";
/// Private ciphertext-only spools for packed `.stage` bodies. Never read as
/// recovery evidence; every byte/entry (including crash leftovers) is charged
/// by legacy_recovery_usage, i.e. by every full original inventory.
pub(super) const SPOOL_ROOT: &str = "cloud-files-edit-spool-v3";

/// Only the two recovery trees are included. Provider identity catalogs,
/// offline cache, session storage and other stores have separate bounds and
/// MUST NOT be implicitly initialized or traversed by this accounting pass.
pub struct RecoveryAdmission {
    state: Arc<RecoveryStateRoot>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
}

/// Retain through the entire admitted local write/publication. This reservation
/// is not durable disk space or credit: no accounting is reduced when it drops.
/// Cooperating v1 AND v2 writers must hold the same persistent quota.lock; this
/// module alone does not retrofit older constructors or serialize older writers.
pub struct RecoveryAdmissionLease {
    _lock: OwnedPrivateReader,
    _root: Arc<PrivateDirectory>,
    _state: Arc<RecoveryStateRoot>,
    _store: Option<Arc<SnapshotStore>>,
    reserved: (u64, usize),
    migration: Option<MigrationPreAdmission>,
}

/// Native-plan-bound full allowance admitted BEFORE any V3 or Registry effect.
/// Only the actual original full-inventory reservation below constructs it.
struct MigrationPreAdmission {
    context: JournalContext,
    plan_nonce: [u8; 32],
    source_commitment: [u8; 32],
    maximum: Charge,
}

/// Retained original full-inventory reservation, bound to an actual complete
/// typed observation. This supplies no grant/append capability until its
/// issuer also validates the observed source/target proof and prepared frame.
/// No Clone, Deserialize or count constructor exists.
pub(super) struct FreshPackCapacity {
    lease: RecoveryAdmissionLease,
    context: JournalContext,
    head: JournalHead,
    key_commitment: [u8; 32],
    live_owner_nonce: [u8; 32],
    reserved: Charge,
    policy: StorePolicy,
    held: bool,
    migration: Option<MigrationPreAdmission>,
}
impl FreshPackCapacity {
    pub(super) fn require_pre_admitted_migration(
        &self,
        plan: &ObservedMigrationPlan,
    ) -> Result<(), StoreError> {
        let proof = self
            .migration
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        if self.held
            || proof.context != plan.context()
            || proof.plan_nonce != plan.nonce()
            || proof.source_commitment != plan.source_commitment()
            || proof.maximum != self.reserved
            || self.context != proof.context
        {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    }
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn head(&self) -> JournalHead {
        self.head
    }
    pub(super) fn reserved(&self) -> Charge {
        self.reserved
    }
    pub(super) fn policy(&self) -> StorePolicy {
        self.policy
    }
    pub(super) fn live_owner_nonce(&self) -> [u8; 32] {
        self.live_owner_nonce
    }
    /// Ordinary typed runtime reservation: no migration preadmission is bound.
    /// A migration-bound capacity can never be relabelled as a runtime grant.
    #[allow(dead_code)]
    pub(super) fn is_runtime(&self) -> bool {
        !self.held && self.migration.is_none()
    }
    /// After an exact grant frame commits, the pre-grant typed head is
    /// intentionally superseded. The live staged issuer separately verifies
    /// every new witnessed head while retaining this SAME actual quota lease.
    pub(super) fn verify_retained(&mut self) -> Result<(), StoreError> {
        if self.held {
            return Err(StoreError::IncompleteEvidence);
        }
        let result = self.lease.verify();
        if result.is_err() {
            self.held = true;
        }
        result
    }
    pub(super) fn reverify(
        &mut self,
        accounting: &mut CompleteTypedAccounting,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<(), StoreError> {
        let result = (|| {
            if self.held {
                return Err(StoreError::IncompleteEvidence);
            }
            self.lease.verify()?;
            accounting.reverify(usage, bodies)?;
            if accounting.context() != self.context
                || accounting.head() != self.head
                || accounting.key_commitment() != self.key_commitment
                || accounting.live_owner_nonce() != self.live_owner_nonce
                || usage.live_owner_nonce() != self.live_owner_nonce
                || self.context.original_state() != self.lease.state().identity()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            self.lease.verify()
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }
}

enum PackObservation<'a, 'journal> {
    #[expect(
        dead_code,
        reason = "Retained for the legacy pack migration path outside normal SQLite admission"
    )]
    Header {
        usage: &'a mut VerifiedPackUsage<'journal>,
        bodies: &'a mut OwnedExclusiveLedgerFile,
    },
    Typed {
        accounting: &'a mut CompleteTypedAccounting,
        usage: &'a mut VerifiedPackUsage<'journal>,
        bodies: &'a mut BodyPack,
    },
}

/// Minted only by the fixed bootstrap reservation, not by a caller-supplied
/// count or policy. Its fields cannot be constructed by sibling modules.
pub(super) struct BootstrapAdmission {
    lease: RecoveryAdmissionLease,
    policy: StorePolicy,
}
impl BootstrapAdmission {
    pub(super) fn into_parts(self) -> (RecoveryAdmissionLease, StorePolicy) {
        (self.lease, self.policy)
    }
}

impl RecoveryAdmissionLease {
    pub(super) fn verify_bootstrap_reservation(&self) -> Result<(), StoreError> {
        let expected = match &self.migration {
            Some(proof) => (
                BOOTSTRAP_BYTES
                    .checked_add(proof.maximum.physical_bytes)
                    .and_then(|n| n.checked_add(proof.maximum.reservation_bytes))
                    .ok_or(StoreError::Quota)?,
                BOOTSTRAP_ENTRIES
                    .checked_add(proof.maximum.entries)
                    .ok_or(StoreError::Quota)?,
            ),
            None => (BOOTSTRAP_BYTES, BOOTSTRAP_ENTRIES),
        };
        if self.reserved != expected {
            return Err(StoreError::Quota);
        }
        self.verify()
    }

    pub(super) fn require_pre_admitted_header(
        &self,
        context: JournalContext,
        source_commitment: [u8; 32],
    ) -> Result<(), StoreError> {
        if let Some(proof) = &self.migration {
            if proof.context != context
                || proof.source_commitment != source_commitment
                || context.original_state() != self._state.identity()
            {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        Ok(())
    }
    pub(super) fn verify(&self) -> Result<(), StoreError> {
        self._lock.verify().map_err(io_error)?;
        self._root.verify_path().map_err(io_error)?;
        self._state.verify_path().map_err(io_error)
    }

    pub(super) fn state(&self) -> &Arc<RecoveryStateRoot> {
        &self._state
    }
    pub(super) fn reserved(&self) -> (u64, usize) {
        self.reserved
    }
}

impl RecoveryAdmission {
    pub(super) fn policy(&self) -> StorePolicy {
        self.policy
    }

    /// Same state/protector/policy coordinator for the serialized runtime
    /// owner. Holds NO lease, reservation or quota.lock: every later grant
    /// still runs the complete original inventory via try_reserve_typed_pack.
    #[allow(dead_code)]
    pub(super) fn duplicate_for_runtime(&self) -> Self {
        Self {
            state: Arc::clone(&self.state),
            protector: Arc::clone(&self.protector),
            policy: self.policy,
        }
    }

    /// Existing-only startup custody. Never initializes a directory, lock,
    /// catalog, pack or Registry marker and never grants mutation capacity.
    fn lock_existing_quota(&self) -> Result<RecoveryAdmissionLease, StoreError> {
        self.policy.validate()?;
        self.state.verify_path().map_err(io_error)?;
        let parent = pinned_parent(&self.state)?;
        let root = Arc::new(
            PrivateDirectory::open_under(&parent, OsStr::new(V2_STORE_ROOT)).map_err(io_error)?,
        );
        let mut lock = root
            .open_owned_immutable_file(OsStr::new(V2_QUOTA_LOCK))
            .map_err(crate::streamed_store::quota_lock_open_error)?;
        if lock.metadata().map_err(io_error)?.len() != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        crate::streamed_store::release_parked_quota();
        lock.try_lock_exclusive()
            .map_err(crate::streamed_store::lock_error)?;
        lock.verify().map_err(io_error)?;
        root.verify_path().map_err(io_error)?;
        let lease = RecoveryAdmissionLease {
            _lock: lock,
            _root: root,
            _state: Arc::clone(&self.state),
            _store: None,
            reserved: (0, 0),
            migration: None,
        };
        lease.verify()?;
        Ok(lease)
    }

    pub(super) fn lock_existing_live_pack(&self) -> Result<RecoveryAdmissionLease, StoreError> {
        let lease = self.lock_existing_quota()?;
        let parent = pinned_parent(&self.state)?;
        let pack =
            PrivateDirectory::open_under(&parent, OsStr::new(PACK_ROOT)).map_err(io_error)?;
        let mut names = std::fs::read_dir(pack.path()).map_err(io_error)?;
        let first = names
            .next()
            .ok_or(StoreError::IncompleteEvidence)?
            .map_err(io_error)?
            .file_name();
        let second = names
            .next()
            .ok_or(StoreError::IncompleteEvidence)?
            .map_err(io_error)?
            .file_name();
        if !((first == OsStr::new(PACK_FILE) && second == OsStr::new(BODY_FILE))
            || (first == OsStr::new(BODY_FILE) && second == OsStr::new(PACK_FILE)))
            || names.next().is_some()
        {
            return Err(StoreError::CorruptEvidence);
        }
        for name in [PACK_FILE, BODY_FILE] {
            let file = pack
                .open_pinned_file(OsStr::new(name), PinnedPrivateFileAccess::ReadOnly)
                .map_err(io_error)?;
            file.verify().map_err(io_error)?;
        }
        pack.verify_path().map_err(io_error)?;
        self.state.verify_path().map_err(io_error)?;
        lease.verify()?;
        Ok(lease)
    }

    /// ZERO new grant/allowance. Fresh original loose/unknown accounting plus
    /// current complete typed pack maxima must still fit unchanged policy.
    pub(super) fn verify_existing_live_pack(
        &self,
        lease: &RecoveryAdmissionLease,
        accounting: &mut CompleteTypedAccounting,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<(), StoreError> {
        lease.verify()?;
        self.state.verify_path().map_err(io_error)?;
        if lease._state.identity() != self.state.identity()
            || lease.reserved != (0, 0)
            || lease.migration.is_some()
            || lease._lock.metadata().map_err(io_error)?.len() != 0
            || !accounting.has_import_seal()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let parent = pinned_parent(&self.state)?;
        let root =
            PrivateDirectory::open_under(&parent, OsStr::new(V2_STORE_ROOT)).map_err(io_error)?;
        if root.identity() != lease._root.identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        let pack_usage = self.observed_pack_usage(&mut PackObservation::Typed {
            accounting,
            usage,
            bodies,
        })?;
        let v2 = SnapshotStore::accounted_state_usage_while_locked(
            Arc::clone(&self.state),
            Arc::clone(&self.protector),
            self.policy,
        )?;
        let legacy = legacy_recovery_usage(&self.state, self.policy)?;
        let retained = (
            legacy
                .0
                .checked_add(pack_usage.0)
                .ok_or(StoreError::Quota)?,
            legacy
                .1
                .checked_add(pack_usage.1)
                .ok_or(StoreError::Quota)?,
        );
        check_combined_usage(v2, retained, (0, 0), self.policy)?;
        if self.observed_pack_usage(&mut PackObservation::Typed {
            accounting,
            usage,
            bodies,
        })? != pack_usage
        {
            return Err(StoreError::IncompleteEvidence);
        }
        root.verify_path().map_err(io_error)?;
        lease.verify()?;
        self.state.verify_path().map_err(io_error)
    }

    /// Physical state-directory identity only; not account or upload authority.
    pub fn state_identity(&self) -> raiun_control_windows::PinnedFileIdentity {
        self.state.identity()
    }

    pub fn new(
        state: Arc<PrivateDirectory>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
    ) -> Result<Self, StoreError> {
        Self::new_admitted(RecoveryStateRoot::modern(state), protector, policy)
    }

    pub(crate) fn new_admitted(
        state: Arc<RecoveryStateRoot>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
    ) -> Result<Self, StoreError> {
        policy.validate()?;
        state.verify_path().map_err(io_error)?;
        Ok(Self {
            state,
            protector,
            policy,
        })
    }

    pub fn try_reserve(
        &self,
        scope: &EditJournalScope,
        additional_bytes: u64,
        additional_entries: usize,
    ) -> Result<RecoveryAdmissionLease, StoreError> {
        self.reserve_locked(Some(scope), additional_bytes, additional_entries)
    }

    /// Catalog/probe initialization precedes discovery of a Space scope.
    /// Account-independent quota accounting supplies no dispatch authority.
    pub(crate) fn try_reserve_unscoped(
        &self,
        additional_bytes: u64,
        additional_entries: usize,
    ) -> Result<RecoveryAdmissionLease, StoreError> {
        self.reserve_locked(None, additional_bytes, additional_entries)
    }

    fn reserve_locked(
        &self,
        scope: Option<&EditJournalScope>,
        additional_bytes: u64,
        additional_entries: usize,
    ) -> Result<RecoveryAdmissionLease, StoreError> {
        if let Some(owner) =
            crate::streamed_store::sqlite_recovery_runtime::installed_for(self.state.identity())
        {
            let mut lease = self.lock_existing_quota()?;
            let external =
                sqlite_external_usage_while_locked(&self.state, &self.protector, self.policy)?;
            check_combined_usage(
                owner.admission_usage()?,
                external,
                (additional_bytes, additional_entries),
                self.policy,
            )?;
            lease.verify()?;
            lease.reserved = (additional_bytes, additional_entries);
            return Ok(lease);
        }
        // Packed (format-3 Live) state: the SAME original full inventory, with
        // the complete typed pack charge observed under the installed owner.
        // Scoped v2 usage is part of that typed charge; the loose v2 tree is
        // frozen and still charged by accounted_state_usage_while_locked.
        #[cfg(windows)]
        if let Some(owner) =
            crate::streamed_store::packed_runtime_directory::installed_for(self.state.identity())
        {
            let _ = scope;
            return owner.reserve_external(self, additional_bytes, additional_entries);
        }
        self.reserve_with_pack(scope, additional_bytes, additional_entries, None)
    }

    /// Called ONLY by the installed packed owner while it holds its own
    /// mutex and borrows its complete typed accounting (no recursion into
    /// routed stores: loose usage and legacy usage are read unrouted).
    pub(super) fn reserve_with_typed_pack(
        &self,
        accounting: &mut CompleteTypedAccounting,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        additional_bytes: u64,
        additional_entries: usize,
    ) -> Result<RecoveryAdmissionLease, StoreError> {
        self.reserve_with_pack(
            None,
            additional_bytes,
            additional_entries,
            Some(PackObservation::Typed {
                accounting,
                usage,
                bodies,
            }),
        )
    }

    /// No directory or ledger file may be created before this complete fresh
    /// inventory has admitted the fixed bootstrap maximum under quota.lock.
    #[expect(
        dead_code,
        reason = "Retained for the legacy pack migration path outside normal SQLite admission"
    )]
    pub(super) fn try_reserve_journal_creation(&self) -> Result<CreationCapacityLease, StoreError> {
        let lease = self.reserve_locked(None, BOOTSTRAP_BYTES, BOOTSTRAP_ENTRIES)?;
        CreationCapacityLease::from_admission(BootstrapAdmission {
            lease,
            policy: self.policy,
        })
    }

    /// Reject deterministic byte/entry exhaustion BEFORE creating V3 files or
    /// writing its first Registry witness. Whole observed migration plus fixed
    /// bootstrap is admitted jointly by the actual original quota inventory.
    pub(super) fn try_reserve_migration_creation(
        &self,
        plan: &ObservedMigrationPlan,
        exemption: Option<&crate::recovery_compaction_marker::CompactionImportExemption>,
    ) -> Result<CreationCapacityLease, StoreError> {
        let maximum = self.require_migration_plan(plan)?;
        plan.verify_native_sources()?;
        let bytes = BOOTSTRAP_BYTES
            .checked_add(maximum.physical_bytes)
            .and_then(|n| n.checked_add(maximum.reservation_bytes))
            .ok_or(StoreError::Quota)?;
        let entries = BOOTSTRAP_ENTRIES
            .checked_add(maximum.entries)
            .ok_or(StoreError::Quota)?;
        let mut lease = match exemption {
            None => self.reserve_locked(None, bytes, entries)?,
            Some(exemption) => {
                self.verify_import_exemption(exemption, plan)?;
                self.reserve_with_pack_rule(None, bytes, entries, None, true)?
            }
        };
        plan.verify_native_sources()?;
        lease.verify()?;
        require_pack_absent(&self.state)?;
        lease.migration = Some(MigrationPreAdmission {
            context: plan.context(),
            plan_nonce: plan.nonce(),
            source_commitment: plan.source_commitment(),
            maximum,
        });
        CreationCapacityLease::from_admission(BootstrapAdmission {
            lease,
            policy: self.policy,
        })
    }

    /// Consume the SAME native-plan-bound preadmission after the witnessed
    /// header. Full fresh post-header inventory checks BOOT (now present) plus
    /// the SAME grant bound, not a second grant or additional reservation.
    pub(super) fn try_bind_pre_admitted_migration(
        &self,
        mut lease: RecoveryAdmissionLease,
        plan: &ObservedMigrationPlan,
        accounting: &mut CompleteTypedAccounting,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        exemption: Option<&crate::recovery_compaction_marker::CompactionImportExemption>,
    ) -> Result<FreshPackCapacity, StoreError> {
        lease.verify_bootstrap_reservation()?;
        if let Some(exemption) = exemption {
            self.verify_import_exemption(exemption, plan)?;
        }
        let maximum = self.require_migration_plan(plan)?;
        let proof = lease
            .migration
            .take()
            .ok_or(StoreError::IncompleteEvidence)?;
        if proof.context != plan.context()
            || proof.plan_nonce != plan.nonce()
            || proof.source_commitment != plan.source_commitment()
            || proof.maximum != maximum
            || usage.context() != proof.context
            || usage.head().sequence() != 0
            || accounting.context() != proof.context
            || accounting.head() != usage.head()
            || usage.bootstrap_descriptor()?.planned_source_commitment() != proof.source_commitment
        {
            return Err(StoreError::IncompleteEvidence);
        }
        plan.verify_native_sources()?;
        let bytes = maximum
            .physical_bytes
            .checked_add(maximum.reservation_bytes)
            .ok_or(StoreError::Quota)?;
        let lease = self.complete_locked_reservation(
            lease,
            None,
            bytes,
            maximum.entries,
            Some(PackObservation::Typed {
                accounting,
                usage,
                bodies,
            }),
            exemption.is_some(),
        )?;
        plan.verify_native_sources()?;
        let mut capacity = self.bind_typed_capacity(lease, accounting, usage, bodies, maximum)?;
        capacity.migration = Some(proof);
        capacity.require_pre_admitted_migration(plan)?;
        Ok(capacity)
    }

    /// The exemption must name THIS plan's roster and the identity of the v2
    /// root now in the slot, the flag must be on, and no owner may be
    /// installed (only the startup migration consumes it).
    fn verify_import_exemption(
        &self,
        exemption: &crate::recovery_compaction_marker::CompactionImportExemption,
        plan: &ObservedMigrationPlan,
    ) -> Result<(), StoreError> {
        if exemption.roster() != plan.source_commitment() {
            return Err(StoreError::IncompleteEvidence);
        }
        self.verify_import_exemption_slot(exemption)
    }

    /// The unscoped lease that precedes the observation under the SAME
    /// compaction-import rule (frozen staged tree charged its real bytes,
    /// staged entries single-counted). Roster is re-checked by the caller
    /// against the observation and again by the creation reservation.
    pub(super) fn try_reserve_unscoped_compaction(
        &self,
        exemption: &crate::recovery_compaction_marker::CompactionImportExemption,
    ) -> Result<RecoveryAdmissionLease, StoreError> {
        self.verify_import_exemption_slot(exemption)?;
        self.reserve_with_pack_rule(None, 0, 0, None, true)
    }

    fn verify_import_exemption_slot(
        &self,
        exemption: &crate::recovery_compaction_marker::CompactionImportExemption,
    ) -> Result<(), StoreError> {
        if !crate::recovery_compaction_marker::COMPACTION_ENABLED
            || crate::streamed_store::packed_runtime_directory::installed_for(self.state.identity())
                .is_some()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let parent = pinned_parent(&self.state)?;
        let root =
            PrivateDirectory::open_under(&parent, OsStr::new(V2_STORE_ROOT)).map_err(io_error)?;
        let id = root.identity();
        if (id.volume_serial, id.file_index) != exemption.slot() {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    }

    fn require_migration_plan(&self, plan: &ObservedMigrationPlan) -> Result<Charge, StoreError> {
        let policy = plan.policy();
        if plan.original_state() != self.state.identity()
            || plan.context().original_state() != self.state.identity()
            || (
                policy.max_content_bytes,
                policy.max_state_bytes,
                policy.max_entries,
                policy.max_metadata_bytes_per_scan,
            ) != (
                self.policy.max_content_bytes,
                self.policy.max_state_bytes,
                self.policy.max_entries,
                self.policy.max_metadata_bytes_per_scan,
            )
        {
            return Err(StoreError::IncompleteEvidence);
        }
        migration_capacity(plan)
    }

    /// Header-only bridge until the typed authenticated escrow/liability fold
    /// exists. A physical head alone must never imply zero outstanding claims.
    #[expect(
        dead_code,
        reason = "Retained for the legacy pack migration path outside normal SQLite admission"
    )]
    pub(super) fn try_reserve_header_pack(
        &self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut OwnedExclusiveLedgerFile,
        additional_bytes: u64,
        additional_entries: usize,
    ) -> Result<RecoveryAdmissionLease, StoreError> {
        self.reserve_with_pack(
            None,
            additional_bytes,
            additional_entries,
            Some(PackObservation::Header { usage, bodies }),
        )
    }

    /// Every new allowance still performs the original loose/unknown full
    /// inventory under the original lock. Permanent pack maxima are included
    /// exactly once, with no second charge of their materialized bytes.
    pub(super) fn try_reserve_typed_pack(
        &self,
        accounting: &mut CompleteTypedAccounting,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        additional: Charge,
    ) -> Result<FreshPackCapacity, StoreError> {
        let bytes = additional
            .physical_bytes
            .checked_add(additional.reservation_bytes)
            .ok_or(StoreError::Quota)?;
        let lease = self.reserve_with_pack(
            None,
            bytes,
            additional.entries,
            Some(PackObservation::Typed {
                accounting,
                usage,
                bodies,
            }),
        )?;
        self.bind_typed_capacity(lease, accounting, usage, bodies, additional)
    }

    /// Stronger migration transfer: retain the actual bootstrap OS lock and
    /// rerun the COMPLETE original inventory before extending the reservation.
    /// This does not recursively acquire quota.lock or reuse old usage counts.
    #[expect(
        dead_code,
        reason = "Retained for the legacy pack migration path outside normal SQLite admission"
    )]
    pub(super) fn try_reserve_typed_pack_retained(
        &self,
        lease: RecoveryAdmissionLease,
        accounting: &mut CompleteTypedAccounting,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        additional: Charge,
    ) -> Result<FreshPackCapacity, StoreError> {
        let bytes = additional
            .physical_bytes
            .checked_add(additional.reservation_bytes)
            .ok_or(StoreError::Quota)?;
        let lease = self.complete_locked_reservation(
            lease,
            None,
            bytes,
            additional.entries,
            Some(PackObservation::Typed {
                accounting,
                usage,
                bodies,
            }),
            false,
        )?;
        self.bind_typed_capacity(lease, accounting, usage, bodies, additional)
    }

    fn bind_typed_capacity(
        &self,
        lease: RecoveryAdmissionLease,
        accounting: &mut CompleteTypedAccounting,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
        additional: Charge,
    ) -> Result<FreshPackCapacity, StoreError> {
        let mut capacity = FreshPackCapacity {
            lease,
            context: accounting.context(),
            head: accounting.head(),
            key_commitment: accounting.key_commitment(),
            live_owner_nonce: accounting.live_owner_nonce(),
            reserved: additional,
            policy: self.policy,
            held: false,
            migration: None,
        };
        capacity.reverify(accounting, usage, bodies)?;
        Ok(capacity)
    }

    fn reserve_with_pack(
        &self,
        scope: Option<&EditJournalScope>,
        additional_bytes: u64,
        additional_entries: usize,
        pack: Option<PackObservation<'_, '_>>,
    ) -> Result<RecoveryAdmissionLease, StoreError> {
        self.reserve_with_pack_rule(scope, additional_bytes, additional_entries, pack, false)
    }

    fn reserve_with_pack_rule(
        &self,
        scope: Option<&EditJournalScope>,
        additional_bytes: u64,
        additional_entries: usize,
        pack: Option<PackObservation<'_, '_>>,
        exempt_v2_entries: bool,
    ) -> Result<RecoveryAdmissionLease, StoreError> {
        self.state.verify_path().map_err(io_error)?;
        if pack.is_none() {
            require_pack_absent(&self.state)?;
        }
        let parent = pinned_parent(&self.state)?;
        let root = Arc::new(
            PrivateDirectory::create_or_open_under(&parent, OsStr::new(V2_STORE_ROOT))
                .map_err(io_error)?,
        );
        // Persistent create-only lock. Never remove, rename, replace or repair.
        if let Ok((file, _)) = root.create_new_file(OsStr::new(V2_QUOTA_LOCK)) {
            file.sync_all().map_err(io_error)?;
            drop(file);
        }
        // A concurrent immutable lock owner may make CREATE_NEW report a
        // sharing error before an existence error. Accept no error as proof:
        // only the following protected immutable open admits an existing
        // entry. Missing/wrong-policy/reparse entries still fail closed.
        let mut lock = root
            .open_owned_immutable_file(OsStr::new(V2_QUOTA_LOCK))
            .map_err(crate::streamed_store::quota_lock_open_error)?;
        if lock.metadata().map_err(io_error)?.len() != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        crate::streamed_store::release_parked_quota();
        lock.try_lock_exclusive()
            .map_err(crate::streamed_store::lock_error)?;
        lock.verify().map_err(io_error)?;
        root.verify_path().map_err(io_error)?;
        self.state.verify_path().map_err(io_error)?;
        self.complete_locked_reservation(
            RecoveryAdmissionLease {
                _lock: lock,
                _root: root,
                _state: Arc::clone(&self.state),
                _store: None,
                reserved: (0, 0),
                migration: None,
            },
            scope,
            additional_bytes,
            additional_entries,
            pack,
            exempt_v2_entries,
        )
    }

    fn complete_locked_reservation(
        &self,
        mut lease: RecoveryAdmissionLease,
        scope: Option<&EditJournalScope>,
        additional_bytes: u64,
        additional_entries: usize,
        mut pack: Option<PackObservation<'_, '_>>,
        exempt_v2_entries: bool,
    ) -> Result<RecoveryAdmissionLease, StoreError> {
        lease.verify()?;
        self.state.verify_path().map_err(io_error)?;
        if lease._state.identity() != self.state.identity()
            || lease._lock.metadata().map_err(io_error)?.len() != 0
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let parent = pinned_parent(&self.state)?;
        let root =
            PrivateDirectory::open_under(&parent, OsStr::new(V2_STORE_ROOT)).map_err(io_error)?;
        if root.identity() != lease._root.identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        // Never let an old/standalone writer silently ignore even a partial
        // v3 tree. Only the borrow-scoped, witnessed physical owner may enter.
        let pack_usage = match pack.as_mut() {
            Some(observation) => self.observed_pack_usage(observation)?,
            None => {
                require_pack_absent(&self.state)?;
                (0, 0)
            }
        };
        let store = scope
            .map(|scope| {
                SnapshotStore::create_or_open_admitted(
                    Arc::clone(&self.state),
                    scope.clone(),
                    Arc::clone(&self.protector),
                    self.policy,
                )
            })
            .transpose()?;
        // These helpers deliberately do NOT reacquire quota.lock or include
        // legacy usage. No fabricated Space scope is used for initialization.
        let v2 = if let Some(store) = &store {
            store.accounted_usage_while_locked()?
        } else {
            SnapshotStore::accounted_state_usage_while_locked(
                Arc::clone(&self.state),
                Arc::clone(&self.protector),
                self.policy,
            )?
        };
        let legacy = legacy_recovery_usage(&self.state, self.policy)?;
        let legacy = (
            legacy
                .0
                .checked_add(pack_usage.0)
                .ok_or(StoreError::Quota)?,
            legacy
                .1
                .checked_add(pack_usage.1)
                .ok_or(StoreError::Quota)?,
        );
        // Single-count compaction import (owner decision): ONLY when the caller
        // passed a verified marker-derived exemption, (1) the staged loose
        // ENTRIES are not added to the new pack's entries and (2) the frozen,
        // completed staged tree is charged its ACTUAL file bytes (no
        // per-`.reserve` reservation re-charge). The new pack and legacy are
        // summed in full. Every other caller passes `false` (today's rule).
        let v2 = if exempt_v2_entries && store.is_none() {
            let frozen = SnapshotStore::accounted_frozen_import_usage_while_locked(
                Arc::clone(&self.state),
                Arc::clone(&self.protector),
                self.policy,
            )?;
            crate::recovery_pack_runtime::native_note_detail(
                "compaction_import_reservation",
                Some(format!(
                    "entries_counted={} entries_without_exemption={} bytes={} \
                     bytes_without_exemption={}",
                    legacy.1.saturating_add(additional_entries),
                    v2.1.saturating_add(legacy.1)
                        .saturating_add(additional_entries),
                    frozen
                        .0
                        .saturating_add(legacy.0)
                        .saturating_add(additional_bytes),
                    v2.0.saturating_add(legacy.0)
                        .saturating_add(additional_bytes)
                )),
            );
            (frozen.0, 0)
        } else if exempt_v2_entries {
            return Err(StoreError::IncompleteEvidence);
        } else {
            v2
        };
        check_combined_usage(
            v2,
            legacy,
            (additional_bytes, additional_entries),
            self.policy,
        )?;
        lease.verify()?;
        self.state.verify_path().map_err(io_error)?;
        if let Some(observation) = pack.as_mut() {
            if self.observed_pack_usage(observation)? != pack_usage {
                return Err(StoreError::IncompleteEvidence);
            }
        } else {
            require_pack_absent(&self.state)?;
        }
        lease._store = store;
        lease.reserved = (additional_bytes, additional_entries);
        lease.verify()?;
        Ok(lease)
    }

    fn observed_pack_usage(
        &self,
        observation: &mut PackObservation<'_, '_>,
    ) -> Result<(u64, usize), StoreError> {
        match observation {
            PackObservation::Header { usage, bodies } => self.header_pack_usage(usage, bodies),
            PackObservation::Typed {
                accounting,
                usage,
                bodies,
            } => {
                self.state.verify_path().map_err(io_error)?;
                accounting.reverify(usage, bodies)?;
                if accounting.context().original_state() != self.state.identity() {
                    return Err(StoreError::IncompleteEvidence);
                }
                let bootstrap = usage.bootstrap_descriptor()?;
                if bootstrap.original_state() != self.state.identity()
                    || bootstrap.bodies_native_identity() != bodies.identity()
                    || bootstrap.bootstrap_bytes() != BOOTSTRAP_BYTES
                    || bootstrap.bootstrap_entries() != BOOTSTRAP_ENTRIES
                    || bootstrap.witness_bytes() != crate::recovery_escrow::WITNESS_BYTES
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                let parent = pinned_parent(&self.state)?;
                let directory = PrivateDirectory::open_under(&parent, OsStr::new(PACK_ROOT))
                    .map_err(io_error)?;
                let mut names = std::fs::read_dir(directory.path()).map_err(io_error)?;
                let first = names
                    .next()
                    .ok_or(StoreError::IncompleteEvidence)?
                    .map_err(io_error)?
                    .file_name();
                let second = names
                    .next()
                    .ok_or(StoreError::IncompleteEvidence)?
                    .map_err(io_error)?
                    .file_name();
                if !((first == OsStr::new(PACK_FILE) && second == OsStr::new(BODY_FILE))
                    || (first == OsStr::new(BODY_FILE) && second == OsStr::new(PACK_FILE)))
                    || names.next().is_some()
                {
                    return Err(StoreError::CorruptEvidence);
                }
                for (name, expected) in [
                    (PACK_FILE, usage.native_file_identity()),
                    (BODY_FILE, bodies.identity()),
                ] {
                    let file = directory
                        .open_pinned_file(OsStr::new(name), PinnedPrivateFileAccess::ReadOnly)
                        .map_err(io_error)?;
                    if file.identity() != expected {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    file.verify().map_err(io_error)?;
                }
                accounting.reverify(usage, bodies)?;
                directory.verify_path().map_err(io_error)?;
                self.state.verify_path().map_err(io_error)?;
                let charge = accounting.capacity_charge()?;
                Ok((
                    charge
                        .physical_bytes
                        .checked_add(charge.reservation_bytes)
                        .ok_or(StoreError::Quota)?,
                    charge.entries,
                ))
            }
        }
    }

    fn header_pack_usage(
        &self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut OwnedExclusiveLedgerFile,
    ) -> Result<(u64, usize), StoreError> {
        usage.reverify()?;
        let bootstrap = usage.bootstrap_descriptor()?;
        if usage.original_state() != self.state.identity()
            || usage.head().sequence() != 0
            || bodies.checked_len().map_err(io_error)? != 0
        {
            return Err(StoreError::IncompleteEvidence);
        }
        if bootstrap.original_state() != self.state.identity()
            || bootstrap.bodies_native_identity() != bodies.identity()
            || bootstrap.bootstrap_bytes() != BOOTSTRAP_BYTES
            || bootstrap.bootstrap_entries() != BOOTSTRAP_ENTRIES
            || bootstrap.witness_bytes() != crate::recovery_escrow::WITNESS_BYTES
            || usage.initial_frame_length() != usage.physical_bytes()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let parent = pinned_parent(&self.state)?;
        let directory =
            PrivateDirectory::open_under(&parent, OsStr::new(PACK_ROOT)).map_err(io_error)?;
        let mut names = std::fs::read_dir(directory.path()).map_err(io_error)?;
        let first = names
            .next()
            .ok_or(StoreError::IncompleteEvidence)?
            .map_err(io_error)?
            .file_name();
        let second = names
            .next()
            .ok_or(StoreError::IncompleteEvidence)?
            .map_err(io_error)?
            .file_name();
        if !((first == OsStr::new(PACK_FILE) && second == OsStr::new(BODY_FILE))
            || (first == OsStr::new(BODY_FILE) && second == OsStr::new(PACK_FILE)))
            || names.next().is_some()
        {
            return Err(StoreError::CorruptEvidence);
        }
        let file = directory
            .open_pinned_file(OsStr::new(PACK_FILE), PinnedPrivateFileAccess::ReadOnly)
            .map_err(io_error)?;
        if file.identity() != usage.native_file_identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        file.verify().map_err(io_error)?;
        let body_file = directory
            .open_pinned_file(OsStr::new(BODY_FILE), PinnedPrivateFileAccess::ReadOnly)
            .map_err(io_error)?;
        if body_file.identity() != bodies.identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        body_file.verify().map_err(io_error)?;
        if bodies.checked_len().map_err(io_error)? != 0 {
            return Err(StoreError::IncompleteEvidence);
        }
        usage.reverify()?;
        directory.verify_path().map_err(io_error)?;
        self.state.verify_path().map_err(io_error)?;
        // Header-only state retains the ENTIRE original header+slot prepaid
        // maximum, including unused bootstrap margin. Physical head length is
        // not a refund and cannot mint a second allowance from that margin.
        if usage.physical_bytes()
            > raiun_control_windows::OwnedExclusiveLedgerFile::MAX_IO_BYTES as u64
        {
            return Err(StoreError::Quota);
        }
        Ok((BOOTSTRAP_BYTES, BOOTSTRAP_ENTRIES))
    }
}

/// Read the original loose and dedicated legacy stores under the SAME
/// retained native quota lease used by both backends. The already verified
/// immutable packed predecessor is the duplicate source of the SQLite import
/// and is not charged here. Open neither routed v2 nor SQLite recursively.
pub(crate) fn sqlite_external_usage_while_locked(
    state: &Arc<RecoveryStateRoot>,
    protector: &Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
) -> Result<(u64, usize), StoreError> {
    let (loose, legacy) = crate::recovery_checkpoint_timing::measure_owner(
        crate::recovery_checkpoint_timing::OwnerCost::ExternalUsage,
        || -> Result<_, StoreError> {
            let loose = SnapshotStore::accounted_state_usage_while_locked(
                Arc::clone(state),
                Arc::clone(protector),
                policy,
            )?;
            Ok((loose, legacy_recovery_usage(state, policy)?))
        },
    )?;
    Ok((
        loose.0.checked_add(legacy.0).ok_or(StoreError::Quota)?,
        loose.1.checked_add(legacy.1).ok_or(StoreError::ScanLimit)?,
    ))
}

pub(super) fn require_pack_absent(state: &Arc<RecoveryStateRoot>) -> Result<(), StoreError> {
    require_legacy_writes(state)
}

/// Fail-closed legacy mutation fence, never read/import authority. The caller
/// still needs its normal quota/owner exclusion through the actual mutation;
/// an absence observation is not a lease against concurrent format cutover.
/// Every invocation retains the original full state path/private policy and
/// identity proof, then requires BOTH a no-follow private-child open reporting
/// NotFound and an independent no-follow metadata absence observation.
pub(crate) fn require_legacy_writes(state: &RecoveryStateRoot) -> Result<(), StoreError> {
    state.verify_path().map_err(io_error)?;
    let parent = PinnedDirectory::open(state.path()).map_err(io_error)?;
    if parent.identity() != state.identity() {
        return Err(StoreError::CorruptEvidence);
    }
    match PrivateDirectory::open_under(&parent, OsStr::new(PACK_ROOT)) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        _ => return Err(StoreError::IncompleteEvidence),
    }
    match std::fs::symlink_metadata(state.path().join(PACK_ROOT)) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        _ => return Err(StoreError::IncompleteEvidence),
    }
    parent.verify_path().map_err(io_error)?;
    state.verify_path().map_err(io_error)
}

fn check_combined_usage(
    v2: (u64, usize),
    legacy: (u64, usize),
    additional: (u64, usize),
    policy: StorePolicy,
) -> Result<(), StoreError> {
    let bytes =
        v2.0.checked_add(legacy.0)
            .and_then(|n| n.checked_add(additional.0))
            .ok_or(StoreError::Quota)?;
    let entries =
        v2.1.checked_add(legacy.1)
            .and_then(|n| n.checked_add(additional.1))
            .ok_or(StoreError::Quota)?;
    if bytes > policy.max_state_bytes || entries > policy.max_entries {
        return Err(StoreError::Quota);
    }
    Ok(())
}

/// Metadata-only sizes/counts of known legacy recovery roots. Call under the
/// state's v2 quota.lock to serialize cooperating recovery writers. No body is
/// read/decrypted and an unknown file is charged, never adopted as healthy.
pub(crate) fn legacy_recovery_usage(
    state: &Arc<RecoveryStateRoot>,
    policy: StorePolicy,
) -> Result<(u64, usize), StoreError> {
    policy.validate()?;
    state.verify_path().map_err(io_error)?;
    let parent = pinned_parent(state)?;
    let mut usage = Usage {
        bytes: 0,
        entries: 0,
        policy,
    };
    for (name, scopes_allowed) in [(LEGACY_JOURNAL, true), (LEGACY_SCOPES, false)] {
        let root = match LegacyRecoveryMetadataDirectory::open_under(&parent, OsStr::new(name)) {
            Ok(root) => Arc::new(root),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                // Only an actually absent direct entry is empty. An existing
                // dangling reparse point or malformed root remains a refusal.
                match std::fs::symlink_metadata(state.path().join(name)) {
                    Err(absent) if absent.kind() == io::ErrorKind::NotFound => continue,
                    _ => return Err(StoreError::CorruptEvidence),
                }
            }
            Err(_) => return Err(StoreError::CorruptEvidence),
        };
        usage.charge(0)?; // charge the retained known root itself as one entry
        scan_directory(&root, scopes_allowed, &mut usage)?;
    }
    spool_usage(state, &mut usage)?;
    state.verify_path().map_err(io_error)?;
    Ok((usage.bytes, usage.entries))
}

/// Charge the packed spool root, every child entry and its current length
/// (in-flight or crash-leftover). No-follow metadata only; nothing is read,
/// adopted or deleted. Any non-file child or reparse refuses.
fn spool_usage(state: &Arc<RecoveryStateRoot>, usage: &mut Usage) -> Result<(), StoreError> {
    let path = state.path().join(SPOOL_ROOT);
    match std::fs::symlink_metadata(&path) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(_) => return Err(StoreError::CorruptEvidence),
        Ok(metadata) if !metadata.is_dir() || metadata.file_type().is_symlink() => {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(_) => {}
    }
    usage.charge(0)?;
    for entry in std::fs::read_dir(&path).map_err(io_error)? {
        let entry = entry.map_err(io_error)?;
        let metadata = std::fs::symlink_metadata(entry.path()).map_err(io_error)?;
        if !metadata.is_file() || metadata.file_type().is_symlink() {
            return Err(StoreError::CorruptEvidence);
        }
        usage.charge(metadata.len())?;
    }
    Ok(())
}

fn scan_directory(
    directory: &Arc<LegacyRecoveryMetadataDirectory>,
    scopes_allowed: bool,
    usage: &mut Usage,
) -> Result<(), StoreError> {
    directory.verify_path().map_err(io_error)?;
    for entry in std::fs::read_dir(directory.path()).map_err(io_error)? {
        // Charge work/count before metadata opens. No unbounded name collection.
        usage.charge(0)?;
        let name = entry.map_err(io_error)?.file_name();
        match directory.open_child_directory(&name) {
            Ok(child) => {
                // Journal permits exactly one scope-directory level. Unknown
                // directories/deeper trees never disappear from accounting.
                let scope_name = name.to_str().ok_or(StoreError::CorruptEvidence)?;
                if !scopes_allowed || !valid_scope_key(scope_name) {
                    return Err(StoreError::CorruptEvidence);
                }
                scan_directory(&Arc::new(child), false, usage)?;
            }
            Err(_) => {
                // Metadata-only no-read-data handle: current-owner, regular,
                // no-reparse, single-link and immutable while measured.
                // Legacy default file DACLs are not modern private-file authority.
                // Locks/stages/retained/unknown plain files all count alike.
                let bytes = directory
                    .file_length(&name)
                    .map_err(|_| StoreError::CorruptEvidence)?;
                usage.add_bytes(bytes)?;
            }
        }
    }
    directory.verify_path().map_err(io_error)
}

fn pinned_parent(directory: &Arc<RecoveryStateRoot>) -> Result<PinnedDirectory, StoreError> {
    directory.verify_path().map_err(io_error)?;
    let parent = PinnedDirectory::open(directory.path()).map_err(io_error)?;
    if parent.identity() != directory.identity() {
        return Err(StoreError::CorruptEvidence);
    }
    directory.verify_path().map_err(io_error)?;
    Ok(parent)
}
fn valid_scope_key(name: &str) -> bool {
    name.len() == 64
        && name
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn io_error(_: io::Error) -> StoreError {
    StoreError::Io
}
struct Usage {
    bytes: u64,
    entries: usize,
    policy: StorePolicy,
}
impl Usage {
    fn charge(&mut self, bytes: u64) -> Result<(), StoreError> {
        self.entries = self.entries.checked_add(1).ok_or(StoreError::ScanLimit)?;
        if self.entries > self.policy.max_entries {
            return Err(StoreError::ScanLimit);
        }
        self.add_bytes(bytes)
    }
    fn add_bytes(&mut self, bytes: u64) -> Result<(), StoreError> {
        self.bytes = self.bytes.checked_add(bytes).ok_or(StoreError::Quota)?;
        if self.bytes > self.policy.max_state_bytes {
            return Err(StoreError::Quota);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn policy() -> StorePolicy {
        StorePolicy {
            max_content_bytes: 1024,
            max_state_bytes: 1024 * 1024,
            max_entries: 100,
            max_metadata_bytes_per_scan: 1024 * 1024,
        }
    }
    #[test]
    fn combined_arithmetic_charges_all_sources_without_overflow_or_credit() {
        let p = policy();
        assert!(check_combined_usage((20, 2), (30, 3), (40, 4), p).is_ok());
        assert_eq!(
            check_combined_usage((p.max_state_bytes, 2), (1, 1), (0, 0), p),
            Err(StoreError::Quota)
        );
        assert_eq!(
            check_combined_usage((u64::MAX, 1), (1, 1), (0, 0), p),
            Err(StoreError::Quota)
        );
        assert_eq!(
            check_combined_usage((0, usize::MAX), (0, 1), (0, 0), p),
            Err(StoreError::Quota)
        );
        assert_eq!(
            check_combined_usage((0, 99), (0, 1), (0, 1), p),
            Err(StoreError::Quota)
        );
    }

    fn fixture() -> Arc<PrivateDirectory> {
        // Keep the unique fixture on success and failure; no user state or
        // production DPAPI is used and no cleanup is implied by this test.
        let path = tempfile::tempdir().unwrap().keep();
        let parent = PinnedDirectory::open(&path).unwrap();
        Arc::new(PrivateDirectory::create_or_open_under(&parent, OsStr::new("state")).unwrap())
    }
    fn child(parent: &Arc<PrivateDirectory>, name: &str) -> Arc<PrivateDirectory> {
        Arc::new(
            PrivateDirectory::create_or_open_under(
                &PinnedDirectory::open(parent.path()).unwrap(),
                OsStr::new(name),
            )
            .unwrap(),
        )
    }
    fn blob(directory: &Arc<PrivateDirectory>, name: &str, bytes: &[u8]) {
        use std::io::Write;
        let (mut file, _) = directory.create_new_file(OsStr::new(name)).unwrap();
        file.write_all(bytes).unwrap();
        file.sync_all().unwrap();
    }
    struct NoCrypto;
    impl EditRecordProtector for NoCrypto {
        fn seal(&self, _: &[u8], _: &[u8]) -> Result<Vec<u8>, crate::JournalError> {
            panic!("empty-v2 metadata quota must not seal bodies")
        }
        fn open(&self, _: &[u8], _: &[u8]) -> Result<Vec<u8>, crate::JournalError> {
            panic!("legacy size accounting must not decrypt bodies")
        }
    }
    fn scope() -> EditJournalScope {
        EditJournalScope {
            profile_id: "synthetic".into(),
            server_origin: "https://cloud.example.test".into(),
            account_subject: "account-a".into(),
            space_id: "personal-a".into(),
            root_resource_id: "root-a".into(),
            root_volume_serial: 7,
            root_file_index: 11,
        }
    }

    #[test]
    #[ignore = "opt-in native Windows private metadata accounting fixture; no production state, no crypto, retained fixture"]
    fn legacy_accounting_charges_retained_stages_locks_and_unknown_plain_files() {
        let state = fixture();
        assert_eq!(
            legacy_recovery_usage(&RecoveryStateRoot::modern(Arc::clone(&state)), policy())
                .unwrap(),
            (0, 0)
        );
        let journal = child(&state, LEGACY_JOURNAL);
        let scope = child(&journal, &"a".repeat(64));
        blob(&scope, "record.body", b"1234567");
        blob(&scope, ".stage-retained", b"12345678901");
        blob(&scope, "dispatch.lock", b"");
        blob(&journal, "unknown-retained", b"123");
        let catalogs = child(&state, LEGACY_SCOPES);
        blob(&catalogs, "unknown-file", b"12345");
        assert_eq!(
            legacy_recovery_usage(&RecoveryStateRoot::modern(Arc::clone(&state)), policy())
                .unwrap(),
            (26, 8)
        );
        let mut few_entries = policy();
        few_entries.max_entries = 4;
        assert_eq!(
            legacy_recovery_usage(&RecoveryStateRoot::modern(Arc::clone(&state)), few_entries),
            Err(StoreError::ScanLimit)
        );
        blob(&catalogs, "quota-file", &[0; 64]);
        let mut low = policy();
        low.max_state_bytes = 64;
        assert_eq!(
            legacy_recovery_usage(&RecoveryStateRoot::modern(Arc::clone(&state)), low),
            Err(StoreError::Quota)
        );
        let _unexpected = child(&scope, "unexpected-depth");
        assert_eq!(
            legacy_recovery_usage(&RecoveryStateRoot::modern(Arc::clone(&state)), policy()),
            Err(StoreError::CorruptEvidence)
        );
    }

    #[test]
    #[ignore = "opt-in native Windows persistent quota lock fixture; no production state, retained fixture"]
    fn coordinator_keeps_one_lock_identity_and_nonblocking_cross_owner_exclusion() {
        let state = fixture();
        let protector: Arc<dyn EditRecordProtector> = Arc::new(NoCrypto);
        let coordinator = RecoveryAdmission::new(state, protector, policy()).unwrap();
        let first = coordinator.try_reserve(&scope(), 1, 1).unwrap();
        let identity = first._lock.identity();
        assert!(matches!(
            coordinator.try_reserve(&scope(), 1, 1),
            Err(StoreError::Busy)
        ));
        drop(first);
        let second = coordinator.try_reserve(&scope(), 1, 1).unwrap();
        assert_eq!(identity, second._lock.identity());
        drop(second);
        assert!(
            coordinator
                .try_reserve(&scope(), policy().max_state_bytes, 0)
                .is_ok()
        );
        // No body reservation has been consumed/published by this fixture, so
        // the retained zero-byte lock costs one entry and zero bytes.
        assert!(matches!(
            coordinator.try_reserve(&scope(), 0, policy().max_entries),
            Err(StoreError::Quota)
        ));
        assert!(matches!(
            coordinator.try_reserve(&scope(), u64::MAX, 0),
            Err(StoreError::Quota)
        ));
    }

    #[test]
    #[ignore = "opt-in native Windows private hard-link and catalog-depth refusal; retained fixture"]
    fn legacy_accounting_refuses_hardlink_aliases_and_flat_catalog_subdirectories() {
        let state = fixture();
        let catalogs = child(&state, LEGACY_SCOPES);
        blob(&catalogs, "plain", b"accounted ciphertext bytes");
        std::fs::hard_link(
            catalogs.path().join("plain"),
            state.path().join("external-alias"),
        )
        .unwrap();
        assert_eq!(
            legacy_recovery_usage(&RecoveryStateRoot::modern(Arc::clone(&state)), policy()),
            Err(StoreError::CorruptEvidence)
        );
        let second = fixture();
        let catalogs = child(&second, LEGACY_SCOPES);
        let _unexpected = child(&catalogs, "a-child-directory");
        assert_eq!(
            legacy_recovery_usage(&RecoveryStateRoot::modern(Arc::clone(&second)), policy()),
            Err(StoreError::CorruptEvidence)
        );
    }
}
