//! Serialized storage owner after the driver's authenticated Registry Live
//! transition. It supplies neither authentication nor upload/native authority.
//! Writes are routed here only by the writable packed Directory once a
//! process-global owner is installed for the exact physical state root.
use crate::recovery_admission::RecoveryAdmission;
use crate::recovery_body_pack::{BodyExtent, BodyExtentReader, BodyPack};
use crate::recovery_escrow::{
    ActivatedRuntimeGrant, Charge, PlannedRuntimeGrant, PrepaidWitnessSlot, RUNTIME_FRAME_SLACK,
    RuntimeGrantError, RuntimeRound, RuntimeTargetObservation, runtime_claim_probe,
    runtime_grant_probe, runtime_materialized_probe, runtime_uncertain_probe,
};
use crate::recovery_journal::{
    EntryExpectation, JournalContext, JournalHead, JournalMutation, RecordKey, RecoveryJournal,
    WitnessPersistence,
};
use crate::recovery_pack_driver::{
    ExistingOpenFailure, MigrationFailure, StorageParts, migrate_once, read_existing_live, witness,
};
use crate::recovery_pack_entries::{
    BlobPurpose, EntryPath, EntryValue, StoredEntry, UnboundEntries,
};
use crate::recovery_pack_migration::ObservedMigrationPlan;
use crate::recovery_packed_owner::CompleteTypedAccounting;
use crate::recovery_state::RecoveryStateRoot;
use crate::streamed_store::packed_decoder_directory::{
    decode_complete_unbound, refold_complete_unbound,
};
use crate::streamed_store::recovery_history_index::{DecodedHistoryIndex, DecodedV2Classification};
use crate::streamed_store::{DiscoveryBudget, StoreError, StorePolicy};
use crate::{
    ConfiguredRootIdentity, EditJournalScope, EditRecordProtector, LocalFileIdentity, ProviderScope,
};
use raiun_control_windows::PinnedFileIdentity;
use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::sync::{Arc, Mutex};
use zeroize::Zeroizing;

/// Maximum typed Entry rows per metadata frame (the core transaction bound).
const MAX_FRAME_ROWS: usize = 64;

/// Retirement of finished records (stage 2: completed folder intents and
/// closed never-sent intents only). `false` makes this build exactly the
/// stage-1 inert format: nothing ever writes a delete.
pub(super) const RETIREMENT_ENABLED: bool = true;

/// Explicit maintenance-only bootstrap for a deliberately reset TEST state.
/// This creates the ordinary empty v2 predecessor so the existing migration
/// and SQLite-import path can produce the normal generation-2 selection. It
/// is never called by ordinary open or missing-root recovery.
pub fn prepare_empty_v2_predecessor(
    state_directory: &std::path::Path,
    gui_state: bool,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence_for: &dyn Fn(Option<[u8; 32]>) -> Arc<dyn WitnessPersistence>,
) -> Result<(), StoreError> {
    let root = open_state_root(state_directory, gui_state)?;
    if crate::streamed_store::packed_runtime_directory::installed_for(root.identity()).is_some()
        || crate::streamed_store::sqlite_recovery_runtime::installed_for(root.identity()).is_some()
    {
        return Err(StoreError::Busy);
    }
    let context = JournalContext::from_original_state_identity(root.identity())?;
    if persistence_for(None)
        .read_authenticated(&context)?
        .is_some()
    {
        return Err(StoreError::IncompleteEvidence);
    }
    for name in [
        crate::recovery_admission::PACK_ROOT,
        crate::streamed_store::V2_STORE_ROOT,
    ] {
        match std::fs::symlink_metadata(root.path().join(name)) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Ok(_) | Err(_) => return Err(StoreError::IncompleteEvidence),
        }
    }
    let admission = RecoveryAdmission::new_admitted(Arc::clone(&root), protector, policy)?;
    let lease = admission.try_reserve_unscoped(0, 0)?;
    lease.verify()?;
    drop(lease);
    root.verify_path().map_err(|_| StoreError::Io)?;
    Ok(())
}
/// Best-effort: the first refusal stops retirement for this process only.
static RETIREMENT_STOPPED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);
static RETIRED_ROWS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Records found ineligible by shape this session (scope directory key, id)
/// and per-rule skip counts. Skipped records are never re-selected; a skip
/// never stops retirement. In memory only.
#[derive(Default)]
struct RetirementSkips {
    records: std::collections::BTreeSet<(String, String)>,
    rules: BTreeMap<&'static str, u64>,
}
static RETIREMENT_SKIPS: std::sync::Mutex<Option<RetirementSkips>> = std::sync::Mutex::new(None);

fn retirement_skipped(scope: &EditJournalScope, id: &str) -> bool {
    let Ok(key) = crate::streamed_store::scope_directory_name(scope) else {
        return false;
    };
    RETIREMENT_SKIPS.lock().is_ok_and(|skips| {
        skips
            .as_ref()
            .is_some_and(|skips| skips.records.contains(&(key, id.to_owned())))
    })
}

fn retirement_skip(scope: &EditJournalScope, id: &str, rule: &'static str) {
    let Ok(key) = crate::streamed_store::scope_directory_name(scope) else {
        return;
    };
    if let Ok(mut skips) = RETIREMENT_SKIPS.lock() {
        let skips = skips.get_or_insert_with(RetirementSkips::default);
        if skips.records.insert((key, id.to_owned())) {
            *skips.rules.entry(rule).or_default() += 1;
        }
    }
}

/// `origin:12,value:3` (fixed rule labels and counts only).
fn retirement_skip_summary() -> String {
    RETIREMENT_SKIPS
        .lock()
        .ok()
        .and_then(|skips| {
            skips.as_ref().map(|skips| {
                skips
                    .rules
                    .iter()
                    .map(|(rule, count)| format!("{}:{count}", rule.trim_start_matches("shape_")))
                    .collect::<Vec<_>>()
                    .join(",")
            })
        })
        .unwrap_or_default()
}

/// Standing bounded-purpose grant. One full original inventory covers a
/// finite batch of ordinary metadata frames AND bodies (STANDING_PURPOSE_BYTES
/// = 256 MiB, STANDING_PURPOSE_ENTRIES = 1024, roughly 60 ordinary creates),
/// each capped to 1/16 of the policy but never below the pending operation's
/// own measured need. An exhausted standing grant is ended (stays charged:
/// at most one batch tail is unspent) and a NEW one is minted; no grant is
/// ever enlarged.
pub(super) const STANDING_PURPOSE_FRAMES: usize = 64;
pub(super) const STANDING_PURPOSE_BYTES: u64 = 256 * 1024 * 1024;
pub(super) const STANDING_PURPOSE_ENTRIES: usize = 1024;
/// A body with no observed-round coverage uses the standing purpose grant when
/// it fits one batch; only a larger body mints a grant of its own.
pub(super) const STANDING_BODY_MAX: u64 = STANDING_PURPOSE_BYTES;
/// A standing grant with at least this unspent headroom is not discarded
/// (left charged and unusable) on the first body that does not fit.
pub(super) const STANDING_KEEP_MIN_BYTES: u64 = 8 * 1024 * 1024;
pub(super) const STANDING_KEEP_MIN_ENTRIES: usize = 64;
/// Per observed target metadata allowance carried by a round grant. Journal
/// entries committed by one ordinary new-file create through the packed
/// Directory (steady state, scope/catalog already present):
///   snapshot: reserve 1, body claim frame 1, materialize frame 2 (stage
///   Blob + Materialized row), publish 2 (body Blob + PublishedStage),
///   manifest 1, snapshot dispatch.lock 1, snapshot events 2 = 10;
///   namespace file join: intent 1, dispatch.lock 1, events 3 = 5.
/// Total ORDINARY_CREATE_ENTRIES = 15, plus ROUND_META_ENTRY_MARGIN = 5.
/// Bytes stay conservative (16 frames x 8 KiB nominal sealed frames).
pub(super) const ORDINARY_CREATE_ENTRIES: usize = 15;
pub(super) const ROUND_META_ENTRY_MARGIN: usize = 5;
pub(super) const ROUND_META_BYTES_PER_TARGET: u64 = 128 * 1024;
pub(super) const ROUND_META_ENTRIES_PER_TARGET: usize =
    ORDINARY_CREATE_ENTRIES + ROUND_META_ENTRY_MARGIN;

/// Result of one successful serialized write.
pub(super) struct RuntimeCommit {
    pub(super) changed: Vec<EntryPath>,
    pub(super) head: JournalHead,
}

/// Current committed object, copied out under the owner lock. Never retains
/// an Arc of the entry table (which would make every later commit Busy).
pub(super) enum PackedObject {
    Directory,
    EmptyLock {
        object_id: [u8; 32],
    },
    Inline {
        object_id: [u8; 32],
        sealed: Zeroizing<Vec<u8>>,
    },
    Body {
        object_id: [u8; 32],
        extent: BodyExtent,
    },
    PublishedStage,
}

#[derive(Clone, Eq, PartialEq, Ord, PartialOrd)]
struct ProviderKey(String, String, String, u32, u64);
impl ProviderKey {
    fn actual(provider: &ProviderScope, root: ConfiguredRootIdentity) -> Self {
        Self(
            provider.profile_id().into(),
            provider.account_id().into(),
            provider.server_origin().into(),
            root.volume_serial,
            root.file_index,
        )
    }
    fn of_scope(scope: &EditJournalScope) -> Self {
        Self(
            scope.profile_id.clone(),
            scope.account_subject.clone(),
            scope.server_origin.clone(),
            scope.root_volume_serial,
            scope.root_file_index,
        )
    }
}
struct BoundHistory {
    head: JournalHead,
    index: DecodedHistoryIndex,
    provider: ProviderScope,
    physical: ConfiguredRootIdentity,
}
struct OwnerState {
    accounting: CompleteTypedAccounting,
    slot: PrepaidWitnessSlot,
    histories: BTreeMap<ProviderKey, BoundHistory>,
    active_capture: bool,
    held: bool,
    /// Observed-round grant (primary path). Its metadata allowance serves ANY
    /// metadata write; its body bytes serve only its observed targets.
    round: Option<ActivatedRuntimeGrant>,
    /// Standing bounded-purpose metadata grant (fallback, see A2 constants).
    standing: Option<ActivatedRuntimeGrant>,
    /// A body that did not fit was served by a body-only local grant while the
    /// standing grant (with substantial headroom) was kept. A second
    /// consecutive miss replaces it, so per-file mints cannot repeat.
    standing_kept_on_miss: bool,
    /// scope_key -> scope, registered by SnapshotStore::from_directory. Used
    /// only to bind refold changes; an unknown key forces a full re-decode.
    scopes: BTreeMap<String, EditJournalScope>,
    /// Head every retained history was bound at when writes began, plus the
    /// cumulative changed paths since then. None = histories are current.
    history_base: Option<JournalHead>,
    history_changed: BTreeSet<EntryPath>,
    /// Deterministic complete-decode refusal for (provider/root, exact
    /// witnessed head). The same head is never re-decoded (a full O(rows)
    /// DPAPI pass) just to refuse again; any commit changes the head and
    /// clears it. Budget-dependent ScanLimit refusals are not cached.
    decode_refusals: BTreeMap<ProviderKey, (JournalHead, StoreError)>,
    /// Normal shutdown: no further write starts (an in-flight one finished
    /// before this was set, because it is set under the same owner mutex).
    closed: bool,
}

/// No path/count constructor, Deserialize or capability cloning. Construction
/// consumes private driver parts only after exact activation and post-proofs.
pub(super) struct PackedRuntimeOwner {
    journal: Arc<Mutex<RecoveryJournal>>,
    bodies: Arc<Mutex<BodyPack>>,
    state: Arc<RecoveryStateRoot>,
    policy: StorePolicy,
    protector: Arc<dyn EditRecordProtector>,
    persistence: Arc<dyn WitnessPersistence>,
    /// Lease-free coordinator; capacity is minted per grant only.
    admission: RecoveryAdmission,
    owner: Mutex<OwnerState>,
    /// In-process EmptyLock table (packed quota/dispatch locks). Independent
    /// mutex: never held while taking `owner`, `journal` or `bodies`.
    locks: Mutex<BTreeMap<EntryPath, std::thread::ThreadId>>,
    lock_released: std::sync::Condvar,
    /// Last few non-secret timing/refusal notes: fixed labels, milliseconds
    /// and a StoreError variant only (no paths, ids or content).
    diagnostics: Mutex<std::collections::VecDeque<(&'static str, u64, Option<StoreError>)>>,
    /// Numbers-only complete-history scan usage (fixed label, consumed and
    /// allowed bytes/entries, journal bytes, records), newest last, max 4.
    scan_usage: Mutex<std::collections::VecDeque<String>>,
}

/// A failed attachment retains the actual exclusive native owners. The
/// enclosing broker keeps this capsule and stops; it cannot retry a constructor.
pub(super) struct RuntimeAttachmentFailure {
    error: StoreError,
    _retained: Arc<PackedRuntimeOwner>,
}
impl RuntimeAttachmentFailure {
    pub(super) fn error(&self) -> StoreError {
        self.error
    }
}

/// Immutable selected object metadata. Logical IDs are never NTFS file IDs.
pub(super) struct SelectedObject {
    pub(super) object_id: [u8; 32],
    pub(super) expectation: EntryExpectation,
    pub(super) kind: SelectedKind,
}
pub(super) enum SelectedKind {
    Directory,
    EmptyLock,
    Inline { length: usize },
    Body(BodyExtent),
}

type EncodedRow = (RecordKey, Zeroizing<Vec<u8>>, Option<EntryExpectation>);
type Rows = Vec<(StoredEntry, Option<EntryExpectation>)>;

fn encode_rows(
    rows: &[(StoredEntry, Option<EntryExpectation>)],
) -> Result<Vec<EncodedRow>, StoreError> {
    rows.iter()
        .map(|(entry, expected)| Ok((entry.path().key()?, entry.encode()?, *expected)))
        .collect()
}

fn mutations_of(encoded: &[EncodedRow]) -> Vec<JournalMutation<'_>> {
    encoded
        .iter()
        .map(|(key, payload, expected)| match expected {
            Some(expected) => JournalMutation::replace(*key, *expected, payload.as_slice()),
            None => JournalMutation::insert(*key, payload.as_slice()),
        })
        .collect()
}

/// Exact sealed frame length of a PURE preparation (no append) plus slack.
fn measure(
    core: &mut RecoveryJournal,
    mutations: &[JournalMutation<'_>],
    budget: &mut u64,
) -> Result<u64, StoreError> {
    core.precheck_batch(mutations)?;
    let prepared = core.prepare_batch(mutations, budget)?;
    prepared
        .requirement()
        .physical_bytes()
        .checked_add(RUNTIME_FRAME_SLACK)
        .ok_or(StoreError::Quota)
}

fn store_error(error: RuntimeGrantError) -> StoreError {
    match error {
        RuntimeGrantError::Exhausted => StoreError::Quota,
        RuntimeGrantError::Failed(error) => error,
    }
}

fn path_folded(path: &EntryPath) -> String {
    let mut parts = Vec::new();
    let mut current = Some(path.clone());
    while let Some(path) = current {
        if let Some(name) = path.name() {
            parts.push(name.to_ascii_lowercase());
        }
        current = path.parent();
    }
    let mut folded = String::new();
    for part in parts.iter().rev() {
        folded.push('/');
        folded.push_str(part);
    }
    folded
}

/// The 64-hex scope component directly containing this record, if any.
fn scope_key_of(path: &EntryPath) -> Option<String> {
    let name = path.parent()?.name()?.to_owned();
    (name.len() == 64
        && name
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)))
    .then_some(name)
}

fn is_hex_key(name: &str) -> bool {
    name.len() == 64
        && name
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Namespace STRUCTURE only, never a record: the v2 root itself, any direct
/// child of it (quota.lock, `<key>.scope` catalogs, `<key>` scope directories,
/// store container directories), and a container's own `<key>`/`<key>.scope`
/// children. No original decoder projects these as history facts; every
/// record change inside them is still refolded with its exact scope, and the
/// stores themselves re-check scope-union limits before creating catalogs.
fn is_structural(path: &EntryPath) -> bool {
    let Ok(v2) = EntryPath::root().child(crate::streamed_store::V2_STORE_ROOT) else {
        return false;
    };
    if path == &v2 {
        return true;
    }
    let Some(parent) = path.parent() else {
        return false;
    };
    if parent == v2 {
        return true;
    }
    if parent.parent().as_ref() == Some(&v2)
        && !parent.name().is_some_and(is_hex_key)
        && let Some(name) = path.name()
    {
        return is_hex_key(name) || name.strip_suffix(".scope").is_some_and(is_hex_key);
    }
    false
}

#[derive(Clone, Copy)]
enum Which {
    Round,
    Standing,
    Local,
}

impl PackedRuntimeOwner {
    pub(super) fn from_activated(
        parts: StorageParts,
    ) -> Result<Arc<Self>, RuntimeAttachmentFailure> {
        let (journal, bodies, slot, accounting, state, policy, protector, persistence, admission) =
            parts.into_parts();
        let runtime = Arc::new(Self {
            journal,
            bodies,
            state,
            policy,
            protector,
            persistence,
            admission,
            owner: Mutex::new(OwnerState {
                accounting,
                slot,
                histories: BTreeMap::new(),
                active_capture: false,
                held: false,
                round: None,
                standing: None,
                standing_kept_on_miss: false,
                scopes: BTreeMap::new(),
                history_base: None,
                history_changed: BTreeSet::new(),
                decode_refusals: BTreeMap::new(),
                closed: false,
            }),
            locks: Mutex::new(BTreeMap::new()),
            lock_released: std::sync::Condvar::new(),
            diagnostics: Mutex::new(std::collections::VecDeque::new()),
            scan_usage: Mutex::new(std::collections::VecDeque::new()),
        });
        if let Ok(mut notes) = OPEN_NOTES.lock() {
            for (label, elapsed, error) in notes.drain(..) {
                runtime.note_diag(label, elapsed, error);
            }
        }
        open_stage("attach_binding");
        let result = runtime.checked(|owner, _| {
            let original = runtime.admission.policy();
            if !owner.accounting.has_import_seal()
                || runtime.admission.state_identity() != runtime.state.identity()
                || (
                    original.max_content_bytes,
                    original.max_state_bytes,
                    original.max_entries,
                    original.max_metadata_bytes_per_scan,
                ) != (
                    runtime.policy.max_content_bytes,
                    runtime.policy.max_state_bytes,
                    runtime.policy.max_entries,
                    runtime.policy.max_metadata_bytes_per_scan,
                )
            {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok(())
        });
        // Deterministic restart resolution of an interrupted upload append
        // (see verify_layout): recorded Uncertain, charged, never read.
        let result = result.and_then(|()| {
            open_stage("attach_resolve_tail");
            runtime.resolve_unresolved_tail()
        });
        // Numbers-only entry-quota observation: the binding LIVE charge
        // (bootstrap + current rows + live grants), journal items ever
        // written (integrity only), delete items in the journal, limit.
        if let (Ok(owner), Ok(core)) = (runtime.owner.lock(), runtime.journal.lock())
            && let Ok(charge) = owner.accounting.capacity_charge()
            && let Ok(mut usage) = runtime.scan_usage.lock()
        {
            usage.push_back(format!(
                "entry_quota live={} journal_items={} retired_total={} limit={}",
                charge.entries,
                core.charged_entries(),
                core.retired_items(),
                runtime.policy.max_entries
            ));
            usage.push_back(format!(
                "byte_quota charged={} physical={} limit={}",
                charge
                    .physical_bytes
                    .saturating_add(charge.reservation_bytes),
                owner
                    .accounting
                    .head()
                    .length()
                    .saturating_add(owner.accounting.body_bytes()),
                runtime.policy.max_state_bytes
            ));
        }
        match result {
            Ok(()) => {
                open_stage("attached");
                Ok(runtime)
            }
            Err(error) => Err(RuntimeAttachmentFailure {
                error,
                _retained: runtime,
            }),
        }
    }

    pub(super) fn state_identity(&self) -> PinnedFileIdentity {
        self.state.identity()
    }
    pub(super) fn policy(&self) -> StorePolicy {
        self.policy
    }

    fn verify(&self, owner: &mut OwnerState, remaining: &mut u64) -> Result<(), StoreError> {
        if owner.held {
            return Err(StoreError::IncompleteEvidence);
        }
        self.state.verify_path().map_err(|_| StoreError::Io)?;
        let mut core = self.journal.lock().map_err(|_| StoreError::Io)?;
        let mut body = self.bodies.lock().map_err(|_| StoreError::Io)?;
        let mut usage = core.verified_pack_usage(remaining)?;
        owner.accounting.reverify(&mut usage, &mut body)
    }
    fn hold(&self, owner: &mut OwnerState) {
        owner.held = true;
        // Held grants stay retained (charged, never refunded/reissued).
        if let Some(grant) = owner.round.as_mut() {
            grant.hold();
        }
        if let Some(grant) = owner.standing.as_mut() {
            grant.hold();
        }
        owner.slot.hold();
        if let Ok(mut core) = self.journal.lock() {
            core.hold_for_witness_failure();
        }
        if let Ok(mut body) = self.bodies.lock() {
            body.hold();
        }
    }
    fn checked<T>(
        &self,
        operation: impl FnOnce(&mut OwnerState, &mut u64) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let mut owner = self.owner.lock().map_err(|_| StoreError::Io)?;
        if owner.active_capture {
            return Err(StoreError::Busy);
        }
        let mut remaining = self.policy.max_metadata_bytes_per_scan;
        let result = (|| {
            self.verify(&mut owner, &mut remaining)?;
            let value = operation(&mut owner, &mut remaining)?;
            self.verify(&mut owner, &mut remaining)?;
            Ok(value)
        })();
        if result.is_err() {
            self.hold(&mut owner);
        }
        result
    }

    /// Bring every retained history to the current head: histories still at
    /// the pre-write base are refolded with the cumulative changed paths via
    /// the original apply_duplicate_refolds/apply_refolds; any refold failure,
    /// unresolvable scope or other head discards that history so it is fully
    /// re-decoded by the original complete decoder on next use. A refold
    /// failure is projection-only and never holds the store.
    fn refold_all(&self, owner: &mut OwnerState, budget: &mut DiscoveryBudget) {
        let Some(base) = owner.history_base else {
            return;
        };
        let OwnerState {
            accounting,
            histories,
            scopes,
            history_changed,
            ..
        } = owner;
        let head = accounting.head();
        let changes = history_changed
            .iter()
            .filter(|path| !is_structural(path))
            .map(|path| {
                scope_key_of(path)
                    .and_then(|key| scopes.get(&key).cloned())
                    .map(|scope| (path.clone(), scope))
            })
            .collect::<Option<Vec<_>>>();
        // The SAME retained-history policy the bound index was built under.
        // The fixed per-scan policy here compared the ALREADY-BOUND projection
        // size (tens of MB) against 64 MiB in projection_charge, refusing every
        // refold instantly with ScanLimit and forcing a complete rebuild.
        let refold_policy = self
            .policy
            .retained_history(head.length(), accounting.record_count());
        let rows = changes.as_ref().map_or(0, Vec::len);
        let keys = histories.keys().cloned().collect::<Vec<_>>();
        for key in keys {
            let started = std::time::Instant::now();
            let before = (
                budget.remaining_metadata_bytes(),
                budget.remaining_entries(),
            );
            let keep = match (&changes, histories.get_mut(&key)) {
                (Some(changes), Some(history)) if history.head == base => refold_complete_unbound(
                    &mut history.index,
                    Arc::clone(accounting.entries()),
                    Arc::clone(&self.journal),
                    Arc::clone(&self.bodies),
                    Arc::clone(&self.state),
                    accounting.context(),
                    head,
                    accounting.body_identity(),
                    accounting.body_bytes(),
                    Arc::clone(&self.protector),
                    refold_policy,
                    &history.provider,
                    history.physical,
                    changes,
                    budget,
                )
                .inspect(|()| {
                    REFOLDS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                })
                .inspect_err(|error| {
                    self.note_diag("history_refold_refused", started.elapsed(), Some(*error));
                })
                .is_ok()
                .then(|| self.note_refold(started, rows, before, budget, true))
                .or_else(|| {
                    self.note_refold(started, rows, before, budget, false);
                    None
                })
                .is_some(),
                (None, Some(history)) => {
                    // A changed path outside every registered scope: no delta
                    // refold is possible; the next use rebuilds completely.
                    let keep = history.head == head;
                    if !keep {
                        self.note_diag("history_refold_unscoped", std::time::Duration::ZERO, None);
                    }
                    keep
                }
                (_, Some(history)) => {
                    let keep = history.head == head;
                    if !keep {
                        self.note_diag(
                            "history_refold_stale_base",
                            std::time::Duration::ZERO,
                            None,
                        );
                    }
                    keep
                }
                (_, None) => false,
            };
            match (keep, histories.get_mut(&key)) {
                (true, Some(history)) => history.head = head,
                _ => {
                    histories.remove(&key);
                }
            }
        }
        owner.history_base = None;
        owner.history_changed.clear();
    }

    /// Bootstrap exactly once for each ACTUAL admitted provider/root. It uses
    /// the original complete decoders and caller budget; no stored clean flag.
    /// Stale histories are refolded (or re-decoded) to the current head first.
    pub(super) fn classify_fresh(
        &self,
        provider: &ProviderScope,
        physical: ConfiguredRootIdentity,
        candidate: &crate::EditJournalScope,
        target: Option<&crate::fresh_create_target::FreshCreateTarget>,
        namespace_configured: bool,
        budget: &mut DiscoveryBudget,
    ) -> Result<DecodedV2Classification, StoreError> {
        let mut owner = self.owner.lock().map_err(|_| StoreError::Io)?;
        if owner.active_capture {
            return Err(StoreError::Busy);
        }
        // Hold ONLY when the core/body binding verify fails. A decode or
        // classification refusal (Invalid, IncompleteEvidence, ScanLimit, ...)
        // refuses this create only, exactly as loose mode did; the affected
        // history is discarded and rebuilt by the complete decoder next time.
        let before = budget.remaining_metadata_bytes();
        let mut remaining = before;
        if let Err(error) = self.verify(&mut owner, &mut remaining) {
            self.hold(&mut owner);
            return Err(error);
        }
        budget.charge_external_scan(
            0,
            before.checked_sub(remaining).ok_or(StoreError::ScanLimit)?,
        )?;
        // History maintenance is its OWN pass with an allowance derived from
        // the retained store, never the per-create allowance: a refold (delta)
        // or, if impossible, one complete rebuild must not be refused merely
        // because history grew (if a commit was admitted, creates proceed).
        let history_policy = self.policy.retained_history(
            owner.accounting.history_scan_basis(),
            owner.accounting.record_count(),
        );
        let mut history_budget = DiscoveryBudget::new(history_policy);
        self.refold_all(&mut owner, &mut history_budget);
        let key = ProviderKey::actual(provider, physical);
        let head = owner.accounting.head();
        let classified = (|| {
            if !owner.histories.contains_key(&key) {
                if let Some((refused_head, error)) = owner.decode_refusals.get(&key)
                    && *refused_head == head
                {
                    return Err(*error);
                }
                let accounting = &owner.accounting;
                let started = std::time::Instant::now();
                let index = decode_complete_unbound(
                    Arc::clone(accounting.entries()),
                    Arc::clone(&self.journal),
                    Arc::clone(&self.bodies),
                    Arc::clone(&self.state),
                    accounting.context(),
                    head,
                    accounting.body_identity(),
                    accounting.body_bytes(),
                    Arc::clone(&self.protector),
                    history_policy,
                    provider,
                    physical,
                    &mut history_budget,
                )
                .inspect_err(|error| {
                    self.note_diag("classify_rebuild_refused", started.elapsed(), Some(*error));
                    if *error != StoreError::ScanLimit {
                        owner.decode_refusals.insert(key.clone(), (head, *error));
                    }
                })?;
                REBUILDS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                self.note_diag("classify_rebuild", started.elapsed(), None);
                owner.histories.insert(
                    key.clone(),
                    BoundHistory {
                        head,
                        index,
                        provider: provider.clone(),
                        physical,
                    },
                );
            }
            let history = owner
                .histories
                .get(&key)
                .ok_or(StoreError::IncompleteEvidence)?;
            if history.head != head {
                return Err(StoreError::IncompleteEvidence);
            }
            history
                .index
                .classify_v2(provider, physical, candidate, target, namespace_configured)
        })();
        if REBUILDS.load(std::sync::atomic::Ordering::Relaxed) != 0 || classified.is_err() {
            self.note_scan(
                "classify_history",
                history_policy,
                &history_budget,
                head.length(),
                owner.accounting.record_count(),
            );
        }
        if classified.is_err() {
            owner.histories.remove(&key);
        }
        let before = budget.remaining_metadata_bytes();
        let mut remaining = before;
        if let Err(error) = self.verify(&mut owner, &mut remaining) {
            self.hold(&mut owner);
            return Err(error);
        }
        let pending = classified?;
        budget.charge_external_scan(
            0,
            before.checked_sub(remaining).ok_or(StoreError::ScanLimit)?,
        )?;
        Ok(pending)
    }

    /// Bind (decode once, or refold to the current head) this provider/root's
    /// complete original-decoder history OUTSIDE any per-operation deadline,
    /// e.g. at connect. Best effort: any decode refusal leaves no history and
    /// is reported again (inside its own deadline) by the next classify.
    /// Holds only when the full core/body verify fails.
    pub(super) fn prewarm_history(
        &self,
        provider: &ProviderScope,
        physical: ConfiguredRootIdentity,
    ) -> Result<(), StoreError> {
        let mut owner = self.owner.lock().map_err(|_| StoreError::Io)?;
        if owner.active_capture {
            return Err(StoreError::Busy);
        }
        let mut remaining = self.policy.max_metadata_bytes_per_scan;
        if let Err(error) = self.verify(&mut owner, &mut remaining) {
            self.hold(&mut owner);
            return Err(error);
        }
        // ONE complete pass over the retained history: its allowance scales
        // with the authenticated journal length / current record count,
        // bounded by the owner policy and hard ceilings (never unbounded).
        let journal_bytes = owner.accounting.head().length();
        let records = owner.accounting.record_count();
        // Basis = journal + metadata Blob bytes (see history_scan_basis).
        let policy = self
            .policy
            .retained_history(owner.accounting.history_scan_basis(), records);
        let mut budget = DiscoveryBudget::new(policy);
        self.refold_all(&mut owner, &mut budget);
        let key = ProviderKey::actual(provider, physical);
        if owner.histories.contains_key(&key) {
            return Ok(());
        }
        let head = owner.accounting.head();
        if owner
            .decode_refusals
            .get(&key)
            .is_some_and(|(refused, _)| *refused == head)
        {
            return Ok(());
        }
        let accounting = &owner.accounting;
        let decoded = decode_complete_unbound(
            Arc::clone(accounting.entries()),
            Arc::clone(&self.journal),
            Arc::clone(&self.bodies),
            Arc::clone(&self.state),
            accounting.context(),
            head,
            accounting.body_identity(),
            accounting.body_bytes(),
            Arc::clone(&self.protector),
            policy,
            provider,
            physical,
            &mut budget,
        );
        self.note_scan("prewarm_decode", policy, &budget, journal_bytes, records);
        if let Err(error) = &decoded {
            self.note_diag(
                "prewarm_decode_refused",
                std::time::Duration::ZERO,
                Some(*error),
            );
        }
        if let Err(error) = &decoded
            && *error != StoreError::ScanLimit
        {
            owner.decode_refusals.insert(key.clone(), (head, *error));
        }
        if let Ok(index) = decoded {
            owner.histories.insert(
                key,
                BoundHistory {
                    head,
                    index,
                    provider: provider.clone(),
                    physical,
                },
            );
        }
        let mut remaining = self.policy.max_metadata_bytes_per_scan;
        if let Err(error) = self.verify(&mut owner, &mut remaining) {
            self.hold(&mut owner);
            return Err(error);
        }
        Ok(())
    }

    /// The namespace summary of this provider/root's bound history refolded to
    /// the CURRENT witnessed head, if one is bound (connect prewarm). None
    /// keeps the original complete summary decoder path. Read-only.
    pub(crate) fn bound_namespace_summary(
        &self,
        provider: &ProviderScope,
        physical: ConfiguredRootIdentity,
    ) -> Option<crate::streamed_store::namespace_rename_store::NamespaceHistorySummary> {
        self.observe(|owner| {
            let mut budget = DiscoveryBudget::new(self.policy);
            self.refold_all(owner, &mut budget);
            let head = owner.accounting.head();
            Ok(owner
                .histories
                .get(&ProviderKey::actual(provider, physical))
                .filter(|history| history.head == head)
                .and_then(|history| history.index.namespace_summary()))
        })
        .ok()
        .flatten()
    }

    /// Scopes with never-sent directory intents in the bound current history.
    pub(crate) fn unsent_directory_scopes(
        &self,
        provider: &ProviderScope,
        physical: ConfiguredRootIdentity,
    ) -> Vec<EditJournalScope> {
        self.observe(|owner| {
            let head = owner.accounting.head();
            Ok(owner
                .histories
                .get(&ProviderKey::actual(provider, physical))
                .filter(|history| history.head == head)
                .map(|history| history.index.unsent_directory_scopes())
                .unwrap_or_default())
        })
        .unwrap_or_default()
    }

    /// Exact duplicate predicate from a bound history at the CURRENT head.
    /// None (no bound/current history) keeps the original full decoder path.
    pub(super) fn file_create_duplicate(
        &self,
        scope: &EditJournalScope,
        snapshot: &[u8; 32],
        file: LocalFileIdentity,
        parent: LocalFileIdentity,
        name: &str,
    ) -> Result<Option<bool>, StoreError> {
        self.checked(|owner, _| {
            let mut budget = DiscoveryBudget::new(self.policy);
            self.refold_all(owner, &mut budget);
            let head = owner.accounting.head();
            // The duplicate index is global across scopes; prefer this provider.
            let history = owner
                .histories
                .get(&ProviderKey::of_scope(scope))
                .or_else(|| owner.histories.values().next())
                .filter(|history| history.head == head);
            // An invalidated/unavailable projection is never "no duplicate":
            // it returns None so the original complete decoder path runs.
            Ok(history.and_then(|history| {
                history
                    .index
                    .file_create_duplicate(scope, snapshot, file, parent, name)
                    .ok()
            }))
        })
    }

    pub(super) fn selected(&self, path: &EntryPath) -> Result<SelectedObject, StoreError> {
        self.checked(|owner, _| {
            let (expectation, entry) = owner
                .accounting
                .entries()
                .get(path)?
                .ok_or(StoreError::IncompleteEvidence)?;
            let kind = match entry.value() {
                EntryValue::Directory => SelectedKind::Directory,
                EntryValue::EmptyLock => SelectedKind::EmptyLock,
                EntryValue::InlineProtectedMetadata { sealed } => SelectedKind::Inline {
                    length: sealed.len(),
                },
                EntryValue::Blob {
                    purpose: crate::recovery_pack_entries::BlobPurpose::Retired,
                    ..
                } => return Err(StoreError::IncompleteEvidence),
                EntryValue::Blob { extent, .. } => SelectedKind::Body(extent.clone()),
                EntryValue::PublishedStage { .. } => return Err(StoreError::IncompleteEvidence),
            };
            Ok(SelectedObject {
                object_id: entry.object_id(),
                expectation: *expectation,
                kind,
            })
        })
    }

    /// Caller has already debited the original sealed-metadata read allowance.
    /// Neither open, descriptor inspection nor seek clones ciphertext early.
    pub(super) fn read_inline_after_debit(
        &self,
        path: &EntryPath,
        object: &SelectedObject,
    ) -> Result<Zeroizing<Vec<u8>>, StoreError> {
        self.checked(|owner, _| {
            let (expectation, entry) = owner
                .accounting
                .entries()
                .get(path)?
                .ok_or(StoreError::IncompleteEvidence)?;
            let SelectedKind::Inline { length } = &object.kind else {
                return Err(StoreError::Invalid);
            };
            if expectation != &object.expectation || entry.object_id() != object.object_id {
                return Err(StoreError::IncompleteEvidence);
            }
            let EntryValue::InlineProtectedMetadata { sealed } = entry.value() else {
                return Err(StoreError::CorruptEvidence);
            };
            if sealed.len() != *length {
                return Err(StoreError::CorruptEvidence);
            }
            Ok(Zeroizing::new(sealed.clone()))
        })
    }

    /// Selected bodies retain the exclusive native owner and immutable extent,
    /// not a fixed global metadata head across a long SDK upload read.
    pub(super) fn body_reader(&self, path: &EntryPath) -> Result<BodyExtentReader, StoreError> {
        let object = self.selected(path)?;
        let SelectedKind::Body(extent) = object.kind else {
            return Err(StoreError::Invalid);
        };
        BodyPack::reader(Arc::clone(&self.bodies), extent)
    }

    // ---------------- read API for the writable packed Directory ----------------

    /// Like `checked`, but an ordinary refusal from `read` (absent path, wrong
    /// kind, limit) does NOT hold the store; only a failed integrity verify
    /// before/after the read holds. Reads copy data out; no view escapes.
    fn observe<T>(
        &self,
        read: impl FnOnce(&mut OwnerState) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let mut owner = self.owner.lock().map_err(|_| StoreError::Io)?;
        if owner.active_capture {
            return Err(StoreError::Busy);
        }
        // ONE binding check per held-lock read. Every mutation (and its full
        // DPAPI head re-authentication) happens only under this same mutex in
        // write(), so the in-memory fold cannot change during this read.
        if let Err(error) = self.verify_light(&mut owner) {
            self.hold(&mut owner);
            return Err(error);
        }
        read(&mut owner)
    }

    /// Read-path binding check WITHOUT re-reading/decrypting the head frame:
    /// owner not held, the exact witnessed head and native journal length
    /// (exclusive owned handle), live-owner nonce/context, and the exact body
    /// identity/tail. The full authenticated head proof (verify) still runs
    /// before and after every write, at open, and per fresh-create query.
    fn verify_light(&self, owner: &mut OwnerState) -> Result<(), StoreError> {
        if owner.held || !owner.accounting.has_import_seal() {
            return Err(StoreError::IncompleteEvidence);
        }
        let head = owner.accounting.head();
        let nonce = owner.accounting.live_owner_nonce();
        {
            let mut core = self.journal.lock().map_err(|_| StoreError::Io)?;
            if core.context() != owner.accounting.context() || core.live_owner_nonce() != nonce {
                return Err(StoreError::IncompleteEvidence);
            }
            core.verify_owned_view(head)?;
        }
        let mut body = self.bodies.lock().map_err(|_| StoreError::Io)?;
        if body.context() != owner.accounting.context()
            || body.identity() != owner.accounting.body_identity()
            || body.live_owner_nonce() != nonce
            || body.checked_length()? != owner.accounting.body_bytes()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    }

    pub(super) fn store_id(&self) -> Result<[u8; 16], StoreError> {
        self.observe(|owner| Ok(owner.accounting.head().store_id()))
    }

    /// Absent is Ok(None); every other failure is an error.
    pub(super) fn read_object(&self, path: &EntryPath) -> Result<Option<PackedObject>, StoreError> {
        self.observe(|owner| {
            let Some((_, entry)) = owner.accounting.entries().get(path)? else {
                return Ok(None);
            };
            Ok(Some(match entry.value() {
                EntryValue::Directory => PackedObject::Directory,
                EntryValue::EmptyLock => PackedObject::EmptyLock {
                    object_id: entry.object_id(),
                },
                EntryValue::InlineProtectedMetadata { sealed } => PackedObject::Inline {
                    object_id: entry.object_id(),
                    sealed: Zeroizing::new(sealed.clone()),
                },
                // Retired: retained, charged, never readable.
                EntryValue::Blob {
                    purpose: crate::recovery_pack_entries::BlobPurpose::Retired,
                    ..
                } => PackedObject::PublishedStage,
                EntryValue::Blob { extent, .. } => PackedObject::Body {
                    object_id: entry.object_id(),
                    extent: extent.clone(),
                },
                EntryValue::PublishedStage { .. } => PackedObject::PublishedStage,
            }))
        })
    }

    /// The exact readable object still occupies `path` (no PublishedStage).
    pub(super) fn object_current(
        &self,
        path: &EntryPath,
        object_id: [u8; 32],
    ) -> Result<(), StoreError> {
        self.observe(|owner| {
            let (_, entry) = owner
                .accounting
                .entries()
                .get(path)?
                .ok_or(StoreError::IncompleteEvidence)?;
            if entry.object_id() != object_id
                || matches!(
                    entry.value(),
                    EntryValue::PublishedStage { .. } | EntryValue::Directory
                )
            {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok(())
        })
    }

    pub(super) fn require_directory(&self, path: &EntryPath) -> Result<(), StoreError> {
        self.observe(|owner| match owner.accounting.entries().get(path)? {
            Some((_, entry)) if matches!(entry.value(), EntryValue::Directory) => Ok(()),
            _ => Err(StoreError::IncompleteEvidence),
        })
    }

    pub(super) fn read_children(
        &self,
        path: &EntryPath,
        limit: usize,
    ) -> Result<Vec<String>, StoreError> {
        self.observe(|owner| owner.accounting.entries().children(path, limit))
    }

    pub(super) fn read_selected_record_entries(
        &self,
        path: &EntryPath,
        id: &str,
        limit: usize,
    ) -> Result<Vec<String>, StoreError> {
        self.observe(|owner| {
            owner
                .accounting
                .entries()
                .selected_record_entries(path, id, limit)
        })
    }

    /// Descriptor lengths only; never reads ciphertext.
    pub(super) fn read_sizes(
        &self,
        directory: &EntryPath,
        names: &[String],
    ) -> Result<Vec<u64>, StoreError> {
        self.observe(|owner| {
            names
                .iter()
                .map(|name| {
                    let path = directory.child(name)?;
                    let (_, entry) = owner
                        .accounting
                        .entries()
                        .get(&path)?
                        .ok_or(StoreError::IncompleteEvidence)?;
                    match entry.value() {
                        EntryValue::EmptyLock => Ok(0),
                        EntryValue::InlineProtectedMetadata { sealed } => Ok(sealed.len() as u64),
                        EntryValue::Blob { extent, .. } => Ok(extent.length()),
                        EntryValue::Directory | EntryValue::PublishedStage { .. } => {
                            Err(StoreError::IncompleteEvidence)
                        }
                    }
                })
                .collect()
        })
    }

    pub(super) fn open_body(&self, extent: BodyExtent) -> Result<BodyExtentReader, StoreError> {
        BodyPack::reader(Arc::clone(&self.bodies), extent)
    }

    /// Authoritative packed usage for SnapshotStore::inventory in packed mode:
    /// bootstrap + every escrow grant maximum (spent, pending, uncertain AND
    /// unspent). Over-counts by design; the escrow grant is the enforcement.
    /// Route an external RecoveryAdmission reservation (edit journal, scope
    /// catalog, journal open, ...) through the complete original inventory
    /// with THIS owner's typed pack charge observed under its own mutex.
    /// Callers hold no owner lock; the returned OS quota lease is theirs.
    pub(crate) fn reserve_external(
        &self,
        admission: &RecoveryAdmission,
        additional_bytes: u64,
        additional_entries: usize,
    ) -> Result<crate::recovery_admission::RecoveryAdmissionLease, StoreError> {
        if admission.state_identity() != self.state.identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        self.observe(|owner| {
            let mut core = self.journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = self.bodies.lock().map_err(|_| StoreError::Io)?;
            let mut budget = self.policy.max_metadata_bytes_per_scan;
            let mut usage = core.verified_pack_usage(&mut budget)?;
            admission.reserve_with_typed_pack(
                &mut owner.accounting,
                &mut usage,
                &mut body,
                additional_bytes,
                additional_entries,
            )
        })
    }

    pub(super) fn capacity_usage(&self) -> Result<(u64, usize), StoreError> {
        self.observe(|owner| {
            let charge = owner.accounting.capacity_charge()?;
            Ok((
                charge
                    .physical_bytes
                    .checked_add(charge.reservation_bytes)
                    .ok_or(StoreError::Quota)?,
                charge.entries,
            ))
        })
    }

    /// Private ciphertext-only spool directory under the admitted state root
    /// (see recovery_admission::SPOOL_ROOT; charged by every full inventory).
    pub(super) fn spool_directory(
        &self,
    ) -> Result<Arc<raiun_control_windows::PrivateDirectory>, StoreError> {
        self.state.verify_path().map_err(|_| StoreError::Io)?;
        let parent = raiun_control_windows::PinnedDirectory::open(self.state.path())
            .map_err(|_| StoreError::Io)?;
        if parent.identity() != self.state.identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        let directory = raiun_control_windows::PrivateDirectory::create_or_open_under(
            &parent,
            std::ffi::OsStr::new(crate::recovery_admission::SPOOL_ROOT),
        )
        .map_err(|_| StoreError::Io)?;
        self.state.verify_path().map_err(|_| StoreError::Io)?;
        Ok(Arc::new(directory))
    }

    /// A scope already registered by an actual store open for this exact
    /// provider/root (never fabricated). Budget binding only.
    fn registered_scope_for(
        &self,
        provider: &ProviderScope,
        root: ConfiguredRootIdentity,
    ) -> Result<Option<EditJournalScope>, StoreError> {
        let owner = self.owner.lock().map_err(|_| StoreError::Io)?;
        if owner.held {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(owner
            .scopes
            .values()
            .find(|scope| {
                scope.profile_id == provider.profile_id()
                    && scope.account_subject == provider.account_id()
                    && scope.server_origin == provider.server_origin()
                    && scope.root_volume_serial == root.volume_serial
                    && scope.root_file_index == root.file_index
            })
            .cloned())
    }

    pub(super) fn note_scope(&self, key: &str, scope: &EditJournalScope) -> Result<(), StoreError> {
        let mut owner = self.owner.lock().map_err(|_| StoreError::Io)?;
        if owner.held {
            return Err(StoreError::IncompleteEvidence);
        }
        match owner.scopes.get(key) {
            Some(existing) if existing != scope => Err(StoreError::CorruptEvidence),
            Some(_) => Ok(()),
            None => {
                owner.scopes.insert(key.to_owned(), scope.clone());
                Ok(())
            }
        }
    }

    /// In-process exclusive lock on an EmptyLock entry. All packed writes are
    /// serialized by this single owner; this preserves mutual exclusion among
    /// threads of the only writer process. Busy when already held.
    ///
    /// A packed lock holder spans whole prepaid commits (seconds, not the
    /// loose milliseconds), so a holder on ANOTHER thread is waited for up to
    /// LOCK_WAIT before Busy; exclusion is unchanged. Re-acquisition by the
    /// holding thread is refused at once (as two loose OS handles were).
    pub(super) fn try_lock_path(&self, path: &EntryPath) -> Result<(), StoreError> {
        let started = std::time::Instant::now();
        let quota = path.name() == Some(crate::streamed_store::V2_QUOTA_LOCK);
        let result = self.try_lock_path_inner(path);
        let waited = started.elapsed();
        if waited >= std::time::Duration::from_millis(250) || result.is_err() {
            self.note_diag(
                if quota {
                    "quota_lock_wait"
                } else {
                    "record_lock_wait"
                },
                waited,
                result.err(),
            );
        }
        result
    }
    fn try_lock_path_inner(&self, path: &EntryPath) -> Result<(), StoreError> {
        // Bounded well below every original create/dispatch deadline (~30 s):
        // long enough for another worker's prepaid commit to finish, short
        // enough that a holder which is itself waiting on this caller's chain
        // costs seconds and then returns the original Busy.
        const LOCK_WAIT: std::time::Duration = std::time::Duration::from_secs(5);
        let me = std::thread::current().id();
        let deadline = std::time::Instant::now() + LOCK_WAIT;
        let mut locks = self.locks.lock().map_err(|_| StoreError::Io)?;
        loop {
            match locks.get(path) {
                None => {
                    locks.insert(path.clone(), me);
                    return Ok(());
                }
                Some(holder) if *holder == me => return Err(StoreError::Busy),
                Some(_) => {
                    let now = std::time::Instant::now();
                    if now >= deadline {
                        return Err(StoreError::Busy);
                    }
                    locks = self
                        .lock_released
                        .wait_timeout(locks, deadline - now)
                        .map_err(|_| StoreError::Io)?
                        .0;
                }
            }
        }
    }
    /// Non-waiting variant: take `path` only if nobody holds it now.
    fn try_lock_path_now(&self, path: &EntryPath) -> bool {
        let Ok(mut locks) = self.locks.lock() else {
            return false;
        };
        if locks.contains_key(path) {
            return false;
        }
        locks.insert(path.clone(), std::thread::current().id());
        true
    }
    pub(super) fn unlock_path(&self, path: &EntryPath) {
        if let Ok(mut locks) = self.locks.lock() {
            locks.remove(path);
        }
        self.lock_released.notify_all();
    }
}

// ---------------------------------------------------------------------------
// Serialized prepaid writer.
//
// Lock order (always, never inverted): `owner` (OwnerState) -> `journal` ->
// `bodies`. The protected ciphertext append holds `owner` + `bodies` only
// (journal released first, then re-acquired journal -> bodies afterwards).
// The `locks` table is a leaf mutex. Under these locks only local journal/
// body IO, the trusted Registry witness callback and (inside grant minting
// only) the complete original quota inventory run.
//
// Reader views: CompleteTypedAccounting::advance_* needs the ONLY Arc of the
// entry table. Every write first checks `entries_exclusive` and returns
// StoreError::Busy (no effect, not held) while any view is alive. The packed
// Directory copies objects out under the owner lock and retains no view.
//
// Failure model: any error after the first durable effect (frame commit or
// ciphertext append) holds the whole owner, its grants, slot, core and body
// owners permanently. No retry, repair, refund or reissue. Errors before any
// effect (shape/CAS/dry-run prechecks, Busy, quota refusal, exhaustion) leave
// the owner usable when every participant is still intact.
// ---------------------------------------------------------------------------

impl PackedRuntimeOwner {
    fn write<T>(
        &self,
        operation: impl FnOnce(&Self, &mut OwnerState, &mut bool) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.write_mode(false, operation)
    }

    /// Ordinary writes refuse (before any effect, without holding) while an
    /// interrupted tail is unresolved or after shutdown began.
    fn write_mode<T>(
        &self,
        resolving: bool,
        operation: impl FnOnce(&Self, &mut OwnerState, &mut bool) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let mut owner = self.owner.lock().map_err(|_| StoreError::Io)?;
        if owner.active_capture {
            return Err(StoreError::Busy);
        }
        if owner.held
            || owner.closed
            || (!resolving && owner.accounting.unresolved_tail().is_some())
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let mut effect = false;
        let result = (|| {
            // Binding check only: every state change inside re-authenticates
            // the head frame itself (prepare_batch/commit verify_head, witness
            // pending + readback, advance visit_advance + verified usage), so a
            // separate full head decrypt before/after added no proof.
            self.verify_light(&mut owner)?;
            let value = operation(self, &mut owner, &mut effect)?;
            self.verify_light(&mut owner)?;
            Ok(value)
        })();
        if result.is_err() && (effect || !self.intact(&mut owner)) {
            self.hold(&mut owner);
        }
        result
    }

    fn intact(&self, owner: &mut OwnerState) -> bool {
        if owner.held
            || owner
                .round
                .as_ref()
                .is_some_and(ActivatedRuntimeGrant::is_held)
            || owner
                .standing
                .as_ref()
                .is_some_and(ActivatedRuntimeGrant::is_held)
            || !owner.accounting.has_import_seal()
        {
            return false;
        }
        let Ok(core) = self.journal.lock() else {
            return false;
        };
        if core.is_held() {
            return false;
        }
        drop(core);
        let Ok(mut body) = self.bodies.lock() else {
            return false;
        };
        body.checked_length().is_ok()
    }

    fn note_advance(owner: &mut OwnerState, previous: JournalHead, changed: &[EntryPath]) {
        let base = *owner.history_base.get_or_insert(previous);
        owner.histories.retain(|_, history| history.head == base);
        owner.history_changed.extend(changed.iter().cloned());
    }

    fn resolve_scope(
        owner: &OwnerState,
        scope: Option<&EditJournalScope>,
    ) -> Result<EditJournalScope, StoreError> {
        match scope {
            Some(scope) => Ok(scope.clone()),
            // Metadata frames are not scope-bound in escrow; a purpose grant
            // only needs a validated scope of this state. Any registered one.
            None => owner
                .scopes
                .values()
                .next()
                .cloned()
                .ok_or(StoreError::IncompleteEvidence),
        }
    }

    /// Non-holding pre-effect checks: CAS expectation equals the current
    /// table, no origin, fresh Blobs only as stage-publication destinations
    /// (the advance_metadata rule), then the EXACT validate_updates dry run.
    fn precheck_rows(
        entries: &UnboundEntries,
        rows: &[(StoredEntry, Option<EntryExpectation>)],
    ) -> Result<(), StoreError> {
        if rows.is_empty() || rows.len() > MAX_FRAME_ROWS {
            return Err(StoreError::Invalid);
        }
        for (entry, expected) in rows {
            if entry.origin().is_some() {
                return Err(StoreError::Invalid);
            }
            let current = entries.get(entry.path())?;
            if current.map(|(expectation, _)| *expectation) != *expected {
                return Err(StoreError::IncompleteEvidence);
            }
            if current.is_none() && matches!(entry.value(), EntryValue::Blob { .. }) {
                let paired = rows.iter().any(|(other, old)| old.is_some()
                    && matches!(other.value(), EntryValue::PublishedStage { destination } if destination == entry.path()));
                if !paired {
                    return Err(StoreError::Invalid);
                }
            }
        }
        entries.dry_run_updates(rows)
    }

    /// Mint, commit, witness and fold ONE new grant and return it. Never
    /// enlarges a grant; the caller decides which slot it occupies.
    #[allow(clippy::too_many_arguments)]
    fn mint(
        &self,
        owner: &mut OwnerState,
        core: &mut RecoveryJournal,
        body: &mut BodyPack,
        scope: &EditJournalScope,
        round: RuntimeRound<'_>,
        need: Charge,
        effect: &mut bool,
    ) -> Result<ActivatedRuntimeGrant, StoreError> {
        let started = std::time::Instant::now();
        let result = self.mint_inner(owner, core, body, scope, round, need, effect);
        self.note_diag(
            "grant_mint",
            started.elapsed(),
            result.as_ref().err().copied(),
        );
        result
    }
    #[allow(clippy::too_many_arguments)]
    fn mint_inner(
        &self,
        owner: &mut OwnerState,
        core: &mut RecoveryJournal,
        body: &mut BodyPack,
        scope: &EditJournalScope,
        round: RuntimeRound<'_>,
        need: Charge,
        effect: &mut bool,
    ) -> Result<ActivatedRuntimeGrant, StoreError> {
        if !owner.accounting.entries_exclusive() {
            return Err(StoreError::Busy);
        }
        let frame_bound = {
            let mut budget = self.policy.max_metadata_bytes_per_scan;
            let (key, envelope) = runtime_grant_probe(scope, round)?;
            measure(
                core,
                &[JournalMutation::insert(key, envelope.as_slice())],
                &mut budget,
            )?
        };
        let mut budget = self.policy.max_metadata_bytes_per_scan;
        let reserve = Charge {
            physical_bytes: frame_bound
                .checked_add(need.physical_bytes)
                .ok_or(StoreError::Quota)?,
            reservation_bytes: 0,
            entries: need.entries.checked_add(1).ok_or(StoreError::Quota)?,
        };
        let planned = {
            let mut usage = core.verified_pack_usage(&mut budget)?;
            // The FULL original inventory runs here, and only here.
            let capacity = self.admission.try_reserve_typed_pack(
                &mut owner.accounting,
                &mut usage,
                body,
                reserve,
            )?;
            PlannedRuntimeGrant::new(
                capacity,
                scope,
                round,
                frame_bound,
                &mut owner.accounting,
                &mut usage,
                body,
            )?
        };
        let (prepared, permit, awaiting) =
            planned.prepare(core, &mut owner.accounting, body, &mut budget)?;
        let previous = owner.accounting.head();
        *effect = true;
        let mut budget = self.policy.max_metadata_bytes_per_scan;
        core.commit(prepared, permit, &mut budget)?;
        witness(core, &mut owner.slot, &*self.persistence, &mut budget)?;
        let mut budget = self.policy.max_metadata_bytes_per_scan;
        let changed = owner
            .accounting
            .advance_metadata(core, body, self.policy, &mut budget)?;
        if !changed.is_empty() {
            return Err(StoreError::IncompleteEvidence);
        }
        let mut budget = self.policy.max_metadata_bytes_per_scan;
        let mut usage = core.verified_pack_usage(&mut budget)?;
        // Confirm releases the capacity (and quota.lock): the full maximum is
        // now a committed, witnessed, folded escrow liability.
        let grant = awaiting.confirm(&mut usage, body, &owner.accounting)?;
        Self::note_advance(owner, previous, &changed);
        Ok(grant)
    }

    fn standing_need(&self, measured: u64, entries: usize) -> Charge {
        Charge {
            physical_bytes: STANDING_PURPOSE_BYTES
                .min(self.policy.max_state_bytes / 16)
                .max(measured),
            reservation_bytes: 0,
            entries: STANDING_PURPOSE_ENTRIES
                .min(self.policy.max_entries / 16)
                .max(entries),
        }
    }

    /// Open an observed round: mints+commits+witnesses one Event::Grant whose
    /// live allowance carries every target's body bound plus a per-target
    /// metadata allowance. The complete inventory runs once for the wave. Any
    /// previous round grant is ended (stays charged) first.
    pub(super) fn admit_round(
        &self,
        scope: &EditJournalScope,
        targets: &[RuntimeTargetObservation],
    ) -> Result<(), StoreError> {
        if targets.is_empty() || targets.len() > MAX_FRAME_ROWS * 16 {
            return Err(StoreError::Invalid);
        }
        let mut bytes = 0u64;
        for target in targets {
            bytes = bytes
                .checked_add(target.maximum_body_bytes)
                .and_then(|n| n.checked_add(ROUND_META_BYTES_PER_TARGET))
                .ok_or(StoreError::Quota)?;
        }
        let entries = targets
            .len()
            .checked_mul(ROUND_META_ENTRIES_PER_TARGET)
            .ok_or(StoreError::Quota)?;
        self.write(|this, owner, effect| {
            if owner.round.as_ref().is_some_and(|grant| !grant.is_idle()) {
                return Err(StoreError::IncompleteEvidence);
            }
            Self::drop_round_grant(&mut *owner);
            let mut core = this.journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = this.bodies.lock().map_err(|_| StoreError::Io)?;
            let grant = this.mint(
                owner,
                &mut core,
                &mut body,
                scope,
                RuntimeRound::Observed(targets),
                Charge {
                    physical_bytes: bytes,
                    reservation_bytes: 0,
                    entries,
                },
                effect,
            )?;
            owner.round = Some(grant);
            Ok(())
        })
    }

    /// End the open round. Unspent allowance stays charged (no refund).
    pub(super) fn end_round(&self) -> Result<(), StoreError> {
        let mut owner = self.owner.lock().map_err(|_| StoreError::Io)?;
        if owner.round.as_ref().is_some_and(|grant| !grant.is_idle()) {
            return Err(StoreError::IncompleteEvidence);
        }
        Self::drop_round_grant(&mut owner);
        Ok(())
    }

    /// Live remaining (bytes, entries) of the open round and standing grants.
    pub(super) fn grant_remaining(&self) -> Result<RemainingGrants, StoreError> {
        let owner = self.owner.lock().map_err(|_| StoreError::Io)?;
        if owner.held {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok((
            owner.round.as_ref().map(ActivatedRuntimeGrant::remaining),
            owner
                .standing
                .as_ref()
                .map(ActivatedRuntimeGrant::remaining),
        ))
    }

    /// Spend one metadata frame from round, else standing, else a freshly
    /// minted standing grant. Returns the prepared frame and its permit.
    fn spend_metadata(
        &self,
        owner: &mut OwnerState,
        core: &mut RecoveryJournal,
        body: &mut BodyPack,
        scope: &EditJournalScope,
        rows: &[(StoredEntry, Option<EntryExpectation>)],
        effect: &mut bool,
    ) -> Result<
        (
            crate::recovery_journal::PreparedMutation,
            crate::recovery_escrow::PrechargedAppend,
        ),
        StoreError,
    > {
        for which in [Which::Round, Which::Standing] {
            let slot = match which {
                Which::Round => owner.round.as_mut(),
                _ => owner.standing.as_mut(),
            };
            if let Some(grant) = slot.filter(|grant| grant.is_idle()) {
                let mut budget = self.policy.max_metadata_bytes_per_scan;
                match grant.prepare_entries(core, body, &owner.accounting, &mut budget, rows) {
                    Ok(prepared) => return Ok(prepared),
                    Err(RuntimeGrantError::Exhausted) => {}
                    Err(RuntimeGrantError::Failed(error)) => return Err(error),
                }
            }
        }
        let measured = {
            let encoded = encode_rows(rows)?;
            let mut budget = self.policy.max_metadata_bytes_per_scan;
            measure(core, &mutations_of(&encoded), &mut budget)?
        };
        if owner
            .standing
            .as_ref()
            .is_some_and(|grant| !grant.is_idle())
        {
            return Err(StoreError::IncompleteEvidence);
        }
        Self::drop_standing_grant(&mut *owner);
        let need = self.standing_need(measured, rows.len());
        let grant = self.mint(
            owner,
            core,
            body,
            scope,
            RuntimeRound::BoundedPurpose,
            need,
            effect,
        )?;
        owner.standing = Some(grant);
        let mut budget = self.policy.max_metadata_bytes_per_scan;
        owner
            .standing
            .as_mut()
            .ok_or(StoreError::IncompleteEvidence)?
            .prepare_entries(core, body, &owner.accounting, &mut budget, rows)
            .map_err(store_error)
    }

    /// ONE typed Entry frame built from the CURRENT table under the write lock:
    /// prechecks + dry run -> spend -> commit -> witness -> advance_metadata
    /// -> confirm.
    pub(super) fn commit_entries_with(
        &self,
        scope: Option<&EditJournalScope>,
        build: impl FnOnce(&UnboundEntries) -> Result<Rows, StoreError>,
    ) -> Result<RuntimeCommit, StoreError> {
        let started = std::time::Instant::now();
        let result = self.commit_entries_inner(scope, build);
        if started.elapsed() >= std::time::Duration::from_millis(1000) || result.is_err() {
            self.note_diag(
                "commit_entries",
                started.elapsed(),
                result.as_ref().err().copied(),
            );
        }
        result
    }
    fn commit_entries_inner(
        &self,
        scope: Option<&EditJournalScope>,
        build: impl FnOnce(&UnboundEntries) -> Result<Rows, StoreError>,
    ) -> Result<RuntimeCommit, StoreError> {
        self.write(|this, owner, effect| {
            let rows = build(owner.accounting.entries().as_ref())?;
            Self::precheck_rows(owner.accounting.entries(), &rows)?;
            let scope = Self::resolve_scope(owner, scope)?;
            if !owner.accounting.entries_exclusive() {
                return Err(StoreError::Busy);
            }
            let mut core = this.journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = this.bodies.lock().map_err(|_| StoreError::Io)?;
            {
                let encoded = encode_rows(&rows)?;
                core.precheck_batch(&mutations_of(&encoded))?;
            }
            let (prepared, permit) =
                this.spend_metadata(owner, &mut core, &mut body, &scope, &rows, effect)?;
            let used_round = owner.round.as_ref().is_some_and(|grant| !grant.is_idle());
            let previous = owner.accounting.head();
            *effect = true;
            let mut budget = this.policy.max_metadata_bytes_per_scan;
            core.commit(prepared, permit, &mut budget)?;
            witness(&mut core, &mut owner.slot, &*this.persistence, &mut budget)?;
            let mut budget = this.policy.max_metadata_bytes_per_scan;
            let changed = owner.accounting.advance_metadata(
                &mut core,
                &mut body,
                this.policy,
                &mut budget,
            )?;
            {
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                let mut usage = core.verified_pack_usage(&mut budget)?;
                let grant = if used_round {
                    owner.round.as_mut()
                } else {
                    owner.standing.as_mut()
                }
                .ok_or(StoreError::IncompleteEvidence)?;
                grant.confirm_entries(&mut usage, &mut body, &owner.accounting)?;
            }
            Self::note_advance(owner, previous, &changed);
            Ok(RuntimeCommit {
                changed,
                head: owner.accounting.head(),
            })
        })
    }

    pub(super) fn commit_entries(
        &self,
        scope: Option<&EditJournalScope>,
        rows: Rows,
    ) -> Result<RuntimeCommit, StoreError> {
        self.commit_entries_with(scope, move |_| Ok(rows))
    }

    /// Best-effort retirement of ONE batch (<= 64 rows) of finished folder /
    /// closed-unsent intents. Returns retired rows. Never holds the store on a
    /// pre-commit refusal; any refusal stops retirement for this session.
    pub(super) fn retire_finished_batch(&self) -> usize {
        use std::sync::atomic::Ordering;
        if !RETIREMENT_ENABLED || RETIREMENT_STOPPED.load(Ordering::Acquire) {
            return 0;
        }
        // Serialize with every other v2 writer and multi-read scanner exactly
        // like they do: the packed `v2/quota.lock`, held from selection
        // through commit. Busy now = skip this tick (no stop, no label).
        let Ok(quota) = EntryPath::root()
            .child(crate::streamed_store::V2_STORE_ROOT)
            .and_then(|root| root.child(crate::streamed_store::V2_QUOTA_LOCK))
        else {
            return 0;
        };
        if !self.try_lock_path_now(&quota) {
            return 0;
        }
        struct Release<'a>(&'a PackedRuntimeOwner, EntryPath);
        impl Drop for Release<'_> {
            fn drop(&mut self) {
                self.0.unlock_path(&self.1);
            }
        }
        let _release = Release(self, quota);
        let started = std::time::Instant::now();
        let mut step = "select";
        match self.retire_batch_inner(&mut step) {
            Ok((records, rows)) => {
                if rows != 0 {
                    RETIRED_ROWS.fetch_add(rows as u64, Ordering::Relaxed);
                    self.note_scan_text(format!(
                        "retire batch={records} rows={rows} ms={}",
                        started.elapsed().as_millis()
                    ));
                }
                rows
            }
            // A live reader view / contended owner before any effect: retry
            // on a later tick (write() never holds on a pre-effect Busy).
            Err(StoreError::Busy) if step == "select" || step == "shape" => 0,
            Err(error) => {
                RETIREMENT_STOPPED.store(true, Ordering::Release);
                crate::recovery_pack_runtime::native_note_detail(
                    "retire_refused",
                    Some(format!("{step} {error:?}")),
                );
                0
            }
        }
    }

    fn retire_batch_inner(&self, step: &mut &'static str) -> Result<(usize, usize), StoreError> {
        // Selection first under a short observation (no write lock held).
        let candidates = self.observe(|owner| {
            let mut out = Vec::new();
            for history in owner.histories.values() {
                if history.head != owner.accounting.head() {
                    continue;
                }
                out.extend(
                    history
                        .index
                        .retirable_directory_records(MAX_FRAME_ROWS, &retirement_skipped),
                );
                if out.len() >= MAX_FRAME_ROWS {
                    break;
                }
            }
            Ok(out)
        })?;
        if candidates.is_empty() {
            return Ok((0, 0));
        }
        self.write(|this, owner, effect| {
            *step = "shape";
            if !owner.accounting.entries_exclusive() {
                return Err(StoreError::Busy);
            }
            let entries = owner.accounting.entries();
            let mut removals = BTreeMap::new();
            let mut records = 0usize;
            let mut scope = None;
            for (record_scope, id) in &candidates {
                let directory = EntryPath::root()
                    .child(crate::streamed_store::V2_STORE_ROOT)?
                    .child(crate::recovery_pack_entries::RETIREMENT_DIRECTORY_STORE)?
                    .child(&crate::streamed_store::scope_directory_name(record_scope)?)?;
                // Per-record shape: an ineligible record (imported with a
                // preserved origin, non-metadata row, ...) is skipped for the
                // session, never a stop. Only the whole batch below refuses.
                let rows = match entries.retirement_record_rows(&directory, id, MAX_FRAME_ROWS)? {
                    Ok(rows) => rows,
                    Err(rule) => {
                        retirement_skip(record_scope, id, rule);
                        continue;
                    }
                };
                if removals.len() + rows.len() > MAX_FRAME_ROWS {
                    continue;
                }
                removals.extend(rows);
                records += 1;
                scope.get_or_insert_with(|| record_scope.clone());
            }
            let Some(scope) = scope else {
                return Ok((0, 0));
            };
            // The exact rule set the committed batch's fold will apply. A
            // refusal of the assembled batch is genuine: label its rule.
            if let Err((rule, error)) = entries.dry_run_removals(&removals) {
                *step = rule;
                return Err(error);
            }
            let deletes = removals
                .iter()
                .map(|(path, expectation)| Ok((path.key()?, *expectation)))
                .collect::<Result<Vec<_>, StoreError>>()?;
            let rows = deletes.len();
            *step = "spend";
            let mut core = this.journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = this.bodies.lock().map_err(|_| StoreError::Io)?;
            let (prepared, permit) =
                this.spend_deletes(owner, &mut core, &mut body, &scope, &deletes, effect)?;
            let used_round = owner.round.as_ref().is_some_and(|grant| !grant.is_idle());
            let previous = owner.accounting.head();
            *step = "commit";
            *effect = true;
            let mut budget = this.policy.max_metadata_bytes_per_scan;
            core.commit(prepared, permit, &mut budget)?;
            witness(&mut core, &mut owner.slot, &*this.persistence, &mut budget)?;
            *step = "advance";
            let mut budget = this.policy.max_metadata_bytes_per_scan;
            let changed = owner.accounting.advance_metadata(
                &mut core,
                &mut body,
                this.policy,
                &mut budget,
            )?;
            {
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                let mut usage = core.verified_pack_usage(&mut budget)?;
                let grant = if used_round {
                    owner.round.as_mut()
                } else {
                    owner.standing.as_mut()
                }
                .ok_or(StoreError::IncompleteEvidence)?;
                grant.confirm_entries(&mut usage, &mut body, &owner.accounting)?;
            }
            Self::note_advance(owner, previous, &changed);
            Ok((records, rows))
        })
    }

    /// `spend_metadata` for a delete-only retirement frame.
    fn spend_deletes(
        &self,
        owner: &mut OwnerState,
        core: &mut RecoveryJournal,
        body: &mut BodyPack,
        scope: &EditJournalScope,
        deletes: &[(RecordKey, EntryExpectation)],
        effect: &mut bool,
    ) -> Result<
        (
            crate::recovery_journal::PreparedMutation,
            crate::recovery_escrow::PrechargedAppend,
        ),
        StoreError,
    > {
        for which in [Which::Round, Which::Standing] {
            let slot = match which {
                Which::Round => owner.round.as_mut(),
                _ => owner.standing.as_mut(),
            };
            if let Some(grant) = slot.filter(|grant| grant.is_idle()) {
                let mut budget = self.policy.max_metadata_bytes_per_scan;
                match grant.prepare_entry_deletes(
                    core,
                    body,
                    &owner.accounting,
                    &mut budget,
                    deletes,
                ) {
                    Ok(prepared) => return Ok(prepared),
                    Err(RuntimeGrantError::Exhausted) => {}
                    Err(RuntimeGrantError::Failed(error)) => return Err(error),
                }
            }
        }
        let measured = {
            let mutations = deletes
                .iter()
                .map(|(key, expected)| JournalMutation::delete(*key, *expected))
                .collect::<Vec<_>>();
            let mut budget = self.policy.max_metadata_bytes_per_scan;
            measure(core, &mutations, &mut budget)?
        };
        if owner
            .standing
            .as_ref()
            .is_some_and(|grant| !grant.is_idle())
        {
            return Err(StoreError::IncompleteEvidence);
        }
        Self::drop_standing_grant(&mut *owner);
        let need = self.standing_need(measured, deletes.len());
        let grant = self.mint(
            owner,
            core,
            body,
            scope,
            RuntimeRound::BoundedPurpose,
            need,
            effect,
        )?;
        owner.standing = Some(grant);
        let mut budget = self.policy.max_metadata_bytes_per_scan;
        owner
            .standing
            .as_mut()
            .ok_or(StoreError::IncompleteEvidence)?
            .prepare_entry_deletes(core, body, &owner.accounting, &mut budget, deletes)
            .map_err(store_error)
    }

    /// Atomic stage publication: destination Blob insert (same extent and
    /// object id) + stage -> PublishedStage replace with its CAS expectation.
    /// The stage must currently hold exactly `object_id` as a snapshot Blob.
    pub(super) fn publish_stage(
        &self,
        stage: &EntryPath,
        destination: &EntryPath,
        object_id: [u8; 32],
    ) -> Result<RuntimeCommit, StoreError> {
        self.commit_entries_with(None, |entries| {
            let (expectation, entry) = entries.get(stage)?.ok_or(StoreError::IncompleteEvidence)?;
            if entry.object_id() != object_id
                || entry.origin().is_some()
                || !matches!(
                    entry.value(),
                    EntryValue::Blob {
                        purpose: BlobPurpose::ProtectedSnapshot,
                        ..
                    }
                )
            {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok(vec![
                (
                    StoredEntry::new(destination.clone(), object_id, entry.value().clone(), None)?,
                    None,
                ),
                (
                    StoredEntry::new(
                        stage.clone(),
                        object_id,
                        EntryValue::PublishedStage {
                            destination: destination.clone(),
                        },
                        None,
                    )?,
                    Some(*expectation),
                ),
            ])
        })
    }

    /// Upload body of known ciphertext length+SHA-256: claim frame ->
    /// witness -> advance_metadata -> confirm_claim -> protected append ->
    /// complete_body -> (stage Blob + Materialized) frame -> witness ->
    /// advance_body -> confirm_materialized. Grant choice: the round grant if
    /// it observes `target`; else the standing purpose grant for small bodies;
    /// else a grant minted for exactly this body + its frames.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn commit_body(
        &self,
        scope: Option<&EditJournalScope>,
        target: Option<LocalFileIdentity>,
        source: &mut dyn Read,
        length: u64,
        sha256: [u8; 32],
        stage_path: EntryPath,
        object_id: [u8; 32],
    ) -> Result<(BodyExtent, RuntimeCommit), StoreError> {
        let started = std::time::Instant::now();
        let result =
            self.commit_body_inner(scope, target, source, length, sha256, stage_path, object_id);
        if started.elapsed() >= std::time::Duration::from_millis(1000) || result.is_err() {
            self.note_diag(
                "commit_body",
                started.elapsed(),
                result.as_ref().err().copied(),
            );
        }
        result
    }
    #[allow(clippy::too_many_arguments)]
    fn commit_body_inner(
        &self,
        scope: Option<&EditJournalScope>,
        target: Option<LocalFileIdentity>,
        source: &mut dyn Read,
        length: u64,
        sha256: [u8; 32],
        stage_path: EntryPath,
        object_id: [u8; 32],
    ) -> Result<(BodyExtent, RuntimeCommit), StoreError> {
        if length == 0
            || sha256 == [0; 32]
            || object_id == [0; 32]
            || !stage_path
                .name()
                .is_some_and(|name| name.ends_with(".stage"))
        {
            return Err(StoreError::Invalid);
        }
        self.write(|this, owner, effect| {
            let scope = Self::resolve_scope(owner, scope)?;
            // EXACT prospective stage row (the extent is determined by the
            // current tail): validate_updates dry run before any effect.
            let exact = StoredEntry::new(
                stage_path.clone(),
                object_id,
                EntryValue::Blob {
                    purpose: BlobPurpose::ProtectedSnapshot,
                    extent: BodyExtent::describe(
                        owner.accounting.body_identity(),
                        owner.accounting.body_bytes(),
                        length,
                        sha256,
                    )?,
                },
                None,
            )?;
            owner
                .accounting
                .entries()
                .dry_run_updates(&[(exact, None)])?;
            // Worst-case-width stage row for frame measurement only.
            let probe_entry = StoredEntry::new(
                stage_path.clone(),
                object_id,
                EntryValue::Blob {
                    purpose: BlobPurpose::ProtectedSnapshot,
                    extent: BodyExtent::describe(
                        PinnedFileIdentity {
                            volume_serial: u32::MAX,
                            file_index: u64::MAX,
                        },
                        u64::MAX.checked_sub(length).ok_or(StoreError::Quota)?,
                        length,
                        [255; 32],
                    )?,
                },
                None,
            )?;
            if !owner.accounting.entries_exclusive() {
                return Err(StoreError::Busy);
            }
            let mut local: Option<ActivatedRuntimeGrant> = None;
            let mut which = Which::Local;
            // ---- claim transaction ----
            let (reference, permit) = {
                let mut core = this.journal.lock().map_err(|_| StoreError::Io)?;
                let mut body = this.bodies.lock().map_err(|_| StoreError::Io)?;
                let (claim_bound, materialized_bound) = {
                    let mut budget = this.policy.max_metadata_bytes_per_scan;
                    let (claim_key, claim_envelope) = runtime_claim_probe()?;
                    let claim = measure(
                        &mut core,
                        &[JournalMutation::insert(
                            claim_key,
                            claim_envelope.as_slice(),
                        )],
                        &mut budget,
                    )?;
                    let (escrow_key, escrow_envelope) = runtime_materialized_probe()?;
                    let stage_key = stage_path.key()?;
                    let stage_payload = probe_entry.encode()?;
                    let materialized = measure(
                        &mut core,
                        &[
                            JournalMutation::insert(stage_key, stage_payload.as_slice()),
                            JournalMutation::insert(escrow_key, escrow_envelope.as_slice()),
                        ],
                        &mut budget,
                    )?;
                    (claim, materialized)
                };
                let mut attempt = None;
                let candidates: [(Which, bool); 2] = [
                    (
                        Which::Round,
                        target.is_some_and(|file| {
                            owner
                                .round
                                .as_ref()
                                .is_some_and(|grant| grant.is_idle() && grant.has_target(file))
                        }),
                    ),
                    (
                        Which::Standing,
                        length <= STANDING_BODY_MAX
                            // Purpose claims are keyed by the grant itself; the
                            // record's scope is not an escrow binding.
                            && owner
                                .standing
                                .as_ref()
                                .is_some_and(|grant| grant.is_idle() && grant.is_purpose()),
                    ),
                ];
                for (candidate, eligible) in candidates {
                    if !eligible || attempt.is_some() {
                        continue;
                    }
                    let file = if matches!(candidate, Which::Round) {
                        target
                    } else {
                        None
                    };
                    let OwnerState {
                        round,
                        standing,
                        accounting,
                        ..
                    } = &mut *owner;
                    let grant = match candidate {
                        Which::Round => round.as_mut(),
                        _ => standing.as_mut(),
                    }
                    .ok_or(StoreError::IncompleteEvidence)?;
                    let mut budget = this.policy.max_metadata_bytes_per_scan;
                    match grant.prepare_body_claim(
                        &mut core,
                        &mut body,
                        accounting,
                        &mut budget,
                        file,
                        length,
                        sha256,
                        materialized_bound,
                    ) {
                        Ok(prepared) => {
                            attempt = Some(prepared);
                            which = candidate;
                        }
                        Err(RuntimeGrantError::Exhausted) => {}
                        Err(RuntimeGrantError::Failed(error)) => return Err(error),
                    }
                }
                if attempt.is_some() && matches!(which, Which::Standing) {
                    owner.standing_kept_on_miss = false;
                }
                let (prepared, permit) = match attempt {
                    Some(prepared) => prepared,
                    None => {
                        let need = Charge {
                            physical_bytes: claim_bound
                                .checked_add(length)
                                .and_then(|n| n.checked_add(materialized_bound))
                                .ok_or(StoreError::Quota)?,
                            reservation_bytes: 0,
                            entries: 3,
                        };
                        // An ordinary body replaces the exhausted standing
                        // grant with a NEW one sized for a whole batch (one
                        // full inventory per batch, never per file). Only an
                        // oversize body gets a grant of its own.
                        // Discard leak bound: an idle standing grant that
                        // still has substantial headroom is kept once (its
                        // metadata/smaller-body allowance stays usable) and
                        // this body gets an exact body-only grant instead.
                        let keep_standing = !owner.standing_kept_on_miss
                            && owner.standing.as_ref().is_some_and(|grant| {
                                grant.is_idle()
                                    && grant.remaining().0 >= STANDING_KEEP_MIN_BYTES
                                    && grant.remaining().1 >= STANDING_KEEP_MIN_ENTRIES
                            });
                        owner.standing_kept_on_miss = keep_standing;
                        let minted = if !keep_standing
                            && length <= STANDING_BODY_MAX
                            && owner.standing.as_ref().is_none_or(|grant| grant.is_idle())
                        {
                            let batch = this.standing_need(need.physical_bytes, need.entries);
                            Self::drop_standing_grant(&mut *owner);
                            owner.standing = Some(this.mint(
                                owner,
                                &mut core,
                                &mut body,
                                &scope,
                                RuntimeRound::BoundedPurpose,
                                batch,
                                effect,
                            )?);
                            which = Which::Standing;
                            owner.standing.as_mut()
                        } else {
                            local = Some(this.mint(
                                owner,
                                &mut core,
                                &mut body,
                                &scope,
                                RuntimeRound::BoundedPurpose,
                                need,
                                effect,
                            )?);
                            which = Which::Local;
                            local.as_mut()
                        };
                        let mut budget = this.policy.max_metadata_bytes_per_scan;
                        minted
                            .ok_or(StoreError::IncompleteEvidence)?
                            .prepare_body_claim(
                                &mut core,
                                &mut body,
                                &owner.accounting,
                                &mut budget,
                                None,
                                length,
                                sha256,
                                materialized_bound,
                            )
                            .map_err(store_error)?
                    }
                };
                let previous = owner.accounting.head();
                *effect = true;
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                core.commit(prepared, permit, &mut budget)?;
                witness(&mut core, &mut owner.slot, &*this.persistence, &mut budget)?;
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                let changed = owner.accounting.advance_metadata(
                    &mut core,
                    &mut body,
                    this.policy,
                    &mut budget,
                )?;
                if !changed.is_empty() {
                    return Err(StoreError::IncompleteEvidence);
                }
                Self::note_advance(owner, previous, &changed);
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                let mut usage = core.verified_pack_usage(&mut budget)?;
                let OwnerState {
                    round,
                    standing,
                    accounting,
                    ..
                } = &mut *owner;
                let grant = match which {
                    Which::Round => round.as_mut(),
                    Which::Standing => standing.as_mut(),
                    Which::Local => local.as_mut(),
                }
                .ok_or(StoreError::IncompleteEvidence)?;
                grant.confirm_claim(&mut usage, &mut body, accounting)?
            };
            // ---- protected ciphertext append: owner + bodies locks only ----
            let completed = {
                let mut body = this.bodies.lock().map_err(|_| StoreError::Io)?;
                body.append_ciphertext(
                    source,
                    reference.offset(),
                    length,
                    sha256,
                    &reference,
                    permit,
                )?
            };
            // ---- materialization transaction ----
            let mut core = this.journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = this.bodies.lock().map_err(|_| StoreError::Io)?;
            let OwnerState {
                round,
                standing,
                accounting,
                slot,
                ..
            } = &mut *owner;
            let grant = match which {
                Which::Round => round.as_mut(),
                Which::Standing => standing.as_mut(),
                Which::Local => local.as_mut(),
            }
            .ok_or(StoreError::IncompleteEvidence)?;
            let extent = {
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                let mut usage = core.verified_pack_usage(&mut budget)?;
                grant.complete_body(completed, &mut usage, &mut body, accounting)?
            };
            let stage = StoredEntry::new(
                stage_path.clone(),
                object_id,
                EntryValue::Blob {
                    purpose: BlobPurpose::ProtectedSnapshot,
                    extent: extent.clone(),
                },
                None,
            )?;
            let (prepared, permit) = {
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                grant.prepare_materialized(&mut core, &mut body, accounting, &mut budget, &stage)?
            };
            let previous = accounting.head();
            let mut budget = this.policy.max_metadata_bytes_per_scan;
            core.commit(prepared, permit, &mut budget)?;
            witness(&mut core, slot, &*this.persistence, &mut budget)?;
            let mut budget = this.policy.max_metadata_bytes_per_scan;
            let changed =
                accounting.advance_body(&mut core, &mut body, this.policy, &mut budget, &extent)?;
            {
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                let mut usage = core.verified_pack_usage(&mut budget)?;
                grant.confirm_materialized(&mut usage, &mut body, accounting)?;
            }
            drop(local);
            Self::note_advance(owner, previous, &changed);
            Ok((
                extent,
                RuntimeCommit {
                    changed,
                    head: owner.accounting.head(),
                },
            ))
        })
    }
}

// ---------------------------------------------------------------------------
// Stage-3 entry points: migration-or-open and installation (crate-public).
// ---------------------------------------------------------------------------

type RemainingGrants = (Option<(u64, usize)>, Option<(u64, usize)>);

/// Since start: successful delta refolds vs complete classify rebuilds.
static REFOLDS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static REBUILDS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Latest open or migration stage. The label contains no paths or content.
static OPEN_STAGE: std::sync::Mutex<&'static str> = std::sync::Mutex::new("not_started");

/// Pack-absent guard exception: Registry2 holds exactly Pending(ObserveVerified)
/// whose sealed marker names this observed roster, this policy and the
/// identity of the loose v2 root now in place. Anything else is false.
/// Read-only registry view for verifying a Pending compaction's ORIGINAL
/// store: `read_live_authenticated` answers with the exact pending head;
/// every write path refuses (no CAS, no activation, no compaction change).
struct PendingVerifyWitness(Arc<dyn WitnessPersistence>);

impl WitnessPersistence for PendingVerifyWitness {
    fn read_live_authenticated(
        &self,
        context: &JournalContext,
    ) -> Result<([u8; 84], [u8; 32]), StoreError> {
        self.0.read_pending_compaction_head(context)
    }
    fn read_authenticated(
        &self,
        _context: &JournalContext,
    ) -> Result<Option<[u8; 84]>, StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
    fn compare_exchange_and_readback(
        &self,
        _context: &JournalContext,
        _expected: Option<&[u8; 84]>,
        _next: &[u8; 84],
        _permit: crate::recovery_escrow::PrechargedWitness,
    ) -> Result<[u8; 84], StoreError> {
        Err(StoreError::IncompleteEvidence)
    }
}

/// The same state-root admission `open_or_migrate_packed_recovery` uses.
pub(crate) fn open_state_root(
    state_directory: &std::path::Path,
    gui_state: bool,
) -> Result<Arc<RecoveryStateRoot>, StoreError> {
    let root = if gui_state {
        RecoveryStateRoot::existing_gui(state_directory).map_err(|_| StoreError::Io)?
    } else {
        let parent = state_directory.parent().ok_or(StoreError::Invalid)?;
        let name = state_directory.file_name().ok_or(StoreError::Invalid)?;
        let parent =
            raiun_control_windows::PinnedDirectory::open(parent).map_err(|_| StoreError::Io)?;
        RecoveryStateRoot::modern(Arc::new(
            raiun_control_windows::PrivateDirectory::open_under(&parent, name)
                .map_err(|_| StoreError::Io)?,
        ))
    };
    if crate::streamed_store::packed_runtime_directory::installed_for(root.identity()).is_some()
        || crate::streamed_store::sqlite_recovery_runtime::installed_for(root.identity()).is_some()
    {
        return Err(StoreError::Busy);
    }
    Ok(root)
}

/// The ONE compaction open (executor and abort verification): the complete
/// normal existing-store open, strictly no-write (`verify_only`). Never
/// installs an owner. A failed open stays retained (sticky), never released.
pub(crate) fn open_verify_only(
    root: Arc<RecoveryStateRoot>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence: Arc<dyn WitnessPersistence>,
) -> Result<StorageParts, StoreError> {
    let admission =
        RecoveryAdmission::new_admitted(Arc::clone(&root), Arc::clone(&protector), policy)?;
    match crate::recovery_pack_driver::open_existing(
        &admission,
        root,
        protector,
        policy,
        persistence,
        true,
    ) {
        Ok(parts) => Ok(parts),
        Err(failure) => {
            let error = failure.error();
            std::mem::forget(failure);
            Err(error)
        }
    }
}

/// Compaction (inert): reopen the ORIGINAL store of a Pending(Exported)
/// compaction through the normal complete open, read-only against the exact
/// pending head, and mint the abort proof. Never installs an owner, never
/// writes the registry. The caller holds the lifetime broker exclusion and
/// runs strictly before attach and any runtime. A failed open stays retained.
pub(crate) fn verify_pending_original(
    state_directory: &std::path::Path,
    gui_state: bool,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence: Arc<dyn WitnessPersistence>,
) -> Result<crate::RecoveryCompactionAbortProof, StoreError> {
    if !crate::recovery_compaction_marker::COMPACTION_ENABLED {
        return Err(StoreError::IncompleteEvidence);
    }
    let root = open_state_root(state_directory, gui_state)?;
    let context = JournalContext::from_original_state_identity(root.identity())?;
    let (pending_head, _) = persistence.read_pending_compaction_head(&context)?;
    let parts = open_verify_only(
        root,
        protector,
        policy,
        Arc::new(PendingVerifyWitness(persistence)),
    )?;
    let proof = parts.compaction_abort_proof()?;
    if proof.head() != pending_head || proof.context() != context {
        std::mem::forget(parts);
        return Err(StoreError::IncompleteEvidence);
    }
    drop(parts);
    Ok(proof)
}

/// Read-only: never creates or opens anything for writing. The v2 slot must
/// already be a real directory (no reparse point) holding the staged root.
fn compaction_slot_ready(
    persistence: &dyn WitnessPersistence,
    context: &JournalContext,
    root: &RecoveryStateRoot,
) -> Option<crate::RecoveryCompactionMarker> {
    use crate::recovery_compaction_marker::RecoveryCompactionPhase;
    let marker = persistence.read_compaction(context).ok()??;
    let slot = root.path().join(crate::streamed_store::V2_STORE_ROOT);
    let metadata = std::fs::symlink_metadata(&slot).ok()?;
    if !metadata.is_dir() || metadata.file_type().is_symlink() {
        return None;
    }
    // The staged root carries its own empty quota.lock, so the reservation
    // that follows can never create one (which would change the roster).
    let lock = std::fs::symlink_metadata(slot.join(crate::streamed_store::V2_QUOTA_LOCK)).ok()?;
    if !lock.is_file() || lock.file_type().is_symlink() || lock.len() != 0 {
        return None;
    }
    let v2 = raiun_control_windows::PinnedDirectory::open(&slot)
        .ok()?
        .identity();
    (marker.phase == RecoveryCompactionPhase::ObserveVerified
        && !marker.reverting
        && marker.staged_v2_root == (v2.volume_serial, v2.file_index))
        .then_some(marker)
}

pub(crate) fn open_stage(label: &'static str) {
    if let Ok(mut stage) = OPEN_STAGE.lock() {
        *stage = label;
    }
}

/// Non-fatal open facts (fixed label, ms, variant), moved into the runtime
/// owner's diagnostics ring once it exists. Bounded to the ring size.
type OpenNote = (&'static str, std::time::Duration, Option<StoreError>);
static OPEN_NOTES: std::sync::Mutex<Vec<OpenNote>> = std::sync::Mutex::new(Vec::new());

pub(crate) fn open_note(
    label: &'static str,
    elapsed: std::time::Duration,
    error: Option<StoreError>,
) {
    if let Ok(mut notes) = OPEN_NOTES.lock() {
        if notes.len() >= 8 {
            notes.remove(0);
        }
        notes.push((label, elapsed, error));
    }
}

/// Native completion / folder publication refusals: fixed label plus an
/// optional non-secret error variant (operation label, HRESULT or kind).
static NATIVE_NOTES: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());

pub(crate) fn native_note(label: &'static str, error: Option<&crate::Error>) {
    native_note_detail(label, error.map(|error| format!("{error:?}")));
}

/// `detail` must be a fixed variant/kind/status class only (no URL, name,
/// path or id); callers format enum Debug values, never messages.
/// The last few non-secret native/send notes (fixed labels, error kind and HTTP
/// status only), newest last. The packed backend already includes them in its
/// diagnostics; the SQLite backend's status appends them here.
pub fn recent_native_notes() -> Vec<String> {
    NATIVE_NOTES
        .lock()
        .map(|notes| {
            notes
                .iter()
                .map(|note| format!("native_note {note}"))
                .collect()
        })
        .unwrap_or_default()
}

pub(crate) fn native_note_detail(label: &'static str, detail: Option<String>) {
    if let Ok(mut notes) = NATIVE_NOTES.lock() {
        if notes.len() >= 12 {
            notes.remove(0);
        }
        notes.push(match detail {
            Some(detail) => format!("{label} {detail}"),
            None => label.to_owned(),
        });
    }
    LAST_CREATE_FAILURE
        .lock()
        .map(|mut last| *last = Some(label))
        .ok();
}

/// Last connect-preparation refusal: `<stage> <variant>` (fixed labels).
static PREPARE_FAILURE: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);

pub(crate) fn prepare_failure(label: &'static str, kind: String) {
    let line = format!("{label} {kind}");
    native_note_detail(label, Some(kind));
    if let Ok(mut last) = PREPARE_FAILURE.lock() {
        *last = Some(line);
    }
}

/// The last connect-preparation refusal, e.g. `prepare_streamed_pending ScanLimit`.
pub fn last_prepare_failure() -> Option<String> {
    PREPARE_FAILURE.lock().ok().and_then(|last| last.clone())
}

/// Last fixed create/completion failure label (for create_timing).
static LAST_CREATE_FAILURE: std::sync::Mutex<Option<&'static str>> = std::sync::Mutex::new(None);

pub fn last_create_failure_label() -> Option<&'static str> {
    LAST_CREATE_FAILURE.lock().ok().and_then(|last| *last)
}

/// The fixed label of the last packed-recovery open stage reached.
pub fn packed_recovery_open_stage() -> &'static str {
    OPEN_STAGE.lock().map(|stage| *stage).unwrap_or("unknown")
}

#[cfg_attr(
    windows,
    expect(
        clippy::large_enum_variant,
        reason = "Preserve the existing by-value ownership and allocation behavior for this bounded operation"
    )
)]
enum RetainedCapsule {
    None,
    Migration(MigrationFailure),
    Existing(ExistingOpenFailure),
    Attach(RuntimeAttachmentFailure),
}

/// Failed migration/open/attach. The actual native owners stay retained in
/// this capsule: keep it alive (sticky RootHold) until normal shutdown. No
/// retry, reopen, repair or loose-store fallback is offered.
pub struct PackedRecoveryOpenError {
    error: StoreError,
    _retained: RetainedCapsule,
}
impl PackedRecoveryOpenError {
    pub fn error(&self) -> StoreError {
        self.error
    }
    fn plain(error: StoreError) -> Self {
        Self {
            error,
            _retained: RetainedCapsule::None,
        }
    }
}
impl std::fmt::Debug for PackedRecoveryOpenError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let kind = match &self._retained {
            RetainedCapsule::None => "none",
            RetainedCapsule::Migration(_) => "migration",
            RetainedCapsule::Existing(_) => "existing",
            RetainedCapsule::Attach(_) => "attach",
        };
        write!(
            f,
            "PackedRecoveryOpenError({:?}, retained={kind})",
            self.error
        )
    }
}

/// Installed Live packed owner for ONE physical state root. Cloning the
/// handle grants no capability beyond admitting observed rounds.
#[derive(Clone)]
pub struct PackedRecoveryHandle {
    owner: Arc<PackedRuntimeOwner>,
}

impl PackedRecoveryHandle {
    /// The installed owner's exact journal context (no second state-root
    /// open, which the installed owner deliberately refuses as Busy).
    pub(crate) fn journal_context(&self) -> Result<JournalContext, StoreError> {
        self.owner.observe(|owner| Ok(owner.accounting.context()))
    }
    /// Compaction post-Live check: content digest of the current Entry rows
    /// (escrow and seal rows are not Entry rows). Read-only observation.
    pub(crate) fn compaction_content_digest(
        &self,
    ) -> Result<crate::recovery_compaction::ContentDigest, StoreError> {
        self.owner.observe(|owner| {
            let entries = owner.accounting.entries();
            crate::recovery_compaction::content_digest(entries.values()?.map(|(_, entry)| entry))
        })
    }
    /// Best-effort retirement of one batch of finished records (see
    /// `RETIREMENT_ENABLED`). Never holds or blocks; returns retired rows.
    pub fn retire_finished_slice(&self) -> usize {
        self.owner.retire_finished_batch()
    }
    /// Primary capacity path: one Event::Grant (one full inventory) for the
    /// whole observed wave: each file's ciphertext container bound plus the
    /// per-target metadata allowance. `scope` must be this round's exact
    /// provider/root; space/root-resource come from the caller's binding.
    pub fn admit_storage_round(
        &self,
        scope: &EditJournalScope,
        round: &crate::NativeObservedStorageRound,
    ) -> Result<(), StoreError> {
        let provider = round.provider_scope();
        let root = round.root();
        let policy = round.policy();
        let own = self.owner.policy();
        if scope.profile_id != provider.profile_id()
            || scope.account_subject != provider.account_id()
            || scope.server_origin != provider.server_origin()
            || scope.root_volume_serial != root.volume_serial
            || scope.root_file_index != root.file_index
            || (
                policy.max_content_bytes,
                policy.max_state_bytes,
                policy.max_entries,
                policy.max_metadata_bytes_per_scan,
            ) != (
                own.max_content_bytes,
                own.max_state_bytes,
                own.max_entries,
                own.max_metadata_bytes_per_scan,
            )
        {
            return Err(StoreError::Invalid);
        }
        let targets = round
            .files()
            .iter()
            .map(|file| {
                Ok(RuntimeTargetObservation {
                    local_file: file.local_file(),
                    positive_usn: file.positive_usn(),
                    content_bytes: file.byte_len(),
                    maximum_body_bytes: crate::streamed_store::packed_body_bound(file.byte_len())?,
                })
            })
            .collect::<Result<Vec<_>, StoreError>>()?;
        self.owner.admit_round(scope, &targets)
    }
    /// Dispatcher entry: admit `round` under a scope ALREADY registered by an
    /// actual store open for its provider/root. Ok(false) when none is known
    /// yet (writes then use bounded-purpose grants; nothing is fabricated).
    pub fn admit_observed_storage_round(
        &self,
        round: &crate::NativeObservedStorageRound,
    ) -> Result<bool, StoreError> {
        let Some(scope) = self
            .owner
            .registered_scope_for(round.provider_scope(), round.root())?
        else {
            return Ok(false);
        };
        self.admit_storage_round(&scope, round)?;
        Ok(true)
    }
    /// The exact store policy this owner was admitted with (pass it to
    /// observe_storage_round so admission policy equality holds).
    pub fn policy(&self) -> StorePolicy {
        self.owner.policy()
    }
    /// End the open round (unspent allowance stays charged).
    /// Non-secret diagnostic: the cached complete-history decode refusal (a
    /// StoreError variant only; no path, id or content), if any.
    /// Last few non-secret packed timing/refusal notes, newest last, e.g.
    /// "grant_mint 4120ms" or "quota_lock_wait 5003ms Busy".
    pub fn diagnostics(&self) -> Vec<String> {
        self.owner
            .diagnostics
            .lock()
            .map(|notes| {
                notes
                    .iter()
                    .map(|(label, ms, error)| match error {
                        Some(error) => format!("{label} {ms}ms {error:?}"),
                        None => format!("{label} {ms}ms"),
                    })
                    .chain(
                        self.owner
                            .scan_usage
                            .lock()
                            .map(|usage| usage.iter().cloned().collect::<Vec<_>>())
                            .unwrap_or_default(),
                    )
                    .chain(
                        NATIVE_NOTES
                            .lock()
                            .map(|notes| notes.clone())
                            .unwrap_or_default(),
                    )
                    .chain(std::iter::once(format!(
                        "history_refolds={} rebuilds={} retired_rows_session={} retire_skipped=[{}]",
                        REFOLDS.load(std::sync::atomic::Ordering::Relaxed),
                        REBUILDS.load(std::sync::atomic::Ordering::Relaxed),
                        RETIRED_ROWS.load(std::sync::atomic::Ordering::Relaxed),
                        retirement_skip_summary()
                    )))
                    .collect()
            })
            .unwrap_or_default()
    }
    pub fn history_refusal(&self) -> Option<StoreError> {
        let owner = self.owner.owner.lock().ok()?;
        let head = owner.accounting.head();
        owner
            .decode_refusals
            .values()
            .find(|(refused, _)| *refused == head)
            .map(|(_, error)| *error)
    }
    pub fn end_storage_round(&self) -> Result<(), StoreError> {
        self.owner.end_round()
    }
    /// (round, standing) live remaining (bytes, entries), informational only.
    pub fn grant_remaining(&self) -> Result<RemainingGrants, StoreError> {
        self.owner.grant_remaining()
    }
}

/// Run migration-or-open for ONE admitted private state root and install the
/// resulting Live owner process-wide; every later SnapshotStore/namespace
/// store open for this state root is routed to it.
/// - no `cloud-files-edit-journal-v3` entry: observe the loose plan under a
///   short unscoped quota lease, then migrate_once + activate_import with a
///   witness sink built for `Some(source_commitment)`;
/// - an existing v3 entry: read_existing_live with a sink built for `None`.
///
/// The caller must already hold its lifetime broker exclusion.
/// `gui_state` selects the SAME root admission the stores use: the existing
/// GUI DPAPI compatibility root (RecoveryStateRoot::existing_gui), or the
/// strict modern private root for headless (PrivateDirectory::open_under).
#[cfg_attr(
    windows,
    expect(
        clippy::result_large_err,
        reason = "Return ownership of retained recovery state on failure without requiring an allocation on the error path"
    )
)]
pub fn open_or_migrate_packed_recovery(
    state_directory: &std::path::Path,
    gui_state: bool,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence_for: &dyn Fn(Option<[u8; 32]>) -> Arc<dyn WitnessPersistence>,
) -> Result<PackedRecoveryHandle, PackedRecoveryOpenError> {
    open_stage("open_state_root");
    let root = if gui_state {
        RecoveryStateRoot::existing_gui(state_directory)
            .map_err(|_| PackedRecoveryOpenError::plain(StoreError::Io))?
    } else {
        let parent = state_directory
            .parent()
            .ok_or(PackedRecoveryOpenError::plain(StoreError::Invalid))?;
        let name = state_directory
            .file_name()
            .ok_or(PackedRecoveryOpenError::plain(StoreError::Invalid))?;
        let parent = raiun_control_windows::PinnedDirectory::open(parent)
            .map_err(|_| PackedRecoveryOpenError::plain(StoreError::Io))?;
        RecoveryStateRoot::modern(Arc::new(
            raiun_control_windows::PrivateDirectory::open_under(&parent, name)
                .map_err(|_| PackedRecoveryOpenError::plain(StoreError::Io))?,
        ))
    };
    if crate::streamed_store::packed_runtime_directory::installed_for(root.identity()).is_some()
        || crate::streamed_store::sqlite_recovery_runtime::installed_for(root.identity()).is_some()
    {
        return Err(PackedRecoveryOpenError::plain(StoreError::Busy));
    }
    let admission =
        RecoveryAdmission::new_admitted(Arc::clone(&root), Arc::clone(&protector), policy)
            .map_err(PackedRecoveryOpenError::plain)?;
    let present =
        match std::fs::symlink_metadata(root.path().join(crate::recovery_admission::PACK_ROOT)) {
            Ok(_) => true,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => false,
            Err(_) => return Err(PackedRecoveryOpenError::plain(StoreError::Io)),
        };
    let parts = if present {
        open_stage("reopen_start");
        read_existing_live(
            &admission,
            Arc::clone(&root),
            protector,
            policy,
            persistence_for(None),
        )
        .map_err(|failure| PackedRecoveryOpenError {
            error: failure.error(),
            _retained: RetainedCapsule::Existing(failure),
        })?
    } else {
        open_stage("migrate_start");
        // A missing pack root is NOT proof that no store exists: if Registry2
        // already witnesses any recovery journal (Live, Importing or a pending
        // compaction), stale loose v2 must never be re-migrated into a wrong
        // v3 that refuses every later open. Checked FIRST, from the root
        // identity alone, before any reservation or observation can create a
        // v2 root or quota.lock (nothing may create v2 while a marker exists).
        let refuse = || {
            open_stage("migrate_refused_existing_witness");
            PackedRecoveryOpenError::plain(StoreError::IncompleteEvidence)
        };
        let context = JournalContext::from_original_state_identity(root.identity())
            .map_err(PackedRecoveryOpenError::plain)?;
        let guard = persistence_for(None);
        let compaction = match guard.read_authenticated(&context) {
            // No journal state at all: first migration, exactly as before.
            Ok(None) => None,
            // The ONE exception (inert while disabled): Pending(ObserveVerified)
            // with the staged v2 root ALREADY in the slot by identity. Read
            // only; nothing is created. Roster/policy re-checked after observe,
            // and the broker re-proves layout + marker inside the create CAS.
            Ok(Some(_)) if crate::recovery_compaction_marker::COMPACTION_ENABLED => {
                match compaction_slot_ready(&*guard, &context, &root) {
                    Some(marker) => Some(marker),
                    None => return Err(refuse()),
                }
            }
            Ok(Some(_)) | Err(_) => return Err(refuse()),
        };
        let plan = {
            // Compaction import: the SAME frozen-tree rule through the
            // marker-derived proof; first-time migration: today's rule.
            let lease = match compaction.as_ref() {
                None => admission.try_reserve_unscoped(0, 0),
                Some(marker) => {
                    match crate::recovery_compaction_marker::CompactionImportExemption::from_ready_marker(marker) {
                        Some(exemption) => admission.try_reserve_unscoped_compaction(&exemption),
                        None => return Err(refuse()),
                    }
                }
            }
            .map_err(PackedRecoveryOpenError::plain)?;
            let plan = ObservedMigrationPlan::observe(&lease, policy)
                .map_err(PackedRecoveryOpenError::plain)?;
            drop(lease);
            Arc::new(plan)
        };
        if plan.context() != context
            || compaction.as_ref().is_some_and(|marker| {
                marker.staged_roster != plan.source_commitment()
                    || marker.policy != crate::recovery_compaction_marker::policy_tuple(policy)
            })
        {
            return Err(refuse());
        }
        // Marker-derived single-count proof (compaction import only); a
        // first-time migration has no marker and keeps the unchanged rule.
        let import_exemption = compaction.as_ref().and_then(
            crate::recovery_compaction_marker::CompactionImportExemption::from_ready_marker,
        );
        if compaction.is_some() && import_exemption.is_none() {
            return Err(refuse());
        }
        let persistence = persistence_for(Some(plan.source_commitment()));
        let migration = migrate_once(
            &admission,
            plan,
            protector,
            policy,
            Arc::clone(&persistence),
            Arc::clone(&root),
            import_exemption,
        )
        .map_err(|failure| PackedRecoveryOpenError {
            error: failure.error(),
            _retained: RetainedCapsule::Migration(failure),
        })?;
        migration
            .activate_import(&*persistence)
            .map_err(|failure| PackedRecoveryOpenError {
                error: failure.error(),
                _retained: RetainedCapsule::Migration(failure),
            })?
    };
    let owner =
        PackedRuntimeOwner::from_activated(parts).map_err(|failure| PackedRecoveryOpenError {
            error: failure.error(),
            _retained: RetainedCapsule::Attach(failure),
        })?;
    open_stage("install_owner");
    crate::streamed_store::packed_runtime_directory::install(Arc::clone(&owner))
        .map_err(PackedRecoveryOpenError::plain)?;
    open_stage("installed");
    Ok(PackedRecoveryHandle { owner })
}

/// The single installed Live packed owner of this process, if exactly one is
/// installed (the broker installs one per user state root).
pub fn installed_packed_recovery() -> Option<PackedRecoveryHandle> {
    crate::streamed_store::packed_runtime_directory::single_installed()
        .map(|owner| PackedRecoveryHandle { owner })
}

impl PackedRuntimeOwner {
    /// Record the single interrupted Pending upload claim as Uncertain, paid
    /// by a freshly minted bounded-purpose grant (full original inventory).
    /// Its bytes stay charged and unreferenced; nothing is truncated.
    fn resolve_unresolved_tail(&self) -> Result<(), StoreError> {
        // One frame per interrupted claim (per-grant revision CAS).
        while self.resolve_one_tail()? {}
        Ok(())
    }

    fn resolve_one_tail(&self) -> Result<bool, StoreError> {
        self.write_mode(true, |this, owner, effect| {
            let Some(claim) = owner.accounting.unresolved_tail() else {
                return Ok(false);
            };
            let scope = owner.accounting.escrow_bookkeeping().grant_scope(claim.0)?;
            if !owner.accounting.entries_exclusive() {
                return Err(StoreError::Busy);
            }
            let mut core = this.journal.lock().map_err(|_| StoreError::Io)?;
            let mut body = this.bodies.lock().map_err(|_| StoreError::Io)?;
            let bound = {
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                let (key, envelope) = runtime_uncertain_probe()?;
                measure(
                    &mut core,
                    &[JournalMutation::insert(key, envelope.as_slice())],
                    &mut budget,
                )?
            };
            let mut grant = this.mint(
                owner,
                &mut core,
                &mut body,
                &scope,
                RuntimeRound::BoundedPurpose,
                Charge {
                    physical_bytes: bound,
                    reservation_bytes: 0,
                    entries: 1,
                },
                effect,
            )?;
            let (prepared, permit) = {
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                grant.prepare_resolve_uncertain(
                    &mut core,
                    &mut body,
                    &owner.accounting,
                    &mut budget,
                    claim,
                )?
            };
            let previous = owner.accounting.head();
            let mut budget = this.policy.max_metadata_bytes_per_scan;
            core.commit(prepared, permit, &mut budget)?;
            witness(&mut core, &mut owner.slot, &*this.persistence, &mut budget)?;
            let mut budget = this.policy.max_metadata_bytes_per_scan;
            let changed = owner.accounting.advance_metadata(
                &mut core,
                &mut body,
                this.policy,
                &mut budget,
            )?;
            {
                let mut budget = this.policy.max_metadata_bytes_per_scan;
                let mut usage = core.verified_pack_usage(&mut budget)?;
                grant.confirm_resolve(&mut usage, &mut body, &owner.accounting)?;
            }
            Self::note_advance(owner, previous, &changed);
            Ok(true)
        })
    }

    /// Normal shutdown: waits for any in-flight write (owner mutex), then
    /// refuses every later write. Nothing is held, refunded or deleted.
    pub(super) fn shutdown(&self) {
        let mut owner = match self.owner.lock() {
            Ok(owner) => owner,
            Err(poisoned) => poisoned.into_inner(),
        };
        owner.closed = true;
    }
}

impl PackedRecoveryHandle {
    /// Normal shutdown barrier: returns only after any in-flight packed
    /// commit (including an upload body append) has finished; later writes
    /// refuse before any effect.
    pub fn shutdown(&self) {
        self.owner.shutdown();
    }
}

impl PackedRuntimeOwner {
    fn note_diag(
        &self,
        label: &'static str,
        elapsed: std::time::Duration,
        error: Option<StoreError>,
    ) {
        if let Ok(mut notes) = self.diagnostics.lock() {
            if notes.len() >= 8 {
                notes.pop_front();
            }
            notes.push_back((
                label,
                u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX),
                error,
            ));
        }
    }

    /// `history_refold <ms> rows=<n> entries=<e> bytes=<b> ok|refused`, for
    /// every refused refold and any successful one of 20 ms or more.
    fn note_refold(
        &self,
        started: std::time::Instant,
        rows: usize,
        before: (u64, usize),
        budget: &DiscoveryBudget,
        ok: bool,
    ) {
        let elapsed = started.elapsed();
        if ok && elapsed < std::time::Duration::from_millis(20) {
            return;
        }
        self.note_scan_text(format!(
            "history_refold {}ms rows={rows} entries={} bytes={} {}",
            elapsed.as_millis(),
            before.1.saturating_sub(budget.remaining_entries()),
            before.0.saturating_sub(budget.remaining_metadata_bytes()),
            if ok { "ok" } else { "refused" }
        ));
    }

    /// The round grant ENDS (replaced or round closed): drop it and return
    /// its unspent allowance to capacity in the folded book (bookkeeping).
    fn drop_round_grant(owner: &mut OwnerState) {
        if let Some(grant) = owner.round.take() {
            let _ = owner
                .accounting
                .escrow_bookkeeping_mut()
                .release_grant(grant.id());
        }
    }
    /// The standing grant ENDS (replaced): same as end_round.
    fn drop_standing_grant(owner: &mut OwnerState) {
        if let Some(grant) = owner.standing.take() {
            let _ = owner
                .accounting
                .escrow_bookkeeping_mut()
                .release_grant(grant.id());
        }
    }

    /// Numbers-only free-form usage line (callers format numbers only).
    fn note_scan_text(&self, line: String) {
        if let Ok(mut usage) = self.scan_usage.lock() {
            if usage.len() >= 4 {
                usage.pop_front();
            }
            usage.push_back(line);
        }
    }

    /// Numbers-only usage of one complete-history pass against its allowance.
    fn note_scan(
        &self,
        label: &'static str,
        policy: StorePolicy,
        budget: &DiscoveryBudget,
        journal_bytes: u64,
        records: usize,
    ) {
        let bytes = policy
            .max_metadata_bytes_per_scan
            .saturating_sub(budget.remaining_metadata_bytes());
        let entries = policy
            .max_entries
            .saturating_sub(budget.remaining_entries());
        if let Ok(mut usage) = self.scan_usage.lock() {
            if usage.len() >= 4 {
                usage.pop_front();
            }
            usage.push_back(format!(
                "{label} bytes={bytes}/{} entries={entries}/{} journal={journal_bytes} records={records}",
                policy.max_metadata_bytes_per_scan, policy.max_entries
            ));
        }
    }
}
