//! Broker-selected SQLite recovery. Preliminary side copies are never routed
//! here, and opening a selected store cannot create recovery evidence.

use super::sqlite_recovery_directory;
use super::sqlite_recovery_namespace::{RecoveryNamespace, SQLITE_RECOVERY_HEAD_BYTES, import};
use super::{Directory, PinnedRead, StoreError, StorePolicy, io_error};
use crate::recovery_compaction_export::SqliteImportPlan;
use crate::recovery_journal::JournalContext;
use crate::recovery_pack_runtime::open_state_root;
use crate::recovery_state::RecoveryStateRoot;
use crate::{DpapiEditRecordProtector, EditRecordProtector, RecoveryJournalWitnessPersistence};
use raiun_control_windows::{
    DpapiSessionStore, PinnedDirectory, PinnedFileIdentity, PrivateDirectory,
};
use sha2::{Digest, Sha256};
use std::ffi::OsStr;
use std::sync::{Arc, OnceLock};

const SELECTION_MAGIC: &[u8; 8] = b"RSQLACT1";
const PACK_HEAD_BYTES: usize = 84;
const SELECTION_BYTES: usize = 8 + PACK_HEAD_BYTES + SQLITE_RECOVERY_HEAD_BYTES;
const LAST_PREACTIVATION_GENERATION: u64 = 2;

static INSTALLED: OnceLock<SqliteRecoveryHandle> = OnceLock::new();

// Selection still requires the broker-exclusive, independently verified import.
// An installed binary alone cannot activate or replace an account's existing store.
pub const SQLITE_RECOVERY_RUNTIME_READY: bool = true;

/// Immutable authority to route to this imported store. The broker persists
/// the same bytes independently and retains their commitment in its registry.
pub struct SqliteRecoverySelection {
    original: [u8; PACK_HEAD_BYTES],
    baseline: [u8; SQLITE_RECOVERY_HEAD_BYTES],
}

/// The active routed store's existing native quota lease for a metadata scan.
pub(crate) struct SqliteRecoveryInspection<'a> {
    quota: &'a dyn PinnedRead,
}

impl SqliteRecoveryInspection<'_> {
    pub(in crate::streamed_store) fn quota(&self) -> &dyn PinnedRead {
        self.quota
    }
}

impl SqliteRecoverySelection {
    pub fn decode(bytes: &[u8]) -> Result<Self, StoreError> {
        if bytes.len() != SELECTION_BYTES || &bytes[..8] != SELECTION_MAGIC {
            return Err(StoreError::CorruptEvidence);
        }
        let original = bytes[8..8 + PACK_HEAD_BYTES]
            .try_into()
            .map_err(|_| StoreError::CorruptEvidence)?;
        let baseline = bytes[8 + PACK_HEAD_BYTES..]
            .try_into()
            .map_err(|_| StoreError::CorruptEvidence)?;
        let selection = Self { original, baseline };
        if &selection.original[..8] != b"RJ3HEAD\0"
            || &selection.baseline[..8] != b"RAIUSQL1"
            || selection.baseline[8..24] == [0; 16]
            || selection.baseline[32..] == [0; 32]
            // Exactly two transactions precede selection: fresh schema, then
            // one verified import including liability/provenance reconciliation.
            || generation(&selection.baseline) != LAST_PREACTIVATION_GENERATION
        {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(selection)
    }

    pub fn bytes(&self) -> [u8; SELECTION_BYTES] {
        let mut bytes = [0; SELECTION_BYTES];
        bytes[..8].copy_from_slice(SELECTION_MAGIC);
        bytes[8..8 + PACK_HEAD_BYTES].copy_from_slice(&self.original);
        bytes[8 + PACK_HEAD_BYTES..].copy_from_slice(&self.baseline);
        bytes
    }

    pub fn commitment(&self) -> [u8; 32] {
        Sha256::digest(self.bytes()).into()
    }

    pub fn original_head(&self) -> &[u8] {
        &self.original
    }
}

/// Retain both exact native owners until selection has been published by the
/// broker. This preparation step grants no live routing.
pub struct VerifiedSqliteRecoverySelection {
    selection: SqliteRecoverySelection,
    plan: SqliteImportPlan,
    namespace: Arc<RecoveryNamespace>,
}

impl VerifiedSqliteRecoverySelection {
    pub fn selection(&self) -> Result<&SqliteRecoverySelection, StoreError> {
        self.plan.verify_source()?;
        if self.namespace.current_head()? != self.selection.baseline {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(&self.selection)
    }
}

/// Reprove the existing side copy against the intact, witnessed packed source.
/// The one-shot broker caller retains its existing lifetime lock.
pub fn prepare_sqlite_recovery_activation(
    storage: &DpapiSessionStore,
    protector: Arc<DpapiEditRecordProtector>,
    policy: StorePolicy,
    persistence: Arc<dyn RecoveryJournalWitnessPersistence>,
) -> Result<VerifiedSqliteRecoverySelection, StoreError> {
    if !SQLITE_RECOVERY_RUNTIME_READY {
        return Err(StoreError::IncompleteEvidence);
    }
    if storage.local_edit_state_directory() != protector.local_state_directory() {
        return Err(StoreError::IncompleteEvidence);
    }
    let source = open_state_root(storage.local_edit_state_directory(), true)?;
    let protector: Arc<dyn EditRecordProtector> = protector;
    let plan = crate::recovery_compaction_export::plan_sqlite_import(
        Arc::clone(&source),
        Arc::clone(&protector),
        policy,
        persistence,
    )?;
    let namespace = import::open_verified_side_import(&source, &plan, storage, protector, policy)?;
    let selection = SqliteRecoverySelection {
        original: plan.source_head(),
        baseline: namespace.current_head()?,
    };
    SqliteRecoverySelection::decode(&selection.bytes())?;
    namespace.verify_activated_provenance(&selection.original)?;
    Ok(VerifiedSqliteRecoverySelection {
        selection,
        plan,
        namespace,
    })
}

/// Initialize routing for a previously selected store. Any failure refuses
/// startup before the broker starts account or file-save workers.
pub fn open_selected_sqlite_recovery(
    storage: &DpapiSessionStore,
    protector: Arc<DpapiEditRecordProtector>,
    policy: StorePolicy,
    selection: &SqliteRecoverySelection,
    persistence: Arc<dyn RecoveryJournalWitnessPersistence>,
) -> Result<(), StoreError> {
    if !SQLITE_RECOVERY_RUNTIME_READY {
        return Err(StoreError::IncompleteEvidence);
    }
    if storage.local_edit_state_directory() != protector.local_state_directory() {
        return Err(StoreError::IncompleteEvidence);
    }
    let source = open_state_root(storage.local_edit_state_directory(), true)?;
    if INSTALLED.get().is_some() {
        return Err(StoreError::Busy);
    }
    let original = source.identity();
    let context = JournalContext::from_original_state_identity(original)?;
    if persistence.read_live_authenticated(&context)?.0 != selection.original {
        return Err(StoreError::IncompleteEvidence);
    }
    let context = RecoveryNamespace::import_context_for(context);
    let parent = PinnedDirectory::open(source.path().parent().ok_or(StoreError::Invalid)?)
        .map_err(io_error)?;
    let name = import::side_name(original);
    let name = OsStr::new(&name);
    let directory = PrivateDirectory::open_under(&parent, name).map_err(io_error)?;
    let pinned = Arc::new(PrivateDirectory::open_under(&parent, name).map_err(io_error)?);
    let witness = Arc::new(
        storage
            .open_sqlite_recovery_checkpoint(original, context)
            .map_err(io_error)?,
    );
    let protector: Arc<dyn EditRecordProtector> = protector;
    let namespace = RecoveryNamespace::open_existing(
        directory,
        pinned,
        policy,
        Arc::clone(&protector),
        context,
        witness,
    )?;
    let current = namespace.current_head()?;
    if current[8..24] != selection.baseline[8..24]
        || generation(&current) < generation(&selection.baseline)
        || generation(&current) == generation(&selection.baseline) && current != selection.baseline
    {
        return Err(StoreError::IncompleteEvidence);
    }
    namespace.verify_activated_provenance(&selection.original)?;
    source.verify_path().map_err(io_error)?;
    namespace.require_external_admission(source.identity())?;
    INSTALLED
        .set(SqliteRecoveryHandle { namespace, source })
        .map_err(|_| StoreError::Busy)
}

/// Before reverting to the packed route, prove that the independent SQLite
/// witness is absent or still belongs to an inert precheck. This never opens
/// SQLite or reconciles an uncertain witness.
pub fn verify_unselected_sqlite_recovery(storage: &DpapiSessionStore) -> Result<(), StoreError> {
    let source =
        RecoveryStateRoot::existing_gui(storage.local_edit_state_directory()).map_err(io_error)?;
    let original = source.identity();
    if storage
        .sqlite_recovery_checkpoint_absent(original)
        .map_err(io_error)?
    {
        return source.verify_path().map_err(io_error);
    }
    let context = RecoveryNamespace::import_context_for(
        JournalContext::from_original_state_identity(original)?,
    );
    let witness = storage
        .open_sqlite_recovery_checkpoint(original, context)
        .map_err(io_error)?;
    witness
        .require_preactivation_head(&context, LAST_PREACTIVATION_GENERATION)
        .map_err(io_error)?;
    source.verify_path().map_err(io_error)
}

fn generation(head: &[u8; SQLITE_RECOVERY_HEAD_BYTES]) -> u64 {
    u64::from_le_bytes(head[24..32].try_into().expect("checkpoint generation"))
}

#[derive(Clone)]
pub struct SqliteRecoveryHandle {
    namespace: Arc<RecoveryNamespace>,
    source: Arc<RecoveryStateRoot>,
}

impl SqliteRecoveryHandle {
    pub(in crate::streamed_store) fn namespace(&self) -> &Arc<RecoveryNamespace> {
        &self.namespace
    }

    pub(in crate::streamed_store) fn root(&self) -> Result<Arc<dyn Directory>, StoreError> {
        // active_root verifies this exact source before opening the namespace.
        sqlite_recovery_directory::active_root(
            Arc::clone(&self.namespace),
            Arc::clone(&self.source),
        )
    }

    pub(crate) fn source(&self) -> &Arc<RecoveryStateRoot> {
        &self.source
    }

    pub(crate) fn inspect<T>(
        &self,
        source: &RecoveryStateRoot,
        read: impl FnOnce(&SqliteRecoveryInspection<'_>) -> T,
    ) -> Result<T, StoreError> {
        source.verify_path().map_err(io_error)?;
        if source.identity() != self.source.identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        let root = self.root()?;
        let mut quota = root.open_quota_lock_for_inspection()?;
        if quota.len()? != 0 {
            return Err(StoreError::CorruptEvidence);
        }
        quota.lock_exclusive()?;
        quota.verify()?;
        root.verify()?;
        let head = self.namespace.current_head()?;
        let result = read(&SqliteRecoveryInspection { quota: &*quota });
        quota.verify()?;
        root.verify()?;
        source.verify_path().map_err(io_error)?;
        if self.namespace.current_head()? != head {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(result)
    }

    pub(crate) fn admission_usage(&self) -> Result<(u64, usize), StoreError> {
        self.source.verify_path().map_err(io_error)?;
        self.namespace.usage()
    }

    pub fn diagnostics(&self) -> Vec<String> {
        let mut notes = self.namespace.diagnostics();
        notes.push(format!(
            "sqlite_retired_receipts={} retire_stopped={}",
            RETIRED_RECEIPTS.load(std::sync::atomic::Ordering::Relaxed),
            RETIREMENT_STOPPED.load(std::sync::atomic::Ordering::Relaxed),
        ));
        notes
    }

    /// Best-effort, bounded idle retirement of finished fresh-create uploads
    /// (see `RecoveryNamespace::retire_terminal_receipts`). Takes the original
    /// global quota like every writer; a busy lock skips this tick. Any other
    /// refusal stops retirement for the session and leaves a note. Returns
    /// the receipts retired.
    pub fn retire_finished_slice(&self) -> usize {
        use std::sync::atomic::Ordering;
        if !SQLITE_RETIREMENT_ENABLED || RETIREMENT_STOPPED.load(Ordering::Acquire) {
            return 0;
        }
        let attempt = (|| -> Result<usize, StoreError> {
            let root = self.root()?;
            let mut quota = root.open_quota_lock()?;
            quota.lock_exclusive()?;
            quota.verify()?;
            let retired = self
                .namespace
                .retire_terminal_receipts(self.source.identity(), RETIREMENT_BATCH)?;
            quota.verify()?;
            Ok(retired)
        })();
        match attempt {
            Ok(retired) => {
                RETIRED_RECEIPTS.fetch_add(retired as u64, Ordering::Relaxed);
                retired
            }
            Err(StoreError::Busy) => 0,
            Err(error) => {
                RETIREMENT_STOPPED.store(true, Ordering::Release);
                crate::recovery_pack_runtime::native_note_detail(
                    "sqlite_retire_refused",
                    Some(format!("{error:?}")),
                );
                0
            }
        }
    }

    pub fn shutdown(&self) {
        self.namespace.shutdown();
    }
}

/// Idle retirement of finished uploads; false disables it entirely.
const SQLITE_RETIREMENT_ENABLED: bool = true;
/// Receipts per idle batch (about 12 rows and one body each).
const RETIREMENT_BATCH: usize = 32;
static RETIRED_RECEIPTS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static RETIREMENT_STOPPED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

pub(crate) fn installed_for(identity: PinnedFileIdentity) -> Option<SqliteRecoveryHandle> {
    INSTALLED
        .get()
        .filter(|owner| owner.source.identity() == identity)
        .cloned()
}

pub fn installed_sqlite_recovery() -> Option<SqliteRecoveryHandle> {
    INSTALLED.get().cloned()
}
