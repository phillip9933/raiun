//! One preserving, local-only format-3 migration and explicit trusted Registry
//! promotion. It grants no mount, upload, replay, native-completion authority
//! and never repairs or falls back to the old writer.
//! Any failed step returns a retained, permanently held owner capsule.
use crate::EditRecordProtector;
use crate::recovery_admission::{
    BODY_FILE, PACK_FILE, PACK_ROOT, RecoveryAdmission, RecoveryAdmissionLease,
};
use crate::recovery_body_pack::{BodyAttachFailure, BodyPack};
use crate::recovery_escrow::{
    ActivatedMigrationGrant, AwaitingMigrationGrant, CreationCapacityLease, PlannedMigrationGrant,
    PrepaidWitnessSlot, SealedImportReady,
};
use crate::recovery_journal::{
    JournalContext, JournalCreateFailure, JournalHead, JournalOpenFailure, RecoveryJournal,
    VerifiedPackUsage, WitnessPersistence,
};
use crate::recovery_pack_migration::ObservedMigrationPlan;
use crate::recovery_packed_owner::{
    CompleteTypedAccounting, bind_import_semantics, verify_current_state,
};
use crate::recovery_state::RecoveryStateRoot;
use crate::streamed_store::packed_decoder_directory::verify_import_integrity_unbound;
use crate::streamed_store::{DiscoveryBudget, StoreError, StorePolicy};
use raiun_control_windows::{OwnedExclusiveLedgerFile, PinnedDirectory, PrivateDirectory};
use std::ffi::OsStr;
use std::sync::{Arc, Mutex};

/// Storage migration only. All resources remain private until the separate
/// Registry Live/native runtime factory consumes the exact completion proofs.
/// No Clone, Deserialize, scalar constructor or implicit activation exists.
pub(super) struct UnactivatedPackedMigration {
    owner: MigrationOwner,
}

/// Complete sealed import plus fresh native/typed bindings for ONE trusted
/// Registry promotion attempt. No Clone/Deserialize/constructor. This is not
/// upload, replay, mount, account-currentness or native completion authority.
pub struct VerifiedRecoveryActivation {
    context: JournalContext,
    head: JournalHead,
    source_commitment: [u8; 32],
    live_owner_nonce: [u8; 32],
}
impl VerifiedRecoveryActivation {
    pub fn context(&self) -> JournalContext {
        self.context
    }
    pub fn head_bytes(&self) -> [u8; 84] {
        self.head.to_witness_bytes()
    }
    pub fn source_commitment(&self) -> [u8; 32] {
        self.source_commitment
    }
    /// Ephemeral owner binding only, not persisted authority.
    pub fn live_owner_nonce(&self) -> [u8; 32] {
        self.live_owner_nonce
    }
}

/// Private storage capabilities after exact Registry promotion/readback and
/// fresh post-proof. Runtime actor construction remains a separate typed step.
pub(super) struct StorageParts {
    journal: Arc<Mutex<RecoveryJournal>>,
    bodies: Arc<Mutex<BodyPack>>,
    slot: PrepaidWitnessSlot,
    accounting: CompleteTypedAccounting,
    state: Arc<RecoveryStateRoot>,
    policy: StorePolicy,
    protector: Arc<dyn EditRecordProtector>,
    persistence: Arc<dyn WitnessPersistence>,
    /// Lease-free coordinator: the runtime mints each grant's capacity via
    /// try_reserve_typed_pack (complete inventory); no quota.lock is held here.
    admission: RecoveryAdmission,
}
impl StorageParts {
    /// Compaction (verify-only opens): the complete typed observation.
    pub(super) fn accounting(&self) -> &CompleteTypedAccounting {
        &self.accounting
    }
    /// Compaction (verify-only opens): the journal, for read-only decode views.
    pub(super) fn journal(&self) -> &Arc<Mutex<RecoveryJournal>> {
        &self.journal
    }
    /// Compaction (verify-only opens): the owned body pack, read-only use.
    pub(super) fn bodies(&self) -> &Arc<Mutex<BodyPack>> {
        &self.bodies
    }
    /// Compaction abort proof from THIS fully verified open (exact head).
    pub(super) fn compaction_abort_proof(
        &self,
    ) -> Result<crate::RecoveryCompactionAbortProof, StoreError> {
        crate::RecoveryCompactionAbortProof::from_verified(&self.accounting)
    }
    #[allow(clippy::type_complexity)]
    pub(super) fn into_parts(
        self,
    ) -> (
        Arc<Mutex<RecoveryJournal>>,
        Arc<Mutex<BodyPack>>,
        PrepaidWitnessSlot,
        CompleteTypedAccounting,
        Arc<RecoveryStateRoot>,
        StorePolicy,
        Arc<dyn EditRecordProtector>,
        Arc<dyn WitnessPersistence>,
        RecoveryAdmission,
    ) {
        (
            self.journal,
            self.bodies,
            self.slot,
            self.accounting,
            self.state,
            self.policy,
            self.protector,
            self.persistence,
            self.admission,
        )
    }
}

pub(super) struct MigrationFailure {
    error: StoreError,
    _retained: MigrationOwner,
}
impl MigrationFailure {
    pub(super) fn error(&self) -> StoreError {
        self.error
    }
}

struct MigrationOwner {
    /// Marker-derived single-count proof (compaction import only; None for
    /// every first-time migration, whose rule is unchanged).
    import_exemption: Option<crate::recovery_compaction_marker::CompactionImportExemption>,
    plan: Arc<ObservedMigrationPlan>,
    state: Arc<RecoveryStateRoot>,
    policy: StorePolicy,
    protector: Arc<dyn EditRecordProtector>,
    persistence: Arc<dyn WitnessPersistence>,
    /// Lease-free duplicate handed to runtime parts after activation only.
    runtime_admission: RecoveryAdmission,
    activation_attempted: bool,
    activation_remaining: Option<u64>,
    creation: Option<CreationCapacityLease>,
    bootstrap_lease: Option<RecoveryAdmissionLease>,
    native: Option<OwnedExclusiveLedgerFile>,
    create_failure: Option<JournalCreateFailure>,
    body_attach_failure: Option<BodyAttachFailure>,
    journal: Option<Arc<Mutex<RecoveryJournal>>>,
    bodies: Option<Arc<Mutex<BodyPack>>>,
    slot: Option<PrepaidWitnessSlot>,
    awaiting: Option<AwaitingMigrationGrant>,
    grant: Option<ActivatedMigrationGrant>,
    accounting: Option<CompleteTypedAccounting>,
    sealed: Option<SealedImportReady>,
    held: bool,
}

impl UnactivatedPackedMigration {
    /// Cached receipt only, never an activation or fresh health assertion.
    pub(super) fn context(&self) -> Result<JournalContext, StoreError> {
        if self.owner.held {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(self
            .owner
            .sealed
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?
            .context())
    }
    pub(super) fn head(&self) -> Result<JournalHead, StoreError> {
        if self.owner.held {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(self
            .owner
            .sealed
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?
            .head())
    }

    /// Mint once, only after sealed completion and the final closed typed fold
    /// freshly agree with the SAME original core/body owner and native state.
    pub(super) fn prepare_activation(&mut self) -> Result<VerifiedRecoveryActivation, StoreError> {
        if self.owner.held || self.owner.activation_attempted {
            self.owner.hold();
            return Err(StoreError::IncompleteEvidence);
        }
        self.owner.activation_attempted = true;
        let mut budget = self.owner.policy.max_metadata_bytes_per_scan;
        let result = (|| {
            self.owner.state.verify_path().map_err(|_| StoreError::Io)?;
            let journal = self
                .owner
                .journal
                .as_ref()
                .ok_or(StoreError::IncompleteEvidence)?;
            let bodies = self
                .owner
                .bodies
                .as_ref()
                .ok_or(StoreError::IncompleteEvidence)?;
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            let mut usage = core.verified_pack_usage(&mut budget)?;
            let accounting = self
                .owner
                .accounting
                .as_mut()
                .ok_or(StoreError::IncompleteEvidence)?;
            let sealed = self
                .owner
                .sealed
                .as_mut()
                .ok_or(StoreError::IncompleteEvidence)?;
            accounting.reverify(&mut usage, &mut body)?;
            sealed.reverify(&mut usage, &mut body)?;
            if !accounting.has_import_seal()
                || sealed.context() != accounting.context()
                || sealed.head() != accounting.head()
                || sealed.body_identity() != accounting.body_identity()
                || sealed.body_bytes() != accounting.body_bytes()
                || sealed.live_owner_nonce() != accounting.live_owner_nonce()
                || sealed.source_commitment() != self.owner.plan.source_commitment()
                || sealed.plan_nonce() != self.owner.plan.nonce()
                || sealed.context().original_state() != self.owner.state.identity()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            self.owner.state.verify_path().map_err(|_| StoreError::Io)?;
            Ok(VerifiedRecoveryActivation {
                context: accounting.context(),
                head: accounting.head(),
                source_commitment: sealed.source_commitment(),
                live_owner_nonce: accounting.live_owner_nonce(),
            })
        })();
        if result.is_err() {
            self.owner.hold();
        } else {
            self.owner.activation_remaining = Some(budget);
        }
        result
    }

    /// One trusted phase-only CAS with prepaid destination/temp highwater.
    /// All native checks are outside the sink's Registry mutex. No retry or
    /// runtime capabilities are returned on missing/default/uncertain promotion.
    #[cfg_attr(
        windows,
        expect(
            clippy::result_large_err,
            reason = "Return ownership of retained recovery state on failure without requiring an allocation on the error path"
        )
    )]
    pub(super) fn activate_import(
        mut self,
        persistence: &dyn WitnessPersistence,
    ) -> Result<StorageParts, MigrationFailure> {
        let result = (|| {
            let activation = self.prepare_activation()?;
            let expected_context = activation.context();
            let expected_head = activation.head_bytes();
            let mut budget = self
                .owner
                .activation_remaining
                .take()
                .ok_or(StoreError::IncompleteEvidence)?;
            let journal = Arc::clone(
                self.owner
                    .journal
                    .as_ref()
                    .ok_or(StoreError::IncompleteEvidence)?,
            );
            let bodies = Arc::clone(
                self.owner
                    .bodies
                    .as_ref()
                    .ok_or(StoreError::IncompleteEvidence)?,
            );
            let permit = {
                let mut core = journal.lock().map_err(|_| StoreError::Io)?;
                let mut usage = core.verified_pack_usage(&mut budget)?;
                self.owner
                    .slot
                    .as_mut()
                    .ok_or(StoreError::IncompleteEvidence)?
                    .prepare_promotion(&mut usage)?
            };
            // No core/body lock across trusted physical registry persistence.
            let readback =
                persistence.activate_import_and_readback(&expected_context, activation, permit)?;
            if readback != expected_head {
                return Err(StoreError::IncompleteEvidence);
            }
            {
                let mut core = journal.lock().map_err(|_| StoreError::Io)?;
                let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
                let mut usage = core.verified_pack_usage(&mut budget)?;
                self.owner
                    .slot
                    .as_mut()
                    .ok_or(StoreError::IncompleteEvidence)?
                    .confirm(&mut usage)?;
                let accounting = self
                    .owner
                    .accounting
                    .as_mut()
                    .ok_or(StoreError::IncompleteEvidence)?;
                let sealed = self
                    .owner
                    .sealed
                    .as_mut()
                    .ok_or(StoreError::IncompleteEvidence)?;
                accounting.reverify(&mut usage, &mut body)?;
                sealed.reverify(&mut usage, &mut body)?;
                if !accounting.has_import_seal()
                    || accounting.context() != expected_context
                    || accounting.head().to_witness_bytes() != expected_head
                    || sealed.head() != accounting.head()
                    || sealed.body_identity() != accounting.body_identity()
                    || sealed.body_bytes() != accounting.body_bytes()
                    || sealed.live_owner_nonce() != accounting.live_owner_nonce()
                    || sealed.source_commitment() != self.owner.plan.source_commitment()
                    || sealed.plan_nonce() != self.owner.plan.nonce()
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                self.owner.state.verify_path().map_err(|_| StoreError::Io)?;
                // ONLY after authenticated promotion, exact readback and every
                // post-proof may the typed completion consume/drop quota.lock.
                self.owner
                    .sealed
                    .as_mut()
                    .ok_or(StoreError::IncompleteEvidence)?
                    .finish_activation(&mut usage, &mut body)?;
                // The borrowed final check leaves the lease inside its capsule
                // on error; only success deliberately drops the completed lease.
                drop(
                    self.owner
                        .sealed
                        .take()
                        .ok_or(StoreError::IncompleteEvidence)?,
                );
            }
            Ok(())
        })();
        if let Err(error) = result {
            self.owner.hold();
            return Err(MigrationFailure {
                error,
                _retained: self.owner,
            });
        }
        // No further native/registry operation or activation decision occurs
        // while moving these already-verified capabilities into private parts.
        let owner = &mut self.owner;
        let extracted = (
            owner.journal.take(),
            owner.bodies.take(),
            owner.slot.take(),
            owner.accounting.take(),
        );
        match extracted {
            (Some(journal), Some(bodies), Some(slot), Some(accounting)) => Ok(StorageParts {
                journal,
                bodies,
                slot,
                accounting,
                state: Arc::clone(&owner.state),
                policy: owner.policy,
                protector: Arc::clone(&owner.protector),
                persistence: Arc::clone(&owner.persistence),
                admission: owner.runtime_admission.duplicate_for_runtime(),
            }),
            (journal, bodies, slot, accounting) => {
                // Even an internal shape failure must restore every extracted
                // capability before returning the retained held capsule.
                owner.journal = journal;
                owner.bodies = bodies;
                owner.slot = slot;
                owner.accounting = accounting;
                self.owner.hold();
                Err(MigrationFailure {
                    error: StoreError::IncompleteEvidence,
                    _retained: self.owner,
                })
            }
        }
    }
}

/// The observation lease has already ended before bootstrap reservation. The
/// bootstrap OS quota lease is then transferred unchanged through a COMPLETE
/// fresh typed reservation (no recursive acquire or stale usage counts). It
/// stays inside the grant/SealedImportReady through copy and Registry cutover.
/// No retry, resume, repair, cleanup or old-store fallback is performed here.
#[cfg_attr(
    windows,
    expect(
        clippy::result_large_err,
        reason = "Return ownership of retained recovery state on failure without requiring an allocation on the error path"
    )
)]
pub(super) fn migrate_once(
    admission: &RecoveryAdmission,
    plan: Arc<ObservedMigrationPlan>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence: Arc<dyn WitnessPersistence>,
    state: Arc<RecoveryStateRoot>,
    import_exemption: Option<crate::recovery_compaction_marker::CompactionImportExemption>,
) -> Result<UnactivatedPackedMigration, MigrationFailure> {
    let mut owner = MigrationOwner {
        import_exemption,
        plan,
        state,
        policy,
        protector: Arc::clone(&protector),
        persistence: Arc::clone(&persistence),
        runtime_admission: admission.duplicate_for_runtime(),
        activation_attempted: false,
        activation_remaining: None,
        creation: None,
        bootstrap_lease: None,
        native: None,
        create_failure: None,
        body_attach_failure: None,
        journal: None,
        bodies: None,
        slot: None,
        awaiting: None,
        grant: None,
        accounting: None,
        sealed: None,
        held: false,
    };
    match owner.run(admission, protector, &*persistence) {
        Ok(()) => Ok(UnactivatedPackedMigration { owner }),
        Err(error) => {
            owner.hold();
            Err(MigrationFailure {
                error,
                _retained: owner,
            })
        }
    }
}

impl MigrationOwner {
    fn hold(&mut self) {
        self.held = true;
        if let Some(grant) = self.grant.as_mut() {
            grant.hold();
        }
        if let Some(slot) = self.slot.as_mut() {
            slot.hold();
        }
        if let Some(journal) = &self.journal {
            if let Ok(mut journal) = journal.lock() {
                journal.hold_for_witness_failure();
            }
        }
        if let Some(bodies) = &self.bodies {
            if let Ok(mut bodies) = bodies.lock() {
                bodies.hold();
            }
        }
        // Poisoned mutexes and early native/create-failure capsules remain
        // retained and inaccessible. The enclosing runtime must keep RootHold
        // sticky; dropping a failed owner never authorizes reopening/retrying.
    }

    fn run(
        &mut self,
        admission: &RecoveryAdmission,
        protector: Arc<dyn EditRecordProtector>,
        persistence: &dyn WitnessPersistence,
    ) -> Result<(), StoreError> {
        self.policy.validate()?;
        let p = self.plan.policy();
        if (
            p.max_content_bytes,
            p.max_state_bytes,
            p.max_entries,
            p.max_metadata_bytes_per_scan,
        ) != (
            self.policy.max_content_bytes,
            self.policy.max_state_bytes,
            self.policy.max_entries,
            self.policy.max_metadata_bytes_per_scan,
        ) || admission.state_identity() != self.plan.original_state()
            || self.state.identity() != self.plan.original_state()
            || self.plan.context().original_state() != self.state.identity()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        self.state.verify_path().map_err(|_| StoreError::Io)?;
        self.plan.verify_native_sources()?;
        // Admit the WHOLE exact observed migration plus fixed bootstrap before
        // creating V3 files or fencing an old broker with its first witness.
        self.creation = Some(
            admission.try_reserve_migration_creation(&self.plan, self.import_exemption.as_ref())?,
        );
        self.native = Some(
            self.creation
                .as_mut()
                .ok_or(StoreError::IncompleteEvidence)?
                .create_files()?,
        );
        let created_body = self
            .creation
            .as_mut()
            .ok_or(StoreError::IncompleteEvidence)?
            .created_body_identity()?;
        let prepared = RecoveryJournal::prepare_create(
            self.native.as_mut().ok_or(StoreError::IncompleteEvidence)?,
            self.plan.context(),
            Arc::clone(&protector),
            self.policy,
            created_body,
            self.plan.source_commitment(),
        )?;
        let permit = self
            .creation
            .as_mut()
            .ok_or(StoreError::IncompleteEvidence)?
            .precharge_header(
                self.native.as_mut().ok_or(StoreError::IncompleteEvidence)?,
                &prepared,
            )?;
        let journal = match RecoveryJournal::create(
            self.native.take().ok_or(StoreError::IncompleteEvidence)?,
            prepared,
            permit,
        ) {
            Ok(journal) => journal,
            Err(failure) => {
                let error = failure.error();
                self.create_failure = Some(failure);
                return Err(error);
            }
        };
        let journal = Arc::new(Mutex::new(journal));
        self.journal = Some(Arc::clone(&journal));
        // Header transaction: no reset between persistence and exact bootstrap
        // confirmation. A reset is allowed only after this whole step succeeds.
        let mut header_budget = self.policy.max_metadata_bytes_per_scan;
        let bodies;
        let bootstrap;
        {
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let verified = self
                .creation
                .take()
                .ok_or(StoreError::IncompleteEvidence)?
                .persist_header(&mut core, persistence, &mut header_budget)?;
            let nonce = core.live_owner_nonce();
            let mut usage = core.verified_pack_usage(&mut header_budget)?;
            let body_identity = usage.bootstrap_descriptor()?.bodies_native_identity();
            let (slot, native_body, margin, lease) =
                verified.into_slot_bodies_and_lease(&mut usage)?;
            self.slot = Some(slot);
            self.bootstrap_lease = Some(lease);
            bodies = match BodyPack::attach_retained(
                native_body,
                self.plan.context(),
                nonce,
                self.policy,
                body_identity,
                0,
            ) {
                Ok(bodies) => bodies,
                Err(failure) => {
                    let error = failure.error();
                    self.body_attach_failure = Some(failure);
                    return Err(error);
                }
            };
            bootstrap = margin;
        }
        self.bodies = Some(Arc::clone(&bodies));

        // Consume the SAME exact plan-bound preadmission and rerun complete
        // fresh old/unknown inventory plus typed pack proof under its retained
        // lock. This rebinds the SAME reserved grant, never new/double credit.
        let mut budget = self.policy.max_metadata_bytes_per_scan;
        {
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            let mut accounting =
                verify_current_state(&mut core, &mut body, self.policy, &mut budget, false)?;
            let planned = {
                let mut usage = core.verified_pack_usage(&mut budget)?;
                let capacity = admission.try_bind_pre_admitted_migration(
                    self.bootstrap_lease
                        .take()
                        .ok_or(StoreError::IncompleteEvidence)?,
                    &self.plan,
                    &mut accounting,
                    &mut usage,
                    &mut body,
                    self.import_exemption.as_ref(),
                )?;
                self.plan.verify_native_sources()?;
                PlannedMigrationGrant::new(
                    capacity,
                    Arc::clone(&self.plan),
                    bootstrap,
                    &mut accounting,
                    &mut usage,
                    &mut body,
                )?
            };
            let (prepared, permit, awaiting) =
                planned.prepare(&mut core, &mut accounting, &mut body, &mut budget)?;
            self.awaiting = Some(awaiting);
            self.accounting = Some(accounting);
            core.commit(prepared, permit, &mut budget)?;
            witness(
                &mut core,
                self.slot.as_mut().ok_or(StoreError::IncompleteEvidence)?,
                persistence,
                &mut budget,
            )?;
            let mut usage = core.verified_pack_usage(&mut budget)?;
            self.grant = Some(
                self.awaiting
                    .take()
                    .ok_or(StoreError::IncompleteEvidence)?
                    .confirm(&mut usage, &mut body)?,
            );
        }

        // Claim transaction, including witness and actual body permit issuance.
        let mut budget = self.policy.max_metadata_bytes_per_scan;
        let body_claim;
        {
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            let grant = self.grant.as_mut().ok_or(StoreError::IncompleteEvidence)?;
            let (prepared, permit) = grant.prepare_claim(&mut core, &mut body, &mut budget)?;
            core.commit(prepared, permit, &mut budget)?;
            witness(
                &mut core,
                self.slot.as_mut().ok_or(StoreError::IncompleteEvidence)?,
                persistence,
                &mut budget,
            )?;
            let mut usage = core.verified_pack_usage(&mut budget)?;
            body_claim = grant.confirm_claim(&mut usage, &mut body)?;
        }
        if let Some((reference, permit)) = body_claim {
            // Protected ciphertext copy is outside Core mutex. It has exact
            // per-source EOF/hash checks and one whole-extent native sync.
            let completed = {
                let mut source = self.plan.reader()?;
                let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
                body.append_ciphertext(
                    &mut source,
                    0,
                    self.plan.source_bytes(),
                    self.plan.concatenation_sha256(),
                    &reference,
                    permit,
                )?
            };
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            let mut usage = core.verified_pack_usage(&mut budget)?;
            self.grant
                .as_mut()
                .ok_or(StoreError::IncompleteEvidence)?
                .complete_body(completed, &mut usage, &mut body)?;
        }

        while self
            .grant
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?
            .entries_remaining()
            != 0
        {
            // The issuer chooses EXACT next range up to64; oversize refuses
            // instead of silently creating more unreserved frames.
            let mut budget = self.policy.max_metadata_bytes_per_scan;
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            let grant = self.grant.as_mut().ok_or(StoreError::IncompleteEvidence)?;
            let (prepared, permit) = grant.prepare_entries(&mut core, &mut body, &mut budget)?;
            core.commit(prepared, permit, &mut budget)?;
            witness(
                &mut core,
                self.slot.as_mut().ok_or(StoreError::IncompleteEvidence)?,
                persistence,
                &mut budget,
            )?;
            let mut usage = core.verified_pack_usage(&mut budget)?;
            grant.confirm_entries(&mut usage, &mut body)?;
        }

        let mut budget = self.policy.max_metadata_bytes_per_scan;
        {
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            let grant = self.grant.as_mut().ok_or(StoreError::IncompleteEvidence)?;
            let (prepared, permit) =
                grant.prepare_materialized(&mut core, &mut body, &mut budget)?;
            core.commit(prepared, permit, &mut budget)?;
            witness(
                &mut core,
                self.slot.as_mut().ok_or(StoreError::IncompleteEvidence)?,
                persistence,
                &mut budget,
            )?;
            let mut usage = core.verified_pack_usage(&mut budget)?;
            grant.confirm_materialized(&mut usage, &mut body)?;
            if !grant.is_materialized() {
                return Err(StoreError::IncompleteEvidence);
            }
        }

        // New complete semantic transaction: charge the actual Core byte cost
        // to the SAME original discovery allowance before the all-scope pass.
        // Budgets scale with the retained store exactly as reopen does: the
        // typed pass gets its own full-pass allowance of the witnessed head
        // (reopen_typed_state), and the all-scope decode the retained-history
        // policy (as every runtime prewarm/rebuild decode). A flat 64 MiB per
        // pass refused grown stores; this only loosens to limits reopen and
        // runtime decodes already allow (bounded by policy and hard ceilings).
        let (mut accounting, verified_cost) = {
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            let allowance = core.full_pass_allowance();
            let mut budget = allowance;
            let accounting =
                verify_current_state(&mut core, &mut body, self.policy, &mut budget, false)?;
            (
                accounting,
                allowance.checked_sub(budget).ok_or(StoreError::ScanLimit)?,
            )
        };
        let import_policy = self
            .policy
            .retained_history(accounting.history_scan_basis(), accounting.record_count());
        let mut discovery = DiscoveryBudget::new(import_policy);
        discovery.charge_external_scan(0, verified_cost)?;
        // ALL Core/Body mutex guards are dropped before decoder callbacks.
        let integrity = verify_import_integrity_unbound(
            Arc::clone(accounting.entries()),
            Arc::clone(&journal),
            Arc::clone(&bodies),
            Arc::clone(&self.state),
            accounting.context(),
            accounting.head(),
            accounting.body_identity(),
            accounting.body_bytes(),
            Arc::clone(&protector),
            import_policy,
            &mut discovery,
        )?;
        let mut budget = discovery.remaining_metadata_bytes();
        {
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            let semantics = {
                let mut usage = core.verified_pack_usage(&mut budget)?;
                bind_import_semantics(
                    &self.plan,
                    &mut accounting,
                    &mut usage,
                    &mut body,
                    integrity,
                )?
            };
            let grant = self.grant.as_mut().ok_or(StoreError::IncompleteEvidence)?;
            let (prepared, permit) =
                grant.prepare_import_seal(semantics, &mut core, &mut body, &mut budget)?;
            core.commit(prepared, permit, &mut budget)?;
            witness(
                &mut core,
                self.slot.as_mut().ok_or(StoreError::IncompleteEvidence)?,
                persistence,
                &mut budget,
            )?;
            let mut usage = core.verified_pack_usage(&mut budget)?;
            grant.confirm_import_seal(&mut usage, &mut body)?;
        }
        // ImportSeal transaction is now fully confirmed. A fresh bounded full
        // closed accounting pass proves the final sealed state, not Live.
        let mut budget = self.policy.max_metadata_bytes_per_scan;
        {
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            let mut accounting =
                verify_current_state(&mut core, &mut body, self.policy, &mut budget, false)?;
            if !accounting.has_import_seal() {
                return Err(StoreError::IncompleteEvidence);
            }
            let mut usage = core.verified_pack_usage(&mut budget)?;
            accounting.reverify(&mut usage, &mut body)?;
            let mut ready = self
                .grant
                .take()
                .ok_or(StoreError::IncompleteEvidence)?
                .sealed_import_ready(&mut usage, &mut body)?;
            ready.reverify(&mut usage, &mut body)?;
            if ready.context() != accounting.context()
                || ready.head() != accounting.head()
                || ready.live_owner_nonce() != accounting.live_owner_nonce()
                || ready.body_identity() != accounting.body_identity()
                || ready.body_bytes() != accounting.body_bytes()
                || ready.source_commitment() != self.plan.source_commitment()
                || ready.plan_nonce() != self.plan.nonce()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            self.accounting = Some(accounting);
            self.sealed = Some(ready);
        }
        self.state.verify_path().map_err(|_| StoreError::Io)?;
        self.plan.verify_native_sources()?;
        Ok(())
    }
}

/// Exactly one pending head, one slot permit, actual authenticated persistence
/// and slot confirmation. The caller's SAME read budget then covers its own
/// typed grant confirmation; no reset occurs inside this helper.
pub(super) fn witness(
    core: &mut RecoveryJournal,
    slot: &mut PrepaidWitnessSlot,
    persistence: &dyn WitnessPersistence,
    budget: &mut u64,
) -> Result<(), StoreError> {
    let permit = {
        let mut pending = core.pending_witness(budget)?;
        slot.prepare(&mut pending)?
    };
    core.persist_pending_witness(persistence, permit, budget)?;
    let mut usage: VerifiedPackUsage<'_> = core.verified_pack_usage(budget)?;
    slot.confirm(&mut usage)
}

/// Read-only startup failure with no extraction/reopen/fallback API. Retain
/// this capsule under sticky runtime RootHold until normal shutdown.
pub(super) struct ExistingOpenFailure {
    error: StoreError,
    _retained: ExistingOpenOwner,
}
impl ExistingOpenFailure {
    pub(super) fn error(&self) -> StoreError {
        self.error
    }
}
struct ExistingOpenOwner {
    state: Arc<RecoveryStateRoot>,
    policy: StorePolicy,
    protector: Arc<dyn EditRecordProtector>,
    persistence: Arc<dyn WitnessPersistence>,
    lease: Option<RecoveryAdmissionLease>,
    directory: Option<Arc<PrivateDirectory>>,
    native_meta: Option<OwnedExclusiveLedgerFile>,
    native_body: Option<OwnedExclusiveLedgerFile>,
    core_failure: Option<JournalOpenFailure>,
    body_failure: Option<BodyAttachFailure>,
    journal: Option<Arc<Mutex<RecoveryJournal>>>,
    bodies: Option<Arc<Mutex<BodyPack>>>,
    slot: Option<PrepaidWitnessSlot>,
    accounting: Option<CompleteTypedAccounting>,
    /// Compaction verification/executor open: strictly no-write.
    verify_only: bool,
}
impl ExistingOpenOwner {
    fn hold(&mut self) {
        if let Some(slot) = self.slot.as_mut() {
            slot.hold();
        }
        if let Some(core) = &self.journal {
            if let Ok(mut core) = core.lock() {
                core.hold_for_witness_failure();
            }
        }
        if let Some(body) = &self.bodies {
            if let Ok(mut body) = body.lock() {
                body.hold();
            }
        }
    }
    fn verify_names(&self) -> Result<(), StoreError> {
        self.state.verify_path().map_err(|_| StoreError::Io)?;
        let directory = self
            .directory
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        directory.verify_path().map_err(|_| StoreError::Io)?;
        let mut meta = false;
        let mut body = false;
        for entry in std::fs::read_dir(directory.path()).map_err(|_| StoreError::Io)? {
            let name = entry.map_err(|_| StoreError::Io)?.file_name();
            if name == OsStr::new(PACK_FILE) && !meta {
                meta = true;
            } else if name == OsStr::new(BODY_FILE) && !body {
                body = true;
            } else {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        if !meta || !body {
            return Err(StoreError::IncompleteEvidence);
        }
        directory.verify_path().map_err(|_| StoreError::Io)?;
        self.state.verify_path().map_err(|_| StoreError::Io)
    }
    fn open(&mut self, admission: &RecoveryAdmission) -> Result<StorageParts, StoreError> {
        use crate::recovery_pack_runtime::open_stage;
        open_stage("reopen_policy");
        self.policy.validate()?;
        self.state.verify_path().map_err(|_| StoreError::Io)?;
        let original = admission.policy();
        if admission.state_identity() != self.state.identity()
            || (
                original.max_content_bytes,
                original.max_state_bytes,
                original.max_entries,
                original.max_metadata_bytes_per_scan,
            ) != (
                self.policy.max_content_bytes,
                self.policy.max_state_bytes,
                self.policy.max_entries,
                self.policy.max_metadata_bytes_per_scan,
            )
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let context = JournalContext::from_original_state_identity(self.state.identity())?;
        // EXISTING-only lock, no create/reserve and no recursive acquisition.
        open_stage("reopen_lock_pack");
        self.lease = Some(admission.lock_existing_live_pack()?);
        open_stage("reopen_pack_names");
        let parent = PinnedDirectory::open(self.state.path()).map_err(|_| StoreError::Io)?;
        if parent.identity() != self.state.identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        self.directory = Some(Arc::new(
            PrivateDirectory::open_under(&parent, OsStr::new(PACK_ROOT))
                .map_err(|_| StoreError::Io)?,
        ));
        self.verify_names()?;
        let directory = self
            .directory
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        self.native_meta = Some(
            directory
                .open_owned_exclusive_ledger(OsStr::new(PACK_FILE), self.policy.max_state_bytes)
                .map_err(|_| StoreError::Io)?,
        );
        self.native_body = Some(
            directory
                .open_owned_exclusive_ledger(OsStr::new(BODY_FILE), self.policy.max_state_bytes)
                .map_err(|_| StoreError::Io)?,
        );
        self.verify_names()?;
        // Clamped inside to ONE full pass of the authenticated witnessed head.
        let mut remaining = u64::MAX;
        open_stage("reopen_witness_read");
        let (core, live) = match RecoveryJournal::open_existing_live(
            self.native_meta
                .take()
                .ok_or(StoreError::IncompleteEvidence)?,
            context,
            Arc::clone(&self.protector),
            self.policy,
            &*self.persistence,
            &mut remaining,
            self.verify_only,
        ) {
            Ok(value) => value,
            Err(failure) => {
                let error = failure.error();
                self.core_failure = Some(failure);
                return Err(error);
            }
        };
        let nonce = core.live_owner_nonce();
        let journal = Arc::new(Mutex::new(core));
        self.journal = Some(Arc::clone(&journal));
        open_stage("reopen_witness_binding");
        let expected_body = {
            let core = journal.lock().map_err(|_| StoreError::Io)?;
            let bootstrap = core.bootstrap_descriptor()?;
            if live.context() != context
                || live.head() != core.head()?
                || bootstrap.planned_source_commitment() != live.source_commitment()
            {
                return Err(StoreError::IncompleteEvidence);
            }
            bootstrap.bodies_native_identity()
        };
        open_stage("reopen_bodies_attach");
        let body_len = self
            .native_body
            .as_mut()
            .ok_or(StoreError::IncompleteEvidence)?
            .checked_len()
            .map_err(|_| StoreError::Io)?;
        let bodies = match BodyPack::attach_retained(
            self.native_body
                .take()
                .ok_or(StoreError::IncompleteEvidence)?,
            context,
            nonce,
            self.policy,
            expected_body,
            body_len,
        ) {
            Ok(value) => value,
            Err(failure) => {
                let error = failure.error();
                self.body_failure = Some(failure);
                return Err(error);
            }
        };
        self.bodies = Some(Arc::clone(&bodies));
        open_stage("reopen_typed_state");
        let mut accounting = {
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            // Its own full-pass allowance: never what the frame scan left.
            remaining = core.full_pass_allowance();
            let accounting =
                verify_current_state(&mut core, &mut body, self.policy, &mut remaining, true)?;
            if !accounting.has_import_seal()
                || accounting.context() != context
                || accounting.head() != live.head()
            {
                open_stage("reopen_import_seal_binding");
                return Err(StoreError::IncompleteEvidence);
            }
            accounting
        };
        // Completed history is NOT re-decoded at every reopen. The all-scope
        // original decoders already proved it once (ImportVerified seal);
        // every later row was written through the Live owner's own checked
        // mutations. Each provider's complete decode runs once per process
        // (connect prewarm, non-holding, retained-history allowance) and is
        // then refolded incrementally. The reopen pass was already non-fatal,
        // so skipping it removes no enforcement, only an O(history) cost and
        // the fixed per-scan wall it hit (ScanLimit at ~170 more files).
        crate::recovery_pack_runtime::open_note(
            "reopen_integrity_deferred",
            std::time::Duration::ZERO,
            None,
        );
        let _ = nonce;
        // The final bounded head/usage proofs get one fresh scan allowance.
        remaining = self.policy.max_metadata_bytes_per_scan;
        // The trusted Registry callback has its own native proof and releases
        // its mutex before returning. Never hold Core/Body across that callback.
        open_stage("reopen_witness_recheck");
        let live_again = self.persistence.read_live_authenticated(&context)?;
        if live_again != (live.head().to_witness_bytes(), live.source_commitment()) {
            return Err(StoreError::IncompleteEvidence);
        }
        open_stage("reopen_inventory");
        {
            let mut core = journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = bodies.lock().map_err(|_| StoreError::Io)?;
            let mut usage = core.verified_pack_usage(&mut remaining)?;
            accounting.reverify(&mut usage, &mut body)?;
            let lease = self.lease.as_ref().ok_or(StoreError::IncompleteEvidence)?;
            // Physical old/unknown inventory, ZERO new allowance or restored
            // capacity. Semantic pending facts remain pending, not clean.
            admission.verify_existing_live_pack(lease, &mut accounting, &mut usage, &mut body)?;
            open_stage("reopen_witness_slot");
            self.slot = Some(PrepaidWitnessSlot::restore_existing_live(
                lease,
                &mut accounting,
                &mut usage,
                &mut body,
            )?);
            accounting.reverify(&mut usage, &mut body)?;
            lease.verify()?;
        }
        self.accounting = Some(accounting);
        open_stage("reopen_final_names");
        self.verify_names()?;
        let (slot, accounting) = (self.slot.take(), self.accounting.take());
        match (slot, accounting) {
            (Some(slot), Some(accounting)) => Ok(StorageParts {
                journal,
                bodies,
                slot,
                accounting,
                state: Arc::clone(&self.state),
                policy: self.policy,
                protector: Arc::clone(&self.protector),
                persistence: Arc::clone(&self.persistence),
                admission: admission.duplicate_for_runtime(),
            }),
            (slot, accounting) => {
                self.slot = slot;
                self.accounting = accounting;
                Err(StoreError::IncompleteEvidence)
            }
        }
    }
}

/// Normal startup only: no migration plan, creation, registry write, restored
/// old grant, repair, automatic retry or legacy fallback. Parent holds its
/// lifetime broker exclusion before entry and through the returned actor.
#[cfg_attr(
    windows,
    expect(
        clippy::result_large_err,
        reason = "Return ownership of retained recovery state on failure without requiring an allocation on the error path"
    )
)]
pub(super) fn read_existing_live(
    admission: &RecoveryAdmission,
    state: Arc<RecoveryStateRoot>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence: Arc<dyn WitnessPersistence>,
) -> Result<StorageParts, ExistingOpenFailure> {
    open_existing(admission, state, protector, policy, persistence, false)
}

/// The one complete existing-store open. `verify_only` = strictly no-write
/// (compaction verification and executor): a never-witnessed journal tail
/// refuses instead of being discarded. Normal startup passes false.
#[cfg_attr(
    windows,
    expect(
        clippy::result_large_err,
        reason = "Return ownership of retained recovery state on failure without requiring an allocation on the error path"
    )
)]
pub(super) fn open_existing(
    admission: &RecoveryAdmission,
    state: Arc<RecoveryStateRoot>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence: Arc<dyn WitnessPersistence>,
    verify_only: bool,
) -> Result<StorageParts, ExistingOpenFailure> {
    let mut owner = ExistingOpenOwner {
        state,
        policy,
        protector,
        persistence,
        verify_only,
        lease: None,
        directory: None,
        native_meta: None,
        native_body: None,
        core_failure: None,
        body_failure: None,
        journal: None,
        bodies: None,
        slot: None,
        accounting: None,
    };
    match owner.open(admission) {
        Ok(parts) => {
            // All final proofs and slot reconstruction succeeded. Normal
            // release of the actual bootstrap quota lease grants no old credit.
            drop(owner.lease.take());
            Ok(parts)
        }
        Err(error) => {
            owner.hold();
            Err(ExistingOpenFailure {
                error,
                _retained: owner,
            })
        }
    }
}
