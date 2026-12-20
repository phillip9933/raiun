//! Decoded recovery dependency projection for the packed owner.
//!
//! This is NOT a health cache or upload/native/replay authority. A complete
//! projection is built by the original decoders under their original shared
//! byte/entry allowance. It remains UNBOUND: the owner must prove its complete
//! import/fold, attach the exact authenticated journal head, and atomically
//! maintain/invalidate every dependency before using its classification.
//! No constructor accepts persisted summaries, a Boolean, or aggregate counts.
use super::namespace_file_store::{
    DuplicateNativeFile, DuplicateNativeName, FileDependency, FileDuplicateFact,
    VerifiedUploadReceipt,
};
use super::namespace_rename_store::{
    NamespaceHistorySummary, history_dependency_projection_existing_locked,
};
use super::namespace_store::DirectoryDependency;
use super::*;
use crate::recovery_pack_entries::EntryPath;
use std::collections::{BTreeMap, HashMap, HashSet};

// A record occupies at least one entry, so the entry ceiling bounds records.
const MAX_RECORDS: usize = raiun_core::windows_recovery_policy::MAX_STATE_ENTRIES_LIMIT;

/// Logical dependency identity, explicitly separate from a native NTFS ID.
#[derive(Clone, Eq, PartialEq, Hash)]
pub(super) struct DependencyKey {
    family: u8,
    scope: String,
    id: String,
    generation: u64,
    commitment: [u8; 32],
}
impl DependencyKey {
    fn checked(
        family: u8,
        identity: (&EditJournalScope, &str, u64, [u8; 32]),
    ) -> Result<Self, StoreError> {
        let (scope, id, generation, commitment) = identity;
        validate_scope(scope)?;
        if !valid_id(id) || generation == 0 {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(Self {
            family,
            scope: scope_key(scope)?,
            id: id.to_owned(),
            generation,
            commitment,
        })
    }
}

#[derive(Clone, Eq, PartialEq, Hash)]
struct LogicalRecordId {
    scope: String,
    id: String,
}
impl LogicalRecordId {
    fn checked(scope: &EditJournalScope, id: &str) -> Result<Self, StoreError> {
        validate_scope(scope)?;
        if !valid_id(id) {
            return Err(StoreError::Invalid);
        }
        Ok(Self {
            scope: scope_key(scope)?,
            id: id.to_owned(),
        })
    }
}
#[derive(Clone, Copy)]
enum RefoldFamily {
    Snapshot,
    Directory,
    File,
}
struct RefoldTarget {
    family: RefoldFamily,
    scope: EditJournalScope,
    logical: LogicalRecordId,
}

/// Exact actual Entry paths changed by the parent's complete core-advance
/// proof. This carries no completeness/health authority by itself. Unknown,
/// topology, rename or delete changes refuse inside apply_refolds and invalidate
/// this index; callers must never omit changes or replace their scope binding.
pub(super) struct RefoldChange<'a> {
    path: &'a EntryPath,
    scope: &'a EditJournalScope,
}
impl<'a> RefoldChange<'a> {
    pub(super) fn changed(path: &'a EntryPath, scope: &'a EditJournalScope) -> Self {
        Self { path, scope }
    }
}
impl RefoldTarget {
    fn from_change(change: &RefoldChange<'_>) -> Result<Self, StoreError> {
        validate_scope(change.scope)?;
        let v2 = EntryPath::root().child(V2_STORE_ROOT)?;
        let file = change.path.name().ok_or(StoreError::IncompleteEvidence)?;
        let scope_path = change.path.parent().ok_or(StoreError::IncompleteEvidence)?;
        let container = scope_path.parent().ok_or(StoreError::IncompleteEvidence)?;
        let scope_name = scope_key(change.scope)?;
        if scope_path.name() != Some(scope_name.as_str()) {
            return Err(StoreError::IncompleteEvidence);
        }
        let (family, id) = if container == v2 {
            (RefoldFamily::Snapshot, split_record_name(file)?.0)
        } else if container.parent().as_ref() == Some(&v2) {
            match container.name() {
                Some(namespace_store::ROOT) => (
                    RefoldFamily::Directory,
                    namespace_store::selected_record_id(file)?,
                ),
                Some(namespace_file_store::ROOT) => (
                    RefoldFamily::File,
                    namespace_file_store::record_name(file)?.0,
                ),
                // These summaries cannot silently survive a mutation. A full
                // authoritative rebuild is required until their refolders exist.
                _ => return Err(StoreError::IncompleteEvidence),
            }
        } else {
            return Err(StoreError::IncompleteEvidence);
        };
        if !valid_id(id) {
            return Err(StoreError::Invalid);
        }
        Ok(Self {
            family,
            scope: change.scope.clone(),
            logical: LogicalRecordId {
                scope: scope_name,
                id: id.to_owned(),
            },
        })
    }
}

struct SnapshotDependency {
    key: StreamedRecordKey,
    state: StreamedAttemptState,
}

/// ALL original scopes, deliberately distinct from the provider-selected
/// health graph. Every fact came through the original FileJoin/FSM decoder.
/// No public constructor, scalar completeness flag, removal or mutable keys.
struct DecodedFileDuplicateIndex {
    records: HashMap<LogicalRecordId, FileDuplicateFact>,
    snapshots: HashSet<[u8; 32]>,
    native_files: HashSet<DuplicateNativeFile>,
    native_names: HashSet<DuplicateNativeName>,
}
impl DecodedFileDuplicateIndex {
    fn from_complete(
        rows: Vec<FileDuplicateFact>,
        projection_bytes: &mut u64,
        policy: StorePolicy,
    ) -> Result<Self, StoreError> {
        if rows.len() > MAX_RECORDS {
            return Err(StoreError::ScanLimit);
        }
        let mut result = Self {
            records: HashMap::new(),
            snapshots: HashSet::new(),
            native_files: HashSet::new(),
            native_names: HashSet::new(),
        };
        for row in rows {
            let logical = LogicalRecordId::checked(row.identity().0, row.identity().1)?;
            projection_charge(projection_bytes, row.projection_bytes(), policy)?;
            if result.records.contains_key(&logical) {
                return Err(StoreError::CorruptEvidence);
            }
            result.insert(logical, row);
        }
        Ok(result)
    }
    fn insert(&mut self, logical: LogicalRecordId, row: FileDuplicateFact) {
        self.snapshots.insert(row.snapshot());
        self.native_files.insert(row.file_key());
        self.native_names.insert(row.name_key());
        self.records.insert(logical, row);
    }
    fn contains(
        &self,
        scope: &EditJournalScope,
        snapshot: &[u8; 32],
        file: crate::LocalFileIdentity,
        parent: crate::LocalFileIdentity,
        name: &str,
    ) -> Result<bool, StoreError> {
        validate_scope(scope)?;
        let (file, name) = FileDuplicateFact::candidate_keys(scope, file, parent, name);
        Ok(self.snapshots.contains(snapshot)
            || self.native_files.contains(&file)
            || self.native_names.contains(&name))
    }
}

/// Complete original-decoder projection for ONE provider and physical root.
/// Fields and construction are private; no Deserialize or summary constructor.
/// This type alone deliberately cannot attest storage completeness/currentness.
pub(crate) struct DecodedHistoryIndex {
    profile: String,
    account: String,
    origin: String,
    physical: crate::ConfiguredRootIdentity,
    summary: NamespaceHistorySummary,
    directories: HashMap<DependencyKey, DirectoryDependency>,
    files: HashMap<DependencyKey, FileDependency>,
    all_file_duplicates: DecodedFileDuplicateIndex,
    snapshots: HashMap<(String, u64), SnapshotDependency>,
    directory_records: HashMap<LogicalRecordId, DependencyKey>,
    file_records: HashMap<LogicalRecordId, DependencyKey>,
    snapshot_records: HashMap<LogicalRecordId, (String, u64)>,
    held_snapshots: HashMap<LogicalRecordId, SnapshotBinding>,
    pending_directories: HashSet<DependencyKey>,
    pending_files: HashSet<DependencyKey>,
    pending_snapshots: HashSet<(String, u64)>,
    snapshot_file_dependents: HashMap<(String, u64), HashSet<DependencyKey>>,
    projection_bytes: u64,
    invalidated: bool,
}

/// Metadata classification only. It cannot become a send/native permit.
/// Binding this result to an active owner is intentionally parent-owned.
pub(crate) struct DecodedV2Classification {
    pending: bool,
    namespace_pending: bool,
    snapshot_blocker: Option<SnapshotBlocker>,
}

#[derive(Clone, Copy, Eq, PartialEq)]
pub(crate) enum SnapshotBlocker {
    HeldCapture,
    UnjoinedNotAttempted,
    OtherPending,
}

impl DecodedV2Classification {
    /// True when the pending part is namespace history (directory/file/
    /// rename/delete); false when only snapshot history is pending.
    pub(crate) fn namespace_pending(&self) -> bool {
        self.namespace_pending
    }

    pub(crate) fn snapshot_blocker(&self) -> Option<SnapshotBlocker> {
        self.snapshot_blocker
    }
    pub(crate) fn pending(&self) -> bool {
        self.pending
    }
}

impl DecodedHistoryIndex {
    /// Caller retains the SAME original quota/unique packed-owner exclusion
    /// through this whole pass. The virtual Directory must enumerate the full
    /// committed namespace, not a selected or filtered view. No partial index
    /// is returned on cancellation, unknown format, budget or decoder failure.
    pub(super) fn decode_complete_locked(
        root: Arc<dyn Directory>,
        protector: Arc<dyn EditRecordProtector>,
        mut policy: StorePolicy,
        provider: &crate::ProviderScope,
        physical: crate::ConfiguredRootIdentity,
        budget: &mut DiscoveryBudget,
    ) -> Result<Self, StoreError> {
        policy.max_entries = policy
            .max_entries
            .min(crate::streamed_store::HISTORY_SCAN_ENTRIES_CEILING);
        policy.max_metadata_bytes_per_scan = policy
            .max_metadata_bytes_per_scan
            .min(crate::streamed_store::HISTORY_SCAN_BYTES_CEILING);
        budget.within_policy(policy, |budget| {
            Self::decode_complete_inner(root, protector, policy, provider, physical, budget)
        })
    }
    fn decode_complete_inner(
        root: Arc<dyn Directory>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        provider: &crate::ProviderScope,
        physical: crate::ConfiguredRootIdentity,
        budget: &mut DiscoveryBudget,
    ) -> Result<Self, StoreError> {
        policy.validate()?;
        validate_provider(provider, physical)?;
        root.verify()?;
        let (summary, directory_rows, file_rows) = history_dependency_projection_existing_locked(
            Arc::clone(&root),
            Arc::clone(&protector),
            policy,
            provider,
            physical,
            budget,
        )?;
        if summary.directory_records != directory_rows.len()
            || summary.file_records != file_rows.len()
        {
            return Err(StoreError::CorruptEvidence);
        }
        let mut directories = HashMap::new();
        let mut files = HashMap::new();
        let mut directory_records = HashMap::new();
        let mut file_records = HashMap::new();
        let mut snapshot_records = HashMap::new();
        let mut projection_bytes = 0u64;
        for row in directory_rows {
            let key = DependencyKey::checked(1, row.identity())?;
            projection_charge(&mut projection_bytes, row.projection_bytes(), policy)?;
            if directory_records
                .insert(
                    LogicalRecordId::checked(row.identity().0, row.identity().1)?,
                    key.clone(),
                )
                .is_some()
            {
                return Err(StoreError::CorruptEvidence);
            }
            if directories.insert(key, row).is_some() {
                return Err(StoreError::CorruptEvidence);
            }
        }
        for row in file_rows {
            let key = DependencyKey::checked(2, row.identity())?;
            projection_charge(&mut projection_bytes, row.projection_bytes(), policy)?;
            if file_records
                .insert(
                    LogicalRecordId::checked(row.identity().0, row.identity().1)?,
                    key.clone(),
                )
                .is_some()
            {
                return Err(StoreError::CorruptEvidence);
            }
            if files.insert(key, row).is_some() {
                return Err(StoreError::CorruptEvidence);
            }
        }
        // Reuse exactly the existing complete catalog-union validation and
        // manifest/event/pin checks. Snapshot bodies are never read here.
        let names = root.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        let catalogs = validate_root_catalog_scope_union(&*root, &*protector, &names, budget)?;
        let mut snapshots = HashMap::new();
        let mut held_snapshots = HashMap::new();
        let mut identities = HashSet::new();
        for scope in catalogs
            .snapshots
            .into_iter()
            .filter(|scope| selected(scope, provider, physical))
        {
            let store = SnapshotStore::from_directory(
                Arc::clone(&root),
                scope,
                Arc::clone(&protector),
                policy,
            )?;
            let discovered = store.discover_recovery_records_bounded(budget)?;
            for binding in discovered.held {
                let logical = LogicalRecordId::checked(&binding.scope, &binding.record_id)?;
                let identity = (binding.record_id.clone(), binding.generation);
                if identities.len() >= MAX_RECORDS {
                    return Err(StoreError::ScanLimit);
                }
                if !identities.insert(identity) || snapshot_records.contains_key(&logical) {
                    return Err(StoreError::CorruptEvidence);
                }
                let bytes = Zeroizing::new(
                    serde_json::to_vec(&binding).map_err(|_| StoreError::CorruptEvidence)?,
                );
                projection_charge(
                    &mut projection_bytes,
                    std::mem::size_of::<SnapshotBinding>()
                        + bytes.len()
                        + logical.scope.len()
                        + logical.id.len(),
                    policy,
                )?;
                if held_snapshots.insert(logical, binding).is_some() {
                    return Err(StoreError::CorruptEvidence);
                }
            }
            for record in discovered.complete {
                if identities.len() >= MAX_RECORDS {
                    return Err(StoreError::ScanLimit);
                }
                let identity = (record.key.record_id().to_owned(), record.key.generation());
                let logical = LogicalRecordId::checked(record.key.scope(), record.key.record_id())?;
                if !identities.insert(identity.clone())
                    || held_snapshots.contains_key(&logical)
                    || snapshot_records.insert(logical, identity.clone()).is_some()
                {
                    return Err(StoreError::CorruptEvidence);
                }
                // The existing health path refuses same ID/generation even
                // across selected scopes; preserve that exact ambiguity rule.
                let binding_bytes = Zeroizing::new(
                    serde_json::to_vec(record.manifest.binding())
                        .map_err(|_| StoreError::CorruptEvidence)?,
                );
                let charge = std::mem::size_of::<SnapshotDependency>()
                    .checked_add(binding_bytes.len())
                    .and_then(|n| n.checked_add(record.key.record_id().len().checked_mul(3)?))
                    .ok_or(StoreError::ScanLimit)?;
                projection_charge(&mut projection_bytes, charge, policy)?;
                if snapshots
                    .insert(
                        identity,
                        SnapshotDependency {
                            key: record.key,
                            state: record.state,
                        },
                    )
                    .is_some()
                {
                    return Err(StoreError::CorruptEvidence);
                }
            }
        }
        let mut snapshot_file_dependents: HashMap<(String, u64), HashSet<DependencyKey>> =
            HashMap::new();
        for (identity, file) in &files {
            let key = file.snapshot();
            let original = snapshots
                .get(&(key.record_id().to_owned(), key.generation()))
                .ok_or(StoreError::IncompleteEvidence)?;
            if &original.key != key || original.state != file.snapshot_state() {
                return Err(StoreError::CorruptEvidence);
            }
            for dependency in file.referenced_snapshots() {
                let snapshot_id = (dependency.record_id().to_owned(), dependency.generation());
                let checked = snapshots
                    .get(&snapshot_id)
                    .ok_or(StoreError::IncompleteEvidence)?;
                if &checked.key != dependency
                    || (dependency != key
                        && !matches!(
                            checked.state,
                            StreamedAttemptState::LocallyAcknowledged { .. }
                        ))
                {
                    return Err(StoreError::CorruptEvidence);
                }
                projection_charge(
                    &mut projection_bytes,
                    std::mem::size_of::<DependencyKey>()
                        + identity.scope.len()
                        + identity.id.len()
                        + dependency.record_id().len(),
                    policy,
                )?;
                let dependents = snapshot_file_dependents.entry(snapshot_id).or_default();
                if !dependents.insert(identity.clone()) {
                    return Err(StoreError::CorruptEvidence);
                }
            }
        }
        let pending_directories = directories
            .iter()
            .filter(|(_, row)| row.unresolved())
            .map(|(key, _)| key.clone())
            .collect();
        let pending_files = files
            .iter()
            .filter(|(_, row)| row.unresolved())
            .map(|(key, _)| key.clone())
            .collect();
        let pending_snapshots = snapshots
            .iter()
            .filter(|(_, row)| {
                !matches!(
                    row.state,
                    StreamedAttemptState::LocallyAcknowledged { .. }
                        | StreamedAttemptState::Superseded { .. }
                )
            })
            .map(|(key, _)| key.clone())
            .collect();
        let all_file_duplicates = DecodedFileDuplicateIndex::from_complete(
            namespace_file_store::duplicate_facts_existing_locked(
                Arc::clone(&root),
                Arc::clone(&protector),
                policy,
                budget,
            )?,
            &mut projection_bytes,
            policy,
        )?;
        root.verify()?;
        Ok(Self {
            profile: provider.profile_id().to_owned(),
            account: provider.account_id().to_owned(),
            origin: provider.server_origin().to_owned(),
            physical,
            summary,
            directories,
            files,
            all_file_duplicates,
            snapshots,
            directory_records,
            file_records,
            snapshot_records,
            held_snapshots,
            pending_directories,
            pending_files,
            pending_snapshots,
            snapshot_file_dependents,
            projection_bytes,
            invalidated: false,
        })
    }

    /// Exact original publish_fresh predicate across ALL original scopes.
    /// The parent must bind this separate projection to the current complete
    /// journal head before answering its Directory hook. Unavailability/held
    /// state is an error, never "no duplicate". This is no upload/native grant.
    /// The first record (by id, as the original complete decode orders them)
    /// of `scope` that owns a new folder publication, or none. None overall
    /// when the projection is not complete for folders.
    pub(crate) fn directory_create_owner(
        &self,
        scope: &EditJournalScope,
        native_file: crate::LocalFileIdentity,
        parent_file: crate::LocalFileIdentity,
        name: &str,
    ) -> Option<Option<String>> {
        if self.invalidated || !self.summary.directory_evidence {
            return None;
        }
        let mut owners = self
            .directories
            .values()
            .filter(|row| row.record().0 == scope)
            .filter(|row| row.owns_new_directory(native_file, parent_file, name))
            .map(|row| row.record().1.to_owned())
            .collect::<Vec<_>>();
        owners.sort_unstable();
        Some(owners.into_iter().next())
    }

    pub(crate) fn file_create_duplicate(
        &self,
        scope: &EditJournalScope,
        snapshot: &[u8; 32],
        file: crate::LocalFileIdentity,
        parent: crate::LocalFileIdentity,
        name: &str,
    ) -> Result<bool, StoreError> {
        if self.invalidated {
            return Err(StoreError::IncompleteEvidence);
        }
        self.all_file_duplicates
            .contains(scope, snapshot, file, parent, name)
    }

    /// Advance the GLOBAL duplicate projection for EVERY exact complete typed
    /// commit, including snapshot-only frames while a capture is Busy. These
    /// keys depend on immutable original FileJoin destinations/references, not
    /// current provider selection, snapshot progress, or aggregate health.
    /// Parent supplies ALL affected paths from its opaque Core advance and
    /// preserves exclusive ownership; this method alone cannot prove a head.
    /// Provider health refolding remains separate and coherent-close-only.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn apply_duplicate_refolds(
        &mut self,
        root: Arc<dyn Directory>,
        protector: Arc<dyn EditRecordProtector>,
        mut policy: StorePolicy,
        changes: &[RefoldChange<'_>],
        budget: &mut DiscoveryBudget,
    ) -> Result<(), StoreError> {
        if self.invalidated {
            return Err(StoreError::IncompleteEvidence);
        }
        self.invalidated = true;
        policy.max_entries = policy
            .max_entries
            .min(crate::streamed_store::HISTORY_SCAN_ENTRIES_CEILING);
        policy.max_metadata_bytes_per_scan = policy
            .max_metadata_bytes_per_scan
            .min(crate::streamed_store::HISTORY_SCAN_BYTES_CEILING);
        let result = budget.within_policy(policy, |budget| {
            policy.validate()?;
            if changes.len() > policy.max_entries {
                return Err(StoreError::ScanLimit);
            }
            root.verify()?;
            let mut requests = HashMap::new();
            for change in changes {
                let target = RefoldTarget::from_change(change)?;
                if matches!(target.family, RefoldFamily::File) {
                    requests.insert(target.logical, target.scope);
                }
            }
            let mut additions = HashMap::new();
            let mut projection_bytes = self.projection_bytes;
            for (logical, scope) in requests {
                // A known record's duplicate fact (original destination,
                // generation and snapshot reference) is immutable and bound by
                // its record key; the provider refold that follows in the same
                // advance decodes this record completely and refuses any change
                // to that key or a missing record. Only new records are decoded.
                if self.all_file_duplicates.records.contains_key(&logical) {
                    continue;
                }
                let row = FileDuplicateFact::decode_selected_locked(
                    Arc::clone(&root),
                    Arc::clone(&protector),
                    policy,
                    &scope,
                    &logical.id,
                    budget,
                )?;
                if LogicalRecordId::checked(row.identity().0, row.identity().1)? != logical {
                    return Err(StoreError::CorruptEvidence);
                }
                if let Some(old) = self.all_file_duplicates.records.get(&logical) {
                    // File events may advance; sealed original destination,
                    // generation and snapshot reference can NEVER be replaced.
                    if old != &row {
                        return Err(StoreError::CorruptEvidence);
                    }
                } else {
                    projection_charge(&mut projection_bytes, row.projection_bytes(), policy)?;
                    additions.insert(logical, row);
                }
            }
            if self
                .all_file_duplicates
                .records
                .len()
                .checked_add(additions.len())
                .is_none_or(|count| count > MAX_RECORDS)
            {
                return Err(StoreError::ScanLimit);
            }
            root.verify()?;
            // Whole delta validated; only nonfallible local insertions remain.
            for (logical, row) in additions {
                self.all_file_duplicates.insert(logical, row);
            }
            self.projection_bytes = projection_bytes;
            Ok(())
        });
        if result.is_ok() {
            self.invalidated = false;
        }
        result
    }

    /// Apply only a coherent, exact changed-entry set from the parent's
    /// complete core-advance proof. The current read view must be owned/indexed
    /// and caller-serialized; every selected read uses this SAME allowance.
    /// Capture reserve/stage/body/manifest changes must be deferred together
    /// until the original virtual quota lease closes a coherent transaction.
    ///
    /// No maps, reverse links, pending sets or counters change until ALL fresh
    /// original FSMs/joins and overlay checks succeed. Any failure permanently
    /// invalidates this index; parent must hold the root before health exposure.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn apply_refolds(
        &mut self,
        root: Arc<dyn Directory>,
        protector: Arc<dyn EditRecordProtector>,
        mut policy: StorePolicy,
        provider: &crate::ProviderScope,
        physical: crate::ConfiguredRootIdentity,
        changes: &[RefoldChange<'_>],
        budget: &mut DiscoveryBudget,
    ) -> Result<(), StoreError> {
        if self.invalidated {
            return Err(StoreError::IncompleteEvidence);
        }
        policy.max_entries = policy
            .max_entries
            .min(crate::streamed_store::HISTORY_SCAN_ENTRIES_CEILING);
        policy.max_metadata_bytes_per_scan = policy
            .max_metadata_bytes_per_scan
            .min(crate::streamed_store::HISTORY_SCAN_BYTES_CEILING);
        let result = budget.within_policy(policy, |budget| {
            self.apply_refolds_inner(root, protector, policy, provider, physical, changes, budget)
        });
        if result.is_err() {
            self.invalidated = true;
        }
        result
    }

    #[allow(clippy::too_many_arguments)]
    fn apply_refolds_inner(
        &mut self,
        root: Arc<dyn Directory>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        provider: &crate::ProviderScope,
        physical: crate::ConfiguredRootIdentity,
        changes: &[RefoldChange<'_>],
        budget: &mut DiscoveryBudget,
    ) -> Result<(), StoreError> {
        policy.validate()?;
        validate_provider(provider, physical)?;
        if self.profile != provider.profile_id()
            || self.account != provider.account_id()
            || self.origin != provider.server_origin()
            || self.physical != physical
            || changes.len() > policy.max_entries
        {
            return Err(StoreError::Invalid);
        }
        root.verify()?;
        let mut snapshot_requests = HashMap::new();
        let mut file_requests = HashMap::new();
        let mut directory_requests = HashMap::new();
        for change in changes {
            let target = RefoldTarget::from_change(change)?;
            if !selected(&target.scope, provider, physical) {
                return Err(StoreError::Invalid);
            }
            match target.family {
                RefoldFamily::Snapshot => {
                    // A held reservation has no manifest identity to refold.
                    // Rebuild the head's complete projection when it changes.
                    if self.held_snapshots.contains_key(&target.logical) {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    snapshot_requests.insert(target.logical, target.scope);
                }
                RefoldFamily::File => {
                    file_requests.insert(target.logical, target.scope);
                }
                RefoldFamily::Directory => {
                    directory_requests.insert(target.logical, target.scope);
                }
            }
        }
        // Snapshot mutations invalidate EVERY namespace join referring to its
        // original or verified continuation. Never rediscover all file history.
        for logical in snapshot_requests.keys() {
            if let Some(id) = self.snapshot_records.get(logical)
                && let Some(dependents) = self.snapshot_file_dependents.get(id)
            {
                for dependency in dependents {
                    let file = self
                        .files
                        .get(dependency)
                        .ok_or(StoreError::CorruptEvidence)?;
                    let (scope, id, _, _) = file.identity();
                    file_requests.insert(LogicalRecordId::checked(scope, id)?, scope.clone());
                }
            }
        }
        let snapshot_started = std::time::Instant::now();
        let mut next_snapshots = HashMap::new();
        let mut new_snapshot_ids = HashMap::new();
        for (logical, scope) in &snapshot_requests {
            let store = SnapshotStore::from_directory(
                Arc::clone(&root),
                scope.clone(),
                Arc::clone(&protector),
                policy,
            )?;
            let record = store.selected_record_metadata_bounded(&logical.id, budget)?;
            if LogicalRecordId::checked(record.key.scope(), record.key.record_id())? != *logical {
                return Err(StoreError::CorruptEvidence);
            }
            let id = (record.key.record_id().to_owned(), record.key.generation());
            if let Some(old_id) = self.snapshot_records.get(logical) {
                let old = self
                    .snapshots
                    .get(old_id)
                    .ok_or(StoreError::CorruptEvidence)?;
                // A published original manifest/key cannot be replaced by a
                // different generation/content while retaining its logical ID.
                if old_id != &id || old.key != record.key {
                    return Err(StoreError::CorruptEvidence);
                }
            } else if self.snapshots.contains_key(&id)
                || self
                    .held_snapshots
                    .values()
                    .any(|held| held.record_id == id.0 && held.generation == id.1)
            {
                return Err(StoreError::CorruptEvidence);
            }
            if new_snapshot_ids.insert(id, logical.clone()).is_some() {
                return Err(StoreError::CorruptEvidence);
            }
            next_snapshots.insert(
                logical.clone(),
                SnapshotDependency {
                    key: record.key,
                    state: record.state,
                },
            );
        }
        crate::recovery_checkpoint_timing::record_since(
            crate::recovery_checkpoint_timing::OwnerCost::HistorySnapshotDecode,
            snapshot_started,
            false,
        );
        let file_started = std::time::Instant::now();
        let mut next_files = HashMap::new();
        let mut additions = HashMap::new();
        let mut projection_bytes = self.projection_bytes;
        for (logical, scope) in &file_requests {
            // The packed backend may already have advanced the all-scope
            // duplicate index. SQLite can derive both facts from this one
            // authenticated chain. New duplicate facts require a body pin.
            let previous = self.all_file_duplicates.records.get(logical);
            let (row, duplicate) = FileDependency::decode_one_existing_locked(
                Arc::clone(&root),
                Arc::clone(&protector),
                policy,
                scope,
                &logical.id,
                previous.is_none(),
                budget,
            )?;
            if LogicalRecordId::checked(row.identity().0, row.identity().1)? != *logical {
                return Err(StoreError::CorruptEvidence);
            }
            match previous {
                Some(old) if old != &duplicate => return Err(StoreError::CorruptEvidence),
                Some(_) => {}
                None => {
                    projection_charge(&mut projection_bytes, duplicate.projection_bytes(), policy)?;
                    additions.insert(logical.clone(), duplicate);
                }
            }
            next_files.insert(logical.clone(), row);
        }
        if self
            .all_file_duplicates
            .records
            .len()
            .checked_add(additions.len())
            .is_none_or(|count| count > MAX_RECORDS)
        {
            return Err(StoreError::ScanLimit);
        }
        crate::recovery_checkpoint_timing::record_since(
            crate::recovery_checkpoint_timing::OwnerCost::HistoryFileDecode,
            file_started,
            false,
        );
        let mut next_directories = HashMap::new();
        let mut removed_directories = Vec::new();
        for (logical, scope) in &directory_requests {
            // Retirement: a record whose names are ALL gone from the indexed
            // view is removed from the projection (no complete rebuild). Only
            // a previously RESOLVED row may disappear; anything else refuses.
            if DirectoryDependency::absent_from_root_locked(Arc::clone(&root), scope, &logical.id)?
            {
                let old_key = self
                    .directory_records
                    .get(logical)
                    .ok_or(StoreError::CorruptEvidence)?;
                let old = self
                    .directories
                    .get(old_key)
                    .ok_or(StoreError::CorruptEvidence)?;
                if old.unresolved() {
                    return Err(StoreError::CorruptEvidence);
                }
                removed_directories.push(logical.clone());
                continue;
            }
            let row = DirectoryDependency::decode_one_from_root_locked(
                Arc::clone(&root),
                &*protector,
                scope,
                &logical.id,
                budget,
            )?;
            if LogicalRecordId::checked(row.identity().0, row.identity().1)? != *logical {
                return Err(StoreError::CorruptEvidence);
            }
            next_directories.insert(logical.clone(), row);
        }
        // Validate the whole selected overlay. Unchanged snapshots are NOT
        // presumed healthy: their immutable indexed facts remain bound by the
        // parent's exact core advance; every touched/linked history was freshly
        // authenticated above. A missing affected change is a refusal.
        for row in next_files.values() {
            for key in row.referenced_snapshots() {
                let logical = LogicalRecordId::checked(key.scope(), key.record_id())?;
                let original = match next_snapshots.get(&logical) {
                    Some(row) => row,
                    None => self
                        .snapshots
                        .get(&(key.record_id().to_owned(), key.generation()))
                        .ok_or(StoreError::IncompleteEvidence)?,
                };
                if &original.key != key
                    || (key == row.snapshot() && original.state != row.snapshot_state())
                    || (key != row.snapshot()
                        && !matches!(
                            original.state,
                            StreamedAttemptState::LocallyAcknowledged { .. }
                        ))
                {
                    return Err(StoreError::CorruptEvidence);
                }
            }
        }
        let mut dir_records = self.summary.directory_records;
        let mut dir_unresolved = self.summary.directory_unresolved;
        let mut file_records = self.summary.file_records;
        let mut file_unresolved = self.summary.file_unresolved;
        let mut file_gaps = self.summary.file_acknowledged_join_gaps;
        let mut snapshot_count = self.snapshots.len();
        for logical in &removed_directories {
            let old = self
                .directory_records
                .get(logical)
                .and_then(|key| self.directories.get(key))
                .ok_or(StoreError::CorruptEvidence)?;
            dir_records = dir_records
                .checked_sub(1)
                .ok_or(StoreError::CorruptEvidence)?;
            projection_bytes = projection_bytes
                .checked_sub(old.projection_bytes() as u64)
                .ok_or(StoreError::CorruptEvidence)?;
        }
        for (logical, row) in &next_directories {
            let new_key = DependencyKey::checked(1, row.identity())?;
            if let Some(old_key) = self.directory_records.get(logical) {
                let old = self
                    .directories
                    .get(old_key)
                    .ok_or(StoreError::CorruptEvidence)?;
                if old_key.generation != new_key.generation
                    || row.sequence() < old.sequence()
                    || (row.sequence() == old.sequence()
                        && old_key.commitment != new_key.commitment)
                    || (!old.unresolved() && row.unresolved())
                {
                    return Err(StoreError::CorruptEvidence);
                }
                dir_unresolved = replace_count(dir_unresolved, old.unresolved(), row.unresolved())?;
                projection_bytes = projection_bytes
                    .checked_sub(old.projection_bytes() as u64)
                    .ok_or(StoreError::CorruptEvidence)?;
            } else {
                if !self.summary.directory_evidence {
                    return Err(StoreError::IncompleteEvidence);
                }
                dir_records = dir_records.checked_add(1).ok_or(StoreError::ScanLimit)?;
                dir_unresolved = dir_unresolved
                    .checked_add(usize::from(row.unresolved()))
                    .ok_or(StoreError::ScanLimit)?;
            }
            projection_charge(&mut projection_bytes, row.projection_bytes(), policy)?;
        }
        for (logical, row) in &next_files {
            let new_key = DependencyKey::checked(2, row.identity())?;
            if row.acknowledged_gap() && !row.unresolved() {
                return Err(StoreError::CorruptEvidence);
            }
            if let Some(old_key) = self.file_records.get(logical) {
                let old = self.files.get(old_key).ok_or(StoreError::CorruptEvidence)?;
                if old_key.generation != new_key.generation
                    || row.sequence() < old.sequence()
                    || (row.sequence() == old.sequence()
                        && old_key.commitment != new_key.commitment)
                    || (!old.unresolved() && row.unresolved())
                {
                    return Err(StoreError::CorruptEvidence);
                }
                file_unresolved =
                    replace_count(file_unresolved, old.unresolved(), row.unresolved())?;
                file_gaps =
                    replace_count(file_gaps, old.acknowledged_gap(), row.acknowledged_gap())?;
                projection_bytes = projection_bytes
                    .checked_sub(file_graph_bytes(old_key, old)?)
                    .ok_or(StoreError::CorruptEvidence)?;
            } else {
                if !self.summary.file_evidence {
                    return Err(StoreError::IncompleteEvidence);
                }
                file_records = file_records.checked_add(1).ok_or(StoreError::ScanLimit)?;
                file_unresolved = file_unresolved
                    .checked_add(usize::from(row.unresolved()))
                    .ok_or(StoreError::ScanLimit)?;
                file_gaps = file_gaps
                    .checked_add(usize::from(row.acknowledged_gap()))
                    .ok_or(StoreError::ScanLimit)?;
            }
            projection_charge(
                &mut projection_bytes,
                usize::try_from(file_graph_bytes(&new_key, row)?)
                    .map_err(|_| StoreError::ScanLimit)?,
                policy,
            )?;
        }
        for (logical, row) in &next_snapshots {
            if let Some(old_id) = self.snapshot_records.get(logical) {
                let old = self
                    .snapshots
                    .get(old_id)
                    .ok_or(StoreError::CorruptEvidence)?;
                projection_bytes = projection_bytes
                    .checked_sub(snapshot_graph_bytes(&old.key)?)
                    .ok_or(StoreError::CorruptEvidence)?;
            } else {
                snapshot_count = snapshot_count.checked_add(1).ok_or(StoreError::ScanLimit)?;
            }
            projection_charge(
                &mut projection_bytes,
                usize::try_from(snapshot_graph_bytes(&row.key)?)
                    .map_err(|_| StoreError::ScanLimit)?,
                policy,
            )?;
        }
        if snapshot_count > MAX_RECORDS
            || self
                .summary
                .records
                .checked_add(dir_records)
                .and_then(|n| n.checked_add(file_records))
                .and_then(|n| n.checked_add(self.summary.delete_records))
                .is_none_or(|n| n > MAX_RECORDS)
        {
            return Err(StoreError::ScanLimit);
        }
        if dir_unresolved > dir_records
            || file_unresolved > file_records
            || file_gaps > file_unresolved
        {
            return Err(StoreError::CorruptEvidence);
        }
        root.verify()?;
        // From this point all changes are local, nonfallible map operations.
        // No IO/decoder call can fail after partially updating the projection.
        for (logical, duplicate) in additions {
            self.all_file_duplicates.insert(logical, duplicate);
        }
        for logical in removed_directories {
            if let Some(old_key) = self.directory_records.remove(&logical) {
                self.directories.remove(&old_key);
                self.pending_directories.remove(&old_key);
            }
        }
        for (logical, row) in next_directories {
            if let Some(old_key) = self.directory_records.remove(&logical) {
                self.directories.remove(&old_key);
                self.pending_directories.remove(&old_key);
            }
            let key = DependencyKey {
                family: 1,
                scope: logical.scope.clone(),
                id: logical.id.clone(),
                generation: row.identity().2,
                commitment: row.identity().3,
            };
            if row.unresolved() {
                self.pending_directories.insert(key.clone());
            }
            self.directory_records.insert(logical, key.clone());
            self.directories.insert(key, row);
        }
        for (logical, row) in next_files {
            if let Some(old_key) = self.file_records.remove(&logical) {
                if let Some(old) = self.files.remove(&old_key) {
                    for key in old.referenced_snapshots() {
                        let id = (key.record_id().to_owned(), key.generation());
                        if let Some(dependents) = self.snapshot_file_dependents.get_mut(&id) {
                            dependents.remove(&old_key);
                        }
                        if self
                            .snapshot_file_dependents
                            .get(&id)
                            .is_some_and(HashSet::is_empty)
                        {
                            self.snapshot_file_dependents.remove(&id);
                        }
                    }
                }
                self.pending_files.remove(&old_key);
            }
            let key = DependencyKey {
                family: 2,
                scope: logical.scope.clone(),
                id: logical.id.clone(),
                generation: row.identity().2,
                commitment: row.identity().3,
            };
            for snapshot in row.referenced_snapshots() {
                self.snapshot_file_dependents
                    .entry((snapshot.record_id().to_owned(), snapshot.generation()))
                    .or_default()
                    .insert(key.clone());
            }
            if row.unresolved() {
                self.pending_files.insert(key.clone());
            }
            self.file_records.insert(logical, key.clone());
            self.files.insert(key, row);
        }
        for (logical, row) in next_snapshots {
            let id = (row.key.record_id().to_owned(), row.key.generation());
            self.pending_snapshots.remove(&id);
            if !matches!(
                row.state,
                StreamedAttemptState::LocallyAcknowledged { .. }
                    | StreamedAttemptState::Superseded { .. }
            ) {
                self.pending_snapshots.insert(id.clone());
            }
            self.snapshot_records.insert(logical, id.clone());
            self.snapshots.insert(id, row);
        }
        self.summary.directory_records = dir_records;
        self.summary.directory_unresolved = dir_unresolved;
        self.summary.file_records = file_records;
        self.summary.file_unresolved = file_unresolved;
        self.summary.file_acknowledged_join_gaps = file_gaps;
        self.projection_bytes = projection_bytes;
        Ok(())
    }

    /// The provider/root namespace summary decoded (and refolded) by the
    /// original decoders; None once invalidated. Metadata classification only.
    /// Scopes holding a pending directory intent that satisfies the strict
    /// never-sent proof. Selection only; closure re-proves under its lock.
    pub(crate) fn unsent_directory_scopes(&self) -> Vec<EditJournalScope> {
        let mut scopes = Vec::<EditJournalScope>::new();
        for key in &self.pending_directories {
            if let Some(scope) = self.directories.get(key).and_then(|row| row.unsent_scope())
                && !scopes.contains(scope)
            {
                scopes.push(scope.clone());
            }
        }
        scopes
    }
    /// Retirement candidates (selection only; the namespace re-checks the
    /// exact complete-record shape before any frame is written).
    /// `skip` excludes records already found ineligible by shape this session.
    pub(crate) fn retirable_directory_records(
        &self,
        limit: usize,
        skip: &dyn Fn(&EditJournalScope, &str) -> bool,
    ) -> Vec<(EditJournalScope, String)> {
        if self.invalidated {
            return Vec::new();
        }
        self.directories
            .values()
            .filter_map(|row| row.retirable())
            .filter(|(scope, id)| !skip(scope, id))
            .take(limit)
            .map(|(scope, id)| (scope.clone(), id.to_owned()))
            .collect()
    }
    pub(crate) fn namespace_summary(&self) -> Option<NamespaceHistorySummary> {
        (!self.invalidated).then(|| self.summary.clone())
    }

    pub(super) fn projection_bytes(&self) -> u64 {
        self.projection_bytes
    }

    /// Reverse dependency lookup for a typed mutation. Every namespace join
    /// referencing either this original OR its separately verified successor
    /// must be refolded under the SAME owner before exposing a newer head.
    /// This list is metadata, not authority to replay those old records.
    pub(super) fn file_dependents_for_snapshot(
        &self,
        snapshot: &StreamedRecordKey,
    ) -> Result<Vec<&FileDependency>, StoreError> {
        if self.invalidated {
            return Err(StoreError::IncompleteEvidence);
        }
        let id = (snapshot.record_id().to_owned(), snapshot.generation());
        let checked = self
            .snapshots
            .get(&id)
            .ok_or(StoreError::IncompleteEvidence)?;
        if &checked.key != snapshot {
            return Err(StoreError::CorruptEvidence);
        }
        self.snapshot_file_dependents
            .get(&id)
            .into_iter()
            .flatten()
            .map(|identity| self.files.get(identity).ok_or(StoreError::CorruptEvidence))
            .collect()
    }

    /// Enumerate all strict receipt candidates from the already-decoded
    /// dependency graph. A snapshot with zero or multiple file dependents is
    /// not a candidate; no namespace or snapshot records are rescanned.
    #[cfg(windows)]
    pub(super) fn verified_upload_receipts(
        &self,
    ) -> Result<Vec<VerifiedUploadReceipt<'_>>, StoreError> {
        if self.invalidated {
            return Err(StoreError::IncompleteEvidence);
        }
        let mut receipts = Vec::new();
        for (snapshot_id, dependents) in &self.snapshot_file_dependents {
            if dependents.len() != 1 {
                continue;
            }
            let identity = dependents
                .iter()
                .next()
                .ok_or(StoreError::CorruptEvidence)?;
            let dependency = self
                .files
                .get(identity)
                .ok_or(StoreError::CorruptEvidence)?;
            let Some(receipt) = dependency.verified_upload_receipt() else {
                continue;
            };
            if receipt.snapshot().record_id() != snapshot_id.0
                || receipt.snapshot().generation() != snapshot_id.1
            {
                return Err(StoreError::CorruptEvidence);
            }
            receipts.push(receipt);
        }
        Ok(receipts)
    }

    /// Run the ORIGINAL conservative classifiers against the current fresh
    /// target proof. No old remote/root/currentness proof is reused. The owner
    /// must separately join a fresh legacy-v1 health scan and all current native,
    /// SDK, account, deadline and conditional-write requirements.
    pub(crate) fn classify_v2(
        &self,
        provider: &crate::ProviderScope,
        physical: crate::ConfiguredRootIdentity,
        candidate: &EditJournalScope,
        target: Option<&crate::fresh_create_target::FreshCreateTarget>,
        namespace_configured: bool,
    ) -> Result<DecodedV2Classification, StoreError> {
        if self.invalidated {
            return Err(StoreError::IncompleteEvidence);
        }
        validate_provider(provider, physical)?;
        validate_scope(candidate)?;
        if self.profile != provider.profile_id()
            || self.account != provider.account_id()
            || self.origin != provider.server_origin()
            || self.physical != physical
            || !selected(candidate, provider, physical)
        {
            return Err(StoreError::Invalid);
        }
        // Unknown/unconfigured formats and every original summary bound still
        // refuse; neither aggregate counts nor terminal rows grant admission.
        let _ = namespace_rename_store::history_unresolved_for_fresh_create(
            &self.summary,
            namespace_configured,
        )
        .map_err(|_| StoreError::IncompleteEvidence)?;
        let mut independent_directories = 0usize;
        for identity in &self.pending_directories {
            let row = self
                .directories
                .get(identity)
                .ok_or(StoreError::CorruptEvidence)?;
            if target.is_some_and(|target| row.independent_for(candidate, target)) {
                independent_directories = independent_directories
                    .checked_add(1)
                    .ok_or(StoreError::ScanLimit)?;
            }
        }
        let mut exemptions = HashSet::new();
        for identity in &self.pending_files {
            let row = self
                .files
                .get(identity)
                .ok_or(StoreError::CorruptEvidence)?;
            if let Some(key) = row.exemption_for(candidate, target) {
                let identity = (key.record_id().to_owned(), key.generation());
                let snapshot = self
                    .snapshots
                    .get(&identity)
                    .ok_or(StoreError::IncompleteEvidence)?;
                if snapshot.key != key
                    || !row.exemptible_state(snapshot.state)
                    || !exemptions.insert(identity)
                {
                    return Err(StoreError::CorruptEvidence);
                }
            }
        }
        let remaining_directories = self
            .summary
            .directory_unresolved
            .checked_sub(independent_directories)
            .ok_or(StoreError::CorruptEvidence)?;
        let excluded_files = self
            .summary
            .file_acknowledged_join_gaps
            .checked_add(exemptions.len())
            .ok_or(StoreError::ScanLimit)?;
        let remaining_files = self
            .summary
            .file_unresolved
            .checked_sub(excluded_files)
            .ok_or(StoreError::CorruptEvidence)?;
        let held_capture_pending = self.held_snapshots.values().any(|held| {
            let different_space = held.scope.space_id != candidate.space_id
                && held.scope.root_resource_id != candidate.root_resource_id;
            let same_space = held.scope.space_id == candidate.space_id
                && held.scope.root_resource_id == candidate.root_resource_id;
            let aliases =
                target.is_some_and(|target| target.shares_held_snapshot_identity(held.local_file));
            aliases
                || !(different_space
                    || (same_space
                        && target.is_some_and(|target| {
                            target.definitely_disjoint_from_held_snapshot(
                                &held.relative_path,
                                held.local_file,
                            )
                        })))
        });
        let mut snapshot_blocker = held_capture_pending.then_some(SnapshotBlocker::HeldCapture);
        for identity in &self.pending_snapshots {
            let row = self
                .snapshots
                .get(identity)
                .ok_or(StoreError::CorruptEvidence)?;
            if matches!(
                row.state,
                StreamedAttemptState::LocallyAcknowledged { .. }
                    | StreamedAttemptState::Superseded { .. }
            ) {
                return Err(StoreError::CorruptEvidence);
            }
            if exemptions.contains(identity) {
                continue;
            }
            // This complete current-head index accounts for references to
            // both original snapshots and continuations. The exemption is
            // local to this exact candidate, and leaves old custody pending.
            if row.state == StreamedAttemptState::NotAttempted
                && !self.snapshot_file_dependents.contains_key(identity)
                && let Some((relative_path, local_file)) = row.key.no_baseline_target()
            {
                if row.key.scope() == candidate
                    && target.is_some_and(|target| {
                        target.definitely_disjoint_from_held_snapshot(relative_path, local_file)
                    })
                {
                    continue;
                }
                snapshot_blocker.get_or_insert(SnapshotBlocker::UnjoinedNotAttempted);
            } else if snapshot_blocker != Some(SnapshotBlocker::HeldCapture) {
                // Keep diagnostics stable across iteration orders: held
                // captures take precedence, then other pending snapshots.
                snapshot_blocker = Some(SnapshotBlocker::OtherPending);
            }
        }
        let namespace_pending = self.summary.unresolved != 0
            || remaining_directories != 0
            || self.summary.delete_unresolved != 0
            || remaining_files != 0;
        Ok(DecodedV2Classification {
            pending: namespace_pending || snapshot_blocker.is_some(),
            namespace_pending,
            snapshot_blocker,
        })
    }
}

/// Opaque all-scope original-decoder completion marker. No current provider,
/// pending-as-clean decision, bytes, account authorization or Live capability.
/// Constructed only at the end of the complete clamped import pass below.
pub(super) struct DecodedImportedMetadata {
    namespace_records: usize,
    snapshot_records: usize,
    sqlite_snapshots: Vec<SqliteImportedSnapshot>,
}
impl DecodedImportedMetadata {
    pub(super) fn record_counts(&self) -> (usize, usize) {
        (self.namespace_records, self.snapshot_records)
    }
    pub(super) fn into_sqlite_snapshots(self) -> Vec<SqliteImportedSnapshot> {
        self.sqlite_snapshots
    }
}

/// Storage-only observation from the original authenticated reservation,
/// manifest, event and FileJoin decoders. Never grants dispatch or replay.
#[derive(Clone, Copy, Eq, PartialEq)]
#[repr(u8)]
pub(crate) enum SqliteImportDisposition {
    Unfinished,
    Pending,
    Uncertain,
    FileJoinCompleted,
}

#[derive(Eq, PartialEq)]
pub(crate) struct SqliteImportedSnapshot {
    pub(crate) scope_key: String,
    pub(crate) record_id: String,
    pub(crate) generation: u64,
    pub(crate) reserved_bytes: u64,
    pub(crate) content_len: u64,
    pub(crate) body: Option<(&'static str, u64)>,
    pub(crate) disposition: SqliteImportDisposition,
}

/// Integrity of ALL saved scopes, including removed profiles. Source scope
/// strings are authenticated old AAD bindings, never current authentication.
/// Original namespace FSMs and snapshot joins remain separate checked facts;
/// valid pending/uncertain history stays retained, never relabeled complete.
pub(super) fn verify_imported_metadata_locked(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    budget: &mut DiscoveryBudget,
) -> Result<DecodedImportedMetadata, StoreError> {
    decode_imported_metadata(root, protector, policy, budget, false)
}

pub(super) fn verify_sqlite_import_metadata_locked(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    budget: &mut DiscoveryBudget,
) -> Result<DecodedImportedMetadata, StoreError> {
    decode_imported_metadata(root, protector, policy, budget, true)
}

fn decode_imported_metadata(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    mut policy: StorePolicy,
    budget: &mut DiscoveryBudget,
    sqlite: bool,
) -> Result<DecodedImportedMetadata, StoreError> {
    policy.max_entries = policy
        .max_entries
        .min(crate::streamed_store::HISTORY_SCAN_ENTRIES_CEILING);
    policy.max_metadata_bytes_per_scan = policy
        .max_metadata_bytes_per_scan
        .min(crate::streamed_store::HISTORY_SCAN_BYTES_CEILING);
    budget.within_policy(policy, |budget| {
        policy.validate()?;
        root.verify()?;
        let namespace = namespace_rename_store::verify_imported_namespace_integrity_locked(
            Arc::clone(&root),
            Arc::clone(&protector),
            policy,
            budget,
        )?;
        let names = root.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        let catalogs = validate_root_catalog_scope_union(&*root, &*protector, &names, budget)?;
        let mut snapshots = HashMap::new();
        let mut sqlite_snapshots = BTreeMap::new();
        let mut seen_account_root = HashSet::new();
        let mut projection_bytes = 0u64;
        for file in &namespace.file_dependencies {
            projection_charge(&mut projection_bytes, file.projection_bytes(), policy)?;
        }
        for scope in catalogs.snapshots {
            // Directly reuse the authenticated REAL historical scope; no
            // ProviderScope::new or guessed current generation exists here.
            let store = SnapshotStore::from_directory(
                Arc::clone(&root),
                scope,
                Arc::clone(&protector),
                policy,
            )?;
            let records = if sqlite {
                sqlite_snapshot_records(
                    &store,
                    budget,
                    &mut sqlite_snapshots,
                    &mut projection_bytes,
                    None,
                )?
            } else {
                store.discover_records_bounded(budget)?
            };
            for record in records {
                if snapshots.len() >= MAX_RECORDS {
                    return Err(StoreError::ScanLimit);
                }
                let key = &record.key;
                let scope = key.scope();
                // Preserve the old duplicate ID/generation refusal WITHIN
                // one physical account/root, without coalescing retired or
                // unrelated account scopes into a fabricated live provider.
                let account_root_id = (
                    scope.profile_id.clone(),
                    scope.server_origin.clone(),
                    scope.account_subject.clone(),
                    scope.root_volume_serial,
                    scope.root_file_index,
                    key.record_id().to_owned(),
                    key.generation(),
                );
                if !seen_account_root.insert(account_root_id) {
                    return Err(StoreError::CorruptEvidence);
                }
                let identity = (
                    scope_key(scope)?,
                    key.record_id().to_owned(),
                    key.generation(),
                );
                let binding_bytes = record.key.projection_metadata_bytes()?;
                let charge = std::mem::size_of::<SnapshotDependency>()
                    .checked_add(binding_bytes)
                    .and_then(|n| n.checked_add(key.record_id().len().checked_mul(3)?))
                    .ok_or(StoreError::ScanLimit)?;
                projection_charge(&mut projection_bytes, charge, policy)?;
                if snapshots
                    .insert(
                        identity,
                        SnapshotDependency {
                            key: record.key,
                            state: record.state,
                        },
                    )
                    .is_some()
                {
                    return Err(StoreError::CorruptEvidence);
                }
            }
        }
        let mut completed = HashSet::new();
        let mut unresolved = HashSet::new();
        for file in &namespace.file_dependencies {
            let original_key = file.snapshot();
            for key in file.referenced_snapshots() {
                let identity = (
                    scope_key(key.scope())?,
                    key.record_id().to_owned(),
                    key.generation(),
                );
                let row = snapshots
                    .get(&identity)
                    .ok_or(StoreError::IncompleteEvidence)?;
                if &row.key != key
                    || (key == original_key && row.state != file.snapshot_state())
                    || (key != original_key
                        && !matches!(row.state, StreamedAttemptState::LocallyAcknowledged { .. }))
                {
                    return Err(StoreError::CorruptEvidence);
                }
                if sqlite {
                    if file.unresolved() {
                        unresolved.insert(identity);
                    } else {
                        completed.insert(identity);
                    }
                }
            }
        }
        if sqlite {
            for identity in completed.difference(&unresolved) {
                sqlite_snapshots
                    .get_mut(identity)
                    .ok_or(StoreError::IncompleteEvidence)?
                    .disposition = SqliteImportDisposition::FileJoinCompleted;
            }
            // Keep the original account/root uniqueness check for unfinished
            // captures, which have a reservation but no decoded manifest.
            for row in sqlite_snapshots
                .values()
                .filter(|row| row.disposition == SqliteImportDisposition::Unfinished)
            {
                let scope =
                    authenticate_scope_catalog(&*root, &*protector, &row.scope_key, budget)?;
                if !seen_account_root.insert((
                    scope.profile_id,
                    scope.server_origin,
                    scope.account_subject,
                    scope.root_volume_serial,
                    scope.root_file_index,
                    row.record_id.clone(),
                    row.generation,
                )) {
                    return Err(StoreError::CorruptEvidence);
                }
            }
        }
        root.verify()?;
        Ok(DecodedImportedMetadata {
            namespace_records: namespace.records,
            snapshot_records: if sqlite {
                sqlite_snapshots.len()
            } else {
                snapshots.len()
            },
            sqlite_snapshots: sqlite_snapshots.into_values().collect(),
        })
    })
}

fn sqlite_snapshot_records(
    store: &SnapshotStore,
    budget: &mut Budget,
    observed: &mut BTreeMap<(String, String, u64), SqliteImportedSnapshot>,
    projection_bytes: &mut u64,
    mut held: Option<&mut Vec<SnapshotBinding>>,
) -> Result<Vec<StreamedRecoveryMetadata>, StoreError> {
    store.authenticate_scope(&store.key, budget)?;
    let directory = store.root.child(&store.key, false)?;
    let names = directory.entries(budget.remaining_entries())?;
    budget.entries(names.len())?;
    let mut groups = BTreeMap::<&str, HashSet<&str>>::new();
    for name in &names {
        let (id, suffix) = split_record_name(name)?;
        if !groups.entry(id).or_default().insert(suffix) {
            return Err(StoreError::CorruptEvidence);
        }
    }
    let mut complete = Vec::new();
    for (id, members) in groups {
        if observed.len() >= MAX_RECORDS || !members.contains("reserve") {
            return Err(StoreError::IncompleteEvidence);
        }
        let (generation, content_len, reserved_bytes, body, disposition) = if members
            .contains("manifest")
        {
            let selected: Vec<String> = members
                .iter()
                .map(|suffix| format!("{id}.{suffix}"))
                .collect();
            let record =
                store.record_from_authenticated_scope(&*directory, id, &selected, budget)?;
            let len = record.manifest.binding().content_len;
            let bound = reservation_bound(len)?;
            let cipher_len = record.manifest.container_len();
            let disposition = match record.state {
                StreamedAttemptState::NotAttempted
                | StreamedAttemptState::Deferred { .. }
                | StreamedAttemptState::Conflict { .. } => SqliteImportDisposition::Pending,
                _ => SqliteImportDisposition::Uncertain,
            };
            let generation = record.key.generation();
            complete.push(record);
            (
                generation,
                len,
                bound,
                Some(("body", cipher_len)),
                disposition,
            )
        } else {
            let final_body = members.contains("body");
            let staged_body = members.contains("body.stage");
            if (final_body && staged_body)
                || (members.contains("manifest.stage") && !final_body)
                || members.iter().any(|suffix| {
                    !matches!(
                        *suffix,
                        "reserve" | "body" | "body.stage" | "manifest.stage"
                    )
                })
            {
                return Err(StoreError::IncompleteEvidence);
            }
            let reserve = store.authenticate_reservation(&*directory, id, &store.scope, budget)?;
            let body = if final_body || staged_body {
                let suffix = if final_body { "body" } else { "body.stage" };
                let size = metadata_sizes_checked(&*directory, &[format!("{id}.{suffix}")])?[0];
                if (size == 0 && held.is_none())
                    || size > packed_body_bound(reserve.binding.content_len)?
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                Some((suffix, size))
            } else {
                None
            };
            let fields = (
                reserve.binding.generation,
                reserve.binding.content_len,
                reserve.reserved_bytes,
                body,
                SqliteImportDisposition::Unfinished,
            );
            if let Some(output) = held.as_deref_mut() {
                let bytes = Zeroizing::new(
                    serde_json::to_vec(&reserve.binding)
                        .map_err(|_| StoreError::CorruptEvidence)?,
                );
                projection_charge(
                    projection_bytes,
                    std::mem::size_of::<SnapshotBinding>() + bytes.len(),
                    store.policy,
                )?;
                output.push(reserve.binding);
            }
            fields
        };
        let max_body = packed_body_bound(content_len)?;
        if body.is_some_and(|(_, size)| size > max_body) {
            return Err(StoreError::CorruptEvidence);
        }
        projection_charge(
            projection_bytes,
            std::mem::size_of::<SqliteImportedSnapshot>() + 2 * (store.key.len() + id.len()),
            store.policy,
        )?;
        let identity = (store.key.clone(), id.to_owned(), generation);
        let row = SqliteImportedSnapshot {
            scope_key: store.key.clone(),
            record_id: id.to_owned(),
            generation,
            reserved_bytes,
            content_len,
            body,
            disposition,
        };
        if observed.insert(identity, row).is_some() {
            return Err(StoreError::CorruptEvidence);
        }
    }
    directory.verify()?;
    Ok(complete)
}

/// Read-only discovery. Unfinished captures retain their authenticated binding
/// but have no manifest key and can never become replay/ACK selections.
pub(crate) struct RecoverySnapshotDiscovery {
    pub(crate) complete: Vec<StreamedRecoveryMetadata>,
    pub(crate) held: Vec<SnapshotBinding>,
}

impl SnapshotStore {
    pub(crate) fn discover_recovery_records_bounded(
        &self,
        budget: &mut DiscoveryBudget,
    ) -> Result<RecoverySnapshotDiscovery, StoreError> {
        if !self.root.has_atomic_capture_admission() {
            return Ok(RecoverySnapshotDiscovery {
                complete: self.discover_records_bounded(budget)?,
                held: Vec::new(),
            });
        }
        self.root.verify()?;
        let mut held = Vec::new();
        let mut observed = BTreeMap::new();
        let mut projection_bytes = 0;
        let complete = budget.within_policy(self.policy, |budget| {
            sqlite_snapshot_records(
                self,
                budget,
                &mut observed,
                &mut projection_bytes,
                Some(&mut held),
            )
        })?;
        self.root.verify()?;
        Ok(RecoverySnapshotDiscovery { complete, held })
    }

    pub(crate) fn sqlite_holds_recovered_state(&self, state: StreamedAttemptState) -> bool {
        self.root.has_atomic_capture_admission()
            && matches!(
                state,
                StreamedAttemptState::Uncertain { .. } | StreamedAttemptState::Ambiguous { .. }
            )
    }
}

fn replace_count(total: usize, old: bool, new: bool) -> Result<usize, StoreError> {
    total
        .checked_sub(usize::from(old))
        .and_then(|n| n.checked_add(usize::from(new)))
        .ok_or(StoreError::CorruptEvidence)
}
fn file_graph_bytes(key: &DependencyKey, row: &FileDependency) -> Result<u64, StoreError> {
    row.referenced_snapshots()
        .try_fold(row.projection_bytes() as u64, |total, snapshot| {
            let bytes = std::mem::size_of::<DependencyKey>()
                .checked_add(key.scope.len())
                .and_then(|n| n.checked_add(key.id.len()))
                .and_then(|n| n.checked_add(snapshot.record_id().len()))
                .ok_or(StoreError::ScanLimit)?;
            total.checked_add(bytes as u64).ok_or(StoreError::ScanLimit)
        })
}
fn snapshot_graph_bytes(key: &StreamedRecordKey) -> Result<u64, StoreError> {
    let bytes = std::mem::size_of::<SnapshotDependency>()
        .checked_add(key.projection_metadata_bytes()?)
        .and_then(|n| n.checked_add(key.record_id().len().checked_mul(3)?))
        .ok_or(StoreError::ScanLimit)?;
    u64::try_from(bytes).map_err(|_| StoreError::ScanLimit)
}

fn selected(
    scope: &EditJournalScope,
    provider: &crate::ProviderScope,
    physical: crate::ConfiguredRootIdentity,
) -> bool {
    scope.profile_id == provider.profile_id()
        && scope.account_subject == provider.account_id()
        && scope.server_origin == provider.server_origin()
        && scope.root_volume_serial == physical.volume_serial
        && scope.root_file_index == physical.file_index
}
fn validate_provider(
    provider: &crate::ProviderScope,
    physical: crate::ConfiguredRootIdentity,
) -> Result<(), StoreError> {
    if physical.file_index == 0
        || [
            provider.profile_id(),
            provider.account_id(),
            provider.server_origin(),
        ]
        .iter()
        .any(|value| value.is_empty() || value.len() > 4096 || value.chars().any(char::is_control))
        || raiun_opencloud::validate_captured_server_origin(provider.server_origin()).is_err()
        || provider
            .server_origin()
            .split_once("://")
            .is_none_or(|(_, authority)| authority.contains('/'))
    {
        return Err(StoreError::Invalid);
    }
    Ok(())
}
fn projection_charge(total: &mut u64, bytes: usize, policy: StorePolicy) -> Result<(), StoreError> {
    *total = total
        .checked_add(u64::try_from(bytes).map_err(|_| StoreError::ScanLimit)?)
        .ok_or(StoreError::ScanLimit)?;
    if *total > policy.max_metadata_bytes_per_scan {
        return Err(StoreError::ScanLimit);
    }
    Ok(())
}
