//! Complete typed format-3 accounting observation. This is not a Live import,
//! cloud/native completion, account authorization or historical replay permit.
use crate::recovery_body_pack::{BodyExtent, BodyPack};
use crate::recovery_escrow::{
    BodyAppendCommitment, BodyClaimDisposition, Charge, EscrowAccountingFold, EscrowBookkeeping,
    LiveGrantEntries, ReplayBudget,
};
use crate::recovery_journal::{
    BootstrapDescriptor, CompleteRecordVisit, JournalContext, JournalHead, RecoveryJournal,
    VerifiedPackUsage, VerifiedRecord,
};
use crate::recovery_pack_entries::{
    BlobPurpose, EntryFold, EntryPath, EntryUpdateBuilder, EntryValue, SourceRoster, UnboundEntries,
};
use crate::recovery_pack_migration::ObservedMigrationPlan;
use crate::recovery_pack_records::{RecordKind, decode, import_key};
use crate::streamed_store::packed_decoder_directory::DecodedMigrationIntegrity;
use crate::streamed_store::{StoreError, StorePolicy};
use raiun_control_windows::PinnedFileIdentity;
use serde::{Deserialize, Serialize};
use std::sync::Arc;
use zeroize::Zeroizing;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ImportSeal {
    version: u32,
    source_commitment: [u8; 32],
    source_entries: usize,
    source_files: usize,
    source_bytes: u64,
    body_volume: u32,
    body_file: u64,
    imported_body_length: u64,
    concatenation_sha256: [u8; 32],
    /// Version 4 (offline compaction) only; absent, and never serialized, in
    /// version 3, whose encoding is therefore byte-identical to before.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    compaction: Option<CompactionProvenance>,
}

/// Provenance of a compacted store, checked ONCE by the compactor against
/// the fully verified predecessor (not open-time authority: later in-place
/// retirement legitimately changes the carried set).
#[derive(Clone, Copy, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct CompactionProvenance {
    pub(super) predecessor_store_id: [u8; 16],
    pub(super) predecessor_head_digest: [u8; 32],
    pub(super) predecessor_source_commitment: [u8; 32],
    /// Every carried Entry row (with or without origin): the compaction
    /// grant's `source_entries` and the single materialized region's rows.
    pub(super) carried_rows: usize,
    pub(super) carried_rows_digest: [u8; 32],
}

impl ImportSeal {
    /// (entries, bytes) the ONE materialized migration region must carry.
    /// v3: exactly the imported originals. v4: every carried row and the
    /// whole compacted bodies.pack (imported originals are a subset).
    fn region(&self) -> (usize, u64) {
        match &self.compaction {
            None => (self.source_entries, self.source_bytes),
            Some(provenance) => (provenance.carried_rows, self.imported_body_length),
        }
    }
    fn decode(record: &VerifiedRecord) -> Result<Self, StoreError> {
        if record.key() != import_key() || record.expectation().revision() != 1 {
            return Err(StoreError::CorruptEvidence);
        }
        let (kind, payload) = decode(record)?;
        if kind != RecordKind::ImportVerified {
            return Err(StoreError::CorruptEvidence);
        }
        // Strict v3 parity: before v4, ANY `compaction` key (even an explicit
        // null) was an unknown field and refused. `default` would read null as
        // None, so a present key must hold a value (v4 only).
        let raw: serde_json::Map<String, serde_json::Value> =
            serde_json::from_slice(payload).map_err(|_| StoreError::CorruptEvidence)?;
        if raw
            .get("compaction")
            .is_some_and(serde_json::Value::is_null)
        {
            return Err(StoreError::CorruptEvidence);
        }
        let seal: Self =
            serde_json::from_slice(payload).map_err(|_| StoreError::CorruptEvidence)?;
        seal.validate()?;
        Ok(seal)
    }
    fn validate(&self) -> Result<(), StoreError> {
        let seal = self;
        if seal.source_commitment == [0; 32]
            || seal.body_file == 0
            || (seal.source_bytes != 0 && seal.concatenation_sha256 == [0; 32])
            || seal.source_files > seal.source_entries
        {
            return Err(StoreError::CorruptEvidence);
        }
        match (seal.version, &seal.compaction) {
            (3, None) if seal.imported_body_length == seal.source_bytes => {}
            // Compacted: the region holds the imported originals AND every
            // carried runtime body; the roster rule itself is unchanged.
            (4, Some(provenance))
                if seal.imported_body_length >= seal.source_bytes
                    && (seal.imported_body_length == 0 || seal.concatenation_sha256 != [0; 32])
                    && provenance.carried_rows >= seal.source_entries
                    && provenance.carried_rows_digest != [0; 32]
                    && provenance.predecessor_head_digest != [0; 32]
                    && provenance.predecessor_source_commitment != [0; 32]
                    && provenance.predecessor_store_id != [0; 16] => {}
            _ => return Err(StoreError::CorruptEvidence),
        }
        Ok(())
    }
    fn matches(&self, bootstrap: BootstrapDescriptor, source: SourceRoster) -> bool {
        self.source_commitment == bootstrap.planned_source_commitment()
            && self.source_commitment == source.digest
            && (self.source_entries, self.source_files, self.source_bytes)
                == (source.entries, source.files, source.bytes)
            && bootstrap.bodies_native_identity()
                == PinnedFileIdentity {
                    volume_serial: self.body_volume,
                    file_index: self.body_file,
                }
    }
}

/// Data encoding ONLY. It cannot reserve, append, promote Registry2 or mint
/// Live authority. The sole seal append issuer additionally requires the
/// complete typed proof and original ALL-scope import-integrity token.
pub(super) fn migration_import_payload(
    plan: &ObservedMigrationPlan,
    body: PinnedFileIdentity,
) -> Result<Zeroizing<Vec<u8>>, StoreError> {
    if body.file_index == 0 || body.volume_serial != plan.original_state().volume_serial {
        return Err(StoreError::IncompleteEvidence);
    }
    let seal = ImportSeal {
        version: 3,
        source_commitment: plan.source_commitment(),
        source_entries: plan.source_entries(),
        source_files: plan.source_files(),
        source_bytes: plan.source_bytes(),
        body_volume: body.volume_serial,
        body_file: body.file_index,
        imported_body_length: plan.source_bytes(),
        concatenation_sha256: plan.concatenation_sha256(),
        compaction: None,
    };
    let bytes = Zeroizing::new(serde_json::to_vec(&seal).map_err(|_| StoreError::Invalid)?);
    crate::recovery_pack_records::encode(RecordKind::ImportVerified, &bytes)
}

/// Data encoding ONLY of a version-4 (compacted store) seal, from a pure
/// compaction plan (recovery_compaction). Inert: no builder appends it yet.
/// Same roster semantics as v3: `roster` must be the SourceRoster of the
/// carried origin rows, which the next open recomputes from the index.
pub(super) fn compaction_seal_payload(
    roster: crate::recovery_pack_entries::SourceRoster,
    body: PinnedFileIdentity,
    body_length: u64,
    body_sha256: [u8; 32],
    provenance: CompactionProvenance,
) -> Result<Zeroizing<Vec<u8>>, StoreError> {
    let seal = ImportSeal {
        version: 4,
        source_commitment: roster.digest,
        source_entries: roster.entries,
        source_files: roster.files,
        source_bytes: roster.bytes,
        body_volume: body.volume_serial,
        body_file: body.file_index,
        imported_body_length: body_length,
        concatenation_sha256: body_sha256,
        compaction: Some(provenance),
    };
    let bytes = Zeroizing::new(serde_json::to_vec(&seal).map_err(|_| StoreError::Invalid)?);
    // Round-trip through the open-time decoder rules before handing it out.
    let decoded: ImportSeal =
        serde_json::from_slice(&bytes).map_err(|_| StoreError::CorruptEvidence)?;
    decoded.validate()?;
    if decoded.region() != (provenance.carried_rows, body_length) {
        return Err(StoreError::CorruptEvidence);
    }
    crate::recovery_pack_records::encode(RecordKind::ImportVerified, &bytes)
}

/// One-use permission to append ONLY the final import-semantics seal. It is
/// not a Live runtime, native completion, grant, replay or upload capability.
pub(super) struct VerifiedImportSemantics {
    context: JournalContext,
    head: JournalHead,
    source_commitment: [u8; 32],
    body_identity: PinnedFileIdentity,
    body_bytes: u64,
    plan_nonce: [u8; 32],
    live_owner_nonce: [u8; 32],
}
impl VerifiedImportSemantics {
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn head(&self) -> JournalHead {
        self.head
    }
    pub(super) fn source_commitment(&self) -> [u8; 32] {
        self.source_commitment
    }
    pub(super) fn body_identity(&self) -> PinnedFileIdentity {
        self.body_identity
    }
    pub(super) fn body_bytes(&self) -> u64 {
        self.body_bytes
    }
    pub(super) fn plan_nonce(&self) -> [u8; 32] {
        self.plan_nonce
    }
    pub(super) fn live_owner_nonce(&self) -> [u8; 32] {
        self.live_owner_nonce
    }
}

/// Caller retains the actual ActiveMigrationGrant quota/owner exclusion.
/// Materialized ciphertext and ALL exact source entries are already durable;
/// Registry2 remains Importing through the whole original semantic rebuild.
pub(super) fn bind_import_semantics(
    plan: &ObservedMigrationPlan,
    accounting: &mut CompleteTypedAccounting,
    usage: &mut VerifiedPackUsage<'_>,
    bodies: &mut BodyPack,
    integrity: DecodedMigrationIntegrity,
) -> Result<VerifiedImportSemantics, StoreError> {
    let result = (|| {
        accounting.reverify(usage, bodies)?;
        plan.verify_native_sources()?;
        if accounting.has_import_seal()
            || accounting.context() != plan.context()
            || accounting.body_bytes() != plan.source_bytes()
            || accounting.entries.source_roster()?
                != (SourceRoster {
                    digest: plan.source_commitment(),
                    entries: plan.source_entries(),
                    files: plan.source_files(),
                    bytes: plan.source_bytes(),
                })
        {
            return Err(StoreError::IncompleteEvidence);
        }
        integrity.consume_for(
            accounting.context(),
            accounting.head(),
            accounting.body_identity(),
            accounting.body_bytes(),
            accounting.live_owner_nonce(),
        )?;
        accounting.reverify(usage, bodies)?;
        Ok(VerifiedImportSemantics {
            context: accounting.context(),
            head: accounting.head(),
            source_commitment: plan.source_commitment(),
            body_identity: accounting.body_identity(),
            body_bytes: accounting.body_bytes(),
            plan_nonce: plan.nonce(),
            live_owner_nonce: accounting.live_owner_nonce(),
        })
    })();
    if result.is_err() {
        accounting.held = true;
    }
    result
}

/// No Clone, Deserialize, scalar constructor or public activation conversion.
/// Only the closed EVERY-record dispatcher below can mint this observation.
pub(super) struct CompleteTypedAccounting {
    context: JournalContext,
    head: JournalHead,
    key_commitment: [u8; 32],
    record_count: usize,
    meta_bytes: u64,
    body_bytes: u64,
    body_identity: PinnedFileIdentity,
    charged: Charge,
    entries: Arc<UnboundEntries>,
    escrow: EscrowBookkeeping,
    import: Option<ImportSeal>,
    live_owner_nonce: [u8; 32],
    held: bool,
    /// In-memory unspent entries of this owner's live runtime grants.
    live_grants: LiveGrantEntries,
    /// Sealed bootstrap entry base (fixed for the store's lifetime).
    entry_base: usize,
    /// A process exit during an upload append left bytes past the last
    /// committed claim region, covered by exactly this ONE Pending upload
    /// claim (grant, operation, step). The store opens read-only for it; the
    /// runtime must record that claim Uncertain (bytes stay charged and are
    /// never read) before any other write. See verify_layout.
    unresolved_tail: Vec<UnresolvedTail>,
}

/// The exact Pending upload claim whose region holds an interrupted append.
pub(super) type UnresolvedTail = ([u8; 32], [u8; 32], u32);

impl CompleteTypedAccounting {
    /// Next interrupted Pending upload claim to resolve, if any.
    pub(super) fn unresolved_tail(&self) -> Option<UnresolvedTail> {
        self.unresolved_tail.first().copied()
    }
    pub(super) fn is_unresolved_claim(&self, claim: UnresolvedTail) -> bool {
        self.unresolved_tail.contains(&claim)
    }
    /// Advance an already COMPLETE activated table from EVERY fresh item in
    /// exactly one witnessed Core frame. This never reserves or permits writes.
    /// This variant admits metadata and exact stage publication only: physical
    /// body growth requires the separate actual native completion capability.
    /// No old frame, DPAPI history, body or whole table is decoded/copied here.
    pub(super) fn advance_metadata(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        policy: StorePolicy,
        remaining: &mut u64,
    ) -> Result<Vec<EntryPath>, StoreError> {
        self.advance_frame(journal, bodies, policy, remaining, None)
    }

    /// Sibling of advance_metadata for EXACTLY one witnessed frame that
    /// follows exactly one completed body append. The body grows by exactly
    /// `appended.length()` at the old tail; the frame must contain exactly one
    /// fresh `<name>.stage` ProtectedSnapshot Blob whose extent equals
    /// `appended`, and (checked by the full in-memory verify_layout) a
    /// Materialized claim covering exactly the new body length. The claim
    /// frame itself is an escrow-only frame and goes through advance_metadata
    /// (body unchanged); the body append itself is not a frame.
    /// Every other advance_metadata check is unchanged.
    pub(super) fn advance_body(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        policy: StorePolicy,
        remaining: &mut u64,
        appended: &BodyExtent,
    ) -> Result<Vec<EntryPath>, StoreError> {
        self.advance_frame(journal, bodies, policy, remaining, Some(appended))
    }

    /// Writers MUST call this before committing a frame: advance_* needs the
    /// only Arc of the entry table, and a committed advance with a lingering
    /// reader view would otherwise hold the store. Under the serialized owner
    /// no new view can be cloned, so a true result stays true until advance.
    pub(super) fn entries_exclusive(&mut self) -> bool {
        !self.held && Arc::get_mut(&mut self.entries).is_some()
    }

    fn advance_frame(
        &mut self,
        journal: &mut RecoveryJournal,
        bodies: &mut BodyPack,
        policy: StorePolicy,
        remaining: &mut u64,
        appended: Option<&BodyExtent>,
    ) -> Result<Vec<EntryPath>, StoreError> {
        if self.held {
            return Err(StoreError::IncompleteEvidence);
        }
        // A production writer must ensure no bootstrap/read-view Arc remains
        // BEFORE committing. A committed advance with a lingering view refuses;
        // copying the entire historical table would hide an invalid owner join.
        self.held = true;
        let result = (|| {
            policy.validate()?;
            let body_bytes = match appended {
                None => self.body_bytes,
                Some(extent) => {
                    let end = extent.end()?;
                    if extent.native_identity() != self.body_identity
                        || extent.offset() != self.body_bytes
                        || end > policy.max_state_bytes
                    {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    end
                }
            };
            if self.import.is_none()
                || journal.context() != self.context
                || journal.live_owner_nonce() != self.live_owner_nonce
                || bodies.context() != self.context
                || bodies.live_owner_nonce() != self.live_owner_nonce
                || bodies.identity() != self.body_identity
                || bodies.checked_length()? != body_bytes
            {
                return Err(StoreError::IncompleteEvidence);
            }
            let bootstrap = journal.bootstrap_descriptor()?;
            let entries = Arc::get_mut(&mut self.entries).ok_or(StoreError::IncompleteEvidence)?;
            let mut updates = EntryUpdateBuilder::new();
            let mut escrow = self.escrow.begin_advance()?;
            let replay_start = *remaining;
            let mut replay = ReplayBudget {
                records: policy.max_entries,
                bytes: replay_start,
            };
            let proof = journal.visit_advance(self.head, remaining, |record, prior| {
                // A delete carries no typed payload: only Entry rows may be
                // removed (resolved and shape-checked by the namespace).
                if record.is_deleted() {
                    return updates.observe_delete(record, prior);
                }
                match decode(record)?.0 {
                    RecordKind::Entry => updates.observe(record, prior),
                    RecordKind::Escrow => escrow.observe(record, prior, &mut replay),
                    // The original import seal is immutable and unique. Runtime
                    // cannot replace it, relabel an escrow row or add a second.
                    RecordKind::ImportVerified => Err(StoreError::CorruptEvidence),
                }
            })?;
            *remaining = remaining
                .checked_sub(
                    replay_start
                        .checked_sub(replay.bytes)
                        .ok_or(StoreError::ScanLimit)?,
                )
                .ok_or(StoreError::ScanLimit)?;
            let delta = entries.prepare_updates(updates)?;
            if delta.count().checked_add(escrow.observed_count()) != Some(proof.count())
                || proof.context() != self.context
                || proof.previous_head() != self.head
            {
                return Err(StoreError::IncompleteEvidence);
            }
            delta.validate_for(entries, &proof)?;
            let mut fresh_stage = 0usize;
            for (entry, prior, _) in delta.changes() {
                if prior.is_none() && matches!(entry.value(), EntryValue::Blob { .. })
                    && !delta.changes().any(|(other, old, _)| old.is_some()
                        && matches!(other.value(), EntryValue::PublishedStage { destination } if destination == entry.path()))
                {
                    // Body mode admits exactly ONE unpaired fresh stage Blob,
                    // bound to the actual completed extent; nothing else.
                    let admitted = appended.is_some_and(|extent| {
                        fresh_stage == 0
                            && entry.origin().is_none()
                            && entry.path().name().is_some_and(|name| name.ends_with(".stage"))
                            && matches!(entry.value(), EntryValue::Blob { purpose: BlobPurpose::ProtectedSnapshot, extent: staged } if staged == extent)
                    });
                    if !admitted { return Err(StoreError::IncompleteEvidence); }
                    fresh_stage += 1;
                }
            }
            if appended.is_some() && fresh_stage != 1 {
                return Err(StoreError::IncompleteEvidence);
            }
            // Both typed participants have validated their entire staged
            // overlays. The enclosing owner stays held until every post-proof;
            // a failure/unwind cannot expose a partially applied clean table.
            let changed = entries.apply_updates(delta, &proof)?;
            escrow.commit(&proof)?;
            if entries
                .count()?
                .checked_add(self.escrow.event_count())
                .and_then(|n| n.checked_add(1))
                != Some(proof.current_record_count())
            {
                return Err(StoreError::IncompleteEvidence);
            }
            let granted = effective_granted(
                self.escrow.charged()?,
                self.escrow.live_remaining()?,
                bootstrap,
                proof
                    .head()
                    .length()
                    .checked_add(body_bytes)
                    .ok_or(StoreError::Quota)?,
                live_entries(
                    proof.current_record_count(),
                    self.live_grants.get(),
                    &self.escrow,
                    journal.charged_entries(),
                )?,
            );
            let charged = Charge {
                physical_bytes: bootstrap
                    .bootstrap_bytes()
                    .checked_add(granted.physical_bytes)
                    .ok_or(StoreError::Quota)?,
                reservation_bytes: granted.reservation_bytes,
                entries: bootstrap
                    .bootstrap_entries()
                    .checked_add(granted.entries)
                    .ok_or(StoreError::ScanLimit)?,
            };
            let ceiling = bootstrap
                .bootstrap_bytes()
                .checked_sub(bootstrap.witness_bytes())
                .and_then(|base| base.checked_add(granted.physical_bytes))
                .ok_or(StoreError::Quota)?;
            if proof
                .head()
                .length()
                .checked_add(body_bytes)
                .is_none_or(|actual| actual > ceiling)
                || charged
                    .physical_bytes
                    .checked_add(charged.reservation_bytes)
                    .is_none_or(|n| n > policy.max_state_bytes)
                || charged.entries > policy.max_entries
            {
                return Err(StoreError::Quota);
            }
            if appended.is_some() || !self.unresolved_tail.is_empty() {
                // Same complete layout rules as restart: contiguous extents,
                // exactly one covering claim each, Materialized tail == body.
                // A body advance can never leave (or start from) an
                // unresolved tail; a metadata frame may only resolve it.
                let bootstrap = journal.bootstrap_descriptor()?;
                let unresolved = verify_layout(
                    entries,
                    &self.escrow,
                    bootstrap,
                    body_bytes,
                    self.import.as_ref(),
                )?;
                if appended.is_some()
                    && (!unresolved.is_empty() || !self.unresolved_tail.is_empty())
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                // Resolution may only shrink the restart-observed set.
                if unresolved
                    .iter()
                    .any(|claim| !self.unresolved_tail.contains(claim))
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                self.unresolved_tail = unresolved;
            }
            self.body_bytes = body_bytes;
            self.head = proof.head();
            self.meta_bytes = self.head.length();
            self.key_commitment = proof.current_key_commitment();
            self.record_count = proof.current_record_count();
            self.charged = charged;
            let mut usage = journal.verified_pack_usage(remaining)?;
            usage.reverify()?;
            if usage.context() != self.context
                || usage.head() != self.head
                || usage.live_owner_nonce() != self.live_owner_nonce
                || usage.physical_bytes() != self.meta_bytes
                || bodies.checked_length()? != self.body_bytes
                || self.escrow.head() != self.head
                || self.escrow.context() != self.context
            {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok(changed)
        })();
        if result.is_ok() {
            self.held = false;
        } else {
            journal.hold_for_witness_failure();
            bodies.hold();
        }
        result
    }

    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn head(&self) -> JournalHead {
        self.head
    }
    pub(super) fn key_commitment(&self) -> [u8; 32] {
        self.key_commitment
    }
    pub(super) fn record_count(&self) -> usize {
        self.record_count
    }
    /// History-scan basis for `StorePolicy::retained_history`: the witnessed
    /// journal plus the protected metadata held in bodies.pack (after an
    /// import the metadata lives there, shrinking the journal while the
    /// decoders' metadata reads stay the same). Ceilings are unchanged.
    pub(super) fn history_scan_basis(&self) -> u64 {
        self.head
            .length()
            .saturating_add(self.entries.protected_metadata_blob_bytes())
    }
    pub(super) fn meta_bytes(&self) -> u64 {
        self.meta_bytes
    }
    pub(super) fn body_bytes(&self) -> u64 {
        self.body_bytes
    }
    pub(super) fn body_identity(&self) -> PinnedFileIdentity {
        self.body_identity
    }
    pub(super) fn entries(&self) -> &Arc<UnboundEntries> {
        &self.entries
    }
    pub(super) fn escrow_bookkeeping(&self) -> &EscrowBookkeeping {
        &self.escrow
    }
    pub(super) fn escrow_bookkeeping_mut(&mut self) -> &mut EscrowBookkeeping {
        &mut self.escrow
    }
    pub(super) fn live_owner_nonce(&self) -> [u8; 32] {
        self.live_owner_nonce
    }
    /// Bytes as of the last complete observation; entries recomputed NOW on
    /// the one live definition (bootstrap + current rows + live grants), so
    /// a grant activated or dropped since the last advance is reflected.
    pub(super) fn capacity_charge(&self) -> Result<Charge, StoreError> {
        if self.held {
            return Err(StoreError::IncompleteEvidence);
        }
        let entries = live_entries(
            self.record_count,
            self.live_grants.get(),
            &self.escrow,
            usize::MAX,
        )?
        .checked_add(self.entry_base)
        .ok_or(StoreError::ScanLimit)?;
        Ok(Charge {
            entries,
            ..self.charged
        })
    }
    /// Shared in-memory live-grant counter (runtime grants register here).
    pub(super) fn live_grant_entries(&self) -> LiveGrantEntries {
        self.live_grants.clone()
    }
    /// Fresh native/witness continuity only for this EXACT typed observation.
    /// A head or tail advance invalidates it; no aggregate can update it.
    pub(super) fn reverify(
        &mut self,
        usage: &mut VerifiedPackUsage<'_>,
        bodies: &mut BodyPack,
    ) -> Result<(), StoreError> {
        if self.held {
            return Err(StoreError::IncompleteEvidence);
        }
        let result = (|| {
            usage.reverify()?;
            if usage.context() != self.context
                || usage.head() != self.head
                || usage.physical_bytes() != self.meta_bytes
                || bodies.context() != self.context
                || bodies.live_owner_nonce() != self.live_owner_nonce
                || usage.live_owner_nonce() != self.live_owner_nonce
                || bodies.identity() != self.body_identity
                || bodies.checked_length()? != self.body_bytes
                || self.escrow.context() != self.context
                || self.escrow.head() != self.head
            {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok(())
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }
    pub(super) fn has_import_seal(&self) -> bool {
        !self.held && self.import.is_some()
    }
}

/// One complete current-record traversal. Body bytes are not read here;
/// descriptor bounds/native custody and original metadata semantics are
/// separate checks. Caller runs the original complete semantic decoder before
/// any Live conversion. All failures hold the SAME journal owner.
pub(super) fn verify_current_state(
    journal: &mut RecoveryJournal,
    bodies: &mut BodyPack,
    policy: StorePolicy,
    remaining_metadata_bytes: &mut u64,
    release_previous: bool,
) -> Result<CompleteTypedAccounting, StoreError> {
    let result = (|| {
        policy.validate()?;
        let context = journal.context();
        let head = journal.head()?;
        let bootstrap = journal.bootstrap_descriptor()?;
        if bodies.context() != context
            || bodies.live_owner_nonce() != journal.live_owner_nonce()
            || bodies.identity() != bootstrap.bodies_native_identity()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let body_bytes = bodies.checked_length()?;
        let mut entries = EntryFold::new(policy)?;
        let mut escrow = EscrowAccountingFold::new(context, head, policy)?;
        // Escrow replay covers every retained escrow event: its allowance
        // scales with the authenticated journal (bounded by policy).
        let replay_policy = policy.retained_history(head.length(), journal.charged_entries());
        let mut replay_budget = ReplayBudget {
            records: replay_policy.max_entries,
            bytes: replay_policy.max_metadata_bytes_per_scan,
        };
        let mut import = None;
        let mut observed = 0usize;
        crate::recovery_pack_runtime::open_stage("typed_visit");
        let complete = journal.visit_current(remaining_metadata_bytes, |record| {
            observed = observed.checked_add(1).ok_or(StoreError::ScanLimit)?;
            match decode(record)?.0 {
                RecordKind::Entry => entries.observe(record),
                RecordKind::Escrow => escrow.visit(record, &mut replay_budget),
                RecordKind::ImportVerified => {
                    if import.is_some() {
                        return Err(StoreError::CorruptEvidence);
                    }
                    import = Some(ImportSeal::decode(record)?);
                    Ok(())
                }
            }
        })?;
        require_complete(&complete, context, head, observed)?;
        crate::recovery_pack_runtime::open_stage("typed_entries");
        let entries = Arc::new(entries.finish()?);
        crate::recovery_pack_runtime::open_stage("typed_escrow");
        let mut escrow = escrow.finish(&complete)?;
        crate::recovery_pack_runtime::open_stage("typed_counts");
        if entries
            .count()?
            .checked_add(escrow.event_count())
            .and_then(|count| count.checked_add(usize::from(import.is_some())))
            != Some(complete.count())
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let source = entries.source_roster()?;
        if import
            .as_ref()
            .is_some_and(|seal| !seal.matches(bootstrap, source))
        {
            return Err(StoreError::IncompleteEvidence);
        }
        crate::recovery_pack_runtime::open_stage("typed_body_layout");
        let unresolved_tail =
            verify_layout(&entries, &escrow, bootstrap, body_bytes, import.as_ref())?;
        crate::recovery_pack_runtime::open_stage("typed_quota");
        if release_previous {
            // Open-time fold: every folded grant ended with its previous owner
            // process; return each one's unspent allowance to capacity.
            escrow.release_all_grants()?;
        }
        // A fresh observation has no live runtime grant (open released every
        // folded grant); only an unreleased migration grant can be live.
        let live_grants = LiveGrantEntries::default();
        let granted = effective_granted(
            escrow.charged()?,
            escrow.live_remaining()?,
            bootstrap,
            head.length()
                .checked_add(body_bytes)
                .ok_or(StoreError::Quota)?,
            live_entries(
                complete.count(),
                live_grants.get(),
                &escrow,
                journal.charged_entries(),
            )?,
        );
        let charged = Charge {
            physical_bytes: bootstrap
                .bootstrap_bytes()
                .checked_add(granted.physical_bytes)
                .ok_or(StoreError::Quota)?,
            reservation_bytes: granted.reservation_bytes,
            entries: bootstrap
                .bootstrap_entries()
                .checked_add(granted.entries)
                .ok_or(StoreError::ScanLimit)?,
        };
        let data_ceiling = bootstrap
            .bootstrap_bytes()
            .checked_sub(bootstrap.witness_bytes())
            .and_then(|base| base.checked_add(granted.physical_bytes))
            .ok_or(StoreError::Quota)?;
        let actual_bytes = head
            .length()
            .checked_add(body_bytes)
            .ok_or(StoreError::Quota)?;
        if actual_bytes > data_ceiling
            || charged
                .physical_bytes
                .checked_add(charged.reservation_bytes)
                .is_none_or(|bytes| bytes > policy.max_state_bytes)
            || charged.entries > policy.max_entries
        {
            return Err(StoreError::Quota);
        }
        let nonce = journal.live_owner_nonce();
        let mut proof = CompleteTypedAccounting {
            context,
            head,
            key_commitment: complete.key_commitment(),
            record_count: complete.count(),
            meta_bytes: head.length(),
            body_bytes,
            body_identity: bootstrap.bodies_native_identity(),
            charged,
            entries,
            escrow,
            import,
            live_owner_nonce: nonce,
            held: false,
            live_grants,
            entry_base: bootstrap.bootstrap_entries(),
            unresolved_tail,
        };
        crate::recovery_pack_runtime::open_stage("typed_reverify");
        let mut usage = journal.verified_pack_usage(remaining_metadata_bytes)?;
        proof.reverify(&mut usage, bodies)?;
        Ok(proof)
    })();
    if result.is_err() {
        journal.hold_for_witness_failure();
    }
    result
}

fn require_complete(
    visit: &CompleteRecordVisit,
    context: JournalContext,
    head: JournalHead,
    observed: usize,
) -> Result<(), StoreError> {
    if visit.context() != context || visit.head() != head || visit.count() != observed {
        Err(StoreError::IncompleteEvidence)
    } else {
        Ok(())
    }
}

/// Complete body layout. Committed regions, sorted by offset, must tile
/// [0, body_length) with no gap or overlap:
/// - a Materialized claim (upload or migration) covers exactly its extent and
///   its Blob extents tile it contiguously (each Blob in exactly one such
///   claim; exact-range Blobs must match its SHA-256);
/// - an UNCERTAIN upload claim covers [offset, end) where end is the next
///   region's offset (or body_length when last) and offset <= end <=
///   offset + length. No Blob may reference it: its bytes stay charged and
///   are never read as data. (Its append was interrupted; length is unknown.)
///
/// The only other admitted state is an interrupted append still pending.
/// exactly one Pending upload claim starting at the committed tail with
/// body_length <= its offset + length. It is returned for resolution to
/// Uncertain; every other gap, overlap or unreferenced tail still refuses.
fn verify_layout(
    entries: &UnboundEntries,
    escrow: &EscrowBookkeeping,
    bootstrap: BootstrapDescriptor,
    body_length: u64,
    import: Option<&ImportSeal>,
) -> Result<Vec<UnresolvedTail>, StoreError> {
    let mut extents = Vec::<&BodyExtent>::new();
    for (_, entry) in entries.values()? {
        if let EntryValue::Blob { extent, .. } = entry.value() {
            if extent.native_identity() != bootstrap.bodies_native_identity() {
                return Err(StoreError::IncompleteEvidence);
            }
            extents.push(extent);
        }
    }
    extents.sort_by_key(|extent| extent.offset());
    // (offset, length, materialized)
    let mut regions = Vec::<(BodyAppendCommitment, bool)>::new();
    let mut pending = Vec::<(UnresolvedTail, BodyAppendCommitment)>::new();
    escrow.visit_body_claims(|grant, operation, step, disposition, body| {
        match disposition {
            BodyClaimDisposition::Materialized { .. } => regions.push((body.clone(), true)),
            BodyClaimDisposition::Uncertain => regions.push((body.clone(), false)),
            BodyClaimDisposition::Pending => pending.push(((grant, operation, step), body.clone())),
        }
        Ok(())
    })?;
    let mut matching_import = 0;
    escrow.visit_migration_claims(|_, source, source_entries, source_bytes, claim| {
        if source != bootstrap.planned_source_commitment() {
            return Err(StoreError::CorruptEvidence);
        }
        if let Some((BodyClaimDisposition::Materialized { .. }, body)) = claim {
            // v3: the imported originals; v4: every carried row and body
            // (ImportSeal::region). Exactly one region at offset 0 either way.
            if let Some(seal) = import
                && ((source_entries, source_bytes) != seal.region()
                    || body.offset() != 0
                    || body.length() != seal.imported_body_length
                    || body.sha256() != seal.concatenation_sha256)
            {
                return Err(StoreError::CorruptEvidence);
            }
            matching_import += 1;
            regions.push((body.clone(), true));
        }
        Ok(())
    })?;
    if import.is_some_and(|seal| seal.region().1 != 0) && matching_import != 1 {
        return Err(StoreError::IncompleteEvidence);
    }
    // Uncertain (possibly empty) regions order before a Materialized region
    // at the same offset.
    // Same-offset Uncertain regions order by length so the longest (the only
    // one that may hold bytes) is last: deterministic, never data-bearing.
    regions.sort_by_key(|(claim, materialized)| (claim.offset(), *materialized, claim.length()));
    let mut cursor = 0u64;
    let mut materialized = Vec::<&BodyAppendCommitment>::new();
    for (index, (claim, is_materialized)) in regions.iter().enumerate() {
        if claim.native_identity() != bootstrap.bodies_native_identity() || claim.offset() != cursor
        {
            return Err(StoreError::CorruptEvidence);
        }
        let end = claim
            .offset()
            .checked_add(claim.length())
            .ok_or(StoreError::Quota)?;
        cursor = if *is_materialized {
            materialized.push(claim);
            end
        } else {
            let next = regions
                .get(index + 1)
                .map_or(body_length, |(next, _)| next.offset());
            if next < claim.offset() {
                return Err(StoreError::CorruptEvidence);
            }
            if next > end {
                // Only the LAST region may be followed by more bytes than it
                // can hold, and only when an interrupted Pending append that
                // starts at this same offset covers all of them: those bytes
                // belong to that append (resolved to Uncertain next). This
                // region is attributed none; nothing here is ever readable.
                let trailing = index + 1 == regions.len()
                    && pending.iter().any(|(_, pending)| {
                        pending.native_identity() == bootstrap.bodies_native_identity()
                            && pending.offset() == claim.offset()
                            && pending
                                .offset()
                                .checked_add(pending.length())
                                .is_some_and(|pending_end| body_length <= pending_end)
                    });
                if !trailing {
                    return Err(StoreError::CorruptEvidence);
                }
                claim.offset()
            } else {
                next
            }
        };
    }
    // Pending upload claims starting at the committed tail are interrupted
    // appends (zero or more bytes written). Every one must be resolved to
    // Uncertain before writes resume; when bytes exist past the tail, at
    // least one of them must cover all of them, else the tail stays refused.
    let unresolved = pending
        .iter()
        .filter(|(_, claim)| {
            claim.native_identity() == bootstrap.bodies_native_identity()
                && claim.offset() == cursor
        })
        .collect::<Vec<_>>();
    if cursor != body_length
        && (cursor > body_length
            || !unresolved.iter().any(|(_, claim)| {
                claim
                    .offset()
                    .checked_add(claim.length())
                    .is_some_and(|end| body_length <= end)
            }))
    {
        return Err(StoreError::IncompleteEvidence);
    }
    let unresolved = unresolved
        .into_iter()
        .map(|(ids, _)| *ids)
        .collect::<Vec<_>>();
    // Blobs tile exactly the Materialized regions, in order.
    let mut blobs = extents.iter().peekable();
    for claim in &materialized {
        let end = claim.offset() + claim.length();
        let mut position = claim.offset();
        while position < end {
            let extent = blobs.next().ok_or(StoreError::IncompleteEvidence)?;
            if extent.offset() != position {
                return Err(StoreError::IncompleteEvidence);
            }
            if extent.offset() == claim.offset()
                && extent.length() == claim.length()
                && claim.sha256() != extent.ciphertext_sha256()
            {
                return Err(StoreError::CorruptEvidence);
            }
            position = extent.end()?;
        }
        if position != end {
            return Err(StoreError::IncompleteEvidence);
        }
    }
    if blobs.next().is_some() {
        return Err(StoreError::IncompleteEvidence);
    }
    Ok(unresolved)
}

/// Stage 3 entry quota, the ONE live definition (excluding the sealed
/// bootstrap base): current index rows (entries + escrow + seal, exactly as
/// the typed visit counts them) + unspent entries of every live runtime grant
/// (in memory) + unspent entries of an unreleased migration grant. Deleted
/// rows free capacity; journal items ever written never gate quota and are
/// kept only as an integrity bound (rows can never exceed them).
fn live_entries(
    current_rows: usize,
    live_grants: usize,
    escrow: &EscrowBookkeeping,
    journal_items: usize,
) -> Result<usize, StoreError> {
    if current_rows > journal_items {
        return Err(StoreError::IncompleteEvidence);
    }
    let migration = escrow.live_migration_entries()?;
    current_rows
        .checked_add(live_grants)
        .and_then(|n| n.checked_add(migration))
        .ok_or(StoreError::ScanLimit)
}

/// Charged grant liability, never below what is physically on disk: the
/// book (live grant maxima + spent part of ended grants) or, if larger, the
/// authenticated physical usage beyond the bootstrap base. Entries are the
/// live definition above (never the cumulative book or journal-item sum).
fn effective_granted(
    book: Charge,
    live: Charge,
    bootstrap: BootstrapDescriptor,
    actual_bytes: u64,
    live_entries: usize,
) -> Charge {
    let base = bootstrap
        .bootstrap_bytes()
        .saturating_sub(bootstrap.witness_bytes());
    Charge {
        physical_bytes: book.physical_bytes.max(
            actual_bytes
                .saturating_sub(base)
                .saturating_add(live.physical_bytes),
        ),
        reservation_bytes: book.reservation_bytes,
        entries: live_entries,
    }
}
