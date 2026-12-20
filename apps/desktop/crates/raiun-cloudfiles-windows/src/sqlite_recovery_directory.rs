//! SQLite backend for the existing encrypted recovery record tree.
use super::sqlite_recovery_body::{BodyReader, BodyStage};
use super::sqlite_recovery_namespace::{ColdReadProof, EntryKind, RecoveryNamespace, Token};
use super::*;
use std::io::{Cursor, SeekFrom};
use std::sync::Weak;

// A completion is a durable writer, not a speculative Prepare. Only its
// synchronous worker call waits for a quota turn. Clear the scope on unwind.
thread_local! {
    static COMPLETION_JOB: std::cell::RefCell<Option<crate::StreamedRecoveryJob>> = const { std::cell::RefCell::new(None) };
}
pub(crate) fn with_completion_quota<T>(
    job: crate::StreamedRecoveryJob,
    work: impl FnOnce() -> Result<T, StoreError>,
) -> Result<T, StoreError> {
    struct Reset;
    impl Drop for Reset {
        fn drop(&mut self) {
            COMPLETION_JOB.with(|slot| {
                slot.take();
            });
        }
    }
    if COMPLETION_JOB.with(|slot| slot.borrow().is_some()) {
        return Err(StoreError::Busy);
    }
    COMPLETION_JOB.with(|slot| slot.replace(Some(job)));
    let _reset = Reset;
    work()
}

struct SqliteDirectory {
    namespace: Arc<RecoveryNamespace>,
    token: Token,
    source: Option<Arc<crate::recovery_state::RecoveryStateRoot>>,
    cold_proof: Option<Weak<ColdReadProof>>,
    // The root is bound at database open. Children also retain their original
    // parent/name and object ID, so a replaced directory cannot be adopted.
    binding: Option<(Token, String, Token)>,
}

pub(super) fn root(namespace: Arc<RecoveryNamespace>) -> Result<Arc<dyn Directory>, StoreError> {
    directory_root(namespace, None, None)
}

pub(super) fn active_root(
    namespace: Arc<RecoveryNamespace>,
    source: Arc<crate::recovery_state::RecoveryStateRoot>,
) -> Result<Arc<dyn Directory>, StoreError> {
    source.verify_path().map_err(io_error)?;
    directory_root(namespace, Some(source), None)
}

pub(super) fn cold_history_root(
    namespace: Arc<RecoveryNamespace>,
    source: Arc<crate::recovery_state::RecoveryStateRoot>,
    proof: &Arc<ColdReadProof>,
) -> Result<Arc<dyn Directory>, StoreError> {
    source.verify_path().map_err(io_error)?;
    directory_root(namespace, Some(source), Some(Arc::downgrade(proof)))
}

fn directory_root(
    namespace: Arc<RecoveryNamespace>,
    source: Option<Arc<crate::recovery_state::RecoveryStateRoot>>,
    cold_proof: Option<Weak<ColdReadProof>>,
) -> Result<Arc<dyn Directory>, StoreError> {
    namespace.verify_root()?;
    Ok(Arc::new(SqliteDirectory {
        token: namespace.root(),
        namespace,
        source,
        cold_proof,
        binding: None,
    }))
}

impl SqliteDirectory {
    fn read_metadata_set<const N: usize>(
        &self,
        names: [&str; N],
        limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), StoreError>,
    ) -> Result<[Vec<u8>; N], StoreError> {
        if let Some(source) = &self.source {
            source.verify_path().map_err(io_error)?;
        }
        let bytes = self.namespace.read_metadata_set(
            &self.token,
            self.binding.as_ref(),
            names,
            limit,
            debit,
            self.cold_proof.as_ref(),
        )?;
        if let Some(source) = &self.source {
            source.verify_path().map_err(io_error)?;
        }
        Ok(bytes)
    }

    fn quota_lock(&self, for_allocation: bool) -> Result<Box<dyn PinnedRead>, StoreError> {
        self.verify()?;
        let Some(source) = &self.source else {
            return self.open(V2_QUOTA_LOCK);
        };
        if self.binding.is_some() {
            return Err(StoreError::Invalid);
        }
        let step = crate::owner_step::current_step();
        if let Some(parked) = take_parked_quota(step, source, &self.namespace) {
            return Ok(Box::new(SqliteGlobalQuota {
                native: Some(parked.native),
                source: Arc::clone(source),
                namespace: Arc::clone(&self.namespace),
                entered: false,
                held_since: None,
                for_allocation,
                locked: Some(QuotaHold {
                    step,
                    since: parked.since,
                    usage: parked.usage,
                    reused: true,
                }),
                turn: Some(parked.turn),
            }));
        }
        let original = windows::existing_loose_root(Arc::clone(source), V2_STORE_ROOT)?
            .ok_or(StoreError::IncompleteEvidence)?;
        Ok(Box::new(SqliteGlobalQuota {
            native: Some(original.open_quota_lock()?),
            source: Arc::clone(source),
            namespace: Arc::clone(&self.namespace),
            entered: false,
            held_since: None,
            for_allocation,
            locked: None,
            turn: None,
        }))
    }

    fn create_stage(
        &self,
        name: &str,
        target: Option<crate::LocalFileIdentity>,
    ) -> Result<(Box<dyn StageWrite>, Identity), StoreError> {
        let object = RecoveryNamespace::new_stage_object(name)?;
        let writer = BodyStage::new(
            Arc::clone(&self.namespace),
            self.token,
            name.to_owned(),
            object,
            target,
        );
        Ok((
            Box::new(writer),
            Identity::Sqlite {
                store_id: self.namespace.store_id(),
                object_id: object,
            },
        ))
    }
}

impl Directory for SqliteDirectory {
    fn verify(&self) -> Result<(), StoreError> {
        if let Some(source) = &self.source {
            source.verify_path().map_err(io_error)?;
        }
        self.namespace.verify_root()?;
        if let Some((parent, name, object)) = &self.binding {
            let entry = self.namespace.lookup_info(parent, name)?;
            if entry.kind != EntryKind::Directory
                || entry.token != self.token
                || entry.object != *object
            {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        Ok(())
    }

    fn entries(&self, limit: usize) -> Result<Vec<String>, StoreError> {
        self.verify()?;
        self.namespace.entries(&self.token, limit)
    }

    fn file_join_entries(&self, limit: usize) -> Result<Vec<String>, StoreError> {
        self.verify()?;
        if self.source.is_some() && self.binding.is_some() {
            self.namespace.file_join_entries(&self.token, limit)
        } else {
            self.namespace.entries(&self.token, limit)
        }
    }

    fn scoped_file_join_entries(
        &self,
        id: &str,
        limit: usize,
    ) -> Result<Option<ScopedFileJoinEntries>, StoreError> {
        self.verify()?;
        if self.source.is_some() && self.binding.is_some() {
            self.namespace
                .scoped_file_join_entries(&self.token, id, limit)
        } else {
            Ok(None)
        }
    }

    fn selected_record_entries(
        &self,
        id: &str,
        limit: usize,
    ) -> Result<Option<Vec<String>>, StoreError> {
        self.verify()?;
        self.namespace
            .selected_entries(&self.token, id, limit)
            .map(Some)
    }

    fn child(&self, name: &str, create: bool) -> Result<Arc<dyn Directory>, StoreError> {
        self.verify()?;
        let entry = self.namespace.child(&self.token, name, create)?;
        Ok(Arc::new(Self {
            namespace: Arc::clone(&self.namespace),
            token: entry.token,
            source: self.source.clone(),
            cold_proof: self.cold_proof.clone(),
            binding: Some((self.token, name.to_owned(), entry.object)),
        }))
    }

    fn create(&self, name: &str) -> Result<(Box<dyn StageWrite>, Identity), StoreError> {
        self.verify()?;
        if self.source.is_some() && self.binding.is_none() && name == V2_QUOTA_LOCK {
            // Startup proved the native lock already exists. The caller will
            // reopen it through open_quota_lock before requesting capacity.
            return Err(StoreError::IncompleteEvidence);
        }
        if name.ends_with(".stage") {
            return self.create_stage(name, None);
        }
        let entry = self.namespace.create_lock(&self.token, name)?;
        Ok((
            Box::new(EmptyStage),
            Identity::Sqlite {
                store_id: self.namespace.store_id(),
                object_id: entry.object,
            },
        ))
    }

    fn create_stage_for(
        &self,
        name: &str,
        target: crate::LocalFileIdentity,
    ) -> Result<(Box<dyn StageWrite>, Identity), StoreError> {
        self.verify()?;
        self.create_stage(name, Some(target))
    }

    fn persist_metadata_atomic(&self, name: &str, sealed: &[u8]) -> Result<bool, StoreError> {
        self.verify()?;
        self.namespace.insert_metadata(&self.token, name, sealed)?;
        Ok(true)
    }

    fn persist_group_atomic(
        &self,
        group: &MemberGroup<'_>,
    ) -> Result<Option<Vec<Identity>>, StoreError> {
        let store_id = self.namespace.store_id();
        let body = match group.body {
            None => None,
            Some((
                stage,
                name,
                Identity::Sqlite {
                    store_id: owner,
                    object_id,
                },
            )) if owner == store_id => Some((stage, name, object_id)),
            Some(_) => return Err(StoreError::IncompleteEvidence),
        };
        self.verify()?;
        let objects = self
            .namespace
            .publish_group(&self.token, body, group.members)?;
        Ok(Some(
            objects
                .into_iter()
                .map(|object_id| Identity::Sqlite {
                    store_id,
                    object_id,
                })
                .collect(),
        ))
    }

    fn file_join_revision(
        &self,
        selection: &FileJoinReadSet<'_>,
    ) -> Result<Option<FileJoinRevision>, StoreError> {
        self.verify()?;
        self.namespace
            .file_join_revision(&self.token, selection)
            .map(Some)
    }

    fn file_create_duplicate(
        &self,
        scope: &EditJournalScope,
        snapshot: &[u8; 32],
        file: crate::LocalFileIdentity,
        parent: crate::LocalFileIdentity,
        name: &str,
    ) -> Result<Option<bool>, StoreError> {
        self.verify()?;
        let Some(source) = &self.source else {
            return Ok(None);
        };
        self.namespace
            .file_create_duplicate(source, scope, snapshot, file, parent, name)
    }

    fn directory_create_owner(
        &self,
        scope: &EditJournalScope,
        native_file: crate::LocalFileIdentity,
        parent_file: crate::LocalFileIdentity,
        name: &str,
    ) -> Result<Option<Option<String>>, StoreError> {
        self.verify()?;
        let Some(source) = &self.source else {
            return Ok(None);
        };
        self.namespace
            .directory_create_owner(source, scope, native_file, parent_file, name)
    }

    fn persist_file_join_terminal(
        &self,
        terminal: &namespace_file_store::SealedFileJoinSettlement<'_>,
    ) -> Result<(), StoreError> {
        self.verify()?;
        // Recheck the original job after quota wait, external accounting
        // and parked-hold reuse, before entering the SQLite write. Once
        // started, the atomic settlement must run to a definite outcome.
        if COMPLETION_JOB.with(|slot| slot.borrow().as_ref().is_some_and(|job| job.is_stopped())) {
            return Err(StoreError::IncompleteEvidence);
        }
        self.namespace
            .persist_file_join_terminal(&self.token, terminal)
    }

    fn remote_verified_group_identity(&self) -> Option<RemoteVerifiedDirectoryIdentity> {
        let source = self.source.as_ref()?;
        let (_, _, object) = self.binding.as_ref()?;
        if self.cold_proof.is_some() {
            return None;
        }
        Some(RemoteVerifiedDirectoryIdentity {
            store_id: self.namespace.store_id(),
            token: self.token,
            object: *object,
            owner: Arc::as_ptr(&self.namespace) as usize,
            source: Arc::as_ptr(source) as usize,
        })
    }

    fn persist_remote_verified_group(
        &self,
        requests: &[namespace_file_store::PreparedRemoteVerified<'_>],
        external_usage: (u64, usize),
    ) -> Result<(), StoreError> {
        let identity = self
            .remote_verified_group_identity()
            .ok_or(StoreError::IncompleteEvidence)?;
        if requests
            .iter()
            .any(|request| request.directory_identity() != identity)
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let source = self
            .source
            .as_deref()
            .ok_or(StoreError::IncompleteEvidence)?;
        let binding = self
            .binding
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        self.namespace.persist_remote_verified_group(
            &self.token,
            binding,
            source,
            requests,
            external_usage,
        )
    }

    fn persist_capture_reservation(
        &self,
        reservation: &SealedCaptureReservation<'_>,
    ) -> Result<bool, StoreError> {
        self.verify()?;
        self.namespace.reserve_capture(&self.token, reservation)?;
        Ok(true)
    }

    fn read_metadata_checked(
        &self,
        name: &str,
        limit: u64,
        remaining: &mut u64,
    ) -> Result<Vec<u8>, StoreError> {
        self.read_metadata_with_debit(name, limit, &mut |length| {
            *remaining = remaining.checked_sub(length).ok_or(StoreError::ScanLimit)?;
            Ok(())
        })
    }

    fn read_metadata_with_debit(
        &self,
        name: &str,
        limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), StoreError>,
    ) -> Result<Vec<u8>, StoreError> {
        let [row] = self.read_metadata_set([name], limit, debit)?;
        Ok(row)
    }

    fn read_metadata_pair(
        &self,
        names: [&str; 2],
        budget: &mut Budget,
    ) -> Result<Option<[Vec<u8>; 2]>, StoreError> {
        self.read_metadata_set(names, META_LIMIT as u64, &mut |len| {
            budget.charge_bytes(len)
        })
        .map(Some)
    }

    fn metadata_sizes(&self, names: &[String]) -> Result<Vec<u64>, StoreError> {
        self.verify()?;
        self.namespace.metadata_sizes(&self.token, names)
    }

    fn publish(&self, stage: &str, final_name: &str, identity: Identity) -> Result<(), StoreError> {
        let Identity::Sqlite {
            store_id,
            object_id,
        } = identity
        else {
            return Err(StoreError::IncompleteEvidence);
        };
        if store_id != self.namespace.store_id() {
            return Err(StoreError::IncompleteEvidence);
        }
        self.verify()?;
        self.namespace
            .publish_stage(&self.token, stage, final_name, &object_id)?;
        Ok(())
    }

    fn open(&self, name: &str) -> Result<Box<dyn PinnedRead>, StoreError> {
        self.verify()?;
        let entry = self.namespace.lookup(&self.token, name)?;
        let data = match entry.kind {
            EntryKind::Lock => ReadData::Lock,
            EntryKind::Metadata => ReadData::Metadata(Cursor::new(
                entry.metadata.ok_or(StoreError::CorruptEvidence)?,
            )),
            EntryKind::Stage | EntryKind::Body => ReadData::Body(BodyReader::new(
                Arc::clone(&self.namespace),
                entry.object,
                entry.len,
                entry.digest,
            )?),
            _ => return Err(StoreError::IncompleteEvidence),
        };
        Ok(Box::new(SqliteRead {
            namespace: Arc::clone(&self.namespace),
            parent: self.token,
            name: name.to_owned(),
            object: entry.object,
            kind: entry.kind,
            length: entry.len,
            digest: entry.digest,
            data,
            locked: false,
        }))
    }

    fn open_quota_lock_for_inspection(&self) -> Result<Box<dyn PinnedRead>, StoreError> {
        self.quota_lock(false)
    }

    fn open_quota_lock(&self) -> Result<Box<dyn PinnedRead>, StoreError> {
        self.quota_lock(true)
    }

    fn external_recovery_usage(&self, _policy: StorePolicy) -> Result<(u64, usize), StoreError> {
        let source = self.source.as_ref().ok_or(StoreError::IncompleteEvidence)?;
        self.namespace.external_usage(source.identity())
    }

    fn accounted_usage(&self) -> Option<Result<(u64, usize), StoreError>> {
        self.source
            .as_ref()
            .map(|source| self.namespace.combined_usage(source.identity()))
    }

    fn has_atomic_capture_admission(&self) -> bool {
        self.source.is_some()
    }
}

/// Longest an owner step keeps one continuous native quota hold between uses.
const PARK_LIMIT: std::time::Duration = std::time::Duration::from_millis(500);

/// A continuous native hold this thread took in the current owner step.
struct QuotaHold {
    step: u64,
    since: std::time::Instant,
    /// Outside inventory measured while this same hold has been continuous.
    usage: Option<(u64, usize)>,
    reused: bool,
}

/// An owner step's native quota hold, kept between uses within that step.
/// While the native lock stays held no loose or legacy writer, in or out of
/// this process, can change the outside inventory, so the measurement taken
/// under it stays exact. Field order releases the native lock before the turn.
struct ParkedQuota {
    step: u64,
    source: raiun_control_windows::PinnedFileIdentity,
    namespace: Arc<RecoveryNamespace>,
    native: Box<dyn PinnedRead>,
    since: std::time::Instant,
    usage: Option<(u64, usize)>,
    turn: super::sqlite_quota_gate::QuotaTurn,
}

thread_local! {
    static PARKED_QUOTA: std::cell::RefCell<Option<ParkedQuota>> =
        const { std::cell::RefCell::new(None) };
}

/// Releases this thread's kept quota hold, if any. Called at the end of each
/// owner step, before the owner waits idle, and before any other native quota
/// lock attempt on this thread, which therefore sees exactly the old state.
pub(crate) fn release_parked_quota() {
    let parked = PARKED_QUOTA.with(|slot| slot.borrow_mut().take());
    drop(parked);
}

fn take_parked_quota(
    step: u64,
    source: &Arc<crate::recovery_state::RecoveryStateRoot>,
    namespace: &Arc<RecoveryNamespace>,
) -> Option<ParkedQuota> {
    let parked = PARKED_QUOTA.with(|slot| slot.borrow_mut().take())?;
    if step != 0
        && parked.step == step
        && parked.source == source.identity()
        && Arc::ptr_eq(&parked.namespace, namespace)
        && parked.since.elapsed() < PARK_LIMIT
        && !parked.turn.writer_waiting()
    {
        crate::recovery_checkpoint_timing::count_owner(
            crate::recovery_checkpoint_timing::OwnerCost::QuotaReuse,
        );
        return Some(parked);
    }
    drop(parked);
    None
}

/// Retains the exact native lock shared with loose and dedicated legacy
/// writers. While held, SQLite appends reuse the same outside inventory.
struct SqliteGlobalQuota {
    for_allocation: bool,
    /// None only while `drop` hands the locked handle to the step's park.
    native: Option<Box<dyn PinnedRead>>,
    source: Arc<crate::recovery_state::RecoveryStateRoot>,
    namespace: Arc<RecoveryNamespace>,
    entered: bool,
    /// Diagnostic only: which thread kind entered, and when.
    held_since: Option<(
        crate::recovery_checkpoint_timing::ThreadClass,
        std::time::Instant,
    )>,
    /// Set once `native` is locked, whether here or by an earlier use in the
    /// same owner step.
    locked: Option<QuotaHold>,
    /// In-process queue turn. Declared last so it is released only after
    /// `native` has dropped and released the file lock.
    turn: Option<super::sqlite_quota_gate::QuotaTurn>,
}

impl SqliteGlobalQuota {
    fn native(&self) -> &dyn PinnedRead {
        self.native
            .as_deref()
            .expect("native quota handle is present until drop")
    }
    fn native_mut(&mut self) -> &mut dyn PinnedRead {
        self.native
            .as_deref_mut()
            .expect("native quota handle is present until drop")
    }
}

impl Read for SqliteGlobalQuota {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        self.native_mut().read(output)
    }
}

impl Seek for SqliteGlobalQuota {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        self.native_mut().seek(from)
    }
}

impl PinnedRead for SqliteGlobalQuota {
    fn identity(&self) -> Identity {
        self.native().identity()
    }
    fn len(&self) -> Result<u64, StoreError> {
        self.native().len()
    }
    fn verify(&self) -> Result<(), StoreError> {
        self.source.verify_path().map_err(io_error)?;
        self.native().verify()
    }
    fn lock_exclusive(&mut self) -> Result<(), StoreError> {
        let class = crate::recovery_checkpoint_timing::thread_class();
        let started = std::time::Instant::now();
        let result = self.lock_exclusive_inner(class);
        crate::recovery_checkpoint_timing::record_quota_attempt(class, started, result.is_err());
        if result.is_err()
            && let Some(hold) = self.locked.as_mut()
        {
            // A failed use is never kept for the step's next use.
            hold.reused = false;
        }
        if result.is_ok() {
            self.held_since = Some((class, std::time::Instant::now()));
        }
        result
    }
}

impl SqliteGlobalQuota {
    fn lock_exclusive_inner(
        &mut self,
        class: crate::recovery_checkpoint_timing::ThreadClass,
    ) -> Result<(), StoreError> {
        use super::sqlite_quota_gate::{NATIVE_RETRY_WAIT, QUOTA_TURN_WAIT, gate_for, retry_busy};
        if self.entered {
            return Err(StoreError::Busy);
        }
        match &self.locked {
            // Kept from an earlier use in this owner step: the native lock
            // and the turn have been held continuously since then.
            Some(hold) if hold.reused => {}
            Some(_) => return Err(StoreError::Busy),
            None => {
                if self.turn.is_some() {
                    return Err(StoreError::Busy);
                }
                // Keep immediate Busy for speculative workers. A completion
                // waits only before publication, never retries a store write.
                let gate = gate_for(self.native().identity());
                let turn = if let Some(job) = COMPLETION_JOB.with(|slot| slot.borrow().clone()) {
                    use std::time::Instant;
                    let current = || {
                        if job.is_stopped() {
                            Err(StoreError::IncompleteEvidence)
                        } else {
                            Ok(())
                        }
                    };
                    let turn = gate.enter_completion(&job)?;
                    retry_busy(
                        NATIVE_RETRY_WAIT
                            .min(job.deadline().saturating_duration_since(Instant::now())),
                        || {
                            current()?;
                            self.native_mut().lock_exclusive()
                        },
                    )?;
                    current()?;
                    turn
                } else {
                    let owner =
                        matches!(class, crate::recovery_checkpoint_timing::ThreadClass::Owner);
                    let (wait, retry) = if owner {
                        (QUOTA_TURN_WAIT, NATIVE_RETRY_WAIT)
                    } else {
                        (std::time::Duration::ZERO, std::time::Duration::ZERO)
                    };
                    let turn = gate.enter(owner, wait)?;
                    retry_busy(retry, || self.native_mut().lock_exclusive())?;
                    turn
                };
                self.turn = Some(turn);
                self.locked = Some(QuotaHold {
                    step: crate::owner_step::current_step(),
                    since: std::time::Instant::now(),
                    usage: None,
                    reused: false,
                });
            }
        }
        self.verify()?;
        let known = self.locked.as_ref().and_then(|hold| hold.usage);
        let usage = match (self.for_allocation, known) {
            (true, Some(usage)) => Some(usage),
            (true, None) => Some(self.namespace.measure_external_inventory(&self.source)?),
            (false, _) => None,
        };
        if let (Some(hold), Some(usage)) = (self.locked.as_mut(), usage) {
            hold.usage = Some(usage);
        }
        self.verify()?;
        self.namespace
            .enter_external_admission(self.source.identity(), usage)?;
        self.entered = true;
        Ok(())
    }
}

impl Drop for SqliteGlobalQuota {
    fn drop(&mut self) {
        if let Some((class, since)) = self.held_since.take() {
            crate::recovery_checkpoint_timing::record_quota_hold(class, since);
        }
        let used = self.entered;
        if self.entered {
            self.namespace
                .leave_external_admission(self.source.identity());
        }
        // Keep a still-current owner-step hold for the step's next use, only
        // after a successful use (or an unused reuse). A queued writer needs
        // the next turn. Never reuse inventory after releasing the native lock.
        if let Some(hold) = self.locked.take()
            && (used || hold.reused)
            && hold.step != 0
            && hold.step == crate::owner_step::current_step()
            && hold.since.elapsed() < PARK_LIMIT
            && self
                .turn
                .as_ref()
                .is_some_and(|turn| !turn.writer_waiting())
            && let (Some(native), Some(turn)) = (self.native.take(), self.turn.take())
        {
            let parked = ParkedQuota {
                step: hold.step,
                source: self.source.identity(),
                namespace: Arc::clone(&self.namespace),
                native,
                since: hold.since,
                usage: hold.usage,
                turn,
            };
            let previous = PARKED_QUOTA.with(|slot| slot.borrow_mut().replace(parked));
            drop(previous);
        }
    }
}

#[cfg_attr(
    windows,
    expect(
        clippy::large_enum_variant,
        reason = "Preserve the existing by-value ownership and allocation behavior for this bounded operation"
    )
)]
enum ReadData {
    Lock,
    Metadata(Cursor<Vec<u8>>),
    Body(BodyReader),
}

struct SqliteRead {
    namespace: Arc<RecoveryNamespace>,
    parent: Token,
    name: String,
    object: Token,
    kind: EntryKind,
    length: u64,
    digest: Token,
    data: ReadData,
    locked: bool,
}

impl PinnedRead for SqliteRead {
    fn identity(&self) -> Identity {
        Identity::Sqlite {
            store_id: self.namespace.store_id(),
            object_id: self.object,
        }
    }

    fn len(&self) -> Result<u64, StoreError> {
        self.verify()?;
        Ok(self.length)
    }

    fn verify(&self) -> Result<(), StoreError> {
        let entry = self.namespace.lookup_info(&self.parent, &self.name)?;
        if entry.kind != self.kind
            || entry.object != self.object
            || entry.len != self.length
            || entry.digest != self.digest
        {
            return Err(StoreError::IncompleteEvidence);
        }
        if let ReadData::Body(body) = &self.data {
            body.verify()?;
        }
        Ok(())
    }

    fn lock_exclusive(&mut self) -> Result<(), StoreError> {
        if self.kind != EntryKind::Lock || self.locked {
            return Err(StoreError::IncompleteEvidence);
        }
        self.verify()?;
        self.namespace.try_lock(&self.object)?;
        self.locked = true;
        Ok(())
    }
}

impl Drop for SqliteRead {
    fn drop(&mut self) {
        if self.locked {
            self.namespace.unlock(&self.object);
        }
    }
}

impl Read for SqliteRead {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        match &mut self.data {
            ReadData::Lock => Ok(0),
            ReadData::Metadata(bytes) => bytes.read(out),
            ReadData::Body(body) => body.read(out),
        }
    }
}

impl Seek for SqliteRead {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        match &mut self.data {
            ReadData::Body(body) => body.seek(from),
            stream => {
                let current = match stream {
                    ReadData::Metadata(bytes) => bytes.position(),
                    _ => 0,
                };
                let next = match from {
                    SeekFrom::Start(n) => i128::from(n),
                    SeekFrom::Current(n) => i128::from(current) + i128::from(n),
                    SeekFrom::End(n) => i128::from(self.length) + i128::from(n),
                };
                if !(0..=i128::from(self.length)).contains(&next) {
                    return Err(io::Error::other(StoreError::Invalid));
                }
                if let ReadData::Metadata(bytes) = stream {
                    bytes.set_position(next as u64);
                }
                Ok(next as u64)
            }
        }
    }
}
