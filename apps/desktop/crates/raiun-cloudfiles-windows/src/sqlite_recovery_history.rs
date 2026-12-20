//! Provider-specific projections are reusable only across a complete set of witnessed edits.
use super::*;
use crate::recovery_pack_entries::EntryPath;
use crate::recovery_state::RecoveryStateRoot;
use crate::streamed_store::{
    DiscoveryBudget, V2_STORE_ROOT,
    recovery_history_index::{DecodedHistoryIndex, RefoldChange},
    scope_key, sqlite_recovery_directory,
};
use crate::{ConfiguredRootIdentity, EditJournalScope, ProviderScope};

pub(super) struct History {
    head: Head,
    provider: ProviderScope,
    physical: ConfiguredRootIdentity,
    index: DecodedHistoryIndex,
}

// One bounded, process-local set between decoder observations. Overflow, import or a different
// scope forces a full decode. No per-file history log is added to the database.
#[derive(Default)]
pub(super) struct Delta {
    base: Option<Head>,
    keys: BTreeSet<Token>,
}
impl Delta {
    /// Forget the incremental base: the next history use decodes in full.
    pub(super) fn invalidate(&mut self) {
        self.base = None;
        self.keys.clear();
    }
    pub(super) fn advance(&mut self, touched: roster::Touched<'_>) {
        if self.base.is_none() {
            return;
        }
        if let roster::Touched::Keys(keys) = touched {
            for key in keys {
                self.keys.insert(*key);
                if self.keys.len() > 256 {
                    *self = Self::default();
                    return;
                }
            }
        } else {
            *self = Self::default();
        }
    }
}

impl RecoveryNamespace {
    pub(in crate::streamed_store) fn file_create_duplicate(
        self: &Arc<Self>,
        source: &Arc<RecoveryStateRoot>,
        scope: &EditJournalScope,
        snapshot: &[u8; 32],
        file: crate::LocalFileIdentity,
        parent: crate::LocalFileIdentity,
        name: &str,
    ) -> Result<Option<bool>, StoreError> {
        // publish_fresh owns the quota lock. Only the actual provider/root that
        // bootstrapped this index can select it; the caller retains its original
        // duplicate scan when startup has not established a matching projection.
        let selected = self
            .history
            .lock()
            .map_err(|_| StoreError::Io)?
            .as_ref()
            .filter(|h| {
                h.provider.profile_id() == scope.profile_id
                    && h.provider.account_id() == scope.account_subject
                    && h.provider.server_origin() == scope.server_origin
                    && h.physical.volume_serial == scope.root_volume_serial
                    && h.physical.file_index == scope.root_file_index
            })
            .map(|h| (h.provider.clone(), h.physical));
        let Some((provider, physical)) = selected else {
            return Ok(None);
        };
        self.with_history(source, &provider, physical, Some(scope), |index| {
            index
                .file_create_duplicate(scope, snapshot, file, parent, name)
                .map(Some)
        })
    }

    /// Folder-publication duplicate rule from the verified index, under the
    /// publisher's quota lease, exactly as `file_create_duplicate` is used.
    pub(in crate::streamed_store) fn directory_create_owner(
        self: &Arc<Self>,
        source: &Arc<RecoveryStateRoot>,
        scope: &EditJournalScope,
        native_file: crate::LocalFileIdentity,
        parent_file: crate::LocalFileIdentity,
        name: &str,
    ) -> Result<Option<Option<String>>, StoreError> {
        let selected = self
            .history
            .lock()
            .map_err(|_| StoreError::Io)?
            .as_ref()
            .filter(|h| {
                h.provider.profile_id() == scope.profile_id
                    && h.provider.account_id() == scope.account_subject
                    && h.provider.server_origin() == scope.server_origin
                    && h.physical.volume_serial == scope.root_volume_serial
                    && h.physical.file_index == scope.root_file_index
            })
            .map(|h| (h.provider.clone(), h.physical));
        let Some((provider, physical)) = selected else {
            return Ok(None);
        };
        self.with_history(source, &provider, physical, Some(scope), |index| {
            Ok(index.directory_create_owner(scope, native_file, parent_file, name))
        })
    }

    fn changed_paths(
        &self,
        conn: &Connection,
        keys: &BTreeSet<Token>,
        scope: &EditJournalScope,
    ) -> Result<BTreeSet<EntryPath>, StoreError> {
        let scope_key = scope_key(scope)?;
        // The caller holds one SQLite read snapshot. Sibling changes share
        // authenticated directory rows only within that snapshot. Still walk
        // every chain, enforce depth, and check the scope of every leaf.
        let mut ancestors = std::collections::BTreeMap::<Token, (String, Token)>::new();
        let mut paths = BTreeSet::new();
        for key in keys {
            let Some((_, name, mut parent)) = self.find_row(conn, key)? else {
                // Body object keys can be touched alongside namespace keys. Only an existing
                // body header is independent evidence of that case. Unknown keys invalidate.
                let is_body: bool = conn
                    .cached_row(
                        "SELECT EXISTS(SELECT 1 FROM recovery_bodies WHERE id=?1)",
                        [key.as_slice()],
                        |row| row.get(0),
                    )
                    .map_err(db_error)?;
                if !is_body {
                    return Err(StoreError::IncompleteEvidence);
                }
                continue;
            };
            let mut parts = vec![name];
            while parent != self.root {
                if parts.len() >= 8 {
                    return Err(StoreError::ScanLimit);
                }
                let (name, next) = match ancestors.entry(parent) {
                    std::collections::btree_map::Entry::Occupied(row) => row.into_mut(),
                    std::collections::btree_map::Entry::Vacant(row) => {
                        let (ancestor, name, next) = self.get_row(conn, &parent)?;
                        if ancestor.kind != EntryKind::Directory {
                            return Err(StoreError::CorruptEvidence);
                        }
                        row.insert((name, next))
                    }
                };
                parts.push(name.clone());
                parent = *next;
            }
            if parts.get(1) != Some(&scope_key) {
                return Err(StoreError::IncompleteEvidence);
            }
            let mut path = EntryPath::root().child(V2_STORE_ROOT)?;
            for name in parts.iter().rev() {
                path = path.child(name)?;
            }
            paths.insert(path);
        }
        Ok(paths)
    }

    /// Caller holds the original virtual quota lock. Also bind the entire decode or refold
    /// to one verified database head; a commit during evaluation discards the result.
    pub(in crate::streamed_store) fn with_history<T>(
        self: &Arc<Self>,
        source: &Arc<RecoveryStateRoot>,
        provider: &ProviderScope,
        physical: ConfiguredRootIdentity,
        scope: Option<&EditJournalScope>,
        evaluate: impl FnOnce(&DecodedHistoryIndex) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let check_holder = |state: &OwnerState| {
            if state.external.as_ref().is_some_and(|active| {
                active.source == source.identity()
                    && active.holder == Some(std::thread::current().id())
            }) {
                Ok(())
            } else {
                Err(StoreError::IncompleteEvidence)
            }
        };
        let mut slot = self.history.lock().map_err(|_| StoreError::Io)?;
        // A speculative worker normally has no owner step. Scope just this
        // synchronous decode under its already-held quota. Keep data_version
        // checks on every access and leave the scope before final validation,
        // receipt installation, quota release or any retry wait.
        let inspection_step =
            (crate::owner_step::current_step() == 0).then(crate::OwnerStepScope::enter);
        let mut history = slot
            .take()
            .filter(|h| h.provider == *provider && h.physical == physical);
        let (head, policy, paths) = {
            let state = self.lock_owner()?;
            check_holder(&state)?;
            let conn = state.db.borrow_recovery_connection();
            read_snapshot(conn, |conn| {
                self.check_current(conn, &state.head)?;
                let (metadata_bytes, entries): (u64, usize) = conn
                    .cached_row(
                        "SELECT metadata_bytes, entries FROM recovery_usage WHERE id=1",
                        [],
                        |row| Ok((row.get(0)?, row.get(1)?)),
                    )
                    .map_err(db_error)?;
                let paths = match (&history, scope) {
                    (Some(h), Some(scope))
                        if h.head != state.head && state.delta.base == Some(h.head) =>
                    {
                        match self.changed_paths(conn, &state.delta.keys, scope) {
                            Ok(paths) => Some(paths),
                            Err(StoreError::IncompleteEvidence) => None,
                            Err(error) => return Err(error),
                        }
                    }
                    _ => None,
                };
                Ok((
                    state.head,
                    self.policy.retained_history(metadata_bytes, entries),
                    paths,
                ))
            })?
        };
        let history_current = history.as_ref().is_some_and(|saved| saved.head == head);
        let root = sqlite_recovery_directory::active_root(Arc::clone(self), Arc::clone(source))?;
        if let Some(h) = history.as_mut().filter(|h| h.head != head)
            && let (Some(paths), Some(scope)) = (paths.as_ref(), scope)
        {
            let changes: Vec<_> = paths
                .iter()
                .map(|p| RefoldChange::changed(p, scope))
                .collect();
            let mut budget = DiscoveryBudget::new(policy);
            // A different provider cannot reuse this candidate's scope for delta selection.
            if scope.profile_id == provider.profile_id()
                && scope.account_subject == provider.account_id()
                && scope.server_origin == provider.server_origin()
                && scope.root_file_index == physical.file_index
                && scope.root_volume_serial == physical.volume_serial
            {
                let refold_started = std::time::Instant::now();
                // Every change here belongs to the selected provider. Derive
                // new duplicate facts in the same pass as the provider rows.
                let result = h.index.apply_refolds(
                    Arc::clone(&root),
                    Arc::clone(&self.protector),
                    policy,
                    provider,
                    physical,
                    &changes,
                    &mut budget,
                );
                crate::recovery_checkpoint_timing::record_since(
                    crate::recovery_checkpoint_timing::OwnerCost::HistoryRefold,
                    refold_started,
                    result.is_err(),
                );
                match result {
                    Ok(()) => h.head = head,
                    // An unsupported edit family or exhausted delta budget needs the
                    // original full decoder. Preserve I/O and integrity failures.
                    Err(StoreError::IncompleteEvidence | StoreError::ScanLimit) => {}
                    Err(error) => return Err(error),
                }
            }
        }
        let h = match history {
            Some(h) if h.head == head => {
                crate::recovery_checkpoint_timing::count_owner(
                    crate::recovery_checkpoint_timing::OwnerCost::HistoryReuse,
                );
                h
            }
            _ => {
                let decode_started = std::time::Instant::now();
                let proof = self.cold_read_proof(source.identity(), head)?;
                let cold_root = match &proof {
                    Some(proof) => sqlite_recovery_directory::cold_history_root(
                        Arc::clone(self),
                        Arc::clone(source),
                        proof,
                    )?,
                    None => Arc::clone(&root),
                };
                let index = DecodedHistoryIndex::decode_complete_locked(
                    cold_root,
                    Arc::clone(&self.protector),
                    policy,
                    provider,
                    physical,
                    &mut DiscoveryBudget::new(policy),
                );
                crate::recovery_checkpoint_timing::record_since(
                    crate::recovery_checkpoint_timing::OwnerCost::HistoryFullDecode,
                    decode_started,
                    index.is_err(),
                );
                if let Err(error) = &index {
                    // Diagnostic only: the refusal kind and the pass allowance.
                    crate::recovery_pack_runtime::native_note_detail(
                        "history_full_decode",
                        Some(format!(
                            "{error:?} allowance_entries={} allowance_bytes={} cold={}",
                            policy.max_entries,
                            policy.max_metadata_bytes_per_scan,
                            proof.is_some()
                        )),
                    );
                }
                let index = index?;
                History {
                    head,
                    provider: provider.clone(),
                    physical,
                    index,
                }
            }
        };
        let value = crate::recovery_checkpoint_timing::measure_owner_result(
            crate::recovery_checkpoint_timing::OwnerCost::HistoryEvaluate,
            || evaluate(&h.index),
        )?;
        drop(inspection_step);
        root.verify()?;
        let mut state = self.lock_owner()?;
        check_holder(&state)?;
        if state.head != head {
            return Err(StoreError::Busy);
        }
        // The connect-time census and ordinary upload refolds both arrive here
        // with an authenticated history and the original quota holder.
        if !history_current {
            self.install_terminal_receipts(&mut state, &h.index)?;
        }
        state.delta.base = Some(head);
        state.delta.keys.clear();
        *slot = Some(h);
        Ok(value)
    }
}
