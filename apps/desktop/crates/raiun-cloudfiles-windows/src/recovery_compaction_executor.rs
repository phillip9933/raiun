//! Offline compaction S5c-1: the pre-migration executor. Inert: it is a
//! no-op unless COMPACTION_ENABLED, and its only intended caller is the
//! broker's `attach_packed_recovery`, strictly BEFORE
//! `open_or_migrate_packed_recovery` and before any profile runtime, while
//! the lifetime `broker.lock` excludes every other writer of this state.
//!
//! Option A: the plan carries EVERY current row (empty drop set). The run is
//! export -> verify_export -> begin -> write-ahead identity-bound moves ->
//! fresh lease -> real observe (roster == marker) -> ObserveVerified; the
//! normal startup then migrates through the guard exception. Every refusal
//! keeps the recorded phase and returns a fixed label; nothing is deleted.
use crate::recovery_compaction::{CompactionPlan, content_digest};
use crate::recovery_compaction_export::export_loose_v2;
use crate::recovery_compaction_marker::{
    COMPACTION_ENABLED, RECOVERY_LOOSE_V2_DIRECTORY as V2, RECOVERY_PACK_DIRECTORY as V3,
    RECOVERY_RETIRED_PARENT, RecoveryCompactionIdentity, RecoveryCompactionMarker,
    RecoveryCompactionPhase as Phase, policy_tuple,
};
use crate::recovery_journal::{JournalContext, WitnessPersistence};
use crate::recovery_pack_migration::ObservedMigrationPlan;
use crate::recovery_pack_runtime::{
    native_note_detail, open_state_root, open_verify_only, verify_pending_original,
};
use crate::streamed_store::{StoreError, StorePolicy};
use crate::{EditRecordProtector, recovery_admission::RecoveryAdmission};
use raiun_control_windows::{PinnedDirectory, PrivateDirectory};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::sync::Arc;

const STAGING_NAME: &str = "staging";

/// Fixed-label refusal (the label is the only diagnostic detail).
#[derive(Clone, Copy, Debug)]
pub struct CompactionStop {
    pub label: &'static str,
    pub error: StoreError,
}

fn stop(label: &'static str, error: StoreError) -> CompactionStop {
    native_note_detail("compaction_refused", Some(format!("{label} {error:?}")));
    CompactionStop { label, error }
}

/// One-shot request (S7): `<state parent>/Raiun-retired-recovery/
/// compaction-request.json` = `{"stamp":"<yyyymmddHHMMSS>"}`. Never deleted;
/// renamed to `compaction-request-<stamp>.done.json` only after Live plus
/// the content check pass.
pub struct CompactionRequest {
    pub stamp: String,
    /// `"mode": "precheck"`: every pre-begin step (headroom, free disk,
    /// export, staged dry run, import-decode dry run) but NEVER begin.
    pub precheck_only: bool,
}

const REQUEST_FILE: &str = "compaction-request.json";
const MAX_REQUEST_BYTES: u64 = 4096;

fn request_path(state_directory: &Path) -> Option<PathBuf> {
    Some(
        state_directory
            .parent()?
            .join(RECOVERY_RETIRED_PARENT)
            .join(REQUEST_FILE),
    )
}

fn note_request(stamp: &str, state: &str) {
    native_note_detail(
        "compaction_request",
        Some(format!("stamp={stamp} state={state}")),
    );
}

/// Ok(None): no request file. Err: a file exists but is not a valid request.
fn read_request(state_directory: &Path) -> Result<Option<CompactionRequest>, CompactionStop> {
    let path = request_path(state_directory)
        .ok_or_else(|| stop("compaction_request_path", StoreError::Invalid))?;
    let metadata = match std::fs::symlink_metadata(&path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(stop("compaction_request_read", StoreError::Io)),
        Ok(metadata) => metadata,
    };
    if !metadata.is_file()
        || metadata.file_type().is_symlink()
        || metadata.len() > MAX_REQUEST_BYTES
    {
        return Err(stop("compaction_request_shape", StoreError::Invalid));
    }
    let bytes =
        std::fs::read(&path).map_err(|_| stop("compaction_request_read", StoreError::Io))?;
    let value: serde_json::Value = serde_json::from_slice(&bytes)
        .map_err(|_| stop("compaction_request_parse", StoreError::Invalid))?;
    let object = value
        .as_object()
        .filter(|object| object.keys().all(|key| key == "stamp" || key == "mode"))
        .ok_or_else(|| stop("compaction_request_parse", StoreError::Invalid))?;
    let stamp = object
        .get("stamp")
        .and_then(serde_json::Value::as_str)
        .filter(|stamp| crate::recovery_compaction_marker::valid_stamp(stamp))
        .ok_or_else(|| stop("compaction_request_stamp", StoreError::Invalid))?;
    let precheck_only = match object.get("mode") {
        None => false,
        Some(serde_json::Value::String(mode)) if mode == "precheck" => true,
        Some(_) => return Err(stop("compaction_request_mode", StoreError::Invalid)),
    };
    Ok(Some(CompactionRequest {
        stamp: stamp.to_owned(),
        precheck_only,
    }))
}

/// Resolve any pending compaction marker (roll forward strictly by phase),
/// or start a fresh run when the one-shot request file asks for one. Returns
/// Ok when there is nothing to do, or when the registry is
/// Pending(ObserveVerified) and the normal open must now migrate. A no-op
/// while COMPACTION_ENABLED is false.
pub fn run_before_attach(
    state_directory: &Path,
    gui_state: bool,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence_for: &dyn Fn(Option<[u8; 32]>) -> Arc<dyn WitnessPersistence>,
) -> Result<(), CompactionStop> {
    if !COMPACTION_ENABLED {
        return Ok(());
    }
    let root =
        open_state_root(state_directory, gui_state).map_err(|e| stop("compaction_root", e))?;
    let context = JournalContext::from_original_state_identity(root.identity())
        .map_err(|e| stop("compaction_context", e))?;
    drop(root);
    let persistence = persistence_for(None);
    let request = match read_request(state_directory) {
        Ok(request) => request,
        Err(refused) => {
            note_request("-", &format!("refused:{}", refused.label));
            None
        }
    };
    let (marker, compacted_from) = match persistence.read_authenticated(&context) {
        Ok(None) => {
            if let Some(request) = &request {
                note_request(&request.stamp, "skipped");
            }
            return Ok(());
        }
        Ok(Some(_)) => (
            persistence
                .read_compaction(&context)
                .map_err(|e| stop("compaction_marker_read", e))?,
            persistence
                .read_compacted_from(&context)
                .map_err(|e| stop("compaction_summary_read", e))?,
        ),
        Err(error) => return Err(stop("compaction_registry", error)),
    };
    // Idempotent request: a pending marker always wins; a request whose
    // stamp already produced the current store never reruns.
    let request = match (&marker, request) {
        (Some(_), Some(request)) => {
            note_request(&request.stamp, "skipped");
            None
        }
        (None, Some(request))
            if compacted_from
                .as_ref()
                .is_some_and(|summary| summary.stamp == request.stamp) =>
        {
            note_request(&request.stamp, "done");
            None
        }
        (_, request) => request,
    };
    let marker = match (marker, request) {
        (None, None) => return Ok(()),
        (None, Some(request)) => match fresh_run(
            state_directory,
            gui_state,
            Arc::clone(&protector),
            policy,
            &persistence,
            &context,
            &request,
        ) {
            Ok(Some(marker)) => marker,
            // Precheck-only request completed: nothing begun; keep the
            // staging export, retire the request, continue the normal open.
            Ok(None) => {
                note_request(&request.stamp, "prechecked");
                rename_request(state_directory, &request.stamp, "prechecked", "ok");
                return Ok(());
            }
            // Refused BEFORE begin (precheck, headroom, export, ...): the
            // store is untouched and Live. Retire the request (never delete)
            // and continue the normal open. A failed/uncertain begin itself
            // keeps "needs attention".
            Err(refused) if refused.label != "compaction_begin" => {
                retire_request(state_directory, &request.stamp, refused.label);
                return Ok(());
            }
            Err(refused) => return Err(refused),
        },
        // A pending marker always wins over a new request.
        (Some(marker), _) => marker,
    };
    let stamp = marker.stamp.clone();
    match roll_forward(
        state_directory,
        gui_state,
        protector,
        policy,
        &*persistence,
        persistence_for,
        &context,
        marker,
    ) {
        // A completed verified abort/revert restored the exact Live state.
        Err(refused)
            if refused.label == "compaction_reverted" || refused.label == "compaction_aborted" =>
        {
            retire_request(state_directory, &stamp, refused.label);
            Ok(())
        }
        other => other,
    }
}

/// Rename (never delete) the request naming `stamp` to
/// `compaction-request-<stamp>.refused.json` and log the label. A later run
/// needs a new request with a new stamp.
fn retire_request(state_directory: &Path, stamp: &str, label: &'static str) {
    note_request(stamp, &format!("refused:{label}"));
    rename_request(state_directory, stamp, "refused", label);
}

/// Rename (never delete, never overwrite) the request naming `stamp` to
/// `compaction-request-<stamp>.<outcome>.json`, and record the fixed reason
/// label in a NEW sibling `compaction-request-<stamp>.<outcome>.reason.txt`
/// (create-only; the request content itself is never rewritten).
fn rename_request(state_directory: &Path, stamp: &str, outcome: &str, reason: &str) {
    let Some(path) = request_path(state_directory) else {
        return;
    };
    let target = path.with_file_name(format!("compaction-request-{stamp}.{outcome}.json"));
    if matches!(read_request(state_directory), Ok(Some(found)) if found.stamp == stamp)
        && std::fs::symlink_metadata(&target).is_err()
    {
        let _ = std::fs::rename(&path, &target);
    }
    let reason_path =
        path.with_file_name(format!("compaction-request-{stamp}.{outcome}.reason.txt"));
    let _ = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&reason_path)
        .and_then(|mut file| {
            use std::io::Write;
            writeln!(file, "{outcome} {reason}")?;
            file.sync_all()
        });
}

/// Last startup error (fixed labels only, no paths or content), overwriting
/// ONLY `<state parent>/Raiun-retired-recovery/last-startup-error.txt`.
/// Best effort; inert while compaction is disabled.
pub fn record_startup_error(state_directory: &Path, message: &str) {
    if !COMPACTION_ENABLED {
        return;
    }
    let Some(parent) = state_directory.parent() else {
        return;
    };
    let directory = parent.join(RECOVERY_RETIRED_PARENT);
    if identity_at(&directory).ok().flatten().is_none()
        && create_new_private(parent, RECOVERY_RETIRED_PARENT).is_err()
    {
        return;
    }
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0);
    let _ = std::fs::write(
        directory.join("last-startup-error.txt"),
        format!("unix_time={stamp}\n{message}\n"),
    );
}

/// Bound locations of one run (names locate; identities decide).
struct Paths {
    state_v3: PathBuf,
    state_v2: PathBuf,
    retired: PathBuf,
    retired_v3: PathBuf,
    retired_v2: PathBuf,
    staging: PathBuf,
    staging_v2: PathBuf,
}

fn paths(state_directory: &Path, retired_name: &str) -> Result<Paths, CompactionStop> {
    let parent = state_directory
        .parent()
        .ok_or_else(|| stop("compaction_paths", StoreError::Invalid))?;
    let retired = parent.join(RECOVERY_RETIRED_PARENT).join(retired_name);
    let staging = retired.join(STAGING_NAME);
    Ok(Paths {
        state_v3: state_directory.join(V3),
        state_v2: state_directory.join(V2),
        retired_v3: retired.join(V3),
        retired_v2: retired.join(V2),
        staging_v2: staging.join(V2),
        staging,
        retired,
    })
}

/// Identity of a real directory at `path`, None when absent; reparse points
/// and non-directories refuse (PinnedDirectory rejects them).
fn identity_at(path: &Path) -> Result<Option<RecoveryCompactionIdentity>, CompactionStop> {
    match std::fs::symlink_metadata(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(stop("compaction_probe", StoreError::Io)),
        Ok(_) => {
            let id = PinnedDirectory::open(path)
                .map_err(|_| stop("compaction_probe", StoreError::Io))?
                .identity();
            Ok(Some((id.volume_serial, id.file_index)))
        }
    }
}

/// One write-ahead move: done (dest holds `expected`, source absent) is
/// accepted as-is; not done (source holds `expected`, dest absent) is
/// performed and re-verified; anything else refuses.
fn move_by_identity(
    from: &Path,
    to: &Path,
    expected: RecoveryCompactionIdentity,
    label: &'static str,
) -> Result<(), CompactionStop> {
    match (identity_at(from)?, identity_at(to)?) {
        (None, Some(id)) if id == expected => return Ok(()),
        (Some(id), None) if id == expected => {}
        _ => return Err(stop(label, StoreError::IncompleteEvidence)),
    }
    std::fs::rename(from, to).map_err(|_| stop(label, StoreError::Io))?;
    match (identity_at(from)?, identity_at(to)?) {
        (None, Some(id)) if id == expected => Ok(()),
        _ => Err(stop(label, StoreError::IncompleteEvidence)),
    }
}

/// Create a NEW current-user-only directory `name` under `parent`.
fn create_new_private(parent: &Path, name: &str) -> Result<PathBuf, CompactionStop> {
    let path = parent.join(name);
    match std::fs::symlink_metadata(&path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        _ => {
            return Err(stop(
                "compaction_retired_exists",
                StoreError::IncompleteEvidence,
            ));
        }
    }
    let pinned =
        PinnedDirectory::open(parent).map_err(|_| stop("compaction_mkdir", StoreError::Io))?;
    PrivateDirectory::create_or_open_under(&pinned, OsStr::new(name))
        .map_err(|_| stop("compaction_mkdir", StoreError::Io))?;
    Ok(path)
}

/// Pre-begin dry run against the STAGED tree with the real gates the
/// post-move steps will meet: the staging directory is admitted as a state
/// root of its own, so `try_reserve_unscoped` runs the SAME full loose-v2
/// inventory (+ combined-usage check) and `ObservedMigrationPlan::observe`
/// the SAME walk/limits over exactly the tree that will be moved. The real
/// state's legacy usage is added to the combined check. Nothing is moved,
/// created (the staged root carries its own quota.lock) or registered.
fn precheck_staged(
    staging: &Path,
    real_root: &Arc<crate::recovery_state::RecoveryStateRoot>,
    protector: &Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    export: &crate::recovery_compaction_export::ExportedTree,
    import: &ImportEstimate,
) -> Result<StagedPrecheck, CompactionStop> {
    let label = |stage: &'static str, error: StoreError| {
        native_note_detail(
            "compaction_precheck",
            Some(format!("stage={stage} refused:{error:?}")),
        );
        stop(stage, error)
    };
    let parent = staging
        .parent()
        .ok_or_else(|| label("precheck_paths", StoreError::Invalid))?;
    let name = staging
        .file_name()
        .ok_or_else(|| label("precheck_paths", StoreError::Invalid))?;
    let pinned =
        PinnedDirectory::open(parent).map_err(|_| label("precheck_root", StoreError::Io))?;
    let staged_root = crate::recovery_state::RecoveryStateRoot::modern(Arc::new(
        PrivateDirectory::open_under(&pinned, name)
            .map_err(|_| label("precheck_root", StoreError::Io))?,
    ));
    // Today's rule (for the log only) and the compaction-import rule the
    // post-move lease and creation reservation apply under the exemption.
    let (normal_bytes, inventory_entries) =
        crate::streamed_store::SnapshotStore::accounted_state_usage_while_locked(
            Arc::clone(&staged_root),
            Arc::clone(protector),
            policy,
        )
        .map_err(|e| label("precheck_inventory", e))?;
    let (inventory_bytes, frozen_entries) =
        crate::streamed_store::SnapshotStore::accounted_frozen_import_usage_while_locked(
            Arc::clone(&staged_root),
            Arc::clone(protector),
            policy,
        )
        .map_err(|e| label("precheck_inventory_frozen", e))?;
    if frozen_entries != inventory_entries {
        return Err(label(
            "precheck_inventory_frozen",
            StoreError::IncompleteEvidence,
        ));
    }
    let legacy = crate::recovery_admission::legacy_recovery_usage(real_root, policy)
        .map_err(|e| label("precheck_legacy", e))?;
    // Post-move state exactly as the real post-move lease sees it under the
    // exemption: staged loose v2 at its ACTUAL file bytes, entries
    // single-counted (exempt), NO old pack (retired by then), + legacy.
    let combined_bytes = inventory_bytes.saturating_add(legacy.0);
    let staged_file_bytes = export.bytes();
    let combined_entries = legacy.1;
    native_note_detail(
        "compaction_precheck",
        Some(format!(
            "stage=combined inventory_entries={inventory_entries} inventory_bytes={inventory_bytes} \
             staged_file_bytes={staged_file_bytes} legacy_entries={} legacy_bytes={} \
             entries={combined_entries} entries_without_exemption={} bytes={combined_bytes} \
             bytes_without_exemption={} entry_limit={} byte_limit={}",
            legacy.1,
            legacy.0,
            inventory_entries.saturating_add(legacy.1),
            normal_bytes.saturating_add(legacy.0),
            policy.max_entries,
            policy.max_state_bytes
        )),
    );
    if combined_bytes > policy.max_state_bytes || combined_entries > policy.max_entries {
        return Err(label("precheck_combined", StoreError::Quota));
    }
    let admission =
        RecoveryAdmission::new_admitted(Arc::clone(&staged_root), Arc::clone(protector), policy)
            .map_err(|e| label("precheck_admission", e))?;
    if identity_at(&staging.join(V2))? != Some(export.root_identity()) {
        return Err(label("precheck_root", StoreError::IncompleteEvidence));
    }
    let exemption =
        crate::recovery_compaction_marker::CompactionImportExemption::for_staged_export(export)
            .ok_or_else(|| label("precheck_lease", StoreError::IncompleteEvidence))?;
    let lease = admission
        .try_reserve_unscoped_compaction(&exemption)
        .map_err(|e| label("precheck_lease", e))?;
    let plan =
        ObservedMigrationPlan::observe(&lease, policy).map_err(|e| label("precheck_observe", e))?;
    drop(lease);
    if plan.source_commitment() != export.roster().digest {
        return Err(label("precheck_roster", StoreError::IncompleteEvidence));
    }
    native_note_detail(
        "compaction_precheck",
        Some(format!(
            "inventory_entries={inventory_entries} inventory_bytes={inventory_bytes} \
             observe_entries={} observe_bytes={} entry_limit={} byte_limit={} ok",
            plan.source_entries(),
            plan.source_bytes(),
            policy.max_entries,
            policy.max_state_bytes
        )),
    );
    migration_sum_check(
        (inventory_bytes, inventory_entries),
        normal_bytes,
        legacy,
        &plan,
        policy,
    )
    .map_err(|e| label("precheck_migration_sum", e))?;
    // Information only (not a gate): the metadata MEASURED on the staged tree
    // by the import's own classification. The real gate is the import-decode
    // dry run over the old store (see `dry_run_import_decode`).
    let measured_metadata = plan.metadata_bytes();
    native_note_detail(
        "compaction_precheck_info",
        Some(format!(
            "import_metadata_measured={} plan_metadata={} journal_estimate={}",
            measured_metadata, import.metadata_bytes, import.journal_estimate
        )),
    );
    Ok(StagedPrecheck {
        measured_metadata,
        source_entries: plan.source_entries(),
    })
}

/// What the staged dry run measured (inputs of the import-decode budget).
pub(super) struct StagedPrecheck {
    pub(super) measured_metadata: u64,
    pub(super) source_entries: usize,
}

/// The import's all-scope original-metadata decode, run READ-ONLY (the
/// non-holding reopen variant, same `verify_imported_metadata_locked`) over
/// the OLD packed store, a superset of the carried rows, under the SAME
/// scaled budget the new store's import will get (retained_history over the
/// predicted basis: journal estimate + measured metadata). Refuses on any
/// decode refusal; logs the bytes actually used against the budget.
fn dry_run_import_decode(
    parts: &crate::recovery_pack_driver::StorageParts,
    state: &Arc<crate::recovery_state::RecoveryStateRoot>,
    protector: &Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    import: &ImportEstimate,
    staged: &StagedPrecheck,
) -> Result<(), CompactionStop> {
    let basis = import
        .journal_estimate
        .saturating_add(staged.measured_metadata);
    let scaled = policy.retained_history(basis, staged.source_entries);
    let mut budget = crate::streamed_store::DiscoveryBudget::new(scaled);
    // Conservative: the new store's typed pass is charged up front, as the
    // real import charges its verify_current_state cost before the decode.
    budget
        .charge_external_scan(0, import.journal_estimate)
        .map_err(|e| stop("precheck_import_decode", e))?;
    let before = budget.remaining_metadata_bytes();
    let accounting = parts.accounting();
    let result = crate::streamed_store::packed_decoder_directory::verify_import_integrity_reopen(
        Arc::clone(accounting.entries()),
        Arc::clone(parts.journal()),
        Arc::clone(parts.bodies()),
        Arc::clone(state),
        accounting.context(),
        accounting.head(),
        accounting.body_identity(),
        accounting.body_bytes(),
        Arc::clone(protector),
        scaled,
        &mut budget,
        false,
    );
    let used = before.saturating_sub(budget.remaining_metadata_bytes());
    native_note_detail(
        "compaction_precheck",
        Some(format!(
            "import_decode_used={used} typed_estimate={} import_budget={} {}",
            import.journal_estimate,
            scaled.max_metadata_bytes_per_scan,
            match &result {
                Ok(_) => "ok".to_owned(),
                Err(error) => format!("refused:{error:?}"),
            }
        )),
    );
    result
        .map(|_| ())
        .map_err(|e| stop("precheck_import_decode", e))
}

/// Inputs of the import-budget predictor, from the plan's carried rows.
pub(super) struct ImportEstimate {
    /// Non-snapshot (metadata) bytes the semantic decoders read.
    pub(super) metadata_bytes: u64,
    /// Estimated new journal length (rows x per-row frame cost).
    pub(super) journal_estimate: u64,
}

/// EXACTLY the migration-creation reservation `try_reserve_migration_creation`
/// will charge (BOOTSTRAP + migration_capacity(plan)) on top of the loose v2
/// inventory and legacy usage, under the unchanged combined-usage rule.
/// `inventory.0` is the compaction-import (frozen, actual-file-bytes) charge;
/// `normal_inventory_bytes` (today's rule) is logged for comparison only.
fn migration_sum_check(
    inventory: (u64, usize),
    normal_inventory_bytes: u64,
    legacy: (u64, usize),
    plan: &ObservedMigrationPlan,
    policy: StorePolicy,
) -> Result<(), StoreError> {
    let maximum = crate::recovery_escrow::migration_capacity(plan)?;
    let pack_and_legacy = crate::recovery_escrow::BOOTSTRAP_BYTES
        .checked_add(maximum.physical_bytes)
        .and_then(|n| n.checked_add(maximum.reservation_bytes))
        .and_then(|n| n.checked_add(legacy.0))
        .ok_or(StoreError::Quota)?;
    let bytes = pack_and_legacy
        .checked_add(inventory.0)
        .ok_or(StoreError::Quota)?;
    let bytes_without_exemption = pack_and_legacy.saturating_add(normal_inventory_bytes);
    // The single-count compaction import rule admission applies with the
    // marker-derived exemption: staged loose ENTRIES are not added (bytes are).
    let entries = crate::recovery_escrow::BOOTSTRAP_ENTRIES
        .checked_add(maximum.entries)
        .and_then(|n| n.checked_add(legacy.1))
        .ok_or(StoreError::Quota)?;
    let entries_without_exemption = entries.saturating_add(inventory.1);
    let ok = bytes <= policy.max_state_bytes && entries <= policy.max_entries;
    native_note_detail(
        "compaction_precheck",
        Some(format!(
            "migration_entries={entries} migration_entries_without_exemption=\
             {entries_without_exemption} migration_bytes={bytes} \
             migration_bytes_without_exemption={bytes_without_exemption} entry_limit={} \
             byte_limit={} {}",
            policy.max_entries,
            policy.max_state_bytes,
            if ok { "ok" } else { "refused" }
        )),
    );
    if ok { Ok(()) } else { Err(StoreError::Quota) }
}

/// Attributable leftovers: a small plain sidecar written BEFORE export.
fn write_planned(retired: &Path, retired_name: &str, stamp: &str) -> Result<(), CompactionStop> {
    let pinned = PinnedDirectory::open(
        retired
            .parent()
            .ok_or_else(|| stop("compaction_planned", StoreError::Invalid))?,
    )
    .map_err(|_| stop("compaction_planned", StoreError::Io))?;
    let directory = PrivateDirectory::open_under(
        &pinned,
        retired
            .file_name()
            .ok_or_else(|| stop("compaction_planned", StoreError::Invalid))?,
    )
    .map_err(|_| stop("compaction_planned", StoreError::Io))?;
    let (mut file, _) = directory
        .create_new_file(OsStr::new("PLANNED.json"))
        .map_err(|_| stop("compaction_planned", StoreError::Io))?;
    let body = serde_json::json!({"retired_name": retired_name, "stamp": stamp});
    use std::io::Write;
    file.write_all(
        &serde_json::to_vec(&body).map_err(|_| stop("compaction_planned", StoreError::Invalid))?,
    )
    .and_then(|()| file.sync_all())
    .map_err(|_| stop("compaction_planned", StoreError::Io))
}

fn fresh_run(
    state_directory: &Path,
    gui_state: bool,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence: &Arc<dyn WitnessPersistence>,
    context: &JournalContext,
    request: &CompactionRequest,
) -> Result<Option<RecoveryCompactionMarker>, CompactionStop> {
    if !crate::recovery_compaction_marker::valid_stamp(&request.stamp) {
        return Err(stop("compaction_stamp", StoreError::Invalid));
    }
    let (live_head, source) = persistence
        .read_live_authenticated(context)
        .map_err(|e| stop("compaction_live", e))?;
    let root =
        open_state_root(state_directory, gui_state).map_err(|e| stop("compaction_root", e))?;
    // Headroom: everything on disk during the run (pack + loose v2 + legacy)
    // plus the staged export must fit the policy, or nothing starts.
    let admission =
        RecoveryAdmission::new_admitted(Arc::clone(&root), Arc::clone(&protector), policy)
            .map_err(|e| stop("compaction_admission", e))?;
    let (loose_bytes, legacy_bytes) = {
        let _lease = admission
            .lock_existing_live_pack()
            .map_err(|e| stop("compaction_lease", e))?;
        let loose = crate::streamed_store::SnapshotStore::accounted_state_usage_while_locked(
            Arc::clone(&root),
            Arc::clone(&protector),
            policy,
        )
        .map_err(|e| stop("compaction_inventory", e))?;
        let legacy = crate::recovery_admission::legacy_recovery_usage(&root, policy)
            .map_err(|e| stop("compaction_inventory", e))?;
        (loose.0, legacy.0)
    };
    // Live (no marker yet): the normal read-only Live witness; the open
    // itself never writes the registry, and verify_only forbids any disk write.
    let parts = open_verify_only(
        Arc::clone(&root),
        Arc::clone(&protector),
        policy,
        Arc::clone(persistence),
    )
    .map_err(|e| stop("compaction_open", e))?;
    let accounting = parts.accounting();
    let head = accounting.head();
    if head.to_witness_bytes() != live_head {
        return Err(stop("compaction_head", StoreError::IncompleteEvidence));
    }
    let plan = CompactionPlan::build(accounting, head, &[])
        .map_err(|refusal| stop(refusal.label, refusal.error))?;
    let content = content_digest(plan.carried().iter().map(|row| row.entry()))
        .map_err(|e| stop("compaction_content", e))?;
    let pack_bytes = head
        .length()
        .checked_add(accounting.body_bytes())
        .ok_or_else(|| stop("compaction_headroom", StoreError::Quota))?;
    let mut staged_bytes = 0u64;
    for row in plan.carried() {
        staged_bytes = staged_bytes.saturating_add(match row.entry().value() {
            crate::recovery_pack_entries::EntryValue::InlineProtectedMetadata { sealed } => {
                sealed.len() as u64
            }
            crate::recovery_pack_entries::EntryValue::Blob { extent, .. } => extent.length(),
            _ => 0,
        });
    }
    if pack_bytes
        .checked_add(loose_bytes)
        .and_then(|n| n.checked_add(legacy_bytes))
        .and_then(|n| n.checked_add(staged_bytes))
        .is_none_or(|total| total > policy.max_state_bytes)
    {
        return Err(stop("compaction_headroom", StoreError::Quota));
    }
    // Free disk (both modes): the staged export plus the new pack it becomes,
    // plus 1 GiB margin, must be free on the state volume before anything.
    let free = fs2::available_space(state_directory)
        .map_err(|_| stop("compaction_free_disk", StoreError::Io))?;
    let need = staged_bytes
        .saturating_mul(2)
        .saturating_add(1024 * 1024 * 1024);
    native_note_detail(
        "compaction_precheck",
        Some(format!(
            "free={free} need={need} {}",
            if free >= need { "ok" } else { "refused" }
        )),
    );
    if free < need {
        return Err(stop("compaction_free_disk", StoreError::Quota));
    }
    let parent = state_directory
        .parent()
        .ok_or_else(|| stop("compaction_paths", StoreError::Invalid))?;
    let store_id = head.store_id();
    let retired_name = format!(
        "{}-{}",
        store_id[..4]
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>(),
        request.stamp
    );
    let retired_parent = parent.join(RECOVERY_RETIRED_PARENT);
    if identity_at(&retired_parent)?.is_none() {
        create_new_private(parent, RECOVERY_RETIRED_PARENT)?;
    }
    let retired = create_new_private(&retired_parent, &retired_name)?;
    write_planned(&retired, &retired_name, &request.stamp)?;
    let staging = create_new_private(&retired, STAGING_NAME)?;
    let exported = export_loose_v2(&plan, parts.bodies(), &staging, policy)
        .map_err(|e| stop("compaction_export", e))?;
    // Import-budget predictor inputs (estimate): metadata bytes the import
    // decoders read, plus ~one journal item per row (header + encoded entry).
    let mut import = ImportEstimate {
        metadata_bytes: 0,
        journal_estimate: 64 * 1024,
    };
    for row in plan.carried() {
        use crate::recovery_pack_entries::{BlobPurpose, EntryValue};
        let entry = row.entry();
        import.metadata_bytes = import.metadata_bytes.saturating_add(match entry.value() {
            EntryValue::InlineProtectedMetadata { sealed } => sealed.len() as u64,
            EntryValue::Blob {
                purpose: BlobPurpose::ProtectedMetadata,
                extent,
            } => extent.length(),
            _ => 0,
        });
        let path_bytes = entry.path().metadata_bytes().unwrap_or(4096) as u64;
        import.journal_estimate = import
            .journal_estimate
            .saturating_add(path_bytes.saturating_add(320));
    }
    // Staged dry run (its own lease on the STAGING root, not the real one),
    // then the import-decode dry run over the still-open OLD store.
    let staged = precheck_staged(&staging, &root, &protector, policy, &exported, &import)?;
    dry_run_import_decode(&parts, &root, &protector, policy, &import, &staged)?;
    // Release the old store; nothing touches it again until it is moved.
    drop(parts);
    drop(admission);
    if request.precheck_only {
        // Every pre-begin gate passed; NEVER begin. The staging export stays
        // under its stamped retired directory (never deleted).
        native_note_detail(
            "compaction_precheck",
            Some(format!(
                "mode=precheck carried={} bytes_old={} bytes_new={} ok",
                plan.carried().len(),
                pack_bytes,
                exported.bytes()
            )),
        );
        return Ok(None);
    }
    let bound = paths(state_directory, &retired_name)?;
    let identity = |path: &Path, label| {
        identity_at(path)?.ok_or_else(|| stop(label, StoreError::IncompleteEvidence))
    };
    let mut nonce = [0; 32];
    getrandom::fill(&mut nonce).map_err(|_| stop("compaction_nonce", StoreError::Io))?;
    let provenance = plan.provenance(source);
    let marker = RecoveryCompactionMarker {
        old_head: live_head.to_vec(),
        old_head_digest: head.digest(),
        old_store_id: store_id,
        old_source_commitment: source,
        staged_roster: exported.roster().digest,
        carried_rows_digest: provenance.carried_rows_digest,
        nonce,
        phase: Phase::Exported,
        reverting: false,
        staged_v2_root: identity(&bound.staging_v2, "compaction_staged_identity")?,
        old_v3_dir: identity(&bound.state_v3, "compaction_v3_identity")?,
        old_v2_root: identity(&bound.state_v2, "compaction_v2_identity")?,
        staging_name: STAGING_NAME.to_owned(),
        retired_name,
        policy: policy_tuple(policy),
        stamp: request.stamp.clone(),
        content_digest: content.digest,
        content_rows: content.rows,
        content_counts: content.counts,
    };
    native_note_detail(
        "compaction",
        Some(format!(
            "phase=exported carried={} dropped={} bytes_old={} bytes_new={} \
             dirs={} empty={} files={}",
            plan.carried().len(),
            plan.dropped_rows().len(),
            pack_bytes,
            exported.bytes(),
            content.counts[0],
            content.counts[1],
            content.counts[2]
        )),
    );
    drop(root);
    persistence
        .begin_compaction(context, &live_head, &marker)
        .map_err(|e| stop("compaction_begin", e))?;
    Ok(Some(marker))
}

/// A post-move check refused DETERMINISTICALLY (observe, roster, inventory):
/// the store must not stay stranded. Transient I/O keeps the phase instead.
fn deterministic(error: StoreError) -> bool {
    !matches!(error, StoreError::Io | StoreError::Busy)
}

#[allow(clippy::too_many_arguments)]
fn roll_forward(
    state_directory: &Path,
    gui_state: bool,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence: &dyn WitnessPersistence,
    persistence_for: &dyn Fn(Option<[u8; 32]>) -> Arc<dyn WitnessPersistence>,
    context: &JournalContext,
    mut marker: RecoveryCompactionMarker,
) -> Result<(), CompactionStop> {
    if marker.policy != policy_tuple(policy) {
        return Err(stop("compaction_policy", StoreError::IncompleteEvidence));
    }
    let bound = paths(state_directory, &marker.retired_name)?;
    if marker.staging_name != STAGING_NAME || bound.staging != bound.retired.join(STAGING_NAME) {
        return Err(stop("compaction_paths", StoreError::IncompleteEvidence));
    }
    loop {
        native_note_detail(
            "compaction",
            Some(format!(
                "phase={:?} reverting={}",
                marker.phase, marker.reverting
            )),
        );
        if marker.reverting {
            match marker.phase {
                // Every move undone: abort to the exact original Live state,
                // only after the original verifies at exactly H.
                Phase::Exported => {
                    let proof = verify_pending_original(
                        state_directory,
                        gui_state,
                        Arc::clone(&protector),
                        policy,
                        persistence_for(None),
                    )
                    .map_err(|e| stop("compaction_abort_verify", e))?;
                    persistence
                        .abort_compaction(context, &marker, proof)
                        .map_err(|e| stop("compaction_abort", e))?;
                    return Err(stop("compaction_reverted", StoreError::IncompleteEvidence));
                }
                Phase::MovingOldV3 => move_by_identity(
                    &bound.retired_v3,
                    &bound.state_v3,
                    marker.old_v3_dir,
                    "compaction_unmove_v3",
                )?,
                Phase::MovingOldV2 => move_by_identity(
                    &bound.retired_v2,
                    &bound.state_v2,
                    marker.old_v2_root,
                    "compaction_unmove_v2",
                )?,
                Phase::MovingStaged => move_by_identity(
                    &bound.state_v2,
                    &bound.staging_v2,
                    marker.staged_v2_root,
                    "compaction_unmove_staged",
                )?,
                // No move belongs to ObserveVerified itself.
                Phase::ObserveVerified => {}
            }
            marker = revert(persistence, context, &marker)?;
            continue;
        }
        match marker.phase {
            Phase::Exported => {
                // No move recorded yet. If the registry refuses the first
                // advance (layout mismatch), abort back to the exact Live
                // state, but ONLY after the original verifies at exactly H.
                match persistence.advance_compaction(context, &marker) {
                    Ok(next) => marker = next,
                    Err(error) => {
                        let proof = verify_pending_original(
                            state_directory,
                            gui_state,
                            Arc::clone(&protector),
                            policy,
                            persistence_for(None),
                        )
                        .map_err(|e| stop("compaction_abort_verify", e))?;
                        persistence
                            .abort_compaction(context, &marker, proof)
                            .map_err(|e| stop("compaction_abort", e))?;
                        return Err(stop("compaction_aborted", error));
                    }
                }
            }
            Phase::MovingOldV3 => {
                move_by_identity(
                    &bound.state_v3,
                    &bound.retired_v3,
                    marker.old_v3_dir,
                    "compaction_move_v3",
                )?;
                marker = advance(persistence, context, &marker)?;
            }
            Phase::MovingOldV2 => {
                move_by_identity(
                    &bound.state_v2,
                    &bound.retired_v2,
                    marker.old_v2_root,
                    "compaction_move_v2",
                )?;
                marker = advance(persistence, context, &marker)?;
            }
            Phase::MovingStaged | Phase::ObserveVerified => {
                if marker.phase == Phase::MovingStaged {
                    move_by_identity(
                        &bound.staging_v2,
                        &bound.state_v2,
                        marker.staged_v2_root,
                        "compaction_move_staged",
                    )?;
                }
                match observe_matches(state_directory, gui_state, &protector, policy, &marker) {
                    Ok(()) if marker.phase == Phase::MovingStaged => {
                        marker = advance(persistence, context, &marker)?;
                    }
                    Ok(()) => return Ok(()),
                    // Deterministic refusal after moves: enter reverse mode
                    // (write-ahead), never strand the store in Pending.
                    Err(refused) if deterministic(refused.error) => {
                        marker = revert(persistence, context, &marker)?;
                    }
                    Err(refused) => return Err(refused),
                }
            }
        }
    }
}

fn advance(
    persistence: &dyn WitnessPersistence,
    context: &JournalContext,
    marker: &RecoveryCompactionMarker,
) -> Result<RecoveryCompactionMarker, CompactionStop> {
    persistence
        .advance_compaction(context, marker)
        .map_err(|e| stop("compaction_advance", e))
}

fn revert(
    persistence: &dyn WitnessPersistence,
    context: &JournalContext,
    marker: &RecoveryCompactionMarker,
) -> Result<RecoveryCompactionMarker, CompactionStop> {
    persistence
        .revert_compaction(context, marker)
        .map_err(|e| stop("compaction_revert", e))
}

/// Fresh lease on the staged root's OWN quota.lock (it already exists, so
/// the reservation creates nothing), then the REAL migration observation;
/// its roster must equal the marker's staged roster exactly.
fn observe_matches(
    state_directory: &Path,
    gui_state: bool,
    protector: &Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    marker: &RecoveryCompactionMarker,
) -> Result<(), CompactionStop> {
    let root =
        open_state_root(state_directory, gui_state).map_err(|e| stop("compaction_root", e))?;
    let slot = root.path().join(V2);
    if identity_at(&slot)? != Some(marker.staged_v2_root) {
        return Err(stop("compaction_slot", StoreError::IncompleteEvidence));
    }
    let lock = std::fs::symlink_metadata(slot.join(crate::streamed_store::V2_QUOTA_LOCK))
        .map_err(|_| stop("compaction_slot_lock", StoreError::IncompleteEvidence))?;
    if !lock.is_file() || lock.file_type().is_symlink() || lock.len() != 0 {
        return Err(stop("compaction_slot_lock", StoreError::IncompleteEvidence));
    }
    let admission =
        RecoveryAdmission::new_admitted(Arc::clone(&root), Arc::clone(protector), policy)
            .map_err(|e| stop("compaction_admission", e))?;
    // The SAME compaction-import rule as the creation reservation, through
    // the marker-derived proof (staged root already in the slot).
    let exemption =
        crate::recovery_compaction_marker::CompactionImportExemption::from_moved_marker(marker)
            .ok_or_else(|| stop("compaction_lease", StoreError::IncompleteEvidence))?;
    let lease = admission
        .try_reserve_unscoped_compaction(&exemption)
        .map_err(|e| stop("compaction_lease", e))?;
    let plan = ObservedMigrationPlan::observe(&lease, policy)
        .map_err(|e| stop("compaction_observe", e))?;
    // The exact migration-creation sum the startup migration will charge,
    // under the same lease: a refusal here is deterministic (-> reverse).
    let normal = crate::streamed_store::SnapshotStore::accounted_state_usage_while_locked(
        Arc::clone(&root),
        Arc::clone(protector),
        policy,
    )
    .map_err(|e| stop("compaction_inventory", e))?;
    let inventory =
        crate::streamed_store::SnapshotStore::accounted_frozen_import_usage_while_locked(
            Arc::clone(&root),
            Arc::clone(protector),
            policy,
        )
        .map_err(|e| stop("compaction_inventory", e))?;
    let legacy = crate::recovery_admission::legacy_recovery_usage(&root, policy)
        .map_err(|e| stop("compaction_inventory", e))?;
    drop(lease);
    if plan.source_commitment() != marker.staged_roster
        || identity_at(&slot)? != Some(marker.staged_v2_root)
    {
        return Err(stop("compaction_roster", StoreError::IncompleteEvidence));
    }
    migration_sum_check(inventory, normal.0, legacy, &plan, policy)
        .map_err(|e| stop("compaction_migration_sum", e))?;
    Ok(())
}

/// S5c-2 + S7 completion, after the normal open returned a Live store and
/// still before attach returns (no runtime has written anything yet). Runs
/// only while this store's `compacted_from` request is unconfirmed (no
/// `.done` file). Content must equal the summary exactly; on mismatch the
/// startup refuses (`compaction_content_mismatch`) and everything is kept.
pub fn finish_after_live(
    handle: &crate::PackedRecoveryHandle,
    state_directory: &Path,
    gui_state: bool,
    persistence_for: &dyn Fn(Option<[u8; 32]>) -> Arc<dyn WitnessPersistence>,
) -> Result<(), CompactionStop> {
    if !COMPACTION_ENABLED {
        return Ok(());
    }
    // The owner is INSTALLED here, so `open_state_root` (which refuses a
    // second open of an installed root as Busy) must not be used: take the
    // exact context from the installed owner itself.
    let _ = gui_state;
    let context = handle
        .journal_context()
        .map_err(|e| stop("compaction_context", e))?;
    let Some(summary) = persistence_for(None)
        .read_compacted_from(&context)
        .map_err(|e| stop("compaction_summary_read", e))?
    else {
        return Ok(());
    };
    let request = request_path(state_directory)
        .ok_or_else(|| stop("compaction_request_path", StoreError::Invalid))?;
    let done = request.with_file_name(format!("compaction-request-{}.done.json", summary.stamp));
    if std::fs::symlink_metadata(&done).is_ok() {
        return Ok(());
    }
    let content = handle
        .compaction_content_digest()
        .map_err(|e| stop("compaction_content", e))?;
    native_note_detail(
        "compaction_content",
        Some(format!(
            "pre_dirs={} pre_empty={} pre_files={} post_dirs={} post_empty={} post_files={}",
            summary.content_counts[0],
            summary.content_counts[1],
            summary.content_counts[2],
            content.counts[0],
            content.counts[1],
            content.counts[2]
        )),
    );
    if content.digest != summary.content_digest
        || content.rows != summary.content_rows
        || content.counts != summary.content_counts
    {
        note_request(&summary.stamp, "refused:compaction_content_mismatch");
        return Err(stop(
            "compaction_content_mismatch",
            StoreError::CorruptEvidence,
        ));
    }
    // The imported loose tree must leave the charged root before any runtime
    // mints (else ~all rows are charged twice). Identity-bound, resumable.
    relocate_imported_tree(state_directory, &summary)?;
    // Confirm: rename the request (never delete) only when it names THIS
    // stamp; an absent request is fine. The confirmation is the done file.
    match read_request(state_directory) {
        Ok(Some(found)) if found.stamp == summary.stamp => {
            std::fs::rename(&request, &done)
                .map_err(|_| stop("compaction_request_done", StoreError::Io))?;
        }
        // No (or another) request file: record the confirmation as a new
        // done file (create-only; absence was checked above).
        Ok(_) | Err(_) => {
            std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&done)
                .and_then(|mut file| {
                    use std::io::Write;
                    file.write_all(b"{}")?;
                    file.sync_all()
                })
                .map_err(|_| stop("compaction_request_done", StoreError::Io))?;
        }
    }
    note_request(&summary.stamp, "done");
    Ok(())
}

const RELOCATE_SIDECAR: &str = "RELOCATE.json";
const IMPORTED_NAME: &str = "v2-imported";

/// One child of the imported loose v2 root, bound by native identity.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct RelocateChild {
    name: String,
    directory: bool,
    identity: RecoveryCompactionIdentity,
}

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct RelocatePlan {
    stamp: String,
    /// The loose v2 root that stays in place (keeps its quota.lock).
    root: RecoveryCompactionIdentity,
    children: Vec<RelocateChild>,
}

fn private_dir(path: &Path) -> Result<PrivateDirectory, CompactionStop> {
    let parent = path
        .parent()
        .ok_or_else(|| stop("compaction_relocate_path", StoreError::Invalid))?;
    let name = path
        .file_name()
        .ok_or_else(|| stop("compaction_relocate_path", StoreError::Invalid))?;
    let pinned = PinnedDirectory::open(parent)
        .map_err(|_| stop("compaction_relocate_open", StoreError::Io))?;
    PrivateDirectory::open_under(&pinned, name)
        .map_err(|_| stop("compaction_relocate_open", StoreError::Io))
}

/// Identity of `parent/name` (directory or regular private file), None when
/// absent. Reparse points and unexpected types refuse.
fn child_identity(
    parent: &Path,
    name: &str,
    directory: bool,
) -> Result<Option<RecoveryCompactionIdentity>, CompactionStop> {
    let path = parent.join(name);
    if directory {
        return identity_at(&path);
    }
    match std::fs::symlink_metadata(&path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(stop("compaction_relocate_probe", StoreError::Io)),
        Ok(metadata) if !metadata.is_file() || metadata.file_type().is_symlink() => Err(stop(
            "compaction_relocate_probe",
            StoreError::IncompleteEvidence,
        )),
        Ok(_) => {
            let (_, id) = private_dir(parent)?
                .open_regular_file(OsStr::new(name))
                .map_err(|_| stop("compaction_relocate_probe", StoreError::Io))?;
            Ok(Some((id.volume_serial, id.file_index)))
        }
    }
}

/// Move EVERY child of the imported loose v2 root except `quota.lock` into
/// `<retired>/v2-imported/`, keeping the root itself (and its lock file) in
/// place, so every later admission still finds the existing root + empty
/// lock (the accepted fresh shape). Write-ahead: the complete child list
/// with identities is recorded in `<retired>/RELOCATE.json` BEFORE the first
/// move; a restart finishes it by identity (moved = at destination with the
/// recorded identity and absent at source). Anything else refuses. The
/// retired directory itself is bound by the old v3 identity it holds.
fn relocate_imported_tree(
    state_directory: &Path,
    summary: &crate::recovery_compaction_marker::RecoveryCompactionSummary,
) -> Result<(), CompactionStop> {
    let retired_name = format!(
        "{}-{}",
        summary.old_store_id[..4]
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>(),
        summary.stamp
    );
    let bound = paths(state_directory, &retired_name)?;
    if identity_at(&bound.retired_v3)? != Some(summary.old_v3_dir) {
        return Err(stop(
            "compaction_relocate_retired",
            StoreError::IncompleteEvidence,
        ));
    }
    let root_id = identity_at(&bound.state_v2)?
        .ok_or_else(|| stop("compaction_relocate_root", StoreError::IncompleteEvidence))?;
    let destination = bound.retired.join(IMPORTED_NAME);
    let sidecar = bound.retired.join(RELOCATE_SIDECAR);
    let plan = match std::fs::symlink_metadata(&sidecar) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            let mut children = Vec::new();
            let mut names = Vec::new();
            for item in std::fs::read_dir(&bound.state_v2)
                .map_err(|_| stop("compaction_relocate_list", StoreError::Io))?
            {
                let item = item.map_err(|_| stop("compaction_relocate_list", StoreError::Io))?;
                let name = item
                    .file_name()
                    .into_string()
                    .map_err(|_| stop("compaction_relocate_list", StoreError::CorruptEvidence))?;
                names.push(name);
            }
            names.sort();
            for name in names {
                if name == crate::streamed_store::V2_QUOTA_LOCK {
                    continue;
                }
                let metadata = std::fs::symlink_metadata(bound.state_v2.join(&name))
                    .map_err(|_| stop("compaction_relocate_list", StoreError::Io))?;
                let directory = metadata.is_dir();
                let identity =
                    child_identity(&bound.state_v2, &name, directory)?.ok_or_else(|| {
                        stop("compaction_relocate_list", StoreError::IncompleteEvidence)
                    })?;
                children.push(RelocateChild {
                    name,
                    directory,
                    identity,
                });
            }
            let plan = RelocatePlan {
                stamp: summary.stamp.clone(),
                root: root_id,
                children,
            };
            // Destination FIRST (a crash before the sidecar leaves only an
            // empty destination, accepted on retry); then the sidecar.
            match identity_at(&destination)? {
                None => {
                    create_new_private(&bound.retired, IMPORTED_NAME)?;
                }
                Some(_) => {
                    let empty = std::fs::read_dir(&destination)
                        .map_err(|_| stop("compaction_relocate_dest", StoreError::Io))?
                        .next()
                        .is_none();
                    if !empty {
                        return Err(stop(
                            "compaction_relocate_dest",
                            StoreError::IncompleteEvidence,
                        ));
                    }
                }
            }
            write_sidecar_atomically(&bound.retired, &plan)?;
            plan
        }
        Err(_) => return Err(stop("compaction_relocate_sidecar", StoreError::Io)),
        Ok(_) => {
            let bytes = std::fs::read(&sidecar)
                .map_err(|_| stop("compaction_relocate_sidecar", StoreError::Io))?;
            let plan = serde_json::from_slice::<RelocatePlan>(&bytes)
                .map_err(|_| stop("compaction_relocate_sidecar", StoreError::CorruptEvidence))?;
            // Sidecar written but destination missing: recreate it ONLY if
            // no child has moved yet (every child still at its source).
            if identity_at(&destination)?.is_none() {
                for child in &plan.children {
                    if child_identity(&bound.state_v2, &child.name, child.directory)?
                        != Some(child.identity)
                    {
                        return Err(stop(
                            "compaction_relocate_dest",
                            StoreError::IncompleteEvidence,
                        ));
                    }
                }
                create_new_private(&bound.retired, IMPORTED_NAME)?;
            }
            plan
        }
    };
    if plan.stamp != summary.stamp
        || plan.root != root_id
        || identity_at(&destination)?.is_none()
        || plan.children.iter().any(|child| {
            child.name.is_empty()
                || child.name == crate::streamed_store::V2_QUOTA_LOCK
                || child.name.contains(['/', '\\', ':'])
                || child.name == "."
                || child.name == ".."
        })
    {
        return Err(stop(
            "compaction_relocate_plan",
            StoreError::IncompleteEvidence,
        ));
    }
    let mut moved = 0usize;
    for child in &plan.children {
        let source = child_identity(&bound.state_v2, &child.name, child.directory)?;
        let target = child_identity(&destination, &child.name, child.directory)?;
        match (source, target) {
            (None, Some(id)) if id == child.identity => continue,
            (Some(id), None) if id == child.identity => {}
            _ => {
                return Err(stop(
                    "compaction_relocate_move",
                    StoreError::IncompleteEvidence,
                ));
            }
        }
        std::fs::rename(
            bound.state_v2.join(&child.name),
            destination.join(&child.name),
        )
        .map_err(|_| stop("compaction_relocate_move", StoreError::Io))?;
        match (
            child_identity(&bound.state_v2, &child.name, child.directory)?,
            child_identity(&destination, &child.name, child.directory)?,
        ) {
            (None, Some(id)) if id == child.identity => moved += 1,
            _ => {
                return Err(stop(
                    "compaction_relocate_move",
                    StoreError::IncompleteEvidence,
                ));
            }
        }
    }
    // The charged root now holds exactly its empty quota.lock.
    let remaining = std::fs::read_dir(&bound.state_v2)
        .map_err(|_| stop("compaction_relocate_verify", StoreError::Io))?
        .map(|item| item.map(|item| item.file_name()))
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| stop("compaction_relocate_verify", StoreError::Io))?;
    let lock = std::fs::symlink_metadata(bound.state_v2.join(crate::streamed_store::V2_QUOTA_LOCK))
        .map_err(|_| stop("compaction_relocate_verify", StoreError::IncompleteEvidence))?;
    if remaining.len() != 1
        || remaining[0] != OsStr::new(crate::streamed_store::V2_QUOTA_LOCK)
        || !lock.is_file()
        || lock.len() != 0
        || identity_at(&bound.state_v2)? != Some(root_id)
    {
        return Err(stop(
            "compaction_relocate_verify",
            StoreError::IncompleteEvidence,
        ));
    }
    native_note_detail(
        "compaction_relocate",
        Some(format!(
            "children={} moved_now={moved} ok",
            plan.children.len()
        )),
    );
    Ok(())
}

/// `RELOCATE.json` is never torn: written to a NEW uniquely named temp file
/// (a leftover temp from a crash is ignored, i.e. treated as absent, and
/// kept), synced, then renamed into place (create-only: the sidecar must not
/// exist), then the directory is re-verified. NTFS journals the rename's
/// metadata; Windows offers no portable directory fsync here (the same rule
/// the edit journal's `sync_directory` applies).
fn write_sidecar_atomically(retired: &Path, plan: &RelocatePlan) -> Result<(), CompactionStop> {
    let bytes = serde_json::to_vec(plan)
        .map_err(|_| stop("compaction_relocate_sidecar", StoreError::Invalid))?;
    let mut nonce = [0u8; 8];
    getrandom::fill(&mut nonce).map_err(|_| stop("compaction_relocate_sidecar", StoreError::Io))?;
    let temp_name = format!(
        "{RELOCATE_SIDECAR}.tmp-{}",
        nonce.iter().map(|b| format!("{b:02x}")).collect::<String>()
    );
    let directory = private_dir(retired)?;
    let (mut file, _) = directory
        .create_new_file(OsStr::new(&temp_name))
        .map_err(|_| stop("compaction_relocate_sidecar", StoreError::Io))?;
    use std::io::Write;
    file.write_all(&bytes)
        .and_then(|()| file.sync_all())
        .map_err(|_| stop("compaction_relocate_sidecar", StoreError::Io))?;
    drop(file);
    let target = retired.join(RELOCATE_SIDECAR);
    if std::fs::symlink_metadata(&target).is_ok() {
        return Err(stop(
            "compaction_relocate_sidecar",
            StoreError::IncompleteEvidence,
        ));
    }
    std::fs::rename(retired.join(&temp_name), &target)
        .map_err(|_| stop("compaction_relocate_sidecar", StoreError::Io))?;
    directory
        .verify_path()
        .map_err(|_| stop("compaction_relocate_sidecar", StoreError::Io))?;
    let written =
        std::fs::read(&target).map_err(|_| stop("compaction_relocate_sidecar", StoreError::Io))?;
    if written != bytes {
        return Err(stop(
            "compaction_relocate_sidecar",
            StoreError::CorruptEvidence,
        ));
    }
    Ok(())
}
