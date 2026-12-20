//! Protected local CreateFile/snapshot joins. No network/native permission,
//! existing-resource baseline, adoption, replay or deletion is provided here.
use super::namespace_rename_store::HistorySelection;
use super::*;
#[cfg(windows)]
use crate::namespace_intent::ContinuedEditReference;
use crate::namespace_intent::{
    NamespaceAttention, NamespaceEvent, NamespaceEventKind, NamespaceIntent,
    NamespaceIntentProgress, NamespaceOperation, NamespacePhase, NamespaceProgressSnapshot,
};

pub(super) const ROOT: &str = "namespace-file-v1";
const DOMAIN: &[u8] = b"raiun/namespace-file-join/v1\0";
// A record occupies at least one entry, so the entry ceiling bounds records.
const MAX_RECORDS: usize = raiun_core::windows_recovery_policy::MAX_STATE_ENTRIES_LIMIT;
const MAX_SCOPES: usize = 256;
pub(super) const MAX_FILE_EVENTS: u64 = 128;

/// Authenticated support metadata grouped without record IDs, paths or report
/// text. These historical categories grant no native or recovery authority.
#[derive(Clone, Eq, Ord, PartialEq, PartialOrd, Serialize)]
pub struct PendingFileCreateClassification {
    pub phase: &'static str,
    pub attention: &'static str,
    pub sequence: u64,
    pub local_completed: bool,
    pub continued: bool,
    pub snapshot_state: &'static str,
    pub attempt_id: Option<u64>,
    pub attempts: Option<u8>,
    pub eligible: bool,
    pub exclusion: &'static str,
    pub count: usize,
    // Authenticated metadata retained only long enough for the original owner
    // to label the root relation. Neither serialization nor Debug exports IDs.
    #[serde(skip)]
    space_id: String,
    #[serde(skip)]
    root_resource_id: String,
}
impl PendingFileCreateClassification {
    /// Fixed relation only, not an identity accessor or recovery permission.
    /// The caller supplies its original verified Personal identity, not a path.
    pub fn relation_to_verified_space(
        &self,
        space_id: &str,
        root_resource_id: &str,
    ) -> &'static str {
        if [space_id, root_resource_id].iter().any(|value| {
            value.is_empty() || value.len() > 4096 || value.chars().any(char::is_control)
        }) {
            return "unknown";
        }
        match (
            self.space_id == space_id,
            self.root_resource_id == root_resource_id,
        ) {
            (true, true) => "same_space_and_root",
            (false, false) => "different_space_and_root",
            _ => "overlapping_identity",
        }
    }
}
impl std::fmt::Debug for PendingFileCreateClassification {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PendingFileCreateClassification")
            .field("phase", &self.phase)
            .field("attention", &self.attention)
            .field("sequence", &self.sequence)
            .field("local_completed", &self.local_completed)
            .field("continued", &self.continued)
            .field("snapshot_state", &self.snapshot_state)
            .field("attempt_id", &self.attempt_id)
            .field("attempts", &self.attempts)
            .field("eligible", &self.eligible)
            .field("exclusion", &self.exclusion)
            .field("count", &self.count)
            .finish_non_exhaustive()
    }
}

fn pending_classification(
    loaded: &Loaded,
    state: StreamedAttemptState,
    eligible: bool,
) -> PendingFileCreateClassification {
    let progress = loaded.record.progress;
    let phase = match progress.remote {
        NamespacePhase::Pending => "pending",
        NamespacePhase::Submitted => "submitted",
        NamespacePhase::Verified => "verified",
    };
    let attention = match progress.attention {
        None => "none",
        Some(NamespaceAttention::Conflict) => "conflict",
        Some(NamespaceAttention::Deferred) => "deferred",
        Some(NamespaceAttention::Uncertain) => "uncertain",
        Some(NamespaceAttention::AbandonedBeforeDispatch) => "abandoned_before_dispatch",
    };
    let (snapshot_state, attempt_id, attempts) = match state {
        StreamedAttemptState::NotAttempted => ("not_attempted", None, None),
        StreamedAttemptState::Uncertain { attempt_id } => ("uncertain", Some(attempt_id), None),
        StreamedAttemptState::VerifiedApplied {
            attempt_id,
            attempts,
        } => ("verified_applied", Some(attempt_id), Some(attempts)),
        StreamedAttemptState::Conflict {
            attempt_id,
            attempts,
        } => ("conflict", Some(attempt_id), Some(attempts)),
        StreamedAttemptState::Ambiguous {
            attempt_id,
            attempts,
        } => ("ambiguous", Some(attempt_id), Some(attempts)),
        StreamedAttemptState::Deferred {
            attempt_id,
            attempts,
        } => ("deferred", Some(attempt_id), Some(attempts)),
        StreamedAttemptState::LocallyAcknowledged {
            attempt_id: 0,
            attempts: 0,
        } => ("acknowledged_zero_attempt", Some(0), Some(0)),
        StreamedAttemptState::LocallyAcknowledged {
            attempt_id,
            attempts,
        } => (
            "acknowledged_nonzero_attempt",
            Some(attempt_id),
            Some(attempts),
        ),
        StreamedAttemptState::Superseded {
            attempt_id,
            attempts,
        } => ("superseded", Some(attempt_id), Some(attempts)),
    };
    // This describes the existing classifier's first exclusion; it never
    // substitutes for that classifier's authenticated eligibility decision.
    let exclusion = if progress.remote != NamespacePhase::Verified {
        "remote_not_verified"
    } else if progress.attention.is_some() {
        "attention_present"
    } else if progress.continued {
        "continued"
    } else if progress.local_completed {
        "local_completed"
    } else if progress.recorded_complete {
        "recorded_complete"
    } else if eligible {
        "eligible"
    } else {
        "snapshot_not_zero_attempt_ack"
    };
    PendingFileCreateClassification {
        phase,
        attention,
        sequence: progress.sequence,
        local_completed: progress.local_completed,
        continued: progress.continued,
        snapshot_state,
        attempt_id,
        attempts,
        eligible,
        exclusion,
        count: 0,
        space_id: loaded.record.key.scope.space_id.clone(),
        root_resource_id: loaded.record.key.scope.root_resource_id.clone(),
    }
}

/// Checked path syntax/correspondence ONLY. It proves no native ancestry,
/// current generation, ordinary classification or authorization.
pub struct CapturedCreatePath {
    local_components: Vec<String>,
    space_relative_path: String,
}
impl CapturedCreatePath {
    pub fn new(
        local_components: Vec<String>,
        space_relative_path: String,
    ) -> Result<Self, StoreError> {
        let path = Self {
            local_components,
            space_relative_path,
        };
        path.validate()?;
        Ok(path)
    }
    fn validate(&self) -> Result<(), StoreError> {
        // Reject caller-supplied sizes before allocating component vectors.
        if self.local_components.len() > 256
            || self.space_relative_path.len() > 32768
            || self.local_components.iter().any(|s| !component(s))
            || self.local_components.iter().map(String::len).sum::<usize>() > 32768
        {
            return Err(StoreError::Invalid);
        }
        let remote = self.space_relative_path.split('/').collect::<Vec<_>>();
        if remote.is_empty()
            || remote.len() > 256
            || remote.iter().any(|s| !component(s))
            || !self
                .local_components
                .ends_with(&remote.iter().map(|s| s.to_string()).collect::<Vec<_>>())
        {
            return Err(StoreError::Invalid);
        }
        let prefix = self
            .local_components
            .len()
            .checked_sub(remote.len())
            .ok_or(StoreError::Invalid)?;
        if !((prefix == 1 && self.local_components[0] == "Personal")
            || (prefix == 2 && self.local_components[0] == "Spaces"))
        {
            return Err(StoreError::Invalid);
        }
        Ok(())
    }
}
fn component(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 255
        && !matches!(s, "." | "..")
        && !s.ends_with([' ', '.'])
        && !s
            .chars()
            .any(|c| c.is_control() || matches!(c, '/' | '\\' | ':'))
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct SnapshotReference {
    id: String,
    generation: u64,
    space_relative_path: String,
    manifest_commitment: [u8; 32],
    container_len: u64,
    container_sha256: [u8; 32],
    content_sha256: [u8; 32],
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct FileJoin {
    version: u32,
    intent: NamespaceIntent,
    snapshot: SnapshotReference,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    generation: u64,
    digest: String,
    sealed: Vec<u8>,
}
/// Opaque local storage key, not a dispatch/native capability.
#[derive(Clone, Eq, PartialEq)]
pub struct FileCreateKey {
    scope: EditJournalScope,
    id: String,
    generation: u64,
    digest: String,
}
impl FileCreateKey {
    pub fn record_id(&self) -> &str {
        &self.id
    }
    pub fn generation(&self) -> u64 {
        self.generation
    }
    pub fn scope(&self) -> &EditJournalScope {
        &self.scope
    }
}
#[derive(Clone)]
pub struct StoredFileJoin {
    key: FileCreateKey,
    joined: FileJoin,
    progress: NamespaceProgressSnapshot,
    commitment: [u8; 32],
}

/// Authenticated saved-upload metadata. Selection grants no completion authority.
#[cfg(windows)]
#[derive(Serialize)]
pub struct VerifiedOriginalCreate {
    pub record_id: String,
    pub generation: u64,
    pub relative_path: String,
    pub bytes: u64,
}
impl StoredFileJoin {
    pub fn key(&self) -> &FileCreateKey {
        &self.key
    }
    pub fn intent(&self) -> &NamespaceIntent {
        &self.joined.intent
    }
    pub fn snapshot_id(&self) -> &str {
        &self.joined.snapshot.id
    }
    pub fn manifest_commitment_sha256(&self) -> &[u8; 32] {
        &self.joined.snapshot.manifest_commitment
    }
    #[cfg(windows)]
    pub(crate) fn same_historical_revision(&self, other: &Self) -> bool {
        self.key == other.key && self.commitment == other.commitment
    }
    /// Recovered Submitted is projected as Uncertain, never a fresh permit.
    pub fn progress(&self) -> NamespaceProgressSnapshot {
        let mut value = self.progress;
        if value.remote == NamespacePhase::Submitted && value.attention.is_none() {
            value.attention = Some(NamespaceAttention::Uncertain);
        }
        value
    }
}
struct Loaded {
    record: StoredFileJoin,
    checked: NamespaceIntentProgress,
    remote: Option<crate::namespace_intent::NamespaceDestinationReport>,
    #[cfg(windows)]
    continued_snapshot: Option<StreamedRecordKey>,
}

enum JoinRead {
    Body,
    Metadata,
    #[cfg(windows)]
    Refold {
        check_body: bool,
    },
}

fn is_original_ack(state: StreamedAttemptState) -> bool {
    state
        == (StreamedAttemptState::LocallyAcknowledged {
            attempt_id: 0,
            attempts: 0,
        })
}

#[cfg(windows)]
impl Loaded {
    fn historical_original_report(
        &self,
    ) -> Result<&crate::namespace_intent::NamespaceDestinationReport, StoreError> {
        let progress = self.record.progress;
        if progress.remote != NamespacePhase::Verified
            || progress.sequence != 2
            || progress.attention.is_some()
            || progress.local_completed
            || progress.continued
            || progress.recorded_complete
            || progress.source_removal.is_some()
            || self.continued_snapshot.is_some()
        {
            return Err(StoreError::Invalid);
        }
        self.remote.as_ref().ok_or(StoreError::IncompleteEvidence)
    }
}
/// ALL-scope duplicate predicate facts. Constructed only after the original
/// FileJoin/FSM/snapshot reference decoder, including immutable body presence.
/// Scope is sealed historical AAD, never a claim of current authentication.
#[derive(Clone, Eq, PartialEq)]
#[cfg(windows)]
pub(super) struct FileDuplicateFact {
    scope: EditJournalScope,
    id: String,
    generation: u64,
    snapshot: [u8; 32],
    file: crate::LocalFileIdentity,
    parent: crate::LocalFileIdentity,
    name: String,
}
#[cfg(windows)]
pub(super) type DuplicateAccountRoot = (String, String, String, u32, u64);
#[cfg(windows)]
pub(super) type DuplicateNativeFile = (DuplicateAccountRoot, u32, u64);
#[cfg(windows)]
pub(super) type DuplicateNativeName = (DuplicateAccountRoot, u32, u64, String);
#[cfg(windows)]
impl FileDuplicateFact {
    fn from_decoded(record: &StoredFileJoin) -> Result<Self, StoreError> {
        let destination = destination(record.intent()).map_err(|_| StoreError::CorruptEvidence)?;
        if destination.parent.scope != record.key.scope {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(Self {
            scope: record.key.scope.clone(),
            id: record.key.id.clone(),
            generation: record.key.generation,
            snapshot: record.joined.snapshot.manifest_commitment,
            file: destination.local_file,
            parent: destination.parent.local_file,
            name: destination.name.clone(),
        })
    }
    pub(super) fn identity(&self) -> (&EditJournalScope, &str) {
        (&self.scope, &self.id)
    }
    pub(super) fn snapshot(&self) -> [u8; 32] {
        self.snapshot
    }
    pub(super) fn file_key(&self) -> DuplicateNativeFile {
        Self::candidate_keys(&self.scope, self.file, self.parent, &self.name).0
    }
    pub(super) fn name_key(&self) -> DuplicateNativeName {
        Self::candidate_keys(&self.scope, self.file, self.parent, &self.name).1
    }
    pub(super) fn candidate_keys(
        scope: &EditJournalScope,
        file: crate::LocalFileIdentity,
        parent: crate::LocalFileIdentity,
        name: &str,
    ) -> (DuplicateNativeFile, DuplicateNativeName) {
        // EXACT account_root: Space/resource IDs deliberately do not participate.
        // The original name predicate is case-sensitive equality.
        let account = (
            scope.profile_id.clone(),
            scope.server_origin.clone(),
            scope.account_subject.clone(),
            scope.root_volume_serial,
            scope.root_file_index,
        );
        (
            (account.clone(), file.volume_serial, file.file_index),
            (
                account,
                parent.volume_serial,
                parent.file_index,
                name.to_owned(),
            ),
        )
    }
    pub(super) fn projection_bytes(&self) -> usize {
        // Include duplicated hash keys and logical identity strings, not merely
        // the fact's heap storage. Existing metadata projection cap is unchanged.
        std::mem::size_of::<Self>()
            + std::mem::size_of::<DuplicateNativeFile>()
            + std::mem::size_of::<DuplicateNativeName>()
            + 32
            + 3 * (self.scope.profile_id.len()
                + self.scope.server_origin.len()
                + self.scope.account_subject.len())
            + self.scope.space_id.len()
            + self.scope.root_resource_id.len()
            + 2 * self.id.len()
            + 2 * self.name.len()
            + 64
    }
    pub(super) fn decode_selected_locked(
        root: Arc<dyn Directory>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        scope: &EditJournalScope,
        id: &str,
        budget: &mut Budget,
    ) -> Result<Self, StoreError> {
        validate_scope(scope)?;
        if !valid_id(id) {
            return Err(StoreError::Invalid);
        }
        let files = root.child(ROOT, false)?;
        let key = scope_key(scope)?;
        if read_catalog(&*files, &*protector, &key, budget)? != *scope {
            return Err(StoreError::CorruptEvidence);
        }
        let directory = files.child(&key, false)?;
        let indexed = directory.selected_record_entries(id, budget.remaining_entries())?;
        let only_selected = indexed.is_some();
        let names = match indexed {
            Some(names) => names,
            None => directory.entries(budget.remaining_entries())?,
        };
        budget.entries(names.len())?;
        let mut unique = std::collections::HashSet::new();
        for name in &names {
            if !unique.insert(name) {
                return Err(StoreError::CorruptEvidence);
            }
            let (record, suffix) = record_name(name)?;
            if only_selected && record != id {
                return Err(StoreError::CorruptEvidence);
            }
            if record == id && suffix == "dispatch.lock" {
                let pin = directory.open(name)?;
                if pin.len()? != 0 {
                    return Err(StoreError::CorruptEvidence);
                }
                pin.verify()?;
            }
        }
        if !names.iter().any(|name| name == &format!("{id}.intent")) {
            return Err(StoreError::IncompleteEvidence);
        }
        let decoder = FileCreateStore {
            base: SnapshotStore::from_directory(
                Arc::clone(&root),
                scope.clone(),
                protector,
                policy,
            )?,
        };
        let history = decoder.base.selected_namespace_snapshot_histories();
        let loaded = decoder.load_names_with_history(
            &*directory,
            id,
            scope,
            &names,
            budget,
            true,
            Some(&history),
        )?;
        let fact = Self::from_decoded(&loaded.record)?;
        directory.verify()?;
        files.verify()?;
        root.verify()?;
        Ok(fact)
    }
}

/// Complete original ALL-scope duplicate discovery. No provider filtering and
/// no body bytes read: require_body retains original body length/pin checks.
#[cfg(windows)]
pub(super) fn duplicate_facts_existing_locked(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    budget: &mut Budget,
) -> Result<Vec<FileDuplicateFact>, StoreError> {
    root.verify()?;
    let names = root.entries(budget.remaining_entries())?;
    budget.entries(names.len())?;
    validate_root_catalog_scope_union(&*root, &*protector, &names, budget)?;
    if !names.contains(&ROOT.to_owned()) {
        root.verify()?;
        return Ok(Vec::new());
    }
    let files = root.child(ROOT, false)?;
    let scopes = catalogs(&*files, &*protector, budget)?;
    let mut result = Vec::new();
    for (key, scope) in scopes {
        let directory = files.child(&key, false)?;
        let names = directory.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        let members = group_record_names(&*directory, &names)?;
        if result
            .len()
            .checked_add(members.len())
            .is_none_or(|count| count > MAX_RECORDS)
        {
            return Err(StoreError::ScanLimit);
        }
        let decoder = FileCreateStore {
            base: SnapshotStore::from_directory(
                Arc::clone(&root),
                scope.clone(),
                Arc::clone(&protector),
                policy,
            )?,
        };
        let history = decoder.base.namespace_snapshot_histories();
        for (id, names) in members {
            let loaded = decoder.load_names_with_history(
                &*directory,
                id,
                &scope,
                &names,
                budget,
                true,
                Some(&history),
            )?;
            result.push(FileDuplicateFact::from_decoded(&loaded.record)?);
        }
        directory.verify()?;
    }
    files.verify()?;
    root.verify()?;
    Ok(result)
}

/// Immutable facts emitted only by the original fully checked file/snapshot
/// decoder. This carries dependency metadata, never source bytes or a send,
/// native completion, replay or generic healthy-history capability.
#[derive(Clone)]
#[cfg_attr(
    not(windows),
    expect(
        dead_code,
        reason = "Only the Windows recovery store consumes this projection"
    )
)]
pub(super) struct FileDependency {
    scope: EditJournalScope,
    id: String,
    generation: u64,
    commitment: [u8; 32],
    progress: NamespaceProgressSnapshot,
    remote_present: bool,
    acknowledged_gap: bool,
    snapshot: StreamedRecordKey,
    snapshot_state: StreamedAttemptState,
    continued_snapshot: Option<StreamedRecordKey>,
    parent_remote_id: String,
    name: String,
    relative_path: String,
    snapshot_binding_bytes: usize,
}

/// Exact, read-only receipt eligibility derived from the authenticated
/// FileJoin/FSM and snapshot decoder. This is metadata for a later owner-side
/// optimization only; it grants no cleanup, replay, dispatch, or native
/// authority.
#[cfg(windows)]
pub(super) struct VerifiedUploadReceipt<'a>(&'a FileDependency);

#[cfg(windows)]
impl VerifiedUploadReceipt<'_> {
    pub(super) fn scope(&self) -> &EditJournalScope {
        &self.0.scope
    }

    pub(super) fn join_id(&self) -> &str {
        &self.0.id
    }

    pub(super) fn join_commitment(&self) -> &[u8; 32] {
        &self.0.commitment
    }

    /// The complete bounded membership is exactly one original snapshot.
    pub(super) fn snapshot(&self) -> &StreamedRecordKey {
        &self.0.snapshot
    }
}

#[cfg_attr(
    not(windows),
    expect(
        dead_code,
        reason = "Only the Windows recovery store consumes this projection"
    )
)]
impl FileDependency {
    fn from_decoded(
        loaded: &Loaded,
        manifest: &SnapshotManifest,
        snapshot_state: StreamedAttemptState,
        acknowledged_gap: bool,
    ) -> Result<Self, StoreError> {
        let destination =
            destination(&loaded.record.joined.intent).map_err(|_| StoreError::CorruptEvidence)?;
        let snapshot = StreamedRecordKey::from_manifest(manifest)?;
        if snapshot.scope() != &loaded.record.key.scope {
            return Err(StoreError::CorruptEvidence);
        }
        let encoded_binding = Zeroizing::new(
            serde_json::to_vec(manifest.binding()).map_err(|_| StoreError::CorruptEvidence)?,
        );
        #[cfg(windows)]
        let continued_snapshot = loaded.continued_snapshot.clone();
        #[cfg(not(windows))]
        let continued_snapshot: Option<StreamedRecordKey> = None;
        let continued_binding_bytes = continued_snapshot
            .as_ref()
            .map(StreamedRecordKey::projection_metadata_bytes)
            .transpose()?
            .unwrap_or(0);
        Ok(Self {
            scope: loaded.record.key.scope.clone(),
            id: loaded.record.key.id.clone(),
            generation: loaded.record.key.generation,
            commitment: loaded.record.commitment,
            progress: loaded.record.progress,
            remote_present: loaded.remote.is_some(),
            acknowledged_gap,
            snapshot,
            snapshot_state,
            continued_snapshot,
            parent_remote_id: destination.parent.remote.resource_id.clone(),
            name: destination.name.clone(),
            relative_path: manifest.binding().relative_path.clone(),
            snapshot_binding_bytes: encoded_binding
                .len()
                .checked_add(continued_binding_bytes)
                .ok_or(StoreError::ScanLimit)?,
        })
    }
    fn isolated_progress(progress: NamespaceProgressSnapshot, remote_present: bool) -> bool {
        ((progress.remote == NamespacePhase::Submitted
            && progress.sequence == 1
            && progress.attention.is_none())
            || (progress.remote == NamespacePhase::Submitted
                && progress.sequence == 2
                // Deferred = the server definitely refused the create PUT;
                // it is strictly less remote evidence than Uncertain, so it
                // is isolated (exempt for disjoint targets) on the same terms.
                && matches!(
                    progress.attention,
                    Some(NamespaceAttention::Uncertain | NamespaceAttention::Deferred)
                )
                && !remote_present)
            || (progress.remote == NamespacePhase::Verified
                && progress.sequence == 2
                && progress.attention.is_none()
                && remote_present))
            && !progress.local_completed
            && !progress.continued
            && !progress.recorded_complete
            && progress.source_removal.is_none()
    }
    /// Rebuild only this record's original FSM and referenced snapshot joins
    /// after a typed packed transaction. Caller retains owner/quota exclusion.
    /// Names are obtained from the authoritative complete Directory, never a
    /// caller-provided filtered event list or a saved highest sequence.
    #[cfg(windows)]
    pub(super) fn decode_one_existing_locked(
        root: Arc<dyn Directory>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        scope: &EditJournalScope,
        id: &str,
        check_body: bool,
        budget: &mut DiscoveryBudget,
    ) -> Result<(Self, FileDuplicateFact), StoreError> {
        policy.validate()?;
        validate_scope(scope)?;
        if !valid_id(id) {
            return Err(StoreError::Invalid);
        }
        let files = root.child(ROOT, false)?;
        let scope_key = scope_key(scope)?;
        if read_catalog(&*files, &*protector, &scope_key, budget)? != *scope {
            return Err(StoreError::CorruptEvidence);
        }
        let directory = files.child(&scope_key, false)?;
        let indexed = directory.selected_record_entries(id, budget.remaining_entries())?;
        let only_selected = indexed.is_some();
        let names = match indexed {
            Some(names) => names,
            None => directory.entries(budget.remaining_entries())?,
        };
        budget.entries(names.len())?;
        let mut unique = std::collections::HashSet::new();
        let mut selected = Vec::new();
        for name in &names {
            if !unique.insert(name) {
                return Err(StoreError::CorruptEvidence);
            }
            let (record, suffix) = record_name(name)?;
            if only_selected && record != id {
                return Err(StoreError::CorruptEvidence);
            }
            if record == id {
                if suffix == "dispatch.lock" {
                    let lock = directory.open(name)?;
                    if lock.len()? != 0 {
                        return Err(StoreError::CorruptEvidence);
                    }
                    lock.verify()?;
                }
                selected.push(name.clone());
            }
        }
        if !selected.iter().any(|name| name == &format!("{id}.intent")) {
            return Err(StoreError::IncompleteEvidence);
        }
        let decoder = FileCreateStore {
            base: SnapshotStore::from_directory(
                Arc::clone(&root),
                scope.clone(),
                Arc::clone(&protector),
                policy,
            )?,
        };
        let history = decoder.base.selected_namespace_snapshot_histories();
        // The owner/quota lease and history head are fixed for this refold.
        // Use the same authenticated reference for completion and gap checks.
        let (loaded, evidence) = decoder.load_join_evidence(
            &*directory,
            id,
            scope,
            &selected,
            budget,
            JoinRead::Refold { check_body },
            Some(&history),
        )?;
        let (manifest, original_state) = evidence.ok_or(StoreError::IncompleteEvidence)?;
        let gap = decoder.needs_original_ack_check(&loaded)? && is_original_ack(original_state);
        let fact = Self::from_decoded(&loaded, &manifest, original_state, gap)?;
        directory.verify()?;
        files.verify()?;
        root.verify()?;
        Ok((fact, FileDuplicateFact::from_decoded(&loaded.record)?))
    }
    pub(super) fn sequence(&self) -> u64 {
        self.progress.sequence
    }
    pub(super) fn identity(&self) -> (&EditJournalScope, &str, u64, [u8; 32]) {
        (&self.scope, &self.id, self.generation, self.commitment)
    }
    pub(super) fn unresolved(&self) -> bool {
        !self.progress.recorded_complete
    }
    pub(super) fn acknowledged_gap(&self) -> bool {
        self.acknowledged_gap
    }
    pub(super) fn snapshot(&self) -> &StreamedRecordKey {
        &self.snapshot
    }
    pub(super) fn snapshot_state(&self) -> StreamedAttemptState {
        self.snapshot_state
    }
    pub(super) fn referenced_snapshots(&self) -> impl Iterator<Item = &StreamedRecordKey> {
        std::iter::once(&self.snapshot).chain(self.continued_snapshot.iter())
    }

    /// Return a receipt only for the strict terminal combination already
    /// proven by the existing decoder: RemoteVerified followed by the
    /// authenticated LocalCompleted terminal step (sequence 3), no
    /// continuation/attention/source-removal, and the original snapshot's
    /// zero-attempt local acknowledgement. Any unfinished/ambiguous state or
    /// non-one-to-one membership is refused.
    #[cfg(windows)]
    pub(super) fn verified_upload_receipt(&self) -> Option<VerifiedUploadReceipt<'_>> {
        if self.progress.remote != NamespacePhase::Verified
            || self.progress.sequence != 3
            || self.progress.attention.is_some()
            || !self.progress.local_completed
            || self.progress.continued
            || !self.progress.recorded_complete
            || self.progress.source_removal.is_some()
            || !self.remote_present
            || self.continued_snapshot.is_some()
            || self.snapshot_state
                != (StreamedAttemptState::LocallyAcknowledged {
                    attempt_id: 0,
                    attempts: 0,
                })
            || self.snapshot.scope() != &self.scope
            || self.snapshot.generation() != self.generation
        {
            return None;
        }
        Some(VerifiedUploadReceipt(self))
    }
    pub(super) fn projection_bytes(&self) -> usize {
        std::mem::size_of::<Self>()
            + self.id.len()
            + self.parent_remote_id.len()
            + self.name.len()
            + self.relative_path.len()
            + self.scope.profile_id.len()
            + self.scope.server_origin.len()
            + self.scope.account_subject.len()
            + self.scope.space_id.len()
            + self.scope.root_resource_id.len()
            + self.snapshot.record_id().len()
            + self.snapshot_binding_bytes
    }
    /// `exemptible_snapshot_state` for this record's own progress.
    #[cfg(windows)]
    pub(super) fn exemptible_state(&self, state: StreamedAttemptState) -> bool {
        exemptible_snapshot_state(state, self.progress, self.remote_present)
    }
    #[cfg(windows)]
    pub(super) fn exemption_for(
        &self,
        candidate: &EditJournalScope,
        target: Option<&crate::fresh_create_target::FreshCreateTarget>,
    ) -> Option<StreamedRecordKey> {
        let different = self.scope.space_id != candidate.space_id
            && self.scope.root_resource_id != candidate.root_resource_id;
        let same = self.scope.space_id == candidate.space_id
            && self.scope.root_resource_id == candidate.root_resource_id;
        if (!different && !(same && target.is_some()))
            || !Self::isolated_progress(self.progress, self.remote_present)
            || !exemptible_snapshot_state(self.snapshot_state, self.progress, self.remote_present)
        {
            return None;
        }
        (different
            || (same
                && target.is_some_and(|target| {
                    target.definitely_disjoint_from_file(
                        &self.parent_remote_id,
                        &self.name,
                        &self.relative_path,
                    )
                })))
        .then(|| self.snapshot.clone())
    }
}

/// Snapshot states a pending fresh-create record may have and still be
/// exempt for a DEFINITELY DISJOINT target: never attempted, or exactly the
/// create-acknowledgement intermediate (`VerifiedApplied` with zero snapshot
/// ledger PUTs, written by `acknowledge_create` before its LocallyAcknowledged
/// step) and only for a RemoteVerified / sequence 2 / remote-present /
/// no-attention / not-completed file record. Every other state still blocks.
#[cfg(windows)]
pub(super) fn exemptible_snapshot_state(
    state: StreamedAttemptState,
    progress: NamespaceProgressSnapshot,
    remote_present: bool,
) -> bool {
    state == StreamedAttemptState::NotAttempted
        || (state
            == (StreamedAttemptState::VerifiedApplied {
                attempt_id: 0,
                attempts: 0,
            })
            && progress.remote == NamespacePhase::Verified
            && progress.sequence == 2
            && progress.attention.is_none()
            && remote_present
            && !progress.local_completed
            && !progress.continued
            && !progress.recorded_complete
            && progress.source_removal.is_none())
}

/// Complete local byte authentication only. This is not server/native evidence.
pub struct VerifiedFileJoin {
    record: StoredFileJoin,
    snapshot: VerifiedPinnedSnapshot,
    #[cfg(windows)]
    remote_report: Option<crate::namespace_intent::NamespaceDestinationReport>,
}
impl VerifiedFileJoin {
    #[cfg(windows)]
    pub(crate) fn matches_snapshot_key(&self, key: &StreamedRecordKey) -> Result<bool, StoreError> {
        Ok(StreamedRecordKey::from_manifest(self.manifest())? == *key)
    }

    /// Protected historical metadata only, never replay/native authority.
    #[cfg(windows)]
    pub(crate) fn remote_report(
        &self,
    ) -> Option<&crate::namespace_intent::NamespaceDestinationReport> {
        self.remote_report.as_ref()
    }
    pub fn record(&self) -> &StoredFileJoin {
        &self.record
    }
    pub fn manifest(&self) -> &SnapshotManifest {
        self.snapshot.manifest()
    }
    pub fn verify_pin(&self) -> Result<(), StoreError> {
        self.snapshot.verify_pin()
    }
    pub fn into_reader(
        self,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<impl Read + Send, StoreError> {
        self.snapshot.into_reader(cancelled)
    }
}
/// Fresh publication retains a verified body pin, but grants no upload/native
/// authority and cannot be reconstructed from a serialized header.
pub struct PublishedFileJoin {
    verified: VerifiedFileJoin,
    /// Dispatch lock created in the same transaction as the intent. It marks
    /// no earlier claim; `claimed` keeps the fresh handoff single use.
    #[cfg(windows)]
    fresh_lock: Option<Identity>,
    #[cfg(windows)]
    claimed: std::sync::atomic::AtomicBool,
}
impl PublishedFileJoin {
    pub fn record(&self) -> &StoredFileJoin {
        self.verified.record()
    }
    pub fn into_verified(self) -> VerifiedFileJoin {
        self.verified
    }
}
pub struct FileCreateStore {
    base: Arc<SnapshotStore>,
}

#[cfg(windows)]
pub(crate) struct SqliteInspectedFileJoins {
    by_scope: std::collections::HashMap<String, Vec<StoredFileJoin>>,
}

#[cfg(windows)]
impl SqliteInspectedFileJoins {
    pub(crate) fn take_scope(
        &mut self,
        store: &SnapshotStore,
    ) -> Result<Vec<StoredFileJoin>, StoreError> {
        let records = self.by_scope.remove(&store.key).unwrap_or_default();
        if records.iter().any(|record| record.key.scope != store.scope) {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(records)
    }
}

impl FileCreateStore {
    /// Existing-only authenticated join scopes, including scopes whose
    /// referenced snapshot catalog must still be checked by the caller.
    #[cfg(windows)]
    pub(crate) fn discover_state_scopes_bounded(
        state: Arc<crate::recovery_state::RecoveryStateRoot>,
        protector: Arc<dyn EditRecordProtector>,
        policy: StorePolicy,
        budget: &mut DiscoveryBudget,
    ) -> Result<Vec<EditJournalScope>, StoreError> {
        budget.within_policy(policy, |budget| {
            policy.validate()?;
            let Some(root) = windows::existing_root(Arc::clone(&state), V2_STORE_ROOT)? else {
                return Ok(Vec::new());
            };
            root.verify()?;
            let names = root.entries(budget.remaining_entries())?;
            budget.entries(names.len())?;
            validate_root_catalog_scope_union(&*root, &*protector, &names, budget)?;
            let scopes = if names.iter().any(|name| name == ROOT) {
                let joins = root.child(ROOT, false)?;
                let scopes = catalogs(&*joins, &*protector, budget)?
                    .into_iter()
                    .map(|(_, scope)| scope)
                    .collect();
                joins.verify()?;
                scopes
            } else {
                Vec::new()
            };
            root.verify()?;
            state.verify_path().map_err(io_error)?;
            Ok(scopes)
        })
    }

    /// Reuse the exact admitted snapshot-store Arc. No default state/DPAPI open.
    pub fn new(base: Arc<SnapshotStore>) -> Result<Arc<Self>, StoreError> {
        base.root.verify()?;
        base.policy.validate()?;
        Ok(Arc::new(Self { base }))
    }
    /// Existing local storage context, not native/remote admission.
    pub fn snapshot_store(&self) -> &Arc<SnapshotStore> {
        &self.base
    }
    pub fn scope(&self) -> &EditJournalScope {
        &self.base.scope
    }
    fn reserve(&self, bytes: u64, entries: usize) -> Result<Box<dyn PinnedRead>, StoreError> {
        let lease = self.base.acquire_lock()?;
        self.check_capacity_while_locked(bytes, entries)?;
        Ok(lease)
    }
    fn check_capacity_while_locked(&self, bytes: u64, entries: usize) -> Result<(), StoreError> {
        let usage = self.base.inventory()?;
        if usage
            .bytes
            .checked_add(bytes)
            .is_none_or(|n| n > self.base.policy.max_state_bytes)
        {
            return Err(StoreError::Quota);
        }
        if usage
            .entries
            .checked_add(entries)
            .is_none_or(|n| n > self.base.policy.max_entries)
        {
            return Err(StoreError::ScanLimit);
        }
        Ok(())
    }
    fn directory(&self, create: bool) -> Result<Arc<dyn Directory>, StoreError> {
        if create {
            self.base.validate_requested_catalog_scope()?;
        }
        let names = self.base.root.entries(self.base.policy.max_entries)?;
        let root = self
            .base
            .root
            .child(ROOT, create && !names.contains(&ROOT.to_owned()))?;
        let names = root.entries(self.base.policy.max_entries)?;
        let catalog = format!("{}.scope", self.base.key);
        if !names.contains(&catalog) {
            if !create || names.contains(&self.base.key) {
                return Err(StoreError::IncompleteEvidence);
            }
            let sealed = self
                .base
                .seal_metadata(&catalog_aad(&self.base.key), &self.base.scope)?;
            persist_metadata(&*root, &catalog, &sealed)?;
            root.child(&self.base.key, true)?;
        }
        let scope = read_catalog(
            &*root,
            &*self.base.protector,
            &self.base.key,
            &mut Budget::new(self.base.policy),
        )?;
        if scope != self.base.scope {
            return Err(StoreError::CorruptEvidence);
        }
        root.child(&self.base.key, false)
    }
    pub fn publish_fresh(
        self: &Arc<Self>,
        draft: NamespaceIntent,
        committed: CommittedSnapshot,
        path: CapturedCreatePath,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<PublishedFileJoin, StoreError> {
        self.publish_fresh_inner(draft, &committed, path, cancelled, None)
    }

    #[cfg(windows)]
    pub(crate) fn publish_fresh_retained(
        self: &Arc<Self>,
        draft: NamespaceIntent,
        committed: RetainedCommittedSnapshot,
        path: CapturedCreatePath,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<PublishedFileJoin, StoreError> {
        self.publish_fresh_inner(
            draft,
            &committed.committed,
            path,
            cancelled,
            Some(&*committed.lease),
        )
    }

    fn publish_fresh_inner(
        self: &Arc<Self>,
        mut draft: NamespaceIntent,
        committed: &CommittedSnapshot,
        path: CapturedCreatePath,
        cancelled: &mut dyn FnMut() -> bool,
        retained_quota: Option<&dyn PinnedRead>,
    ) -> Result<PublishedFileJoin, StoreError> {
        // Metadata equality cannot prove same-root capture provenance.
        if !Arc::ptr_eq(&committed.store, &self.base) {
            return Err(StoreError::Invalid);
        }
        let manifest = committed.manifest();
        let key = StreamedRecordKey::from_manifest(manifest)?;
        let joined = FileJoin {
            version: 1,
            intent: draft.clone(),
            snapshot: SnapshotReference {
                id: manifest.binding().record_id.clone(),
                generation: manifest.binding().generation,
                space_relative_path: path.space_relative_path.clone(),
                manifest_commitment: *key.commitment_sha256(),
                container_len: manifest.container_len(),
                container_sha256: *manifest.container_sha256(),
                content_sha256: *manifest.content_sha256(),
            },
        };
        validate_join(&joined, &self.base.scope, manifest)?;
        let mut local = destination(&draft)?.parent.local_components.clone();
        local.push(destination(&draft)?.name.clone());
        path.validate()?;
        if path.local_components != local {
            return Err(StoreError::Invalid);
        }
        // The commit already decoded this exact ciphertext in this process.
        // The ordinary path rechecks it before acquiring quota.
        let snapshot = self.base.open_committed(committed, cancelled)?;
        if StreamedRecordKey::from_manifest(snapshot.manifest())? != key {
            return Err(StoreError::CorruptEvidence);
        }
        if cancelled() {
            return Err(StoreError::Snapshot(SnapshotError::Cancelled));
        }
        let acquired_quota;
        let quota = if let Some(quota) = retained_quota {
            quota.verify()?;
            self.check_capacity_while_locked((META_LIMIT as u64) * 4, 7)?;
            quota
        } else {
            acquired_quota = self.reserve((META_LIMIT as u64) * 4, 7)?;
            &*acquired_quota
        };
        let desired = destination(&draft)?;
        match self.base.root.file_create_duplicate(
            &desired.parent.scope,
            &joined.snapshot.manifest_commitment,
            desired.local_file,
            desired.parent.local_file,
            &desired.name,
        )? {
            Some(true) => return Err(StoreError::Invalid),
            Some(false) => {}
            None => {
                let prior = self.discover_all_while_locked(quota)?;
                for record in prior {
                    let old = destination(record.intent())?;
                    if record.joined.snapshot.manifest_commitment
                        == joined.snapshot.manifest_commitment
                        || (account_root(&old.parent.scope, &desired.parent.scope)
                            && (old.local_file == desired.local_file
                                || (old.parent.local_file == desired.parent.local_file
                                    && old.name == desired.name)))
                    {
                        return Err(StoreError::Invalid);
                    }
                }
            }
        }
        snapshot.verify_pin()?;
        if cancelled() {
            return Err(StoreError::Snapshot(SnapshotError::Cancelled));
        }
        let directory = self.directory(true)?;
        let mut random = [0; 16];
        getrandom::fill(&mut random).map_err(|_| StoreError::Io)?;
        draft.record_id = hex(&random);
        let joined = FileJoin {
            intent: draft,
            ..joined
        };
        let plain = Zeroizing::new(serde_json::to_vec(&joined).map_err(|_| StoreError::Invalid)?);
        let digest = hex(&join_hash(&plain));
        let key = FileCreateKey {
            scope: self.base.scope.clone(),
            id: joined.intent.record_id.clone(),
            generation: joined.intent.record_generation,
            digest,
        };
        let sealed = self.seal(&key, 0, &[0; 32], &plain)?;
        let bytes = serde_json::to_vec(&Envelope {
            generation: key.generation,
            digest: key.digest.clone(),
            sealed,
        })
        .map_err(|_| StoreError::Invalid)?;
        if bytes.len() > META_LIMIT {
            return Err(StoreError::Quota);
        }
        let intent_name = format!("{}.intent", key.id);
        let lock_name = format!("{}.dispatch.lock", key.id);
        let published = directory
            .persist_group_atomic(&MemberGroup {
                body: None,
                members: &[
                    NewMember::Metadata {
                        name: &intent_name,
                        sealed: &bytes,
                    },
                    NewMember::Lock { name: &lock_name },
                ],
            })
            .map_err(|_| StoreError::PublicationUncertain)?;
        if published.is_none() {
            persist_metadata(&*directory, &intent_name, &bytes)
                .map_err(|_| StoreError::PublicationUncertain)?;
        }
        let loaded = self.load(
            &*directory,
            &key.id,
            &self.base.scope,
            &mut Budget::new(self.base.policy),
        )?;
        if loaded.record.key != key {
            return Err(StoreError::PublicationUncertain);
        }
        snapshot.verify_pin()?;
        if cancelled() {
            return Err(StoreError::Snapshot(SnapshotError::Cancelled));
        }
        Ok(PublishedFileJoin {
            verified: VerifiedFileJoin {
                record: loaded.record,
                snapshot,
                #[cfg(windows)]
                remote_report: loaded.remote,
            },
            #[cfg(windows)]
            fresh_lock: published
                .map(|members| {
                    members
                        .get(1)
                        .copied()
                        .ok_or(StoreError::PublicationUncertain)
                })
                .transpose()?,
            #[cfg(windows)]
            claimed: std::sync::atomic::AtomicBool::new(false),
        })
    }
    /// Authenticated metadata/reference discovery; no body bytes read.
    pub fn discover(&self) -> Result<Vec<StoredFileJoin>, StoreError> {
        self.discover_bounded(&mut Budget::new(self.base.policy))
    }
    /// Share the caller's remaining allowance with snapshot and join discovery.
    /// References retain the same authentication and existing-body checks.
    pub(crate) fn discover_bounded(
        &self,
        budget: &mut DiscoveryBudget,
    ) -> Result<Vec<StoredFileJoin>, StoreError> {
        budget.within_policy(self.base.policy, |budget| {
            Ok(self
                .discover_all_bounded(budget)?
                .into_iter()
                .filter(|r| r.key.scope == self.base.scope)
                .collect())
        })
    }
    /// Existing-only discovery under this exact root's persistent quota lease.
    /// Startup metadata readers may reuse scope listings only while retaining
    /// this lease. Callers outside an existing quota lease keep their independent discovery.
    #[cfg(windows)]
    pub(crate) fn discover_existing_locked_bounded(
        &self,
        budget: &mut DiscoveryBudget,
    ) -> Result<Vec<StoredFileJoin>, StoreError> {
        self.base.root.verify()?;
        // Do not use acquire_lock: missing historical evidence must not create
        // a replacement quota file, catalog, directory or writer context.
        let mut quota = self.base.root.open_quota_lock()?;
        if quota.len()? != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        quota.lock_exclusive()?;
        let mut records = self.discover_existing_with_quota_bounded(budget, &*quota)?;
        records.retain(|record| record.key.scope == self.base.scope);
        Ok(records)
    }

    /// Authenticate all joins once under the caller's retained SQLite inspection lease.
    #[cfg(windows)]
    pub(crate) fn discover_existing_with_sqlite_inspection_bounded(
        &self,
        budget: &mut DiscoveryBudget,
        inspection: &sqlite_recovery_runtime::SqliteRecoveryInspection<'_>,
    ) -> Result<SqliteInspectedFileJoins, StoreError> {
        if !self.base.root.has_atomic_capture_admission() {
            return Err(StoreError::IncompleteEvidence);
        }
        let records = self.discover_existing_with_quota_bounded(budget, inspection.quota())?;
        let mut by_scope = std::collections::HashMap::<_, Vec<_>>::new();
        for record in records {
            by_scope
                .entry(scope_key(&record.key.scope)?)
                .or_default()
                .push(record);
        }
        Ok(SqliteInspectedFileJoins { by_scope })
    }

    #[cfg(windows)]
    pub(crate) fn inspect_verified_originals(
        &self,
        inspection: &sqlite_recovery_runtime::SqliteRecoveryInspection<'_>,
        case_folder: &str,
        stopped: &mut dyn FnMut() -> bool,
    ) -> Result<Vec<VerifiedOriginalCreate>, StoreError> {
        if !crate::opencloud::valid_windows_component(case_folder) {
            return Err(StoreError::Invalid);
        }
        let mut rows = Vec::new();
        let mut selectors = std::collections::HashSet::new();
        let mut response_bytes = 0usize;
        self.inspect_originals_in_scope(
            inspection,
            stopped,
            |record| {
                Ok(record
                    .joined
                    .snapshot
                    .space_relative_path
                    .split_once('/')
                    .is_some_and(|(folder, _)| folder == case_folder))
            },
            |record, report| {
                if rows.len() == 100 {
                    return Err(StoreError::ScanLimit);
                }
                if !selectors.insert((record.snapshot_id().to_owned(), record.key.generation)) {
                    return Err(StoreError::CorruptEvidence);
                }
                let row = VerifiedOriginalCreate {
                    record_id: record.snapshot_id().to_owned(),
                    generation: record.key.generation,
                    relative_path: record.joined.snapshot.space_relative_path,
                    bytes: report.remote.byte_len,
                };
                let bytes = serde_json::to_vec(&row)
                    .map_err(|_| StoreError::Invalid)?
                    .len();
                response_bytes = response_bytes
                    .checked_add(bytes + 1)
                    .ok_or(StoreError::ScanLimit)?;
                if response_bytes > 512 * 1024 {
                    return Err(StoreError::ScanLimit);
                }
                rows.push(row);
                Ok(())
            },
        )?;
        rows.sort_unstable_by(|left, right| {
            (&left.relative_path, &left.record_id, left.generation).cmp(&(
                &right.relative_path,
                &right.record_id,
                right.generation,
            ))
        });
        Ok(rows)
    }

    #[cfg(windows)]
    pub(crate) fn inspect_verified_original(
        &self,
        inspection: &sqlite_recovery_runtime::SqliteRecoveryInspection<'_>,
        snapshot_id: &str,
        generation: u64,
        stopped: &mut dyn FnMut() -> bool,
    ) -> Result<StoredFileJoin, StoreError> {
        if !valid_id(snapshot_id) || generation == 0 {
            return Err(StoreError::Invalid);
        }
        let mut selected = None;
        let mut seen = false;
        self.inspect_originals_in_scope(
            inspection,
            stopped,
            |record| {
                if record.snapshot_id() != snapshot_id || record.key.generation != generation {
                    return Ok(false);
                }
                if seen {
                    return Err(StoreError::CorruptEvidence);
                }
                seen = true;
                Ok(true)
            },
            |record, _| {
                selected = Some(record);
                Ok(())
            },
        )?;
        selected.ok_or(StoreError::IncompleteEvidence)
    }

    #[cfg(windows)]
    fn inspect_originals_in_scope(
        &self,
        inspection: &sqlite_recovery_runtime::SqliteRecoveryInspection<'_>,
        stopped: &mut dyn FnMut() -> bool,
        mut select: impl FnMut(&StoredFileJoin) -> Result<bool, StoreError>,
        mut visit: impl FnMut(
            StoredFileJoin,
            crate::namespace_intent::NamespaceDestinationReport,
        ) -> Result<(), StoreError>,
    ) -> Result<(), StoreError> {
        let base = &self.base;
        if !base.root.has_atomic_capture_admission() {
            return Err(StoreError::IncompleteEvidence);
        }
        let check_current = |stopped: &mut dyn FnMut() -> bool| {
            if stopped() {
                return Err(StoreError::Snapshot(SnapshotError::Cancelled));
            }
            inspection.quota().verify()?;
            base.root.verify()
        };
        check_current(stopped)?;
        let policy = base
            .policy
            .retained_history(base.policy.max_state_bytes, base.policy.max_entries);
        let mut budget = Budget::new(policy);
        let root = base.root.child(ROOT, false)?;
        if read_catalog(&*root, &*base.protector, &base.key, &mut budget)? != base.scope {
            return Err(StoreError::CorruptEvidence);
        }
        let directory = root.child(&base.key, false)?;
        let names = directory.entries(budget.remaining_entries())?;
        check_current(stopped)?;
        budget.entries(names.len())?;
        let groups = group_record_names_checked(&*directory, &names, false)?;
        if groups.len() > MAX_RECORDS {
            return Err(StoreError::ScanLimit);
        }
        for (id, names) in groups {
            if stopped() {
                return Err(StoreError::Snapshot(SnapshotError::Cancelled));
            }
            // A verified original has exactly these visible members. The
            // decoder still authenticates both events, order and transitions.
            if names.len() != 4
                || !names.iter().any(|name| name.ends_with(".dispatch.lock"))
                || !names
                    .iter()
                    .any(|name| name.ends_with(".event.00000000000000000001"))
                || !names
                    .iter()
                    .any(|name| name.ends_with(".event.00000000000000000002"))
            {
                continue;
            }
            let lock = directory.open(&format!("{id}.dispatch.lock"))?;
            if lock.len()? != 0 {
                return Err(StoreError::CorruptEvidence);
            }
            lock.verify()?;
            let loaded =
                self.load_names_checked(&*directory, id, &base.scope, &names, &mut budget, false)?;
            if !select(&loaded.record)? {
                continue;
            }
            let report = match loaded.historical_original_report() {
                Ok(report) => report.clone(),
                Err(StoreError::Invalid) => continue,
                Err(error) => return Err(error),
            };
            let (manifest, snapshot_directory) =
                self.reference_manifest_metadata(&loaded.record.joined, &base.scope, &mut budget)?;
            let body = snapshot_directory.open(&format!("{}.body", loaded.record.snapshot_id()))?;
            if body.len()? != manifest.container_len() {
                return Err(StoreError::IncompleteEvidence);
            }
            body.verify()?;
            let key = StreamedRecordKey::from_manifest(&manifest)?;
            match base.check_historical_create_history(&*snapshot_directory, &key, &mut budget) {
                Ok(()) => (),
                Err(StoreError::Invalid) => continue,
                Err(error) => return Err(error),
            }
            visit(loaded.record, report)?;
        }
        directory.verify()?;
        root.verify()?;
        check_current(stopped)
    }

    #[cfg(windows)]
    fn discover_existing_with_quota_bounded(
        &self,
        budget: &mut DiscoveryBudget,
        quota: &dyn PinnedRead,
    ) -> Result<Vec<StoredFileJoin>, StoreError> {
        quota.verify()?;
        self.base.root.verify()?;
        let result = budget.within_policy(self.base.policy, |budget| {
            self.discover_all_bounded_with_history(budget, Some(quota))
        });
        quota.verify()?;
        self.base.root.verify()?;
        result
    }
    fn discover_all_while_locked(
        &self,
        quota: &dyn PinnedRead,
    ) -> Result<Vec<StoredFileJoin>, StoreError> {
        self.discover_all_bounded_with_history(&mut Budget::new(self.base.policy), Some(quota))
    }
    fn discover_all_bounded(
        &self,
        budget: &mut DiscoveryBudget,
    ) -> Result<Vec<StoredFileJoin>, StoreError> {
        self.discover_all_bounded_with_history(budget, None)
    }
    fn discover_all_bounded_with_history(
        &self,
        budget: &mut DiscoveryBudget,
        quota: Option<&dyn PinnedRead>,
    ) -> Result<Vec<StoredFileJoin>, StoreError> {
        let names = self.base.root.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        self.base.validate_root_catalogs(&names, budget)?;
        if !names.contains(&ROOT.to_owned()) {
            return Ok(Vec::new());
        }
        let root = self.base.root.child(ROOT, false)?;
        let catalogs = catalogs(&*root, &*self.base.protector, budget)?;
        let mut result = Vec::new();
        for (key, scope) in catalogs {
            let directory = root.child(&key, false)?;
            let names = directory.entries(budget.remaining_entries())?;
            budget.entries(names.len())?;
            let members = group_record_names(&*directory, &names)?;
            if result.len() + members.len() > MAX_RECORDS {
                return Err(StoreError::ScanLimit);
            }
            if let Some(quota) = quota {
                quota.verify()?;
                // Catalogs authenticated this actual scope before filtering.
                // Keep its decoder/view local to the retained original-root
                // lease; foreign joins retain all reference/body validations.
                let decoder = FileCreateStore {
                    base: SnapshotStore::from_directory(
                        Arc::clone(&self.base.root),
                        scope.clone(),
                        Arc::clone(&self.base.protector),
                        self.base.policy,
                    )?,
                };
                let history = decoder.base.namespace_snapshot_histories();
                for (id, names) in members {
                    result.push(
                        decoder
                            .load_names_with_history(
                                &*directory,
                                id,
                                &scope,
                                &names,
                                budget,
                                true,
                                Some(&history),
                            )?
                            .record,
                    );
                }
                directory.verify()?;
                quota.verify()?;
            } else {
                for (id, names) in members {
                    result.push(
                        self.load_names(&*directory, id, &scope, &names, budget)?
                            .record,
                    );
                }
            }
        }
        Ok(result)
    }
    pub fn open_joined(
        &self,
        key: &FileCreateKey,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<VerifiedFileJoin, StoreError> {
        if key.scope != self.base.scope {
            return Err(StoreError::Invalid);
        }
        let directory = self.directory(false)?;
        let loaded = self.load(
            &*directory,
            &key.id,
            &key.scope,
            &mut Budget::new(self.base.policy),
        )?;
        if loaded.record.key != *key {
            return Err(StoreError::CorruptEvidence);
        }
        let snapshot_key = self.reference_manifest(
            &loaded.record.joined,
            &key.scope,
            &mut Budget::new(self.base.policy),
        )?;
        let snapshot = self
            .base
            .open_verified_key(&StreamedRecordKey::from_manifest(&snapshot_key)?, cancelled)?;
        Ok(VerifiedFileJoin {
            record: loaded.record,
            snapshot,
            #[cfg(windows)]
            remote_report: loaded.remote,
        })
    }
    pub fn acquire_dispatch(
        self: &Arc<Self>,
        key: &FileCreateKey,
    ) -> Result<FileCreateLease, StoreError> {
        if key.scope != self.base.scope {
            return Err(StoreError::Invalid);
        }
        let directory = self.directory(false)?;
        let quota = self.reserve(0, 1)?;
        let checked = self.load(
            &*directory,
            &key.id,
            &key.scope,
            &mut Budget::new(self.base.policy),
        )?;
        if checked.record.key != *key {
            return Err(StoreError::CorruptEvidence);
        }
        self.finish_dispatch(key, directory, quota)
    }
    fn finish_dispatch(
        self: &Arc<Self>,
        key: &FileCreateKey,
        directory: Arc<dyn Directory>,
        quota: Box<dyn PinnedRead>,
    ) -> Result<FileCreateLease, StoreError> {
        let name = format!("{}.dispatch.lock", key.id);
        let lock = match directory.open(&name) {
            Ok(lock) => lock,
            Err(_) => {
                if let Ok((file, _)) = directory.create(&name) {
                    file.sync()?;
                    drop(file);
                }
                directory.open(&name)?
            }
        };
        drop(quota); // Never acquire a record lock under quota.lock.
        self.lock_dispatch(key, directory, lock)
    }

    fn lock_dispatch(
        self: &Arc<Self>,
        key: &FileCreateKey,
        directory: Arc<dyn Directory>,
        mut lock: Box<dyn PinnedRead>,
    ) -> Result<FileCreateLease, StoreError> {
        if lock.len()? != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        lock.lock_exclusive()?;
        lock.verify()?;
        let loaded = self.load(
            &*directory,
            &key.id,
            &key.scope,
            &mut Budget::new(self.base.policy),
        )?;
        if loaded.record.key != *key {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(FileCreateLease {
            store: Arc::clone(self),
            directory,
            _lock: lock,
            loaded,
            submitted_here: false,
            poisoned: false,
            #[cfg(windows)]
            fresh_step: None,
        })
    }
    /// A grouped publication already paid for its dispatch lock. Take that
    /// exact lock without allocating anything or queuing behind snapshot
    /// writers. Submitted still needs fresh quota and a durable readback.
    #[cfg(windows)]
    pub(crate) fn acquire_dispatch_fresh(
        self: &Arc<Self>,
        published: &PublishedFileJoin,
    ) -> Result<FileCreateLease, StoreError> {
        let key = published.record().key();
        if key.scope != self.base.scope {
            return Err(StoreError::Invalid);
        }
        published.verified.verify_pin()?;
        let directory = self.directory(false)?;
        let mut lease = if let Some(identity) = published.fresh_lock {
            let lock_name = format!("{}.dispatch.lock", key.id);
            let lock = directory.open(&lock_name)?;
            if lock.identity() != identity {
                return Err(StoreError::IncompleteEvidence);
            }
            // The scope-wide load runs under the record lock. Recheck the
            // complete indexed membership there too, including the absence
            // of events. Never create a replacement for a missing lock.
            let lease = self.lock_dispatch(key, directory, lock)?;
            let names = lease
                .directory
                .selected_record_entries(&key.id, self.base.policy.max_entries)?
                .ok_or(StoreError::IncompleteEvidence)?;
            if names.len() != 2
                || !names.contains(&format!("{}.intent", key.id))
                || !names.contains(&lock_name)
            {
                return Err(StoreError::IncompleteEvidence);
            }
            lease._lock.verify()?;
            lease
        } else {
            // Loose publication still needs capacity to create its lock.
            let quota = self.reserve(0, 1)?;
            let mut budget = Budget::new(self.base.policy);
            let loaded = if let Some(names) =
                directory.selected_record_entries(&key.id, self.base.policy.max_entries)?
            {
                budget.entries(names.len())?;
                if names.len() != 1 || names[0] != format!("{}.intent", key.id) {
                    return Err(StoreError::IncompleteEvidence);
                }
                self.load_names(&*directory, &key.id, &key.scope, &names, &mut budget)?
            } else {
                self.load(&*directory, &key.id, &key.scope, &mut budget)?
            };
            if loaded.record.key != *key
                || loaded.record.commitment != published.record().commitment
            {
                return Err(StoreError::CorruptEvidence);
            }
            if loaded.checked.snapshot().sequence != 0 {
                return Err(StoreError::IncompleteEvidence);
            }
            directory.verify()?;
            self.base.root.verify()?;
            published.verified.verify_pin()?;
            let snapshot_key = StreamedRecordKey::from_manifest(published.verified.manifest())?;
            if published.record().snapshot_id() != snapshot_key.record_id()
                || self.base.record_key(snapshot_key.record_id())? != snapshot_key
            {
                return Err(StoreError::CorruptEvidence);
            }
            self.finish_dispatch(key, directory, quota)?
        };
        if lease.loaded.record.commitment != published.record().commitment
            || lease.loaded.checked.snapshot().sequence != 0
            || lease.loaded.checked.snapshot().remote != NamespacePhase::Pending
            || lease.loaded.remote.is_some()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        lease.directory.verify()?;
        self.base.root.verify()?;
        published.verified.verify_pin()?;
        let snapshot_key = StreamedRecordKey::from_manifest(published.verified.manifest())?;
        if published.record().snapshot_id() != snapshot_key.record_id()
            || self.base.record_key(snapshot_key.record_id())? != snapshot_key
        {
            return Err(StoreError::CorruptEvidence);
        }
        if published.fresh_lock.is_some()
            && published
                .claimed
                .swap(true, std::sync::atomic::Ordering::AcqRel)
        {
            return Err(StoreError::IncompleteEvidence);
        }
        lease.fresh_step = Some(crate::owner_step::current_step());
        Ok(lease)
    }
    /// Take custody of one existing verified join without creating a dispatch
    /// lock or granting the fresh-create transition.
    #[cfg(windows)]
    pub(crate) fn acquire_historical_original(
        self: &Arc<Self>,
        key: &FileCreateKey,
    ) -> Result<HistoricalFileCreateLease, StoreError> {
        if key.scope != self.base.scope {
            return Err(StoreError::Invalid);
        }
        let directory = self.directory(false)?;
        let mut lock = directory.open(&format!("{}.dispatch.lock", key.id))?;
        if lock.len()? != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        lock.lock_exclusive()?;
        lock.verify()?;
        let loaded = self.load(
            &*directory,
            &key.id,
            &key.scope,
            &mut Budget::new(self.base.policy),
        )?;
        if loaded.record.key != *key {
            return Err(StoreError::CorruptEvidence);
        }
        let lease = FileCreateLease {
            store: Arc::clone(self),
            directory,
            _lock: lock,
            loaded,
            submitted_here: false,
            poisoned: false,
            #[cfg(windows)]
            fresh_step: None,
        };
        lease.historical_original_report()?;
        lease.historical_original_snapshot_key()?;
        Ok(HistoricalFileCreateLease(lease))
    }
    fn reference_manifest(
        &self,
        joined: &FileJoin,
        scope: &EditJournalScope,
        budget: &mut Budget,
    ) -> Result<SnapshotManifest, StoreError> {
        let (manifest, directory) = self.reference_manifest_metadata(joined, scope, budget)?;
        Self::verify_reference_body(joined, &manifest, &*directory)?;
        Ok(manifest)
    }

    fn verify_reference_body(
        joined: &FileJoin,
        manifest: &SnapshotManifest,
        directory: &dyn Directory,
    ) -> Result<(), StoreError> {
        let body = directory.open(&format!("{}.body", joined.snapshot.id))?;
        if body.len()? != manifest.container_len() {
            return Err(StoreError::IncompleteEvidence);
        }
        body.verify()
    }

    #[cfg(windows)]
    fn historical_original_snapshot_key(
        &self,
        record: &StoredFileJoin,
        budget: &mut Budget,
    ) -> Result<StreamedRecordKey, StoreError> {
        let base = &self.base;
        let (manifest, directory) =
            self.reference_manifest_metadata(&record.joined, &base.scope, budget)?;
        let key = StreamedRecordKey::from_manifest(&manifest)?;
        base.check_historical_create_history(&*directory, &key, budget)?;
        Ok(key)
    }
    // Same authenticated join/reservation/manifest checks without touching body
    // handles. Only the existing-lock history reader uses this distinction.
    fn reference_manifest_metadata(
        &self,
        joined: &FileJoin,
        scope: &EditJournalScope,
        budget: &mut Budget,
    ) -> Result<(SnapshotManifest, Arc<dyn Directory>), StoreError> {
        let scope_key = scope_key(scope)?;
        if self.base.authenticate_scope(&scope_key, budget)? != *scope {
            return Err(StoreError::CorruptEvidence);
        }
        let directory = self.base.root.child(&scope_key, false)?;
        let reference = &joined.snapshot;
        if joined.version != 1 || !valid_id(&reference.id) || reference.generation == 0 {
            return Err(StoreError::CorruptEvidence);
        }
        let manifest =
            self.base
                .authenticated_manifest(&*directory, &reference.id, scope, budget)?;
        validate_join(joined, scope, &manifest).map_err(|_| StoreError::CorruptEvidence)?;
        Ok((manifest, directory))
    }
    fn load(
        &self,
        directory: &dyn Directory,
        id: &str,
        scope: &EditJournalScope,
        budget: &mut Budget,
    ) -> Result<Loaded, StoreError> {
        #[cfg(windows)]
        if let Some(listing) = directory.scoped_file_join_entries(id, budget.remaining_entries())? {
            budget.entries(listing.visible_entries)?;
            return self.load_names(directory, id, scope, &listing.names, budget);
        }
        let names = directory.file_join_entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        self.load_names(directory, id, scope, &names, budget)
    }

    fn load_for_append(
        &self,
        directory: &dyn Directory,
        key: &FileCreateKey,
        settling: bool,
    ) -> Result<Loaded, StoreError> {
        let mut budget = Budget::new(self.base.policy);
        if !settling {
            return self.load(directory, &key.id, &key.scope, &mut budget);
        }
        // The typed backend must provide complete indexed membership. The
        // join has one intent, one dispatch lock, and a bounded event chain.
        let limit = budget.remaining_entries().min(MAX_FILE_EVENTS as usize + 2);
        let names = directory
            .selected_record_entries(&key.id, limit)?
            .ok_or(StoreError::IncompleteEvidence)?;
        if names.len() > limit {
            return Err(StoreError::ScanLimit);
        }
        budget.entries(names.len())?;
        let (mut saw_intent, mut saw_lock) = (false, false);
        for name in &names {
            let (record, suffix) = record_name(name)?;
            if record != key.id.as_str() {
                return Err(StoreError::CorruptEvidence);
            }
            saw_intent |= suffix == "intent";
            saw_lock |= suffix == "dispatch.lock";
        }
        if !(saw_intent && saw_lock) {
            return Err(StoreError::IncompleteEvidence);
        }
        self.load_names(directory, &key.id, &key.scope, &names, &mut budget)
    }
    fn load_names(
        &self,
        directory: &dyn Directory,
        id: &str,
        scope: &EditJournalScope,
        names: &[String],
        budget: &mut Budget,
    ) -> Result<Loaded, StoreError> {
        self.load_names_checked(directory, id, scope, names, budget, true)
    }
    fn load_names_checked(
        &self,
        directory: &dyn Directory,
        id: &str,
        scope: &EditJournalScope,
        names: &[String],
        budget: &mut Budget,
        require_body: bool,
    ) -> Result<Loaded, StoreError> {
        self.load_names_with_history(directory, id, scope, names, budget, require_body, None)
    }
    #[allow(clippy::too_many_arguments)]
    fn load_names_with_history(
        &self,
        directory: &dyn Directory,
        id: &str,
        scope: &EditJournalScope,
        names: &[String],
        budget: &mut Budget,
        require_body: bool,
        history: Option<&super::events::NamespaceSnapshotHistories<'_>>,
    ) -> Result<Loaded, StoreError> {
        let mode = if require_body {
            JoinRead::Body
        } else {
            JoinRead::Metadata
        };
        self.load_join_evidence(directory, id, scope, names, budget, mode, history)
            .map(|(loaded, _)| loaded)
    }

    #[allow(clippy::too_many_arguments)]
    fn load_join_evidence(
        &self,
        directory: &dyn Directory,
        id: &str,
        scope: &EditJournalScope,
        names: &[String],
        budget: &mut Budget,
        mode: JoinRead,
        history: Option<&super::events::NamespaceSnapshotHistories<'_>>,
    ) -> Result<(Loaded, Option<(SnapshotManifest, StreamedAttemptState)>), StoreError> {
        if !valid_id(id) {
            return Err(StoreError::Invalid);
        }
        let bytes = read_metadata(directory, &format!("{id}.intent"), budget)?;
        let (key, joined, mut commitment) = self.decode_intent(id, scope, &bytes)?;
        let reference: Option<(SnapshotManifest, Arc<dyn Directory>)> = match mode {
            JoinRead::Body => {
                self.reference_manifest(&joined, scope, budget)?;
                None
            }
            JoinRead::Metadata => {
                self.reference_manifest_metadata(&joined, scope, budget)?;
                None
            }
            #[cfg(windows)]
            JoinRead::Refold { check_body } => {
                let (manifest, original) =
                    self.reference_manifest_metadata(&joined, scope, budget)?;
                if check_body {
                    Self::verify_reference_body(&joined, &manifest, &*original)?;
                }
                Some((manifest, original))
            }
        };
        let mut remote = None;
        #[cfg(windows)]
        let mut continued_edit = None;
        let mut checked = NamespaceIntentProgress::new(joined.intent.clone())
            .map_err(|_| StoreError::CorruptEvidence)?;
        let mut events = Vec::new();
        let mut unique = std::collections::HashSet::new();
        for name in names {
            if !unique.insert(name) {
                return Err(StoreError::CorruptEvidence);
            }
            let (record, suffix) = record_name(name)?;
            if record != id {
                continue;
            }
            if let Some(seq) = parse_event(suffix) {
                events.push((seq, name));
            }
        }
        events.sort();
        for (index, (seq, name)) in events.into_iter().enumerate() {
            if seq != index as u64 + 1 {
                return Err(StoreError::IncompleteEvidence);
            }
            let bytes = read_metadata(directory, name, budget)?;
            let event = self.decode_event(&key, seq, &mut commitment, &mut checked, &bytes)?;
            if let NamespaceEventKind::RemoteVerified { report } = &event.event {
                remote = Some(report.clone());
            }
            #[cfg(windows)]
            if let NamespaceEventKind::LocalContinued { edit, .. } = &event.event {
                continued_edit = Some(edit.clone());
            }
        }
        let progress = checked.snapshot();
        let evidence = match reference {
            Some((manifest, original_directory)) => {
                let state =
                    self.original_snapshot_state(&manifest, &*original_directory, budget, history)?;
                Some((manifest, state))
            }
            None => None,
        };
        if progress.recorded_complete && !progress.continued {
            let acknowledged = if let Some((_, state)) = &evidence {
                is_original_ack(*state)
            } else {
                let (manifest, directory) =
                    self.reference_manifest_metadata(&joined, scope, budget)?;
                match history {
                    Some(history) => is_original_ack(history.original_state(&manifest, budget)?),
                    None => {
                        self.base
                            .create_acknowledged_metadata(&manifest, &*directory, budget)?
                    }
                }
            };
            if !acknowledged {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        #[cfg(windows)]
        let mut continued_snapshot = None;
        #[cfg(windows)]
        if progress.continued {
            let report = remote.as_ref().ok_or(StoreError::IncompleteEvidence)?;
            let edit = continued_edit
                .as_ref()
                .ok_or(StoreError::IncompleteEvidence)?;
            continued_snapshot = Some(if scope == &self.base.scope {
                self.validate_continued_edit_with_history(
                    &joined, report, edit, budget, true, history,
                )?
            } else {
                // Discovery authenticates every retained scope before filtering
                // the caller's rows. Decode this foreign continuation against
                // its own authenticated scope under the same pinned root and
                // cumulative scan budget; never reinterpret it as our scope.
                let decoder = FileCreateStore {
                    base: SnapshotStore::from_directory(
                        Arc::clone(&self.base.root),
                        scope.clone(),
                        Arc::clone(&self.base.protector),
                        self.base.policy,
                    )?,
                };
                decoder.validate_continued_edit_with_history(
                    &joined, report, edit, budget, true, history,
                )?
            });
        }
        #[cfg(not(windows))]
        if progress.continued {
            return Err(StoreError::CorruptEvidence);
        }
        Ok((
            Loaded {
                record: StoredFileJoin {
                    key,
                    joined,
                    progress,
                    commitment,
                },
                checked,
                remote,
                #[cfg(windows)]
                continued_snapshot,
            },
            evidence,
        ))
    }

    fn decode_intent(
        &self,
        id: &str,
        scope: &EditJournalScope,
        bytes: &[u8],
    ) -> Result<(FileCreateKey, FileJoin, [u8; 32]), StoreError> {
        let envelope: Envelope =
            serde_json::from_slice(bytes).map_err(|_| StoreError::CorruptEvidence)?;
        if envelope.generation == 0 || !valid_key(&envelope.digest) {
            return Err(StoreError::CorruptEvidence);
        }
        let key = FileCreateKey {
            scope: scope.clone(),
            id: id.into(),
            generation: envelope.generation,
            digest: envelope.digest,
        };
        let plain = self.open(&key, 0, &[0; 32], &envelope.sealed)?;
        let commitment = join_hash(&plain);
        if hex(&commitment) != key.digest {
            return Err(StoreError::CorruptEvidence);
        }
        let joined: FileJoin =
            serde_json::from_slice(&plain).map_err(|_| StoreError::CorruptEvidence)?;
        if joined.version != 1
            || joined.intent.record_id != id
            || joined.intent.record_generation != key.generation
        {
            return Err(StoreError::CorruptEvidence);
        }
        Ok((key, joined, commitment))
    }

    fn decode_event(
        &self,
        key: &FileCreateKey,
        sequence: u64,
        commitment: &mut [u8; 32],
        checked: &mut NamespaceIntentProgress,
        bytes: &[u8],
    ) -> Result<NamespaceEvent, StoreError> {
        let plain = self.open(key, sequence, commitment, bytes)?;
        let event: NamespaceEvent =
            serde_json::from_slice(&plain).map_err(|_| StoreError::CorruptEvidence)?;
        check_transition(checked.snapshot(), &event.event)
            .map_err(|_| StoreError::CorruptEvidence)?;
        checked
            .record(&event)
            .map_err(|_| StoreError::CorruptEvidence)?;
        *commitment = event_hash(commitment, &plain);
        Ok(event)
    }

    /// Historical metadata only. This cannot prove current native completion
    /// or authorize any replay, mutation, acknowledgement or cleanup.
    #[cfg(windows)]
    fn acknowledged_original(
        &self,
        loaded: &Loaded,
        budget: &mut DiscoveryBudget,
    ) -> Result<bool, StoreError> {
        self.acknowledged_original_with_history(loaded, budget, None)
    }
    fn acknowledged_original_with_history(
        &self,
        loaded: &Loaded,
        budget: &mut DiscoveryBudget,
        history: Option<&super::events::NamespaceSnapshotHistories<'_>>,
    ) -> Result<bool, StoreError> {
        if !self.needs_original_ack_check(loaded)? {
            return Ok(false);
        }
        let (manifest, directory) = self.reference_manifest_metadata(
            &loaded.record.joined,
            &loaded.record.key.scope,
            budget,
        )?;
        match history {
            Some(history) => Ok(history.original_state(&manifest, budget)?
                == (StreamedAttemptState::LocallyAcknowledged {
                    attempt_id: 0,
                    attempts: 0,
                })),
            None => self
                .base
                .create_acknowledged_metadata(&manifest, &*directory, budget),
        }
    }
    fn needs_original_ack_check(&self, loaded: &Loaded) -> Result<bool, StoreError> {
        let progress = loaded.record.progress;
        if progress.remote != NamespacePhase::Verified
            || progress.attention.is_some()
            || progress.continued
            || progress.local_completed
            || progress.recorded_complete
        {
            return Ok(false);
        }
        let report = loaded
            .remote
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        let NamespaceOperation::CreateFile {
            destination,
            content,
        } = &loaded.record.joined.intent.operation
        else {
            return Err(StoreError::CorruptEvidence);
        };
        // The event chain already validated this report. Keep the selected
        // original join/report correspondence explicit before checking its ACK.
        if report.destination != *destination
            || report.content.as_ref() != Some(content)
            || report.remote.byte_len != content.byte_len
            || loaded.record.key.scope != self.base.scope
        {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(true)
    }
    fn original_snapshot_state(
        &self,
        manifest: &SnapshotManifest,
        directory: &dyn Directory,
        budget: &mut Budget,
        history: Option<&super::events::NamespaceSnapshotHistories<'_>>,
    ) -> Result<StreamedAttemptState, StoreError> {
        match history {
            Some(history) => history.original_state(manifest, budget),
            None => self
                .base
                .create_original_state_metadata(manifest, directory, budget),
        }
    }
    #[cfg(windows)]
    fn validate_continued_edit(
        &self,
        joined: &FileJoin,
        report: &crate::namespace_intent::NamespaceDestinationReport,
        edit: &ContinuedEditReference,
        budget: &mut Budget,
        require_superseded: bool,
    ) -> Result<StreamedRecordKey, StoreError> {
        self.validate_continued_edit_with_history(
            joined,
            report,
            edit,
            budget,
            require_superseded,
            None,
        )
    }
    #[cfg(windows)]
    fn validate_continued_edit_with_history(
        &self,
        joined: &FileJoin,
        report: &crate::namespace_intent::NamespaceDestinationReport,
        edit: &ContinuedEditReference,
        budget: &mut Budget,
        require_superseded: bool,
        history: Option<&super::events::NamespaceSnapshotHistories<'_>>,
    ) -> Result<StreamedRecordKey, StoreError> {
        let original = self
            .reference_manifest_metadata(joined, &self.base.scope, budget)?
            .0;
        let original_key = StreamedRecordKey::from_manifest(&original)?;
        let (key, manifest, state) = match history {
            Some(history) => history.continued_edit_metadata(&edit.record_id, budget)?,
            None => self.base.continued_edit_metadata(&edit.record_id, budget)?,
        };
        let binding = manifest.binding();
        let destination = destination(&joined.intent)?;
        if key.record_id() == original_key.record_id()
            || key.generation() != edit.generation
            || key.commitment_sha256() != &edit.manifest_commitment
            || key.scope() != &self.base.scope
            || binding.local_file != destination.local_file
            || binding.relative_path != joined.snapshot.space_relative_path
            || binding.remote.as_ref() != Some(&report.remote)
            || !matches!(
                state,
                crate::streamed_store::StreamedAttemptState::LocallyAcknowledged { .. }
            )
        {
            return Err(StoreError::CorruptEvidence);
        }
        if require_superseded {
            let superseded = match history {
                Some(history) => history.superseded_metadata(&original_key, budget)?,
                None => self
                    .base
                    .create_superseded_metadata(&original_key, budget)?,
            };
            if superseded.as_ref() != Some(edit) {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        Ok(key)
    }
    fn seal(
        &self,
        key: &FileCreateKey,
        seq: u64,
        previous: &[u8; 32],
        plain: &[u8],
    ) -> Result<Vec<u8>, StoreError> {
        if plain.len() > META_LIMIT / 2 {
            return Err(StoreError::Quota);
        }
        let sealed = self
            .base
            .protector
            .seal(&aad(key, seq, previous)?, plain)
            .map_err(|_| StoreError::CorruptEvidence)?;
        if sealed.is_empty() || sealed.len() > META_LIMIT {
            return Err(StoreError::Quota);
        }
        Ok(sealed)
    }
    fn open(
        &self,
        key: &FileCreateKey,
        seq: u64,
        previous: &[u8; 32],
        sealed: &[u8],
    ) -> Result<Zeroizing<Vec<u8>>, StoreError> {
        let plain = Zeroizing::new(
            self.base
                .protector
                .open(&aad(key, seq, previous)?, sealed)
                .map_err(|_| StoreError::CorruptEvidence)?,
        );
        if plain.len() > META_LIMIT / 2 {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(plain)
    }
}
/// Exclusive local event custody only. No send/native permit is exposed.
pub struct FileCreateLease {
    store: Arc<FileCreateStore>,
    directory: Arc<dyn Directory>,
    _lock: Box<dyn PinnedRead>,
    loaded: Loaded,
    submitted_here: bool,
    poisoned: bool,
    /// Owner step of a fresh dispatch whose lock-held load is still the
    /// latest state; cleared by the first append attempt.
    #[cfg(windows)]
    fresh_step: Option<u64>,
}

/// Exclusive custody of an already verified original. It exposes no
/// submission or remote verification transition.
#[cfg(windows)]
pub(crate) struct HistoricalFileCreateLease(FileCreateLease);

#[cfg(windows)]
impl HistoricalFileCreateLease {
    pub(crate) fn record(&self) -> &StoredFileJoin {
        self.0.record()
    }

    pub(crate) fn historical_original_verified(
        &self,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<VerifiedFileJoin, StoreError> {
        self.0.historical_original_verified(cancelled)
    }

    pub(crate) fn require_no_continuation(
        &self,
        current_parents: &[crate::LocalFileIdentity],
    ) -> Result<(), StoreError> {
        if self.0.continuation_candidate(current_parents)?.is_some() {
            return Err(StoreError::Invalid);
        }
        Ok(())
    }

    pub(crate) fn record_historical_local_completed(
        &mut self,
        completion: &crate::native::HistoricalNativeFileCreateCompletion<'_>,
    ) -> Result<(), StoreError> {
        self.0.record_historical_local_completed(completion)
    }
}

#[cfg(windows)]
pub(super) struct ReservationToSettle {
    pub(super) record_id: String,
    pub(super) object: Identity,
    pub(super) digest: [u8; 32],
    pub(super) bytes: u64,
    pub(super) content_len: u64,
}

#[cfg(windows)]
struct FileJoinSettlement {
    revision: FileJoinRevision,
    original: ReservationToSettle,
    successor: Option<ReservationToSettle>,
    /// Sealed snapshot acknowledgement events for the original record, stored
    /// in the same transaction. Empty when the snapshot was acknowledged before.
    acknowledgement: Vec<(String, Vec<u8>)>,
}

/// Produced only after the FileJoin decoder and terminal transition validate.
#[cfg(windows)]
pub(super) struct SealedFileJoinSettlement<'a> {
    settlement: &'a FileJoinSettlement,
    scope_key: &'a str,
    join_id: &'a str,
    event_name: &'a str,
    event: &'a [u8],
    external_usage: (u64, usize),
}

#[cfg(windows)]
impl SealedFileJoinSettlement<'_> {
    pub(super) fn event(&self) -> (&str, &[u8]) {
        (self.event_name, self.event)
    }

    pub(super) fn external_usage(&self) -> (u64, usize) {
        self.external_usage
    }

    pub(super) fn read_set(&self) -> FileJoinReadSet<'_> {
        FileJoinReadSet {
            scope_key: self.scope_key,
            join_id: self.join_id,
            original_id: &self.settlement.original.record_id,
            successor_id: self
                .settlement
                .successor
                .as_ref()
                .map(|record| record.record_id.as_str()),
        }
    }

    pub(super) fn revision(&self) -> &FileJoinRevision {
        &self.settlement.revision
    }

    pub(super) fn acknowledgement(&self) -> &[(String, Vec<u8>)] {
        &self.settlement.acknowledgement
    }

    pub(super) fn reservations(&self) -> impl Iterator<Item = &ReservationToSettle> {
        std::iter::once(&self.settlement.original).chain(self.settlement.successor.as_ref())
    }
}

#[cfg(windows)]
pub(super) enum RemoteVerifiedParent {
    JoinRoot,
    JoinScope,
    SnapshotRoot,
    SnapshotScope,
}

/// Read operations bound to exactly one writer-owned or committed view.
#[cfg(windows)]
pub(super) trait RemoteVerifiedRead {
    fn read_metadata(
        &mut self,
        parent: RemoteVerifiedParent,
        name: &str,
        metadata_limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), StoreError>,
    ) -> Result<Vec<u8>, StoreError>;

    fn verify_body(&mut self, expected_len: u64) -> Result<(), StoreError>;
}

#[cfg(windows)]
pub(crate) type RemoteVerifiedGroupRequest<'a> = (
    &'a mut FileCreateLease,
    &'a crate::opencloud::file_create::VerifiedCreateReadback,
    &'a dyn Fn() -> Result<(), StoreError>,
);

#[cfg(windows)]
const FRESH_SUBMITTED: NamespaceProgressSnapshot = NamespaceProgressSnapshot {
    local_completed: false,
    continued: false,
    remote: NamespacePhase::Submitted,
    source_removal: None,
    attention: None,
    recorded_complete: false,
    sequence: 1,
};

#[cfg(windows)]
const FRESH_VERIFIED: NamespaceProgressSnapshot = NamespaceProgressSnapshot {
    remote: NamespacePhase::Verified,
    sequence: 2,
    ..FRESH_SUBMITTED
};

/// The live dispatch lease and its authenticated remote readback are required
/// to create a sequence-two event. Only committed validation yields new state.
#[cfg(windows)]
pub(super) struct PreparedRemoteVerified<'a> {
    lease: &'a FileCreateLease,
    directory_identity: RemoteVerifiedDirectoryIdentity,
    admission: &'a dyn Fn() -> Result<(), StoreError>,
    event: NamespaceEvent,
    event_name: String,
    sealed: Vec<u8>,
    commitment: [u8; 32],
    published: std::cell::RefCell<Option<Loaded>>,
}

#[cfg(windows)]
impl PreparedRemoteVerified<'_> {
    pub(super) fn directory_identity(&self) -> RemoteVerifiedDirectoryIdentity {
        self.directory_identity
    }

    pub(super) fn dispatch_lock_identity(&self) -> Identity {
        self.lease._lock.identity()
    }

    pub(super) fn read_set(&self) -> FileJoinReadSet<'_> {
        FileJoinReadSet {
            scope_key: &self.lease.store.base.key,
            join_id: &self.lease.loaded.record.key.id,
            original_id: self.lease.loaded.record.snapshot_id(),
            successor_id: None,
        }
    }

    pub(super) fn limit(&self) -> usize {
        self.policy().max_entries
    }

    pub(super) fn policy(&self) -> StorePolicy {
        self.lease.store.base.policy
    }

    pub(super) fn event(&self) -> (&str, &[u8]) {
        (&self.event_name, &self.sealed)
    }

    pub(super) fn check_live_admission(&self) -> Result<(), StoreError> {
        (self.admission)()
    }

    fn verify_reference(
        &self,
        joined: &FileJoin,
        read: &mut dyn RemoteVerifiedRead,
        budget: &mut Budget,
    ) -> Result<(), StoreError> {
        let base = &self.lease.store.base;
        let scope_name = format!("{}.scope", base.key);
        let catalog = read_remote_verified_metadata(
            read,
            RemoteVerifiedParent::SnapshotRoot,
            &scope_name,
            budget,
        )?;
        if decode_scope_catalog(&*base.protector, &base.key, &catalog)? != base.scope {
            return Err(StoreError::CorruptEvidence);
        }
        let reference = &joined.snapshot;
        if !valid_id(&reference.id) || reference.generation == 0 {
            return Err(StoreError::CorruptEvidence);
        }
        let sealed = read_remote_verified_metadata(
            read,
            RemoteVerifiedParent::SnapshotScope,
            &format!("{}.manifest", reference.id),
            budget,
        )?;
        let manifest = open_manifest(
            &sealed,
            &*base.protector,
            &base.scope,
            &reference.id,
            base.policy.codec()?,
        )?;
        let sealed = read_remote_verified_metadata(
            read,
            RemoteVerifiedParent::SnapshotScope,
            &format!("{}.reserve", reference.id),
            budget,
        )?;
        let reservation = decode_reservation_record(
            &*base.protector,
            &base.key,
            &reference.id,
            &base.scope,
            &sealed,
        )?;
        if reservation.binding != *manifest.binding() {
            return Err(StoreError::CorruptEvidence);
        }
        validate_join(joined, &base.scope, &manifest).map_err(|_| StoreError::CorruptEvidence)?;
        read.verify_body(manifest.container_len())
    }

    pub(super) fn validate_live(
        &self,
        read: &mut dyn RemoteVerifiedRead,
        listing: &ScopedFileJoinEntries,
        committed: bool,
    ) -> Result<(), StoreError> {
        let store = &self.lease.store;
        let base = &store.base;
        let prior = &self.lease.loaded.record;
        let id = &prior.key.id;
        let intent_name = format!("{id}.intent");
        let submitted_name = format!("{id}.event.{:020}", 1);
        let mut expected = vec![
            format!("{id}.dispatch.lock"),
            intent_name.clone(),
            submitted_name.clone(),
        ];
        if committed {
            expected.push(self.event_name.clone());
        }
        let mut budget = Budget::new(base.policy);
        budget.entries(listing.visible_entries)?;
        if listing.names.len() != expected.len()
            || !expected.iter().all(|name| listing.names.contains(name))
        {
            return Err(StoreError::IncompleteEvidence);
        }
        // Directory selection originally authenticates this catalog under its
        // own allowance, separate from the FileJoin and snapshot decode.
        let catalog = read_remote_verified_metadata(
            read,
            RemoteVerifiedParent::JoinRoot,
            &format!("{}.scope", base.key),
            &mut Budget::new(base.policy),
        )?;
        if decode_catalog(&*base.protector, &base.key, &catalog)? != base.scope {
            return Err(StoreError::CorruptEvidence);
        }
        let bytes = read_remote_verified_metadata(
            read,
            RemoteVerifiedParent::JoinScope,
            &intent_name,
            &mut budget,
        )?;
        let (key, joined, mut commitment) = store.decode_intent(id, &base.scope, &bytes)?;
        if key != prior.key || joined.snapshot.id != prior.snapshot_id() {
            return Err(StoreError::CorruptEvidence);
        }
        self.verify_reference(&joined, read, &mut budget)?;
        let mut checked = NamespaceIntentProgress::new(joined.intent.clone())
            .map_err(|_| StoreError::CorruptEvidence)?;
        let bytes = read_remote_verified_metadata(
            read,
            RemoteVerifiedParent::JoinScope,
            &submitted_name,
            &mut budget,
        )?;
        let event = store.decode_event(&key, 1, &mut commitment, &mut checked, &bytes)?;
        if !matches!(event.event, NamespaceEventKind::RemoteSubmitted)
            || checked.snapshot() != FRESH_SUBMITTED
            || commitment != prior.commitment
        {
            return Err(StoreError::CorruptEvidence);
        }
        if !committed {
            check_transition(checked.snapshot(), &self.event.event)?;
            checked
                .record(&self.event)
                .map_err(|_| StoreError::Invalid)?;
            return (checked.snapshot() == FRESH_VERIFIED)
                .then_some(())
                .ok_or(StoreError::CorruptEvidence);
        }
        let bytes = read_remote_verified_metadata(
            read,
            RemoteVerifiedParent::JoinScope,
            &self.event_name,
            &mut budget,
        )?;
        if bytes != self.sealed {
            return Err(StoreError::CorruptEvidence);
        }
        let event = store.decode_event(&key, 2, &mut commitment, &mut checked, &bytes)?;
        if event != self.event {
            return Err(StoreError::CorruptEvidence);
        }
        let NamespaceEventKind::RemoteVerified { report } = event.event else {
            return Err(StoreError::CorruptEvidence);
        };
        let progress = checked.snapshot();
        if commitment != self.commitment || progress != FRESH_VERIFIED {
            return Err(StoreError::CorruptEvidence);
        }
        *self.published.borrow_mut() = Some(Loaded {
            record: StoredFileJoin {
                key,
                joined,
                progress,
                commitment,
            },
            checked,
            remote: Some(report),
            continued_snapshot: None,
        });
        Ok(())
    }
}

#[cfg(windows)]
fn read_remote_verified_metadata(
    read: &mut dyn RemoteVerifiedRead,
    parent: RemoteVerifiedParent,
    name: &str,
    budget: &mut Budget,
) -> Result<Vec<u8>, StoreError> {
    read.read_metadata(parent, name, META_LIMIT as u64, &mut |length| {
        budget.charge_bytes(length)
    })
}

impl FileCreateLease {
    #[cfg(windows)]
    fn historical_original_report(
        &self,
    ) -> Result<&crate::namespace_intent::NamespaceDestinationReport, StoreError> {
        if self.submitted_here || self.poisoned {
            return Err(StoreError::Invalid);
        }
        self.loaded.historical_original_report()
    }

    #[cfg(windows)]
    fn historical_original_snapshot_key(&self) -> Result<StreamedRecordKey, StoreError> {
        self.store.historical_original_snapshot_key(
            &self.loaded.record,
            &mut Budget::new(self.store.base.policy),
        )
    }

    /// Authenticate the selected original body and zero-attempt receipt before
    /// releasing record custody for current cloud/native verification.
    #[cfg(windows)]
    fn historical_original_verified(
        &self,
        cancelled: &mut dyn FnMut() -> bool,
    ) -> Result<VerifiedFileJoin, StoreError> {
        let report = self.historical_original_report()?;
        let key = self.historical_original_snapshot_key()?;
        let snapshot = self.store.base.open_verified_key(&key, cancelled)?;
        Ok(VerifiedFileJoin {
            record: self.loaded.record.clone(),
            snapshot,
            remote_report: Some(report.clone()),
        })
    }

    /// Close only the historical original for which the caller holds fresh
    /// readback and native completion custody. The exact journal revision is
    /// checked again by the SQLite transaction that releases the reservation.
    #[cfg(windows)]
    fn record_historical_local_completed(
        &mut self,
        completion: &crate::native::HistoricalNativeFileCreateCompletion<'_>,
    ) -> Result<(), StoreError> {
        let report = self.historical_original_report()?;
        let base = &self.store.base;
        if !completion.matches(base, &self.loaded.record, report) {
            return Err(StoreError::Invalid);
        }
        let (proof_store, key) = completion.snapshot();
        if !Arc::ptr_eq(base, proof_store) {
            return Err(StoreError::Invalid);
        }
        let mut budget = Budget::new(base.policy);
        let (manifest, directory) = self.store.reference_manifest_metadata(
            &self.loaded.record.joined,
            &base.scope,
            &mut budget,
        )?;
        if StreamedRecordKey::from_manifest(&manifest)? != *key {
            return Err(StoreError::IncompleteEvidence);
        }
        let read_set = FileJoinReadSet {
            scope_key: &base.key,
            join_id: &self.loaded.record.key.id,
            original_id: key.record_id(),
            successor_id: None,
        };
        // Historical closure requires typed settlement. Confirm the backend
        // supports it before changing the snapshot receipt.
        self.directory
            .file_join_revision(&read_set)?
            .ok_or(StoreError::IncompleteEvidence)?;
        if !completion.matches(base, &self.loaded.record, report) {
            return Err(StoreError::Invalid);
        }
        let _acknowledged = base.acknowledge_historical_create(completion)?;
        let revision = self
            .directory
            .file_join_revision(&read_set)?
            .ok_or(StoreError::IncompleteEvidence)?;
        if !base.create_acknowledged_metadata(&manifest, &*directory, &mut budget)? {
            return Err(StoreError::IncompleteEvidence);
        }
        let settlement = FileJoinSettlement {
            revision,
            original: self.reservation_to_settle(key, &mut budget)?,
            successor: None,
            acknowledgement: Vec::new(),
        };
        if !completion.matches(base, &self.loaded.record, report) {
            return Err(StoreError::Invalid);
        }
        self.append_authorized_with_settlement(
            NamespaceEventKind::LocalCompleted {
                destination: destination(self.loaded.record.intent())?.clone(),
            },
            Some(settlement),
        )
    }

    /// Read-only classification of the exact selected historical join. A true
    /// result grants no current native authority and must not replay its create.
    #[cfg(windows)]
    pub(crate) fn has_acknowledged_original(&self) -> Result<bool, StoreError> {
        self.store
            .acknowledged_original(&self.loaded, &mut Budget::new(self.store.base.policy))
    }

    #[cfg(windows)]
    pub(crate) fn record_remote_verified(
        &mut self,
        proof: &crate::opencloud::file_create::VerifiedCreateReadback,
    ) -> Result<(), StoreError> {
        if !self.submitted_here {
            return Err(StoreError::Invalid);
        }
        let report = proof
            .report_for(self.loaded.record.intent())
            .map_err(|_| StoreError::Invalid)?;
        self.append(NamespaceEventKind::RemoteVerified { report })
    }

    /// False means the leases have no common grouped backend and can still
    /// follow the ordinary path. A writer failure leaves the group unresolved.
    #[cfg(windows)]
    pub(crate) fn record_remote_verified_group(
        requests: &mut [RemoteVerifiedGroupRequest<'_>],
    ) -> Result<bool, StoreError> {
        if !(2..=4).contains(&requests.len()) {
            return Ok(false);
        }
        let first = &*requests[0].0;
        let base = Arc::clone(&first.store.base);
        let directory = Arc::clone(&first.directory);
        let Some(identity) = directory.remote_verified_group_identity() else {
            return Ok(false);
        };
        if requests.iter().any(|(lease, _, _)| {
            let candidate = &lease.store.base;
            candidate.scope != base.scope
                || candidate.key != base.key
                || !Arc::ptr_eq(&base.protector, &candidate.protector)
                || candidate.policy.max_content_bytes != base.policy.max_content_bytes
                || candidate.policy.max_state_bytes != base.policy.max_state_bytes
                || candidate.policy.max_entries != base.policy.max_entries
                || candidate.policy.max_metadata_bytes_per_scan
                    != base.policy.max_metadata_bytes_per_scan
                || lease.directory.remote_verified_group_identity() != Some(identity)
        }) {
            return Ok(false);
        }
        let persisted = {
            let prepared = requests
                .iter()
                .map(|(lease, proof, admission)| {
                    lease.prepare_remote_verified(proof, *admission, identity)
                })
                .collect::<Result<Vec<_>, StoreError>>()?;
            let _quota = base.acquire_lock()?;
            let external_usage = base.root.external_recovery_usage(base.policy)?;
            directory
                .persist_remote_verified_group(&prepared, external_usage)
                .and_then(|()| {
                    prepared
                        .into_iter()
                        .map(|request| {
                            request
                                .published
                                .into_inner()
                                .ok_or(StoreError::PublicationUncertain)
                        })
                        .collect::<Result<Vec<_>, _>>()
                })
        };
        match persisted {
            Ok(loaded) => {
                for ((lease, _, _), loaded) in requests.iter_mut().zip(loaded) {
                    lease.loaded = loaded;
                }
                Ok(true)
            }
            Err(error) => {
                if error == StoreError::PublicationUncertain {
                    for (lease, _, _) in requests {
                        lease.poisoned = true;
                    }
                }
                Err(error)
            }
        }
    }

    #[cfg(windows)]
    fn prepare_remote_verified<'a>(
        &'a self,
        proof: &crate::opencloud::file_create::VerifiedCreateReadback,
        admission: &'a dyn Fn() -> Result<(), StoreError>,
        directory_identity: RemoteVerifiedDirectoryIdentity,
    ) -> Result<PreparedRemoteVerified<'a>, StoreError> {
        if self.poisoned {
            return Err(StoreError::PublicationUncertain);
        }
        if !self.submitted_here
            || self.loaded.record.progress != FRESH_SUBMITTED
            || self.loaded.remote.is_some()
            || self.loaded.continued_snapshot.is_some()
        {
            return Err(StoreError::Invalid);
        }
        admission()?;
        self._lock.verify()?;
        let prior = &self.loaded.record;
        let intent = prior.intent();
        let report = proof.report_for(intent).map_err(|_| StoreError::Invalid)?;
        let event = NamespaceEvent {
            context: intent.event_context().map_err(|_| StoreError::Invalid)?,
            sequence: prior.progress.sequence + 1,
            event: NamespaceEventKind::RemoteVerified { report },
        };
        check_transition(prior.progress, &event.event)?;
        let plain = Zeroizing::new(serde_json::to_vec(&event).map_err(|_| StoreError::Invalid)?);
        let sealed = self
            .store
            .seal(&prior.key, event.sequence, &prior.commitment, &plain)?;
        Ok(PreparedRemoteVerified {
            lease: self,
            directory_identity,
            admission,
            event_name: format!("{}.event.{:020}", prior.key.id, event.sequence),
            event,
            sealed,
            commitment: event_hash(&prior.commitment, &plain),
            published: std::cell::RefCell::new(None),
        })
    }

    #[cfg(windows)]
    pub(crate) fn record_local_completed(
        &mut self,
        completion: &crate::native::NativeFileCreateCompletion<'_>,
        acknowledged: &crate::streamed_store::CreateSnapshotAcknowledged,
    ) -> Result<(), StoreError> {
        let report = self.loaded.remote.as_ref().ok_or(StoreError::Invalid)?;
        if !self.submitted_here
            || !acknowledged.matches(completion)
            || !completion.matches(&self.store.base, &self.loaded.record, report)
        {
            return Err(StoreError::Invalid);
        }
        let settlement = self
            .directory
            .file_join_revision(&FileJoinReadSet {
                scope_key: &self.store.base.key,
                join_id: &self.loaded.record.key.id,
                original_id: self.loaded.record.snapshot_id(),
                successor_id: None,
            })?
            .map(|revision| {
                let mut budget = Budget::new(self.store.base.policy);
                let (manifest, directory) = self.store.reference_manifest_metadata(
                    &self.loaded.record.joined,
                    &self.store.base.scope,
                    &mut budget,
                )?;
                let key = StreamedRecordKey::from_manifest(&manifest)?;
                if completion.snapshot().1 != &key
                    || !self.store.base.create_acknowledged_metadata(
                        &manifest,
                        &*directory,
                        &mut budget,
                    )?
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                Ok(FileJoinSettlement {
                    revision,
                    original: self.reservation_to_settle(&key, &mut budget)?,
                    successor: None,
                    acknowledgement: Vec::new(),
                })
            })
            .transpose()?;
        self.append_authorized_with_settlement(
            NamespaceEventKind::LocalCompleted {
                destination: destination(self.loaded.record.intent())?.clone(),
            },
            settlement,
        )
    }
    /// Acknowledge the original snapshot and record LocalCompleted in one
    /// store write, after the exact native completion. The rows are the same
    /// ones the two separate writes store; only the state between them (ack
    /// written, join not completed) no longer exists. Backends without a typed
    /// FileJoin revision keep the two separate writes.
    #[cfg(windows)]
    pub(crate) fn record_create_completion(
        &mut self,
        completion: &crate::native::NativeFileCreateCompletion<'_>,
        snapshot: &mut crate::streamed_store::StreamedDispatchLease,
    ) -> Result<(), StoreError> {
        let report = self.loaded.remote.as_ref().ok_or(StoreError::Invalid)?;
        if !self.submitted_here
            || !completion.matches(&self.store.base, &self.loaded.record, report)
        {
            return Err(StoreError::Invalid);
        }
        let Some(revision) = self.directory.file_join_revision(&FileJoinReadSet {
            scope_key: &self.store.base.key,
            join_id: &self.loaded.record.key.id,
            original_id: self.loaded.record.snapshot_id(),
            successor_id: None,
        })?
        else {
            let acknowledged = snapshot.acknowledge_create(completion)?;
            return self.record_local_completed(completion, &acknowledged);
        };
        let mut budget = Budget::new(self.store.base.policy);
        let (manifest, _) = self.store.reference_manifest_metadata(
            &self.loaded.record.joined,
            &self.store.base.scope,
            &mut budget,
        )?;
        let key = StreamedRecordKey::from_manifest(&manifest)?;
        if completion.snapshot().1 != &key {
            return Err(StoreError::IncompleteEvidence);
        }
        // The revision above was read before these events exist; the write
        // checks it before inserting them.
        let acknowledgement = snapshot.seal_create_acknowledgement(completion)?;
        self.write_combined_completion(revision, &key, acknowledgement, snapshot)
    }
    /// The one write after the snapshot's acknowledgement events are sealed.
    /// Every outcome reaches `finish_create_acknowledgement`, so a refused or
    /// uncertain write leaves the snapshot lease poisoned.
    #[cfg(windows)]
    fn write_combined_completion(
        &mut self,
        revision: FileJoinRevision,
        key: &StreamedRecordKey,
        acknowledgement: Vec<(String, Vec<u8>)>,
        snapshot: &mut crate::streamed_store::StreamedDispatchLease,
    ) -> Result<(), StoreError> {
        let started = std::time::Instant::now();
        let result = (|| {
            let original =
                self.reservation_to_settle(key, &mut Budget::new(self.store.base.policy))?;
            self.append_authorized_with_settlement(
                NamespaceEventKind::LocalCompleted {
                    destination: destination(self.loaded.record.intent())?.clone(),
                },
                Some(FileJoinSettlement {
                    revision,
                    original,
                    successor: None,
                    acknowledgement,
                }),
            )
        })();
        let confirmed = snapshot.finish_create_acknowledgement(result.is_ok());
        crate::recovery_checkpoint_timing::record_since(
            crate::recovery_checkpoint_timing::OwnerCost::CreateCompletionCombined,
            started,
            result.is_err() || confirmed.is_err(),
        );
        result?;
        confirmed
    }
    /// Continue an already verified create after a distinct conditional edit
    /// and exact native completion. The original 57-byte snapshot is marked
    /// superseded, never acknowledged as the current edited file.
    #[cfg(windows)]
    pub(crate) fn record_continued(
        &mut self,
        proof: &crate::native::NativeFileCreateContinuation<'_>,
    ) -> Result<(), StoreError> {
        let report = self.loaded.remote.as_ref().ok_or(StoreError::Invalid)?;
        let new_key = proof.new_edit_key();
        if self.loaded.record.progress.remote != NamespacePhase::Verified
            || self.loaded.record.progress.recorded_complete
            || self.loaded.record.progress.attention.is_some()
            || !proof.matches(&self.store.base, &self.loaded.record, report, new_key)
        {
            return Err(StoreError::Invalid);
        }
        let edit = ContinuedEditReference {
            record_id: new_key.record_id().to_owned(),
            generation: new_key.generation(),
            manifest_commitment: *new_key.commitment_sha256(),
        };
        let checked = self.store.validate_continued_edit(
            &self.loaded.record.joined,
            report,
            &edit,
            &mut Budget::new(self.store.base.policy),
            false,
        )?;
        if &checked != new_key {
            return Err(StoreError::Invalid);
        }
        let snapshot = self.store.base.open_verified_key(new_key, &mut || false)?;
        snapshot.verify_pin()?;
        if snapshot.manifest().content_sha256() != &proof.body_sha256() {
            return Err(StoreError::Invalid);
        }
        let original = self
            .store
            .reference_manifest_metadata(
                &self.loaded.record.joined,
                &self.store.base.scope,
                &mut Budget::new(self.store.base.policy),
            )?
            .0;
        let old_key = StreamedRecordKey::from_manifest(&original)?;
        let mut old_dispatch = self.store.base.acquire_dispatch(&old_key)?;
        if old_dispatch.current_state()?
            == crate::streamed_store::StreamedAttemptState::NotAttempted
        {
            old_dispatch.supersede_create(&edit)?;
        } else if self
            .store
            .base
            .create_superseded_metadata(&old_key, &mut Budget::new(self.store.base.policy))?
            .as_ref()
            != Some(&edit)
        {
            return Err(StoreError::Invalid);
        }
        drop(old_dispatch);
        self.finish_superseded_existing()
    }
    /// Explicit selected-record closure after a crash between the original
    /// superseded receipt and the join event. Never called by health scans.
    #[cfg(windows)]
    pub(crate) fn finish_superseded_existing(&mut self) -> Result<(), StoreError> {
        let report = self.loaded.remote.as_ref().ok_or(StoreError::Invalid)?;
        if self.loaded.record.progress.remote != NamespacePhase::Verified
            || self.loaded.record.progress.recorded_complete
            || self.loaded.record.progress.attention.is_some()
        {
            return Err(StoreError::Invalid);
        }
        let original = self
            .store
            .reference_manifest_metadata(
                &self.loaded.record.joined,
                &self.store.base.scope,
                &mut Budget::new(self.store.base.policy),
            )?
            .0;
        let old_key = StreamedRecordKey::from_manifest(&original)?;
        let edit = self
            .store
            .base
            .create_superseded_metadata(&old_key, &mut Budget::new(self.store.base.policy))?
            .ok_or(StoreError::IncompleteEvidence)?;
        // The first read identifies the candidate only. Capture both records
        // before the existing decoder re-authenticates the exact link and ACK.
        let revision = self.directory.file_join_revision(&FileJoinReadSet {
            scope_key: &self.store.base.key,
            join_id: &self.loaded.record.key.id,
            original_id: old_key.record_id(),
            successor_id: Some(&edit.record_id),
        })?;
        let new_key = self.store.validate_continued_edit(
            &self.loaded.record.joined,
            report,
            &edit,
            &mut Budget::new(self.store.base.policy),
            true,
        )?;
        let settlement = revision
            .map(|revision| {
                let mut budget = Budget::new(self.store.base.policy);
                Ok::<_, StoreError>(FileJoinSettlement {
                    revision,
                    original: self.reservation_to_settle(&old_key, &mut budget)?,
                    successor: Some(self.reservation_to_settle(&new_key, &mut budget)?),
                    acknowledgement: Vec::new(),
                })
            })
            .transpose()?;
        self.append_authorized_with_settlement(
            NamespaceEventKind::LocalContinued {
                destination: destination(self.loaded.record.intent())?.clone(),
                edit,
            },
            settlement,
        )
    }

    #[cfg(windows)]
    fn reservation_to_settle(
        &self,
        key: &StreamedRecordKey,
        budget: &mut Budget,
    ) -> Result<ReservationToSettle, StoreError> {
        let base = &self.store.base;
        if key.scope() != &base.scope {
            return Err(StoreError::Invalid);
        }
        let directory = base.root.child(&base.key, false)?;
        let record_id = key.record_id();
        let (sealed, pin) =
            read_metadata_pinned(&*directory, &format!("{record_id}.reserve"), budget)?;
        let reservation = decode_reservation_record(
            &*base.protector,
            &base.key,
            record_id,
            key.scope(),
            &sealed,
        )?;
        if reservation.binding.generation != key.generation() {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(ReservationToSettle {
            record_id: record_id.to_owned(),
            object: pin.identity(),
            digest: Sha256::digest(&sealed).into(),
            bytes: reservation.reserved_bytes,
            content_len: reservation.binding.content_len,
        })
    }
    pub fn record(&self) -> &StoredFileJoin {
        &self.loaded.record
    }
    /// Authenticated report from the sealed RemoteVerified event. This is
    /// metadata only and grants neither replay nor native completion authority.
    #[cfg(windows)]
    pub(crate) fn remote_verified_report(
        &self,
    ) -> Option<&crate::namespace_intent::NamespaceDestinationReport> {
        (self.loaded.record.progress.remote == NamespacePhase::Verified)
            .then_some(self.loaded.remote.as_ref())
            .flatten()
    }
    /// Read only: distinguish no crash-gap marker from an authenticated
    /// superseded original. Corrupt or incomplete evidence remains an error.
    #[cfg(windows)]
    pub(crate) fn has_superseded_original(&self) -> Result<bool, StoreError> {
        let original = self
            .store
            .reference_manifest_metadata(
                &self.loaded.record.joined,
                &self.store.base.scope,
                &mut Budget::new(self.store.base.policy),
            )?
            .0;
        let key = StreamedRecordKey::from_manifest(&original)?;
        Ok(self
            .store
            .base
            .create_superseded_metadata(&key, &mut Budget::new(self.store.base.policy))?
            .is_some())
    }
    /// Read-only selection of one successor captured against the original
    /// create's remote baseline. Its state grants no dispatch, remote or native
    /// authority; a selected recovery must authenticate current facts anew.
    #[cfg(windows)]
    pub(crate) fn continuation_candidate(
        &self,
        current_parents: &[crate::LocalFileIdentity],
    ) -> Result<
        Option<(
            StreamedRecordKey,
            crate::streamed_store::StreamedAttemptState,
        )>,
        StoreError,
    > {
        let report = self.loaded.remote.as_ref().ok_or(StoreError::Invalid)?;
        if self.loaded.record.progress.remote != NamespacePhase::Verified
            || self.loaded.record.progress.recorded_complete
            || self.loaded.record.progress.attention.is_some()
        {
            return Err(StoreError::Invalid);
        }
        let original = &self.loaded.record.joined;
        let expected = destination(&original.intent)?;
        let mut selected = None;
        let base = &self.store.base;
        let discovery = base.discover_recovery_records_bounded(&mut Budget::new(base.policy))?;
        if discovery.held.iter().any(|binding| {
            binding.scope != base.scope
                || !current_parents.contains(&expected.parent.local_file)
                || binding.local_file.file_index == 0
                || binding.local_file.volume_serial != expected.local_file.volume_serial
                || binding.local_file == expected.local_file
                || current_parents.contains(&binding.local_file)
                || !crate::fresh_create_target::held_snapshot_paths_are_disjoint(
                    original.snapshot.space_relative_path.split('/'),
                    &binding.relative_path,
                )
        }) {
            return Err(StoreError::IncompleteEvidence);
        }
        for record in discovery.complete {
            let binding = record.manifest.binding();
            if record.key.record_id() == original.snapshot.id.as_str()
                || binding.scope != self.store.base.scope
                || binding.local_file != expected.local_file
                || binding.relative_path != original.snapshot.space_relative_path
                || binding.remote.as_ref() != Some(&report.remote)
            {
                continue;
            }
            if selected.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            selected = Some((record.key, record.state));
        }
        if selected.as_ref().is_some_and(|(_, state)| {
            base.sqlite_holds_recovered_state(*state)
                || matches!(
                    state,
                    crate::streamed_store::StreamedAttemptState::Superseded { .. }
                )
        }) {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(selected)
    }
    pub fn progress(&self) -> NamespaceProgressSnapshot {
        if self.submitted_here {
            self.loaded.record.progress
        } else {
            self.loaded.record.progress()
        }
    }
    /// The append base of a record with no events: the same stored join and a
    /// new checker for its intent, exactly what a fresh load produces.
    #[cfg(windows)]
    fn fresh_base(&self) -> Result<Loaded, StoreError> {
        let record = self.loaded.record.clone();
        if record.progress.sequence != 0 || self.loaded.checked.snapshot().sequence != 0 {
            return Err(StoreError::Invalid);
        }
        Ok(Loaded {
            checked: NamespaceIntentProgress::new(record.joined.intent.clone())
                .map_err(|_| StoreError::CorruptEvidence)?,
            record,
            remote: None,
            #[cfg(windows)]
            continued_snapshot: None,
        })
    }
    /// Durable bookkeeping only. Historical Submitted can NEVER be resubmitted.
    pub fn mark_submitted(&mut self) -> Result<(), StoreError> {
        self.append(NamespaceEventKind::RemoteSubmitted)
    }
    pub fn record_attention(&mut self, attention: NamespaceAttention) -> Result<(), StoreError> {
        self.append(match attention {
            NamespaceAttention::Conflict => NamespaceEventKind::Conflict,
            NamespaceAttention::Deferred => NamespaceEventKind::Deferred,
            NamespaceAttention::Uncertain => NamespaceEventKind::Uncertain,
            // Directory-intent closure only; never a file-create transition.
            NamespaceAttention::AbandonedBeforeDispatch => return Err(StoreError::Invalid),
        })
    }
    fn append(&mut self, kind: NamespaceEventKind) -> Result<(), StoreError> {
        if matches!(
            kind,
            NamespaceEventKind::LocalCompleted { .. } | NamespaceEventKind::LocalContinued { .. }
        ) {
            return Err(StoreError::Invalid);
        }
        self.append_authorized(kind)
    }

    fn append_authorized(&mut self, kind: NamespaceEventKind) -> Result<(), StoreError> {
        self.append_authorized_with_settlement(
            kind,
            #[cfg(windows)]
            None,
        )
    }
    fn append_authorized_with_settlement(
        &mut self,
        kind: NamespaceEventKind,
        #[cfg(windows)] settlement: Option<FileJoinSettlement>,
    ) -> Result<(), StoreError> {
        if self.poisoned {
            return Err(StoreError::PublicationUncertain);
        }
        #[cfg(windows)]
        if let Some(settlement) = &settlement {
            let matches = match (&kind, &settlement.successor) {
                (NamespaceEventKind::LocalCompleted { .. }, None) => true,
                (NamespaceEventKind::LocalContinued { edit, .. }, Some(successor)) => {
                    successor.record_id == edit.record_id
                }
                _ => false,
            };
            if !matches || settlement.original.record_id != self.loaded.record.snapshot_id() {
                return Err(StoreError::Invalid);
            }
        }
        let prior = self.progress();
        check_transition(prior, &kind)?;
        let key = &self.loaded.record.key;
        #[cfg(windows)]
        let settling = settlement.is_some();
        #[cfg(not(windows))]
        let settling = false;
        #[cfg(windows)]
        let fresh_step = self.fresh_step.take();
        #[cfg(not(windows))]
        let mut checked = self
            .store
            .load_for_append(&*self.directory, key, settling)?;
        #[cfg(windows)]
        let mut checked = match fresh_step {
            // A fresh dispatch's first Submitted, in the owner step that loaded
            // it under the exclusive dispatch lock, with nothing written since:
            // that load is the current base. The post-write readback below
            // still proves the chain was extended from exactly this base.
            #[cfg(windows)]
            Some(step)
                if !settling
                    && step != 0
                    && step == crate::owner_step::current_step()
                    && matches!(kind, NamespaceEventKind::RemoteSubmitted)
                    && prior.sequence == 0
                    && prior.remote == NamespacePhase::Pending
                    && self.loaded.remote.is_none() =>
            {
                crate::recovery_checkpoint_timing::count_owner(
                    crate::recovery_checkpoint_timing::OwnerCost::SubmittedFreshBase,
                );
                self.fresh_base()?
            }
            _ => self
                .store
                .load_for_append(&*self.directory, key, settling)?,
        };
        if checked.record.key != *key || checked.record.commitment != self.loaded.record.commitment
        {
            return Err(StoreError::CorruptEvidence);
        }
        let event = NamespaceEvent {
            context: checked
                .record
                .intent()
                .event_context()
                .map_err(|_| StoreError::Invalid)?,
            sequence: prior.sequence + 1,
            event: kind,
        };
        checked
            .checked
            .record(&event)
            .map_err(|_| StoreError::Invalid)?;
        let plain = Zeroizing::new(serde_json::to_vec(&event).map_err(|_| StoreError::Invalid)?);
        let sealed = self
            .store
            .seal(key, event.sequence, &checked.record.commitment, &plain)?;
        #[cfg(windows)]
        let (_quota, external_usage) = if settling {
            let base = &self.store.base;
            let mut quota = base.root.open_quota_lock()?;
            if quota.len()? != 0 {
                return Err(StoreError::CorruptEvidence);
            }
            quota.lock_exclusive()?;
            quota.verify()?;
            // Preserve the external storage admission fence. SQLite checks
            // its own usage and remaining obligations in the write txn.
            let external_usage = base.root.external_recovery_usage(base.policy)?;
            (quota, external_usage)
        } else {
            (self.store.reserve(sealed.len() as u64, 2)?, (0, 0))
        };
        #[cfg(not(windows))]
        let _quota = self.store.reserve(sealed.len() as u64, 2)?;
        self.poisoned = true;
        let event_name = format!("{}.event.{:020}", key.id, event.sequence);
        #[cfg(windows)]
        let result = if let Some(settlement) = &settlement {
            self.directory
                .persist_file_join_terminal(&SealedFileJoinSettlement {
                    settlement,
                    scope_key: &self.store.base.key,
                    join_id: &key.id,
                    event_name: &event_name,
                    event: &sealed,
                    external_usage,
                })
        } else {
            persist_metadata(&*self.directory, &event_name, &sealed)
        };
        #[cfg(not(windows))]
        let result = persist_metadata(&*self.directory, &event_name, &sealed);
        result.map_err(|_| StoreError::PublicationUncertain)?;
        let loaded = self
            .store
            .load_for_append(&*self.directory, key, settling)?;
        if loaded.record.key != *key
            || loaded.record.progress.sequence != event.sequence
            || loaded.record.commitment != event_hash(&checked.record.commitment, &plain)
        {
            return Err(StoreError::PublicationUncertain);
        }
        self.submitted_here |= matches!(event.event, NamespaceEventKind::RemoteSubmitted);
        self.loaded = loaded;
        self.poisoned = false;
        Ok(())
    }
}
fn check_transition(
    prior: NamespaceProgressSnapshot,
    kind: &NamespaceEventKind,
) -> Result<(), StoreError> {
    if prior.attention.is_some() || prior.recorded_complete || prior.sequence >= MAX_FILE_EVENTS {
        return Err(StoreError::Invalid);
    }
    match kind {
        NamespaceEventKind::LocalCompleted { .. } if prior.remote == NamespacePhase::Verified => {
            Ok(())
        }
        NamespaceEventKind::LocalContinued { .. } if prior.remote == NamespacePhase::Verified => {
            Ok(())
        }
        NamespaceEventKind::RemoteVerified { .. } if prior.remote == NamespacePhase::Submitted => {
            Ok(())
        }
        NamespaceEventKind::RemoteSubmitted
            if prior.sequence == 0 && prior.remote == NamespacePhase::Pending =>
        {
            Ok(())
        }
        NamespaceEventKind::Deferred
        | NamespaceEventKind::Conflict
        | NamespaceEventKind::Uncertain => Ok(()),
        _ => Err(StoreError::Invalid), // No public remote/native-completion claims.
    }
}
fn destination(
    intent: &NamespaceIntent,
) -> Result<&crate::namespace_intent::LocalNamespaceEntry, StoreError> {
    if let NamespaceOperation::CreateFile { destination, .. } = &intent.operation {
        Ok(destination)
    } else {
        Err(StoreError::Invalid)
    }
}
fn validate_join(
    joined: &FileJoin,
    scope: &EditJournalScope,
    manifest: &SnapshotManifest,
) -> Result<(), StoreError> {
    joined.intent.validate().map_err(|_| StoreError::Invalid)?;
    let NamespaceOperation::CreateFile {
        destination,
        content,
    } = &joined.intent.operation
    else {
        return Err(StoreError::Invalid);
    };
    let binding = manifest.binding();
    let reference = &joined.snapshot;
    let mut local = destination.parent.local_components.clone();
    local.push(destination.name.clone());
    CapturedCreatePath::new(local, reference.space_relative_path.clone())?;
    if joined.version != 1
        || &destination.parent.scope != scope
        || &binding.scope != scope
        || binding.remote.is_some()
        || binding.generation != joined.intent.record_generation
        || reference.generation != binding.generation
        || reference.id != binding.record_id
        || !valid_id(&reference.id)
        || destination.local_file != binding.local_file
        || binding.relative_path != reference.space_relative_path
        || content.byte_len != binding.content_len
        || content.sha256 != hex(manifest.content_sha256())
        || reference.content_sha256 != *manifest.content_sha256()
        || reference.container_len != manifest.container_len()
        || reference.container_sha256 != *manifest.container_sha256()
        || reference.manifest_commitment
            != *StreamedRecordKey::from_manifest(manifest)?.commitment_sha256()
    {
        return Err(StoreError::Invalid);
    }
    Ok(())
}
fn account_root(a: &EditJournalScope, b: &EditJournalScope) -> bool {
    a.profile_id == b.profile_id
        && a.server_origin == b.server_origin
        && a.account_subject == b.account_subject
        && a.root_volume_serial == b.root_volume_serial
        && a.root_file_index == b.root_file_index
}
fn aad(key: &FileCreateKey, seq: u64, previous: &[u8; 32]) -> Result<Vec<u8>, StoreError> {
    let mut aad = DOMAIN.to_vec();
    aad.extend(
        serde_json::to_vec(&(
            &key.scope,
            &key.id,
            key.generation,
            &key.digest,
            seq,
            previous,
        ))
        .map_err(|_| StoreError::Invalid)?,
    );
    Ok(aad)
}
fn join_hash(plain: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(DOMAIN);
    h.update(b"payload\0");
    h.update(plain);
    h.finalize().into()
}
fn event_hash(previous: &[u8; 32], plain: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(DOMAIN);
    h.update(b"event\0");
    h.update(previous);
    h.update(plain);
    h.finalize().into()
}
fn catalog_aad(key: &str) -> Vec<u8> {
    [DOMAIN, b"scope\0", key.as_bytes()].concat()
}
fn parse_event(suffix: &str) -> Option<u64> {
    let digits = suffix.strip_prefix("event.")?;
    if digits.len() != 20 || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let seq = digits.parse().ok()?;
    (seq > 0 && seq <= MAX_FILE_EVENTS).then_some(seq)
}
pub(super) fn record_name(name: &str) -> Result<(&str, &str), StoreError> {
    let (id, suffix) = name.split_once('.').ok_or(StoreError::IncompleteEvidence)?;
    if !valid_id(id)
        || !(suffix == "intent" || suffix == "dispatch.lock" || parse_event(suffix).is_some())
    {
        return Err(StoreError::IncompleteEvidence);
    }
    Ok((id, suffix))
}

/// Validate one already debited, complete directory listing, then give each
/// original decoder the exact names for its record in their original order.
fn group_record_names<'a>(
    directory: &dyn Directory,
    names: &'a [String],
) -> Result<std::collections::BTreeMap<&'a str, Vec<String>>, StoreError> {
    group_record_names_checked(directory, names, true)
}

fn group_record_names_checked<'a>(
    directory: &dyn Directory,
    names: &'a [String],
    verify_locks: bool,
) -> Result<std::collections::BTreeMap<&'a str, Vec<String>>, StoreError> {
    let mut members = std::collections::BTreeMap::<_, Vec<_>>::new();
    let mut unique = std::collections::HashSet::new();
    for name in names {
        let (id, suffix) = record_name(name)?;
        if !unique.insert(name) {
            return Err(StoreError::CorruptEvidence);
        }
        if verify_locks && suffix == "dispatch.lock" {
            let pin = directory.open(name)?;
            if pin.len()? != 0 {
                return Err(StoreError::CorruptEvidence);
            }
            pin.verify()?;
        }
        members.entry(id).or_default().push(name.clone());
    }
    for (id, names) in &members {
        let intent = format!("{id}.intent");
        if !names.contains(&intent) {
            return Err(StoreError::IncompleteEvidence);
        }
    }
    Ok(members)
}
fn read_catalog(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    key: &str,
    budget: &mut Budget,
) -> Result<EditJournalScope, StoreError> {
    let sealed = read_metadata(root, &format!("{key}.scope"), budget)?;
    decode_catalog(protector, key, &sealed)
}
fn decode_catalog(
    protector: &dyn EditRecordProtector,
    key: &str,
    sealed: &[u8],
) -> Result<EditJournalScope, StoreError> {
    let plain = Zeroizing::new(
        protector
            .open(&catalog_aad(key), sealed)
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
fn catalogs(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    budget: &mut Budget,
) -> Result<Vec<(String, EditJournalScope)>, StoreError> {
    root.verify()?;
    let names = root.entries(budget.remaining_entries())?;
    budget.entries(names.len())?;
    let mut unique = std::collections::HashSet::new();
    let mut scopes = Vec::new();
    for name in &names {
        if !unique.insert(name) {
            return Err(StoreError::CorruptEvidence);
        }
        if let Some(key) = name.strip_suffix(".scope") {
            if !valid_key(key) || !names.contains(&key.to_owned()) {
                return Err(StoreError::IncompleteEvidence);
            }
            if scopes.len() >= MAX_SCOPES {
                return Err(StoreError::ScanLimit);
            }
            let scope = read_catalog(root, protector, key, budget)?;
            root.child(key, false)?.verify()?;
            scopes.push((key.into(), scope));
        } else if !valid_key(name) || !names.contains(&format!("{name}.scope")) {
            return Err(StoreError::IncompleteEvidence);
        }
    }
    Ok(scopes)
}
/// Authenticate every paired file-store scope catalog and return its key for
/// the shared cross-store scope bound. No file-create records or dispatch
/// capability are returned.
pub(super) fn validated_catalog_scope_keys(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    budget: &mut Budget,
) -> Result<Vec<String>, StoreError> {
    Ok(catalogs(root, protector, budget)?
        .into_iter()
        .map(|(key, _scope)| key)
        .collect())
}

/// Count authenticated current-scope joins under the caller's existing quota
/// lease and cumulative budget. No body open, directory creation, lock or
/// writable capability escapes. Completed joins require their exact authenticated
/// snapshot zero-attempt ACK under this same lock and cumulative budget.
#[cfg(all(test, not(windows)))]
pub(super) fn history_counts_existing(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    provider: &crate::ProviderScope,
    physical: crate::ConfiguredRootIdentity,
    budget: &mut Budget,
    remaining: usize,
) -> Result<(usize, usize), StoreError> {
    history_counts_with_acknowledged_gaps_existing(
        root, protector, policy, provider, physical, budget, remaining,
    )
    .map(|(records, unresolved, _)| (records, unresolved))
}

/// Same retained-history scan and allowance, with a separate count of exact
/// zero-attempt ACK gaps. Strict unresolved counts remain unchanged.
pub(super) fn history_counts_with_acknowledged_gaps_existing(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    provider: &crate::ProviderScope,
    physical: crate::ConfiguredRootIdentity,
    budget: &mut Budget,
    remaining: usize,
) -> Result<(usize, usize, usize), StoreError> {
    history_counts_existing_inner(
        root,
        protector,
        policy,
        HistorySelection::Current(provider, physical),
        budget,
        remaining,
        false,
        None,
        None,
        None,
    )
    .map(|(records, unresolved, gaps, _, _)| (records, unresolved, gaps))
}

/// Explicit support inspection only. Original snapshot history is authenticated
/// even when the ACK-gap classifier excludes the namespace phase immediately.
pub(super) fn history_counts_detailed_existing(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    provider: &crate::ProviderScope,
    physical: crate::ConfiguredRootIdentity,
    budget: &mut Budget,
    remaining: usize,
) -> Result<(usize, usize, usize, Vec<PendingFileCreateClassification>), StoreError> {
    history_counts_existing_inner(
        root,
        protector,
        policy,
        HistorySelection::Current(provider, physical),
        budget,
        remaining,
        true,
        None,
        None,
        None,
    )
    .map(|(records, unresolved, gaps, details, _)| (records, unresolved, gaps, details))
}

/// Caller retains the original quota lease. Keys identify only exact historical
/// originals isolated from the exact fresh target, never replay/native custody.
#[allow(clippy::too_many_arguments)]
pub(super) fn history_counts_for_fresh_create_space_existing(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    provider: &crate::ProviderScope,
    physical: crate::ConfiguredRootIdentity,
    budget: &mut Budget,
    remaining: usize,
    candidate_scope: &EditJournalScope,
    candidate_target: Option<&crate::fresh_create_target::FreshCreateTarget>,
) -> Result<(usize, usize, usize, Vec<StreamedRecordKey>), StoreError> {
    history_counts_existing_inner(
        root,
        protector,
        policy,
        HistorySelection::Current(provider, physical),
        budget,
        remaining,
        false,
        Some(candidate_scope),
        candidate_target,
        None,
    )
    .map(|(records, unresolved, gaps, _, keys)| (records, unresolved, gaps, keys))
}

/// Full original metadata/join scan for bootstrap projection. No partial rows
/// escape a refused scan. Unlike ordinary count scans, this deliberately reads
/// each original manifest/state once, under the same lock and byte allowance.
#[allow(clippy::too_many_arguments)]
pub(super) fn history_dependencies_existing(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    provider: &crate::ProviderScope,
    physical: crate::ConfiguredRootIdentity,
    budget: &mut Budget,
    remaining: usize,
) -> Result<Vec<FileDependency>, StoreError> {
    let mut rows = Vec::new();
    let (records, _, _, _, _) = history_counts_existing_inner(
        root,
        protector,
        policy,
        HistorySelection::Current(provider, physical),
        budget,
        remaining,
        false,
        None,
        None,
        Some(&mut rows),
    )?;
    if records != rows.len() {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(rows)
}

/// Import-only all-scope original FSM/snapshot join authentication. No
/// current ProviderScope is fabricated, and no pending-as-clean result exists.
#[cfg(windows)]
pub(super) fn imported_dependencies_existing_locked(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    budget: &mut Budget,
    remaining: usize,
) -> Result<Vec<FileDependency>, StoreError> {
    let mut rows = Vec::new();
    let (records, _, _, _, _) = history_counts_existing_inner(
        root,
        protector,
        policy,
        HistorySelection::AllImported,
        budget,
        remaining,
        false,
        None,
        None,
        Some(&mut rows),
    )?;
    if records != rows.len() {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(rows)
}

type FileHistoryScan = (
    usize,
    usize,
    usize,
    Vec<PendingFileCreateClassification>,
    Vec<StreamedRecordKey>,
);

#[allow(clippy::too_many_arguments)]
fn history_counts_existing_inner(
    root: Arc<dyn Directory>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    selection: HistorySelection<'_>,
    budget: &mut Budget,
    remaining: usize,
    include_details: bool,
    candidate_scope: Option<&EditJournalScope>,
    candidate_target: Option<&crate::fresh_create_target::FreshCreateTarget>,
    mut dependencies: Option<&mut Vec<FileDependency>>,
) -> Result<FileHistoryScan, StoreError> {
    let files = root.child(ROOT, false)?;
    let scopes = catalogs(&*files, &*protector, budget)?;
    let mut records = 0usize;
    let mut unresolved = 0usize;
    let mut acknowledged_join_gaps = 0usize;
    let mut classifications = std::collections::BTreeMap::new();
    let mut space_exemptions = Vec::new();
    for (key, scope) in scopes {
        let directory = files.child(&key, false)?;
        let names = directory.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        let unique: std::collections::HashSet<_> = names.iter().map(String::as_str).collect();
        if unique.len() != names.len() {
            return Err(StoreError::CorruptEvidence);
        }
        // Index this bounded listing once under the existing quota lease.
        // Each decoder receives all names for its record in the same order.
        let mut names_by_record = std::collections::BTreeMap::<&str, Vec<String>>::new();
        for name in &names {
            let (id, suffix) = record_name(name)?;
            if !unique.contains(format!("{id}.intent").as_str()) {
                return Err(StoreError::IncompleteEvidence);
            }
            if suffix == "dispatch.lock" {
                let pin = directory.open(name)?;
                if pin.len()? != 0 {
                    return Err(StoreError::CorruptEvidence);
                }
                pin.verify()?;
            }
            names_by_record.entry(id).or_default().push(name.clone());
        }
        if selection.selects(&scope) {
            records = records
                .checked_add(names_by_record.len())
                .ok_or(StoreError::ScanLimit)?;
            if records > remaining {
                return Err(StoreError::ScanLimit);
            }
            // This ephemeral context uses an authenticated real scope and the
            // caller's pinned root; from_directory neither creates nor locks.
            let decoder = FileCreateStore {
                base: SnapshotStore::from_directory(
                    Arc::clone(&root),
                    scope.clone(),
                    Arc::clone(&protector),
                    policy,
                )?,
            };
            // This existing-lock scanner borrows one exact snapshot-scope view.
            // All snapshot/namespace event publication shares the caller's
            // retained quota.lock, so no cooperating writer can change its names.
            // Enumeration is lazy until the first historical state read; empty
            // and noneligible joins gain no new IO or budget charge. Do not
            // retain the view beyond this decoder. Direct readers enumerate.
            let snapshot_history = decoder.base.namespace_snapshot_histories();
            let descriptors: Vec<_> = names_by_record.into_iter().collect();
            let batch_size = if cfg!(windows) && directory.parallel_metadata_verification() {
                4
            } else {
                1
            };
            let collect_dependencies = dependencies.is_some();
            for batch in descriptors.chunks(batch_size) {
                let rows = budget.validation_batch(
                    batch.len(),
                    directory.parallel_metadata_verification(),
                    |index, budget| {
                        let (id, record_names) = &batch[index];
                        let mut space_exemption = None;
                        let mut classification = None;
                        let loaded = decoder.load_names_with_history(
                            &*directory,
                            id,
                            &scope,
                            record_names,
                            budget,
                            false,
                            Some(&snapshot_history),
                        )?;
                        let row_unresolved = usize::from(!loaded.record.progress.recorded_complete);
                        let eligible = decoder.acknowledged_original_with_history(
                            &loaded,
                            budget,
                            Some(&snapshot_history),
                        )?;
                        let progress = loaded.record.progress;
                        let different_space_root = candidate_scope.is_some_and(|candidate| {
                            scope.space_id != candidate.space_id
                                && scope.root_resource_id != candidate.root_resource_id
                        });
                        let same_space_root = candidate_scope.is_some_and(|candidate| {
                            scope.space_id == candidate.space_id
                                && scope.root_resource_id == candidate.root_resource_id
                        });
                        // These closed event histories still own unresolved native
                        // work. Only isolation of an independently admitted new target
                        // is classified; no old send or completion is authorized.
                        let isolated_phase =
                            FileDependency::isolated_progress(progress, loaded.remote.is_some());
                        if (different_space_root || (same_space_root && candidate_target.is_some()))
                            && isolated_phase
                            && !progress.local_completed
                            && !progress.continued
                            && !progress.recorded_complete
                            && progress.source_removal.is_none()
                        {
                            let (manifest, original_directory) = decoder
                                .reference_manifest_metadata(
                                    &loaded.record.joined,
                                    &loaded.record.key.scope,
                                    budget,
                                )?;
                            if decoder.original_snapshot_state(
                                &manifest,
                                &*original_directory,
                                budget,
                                Some(&snapshot_history),
                            )? == StreamedAttemptState::NotAttempted
                            {
                                // The manifest/reference/reservation join above already
                                // authenticated the exact CreateFile destination, path,
                                // FileID, generation and full snapshot commitment.
                                let old = destination(&loaded.record.joined.intent)
                                    .map_err(|_| StoreError::CorruptEvidence)?;
                                let target_disjoint = different_space_root
                                    || (same_space_root
                                        && candidate_target.is_some_and(|target| {
                                            target.definitely_disjoint_from_file(
                                                &old.parent.remote.resource_id,
                                                &old.name,
                                                &manifest.binding().relative_path,
                                            )
                                        }));
                                if target_disjoint {
                                    let key = StreamedRecordKey::from_manifest(&manifest)?;
                                    // Preserve this record's original refusal before
                                    // its optional detail reads. Same-batch duplicates
                                    // are additionally rejected by the ordered fold.
                                    if space_exemptions.contains(&key) {
                                        return Err(StoreError::CorruptEvidence);
                                    }
                                    space_exemption = Some(key);
                                }
                            }
                        }
                        if include_details && !loaded.record.progress.recorded_complete {
                            let (manifest, original_directory) = decoder
                                .reference_manifest_metadata(
                                    &loaded.record.joined,
                                    &loaded.record.key.scope,
                                    budget,
                                )?;
                            let state = decoder.original_snapshot_state(
                                &manifest,
                                &*original_directory,
                                budget,
                                Some(&snapshot_history),
                            )?;
                            classification = Some(pending_classification(&loaded, state, eligible));
                        }
                        let dependency = if collect_dependencies {
                            let (manifest, original_directory) = decoder
                                .reference_manifest_metadata(
                                    &loaded.record.joined,
                                    &loaded.record.key.scope,
                                    budget,
                                )?;
                            let original_state = decoder.original_snapshot_state(
                                &manifest,
                                &*original_directory,
                                budget,
                                Some(&snapshot_history),
                            )?;
                            Some(FileDependency::from_decoded(
                                &loaded,
                                &manifest,
                                original_state,
                                eligible,
                            )?)
                        } else {
                            None
                        };
                        Ok((
                            row_unresolved,
                            usize::from(eligible),
                            space_exemption,
                            classification,
                            dependency,
                        ))
                    },
                )?;
                // Fold only a complete batch in original descriptor order.
                // Decoded records are dropped by each worker, not retained in
                // an additional scope-sized vector of authenticated plaintext.
                for (row_unresolved, gap, exemption, classification, dependency) in rows {
                    if let Some(dependency) = dependency
                        && let Some(dependencies) = dependencies.as_deref_mut()
                    {
                        dependencies.push(dependency);
                    }
                    unresolved += row_unresolved;
                    acknowledged_join_gaps += gap;
                    if let Some(key) = exemption {
                        if space_exemptions.contains(&key) {
                            return Err(StoreError::CorruptEvidence);
                        }
                        space_exemptions.push(key);
                    }
                    if let Some(classification) = classification {
                        let count = classifications.entry(classification).or_insert(0usize);
                        *count = count.checked_add(1).ok_or(StoreError::ScanLimit)?;
                    }
                }
            }
        }
        directory.verify()?;
    }
    files.verify()?;
    root.verify()?;
    let classifications = classifications
        .into_iter()
        .map(|(mut row, count)| {
            row.count = count;
            row
        })
        .collect();
    Ok((
        records,
        unresolved,
        acknowledged_join_gaps,
        classifications,
        space_exemptions,
    ))
}

pub(super) fn accounted_usage(
    root: &dyn Directory,
    protector: &dyn EditRecordProtector,
    budget: &mut Budget,
) -> Result<Inventory, StoreError> {
    let scopes = catalogs(root, protector, budget)?;
    let mut usage = Inventory {
        bytes: 0,
        entries: scopes.len().checked_mul(2).ok_or(StoreError::ScanLimit)?,
    };
    for (key, _) in scopes {
        usage.add(root.open(&format!("{key}.scope"))?.len()?)?;
        let directory = root.child(&key, false)?;
        let names = directory.entries(budget.remaining_entries())?;
        budget.entries(names.len())?;
        usage.entries = usage
            .entries
            .checked_add(names.len())
            .ok_or(StoreError::ScanLimit)?;
        for length in metadata_sizes_checked(&*directory, &names)? {
            usage.add(length)?;
        }
        directory.verify()?;
    }
    root.verify()?;
    Ok(usage)
}
#[cfg(all(test, windows))]
#[path = "namespace_file_store_group_tests.rs"]
mod group_tests;
#[cfg(all(test, windows))]
#[path = "namespace_file_store_owner_bench.rs"]
mod owner_bench;
#[cfg(all(test, unix))]
#[path = "namespace_file_store_tests.rs"]
mod tests;
