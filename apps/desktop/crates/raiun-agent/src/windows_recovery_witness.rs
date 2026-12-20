//! Head-only registry transactions. No mount, credential, upload or ACK action.
use super::super::windows_profile_registry::RecoveryJournalState;
use super::*;
use raiun_cloudfiles_windows::{
    EditRecordProtector, RecoveryCompactionAbortProof, RecoveryCompactionMarker,
    RecoveryCompactionPhase, RecoveryJournalContext, RecoveryJournalWitnessPersistence,
    RecoveryWitnessWritePermit, VerifiedRecoveryActivation, streamed_store::StoreError,
};
use raiun_control_windows::{LegacyRecoveryMetadataDirectory, PinnedDirectory};
use std::sync::Weak;

struct RegistryWitness {
    broker: Weak<WindowsProfiles>,
    protector: Arc<dyn EditRecordProtector>,
    planned_source: Option<[u8; 32]>,
}

impl WindowsProfiles {
    /// The lifetime broker lease is still required. The sink owns no native
    /// writer and cannot activate an import or change account reservations.
    pub(super) fn recovery_witness_store(
        self: &Arc<Self>,
        protector: Arc<dyn EditRecordProtector>,
        planned_source: Option<[u8; 32]>,
    ) -> Arc<dyn RecoveryJournalWitnessPersistence> {
        Arc::new(RegistryWitness {
            broker: Arc::downgrade(self),
            protector,
            planned_source,
        })
    }
}

impl RegistryWitness {
    fn bind_state(
        broker: &WindowsProfiles,
        context: &RecoveryJournalContext,
    ) -> Result<LegacyRecoveryMetadataDirectory, StoreError> {
        let storage = broker
            .storage
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        let path = storage.local_edit_state_directory();
        let parent = PinnedDirectory::open(path.parent().ok_or(StoreError::Invalid)?)
            .map_err(|_| StoreError::Io)?;
        let state = LegacyRecoveryMetadataDirectory::open_under(
            &parent,
            path.file_name().ok_or(StoreError::Invalid)?,
        )
        .map_err(|_| StoreError::Io)?;
        state.verify_path().map_err(|_| StoreError::Io)?;
        if state.identity() != context.original_state() {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(state)
    }

    fn authenticated_head(
        &self,
        context: &RecoveryJournalContext,
        state: &RecoveryJournalState,
    ) -> Result<[u8; 84], StoreError> {
        let original = context.original_state();
        if state.original_state() != (original.volume_serial, original.file_index)
            || state.storage_scope_digest() != context.scope_digest()
            || state.owner_context_digest() != context.owner_context_digest()
            || self
                .planned_source
                .is_some_and(|expected| expected != state.source_commitment())
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let head = context.open_witness(&*self.protector, state.sealed_head())?;
        if state.head() != head {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(head)
    }

    /// `authenticated_head` without the planned-source pin: context, digests
    /// and the DPAPI-sealed head only (compaction reads its own marker).
    fn authenticated_head_unplanned(
        &self,
        context: &RecoveryJournalContext,
        state: &RecoveryJournalState,
    ) -> Result<[u8; 84], StoreError> {
        let original = context.original_state();
        if state.original_state() != (original.volume_serial, original.file_index)
            || state.storage_scope_digest() != context.scope_digest()
            || state.owner_context_digest() != context.owner_context_digest()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let head = context.open_witness(&*self.protector, state.sealed_head())?;
        if state.head() != head {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(head)
    }

    /// The pending marker after authenticating the head AND opening the
    /// sealed marker, which must equal its plaintext mirror exactly.
    fn authenticated_marker(
        &self,
        context: &RecoveryJournalContext,
        state: &RecoveryJournalState,
    ) -> Result<Option<RecoveryCompactionMarker>, StoreError> {
        self.authenticated_head_unplanned(context, state)?;
        let Some(pending) = state.compaction() else {
            return Ok(None);
        };
        let opened =
            RecoveryCompactionMarker::open(&*self.protector, context, pending.sealed_marker())?;
        if &opened != pending.marker() {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(Some(opened))
    }

    /// Identity-bound layout check (names are never authority on their own).
    fn verify_compaction_layout(
        &self,
        broker: &WindowsProfiles,
        marker: &RecoveryCompactionMarker,
        check: LayoutCheck,
    ) -> Result<(), StoreError> {
        use raiun_cloudfiles_windows::{
            RECOVERY_LOOSE_V2_DIRECTORY as V2, RECOVERY_PACK_DIRECTORY as V3,
            RECOVERY_RETIRED_PARENT, RecoveryCompactionPhase as Phase,
        };
        let storage = broker
            .storage
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state = storage.local_edit_state_directory();
        let parent = state.parent().ok_or(StoreError::Invalid)?;
        let retired = parent
            .join(RECOVERY_RETIRED_PARENT)
            .join(&marker.retired_name);
        // Staging lives inside this run's retired directory (never charged
        // roots): `<retired>/<staging_name>/cloud-files-edit-journal-v2`.
        let staging = retired.join(&marker.staging_name).join(V2);
        let at = |path: &std::path::Path| -> Result<Option<(u32, u64)>, StoreError> {
            match std::fs::symlink_metadata(path) {
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
                Err(_) => Err(StoreError::Io),
                Ok(_) => {
                    let pinned = PinnedDirectory::open(path).map_err(|_| StoreError::Io)?;
                    let id = pinned.identity();
                    Ok(Some((id.volume_serial, id.file_index)))
                }
            }
        };
        let v3_now = at(&state.join(V3))?;
        let v2_now = at(&state.join(V2))?;
        let staged = at(&staging)?;
        let retired_v3 = at(&retired.join(V3))?;
        let retired_v2 = at(&retired.join(V2))?;
        // The layout once every move up to and including `done` completed.
        let done = match check {
            LayoutCheck::Moved(phase) => phase,
            LayoutCheck::Import => Phase::ObserveVerified,
        };
        let v3_moved = done >= Phase::MovingOldV3;
        let v2_moved = done >= Phase::MovingOldV2;
        let staged_moved = done >= Phase::MovingStaged;
        let ok = match check {
            // Import: the migration has just created a DIFFERENT v3 store.
            LayoutCheck::Import => v3_now.is_some_and(|id| id != marker.old_v3_dir),
            LayoutCheck::Moved(_) if v3_moved => v3_now.is_none(),
            LayoutCheck::Moved(_) => v3_now == Some(marker.old_v3_dir),
        } && (if v3_moved {
            retired_v3 == Some(marker.old_v3_dir)
        } else {
            retired_v3.is_none()
        }) && (if v2_moved {
            retired_v2 == Some(marker.old_v2_root)
        } else {
            retired_v2.is_none() && v2_now == Some(marker.old_v2_root)
        }) && (if staged_moved {
            v2_now == Some(marker.staged_v2_root) && staged.is_none()
        } else {
            staged == Some(marker.staged_v2_root) && (v2_moved == v2_now.is_none())
        });
        if ok {
            Ok(())
        } else {
            Err(StoreError::IncompleteEvidence)
        }
    }

    /// Exact-CAS publication of one compaction transition with full-image
    /// readback (the same storage discipline as every head transition).
    fn publish_compaction(
        &self,
        broker: &WindowsProfiles,
        registry_slot: &mut Registry,
        actual: &Registry,
        current: &RecoveryJournalState,
        next: RecoveryJournalState,
    ) -> Result<(), StoreError> {
        let candidate = actual
            .with_recovery_journal(Some(current), next.clone())
            .map_err(|_| StoreError::CorruptEvidence)?;
        let encoded = candidate
            .encode()
            .map_err(|_| StoreError::CorruptEvidence)?;
        let storage = broker
            .storage
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        storage
            .save_profile_registry(&encoded)
            .map_err(|_| StoreError::PublicationUncertain)?;
        let readback = storage
            .load_profile_registry()
            .map_err(|_| StoreError::PublicationUncertain)?
            .ok_or(StoreError::PublicationUncertain)?;
        if readback != encoded {
            return Err(StoreError::PublicationUncertain);
        }
        let verified = Registry::decode_or_default(Some(&readback))
            .map_err(|_| StoreError::PublicationUncertain)?;
        if verified.recovery_journal() != Some(&next) {
            return Err(StoreError::PublicationUncertain);
        }
        *registry_slot = verified;
        Ok(())
    }

    fn load_exact_registry(
        broker: &WindowsProfiles,
        expected: &Registry,
    ) -> Result<Registry, StoreError> {
        let storage = broker
            .storage
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        let actual = storage
            .load_profile_registry()
            .map_err(|_| StoreError::Io)?
            .ok_or(StoreError::IncompleteEvidence)?;
        let encoded = expected.encode().map_err(|_| StoreError::CorruptEvidence)?;
        if actual != encoded {
            return Err(StoreError::IncompleteEvidence);
        }
        Registry::decode_or_default(Some(&actual)).map_err(|_| StoreError::CorruptEvidence)
    }
}

impl RecoveryJournalWitnessPersistence for RegistryWitness {
    fn read_live_authenticated(
        &self,
        context: &RecoveryJournalContext,
    ) -> Result<([u8; 84], [u8; 32]), StoreError> {
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        let state = broker.state.lock().map_err(|_| StoreError::Io)?;
        // A cached phase flag or plaintext head is insufficient: bind this
        // exact physical registry to the broker's whole current byte image,
        // decode every field, and authenticate the current DPAPI-sealed head.
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let current = actual
            .recovery_journal()
            .ok_or(StoreError::IncompleteEvidence)?;
        // A pending offline compaction is never an ordinary Live open.
        if !current.is_live() || current.compaction().is_some() {
            return Err(StoreError::IncompleteEvidence);
        }
        let head = self.authenticated_head(context, current)?;
        let source = current.source_commitment();
        drop(state);
        state_pin.verify_path().map_err(|_| StoreError::Io)?;
        Ok((head, source))
    }

    fn activate_import_and_readback(
        &self,
        context: &RecoveryJournalContext,
        activation: VerifiedRecoveryActivation,
        permit: RecoveryWitnessWritePermit,
    ) -> Result<[u8; 84], StoreError> {
        if activation.context() != *context || activation.live_owner_nonce() == [0; 32] {
            return Err(StoreError::IncompleteEvidence);
        }
        let head = activation.head_bytes();
        let source = activation.source_commitment();
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        let mut state = broker.state.lock().map_err(|_| StoreError::Io)?;
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let current = actual
            .recovery_journal()
            .ok_or(StoreError::IncompleteEvidence)?;
        if current.is_live()
            || current.source_commitment() != source
            || self.authenticated_head(context, current)? != head
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let next = current
            .with_import_verified(source)
            .map_err(|_| StoreError::CorruptEvidence)?;
        let candidate = actual
            .with_recovery_journal(Some(current), next)
            .map_err(|_| StoreError::CorruptEvidence)?;
        let encoded = candidate
            .encode()
            .map_err(|_| StoreError::CorruptEvidence)?;
        permit
            .consume(
                context,
                Some(&head),
                &head,
                encoded.len() as u64,
                encoded.len() as u64,
                2,
            )
            .map_err(|_| StoreError::Quota)?;
        let storage = broker
            .storage
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        storage
            .save_profile_registry(&encoded)
            .map_err(|_| StoreError::PublicationUncertain)?;
        let readback = storage
            .load_profile_registry()
            .map_err(|_| StoreError::PublicationUncertain)?
            .ok_or(StoreError::PublicationUncertain)?;
        if readback != encoded {
            return Err(StoreError::PublicationUncertain);
        }
        let verified = Registry::decode_or_default(Some(&readback))
            .map_err(|_| StoreError::PublicationUncertain)?;
        let imported = verified
            .recovery_journal()
            .ok_or(StoreError::PublicationUncertain)?;
        if !imported.is_live()
            || imported.source_commitment() != source
            || self.authenticated_head(context, imported)? != head
        {
            return Err(StoreError::PublicationUncertain);
        }
        // Import phase changes no account/root exclusion or credential facts.
        // Runtime construction is separately gated by the complete sealed
        // store and its fresh native/SDK context.
        state.registry = verified;
        drop(state);
        state_pin
            .verify_path()
            .map_err(|_| StoreError::PublicationUncertain)?;
        Ok(head)
    }

    fn read_authenticated(
        &self,
        context: &RecoveryJournalContext,
    ) -> Result<Option<[u8; 84]>, StoreError> {
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        let state = broker.state.lock().map_err(|_| StoreError::Io)?;
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let result = actual
            .recovery_journal()
            .map(|head| self.authenticated_head(context, head))
            .transpose()?;
        drop(state);
        state_pin.verify_path().map_err(|_| StoreError::Io)?;
        Ok(result)
    }

    fn compare_exchange_and_readback(
        &self,
        context: &RecoveryJournalContext,
        expected: Option<&[u8; 84]>,
        next: &[u8; 84],
        permit: RecoveryWitnessWritePermit,
    ) -> Result<[u8; 84], StoreError> {
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        let sealed = context.seal_witness(&*self.protector, next)?;
        // Compaction import (inert while disabled): the migration's create
        // CAS (expected None) may replace ONLY a Pending(ObserveVerified)
        // state whose sealed marker, layout and staged roster all match.
        let compaction_layout =
            if raiun_cloudfiles_windows::RECOVERY_COMPACTION_ENABLED && expected.is_none() {
                let snapshot = broker.state.lock().map_err(|_| StoreError::Io)?;
                let marker = snapshot
                    .registry
                    .recovery_journal()
                    .and_then(|value| value.compaction())
                    .map(|pending| pending.marker().clone());
                drop(snapshot);
                if let Some(marker) = &marker {
                    self.verify_compaction_layout(&broker, marker, LayoutCheck::Import)?;
                }
                marker
            } else {
                None
            };
        let mut state = broker.state.lock().map_err(|_| StoreError::Io)?;
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let current = actual.recovery_journal();
        let compacting = match (&compaction_layout, current) {
            (Some(checked), Some(value)) => {
                let marker = self.authenticated_marker(context, value)?;
                if marker.as_ref() != Some(checked)
                    || checked.reverting
                    || checked.phase
                        != raiun_cloudfiles_windows::RecoveryCompactionPhase::ObserveVerified
                    || self.planned_source != Some(checked.staged_roster)
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                true
            }
            _ => false,
        };
        if !compacting {
            // Unchanged ordinary path.
            let current_head = current
                .map(|value| self.authenticated_head(context, value))
                .transpose()?;
            if current_head.as_ref() != expected {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        let candidate_head = match current {
            Some(current) if compacting => current.importing_after_compaction(
                next.to_vec(),
                sealed,
                self.planned_source.ok_or(StoreError::IncompleteEvidence)?,
            ),
            Some(current) => current.with_next_head(next.to_vec(), sealed),
            None => {
                let original = context.original_state();
                RecoveryJournalState::importing(
                    original.volume_serial,
                    original.file_index,
                    context.scope_digest(),
                    context.owner_context_digest(),
                    next.to_vec(),
                    sealed,
                    self.planned_source.ok_or(StoreError::IncompleteEvidence)?,
                )
            }
        }
        .map_err(|_| StoreError::CorruptEvidence)?;
        let candidate = actual
            .with_recovery_journal(current, candidate_head)
            .map_err(|_| StoreError::CorruptEvidence)?;
        let encoded = candidate
            .encode()
            .map_err(|_| StoreError::CorruptEvidence)?;
        let storage = broker
            .storage
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        permit
            .consume(
                context,
                expected,
                next,
                encoded.len() as u64,
                encoded.len() as u64,
                2,
            )
            .map_err(|_| StoreError::Quota)?;
        storage
            .save_profile_registry(&encoded)
            .map_err(|_| StoreError::PublicationUncertain)?;
        let readback = storage
            .load_profile_registry()
            .map_err(|_| StoreError::PublicationUncertain)?
            .ok_or(StoreError::PublicationUncertain)?;
        if readback != encoded {
            return Err(StoreError::PublicationUncertain);
        }
        let verified = Registry::decode_or_default(Some(&readback))
            .map_err(|_| StoreError::PublicationUncertain)?;
        let verified_head = self.authenticated_head(
            context,
            verified
                .recovery_journal()
                .ok_or(StoreError::PublicationUncertain)?,
        )?;
        if &verified_head != next {
            return Err(StoreError::PublicationUncertain);
        }
        // Head metadata changes no exclusion/admission facts. Do not call
        // persist(): republishing SourceAdmissions would cancel live workers
        // on every journal frame solely because an Arc snapshot changed.
        state.registry = verified;
        drop(state);
        state_pin
            .verify_path()
            .map_err(|_| StoreError::PublicationUncertain)?;
        Ok(verified_head)
    }

    fn begin_compaction(
        &self,
        context: &RecoveryJournalContext,
        live_head: &[u8; 84],
        marker: &RecoveryCompactionMarker,
    ) -> Result<(), StoreError> {
        if !raiun_cloudfiles_windows::RECOVERY_COMPACTION_ENABLED
            || marker.phase != RecoveryCompactionPhase::Exported
        {
            return Err(StoreError::IncompleteEvidence);
        }
        marker.validate()?;
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        self.verify_compaction_layout(
            &broker,
            marker,
            LayoutCheck::Moved(RecoveryCompactionPhase::Exported),
        )?;
        let sealed = marker.seal(&*self.protector, context)?;
        let mut state = broker.state.lock().map_err(|_| StoreError::Io)?;
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let current = actual
            .recovery_journal()
            .ok_or(StoreError::IncompleteEvidence)?;
        if !current.is_live()
            || current.compaction().is_some()
            || self.authenticated_head_unplanned(context, current)? != *live_head
            || marker.old_head_digest[..] != live_head[44..76]
            || marker.old_store_id[..] != live_head[20..36]
            || marker.old_source_commitment != current.source_commitment()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let next = current
            .with_compaction_begun(marker.clone(), sealed)
            .map_err(|_| StoreError::CorruptEvidence)?;
        self.publish_compaction(&broker, &mut state.registry, &actual, current, next)?;
        let published = state
            .registry
            .recovery_journal()
            .ok_or(StoreError::PublicationUncertain)?;
        if self.authenticated_marker(context, published)?.as_ref() != Some(marker) {
            return Err(StoreError::PublicationUncertain);
        }
        drop(state);
        state_pin
            .verify_path()
            .map_err(|_| StoreError::PublicationUncertain)
    }

    fn advance_compaction(
        &self,
        context: &RecoveryJournalContext,
        current_marker: &RecoveryCompactionMarker,
    ) -> Result<RecoveryCompactionMarker, StoreError> {
        if !raiun_cloudfiles_windows::RECOVERY_COMPACTION_ENABLED {
            return Err(StoreError::IncompleteEvidence);
        }
        let next_marker = current_marker.advanced()?;
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        // The move recorded by the CURRENT phase must be done, by identity.
        self.verify_compaction_layout(
            &broker,
            current_marker,
            LayoutCheck::Moved(current_marker.phase),
        )?;
        let sealed = next_marker.seal(&*self.protector, context)?;
        let mut state = broker.state.lock().map_err(|_| StoreError::Io)?;
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let current = actual
            .recovery_journal()
            .ok_or(StoreError::IncompleteEvidence)?;
        if self.authenticated_marker(context, current)?.as_ref() != Some(current_marker) {
            return Err(StoreError::IncompleteEvidence);
        }
        let next = current
            .with_compaction_advanced(next_marker.clone(), sealed)
            .map_err(|_| StoreError::CorruptEvidence)?;
        self.publish_compaction(&broker, &mut state.registry, &actual, current, next)?;
        let published = state
            .registry
            .recovery_journal()
            .ok_or(StoreError::PublicationUncertain)?;
        if self.authenticated_marker(context, published)?.as_ref() != Some(&next_marker) {
            return Err(StoreError::PublicationUncertain);
        }
        drop(state);
        state_pin
            .verify_path()
            .map_err(|_| StoreError::PublicationUncertain)?;
        Ok(next_marker)
    }

    fn revert_compaction(
        &self,
        context: &RecoveryJournalContext,
        current_marker: &RecoveryCompactionMarker,
    ) -> Result<RecoveryCompactionMarker, StoreError> {
        if !raiun_cloudfiles_windows::RECOVERY_COMPACTION_ENABLED {
            return Err(StoreError::IncompleteEvidence);
        }
        let next_marker = current_marker.reverted()?;
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        // Entering reverse only records intent (move p may or may not be
        // done). A reverse STEP requires move p undone: the layout of p-1.
        if current_marker.reverting {
            self.verify_compaction_layout(
                &broker,
                current_marker,
                LayoutCheck::Moved(next_marker.phase),
            )?;
        }
        let sealed = next_marker.seal(&*self.protector, context)?;
        let mut state = broker.state.lock().map_err(|_| StoreError::Io)?;
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let current = actual
            .recovery_journal()
            .ok_or(StoreError::IncompleteEvidence)?;
        if self.authenticated_marker(context, current)?.as_ref() != Some(current_marker) {
            return Err(StoreError::IncompleteEvidence);
        }
        let next = current
            .with_compaction_advanced(next_marker.clone(), sealed)
            .map_err(|_| StoreError::CorruptEvidence)?;
        self.publish_compaction(&broker, &mut state.registry, &actual, current, next)?;
        let published = state
            .registry
            .recovery_journal()
            .ok_or(StoreError::PublicationUncertain)?;
        if self.authenticated_marker(context, published)?.as_ref() != Some(&next_marker) {
            return Err(StoreError::PublicationUncertain);
        }
        drop(state);
        state_pin
            .verify_path()
            .map_err(|_| StoreError::PublicationUncertain)?;
        Ok(next_marker)
    }

    fn abort_compaction(
        &self,
        context: &RecoveryJournalContext,
        current_marker: &RecoveryCompactionMarker,
        proof: RecoveryCompactionAbortProof,
    ) -> Result<(), StoreError> {
        if !raiun_cloudfiles_windows::RECOVERY_COMPACTION_ENABLED
            || current_marker.phase != RecoveryCompactionPhase::Exported
            || proof.context() != *context
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        self.verify_compaction_layout(
            &broker,
            current_marker,
            LayoutCheck::Moved(RecoveryCompactionPhase::Exported),
        )?;
        let mut state = broker.state.lock().map_err(|_| StoreError::Io)?;
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let current = actual
            .recovery_journal()
            .ok_or(StoreError::IncompleteEvidence)?;
        if self.authenticated_marker(context, current)?.as_ref() != Some(current_marker)
            || self.authenticated_head_unplanned(context, current)? != proof.head()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let next = current
            .with_compaction_aborted()
            .map_err(|_| StoreError::CorruptEvidence)?;
        self.publish_compaction(&broker, &mut state.registry, &actual, current, next)?;
        drop(state);
        state_pin
            .verify_path()
            .map_err(|_| StoreError::PublicationUncertain)
    }

    fn read_pending_compaction_head(
        &self,
        context: &RecoveryJournalContext,
    ) -> Result<([u8; 84], [u8; 32]), StoreError> {
        if !raiun_cloudfiles_windows::RECOVERY_COMPACTION_ENABLED {
            return Err(StoreError::IncompleteEvidence);
        }
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        let state = broker.state.lock().map_err(|_| StoreError::Io)?;
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let current = actual
            .recovery_journal()
            .ok_or(StoreError::IncompleteEvidence)?;
        // Only a Pending state over a Live original; its sealed marker must
        // authenticate. No registry write of any kind.
        if !current.is_live() || self.authenticated_marker(context, current)?.is_none() {
            return Err(StoreError::IncompleteEvidence);
        }
        let head = self.authenticated_head_unplanned(context, current)?;
        let source = current.source_commitment();
        drop(state);
        state_pin.verify_path().map_err(|_| StoreError::Io)?;
        Ok((head, source))
    }

    fn read_compacted_from(
        &self,
        context: &RecoveryJournalContext,
    ) -> Result<Option<raiun_cloudfiles_windows::RecoveryCompactionSummary>, StoreError> {
        if !raiun_cloudfiles_windows::RECOVERY_COMPACTION_ENABLED {
            return Err(StoreError::IncompleteEvidence);
        }
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        let state = broker.state.lock().map_err(|_| StoreError::Io)?;
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let current = actual
            .recovery_journal()
            .ok_or(StoreError::IncompleteEvidence)?;
        self.authenticated_head_unplanned(context, current)?;
        let summary = current.compacted_from().cloned();
        drop(state);
        state_pin.verify_path().map_err(|_| StoreError::Io)?;
        Ok(summary)
    }

    fn read_compaction(
        &self,
        context: &RecoveryJournalContext,
    ) -> Result<Option<RecoveryCompactionMarker>, StoreError> {
        if !raiun_cloudfiles_windows::RECOVERY_COMPACTION_ENABLED {
            return Err(StoreError::IncompleteEvidence);
        }
        let broker = self
            .broker
            .upgrade()
            .ok_or(StoreError::IncompleteEvidence)?;
        let state_pin = Self::bind_state(&broker, context)?;
        let state = broker.state.lock().map_err(|_| StoreError::Io)?;
        let actual = Self::load_exact_registry(&broker, &state.registry)?;
        let current = actual
            .recovery_journal()
            .ok_or(StoreError::IncompleteEvidence)?;
        let marker = self.authenticated_marker(context, current)?;
        drop(state);
        state_pin.verify_path().map_err(|_| StoreError::Io)?;
        Ok(marker)
    }
}

/// Which completed-move layout `verify_compaction_layout` requires.
#[derive(Clone, Copy)]
enum LayoutCheck {
    /// Every move recorded up to and including this phase is done.
    Moved(RecoveryCompactionPhase),
    /// Migration create CAS: all moves done and a NEW v3 store present.
    Import,
}
