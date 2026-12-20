//! Inert SQLite implementation of the recovery directory's logical namespace.
//! The independent checkpoint commits to the authority-row roster. Payloads
//! are verified on use. Proofs rely on the native ownership and VFS boundary.

use super::sqlite_recovery_body as body;
use super::{EditRecordProtector, META_LIMIT, NewMember, StoreError, StorePolicy, io_error};
use crate::recovery_checkpoint_timing::{measure_sqlite, measure_sqlite_roster};
use hmac::{Hmac, Mac};
use raiun_control_windows::{OwnedExclusiveLedgerFile, PinnedFileIdentity, PrivateDirectory};
use raiun_sqlite_windows::RegisteredRollbackDb;
use rusqlite::{
    Connection, ErrorCode, OptionalExtension, Transaction, TransactionBehavior, params,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;
use std::ffi::OsStr;
use std::sync::{Arc, Mutex, TryLockError, Weak};
use zeroize::Zeroizing;

#[path = "sqlite_recovery_history.rs"]
mod history;
#[path = "sqlite_recovery_import.rs"]
pub(crate) mod import;
#[path = "sqlite_recovery_open_memo.rs"]
mod open_memo;
#[path = "sqlite_recovery_quota.rs"]
mod quota;
#[path = "sqlite_recovery_roster.rs"]
mod roster;
#[path = "sqlite_recovery_settlement.rs"]
mod settlement;

pub(super) type Token = [u8; 32];
pub const SQLITE_RECOVERY_HEAD_BYTES: usize = 64;
type Head = [u8; SQLITE_RECOVERY_HEAD_BYTES];

/// Independent persistence for the SQLite recovery head. Each implementation
/// owns the scope binding, durability and exact authenticated readback.
pub trait SqliteRecoveryWitness: Send + Sync {
    /// Load existing evidence. Missing, invalid or uncertain evidence is an error.
    fn load_existing(
        &self,
        context: &[u8; 32],
    ) -> Result<[u8; SQLITE_RECOVERY_HEAD_BYTES], StoreError>;

    /// A missing expected value permits only creation for a fresh generation-one
    /// store. An existing value must match exactly before any replacement.
    /// Success means the returned next head was independently read back.
    fn compare_exchange_and_readback(
        &self,
        context: &[u8; 32],
        expected: Option<&[u8; SQLITE_RECOVERY_HEAD_BYTES]>,
        next: &[u8; SQLITE_RECOVERY_HEAD_BYTES],
    ) -> Result<[u8; SQLITE_RECOVERY_HEAD_BYTES], StoreError>;
}

/// Fixed recovery statements. Values are always bound, never formatted.
const STATEMENT_CACHE: usize = 128;

/// One-shot forms of `prepare_cached` with identical results and errors.
pub(super) trait CachedStatements {
    fn cached_row<T>(
        &self,
        sql: &str,
        params: impl rusqlite::Params,
        read: impl FnOnce(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
    ) -> rusqlite::Result<T>;
    fn cached_execute(&self, sql: &str, params: impl rusqlite::Params) -> rusqlite::Result<usize>;
}

impl CachedStatements for Connection {
    fn cached_row<T>(
        &self,
        sql: &str,
        params: impl rusqlite::Params,
        read: impl FnOnce(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
    ) -> rusqlite::Result<T> {
        self.prepare_cached(sql)?.query_row(params, read)
    }

    fn cached_execute(&self, sql: &str, params: impl rusqlite::Params) -> rusqlite::Result<usize> {
        self.prepare_cached(sql)?.execute(params)
    }
}

const APPLICATION_ID: u32 = 0x5241_4955;
const VERSION: u32 = 6;
const DOMAIN: &[u8] = b"raiun/recovery-sqlite/namespace/v1\0";
const HEAD_MAGIC: &[u8; 8] = b"RAIUSQL1";
const MAX_DESCRIPTOR: usize = 4096;
const OWNER_NAME: &str = "recovery-owner.lock";

const SCHEMA: &str = "
    CREATE TABLE recovery_header (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        sealed BLOB NOT NULL CHECK (length(sealed) BETWEEN 1 AND 4096)
    ) STRICT;
    CREATE TABLE recovery_checkpoint (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        sealed BLOB NOT NULL CHECK (length(sealed) BETWEEN 1 AND 4096)
    ) STRICT;
    CREATE TABLE recovery_entries (
        token BLOB PRIMARY KEY CHECK (length(token) = 32),
        parent BLOB NOT NULL CHECK (length(parent) = 32),
        record_token BLOB CHECK (record_token IS NULL OR length(record_token) = 32),
        object_id BLOB NOT NULL CHECK (length(object_id) = 32),
        kind INTEGER NOT NULL CHECK (kind BETWEEN 0 AND 6),
        byte_len INTEGER NOT NULL CHECK (byte_len >= 0),
        sealed_digest BLOB NOT NULL CHECK (length(sealed_digest) = 32),
        sealed BLOB NOT NULL CHECK (length(sealed) BETWEEN 1 AND 4096),
        metadata BLOB,
        CHECK ((kind = 2 AND metadata IS NOT NULL AND length(metadata) = byte_len)
                OR (kind != 2 AND metadata IS NULL)),
        CHECK ((kind IN (2, 4, 5) AND byte_len > 0)
                OR (kind IN (0, 1, 3, 6) AND byte_len = 0))
    ) STRICT, WITHOUT ROWID;
    CREATE INDEX recovery_entries_children ON recovery_entries(parent, record_token);
    CREATE UNIQUE INDEX recovery_entries_objects ON recovery_entries(object_id) WHERE kind != 6;
";

const ENTRY_COLUMNS: &str = "token, parent, record_token, object_id, kind, byte_len,
    CASE WHEN length(sealed) BETWEEN 1 AND 4096 THEN sealed END, sealed_digest";
const MAX_ENTRY_NAME: usize = 255;
const FILE_JOIN_LISTING_BYTES: usize = 4 * 1024 * 1024;

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub(super) enum EntryKind {
    Directory = 0,
    Lock = 1,
    Metadata = 2,
    Writing = 3,
    Stage = 4,
    Body = 5,
    Tombstone = 6,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Descriptor {
    name: String,
    object: Token,
    kind: EntryKind,
    len: u64,
    digest: Token,
}

#[derive(Clone, Copy, Eq, PartialEq)]
struct DescriptorSelector {
    key: Token,
    parent: Token,
    record: Option<Token>,
    object: Token,
    kind: i64,
    len: u64,
    sealed_digest: Token,
}

/// Non-authoritative per-row FileJoin validation memo. A complete walk rebuilds
/// it from the current SQL cursor at a verified head. Later calls recheck only
/// the keys committed since then (the same touched-key sets that refresh the
/// authority roster and the history refold), take the selected records
/// through the (parent, record) index and require them to agree with the
/// memo, and fall back to a complete walk periodically and whenever the
/// touched set is unknown.
/// A hit replaces exact ciphertext/name
/// retention with a domain-separated SHA-256 commitment to the selector and
/// freshly hashed actual ciphertext. This uses the same collision-resistance
/// model as the existing roster; it is not byte-for-byte representation equality.
/// A miss runs the original DPAPI/binding/visible-name grammar checks.
///
/// The memo is bounded by the 4 MiB ceiling. No unrelated plaintext names or
/// ciphertext copies are retained.
struct FileJoinListing {
    parent: Token,
    limit: usize,
    entries: Vec<ListedDescriptor>,
    /// Head of the view the caller is about to scan, and the keys committed
    /// since `validated` when they are completely known.
    observed: Option<(Head, Option<BTreeSet<Token>>)>,
    /// Head at which `entries` were last complete for `parent`.
    validated: Option<Head>,
    incremental_calls: u32,
    /// A complete walk could not remember every row; it is not a baseline.
    overflowed: bool,
}

/// More touched keys than this between two calls force a complete walk.
const FILE_JOIN_TOUCHED_LIMIT: usize = 8192;
/// Bound how long an unrelated unchanged descriptor can go without its
/// ciphertext being rehashed by a complete walk. The recovery database is
/// held under SQLite's exclusive locking mode, so no other connection can
/// change rows between walks; each selected row is still re-read every call.
const FILE_JOIN_FULL_WALK_EVERY: u32 = 512;

// Byte arrays only: alignment 1, 82 bytes, so the 40,000-entry policy ceiling
// stays inside the 4 MiB memo allowance.
struct ListedDescriptor {
    key: Token,
    fingerprint: Token,
    record_tag: [u8; 16],
    visible: bool,
    seen: bool,
}

fn file_join_record_tag(record: Option<Token>) -> [u8; 16] {
    let mut tag = [0; 16];
    if let Some(record) = record {
        tag.copy_from_slice(&record[..16]);
    }
    tag
}

impl FileJoinListing {
    fn new(parent: Token, max_entries: usize) -> Option<Self> {
        // Leave bounded space for four selected name lists (at most 128
        // events, intent and dispatch lock each) and one descriptor decode.
        // Larger/injected policies retain the original full-name fallback.
        const TRANSIENT_BYTES: usize = 96 * 1024;
        if max_entries > raiun_core::windows_recovery_policy::MAX_STATE_ENTRIES_LIMIT {
            return None;
        }
        let allowance = FILE_JOIN_LISTING_BYTES.checked_sub(TRANSIENT_BYTES)?;
        let required = max_entries
            .checked_mul(std::mem::size_of::<ListedDescriptor>())?
            .checked_add(std::mem::size_of::<Self>())?;
        if required > allowance {
            return None;
        }
        let mut entries = Vec::new();
        entries.try_reserve_exact(max_entries).ok()?;
        let allocated = entries
            .capacity()
            .checked_mul(std::mem::size_of::<ListedDescriptor>())?
            .checked_add(std::mem::size_of::<Self>())?;
        if allocated > allowance {
            return None;
        }
        Some(Self {
            parent,
            limit: max_entries,
            entries,
            observed: None,
            validated: None,
            incremental_calls: 0,
            overflowed: false,
        })
    }

    /// Take the keys committed since this memo's baseline and start a new
    /// touched set at the owner's current head, which is the head of the view
    /// the next scan reads. Any other baseline yields no keys (complete walk).
    fn observe(&mut self, state: &mut OwnerState) {
        let keys = match state.file_join_touched.take() {
            Some((base, keys)) if self.validated == Some(base) => Some(keys),
            _ => None,
        };
        state.file_join_touched = Some((state.head, BTreeSet::new()));
        self.observed = Some((state.head, keys));
    }

    fn remember(&mut self, prior: Option<usize>, row: ListedDescriptor) {
        if let Some(entry) = prior.and_then(|index| self.entries.get_mut(index)) {
            *entry = row;
        } else if self.entries.len() < self.limit {
            // The caller searches only the initially sorted prefix while
            // collecting new entries. Sort once after the scan, never insert
            // into or linearly search the whole memo for each cursor row.
            self.entries.push(row);
        } else {
            self.overflowed = true;
        }
    }

    fn visible_entries(&self) -> usize {
        self.entries.iter().filter(|entry| entry.visible).count()
    }
}

pub(super) struct Entry {
    pub(super) token: Token,
    pub(super) object: Token,
    pub(super) kind: EntryKind,
    pub(super) len: u64,
    pub(super) digest: Token,
    pub(super) metadata: Option<Vec<u8>>,
}

impl Entry {
    fn new(token: Token, descriptor: Descriptor) -> Self {
        Self {
            token,
            object: descriptor.object,
            kind: descriptor.kind,
            len: descriptor.len,
            digest: descriptor.digest,
            metadata: None,
        }
    }
}

pub(super) struct RecoveryNamespace {
    state: Mutex<OwnerState>,
    history: Mutex<Option<history::History>>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    store_id: [u8; 16],
    context: Token,
    witness: Arc<dyn SqliteRecoveryWitness>,
    header_aad: Vec<u8>,
    checkpoint_aad: Vec<u8>,
    secret: Zeroizing<Token>,
    root: Token,
}

struct OwnerState {
    // Field order keeps the exclusive lease held until the database is closed.
    db: RegisteredRollbackDb,
    lease: OwnedExclusiveLedgerFile,
    locked: BTreeSet<Token>,
    head: Head,
    roster: roster::Roster,
    delta: history::Delta,
    receipts: quota::TerminalReceipts,
    raw_usage: (u64, usize),
    data_version: u32,
    held: bool,
    external: Option<ExternalAdmission>,
    file_join_listing: Option<FileJoinListing>,
    /// Keys committed since the FileJoin memo's baseline head; None is unknown.
    file_join_touched: Option<(Head, BTreeSet<Token>)>,
    /// The owner step whose first access verified the lease; 0 is none.
    lease_step: u64,
}

#[cfg(test)]
thread_local! {
    /// This thread's (lease verifications, write transactions) so far.
    static LEASE_CHECKS: std::cell::Cell<(u64, u64)> = const { std::cell::Cell::new((0, 0)) };
}

#[cfg(test)]
pub(super) fn lease_checks() -> (u64, u64) {
    LEASE_CHECKS.with(std::cell::Cell::get)
}

struct ExternalAdmission {
    source: PinnedFileIdentity,
    usage: Option<(u64, usize)>,
    holder: Option<std::thread::ThreadId>,
}

/// Exact root evidence authenticated in one read transaction. The cold
/// decoder alone owns it. Directory handles retain only a weak reference.
pub(super) struct ColdReadProof {
    owner: Weak<RecoveryNamespace>,
    source: PinnedFileIdentity,
    thread: std::thread::ThreadId,
    head: Head,
    schema: Token,
    header: Vec<u8>,
    checkpoint: Vec<u8>,
}

impl ExternalAdmission {
    fn inspecting(&self, source: PinnedFileIdentity, thread: std::thread::ThreadId) -> bool {
        self.source == source && self.holder == Some(thread) && self.usage.is_none()
    }
}

#[derive(Clone, Copy, Eq, PartialEq)]
struct Checkpoint {
    current: Head,
    previous: Option<Head>,
    roster: Token,
    nonce: Token,
}

impl RecoveryNamespace {
    pub(super) fn open_new(
        directory: PrivateDirectory,
        same_directory: Arc<PrivateDirectory>,
        policy: StorePolicy,
        protector: Arc<dyn EditRecordProtector>,
        context: Token,
        witness: Arc<dyn SqliteRecoveryWitness>,
    ) -> Result<Arc<Self>, StoreError> {
        Self::open(
            directory,
            same_directory,
            policy,
            protector,
            context,
            witness,
            true,
        )
    }

    pub(super) fn open_existing(
        directory: PrivateDirectory,
        same_directory: Arc<PrivateDirectory>,
        policy: StorePolicy,
        protector: Arc<dyn EditRecordProtector>,
        context: Token,
        witness: Arc<dyn SqliteRecoveryWitness>,
    ) -> Result<Arc<Self>, StoreError> {
        Self::open(
            directory,
            same_directory,
            policy,
            protector,
            context,
            witness,
            false,
        )
    }

    fn open(
        directory: PrivateDirectory,
        same_directory: Arc<PrivateDirectory>,
        policy: StorePolicy,
        protector: Arc<dyn EditRecordProtector>,
        context: Token,
        witness: Arc<dyn SqliteRecoveryWitness>,
        create: bool,
    ) -> Result<Arc<Self>, StoreError> {
        policy.validate()?;
        if context == [0; 32] || directory.identity() != same_directory.identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        // One upload revisits the same sealed rows many times. Share only the
        // decoded bytes of an exact associated-data and ciphertext match.
        let protector: Arc<dyn EditRecordProtector> = open_memo::OpenMemo::new(protector);
        let name = OsStr::new(OWNER_NAME);
        let mut lease = if create {
            same_directory.create_owned_exclusive_ledger(name, 1)
        } else {
            same_directory.open_owned_exclusive_ledger(name, 1)
        }
        .map_err(io_error)?;
        if lease.checked_len().map_err(io_error)? != 0 {
            return Err(StoreError::IncompleteEvidence);
        }
        let db = if create {
            RegisteredRollbackDb::open_recovery_new(directory)
        } else {
            RegisteredRollbackDb::open_recovery_existing(directory)
        }
        .map_err(db_error)?;
        let conn = db.borrow_recovery_connection();
        conn.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=ON;")
            .map_err(db_error)?;
        // Keep every fixed statement of an upload parsed. The authorizer is
        // already installed, and a schema change prepares each one again.
        conn.set_prepared_statement_cache_capacity(STATEMENT_CACHE);
        let aad = [DOMAIN, b"header\0", &context].concat();
        if create {
            create_schema(conn, &*protector, &aad, &context)?;
        }
        let snapshot =
            Transaction::new_unchecked(conn, TransactionBehavior::Deferred).map_err(db_error)?;
        let (store_id, secret) = verify_schema(&snapshot, &*protector, &aad)?;
        quota::verify_census(&snapshot, policy)?;
        let raw_usage = quota::admission_usage(&snapshot)?;
        let checkpoint_aad = checkpoint_aad(&context, &store_id);
        let checkpoint = read_checkpoint(&snapshot, &*protector, &checkpoint_aad, &store_id)?;
        let roster = roster::Roster::read(&snapshot)?;
        checkpoint.verify_roster(&roster)?;
        if !create {
            roster::validate_selection_indexes(&snapshot)?;
        }
        let data_version = data_version(&snapshot)?;
        if create {
            if checkpoint.previous.is_some() {
                return Err(StoreError::CorruptEvidence);
            }
            advance_witness(&*witness, &context, None, &checkpoint.current)?;
        } else {
            verify_checkpoint_on_open(&*witness, &context, &store_id, checkpoint)?;
        }
        snapshot.commit().map_err(db_error)?;
        require_data_version(conn, data_version)?;
        let root = token(&secret, b"root\0", &[&store_id]);
        Ok(Arc::new(Self {
            state: Mutex::new(OwnerState {
                db,
                lease,
                locked: BTreeSet::new(),
                head: checkpoint.current,
                roster,
                delta: history::Delta::default(),
                receipts: quota::TerminalReceipts::default(),
                raw_usage,
                data_version,
                held: false,
                lease_step: 0,
                external: None,
                file_join_listing: None,
                file_join_touched: None,
            }),
            protector,
            policy,
            store_id,
            history: Mutex::new(None),
            context,
            witness,
            header_aad: aad,
            checkpoint_aad,
            secret,
            root,
        }))
    }

    pub(super) fn root(&self) -> Token {
        self.root
    }

    pub(super) fn store_id(&self) -> [u8; 16] {
        self.store_id
    }

    pub(super) fn policy(&self) -> StorePolicy {
        self.policy
    }

    pub(super) fn current_head(&self) -> Result<Head, StoreError> {
        let state = self.lock_owner()?;
        self.check_current(state.db.borrow_recovery_connection(), &state.head)?;
        Ok(state.head)
    }

    pub(super) fn diagnostics(&self) -> Vec<String> {
        let mut notes = vec!["recovery_backend=sqlite".to_owned()];
        match self.diagnostic_usage() {
            Ok((bytes, rows, terminal_receipts)) => {
                notes.push(format!(
                    "sqlite_recovery_status=ready rows={rows} bytes={bytes}"
                ));
                notes.push(format!(
                    "sqlite_recovery_terminal_receipts={terminal_receipts}"
                ));
            }
            Err(error) => notes.push(format!("sqlite_recovery_status=held error={error:?}")),
        }
        notes
    }

    fn diagnostic_usage(&self) -> Result<(u64, usize, usize), StoreError> {
        // Optional status must remain responsive while a recovery operation owns the database.
        let mut state = self.state.try_lock().map_err(|error| match error {
            TryLockError::WouldBlock => StoreError::Busy,
            TryLockError::Poisoned(_) => StoreError::Io,
        })?;
        Self::verify_owner(&mut state)?;
        let usage = {
            let conn = state.db.borrow_recovery_connection();
            let snapshot = Transaction::new_unchecked(conn, TransactionBehavior::Deferred)
                .map_err(db_error)?;
            self.check_current(&snapshot, &state.head)?;
            let usage = Self::current_quota_projection(&snapshot, &state)?;
            snapshot.commit().map_err(db_error)?;
            usage
        };
        Self::verify_owner(&mut state)?;
        Ok((usage.0, usage.1, state.receipts.len()))
    }

    pub(super) fn shutdown(&self) {
        // Waiting for this lock also drains any witness publication in flight.
        if let Ok(mut state) = self.state.lock() {
            state.held = true;
            state.file_join_listing = None;
        }
    }

    fn lock_owner(&self) -> Result<std::sync::MutexGuard<'_, OwnerState>, StoreError> {
        let mut state = self.state.lock().map_err(|_| StoreError::Io)?;
        Self::verify_owner(&mut state)?;
        Ok(state)
    }

    fn verify_owner(state: &mut OwnerState) -> Result<(), StoreError> {
        if state.held {
            return Err(StoreError::IncompleteEvidence);
        }
        // Inside one owner step the lease was freshly verified at the step's
        // first access; every write transaction still verifies it again.
        let step = crate::owner_step::current_step();
        if step == 0 || state.lease_step != step {
            Self::verify_lease(state)?;
            state.lease_step = step;
        }
        if let Err(error) =
            require_data_version(state.db.borrow_recovery_connection(), state.data_version)
        {
            state.held = true;
            return Err(error);
        }
        Ok(())
    }

    fn verify_lease(state: &mut OwnerState) -> Result<(), StoreError> {
        state.lease_step = 0;
        #[cfg(test)]
        LEASE_CHECKS.with(|checks| checks.set((checks.get().0 + 1, checks.get().1)));
        crate::recovery_checkpoint_timing::measure_owner(
            crate::recovery_checkpoint_timing::OwnerCost::LeaseVerify,
            || state.lease.verify(),
        )
        .map_err(io_error)
    }

    pub(super) fn verify_root(&self) -> Result<(), StoreError> {
        let mut state = self.lock_owner()?;
        // One read transaction takes the database's file lock once and gives
        // every root check the same view. Separate statements repeat both.
        let result = read_snapshot(state.db.borrow_recovery_connection(), |conn| {
            self.verify_root_at(conn, &state.head)
        });
        if result.is_err() {
            state.held = true;
        }
        result
    }

    fn verify_root_at(&self, conn: &Connection, head: &Head) -> Result<(), StoreError> {
        let (store_id, secret) = verify_schema(conn, &*self.protector, &self.header_aad)?;
        if store_id != self.store_id || token(&secret, b"root\0", &[&store_id]) != self.root {
            return Err(StoreError::CorruptEvidence);
        }
        self.check_current(conn, head).map(|_| ())
    }

    fn cold_read_proof(
        self: &Arc<Self>,
        source: PinnedFileIdentity,
        head: Head,
    ) -> Result<Option<Arc<ColdReadProof>>, StoreError> {
        let mut state = self.lock_owner()?;
        let thread = std::thread::current().id();
        if state.head != head
            || !state
                .external
                .as_ref()
                .is_some_and(|active| active.inspecting(source, thread))
        {
            return Ok(None);
        }
        let result = (|| {
            let conn = state.db.borrow_recovery_connection();
            let snapshot = Transaction::new_unchecked(conn, TransactionBehavior::Deferred)
                .map_err(db_error)?;
            self.verify_root_at(&snapshot, &head)?;
            let proof = ColdReadProof {
                owner: Arc::downgrade(self),
                source,
                thread,
                head,
                schema: schema_digest(&snapshot)?,
                header: read_sealed_header(&snapshot)?,
                checkpoint: read_sealed_checkpoint(&snapshot)?,
            };
            snapshot.commit().map_err(db_error)?;
            Self::verify_owner(&mut state)?;
            Ok(Some(Arc::new(proof)))
        })();
        if result.is_err() {
            state.held = true;
        }
        result
    }

    pub(super) fn usage(&self) -> Result<(u64, usize), StoreError> {
        let state = self.lock_owner()?;
        let conn = state.db.borrow_recovery_connection();
        let snapshot =
            Transaction::new_unchecked(conn, TransactionBehavior::Deferred).map_err(db_error)?;
        self.check_current(&snapshot, &state.head)?;
        let usage = Self::current_quota_projection(&snapshot, &state)?;
        snapshot.commit().map_err(db_error)?;
        require_data_version(conn, state.data_version)?;
        Ok(usage)
    }

    pub(super) fn require_external_admission(
        &self,
        source: PinnedFileIdentity,
    ) -> Result<(), StoreError> {
        let mut state = self.lock_owner()?;
        if source.file_index == 0 || state.external.is_some() {
            return Err(StoreError::IncompleteEvidence);
        }
        state.external = Some(ExternalAdmission {
            source,
            usage: None,
            holder: None,
        });
        Ok(())
    }

    pub(super) fn enter_external_admission(
        &self,
        source: PinnedFileIdentity,
        usage: Option<(u64, usize)>,
    ) -> Result<(), StoreError> {
        let mut state = self.lock_owner()?;
        let active = state
            .external
            .as_mut()
            .ok_or(StoreError::IncompleteEvidence)?;
        if active.source != source || active.holder.is_some() {
            return Err(StoreError::IncompleteEvidence);
        }
        active.usage = usage;
        active.holder = Some(std::thread::current().id());
        Ok(())
    }

    pub(super) fn measure_external_inventory(
        &self,
        source: &Arc<crate::recovery_state::RecoveryStateRoot>,
    ) -> Result<(u64, usize), StoreError> {
        crate::recovery_admission::sqlite_external_usage_while_locked(
            source,
            &self.protector,
            self.policy,
        )
    }

    pub(super) fn leave_external_admission(&self, source: PinnedFileIdentity) {
        if let Ok(mut state) = self.state.lock() {
            match &mut state.external {
                Some(active) if active.source == source && active.holder.is_some() => {
                    active.usage = None;
                    active.holder = None;
                }
                _ => state.held = true,
            }
        }
    }

    pub(super) fn external_usage(
        &self,
        source: PinnedFileIdentity,
    ) -> Result<(u64, usize), StoreError> {
        self.lock_owner()?
            .external
            .as_ref()
            .filter(|active| active.source == source)
            .and_then(|active| active.usage)
            .ok_or(StoreError::IncompleteEvidence)
    }

    fn has_live_external_admission(&self) -> Result<bool, StoreError> {
        Ok(self
            .lock_owner()?
            .external
            .as_ref()
            .and_then(|active| active.usage)
            .is_some())
    }

    pub(super) fn combined_usage(
        &self,
        source: PinnedFileIdentity,
    ) -> Result<(u64, usize), StoreError> {
        let state = self.lock_owner()?;
        let external = state
            .external
            .as_ref()
            .filter(|active| active.source == source)
            .and_then(|active| active.usage)
            .ok_or(StoreError::IncompleteEvidence)?;
        let conn = state.db.borrow_recovery_connection();
        let snapshot =
            Transaction::new_unchecked(conn, TransactionBehavior::Deferred).map_err(db_error)?;
        self.check_current(&snapshot, &state.head)?;
        let stored = Self::current_quota_projection(&snapshot, &state)?;
        snapshot.commit().map_err(db_error)?;
        require_data_version(conn, state.data_version)?;
        Ok((
            stored.0.checked_add(external.0).ok_or(StoreError::Quota)?,
            stored
                .1
                .checked_add(external.1)
                .ok_or(StoreError::ScanLimit)?,
        ))
    }

    pub(super) fn try_lock(&self, object: &Token) -> Result<(), StoreError> {
        let mut state = self.lock_owner()?;
        let conn = state.db.borrow_recovery_connection();
        let key: Vec<u8> = conn
            .cached_row(
                "SELECT token FROM recovery_entries WHERE object_id = ?1 AND kind != 6",
                [object.as_slice()],
                |row| row.get(0),
            )
            .map_err(db_error)?;
        let key = key.try_into().map_err(|_| StoreError::CorruptEvidence)?;
        let (entry, _, parent) = self.get_row(conn, &key)?;
        self.require_parent(conn, &parent)?;
        if entry.kind != EntryKind::Lock || entry.object != *object {
            return Err(StoreError::IncompleteEvidence);
        }
        if !state.locked.insert(*object) {
            return Err(StoreError::Busy);
        }
        Ok(())
    }

    pub(super) fn unlock(&self, object: &Token) {
        if let Ok(mut state) = self.state.lock() {
            state.locked.remove(object);
        }
    }

    fn with_connection<T>(
        &self,
        run: impl FnOnce(&Connection) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let state = self.lock_owner()?;
        read_snapshot(state.db.borrow_recovery_connection(), run)
    }

    // The only unspecialized authority writer is the one-shot side importer.
    // It may change every bucket and the provenance singleton.
    fn transaction<T>(
        &self,
        run: impl FnOnce(&Connection) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.transact(Some(roster::Touched::All), run)
    }

    /// Every authority mutation must declare both its old and new primary
    /// keys across entries, body headers and reservation obligations. The
    /// only writer of the import singleton uses the full-roster transaction.
    fn transaction_buckets<T>(
        &self,
        touched: &[Token],
        run: impl FnOnce(&Connection) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.transact(Some(roster::Touched::Keys(touched)), run)
    }

    fn transact<T>(
        &self,
        touched: Option<roster::Touched<'_>>,
        run: impl FnOnce(&Connection) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let mut state = self.lock_owner()?;
        self.transact_locked(&mut state, touched, run)
    }

    fn transact_locked<T>(
        &self,
        state: &mut OwnerState,
        touched: Option<roster::Touched<'_>>,
        run: impl FnOnce(&Connection) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        // A write never relies on the step's earlier lease verification.
        #[cfg(test)]
        LEASE_CHECKS.with(|checks| checks.set((checks.get().0, checks.get().1 + 1)));
        Self::verify_lease(state)?;
        state.lease_step = crate::owner_step::current_step();
        let current = state.head;
        let external = match &state.external {
            None => (0, 0), // Exclusively retained side importer.
            Some(active) => active.usage.ok_or(StoreError::IncompleteEvidence)?,
        };
        let tx = Transaction::new_unchecked(
            state.db.borrow_recovery_connection(),
            TransactionBehavior::Immediate,
        )
        .map_err(db_error)?;
        let precheck = (|| {
            require_data_version(&tx, state.data_version)?;
            Self::current_quota_projection(&tx, state)?;
            if let Some(touched) = touched {
                self.check_current(&tx, &current)?;
                if state.roster.refresh(&tx, touched)? != state.roster {
                    return Err(StoreError::CorruptEvidence);
                }
                return Self::touches_receipt(&tx, &state.receipts, touched);
            }
            Ok(false)
        })();
        let touched_receipt_before = match precheck {
            Ok(touched_receipt) => touched_receipt,
            Err(error) => {
                let rollback = tx.rollback();
                state.held = true;
                return if rollback.is_err() {
                    Err(StoreError::PublicationUncertain)
                } else {
                    Err(error)
                };
            }
        };
        let prepared = (|| {
            // Only row mutations are admitted by the authority callbacks.
            // A create-or-open that finds the original row needs no new head.
            let before = if touched.is_some() {
                total_changes(&tx)?
            } else {
                0
            };
            let result = run(&tx)?;
            let raw_usage = quota::admission_usage(&tx)?;
            check_physical_usage(raw_usage, self.policy, external.0, external.1)?;
            if let Some(touched) = touched {
                if total_changes(&tx)? != before
                    && (touched_receipt_before
                        || Self::touches_receipt(&tx, &state.receipts, touched)?)
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                let (_, entries) = state.receipts.project_usage(&current, raw_usage)?;
                if entries
                    .checked_add(external.1)
                    .is_none_or(|total| total > self.policy.max_entries)
                {
                    return Err(StoreError::ScanLimit);
                }
            } else if raw_usage.1 != state.raw_usage.1 {
                // Unpublished body appends never allocate namespace rows.
                return Err(StoreError::CorruptEvidence);
            }
            let next = match touched {
                Some(touched) if total_changes(&tx)? != before => {
                    let next = state.roster.refresh(&tx, touched)?;
                    let checkpoint = measure_sqlite_roster(|| {
                        Checkpoint::successor(current, &self.store_id, next.digest())
                    })?;
                    let sealed =
                        seal_checkpoint(&*self.protector, &self.checkpoint_aad, checkpoint)?;
                    let changed = tx
                        .cached_execute(
                            "UPDATE recovery_checkpoint SET sealed = ?1 WHERE id = 1",
                            [sealed],
                        )
                        .map_err(db_error)?;
                    if changed != 1 {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    Some((checkpoint, touched, next))
                }
                _ => None,
            };
            Ok((result, next, raw_usage))
        })();
        let (result, next, raw_usage) = match prepared {
            Ok(value) => value,
            Err(error) => {
                if tx.rollback().is_err() {
                    state.held = true;
                    return Err(StoreError::PublicationUncertain);
                }
                return Err(error);
            }
        };
        if crate::recovery_checkpoint_timing::measure_sqlite_commit(|| tx.commit()).is_err() {
            state.held = true;
            return Err(StoreError::PublicationUncertain);
        }
        if let Some((next, touched, next_roster)) = next {
            let confirmation = (|| {
                // Keep the committed read snapshot held across the native
                // witness CAS so another SQLite connection cannot change the
                // verified view before the witness is published.
                let snapshot = Transaction::new_unchecked(
                    state.db.borrow_recovery_connection(),
                    TransactionBehavior::Deferred,
                )
                .map_err(db_error)?;
                require_data_version(&snapshot, state.data_version)?;
                let actual = self.check_current(&snapshot, &next.current)?;
                if actual != next
                    || next_roster.refresh(&snapshot, touched)? != next_roster
                    || quota::admission_usage(&snapshot)? != raw_usage
                {
                    return Err(StoreError::CorruptEvidence);
                }
                advance_witness(&*self.witness, &self.context, Some(&current), &next.current)?;
                snapshot.commit().map_err(db_error)?;
                require_data_version(state.db.borrow_recovery_connection(), state.data_version)
            })();
            if confirmation.is_err() {
                state.held = true;
                return Err(StoreError::PublicationUncertain);
            }
            state.head = next.current;
            state.roster = next_roster;
            state.delta.advance(touched);
            if let Some((_, keys)) = state.file_join_touched.as_mut()
                && let roster::Touched::Keys(touched) = touched
            {
                keys.extend(touched.iter().copied());
            }
            if !matches!(touched, roster::Touched::Keys(_))
                || state
                    .file_join_touched
                    .as_ref()
                    .is_some_and(|(_, keys)| keys.len() > FILE_JOIN_TOUCHED_LIMIT)
            {
                state.file_join_touched = None;
            }
            state.receipts.advance_witnessed_head(next.current);
        } else {
            let conn = state.db.borrow_recovery_connection();
            if !require_data_version(conn, state.data_version)
                .and_then(|()| quota::admission_usage(conn))
                .is_ok_and(|actual| actual == raw_usage)
            {
                state.held = true;
                return Err(StoreError::PublicationUncertain);
            }
        }
        state.raw_usage = raw_usage;
        Ok(result)
    }

    fn current_quota_projection(
        conn: &Connection,
        state: &OwnerState,
    ) -> Result<(u64, usize), StoreError> {
        let raw_usage = quota::admission_usage(conn)?;
        if raw_usage != state.raw_usage {
            return Err(StoreError::CorruptEvidence);
        }
        state.receipts.project_usage(&state.head, raw_usage)
    }

    fn check_current(&self, conn: &Connection, expected: &Head) -> Result<Checkpoint, StoreError> {
        let checkpoint =
            read_checkpoint(conn, &*self.protector, &self.checkpoint_aad, &self.store_id)?;
        if checkpoint.current != *expected {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(checkpoint)
    }

    fn name_token(&self, parent: &Token, name: &str) -> Token {
        token(
            &self.secret,
            b"name\0",
            &[parent, name.to_ascii_lowercase().as_bytes()],
        )
    }

    fn record_token(&self, parent: &Token, id: &str) -> Token {
        token(&self.secret, b"record\0", &[parent, id.as_bytes()])
    }

    fn descriptor_aad(&self, parent: &Token, key: &Token) -> Vec<u8> {
        [DOMAIN, b"entry\0", &self.store_id, parent, key].concat()
    }

    fn require_parent(&self, conn: &Connection, parent: &Token) -> Result<(), StoreError> {
        let mut parent = *parent;
        // The packed v2 tree includes one component for the store root.
        for _ in 0..8 {
            if parent == self.root {
                return Ok(());
            }
            let (entry, _, ancestor) = self.get_row(conn, &parent)?;
            if entry.kind != EntryKind::Directory {
                return Err(StoreError::IncompleteEvidence);
            }
            parent = ancestor;
        }
        Err(StoreError::ScanLimit)
    }

    fn decode_row(&self, row: &rusqlite::Row<'_>) -> Result<(Entry, String, Token), StoreError> {
        let (selector, sealed) = Self::read_descriptor_selector(row)?;
        let descriptor = self.open_descriptor(&selector, sealed)?;
        let name = descriptor.name.clone();
        Ok((Entry::new(selector.key, descriptor), name, selector.parent))
    }

    fn read_descriptor_selector<'row>(
        row: &'row rusqlite::Row<'_>,
    ) -> Result<(DescriptorSelector, &'row [u8]), StoreError> {
        let read = |i| -> Result<Token, StoreError> {
            row.get_ref(i)
                .map_err(db_error)?
                .as_blob()
                .map_err(|_| StoreError::CorruptEvidence)?
                .try_into()
                .map_err(|_| StoreError::CorruptEvidence)
        };
        let key = read(0)?;
        let parent = read(1)?;
        let record = match row.get_ref(2).map_err(db_error)? {
            rusqlite::types::ValueRef::Null => None,
            _ => Some(read(2)?),
        };
        let object = read(3)?;
        let kind: i64 = row.get(4).map_err(db_error)?;
        let len: u64 = row.get(5).map_err(db_error)?;
        let sealed = row
            .get_ref(6)
            .map_err(db_error)?
            .as_blob()
            .map_err(|_| StoreError::CorruptEvidence)?;
        if sealed.is_empty() || sealed.len() > MAX_DESCRIPTOR {
            return Err(StoreError::CorruptEvidence);
        }
        let sealed_digest: Token = Sha256::digest(sealed).into();
        if sealed_digest != read(7)? {
            return Err(StoreError::CorruptEvidence);
        }
        Ok((
            DescriptorSelector {
                key,
                parent,
                record,
                object,
                kind,
                len,
                sealed_digest,
            },
            sealed,
        ))
    }

    fn open_descriptor(
        &self,
        selector: &DescriptorSelector,
        sealed: &[u8],
    ) -> Result<Descriptor, StoreError> {
        let plain = Zeroizing::new(
            self.protector
                .open(
                    &self.descriptor_aad(&selector.parent, &selector.key),
                    sealed,
                )
                .map_err(|_| StoreError::CorruptEvidence)?,
        );
        let descriptor: Descriptor =
            serde_json::from_slice(&plain).map_err(|_| StoreError::CorruptEvidence)?;
        validate_name(&descriptor.name).map_err(|_| StoreError::CorruptEvidence)?;
        if selector.key != self.name_token(&selector.parent, &descriptor.name)
            || selector.key == self.root
            || selector.object == [0; 32]
            || selector.object != descriptor.object
            || selector.kind != descriptor.kind as i64
            || selector.len != descriptor.len
            || selector.record
                != record_id(&descriptor.name).map(|id| self.record_token(&selector.parent, id))
        {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(descriptor)
    }

    fn find_row(
        &self,
        conn: &Connection,
        key: &Token,
    ) -> Result<Option<(Entry, String, Token)>, StoreError> {
        let mut statement = conn
            .prepare_cached(&format!(
                "SELECT {ENTRY_COLUMNS} FROM recovery_entries WHERE token = ?1"
            ))
            .map_err(db_error)?;
        let mut rows = statement.query([key.as_slice()]).map_err(db_error)?;
        match rows.next().map_err(db_error)? {
            Some(row) => {
                let result = self.decode_row(row)?;
                if result.0.token != *key {
                    return Err(StoreError::CorruptEvidence);
                }
                Ok(Some(result))
            }
            None => Ok(None),
        }
    }

    fn get_row(
        &self,
        conn: &Connection,
        key: &Token,
    ) -> Result<(Entry, String, Token), StoreError> {
        self.find_row(conn, key)?
            .ok_or(StoreError::IncompleteEvidence)
    }

    fn lookup_row(
        &self,
        conn: &Connection,
        parent: &Token,
        name: &str,
    ) -> Result<Option<Entry>, StoreError> {
        validate_name(name)?;
        self.require_parent(conn, parent)?;
        self.lookup_child_row(conn, parent, name)
    }

    /// The caller has validated `name` and authenticated this exact parent
    /// chain in the same database view.
    fn lookup_child_row(
        &self,
        conn: &Connection,
        parent: &Token,
        name: &str,
    ) -> Result<Option<Entry>, StoreError> {
        let Some((entry, actual, actual_parent)) =
            self.find_row(conn, &self.name_token(parent, name))?
        else {
            return Ok(None);
        };
        if actual_parent != *parent || actual != name {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(Some(entry))
    }

    pub(super) fn read_metadata_set<const N: usize>(
        &self,
        parent: &Token,
        binding: Option<&(Token, String, Token)>,
        names: [&str; N],
        limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), StoreError>,
        proof: Option<&Weak<ColdReadProof>>,
    ) -> Result<[Vec<u8>; N], StoreError> {
        for name in names {
            validate_name(name)?;
        }
        let mut state = self.lock_owner()?;
        let conn = state.db.borrow_recovery_connection();
        let snapshot =
            Transaction::new_unchecked(conn, TransactionBehavior::Deferred).map_err(db_error)?;
        let proof = proof.and_then(Weak::upgrade);
        let root = (|| {
            if let Some(proof) = proof.as_ref()
                && std::ptr::eq(proof.owner.as_ptr(), self)
                && proof.head == state.head
                && proof.thread == std::thread::current().id()
                && state
                    .external
                    .as_ref()
                    .is_some_and(|active| active.inspecting(proof.source, proof.thread))
                && read_pragma(&snapshot, "application_id")? == APPLICATION_ID
                && read_pragma(&snapshot, "user_version")? == VERSION
                && schema_digest(&snapshot)? == proof.schema
                && read_sealed_header(&snapshot)? == proof.header
                && read_sealed_checkpoint(&snapshot)? == proof.checkpoint
            {
                return Ok(());
            }
            self.verify_root_at(&snapshot, &state.head)
        })();
        if let Err(error) = root {
            drop(snapshot);
            state.held = true;
            return Err(error);
        }
        let result = (|| {
            if let Some((expected_parent, expected_name, expected_object)) = binding {
                let (entry, actual_name, actual_parent) = self.get_row(&snapshot, parent)?;
                if entry.kind != EntryKind::Directory
                    || entry.object != *expected_object
                    || actual_name != *expected_name
                    || actual_parent != *expected_parent
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                self.require_parent(&snapshot, &actual_parent)?;
            } else if *parent != self.root {
                return Err(StoreError::IncompleteEvidence);
            }
            // Resolve each encrypted row against this one directory binding
            // and SQLite snapshot. Debit each length before reading its bytes.
            let mut rows = std::array::from_fn(|_| Vec::new());
            for (name, row) in names.into_iter().zip(&mut rows) {
                let entry = self
                    .lookup_child_row(&snapshot, parent, name)?
                    .ok_or(StoreError::IncompleteEvidence)?;
                if entry.kind == EntryKind::Tombstone {
                    return Err(StoreError::IncompleteEvidence);
                }
                check_metadata_length(&entry, limit)?;
                debit(entry.len)?;
                *row = load_metadata(&snapshot, &entry)?;
            }
            Ok(rows)
        })();
        let current = snapshot
            .commit()
            .map_err(db_error)
            .and_then(|()| require_data_version(conn, state.data_version))
            .and_then(|()| state.lease.verify().map_err(io_error));
        if let Err(error) = current {
            state.held = true;
            return Err(error);
        }
        result
    }

    pub(super) fn lookup(&self, parent: &Token, name: &str) -> Result<Entry, StoreError> {
        self.with_connection(|conn| {
            let mut entry = self
                .lookup_row(conn, parent, name)?
                .ok_or(StoreError::IncompleteEvidence)?;
            match entry.kind {
                EntryKind::Tombstone => return Err(StoreError::IncompleteEvidence),
                EntryKind::Metadata => {
                    check_metadata_length(&entry, META_LIMIT as u64)?;
                    entry.metadata = Some(load_metadata(conn, &entry)?);
                }
                EntryKind::Stage | EntryKind::Body => {
                    body::verify_finished(conn, &entry.object, entry.len, &entry.digest)?;
                }
                _ => {}
            }
            Ok(entry)
        })
    }

    pub(super) fn lookup_info(&self, parent: &Token, name: &str) -> Result<Entry, StoreError> {
        self.with_connection(|conn| {
            self.lookup_row(conn, parent, name)?
                .filter(|entry| entry.kind != EntryKind::Tombstone)
                .ok_or(StoreError::IncompleteEvidence)
        })
    }

    pub(super) fn metadata_sizes(
        &self,
        parent: &Token,
        names: &[String],
    ) -> Result<Vec<u64>, StoreError> {
        self.with_connection(|conn| {
            names
                .iter()
                .map(|name| {
                    let entry = self
                        .lookup_row(conn, parent, name)?
                        .ok_or(StoreError::IncompleteEvidence)?;
                    match entry.kind {
                        EntryKind::Lock
                        | EntryKind::Metadata
                        | EntryKind::Stage
                        | EntryKind::Body => Ok(entry.len),
                        EntryKind::Writing => {
                            let limit = super::reservation_bound(self.policy.max_content_bytes)?
                                .min(self.policy.max_state_bytes);
                            body::writing_len(conn, &entry.object, limit)
                        }
                        _ => Err(StoreError::IncompleteEvidence),
                    }
                })
                .collect()
        })
    }

    pub(super) fn child(
        &self,
        parent: &Token,
        name: &str,
        create: bool,
    ) -> Result<Entry, StoreError> {
        let mut state = self.lock_owner()?;
        match self.lookup_row(state.db.borrow_recovery_connection(), parent, name)? {
            Some(entry) if entry.kind == EntryKind::Directory => Ok(entry),
            None if create => {
                let key = self.name_token(parent, name);
                self.transact_locked(&mut state, Some(roster::Touched::Keys(&[key])), |conn| {
                    self.insert_empty(conn, parent, name, EntryKind::Directory, fresh_bytes()?)
                })
            }
            _ => Err(StoreError::IncompleteEvidence),
        }
    }

    pub(super) fn entries(&self, parent: &Token, limit: usize) -> Result<Vec<String>, StoreError> {
        self.list(parent, None, limit)
    }

    pub(super) fn file_join_entries(
        &self,
        parent: &Token,
        limit: usize,
    ) -> Result<Vec<String>, StoreError> {
        self.list(parent, None, limit)
    }

    pub(super) fn scoped_file_join_entries(
        &self,
        parent: &Token,
        id: &str,
        limit: usize,
    ) -> Result<Option<super::ScopedFileJoinEntries>, StoreError> {
        if !valid_record_id(id) {
            return Ok(None);
        }
        let mut state = self.lock_owner()?;
        // Taking the sole memo makes every failed scan discard its partial
        // updates. No failed result installs a new baseline.
        let memo = state
            .file_join_listing
            .take()
            .filter(|memo| memo.parent == *parent)
            .or_else(|| FileJoinListing::new(*parent, self.policy.max_entries));
        let Some(mut memo) = memo else {
            return Ok(None);
        };
        // The snapshot below is checked against this same owner head.
        memo.observe(&mut state);
        let current = {
            let conn = state.db.borrow_recovery_connection();
            let snapshot = Transaction::new_unchecked(conn, TransactionBehavior::Deferred)
                .map_err(db_error)?;
            self.check_current(&snapshot, &state.head)?;
            let group = crate::recovery_checkpoint_timing::measure_filejoin_listing(|| {
                self.scoped_file_join_entries_in_connection(
                    &snapshot,
                    parent,
                    &[(id, limit)],
                    &mut memo,
                )
            })?;
            snapshot.commit().map_err(db_error)?;
            group
        };
        Self::verify_owner(&mut state)?;
        self.check_current(state.db.borrow_recovery_connection(), &state.head)?;
        state.file_join_listing = Some(memo);
        Ok(current.into_iter().next())
    }

    /// Share one live scope walk across a bounded group in the caller's view.
    /// Each positional result retains the entire scope debit.
    fn scoped_file_join_entries_in_connection(
        &self,
        conn: &Connection,
        parent: &Token,
        requests: &[(&str, usize)],
        memo: &mut FileJoinListing,
    ) -> Result<Vec<super::ScopedFileJoinEntries>, StoreError> {
        if !(1..=4).contains(&requests.len()) || requests.iter().any(|(id, _)| !valid_record_id(id))
        {
            return Err(StoreError::Invalid);
        }
        self.require_parent(conn, parent)?;
        let selected = requests
            .iter()
            .map(|(id, _)| self.record_token(parent, id))
            .collect::<Vec<_>>();
        for (index, token) in selected.iter().enumerate() {
            if selected[..index].contains(token) {
                return Err(StoreError::Invalid);
            }
        }
        let observed = memo.observed.take();
        let validated = memo.validated.take();
        let result = match observed {
            Some((head, Some(keys)))
                if validated.is_some()
                    && memo.parent == *parent
                    && memo.incremental_calls < FILE_JOIN_FULL_WALK_EVERY =>
            {
                crate::recovery_checkpoint_timing::measure_owner_result(
                    crate::recovery_checkpoint_timing::OwnerCost::FileJoinIncremental,
                    || {
                        self.refresh_file_join_keys(conn, parent, memo, &keys)?;
                        self.selected_file_join_names(conn, parent, requests, &selected, memo)
                    },
                )
                .map(|groups| {
                    memo.incremental_calls += 1;
                    (groups, Some(head))
                })
            }
            observed => crate::recovery_checkpoint_timing::measure_owner_result(
                crate::recovery_checkpoint_timing::OwnerCost::FileJoinFullWalk,
                || self.walk_file_join_scope(conn, parent, requests, &selected, memo),
            )
            .map(|groups| {
                memo.incremental_calls = 0;
                let complete = !std::mem::take(&mut memo.overflowed);
                (groups, observed.map(|(head, _)| head).filter(|_| complete))
            }),
        };
        // A failed call leaves no baseline; callers also discard the memo.
        let (groups, validated) = result?;
        memo.validated = validated;
        Ok(groups)
    }

    /// Test only: rewrite every row of record `id` with valid-looking but
    /// different ciphertext, on the owner connection and without refreshing
    /// the roster, as an undetected out-of-band change would.
    #[cfg(test)]
    pub(in crate::streamed_store) fn reseal_record_rows_for_test(&self, id: &str) -> usize {
        let state = self.lock_owner().unwrap();
        let conn = state.db.borrow_recovery_connection();
        let parents = conn
            .prepare("SELECT DISTINCT parent FROM recovery_entries")
            .unwrap()
            .query_map([], |row| row.get::<_, Vec<u8>>(0))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        let mut changed = 0;
        for parent in parents {
            let Ok(parent) = Token::try_from(parent.as_slice()) else {
                continue;
            };
            let record = self.record_token(&parent, id);
            let rows = conn
                .prepare("SELECT token, sealed FROM recovery_entries WHERE record_token = ?1")
                .unwrap()
                .query_map([record.as_slice()], |row| {
                    Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?))
                })
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap();
            for (token, mut sealed) in rows {
                sealed[0] ^= 1;
                let digest: Token = Sha256::digest(&sealed).into();
                changed += conn
                    .execute(
                        "UPDATE recovery_entries SET sealed = ?1, sealed_digest = ?2 WHERE token = ?3",
                        params![sealed, digest.as_slice(), token],
                    )
                    .unwrap();
            }
        }
        changed
    }

    fn file_join_fingerprint_prefix(&self) -> Sha256 {
        // Seed the invariant prefix once. Each row still hashes the same
        // selector and freshly verified ciphertext digest.
        let mut fingerprint_prefix = Sha256::new();
        fingerprint_prefix.update(DOMAIN);
        fingerprint_prefix.update(b"file-join-validation-memo/v1\0");
        fingerprint_prefix.update(self.context);
        fingerprint_prefix.update(self.store_id);
        fingerprint_prefix.update(self.root);
        fingerprint_prefix
    }

    /// Bring the memo up to date with the keys committed since its baseline.
    /// Each touched key is looked up by primary key and gets the complete
    /// walk's checks: actual ciphertext hash, parent, and for a memo miss the
    /// DPAPI descriptor open and visible-name grammar. A key that left this
    /// scope (or no longer exists) leaves the memo.
    fn refresh_file_join_keys(
        &self,
        conn: &Connection,
        parent: &Token,
        memo: &mut FileJoinListing,
        keys: &BTreeSet<Token>,
    ) -> Result<(), StoreError> {
        let fingerprint_prefix = self.file_join_fingerprint_prefix();
        let mut statement = conn
            .prepare_cached(
                "SELECT token, parent, record_token, object_id, kind, byte_len,
                        CASE WHEN length(sealed) BETWEEN 1 AND 4096 THEN sealed END,
                        sealed_digest
                 FROM recovery_entries WHERE token = ?1",
            )
            .map_err(db_error)?;
        for key in keys {
            let position = memo.entries.binary_search_by_key(key, |entry| entry.key);
            let mut rows = statement.query([key.as_slice()]).map_err(db_error)?;
            let Some(row) = rows.next().map_err(db_error)? else {
                if let Ok(index) = position {
                    memo.entries.remove(index);
                }
                continue;
            };
            let (selector, sealed) = Self::read_descriptor_selector(row)?;
            if selector.key != *key {
                return Err(StoreError::CorruptEvidence);
            }
            if selector.parent != *parent {
                if let Ok(index) = position {
                    memo.entries.remove(index);
                }
                continue;
            }
            let fingerprint = Self::file_join_descriptor_fingerprint(
                fingerprint_prefix.clone(),
                &selector,
                sealed.len(),
            );
            let hit = position
                .as_ref()
                .is_ok_and(|index| memo.entries[*index].fingerprint == fingerprint);
            let visible = selector.kind != EntryKind::Tombstone as i64;
            if !hit {
                let descriptor = self.open_descriptor(&selector, sealed)?;
                if visible {
                    super::namespace_file_store::record_name(&descriptor.name)?;
                }
            }
            let listed = ListedDescriptor {
                key: selector.key,
                fingerprint,
                record_tag: file_join_record_tag(selector.record),
                visible,
                seen: true,
            };
            match position {
                Ok(index) => memo.entries[index] = listed,
                Err(index) => {
                    if memo.entries.len() >= memo.limit {
                        return Err(StoreError::ScanLimit);
                    }
                    memo.entries.insert(index, listed);
                }
            }
        }
        Ok(())
    }

    /// Selected names from the (parent, record) index. Every returned row must
    /// match its memo fingerprint, and the index must return exactly as many
    /// visible rows for each record as the memo holds, so a stale or partial
    /// index cannot hide a member.
    fn selected_file_join_names(
        &self,
        conn: &Connection,
        parent: &Token,
        requests: &[(&str, usize)],
        selected: &[Token],
        memo: &FileJoinListing,
    ) -> Result<Vec<super::ScopedFileJoinEntries>, StoreError> {
        let limit = requests
            .iter()
            .fold(self.policy.max_entries, |limit, (_, bound)| {
                limit.min(*bound)
            });
        let visible_entries = memo.visible_entries();
        if visible_entries > limit {
            return Err(StoreError::ScanLimit);
        }
        let fingerprint_prefix = self.file_join_fingerprint_prefix();
        let mut statement = conn
            .prepare_cached(
                "SELECT token, parent, record_token, object_id, kind, byte_len,
                        CASE WHEN length(sealed) BETWEEN 1 AND 4096 THEN sealed END,
                        sealed_digest
                 FROM recovery_entries INDEXED BY recovery_entries_children
                 WHERE parent = ?1 AND record_token = ?2 ORDER BY token",
            )
            .map_err(db_error)?;
        let mut groups = Vec::with_capacity(requests.len());
        for ((id, _), token) in requests.iter().zip(selected) {
            let tag = file_join_record_tag(Some(*token));
            let expected = memo
                .entries
                .iter()
                .filter(|entry| entry.visible && entry.record_tag == tag)
                .count();
            let mut names = Vec::new();
            let mut found = 0;
            let mut rows = statement
                .query(params![parent.as_slice(), token.as_slice()])
                .map_err(db_error)?;
            while let Some(row) = rows.next().map_err(db_error)? {
                let (selector, sealed) = Self::read_descriptor_selector(row)?;
                if selector.parent != *parent || selector.record != Some(*token) {
                    return Err(StoreError::CorruptEvidence);
                }
                let fingerprint = Self::file_join_descriptor_fingerprint(
                    fingerprint_prefix.clone(),
                    &selector,
                    sealed.len(),
                );
                let known = memo
                    .entries
                    .binary_search_by_key(&selector.key, |entry| entry.key)
                    .is_ok_and(|index| memo.entries[index].fingerprint == fingerprint);
                if !known {
                    return Err(StoreError::CorruptEvidence);
                }
                if selector.kind == EntryKind::Tombstone as i64 {
                    continue;
                }
                found += 1;
                let descriptor = self.open_descriptor(&selector, sealed)?;
                let (actual, _) = super::namespace_file_store::record_name(&descriptor.name)?;
                if actual == *id {
                    if names.len() >= super::namespace_file_store::MAX_FILE_EVENTS as usize + 2 {
                        return Err(StoreError::CorruptEvidence);
                    }
                    names.push(descriptor.name);
                }
            }
            if found != expected {
                return Err(StoreError::CorruptEvidence);
            }
            names.sort_unstable();
            groups.push(super::ScopedFileJoinEntries {
                names,
                visible_entries,
            });
        }
        Ok(groups)
    }

    fn walk_file_join_scope(
        &self,
        conn: &Connection,
        parent: &Token,
        requests: &[(&str, usize)],
        selected: &[Token],
        memo: &mut FileJoinListing,
    ) -> Result<Vec<super::ScopedFileJoinEntries>, StoreError> {
        for entry in &mut memo.entries {
            entry.seen = false;
        }
        let prefix_len = memo.entries.len();
        // Bound the covering parent-index scan before sorting its opaque keys.
        // Fetch the actual descriptors in primary-key order for page locality.
        // The nested LIMITs keep the sorter on fixed-size keys. Invalid keys
        // become empty blobs and dangling entries keep their result rows so
        // both fail validation.
        let scan_limit = i64::try_from(memo.limit)
            .ok()
            .and_then(|limit| limit.checked_add(1))
            .ok_or(StoreError::ScanLimit)?;
        let mut statement = conn
            .prepare_cached(
                "SELECT e.token, e.parent, e.record_token, e.object_id, e.kind, e.byte_len,
                        CASE WHEN length(e.sealed) BETWEEN 1 AND 4096 THEN e.sealed END,
                        e.sealed_digest, m.record_token
                 FROM (
                     SELECT token, record_token
                     FROM (
                         SELECT CASE WHEN typeof(token) = 'blob' AND length(token) = 32
                                     THEN token ELSE x'' END AS token,
                                CASE WHEN record_token IS NULL OR
                                          (typeof(record_token) = 'blob' AND length(record_token) = 32)
                                     THEN record_token ELSE x'' END AS record_token
                         FROM recovery_entries
                         INDEXED BY recovery_entries_children
                         WHERE parent = ?1 LIMIT ?2
                     )
                     ORDER BY token LIMIT -1
                 ) AS m
                 LEFT JOIN recovery_entries AS e ON e.token = m.token
                 ORDER BY m.token",
            )
            .map_err(db_error)?;
        let mut rows = statement
            .query(params![parent.as_slice(), scan_limit])
            .map_err(db_error)?;
        // Seed the invariant prefix once. Each row still hashes the same
        // selector and freshly verified ciphertext digest.
        let fingerprint_prefix = self.file_join_fingerprint_prefix();
        let mut groups = vec![Vec::new(); requests.len()];
        let mut scanned = 0;
        let mut previous_key = None;
        let mut memo_index = 0;
        let mut visible_entries = 0;
        let limit = requests
            .iter()
            .fold(self.policy.max_entries, |limit, (_, bound)| {
                limit.min(*bound)
            });
        while let Some(row) = rows.next().map_err(db_error)? {
            if scanned == memo.limit {
                return Err(StoreError::ScanLimit);
            }
            // This always hashes ACTUAL sealed bytes and compares the stored
            // digest too. Bytes+stored-digest corruption merely causes a miss;
            // the changed descriptor must then pass the original DPAPI checks.
            let (selector, sealed) = Self::read_descriptor_selector(row)?;
            if selector.parent != *parent || previous_key.is_some_and(|key| key >= selector.key) {
                return Err(StoreError::CorruptEvidence);
            }
            let index_record = row.get_ref(8).map_err(db_error)?;
            match (index_record, selector.record) {
                (rusqlite::types::ValueRef::Null, None) => (),
                (rusqlite::types::ValueRef::Blob(token), Some(record)) if token == record => (),
                _ => return Err(StoreError::CorruptEvidence),
            }
            previous_key = Some(selector.key);
            scanned += 1;
            let fingerprint = Self::file_join_descriptor_fingerprint(
                fingerprint_prefix.clone(),
                &selector,
                sealed.len(),
            );
            let sorted = &memo.entries[..prefix_len];
            while sorted
                .get(memo_index)
                .is_some_and(|entry| entry.key < selector.key)
            {
                memo_index += 1;
            }
            let prior = sorted
                .get(memo_index)
                .filter(|entry| entry.key == selector.key)
                .map(|_| memo_index);
            let hit = prior
                .and_then(|index| memo.entries.get(index))
                .is_some_and(|entry| entry.fingerprint == fingerprint);
            let visible = selector.kind != EntryKind::Tombstone as i64;
            let wanted = if visible {
                selected
                    .iter()
                    .position(|token| selector.record == Some(*token))
            } else {
                None
            };
            // Selected names are still decoded from this row. Only unrelated
            // already-validated descriptor/name grammar work is memoized.
            let descriptor = if !hit || wanted.is_some() {
                Some(self.open_descriptor(&selector, sealed)?)
            } else {
                None
            };
            if !hit && visible {
                let name = &descriptor.as_ref().ok_or(StoreError::CorruptEvidence)?.name;
                // Original load_names parses EVERY visible name before
                // filtering by id; unmatched malformed suffixes must fail.
                super::namespace_file_store::record_name(name)?;
            }
            memo.remember(
                prior,
                ListedDescriptor {
                    key: selector.key,
                    fingerprint,
                    record_tag: file_join_record_tag(selector.record),
                    visible,
                    seen: true,
                },
            );
            if !visible {
                continue;
            }
            if visible_entries == limit {
                return Err(StoreError::ScanLimit);
            }
            visible_entries += 1;
            if let Some(index) = wanted {
                let names = &mut groups[index];
                let (id, _) = requests[index];
                let descriptor = descriptor.ok_or(StoreError::CorruptEvidence)?;
                let (actual, _) = super::namespace_file_store::record_name(&descriptor.name)?;
                if actual == id {
                    // The original grammar admits only intent, dispatch.lock
                    // and 128 distinct event names per id. A larger cursor
                    // result necessarily duplicates a token/name; cap output
                    // before an invalid duplicate cursor can grow it unbounded.
                    if names.len() >= super::namespace_file_store::MAX_FILE_EVENTS as usize + 2 {
                        return Err(StoreError::CorruptEvidence);
                    }
                    names.push(descriptor.name);
                }
            }
        }
        // Rows that left the scope must not count in later incremental calls.
        memo.entries.retain(|entry| entry.seen);
        memo.entries.sort_unstable_by_key(|entry| entry.key);
        Ok(groups
            .into_iter()
            .map(|mut names| {
                names.sort_unstable();
                super::ScopedFileJoinEntries {
                    names,
                    visible_entries,
                }
            })
            .collect())
    }

    fn file_join_descriptor_fingerprint(
        mut digest: Sha256,
        selector: &DescriptorSelector,
        sealed_len: usize,
    ) -> Token {
        digest.update(selector.key);
        digest.update(selector.parent);
        match selector.record {
            Some(record) => {
                digest.update([1]);
                digest.update(record);
            }
            None => digest.update([0; 33]),
        }
        digest.update(selector.object);
        digest.update(selector.kind.to_le_bytes());
        digest.update(selector.len.to_le_bytes());
        // read_descriptor_selector limits this to MAX_DESCRIPTOR (4096).
        digest.update((sealed_len as u64).to_le_bytes());
        digest.update(selector.sealed_digest);
        digest.finalize().into()
    }

    pub(super) fn selected_entries(
        &self,
        parent: &Token,
        id: &str,
        limit: usize,
    ) -> Result<Vec<String>, StoreError> {
        if !valid_record_id(id) {
            return Err(StoreError::Invalid);
        }
        self.list(parent, Some(id), limit)
    }

    fn list(
        &self,
        parent: &Token,
        id: Option<&str>,
        limit: usize,
    ) -> Result<Vec<String>, StoreError> {
        self.with_connection(|conn| self.list_in_connection(conn, parent, id, limit))
    }

    fn list_in_connection(
        &self,
        conn: &Connection,
        parent: &Token,
        id: Option<&str>,
        limit: usize,
    ) -> Result<Vec<String>, StoreError> {
        self.require_parent(conn, parent)?;
        let key = id.map(|id| self.record_token(parent, id));
        let mut statement = conn
            .prepare_cached(&format!(
                "SELECT {ENTRY_COLUMNS} FROM recovery_entries WHERE parent = ?1 {}",
                if key.is_some() {
                    "AND record_token = ?2"
                } else {
                    ""
                }
            ))
            .map_err(db_error)?;
        let mut rows = match &key {
            Some(key) => statement.query(params![parent.as_slice(), key.as_slice()]),
            None => statement.query([parent.as_slice()]),
        }
        .map_err(db_error)?;
        let mut names = Vec::new();
        let mut scanned = 0;
        // Full-history recovery supplies its own bounded scan allowance. Other
        // callers retain the ordinary limit, including for hidden tombstones.
        let physical_limit = limit
            .max(self.policy.max_entries)
            .min(quota::physical_entry_limit(self.policy));
        let limit = limit.min(physical_limit);
        while let Some(row) = rows.next().map_err(db_error)? {
            scanned += 1;
            if scanned > physical_limit {
                return Err(StoreError::ScanLimit);
            }
            let (selector, sealed) = Self::read_descriptor_selector(row)?;
            let name = self.open_descriptor(&selector, sealed)?.name;
            if selector.parent != *parent || id.is_some_and(|id| record_id(&name) != Some(id)) {
                return Err(StoreError::CorruptEvidence);
            }
            if selector.kind != EntryKind::Tombstone as i64 {
                if names.len() == limit {
                    return Err(StoreError::ScanLimit);
                }
                names.push(name);
            }
        }
        names.sort_unstable();
        Ok(names)
    }

    pub(super) fn insert_metadata(
        &self,
        parent: &Token,
        name: &str,
        bytes: &[u8],
    ) -> Result<Entry, StoreError> {
        validate_metadata_member(name, bytes)?;
        self.transaction_buckets(&[self.name_token(parent, name)], |conn| {
            self.insert_metadata_in_connection(conn, parent, name, bytes)
        })
    }

    /// Publish an optional finished stage and its new members in one commit.
    /// Each step runs the same checks, in the same order, as its own method.
    pub(super) fn publish_group(
        &self,
        parent: &Token,
        body: Option<(&str, &str, Token)>,
        members: &[NewMember<'_>],
    ) -> Result<Vec<Token>, StoreError> {
        if !(1..=4).contains(&members.len()) {
            return Err(StoreError::Invalid);
        }
        let mut touched = Vec::with_capacity(members.len() + 2);
        if let Some((stage, name, _)) = body {
            validate_publication(stage, name)?;
            touched.extend([
                self.name_token(parent, stage),
                self.name_token(parent, name),
            ]);
        }
        for member in members {
            let name = match member {
                NewMember::Metadata { name, sealed } => {
                    validate_metadata_member(name, sealed)?;
                    name
                }
                NewMember::Lock { name } => {
                    validate_lock_member(name)?;
                    name
                }
            };
            let token = self.name_token(parent, name);
            if touched.contains(&token) {
                return Err(StoreError::Invalid);
            }
            touched.push(token);
        }
        self.transaction_buckets(&touched, |conn| {
            if let Some((stage, name, object)) = body {
                self.publish_stage_in_connection(conn, parent, stage, name, &object)?;
            }
            members
                .iter()
                .map(|member| {
                    let entry = match member {
                        NewMember::Metadata { name, sealed } => {
                            self.insert_metadata_in_connection(conn, parent, name, sealed)?
                        }
                        NewMember::Lock { name } => {
                            self.insert_empty(conn, parent, name, EntryKind::Lock, fresh_bytes()?)?
                        }
                    };
                    Ok(entry.object)
                })
                .collect()
        })
    }

    fn insert_metadata_in_connection(
        &self,
        conn: &Connection,
        parent: &Token,
        name: &str,
        bytes: &[u8],
    ) -> Result<Entry, StoreError> {
        let descriptor = Descriptor {
            name: name.into(),
            object: fresh_bytes()?,
            kind: EntryKind::Metadata,
            len: bytes.len() as u64,
            digest: Sha256::digest(bytes).into(),
        };
        let key = self.name_token(parent, name);
        let (net_bytes, entries) = quota::entry_charge(conn, &key, descriptor.len)?;
        if entries == 0 {
            self.authenticate_capture_manifest(conn, parent, name, bytes)?;
        }
        check_usage(conn, self.policy, net_bytes, entries)?;
        self.insert(conn, parent, descriptor, Some(bytes))
    }

    pub(super) fn create_lock(&self, parent: &Token, name: &str) -> Result<Entry, StoreError> {
        validate_lock_member(name)?;
        self.transaction_buckets(&[self.name_token(parent, name)], |conn| {
            self.insert_empty(conn, parent, name, EntryKind::Lock, fresh_bytes()?)
        })
    }

    fn insert_empty(
        &self,
        conn: &Connection,
        parent: &Token,
        name: &str,
        kind: EntryKind,
        object: Token,
    ) -> Result<Entry, StoreError> {
        let (bytes, entries) = quota::entry_charge(conn, &self.name_token(parent, name), 0)?;
        check_usage(conn, self.policy, bytes, entries)?;
        self.insert(
            conn,
            parent,
            Descriptor {
                name: name.into(),
                object,
                kind,
                len: 0,
                digest: [0; 32],
            },
            None,
        )
    }

    fn seal_descriptor(
        &self,
        parent: &Token,
        key: &Token,
        descriptor: &Descriptor,
    ) -> Result<Vec<u8>, StoreError> {
        let encoded =
            Zeroizing::new(serde_json::to_vec(descriptor).map_err(|_| StoreError::Invalid)?);
        let sealed = self
            .protector
            .seal(&self.descriptor_aad(parent, key), &encoded)
            .map_err(|_| StoreError::CorruptEvidence)?;
        if sealed.is_empty() || sealed.len() > MAX_DESCRIPTOR {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(sealed)
    }

    fn insert(
        &self,
        conn: &Connection,
        parent: &Token,
        descriptor: Descriptor,
        bytes: Option<&[u8]>,
    ) -> Result<Entry, StoreError> {
        validate_name(&descriptor.name)?;
        self.require_parent(conn, parent)?;
        let key = self.name_token(parent, &descriptor.name);
        if key == self.root || self.find_row(conn, &key)?.is_some() {
            return Err(StoreError::IncompleteEvidence);
        }
        let record = record_id(&descriptor.name).map(|id| self.record_token(parent, id));
        let sealed = self.seal_descriptor(parent, &key, &descriptor)?;
        let sealed_digest: Token = Sha256::digest(&sealed).into();
        conn.cached_execute(
            "INSERT INTO recovery_entries(token, parent, record_token, object_id,
             kind, byte_len, sealed_digest, sealed, metadata)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            params![
                key.as_slice(),
                parent.as_slice(),
                record.as_ref().map(|id| id.as_slice()),
                descriptor.object.as_slice(),
                descriptor.kind as i64,
                descriptor.len,
                sealed_digest.as_slice(),
                sealed,
                bytes
            ],
        )
        .map_err(db_error)?;
        Ok(Entry::new(key, descriptor))
    }

    /// Name a stage that its writer creates together with its first bytes.
    pub(super) fn new_stage_object(name: &str) -> Result<Token, StoreError> {
        validate_name(name)?;
        if !name.ends_with(".stage") {
            return Err(StoreError::Invalid);
        }
        fresh_bytes()
    }

    /// Run the next consecutive steps of one unpublished stage in one commit.
    pub(super) fn write_stage(
        &self,
        parent: &Token,
        name: &str,
        object: &Token,
        step: &StageStep<'_>,
    ) -> Result<(), StoreError> {
        validate_name(name)?;
        if !name.ends_with(".stage") {
            return Err(StoreError::Invalid);
        }
        let capture = name.strip_suffix(".body.stage");
        let run = |conn: &Connection| {
            if let Some(target) = step.begin {
                if let Some(id) = capture {
                    let target = target.ok_or(StoreError::Invalid)?;
                    self.authenticate_capture_stage(conn, parent, id, target)?;
                }
                self.insert_empty(conn, parent, name, EntryKind::Writing, *object)?;
                body::begin(conn, object)?;
            }
            if let Some((offset, ciphertext)) = step.append {
                self.require_stage(conn, parent, name, object, EntryKind::Writing)?;
                if let Some(id) = capture {
                    let end = offset
                        .checked_add(ciphertext.len() as u64)
                        .ok_or(StoreError::Quota)?;
                    self.check_capture_body_size(conn, parent, id, end)?;
                }
                let width = body::CHUNK_BYTES as u64;
                let prefix = (offset % width) as usize;
                if ciphertext.is_empty()
                    || ciphertext.len() > body::CAPTURE_BATCH_BYTES
                    || (prefix != 0
                        && (step.finish.is_some() || ciphertext.len() > body::CHUNK_BYTES - prefix))
                {
                    return Err(StoreError::Invalid);
                }
                // These are the same consecutive rows and per-row quota/CAS
                // checks. An interrupted transaction publishes none of the batch.
                let mut at = offset;
                for chunk in ciphertext.chunks(body::CHUNK_BYTES) {
                    body::append(conn, self.policy, object, at / width, at, chunk)?;
                    at = at
                        .checked_add(chunk.len() as u64)
                        .ok_or(StoreError::Quota)?;
                }
                if let Some((len, _)) = step.finish {
                    if at != len {
                        return Err(StoreError::CorruptEvidence);
                    }
                    // The writer re-read all earlier committed rows. Check
                    // every final row inside this transaction before sealing.
                    for (index, chunk) in
                        (offset / width..).zip(ciphertext.chunks(body::CHUNK_BYTES))
                    {
                        if body::read_chunk(conn, object, index, len)? != chunk {
                            return Err(StoreError::CorruptEvidence);
                        }
                    }
                }
            }
            if let Some((len, digest)) = step.finish {
                let entry = self.require_stage(conn, parent, name, object, EntryKind::Writing)?;
                if let Some(id) = capture {
                    self.check_capture_body_size(conn, parent, id, len)?;
                }
                body::finish(conn, object, len, digest)?;
                self.replace_stage(
                    conn,
                    parent,
                    &entry,
                    &Descriptor {
                        name: name.into(),
                        object: *object,
                        kind: EntryKind::Stage,
                        len,
                        digest: *digest,
                    },
                )?;
            }
            Ok(())
        };
        if step.begin.is_none() && step.finish.is_none() {
            // Only this unpublished ciphertext path bypasses a new authority
            // head. It cannot change a Writing body's roster identity or phase.
            return self.transact(None, run);
        }
        self.transaction_buckets(&[self.name_token(parent, name), *object], run)
    }

    pub(super) fn read_staging_chunk(
        &self,
        parent: &Token,
        name: &str,
        object: &Token,
        index: u64,
        len: u64,
    ) -> Result<Vec<u8>, StoreError> {
        self.with_connection(|conn| {
            self.require_stage(conn, parent, name, object, EntryKind::Writing)?;
            body::read_chunk(conn, object, index, len)
        })
    }

    pub(super) fn verify_body(
        &self,
        object: &Token,
        len: u64,
        digest: &Token,
    ) -> Result<(), StoreError> {
        self.with_connection(|conn| body::verify_finished(conn, object, len, digest))
    }

    pub(super) fn read_body_chunk(
        &self,
        object: &Token,
        index: u64,
        len: u64,
        digest: &Token,
    ) -> Result<Vec<u8>, StoreError> {
        self.with_connection(|conn| body::read_finished_chunk(conn, object, index, len, digest))
    }

    fn require_stage(
        &self,
        conn: &Connection,
        parent: &Token,
        name: &str,
        object: &Token,
        kind: EntryKind,
    ) -> Result<Entry, StoreError> {
        let entry = self
            .lookup_row(conn, parent, name)?
            .ok_or(StoreError::IncompleteEvidence)?;
        if entry.kind != kind || entry.object != *object {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(entry)
    }

    fn replace_stage(
        &self,
        conn: &Connection,
        parent: &Token,
        old: &Entry,
        new: &Descriptor,
    ) -> Result<(), StoreError> {
        let sealed = self.seal_descriptor(parent, &old.token, new)?;
        let sealed_digest: Token = Sha256::digest(&sealed).into();
        let changed = conn
            .cached_execute(
                "UPDATE recovery_entries SET kind = ?1, byte_len = ?2, sealed_digest = ?3, sealed = ?4
             WHERE token = ?5 AND object_id = ?6 AND kind = ?7",
                params![
                    new.kind as i64,
                    new.len,
                    sealed_digest.as_slice(),
                    sealed,
                    old.token.as_slice(),
                    old.object.as_slice(),
                    old.kind as i64
                ],
            )
            .map_err(db_error)?;
        if changed != 1 {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    }

    pub(super) fn publish_stage(
        &self,
        parent: &Token,
        stage: &str,
        final_name: &str,
        object: &Token,
    ) -> Result<(), StoreError> {
        validate_publication(stage, final_name)?;
        let stage_key = self.name_token(parent, stage);
        let final_key = self.name_token(parent, final_name);
        self.transaction_buckets(&[stage_key, final_key], |conn| {
            self.publish_stage_in_connection(conn, parent, stage, final_name, object)
        })
    }

    fn publish_stage_in_connection(
        &self,
        conn: &Connection,
        parent: &Token,
        stage: &str,
        final_name: &str,
        object: &Token,
    ) -> Result<(), StoreError> {
        let entry = self.require_stage(conn, parent, stage, object, EntryKind::Stage)?;
        body::verify_finished(conn, object, entry.len, &entry.digest)?;
        let (bytes, entries) = quota::entry_charge(conn, &self.name_token(parent, final_name), 0)?;
        check_usage(conn, self.policy, bytes, entries)?;
        self.replace_stage(
            conn,
            parent,
            &entry,
            &Descriptor {
                name: stage.into(),
                object: *object,
                kind: EntryKind::Tombstone,
                len: 0,
                digest: [0; 32],
            },
        )?;
        self.insert(
            conn,
            parent,
            Descriptor {
                name: final_name.into(),
                object: *object,
                kind: EntryKind::Body,
                len: entry.len,
                digest: entry.digest,
            },
            None,
        )?;
        Ok(())
    }
}

/// Consecutive steps of one unpublished stage, run in this order.
pub(super) struct StageStep<'a> {
    /// Create the stage row, bound to a capture target when it has one.
    pub(super) begin: Option<Option<crate::LocalFileIdentity>>,
    /// Offset and next bounded batch of consecutive ciphertext rows.
    pub(super) append: Option<(u64, &'a [u8])>,
    /// Final length and digest. A finishing append starts on a chunk boundary.
    pub(super) finish: Option<(u64, &'a Token)>,
}

fn validate_metadata_member(name: &str, bytes: &[u8]) -> Result<(), StoreError> {
    validate_name(name)?;
    if bytes.is_empty()
        || bytes.len() > META_LIMIT
        || name.ends_with(".stage")
        || name.ends_with(".lock")
        || name.ends_with(".reserve")
    {
        return Err(StoreError::Invalid);
    }
    Ok(())
}

fn validate_lock_member(name: &str) -> Result<(), StoreError> {
    validate_name(name)?;
    if !name.ends_with(".lock") {
        return Err(StoreError::Invalid);
    }
    Ok(())
}

fn validate_publication(stage: &str, final_name: &str) -> Result<(), StoreError> {
    validate_name(stage)?;
    validate_name(final_name)?;
    if stage.strip_suffix(".stage") != Some(final_name) {
        return Err(StoreError::Invalid);
    }
    Ok(())
}

fn check_metadata_length(entry: &Entry, limit: u64) -> Result<(), StoreError> {
    if entry.kind != EntryKind::Metadata
        || entry.len == 0
        || entry.len > limit.min(META_LIMIT as u64)
    {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(())
}

/// Caller has authenticated the descriptor and checked its size. Never
/// materialize a BLOB whose stored length differs from that descriptor.
fn load_metadata(conn: &Connection, entry: &Entry) -> Result<Vec<u8>, StoreError> {
    let bytes: Vec<u8> = conn
        .cached_row(
            "SELECT CASE WHEN length(metadata) = ?3 THEN metadata END
         FROM recovery_entries WHERE token = ?1 AND object_id = ?2 AND kind = 2 AND byte_len = ?3",
            params![entry.token.as_slice(), entry.object.as_slice(), entry.len],
            |row| row.get(0),
        )
        .map_err(db_error)?;
    if <Token>::from(Sha256::digest(&bytes)) != entry.digest {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(bytes)
}

pub(super) fn check_usage(
    conn: &Connection,
    policy: StorePolicy,
    added_bytes: u64,
    added_entries: usize,
) -> Result<(), StoreError> {
    check_physical_usage(
        quota::admission_usage(conn)?,
        policy,
        added_bytes,
        added_entries,
    )
}

fn check_physical_usage(
    (bytes, count): (u64, usize),
    policy: StorePolicy,
    added_bytes: u64,
    added_entries: usize,
) -> Result<(), StoreError> {
    if count
        .checked_add(added_entries)
        .is_none_or(|total| total > quota::physical_entry_limit(policy))
    {
        return Err(StoreError::ScanLimit);
    }
    if bytes
        .checked_add(added_bytes)
        .is_none_or(|total| total > policy.max_state_bytes)
    {
        return Err(StoreError::Quota);
    }
    Ok(())
}

pub(super) fn check_body_usage(
    conn: &Connection,
    policy: StorePolicy,
    object: &Token,
    added_bytes: u64,
) -> Result<(), StoreError> {
    check_usage(
        conn,
        policy,
        quota::body_charge(conn, object, added_bytes)?,
        0,
    )
}

impl Checkpoint {
    fn initial(store_id: &[u8; 16], roster: Token) -> Result<Self, StoreError> {
        Self::new(store_id, 1, None, roster)
    }

    fn successor(previous: Head, store_id: &[u8; 16], roster: Token) -> Result<Self, StoreError> {
        let generation = head_generation(&previous, store_id)?
            .checked_add(1)
            .ok_or(StoreError::IncompleteEvidence)?;
        Self::new(store_id, generation, Some(previous), roster)
    }

    fn new(
        store_id: &[u8; 16],
        generation: u64,
        previous: Option<Head>,
        roster: Token,
    ) -> Result<Self, StoreError> {
        let nonce = fresh_bytes()?;
        let mut current = [0; SQLITE_RECOVERY_HEAD_BYTES];
        current[..8].copy_from_slice(HEAD_MAGIC);
        current[8..24].copy_from_slice(store_id);
        current[24..32].copy_from_slice(&generation.to_le_bytes());
        let digest = head_commitment(&current, previous.as_ref(), &nonce, &roster);
        if digest == [0; 32] || previous.is_some_and(|head| head[32..] == digest) {
            return Err(StoreError::Io);
        }
        current[32..].copy_from_slice(&digest);
        Ok(Self {
            current,
            previous,
            roster,
            nonce,
        })
    }

    fn validate(self, store_id: &[u8; 16]) -> Result<Self, StoreError> {
        let generation = head_generation(&self.current, store_id)?;
        if self.nonce == [0; 32]
            || self.current[32..]
                != head_commitment(
                    &self.current,
                    self.previous.as_ref(),
                    &self.nonce,
                    &self.roster,
                )
        {
            return Err(StoreError::CorruptEvidence);
        }
        match self.previous {
            None if generation == 1 => Ok(self),
            Some(previous)
                if head_generation(&previous, store_id)?.checked_add(1) == Some(generation)
                    && previous[32..] != self.current[32..] =>
            {
                Ok(self)
            }
            _ => Err(StoreError::CorruptEvidence),
        }
    }

    fn verify_roster(self, roster: &roster::Roster) -> Result<(), StoreError> {
        measure_sqlite_roster(|| {
            if roster.digest() != self.roster {
                return Err(StoreError::CorruptEvidence);
            }
            Ok(())
        })
    }
}

fn head_commitment(head: &Head, previous: Option<&Head>, nonce: &Token, roster: &Token) -> Token {
    let mut digest = Sha256::new();
    digest.update(DOMAIN);
    digest.update(b"checkpoint-commitment\0");
    digest.update(&head[..32]);
    digest.update(previous.unwrap_or(&[0; SQLITE_RECOVERY_HEAD_BYTES]));
    digest.update(nonce);
    digest.update(roster);
    digest.finalize().into()
}

fn head_generation(head: &Head, store_id: &[u8; 16]) -> Result<u64, StoreError> {
    if &head[..8] != HEAD_MAGIC || &head[8..24] != store_id || head[32..] == [0; 32] {
        return Err(StoreError::CorruptEvidence);
    }
    let generation = u64::from_le_bytes(
        head[24..32]
            .try_into()
            .map_err(|_| StoreError::CorruptEvidence)?,
    );
    if generation == 0 {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(generation)
}

fn checkpoint_aad(context: &Token, store_id: &[u8; 16]) -> Vec<u8> {
    [DOMAIN, b"checkpoint\0", context, store_id].concat()
}

fn seal_checkpoint(
    protector: &dyn EditRecordProtector,
    aad: &[u8],
    checkpoint: Checkpoint,
) -> Result<Vec<u8>, StoreError> {
    let mut plain = [0; 192];
    plain[..64].copy_from_slice(&checkpoint.current);
    if let Some(previous) = checkpoint.previous {
        plain[64..128].copy_from_slice(&previous);
    }
    plain[128..160].copy_from_slice(&checkpoint.roster);
    plain[160..].copy_from_slice(&checkpoint.nonce);
    let sealed = protector
        .seal(aad, &plain)
        .map_err(|_| StoreError::CorruptEvidence)?;
    if sealed.is_empty() || sealed.len() > MAX_DESCRIPTOR {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(sealed)
}

fn read_checkpoint(
    conn: &Connection,
    protector: &dyn EditRecordProtector,
    aad: &[u8],
    store_id: &[u8; 16],
) -> Result<Checkpoint, StoreError> {
    let sealed = read_sealed_checkpoint(conn)?;
    let plain = Zeroizing::new(
        protector
            .open(aad, &sealed)
            .map_err(|_| StoreError::CorruptEvidence)?,
    );
    if plain.len() != 192 {
        return Err(StoreError::CorruptEvidence);
    }
    let previous: Head = plain[64..128]
        .try_into()
        .map_err(|_| StoreError::CorruptEvidence)?;
    Checkpoint {
        current: plain[..64]
            .try_into()
            .map_err(|_| StoreError::CorruptEvidence)?,
        previous: (previous != [0; SQLITE_RECOVERY_HEAD_BYTES]).then_some(previous),
        roster: plain[128..160]
            .try_into()
            .map_err(|_| StoreError::CorruptEvidence)?,
        nonce: plain[160..]
            .try_into()
            .map_err(|_| StoreError::CorruptEvidence)?,
    }
    .validate(store_id)
}

fn read_sealed_checkpoint(conn: &Connection) -> Result<Vec<u8>, StoreError> {
    conn.cached_row(
        "SELECT sealed FROM recovery_checkpoint WHERE id = 1 AND length(sealed) BETWEEN 1 AND 4096",
        [],
        |row| row.get(0),
    )
    .map_err(db_error)
}

fn advance_witness(
    witness: &dyn SqliteRecoveryWitness,
    context: &Token,
    expected: Option<&Head>,
    next: &Head,
) -> Result<(), StoreError> {
    let actual = measure_sqlite(|| witness.compare_exchange_and_readback(context, expected, next))
        .map_err(|_| StoreError::PublicationUncertain)?;
    if actual != *next {
        return Err(StoreError::PublicationUncertain);
    }
    Ok(())
}

fn verify_checkpoint_on_open(
    witness: &dyn SqliteRecoveryWitness,
    context: &Token,
    store_id: &[u8; 16],
    checkpoint: Checkpoint,
) -> Result<(), StoreError> {
    let expected = witness.load_existing(context)?;
    head_generation(&expected, store_id)?;
    if expected == checkpoint.current {
        return Ok(());
    }
    // The only automatic catch-up is a transaction that committed in SQLite
    // before its external CAS completed. The owner never returned success for
    // that authority change. Its exact authenticated parent, store ID and
    // generation were checked before this CAS. Older files, unrelated successors
    // and an existing database without any witness are held for investigation.
    if checkpoint.previous == Some(expected) {
        return advance_witness(witness, context, Some(&expected), &checkpoint.current);
    }
    Err(StoreError::IncompleteEvidence)
}

fn total_changes(conn: &Connection) -> Result<u64, StoreError> {
    conn.cached_row("SELECT total_changes()", [], |row| row.get(0))
        .map_err(db_error)
}

fn create_schema(
    conn: &Connection,
    protector: &dyn EditRecordProtector,
    aad: &[u8],
    context: &Token,
) -> Result<(), StoreError> {
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate).map_err(db_error)?;
    if read_pragma(&tx, "application_id")? != 0
        || read_pragma(&tx, "user_version")? != 0
        || tx
            .query_row("SELECT 1 FROM sqlite_schema LIMIT 1", [], |_| Ok(()))
            .optional()
            .map_err(db_error)?
            .is_some()
    {
        return Err(StoreError::CorruptEvidence);
    }
    tx.execute_batch(SCHEMA).map_err(db_error)?;
    body::initialize(&tx)?;
    import::initialize(&tx)?;
    quota::initialize(&tx)?;
    tx.pragma_update(None, "application_id", APPLICATION_ID)
        .map_err(db_error)?;
    tx.pragma_update(None, "user_version", VERSION)
        .map_err(db_error)?;
    let store_id = fresh_bytes::<16>()?;
    let mut secret = Zeroizing::new([0; 32]);
    getrandom::fill(&mut *secret).map_err(|_| StoreError::Io)?;
    if *secret == [0; 32] {
        return Err(StoreError::Io);
    }
    let mut plaintext = Zeroizing::new([0u8; 80]);
    plaintext[..16].copy_from_slice(&store_id);
    plaintext[16..48].copy_from_slice(&*secret);
    plaintext[48..].copy_from_slice(&schema_digest(&tx)?);
    let sealed = protector
        .seal(aad, &*plaintext)
        .map_err(|_| StoreError::CorruptEvidence)?;
    if sealed.is_empty() || sealed.len() > MAX_DESCRIPTOR {
        return Err(StoreError::CorruptEvidence);
    }
    tx.execute(
        "INSERT INTO recovery_header(id, sealed) VALUES (1, ?1)",
        [sealed],
    )
    .map_err(db_error)?;
    let checkpoint_aad = checkpoint_aad(context, &store_id);
    let roster = roster::Roster::read(&tx)?;
    let initial = measure_sqlite_roster(|| Checkpoint::initial(&store_id, roster.digest()))?;
    let sealed = seal_checkpoint(protector, &checkpoint_aad, initial)?;
    tx.execute(
        "INSERT INTO recovery_checkpoint(id, sealed) VALUES (1, ?1)",
        [sealed],
    )
    .map_err(db_error)?;
    tx.commit().map_err(|_| StoreError::PublicationUncertain)?;
    if !matches!(read_checkpoint(conn, protector, &checkpoint_aad, &store_id), Ok(actual) if actual == initial)
    {
        return Err(StoreError::PublicationUncertain);
    }
    Ok(())
}

fn verify_schema(
    conn: &Connection,
    protector: &dyn EditRecordProtector,
    aad: &[u8],
) -> Result<([u8; 16], Zeroizing<Token>), StoreError> {
    if read_pragma(conn, "application_id")? != APPLICATION_ID
        || read_pragma(conn, "user_version")? != VERSION
    {
        return Err(StoreError::CorruptEvidence);
    }
    let schema = schema_digest(conn)?;
    let sealed = read_sealed_header(conn)?;
    let plain = Zeroizing::new(
        protector
            .open(aad, &sealed)
            .map_err(|_| StoreError::CorruptEvidence)?,
    );
    if plain.len() != 80 || plain[48..] != schema {
        return Err(StoreError::CorruptEvidence);
    }
    let mut store_id = [0; 16];
    store_id.copy_from_slice(&plain[..16]);
    let mut secret = Zeroizing::new([0; 32]);
    secret.copy_from_slice(&plain[16..48]);
    if store_id == [0; 16] || *secret == [0; 32] {
        return Err(StoreError::CorruptEvidence);
    }
    Ok((store_id, secret))
}

fn read_sealed_header(conn: &Connection) -> Result<Vec<u8>, StoreError> {
    conn.cached_row(
        "SELECT sealed FROM recovery_header WHERE id = 1 AND length(sealed) BETWEEN 1 AND 4096",
        [],
        |row| row.get(0),
    )
    .map_err(db_error)
}

/// Run related reads under one shared file lock and one database view.
fn read_snapshot<T>(
    conn: &Connection,
    run: impl FnOnce(&Connection) -> Result<T, StoreError>,
) -> Result<T, StoreError> {
    let snapshot =
        Transaction::new_unchecked(conn, TransactionBehavior::Deferred).map_err(db_error)?;
    let value = run(&snapshot)?;
    snapshot.commit().map_err(db_error)?;
    Ok(value)
}

fn read_pragma(conn: &Connection, name: &str) -> Result<u32, StoreError> {
    conn.cached_row(&format!("PRAGMA main.{name}"), [], |row| row.get(0))
        .map_err(db_error)
}

fn require_data_version(conn: &Connection, expected: u32) -> Result<(), StoreError> {
    // This indicator is only comparable on the same connection. The native
    // lease serializes trusted owners. A foreign SQLite commit invalidates
    // cached untouched buckets instead of silently blessing a fresh baseline.
    if data_version(conn)? != expected {
        return Err(StoreError::IncompleteEvidence);
    }
    Ok(())
}

fn data_version(conn: &Connection) -> Result<u32, StoreError> {
    conn.prepare_cached("PRAGMA main.data_version")
        .map_err(db_error)?
        .query_row([], |row| row.get(0))
        .map_err(db_error)
}

fn schema_digest(conn: &Connection) -> Result<Token, StoreError> {
    let mut statement = conn.prepare_cached(
        "SELECT type, name, tbl_name, coalesce(sql, '') FROM sqlite_schema ORDER BY type, name LIMIT 33",
    ).map_err(db_error)?;
    let mut rows = statement.query([]).map_err(db_error)?;
    let mut digest = Sha256::new();
    let mut count = 0;
    let mut header_table = false;
    while let Some(row) = rows.next().map_err(db_error)? {
        count += 1;
        if count > 32 {
            return Err(StoreError::CorruptEvidence);
        }
        let kind = row
            .get_ref(0)
            .map_err(db_error)?
            .as_str()
            .map_err(|_| StoreError::CorruptEvidence)?;
        let name = row
            .get_ref(1)
            .map_err(db_error)?
            .as_str()
            .map_err(|_| StoreError::CorruptEvidence)?;
        match kind {
            "table" | "index" => (),
            "trigger" if quota::is_usage_trigger(name) => (),
            "view" if quota::is_usage_view(name) => (),
            _ => return Err(StoreError::CorruptEvidence),
        }
        if kind == "table" && name == "recovery_header" {
            header_table = true;
        }
        for column in 0..4 {
            let field = row
                .get_ref(column)
                .map_err(db_error)?
                .as_str()
                .map_err(|_| StoreError::CorruptEvidence)?;
            if field.len() > 8192 {
                return Err(StoreError::CorruptEvidence);
            }
            digest.update((field.len() as u64).to_le_bytes());
            digest.update(field.as_bytes());
        }
    }
    if !header_table {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(digest.finalize().into())
}

fn fresh_bytes<const N: usize>() -> Result<[u8; N], StoreError> {
    let mut value = [0; N];
    getrandom::fill(&mut value).map_err(|_| StoreError::Io)?;
    if value == [0; N] {
        return Err(StoreError::Io);
    }
    Ok(value)
}

fn token(secret: &Token, label: &[u8], fields: &[&[u8]]) -> Token {
    let mut mac = Hmac::<Sha256>::new_from_slice(secret).expect("HMAC accepts any key length");
    mac.update(DOMAIN);
    mac.update(label);
    for field in fields {
        mac.update(&(field.len() as u64).to_le_bytes());
        mac.update(field);
    }
    mac.finalize().into_bytes().into()
}

fn validate_name(name: &str) -> Result<(), StoreError> {
    if name.is_empty()
        || name.len() > MAX_ENTRY_NAME
        || name.ends_with('.')
        || !name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
    {
        return Err(StoreError::Invalid);
    }
    Ok(())
}

fn record_id(name: &str) -> Option<&str> {
    let (id, _) = name.split_once('.')?;
    valid_record_id(id).then_some(id)
}

fn valid_record_id(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub(super) fn db_error(error: rusqlite::Error) -> StoreError {
    match error {
        rusqlite::Error::SqliteFailure(error, _) => match error.code {
            ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked => StoreError::Busy,
            ErrorCode::DiskFull => StoreError::Quota,
            ErrorCode::DatabaseCorrupt
            | ErrorCode::NotADatabase
            | ErrorCode::ConstraintViolation
            | ErrorCode::TypeMismatch => StoreError::CorruptEvidence,
            _ => StoreError::Io,
        },
        rusqlite::Error::QueryReturnedNoRows => StoreError::IncompleteEvidence,
        rusqlite::Error::InvalidColumnType(..)
        | rusqlite::Error::IntegralValueOutOfRange(..)
        | rusqlite::Error::FromSqlConversionFailure(..) => StoreError::CorruptEvidence,
        _ => StoreError::Io,
    }
}
