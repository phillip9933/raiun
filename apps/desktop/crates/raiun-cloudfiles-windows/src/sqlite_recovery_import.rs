//! Import into an empty side database. This does not select a runtime,
//! retire evidence, or authorize sending any of the imported records.
use super::*;
use crate::recovery_compaction_export::{SqliteImportPlan, SqliteImportRow};
use crate::recovery_pack_entries::{BlobPurpose, EntryPath, EntryValue};
use crate::recovery_state::RecoveryStateRoot;
use crate::streamed_store::V2_STORE_ROOT;
use crate::streamed_store::recovery_history_index::SqliteImportDisposition;
use raiun_control_windows::{DpapiSessionStore, PinnedDirectory, PinnedFileIdentity};
use std::collections::BTreeMap;

const IMPORT_MAGIC: &[u8] = b"RAIUSQI2";
const IMPORT_SIZE: usize = IMPORT_MAGIC.len() + 84 + 4 * 32 + 2 * 8;

pub(super) fn initialize(conn: &Connection) -> Result<(), StoreError> {
    conn.execute_batch(
        "CREATE TABLE recovery_import (
            id INTEGER PRIMARY KEY CHECK(id=1),
            sealed BLOB NOT NULL CHECK(length(sealed) BETWEEN 1 AND 4096)
        ) STRICT;",
    )
    .map_err(db_error)
}

fn provenance(plan: &SqliteImportPlan) -> Result<Vec<u8>, StoreError> {
    let (visible, hidden) = plan.expected_content();
    let root = EntryPath::root().child(V2_STORE_ROOT)?;
    let original_root = plan
        .rows()
        .find(|entry| entry.path() == &root)
        .ok_or(StoreError::IncompleteEvidence)?;
    let mut record = Vec::new();
    record.extend_from_slice(IMPORT_MAGIC);
    record.extend_from_slice(&plan.source_head());
    record.extend_from_slice(&original_root.object_id());
    record.extend_from_slice(&plan.state_context().owner_context_digest());
    record.extend_from_slice(&visible.digest);
    record.extend_from_slice(&visible.rows.to_le_bytes());
    record.extend_from_slice(&(hidden as u64).to_le_bytes());
    let mut obligations = Sha256::new();
    obligations.update(b"raiun/recovery-sqlite/import-reservations/v1\0");
    for snapshot in plan.snapshots() {
        obligations.update(snapshot.scope_key.as_bytes());
        obligations.update(snapshot.record_id.as_bytes());
        obligations.update(snapshot.generation.to_le_bytes());
        obligations.update(snapshot.reserved_bytes.to_le_bytes());
        obligations.update(snapshot.content_len.to_le_bytes());
        obligations.update([snapshot.disposition as u8]);
        match snapshot.body {
            Some((suffix, size)) => {
                obligations.update([1]);
                obligations.update((suffix.len() as u64).to_le_bytes());
                obligations.update(suffix.as_bytes());
                obligations.update(size.to_le_bytes());
            }
            None => obligations.update([0]),
        }
    }
    record.extend_from_slice(&obligations.finalize());
    Ok(record)
}

impl RecoveryNamespace {
    /// Scope, owner and physical source directory must all match the original
    /// verified store. A side database gets its own random store identity.
    pub(crate) fn import_context(plan: &SqliteImportPlan) -> Token {
        Self::import_context_for(plan.state_context())
    }

    pub(in crate::streamed_store) fn import_context_for(
        context: crate::recovery_journal::JournalContext,
    ) -> Token {
        let state = context.original_state();
        let mut digest = Sha256::new();
        digest.update(DOMAIN);
        digest.update(b"packed-import-context\0");
        digest.update(context.scope_digest());
        digest.update(context.owner_context_digest());
        digest.update(state.volume_serial.to_le_bytes());
        digest.update(state.file_index.to_le_bytes());
        digest.finalize().into()
    }

    fn import_aad(&self) -> Vec<u8> {
        [DOMAIN, b"import\0", &self.context, &self.store_id].concat()
    }

    /// Existing-only check of versioned, liability-bearing import provenance.
    pub(in crate::streamed_store) fn verify_activated_provenance(
        &self,
        original_head: &[u8; 84],
    ) -> Result<(), StoreError> {
        self.verify_root()?;
        self.with_connection(|conn| {
            let sealed: Vec<u8> = conn.query_row(
                "SELECT sealed FROM recovery_import WHERE id=1 AND length(sealed) BETWEEN 1 AND 4096",
                [], |row| row.get(0),
            ).map_err(db_error)?;
            let plain = self.protector.open(&self.import_aad(), &sealed)
                .map_err(|_| StoreError::CorruptEvidence)?;
            if plain.len() != IMPORT_SIZE || !plain.starts_with(IMPORT_MAGIC)
                || &plain[IMPORT_MAGIC.len()..IMPORT_MAGIC.len() + original_head.len()] != original_head
            {
                return Err(StoreError::IncompleteEvidence);
            }
            Ok(())
        })
    }

    pub(crate) fn import_side_db(&self, plan: &SqliteImportPlan) -> Result<(), StoreError> {
        let root = EntryPath::root().child(V2_STORE_ROOT)?;
        if self.context != Self::import_context(plan) {
            return Err(StoreError::IncompleteEvidence);
        }
        let (bytes, entries) = import_usage(plan, &root)?;
        self.transaction(|conn| {
            let occupied: bool = conn
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM recovery_entries)
                         OR EXISTS(SELECT 1 FROM recovery_bodies)
                         OR EXISTS(SELECT 1 FROM recovery_body_chunks)
                         OR EXISTS(SELECT 1 FROM recovery_import)
                         OR EXISTS(SELECT 1 FROM recovery_obligations)",
                    [],
                    |row| row.get(0),
                )
                .map_err(db_error)?;
            if occupied {
                return Err(StoreError::IncompleteEvidence);
            }
            check_usage(conn, self.policy, bytes, entries)?;
            let mut directories = BTreeMap::new();
            let mut scratch = vec![0; body::CHUNK_BYTES];
            plan.visit(|path, object, row| {
                if path == &root {
                    if !matches!(row, SqliteImportRow::Directory)
                        || directories.insert(path.clone(), self.root).is_some()
                    {
                        return Err(StoreError::CorruptEvidence);
                    }
                    return Ok(());
                }
                let parent = parent_token(&directories, path)?;
                let entry = self.import_entry(conn, &parent, path, object, row, &mut scratch)?;
                if entry.kind == EntryKind::Directory {
                    directories.insert(path.clone(), entry.token);
                }
                Ok(())
            })?;
            self.import_obligations(conn, plan, &directories, true)?;
            check_usage(conn, self.policy, 0, 0)?;
            let (charged_bytes, charged_entries) = quota::admission_usage(conn)?;
            if charged_bytes > self.policy.max_state_bytes {
                return Err(StoreError::Quota);
            }
            if charged_entries > self.policy.max_entries {
                return Err(StoreError::ScanLimit);
            }
            self.verify_import_rows(conn, plan)?;
            let sealed = self
                .protector
                .seal(&self.import_aad(), &provenance(plan)?)
                .map_err(|_| StoreError::Io)?;
            conn.execute("INSERT INTO recovery_import VALUES(1, ?1)", [sealed])
                .map_err(db_error)?;
            plan.verify_source()
        })
    }

    fn import_entry(
        &self,
        conn: &Connection,
        parent: &Token,
        path: &EntryPath,
        object: Token,
        row: SqliteImportRow<'_>,
        scratch: &mut [u8],
    ) -> Result<Entry, StoreError> {
        let name = path.name().ok_or(StoreError::CorruptEvidence)?;
        let mut metadata = None;
        let (kind, len, digest) = match row {
            SqliteImportRow::Directory => (EntryKind::Directory, 0, [0; 32]),
            SqliteImportRow::EmptyLock => (EntryKind::Lock, 0, [0; 32]),
            SqliteImportRow::SealedMetadata(sealed) => {
                if sealed.is_empty() || sealed.len() > META_LIMIT {
                    return Err(StoreError::CorruptEvidence);
                }
                metadata = Some(sealed.to_vec());
                (
                    EntryKind::Metadata,
                    sealed.len() as u64,
                    Sha256::digest(sealed).into(),
                )
            }
            SqliteImportRow::Ciphertext {
                bytes,
                len,
                digest,
                purpose,
                unfinished,
            } => match purpose {
                BlobPurpose::ProtectedMetadata => {
                    if len == 0 || len > META_LIMIT as u64 {
                        return Err(StoreError::CorruptEvidence);
                    }
                    let mut data = vec![0; len as usize];
                    bytes.read_exact(&mut data).map_err(io_error)?;
                    metadata = Some(data);
                    (EntryKind::Metadata, len, digest)
                }
                BlobPurpose::ProtectedSnapshot => {
                    body::begin(conn, &object)?;
                    for (index, offset) in (0..len).step_by(body::CHUNK_BYTES).enumerate() {
                        let n = (len - offset).min(scratch.len() as u64) as usize;
                        bytes.read_exact(&mut scratch[..n]).map_err(io_error)?;
                        body::append(
                            conn,
                            self.policy,
                            &object,
                            index as u64,
                            offset,
                            &scratch[..n],
                        )?;
                    }
                    if unfinished {
                        return self.insert(
                            conn,
                            parent,
                            Descriptor {
                                name: name.to_owned(),
                                object,
                                kind: EntryKind::Writing,
                                len: 0,
                                digest: [0; 32],
                            },
                            None,
                        );
                    }
                    body::finish(conn, &object, len, &digest)?;
                    (
                        if name.ends_with(".stage") {
                            EntryKind::Stage
                        } else {
                            EntryKind::Body
                        },
                        len,
                        digest,
                    )
                }
                BlobPurpose::Retired => return Err(StoreError::CorruptEvidence),
            },
            SqliteImportRow::PublishedStage {
                destination,
                unfinished,
            } => {
                let final_name = name
                    .strip_suffix(".stage")
                    .ok_or(StoreError::CorruptEvidence)?;
                if destination.parent() != path.parent() || destination.name() != Some(final_name) {
                    return Err(StoreError::CorruptEvidence);
                }
                let final_entry = self
                    .lookup_row(conn, parent, final_name)?
                    .ok_or(StoreError::IncompleteEvidence)?;
                let kind = if unfinished {
                    EntryKind::Writing
                } else {
                    EntryKind::Body
                };
                if final_entry.kind != kind || final_entry.object != object {
                    return Err(StoreError::CorruptEvidence);
                }
                (EntryKind::Tombstone, 0, [0; 32])
            }
        };
        self.insert(
            conn,
            parent,
            Descriptor {
                name: name.to_owned(),
                object,
                kind,
                len,
                digest,
            },
            metadata.as_deref(),
        )
    }

    /// Independent destination bytes, names, identity, census and source
    /// freshness, including reservations hidden from ordinary Directory lists.
    fn verify_import_rows(
        &self,
        conn: &Connection,
        plan: &SqliteImportPlan,
    ) -> Result<(), StoreError> {
        let root = EntryPath::root().child(V2_STORE_ROOT)?;
        let mut directories = BTreeMap::new();
        let (mut entries, mut bodies, mut chunks) = (0u64, 0u64, 0u64);
        for source in plan.rows() {
            let path = source.path();
            if path == &root {
                if !matches!(source.value(), EntryValue::Directory) {
                    return Err(StoreError::CorruptEvidence);
                }
                directories.insert(path.clone(), self.root);
                continue;
            }
            let parent = parent_token(&directories, path)?;
            let name = path.name().ok_or(StoreError::Invalid)?;
            let entry = self
                .lookup_row(conn, &parent, name)?
                .ok_or(StoreError::IncompleteEvidence)?;
            if entry.object != source.object_id() {
                return Err(StoreError::CorruptEvidence);
            }
            let (kind, len, digest) = match source.value() {
                EntryValue::Directory => {
                    directories.insert(path.clone(), entry.token);
                    (EntryKind::Directory, 0, [0; 32])
                }
                EntryValue::EmptyLock => (EntryKind::Lock, 0, [0; 32]),
                EntryValue::PublishedStage { .. } => (EntryKind::Tombstone, 0, [0; 32]),
                EntryValue::InlineProtectedMetadata { sealed } => (
                    EntryKind::Metadata,
                    sealed.len() as u64,
                    Sha256::digest(sealed).into(),
                ),
                EntryValue::Blob { extent, purpose } => {
                    let kind = match purpose {
                        BlobPurpose::ProtectedMetadata => EntryKind::Metadata,
                        BlobPurpose::ProtectedSnapshot if plan.is_partial_body(path) => {
                            EntryKind::Writing
                        }
                        BlobPurpose::ProtectedSnapshot if name.ends_with(".stage") => {
                            EntryKind::Stage
                        }
                        BlobPurpose::ProtectedSnapshot => EntryKind::Body,
                        BlobPurpose::Retired => return Err(StoreError::CorruptEvidence),
                    };
                    (kind, extent.length(), extent.ciphertext_sha256())
                }
            };
            let descriptor = if kind == EntryKind::Writing {
                (kind, 0, [0; 32])
            } else {
                (kind, len, digest)
            };
            if (entry.kind, entry.len, entry.digest) != descriptor {
                return Err(StoreError::CorruptEvidence);
            }
            if kind == EntryKind::Metadata {
                if len == 0 || len > META_LIMIT as u64 {
                    return Err(StoreError::CorruptEvidence);
                }
                let bytes: Vec<u8> = conn.query_row(
                    "SELECT metadata FROM recovery_entries WHERE token=?1 AND length(metadata)=?2",
                    params![entry.token.as_slice(), len],
                    |row| row.get(0),
                ).map_err(db_error)?;
                if Token::from(Sha256::digest(bytes)) != digest {
                    return Err(StoreError::CorruptEvidence);
                }
            }
            if matches!(
                kind,
                EntryKind::Stage | EntryKind::Body | EntryKind::Writing
            ) {
                if kind == EntryKind::Writing {
                    if body::writing_len(conn, &entry.object, len)? != len {
                        return Err(StoreError::CorruptEvidence);
                    }
                } else {
                    body::verify_finished(conn, &entry.object, len, &digest)?;
                }
                let mut actual = Sha256::new();
                let count = len.div_ceil(body::CHUNK_BYTES as u64);
                for index in 0..count {
                    actual.update(body::read_chunk(conn, &entry.object, index, len)?);
                }
                if Token::from(actual.finalize()) != digest {
                    return Err(StoreError::CorruptEvidence);
                }
                bodies += 1;
                chunks = chunks.checked_add(count).ok_or(StoreError::ScanLimit)?;
            }
            entries += 1;
        }
        let actual: (u64, u64, u64) = conn
            .query_row(
                "SELECT (SELECT count(*) FROM recovery_entries),
                    (SELECT count(*) FROM recovery_bodies),
                    (SELECT count(*) FROM recovery_body_chunks)",
                [],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .map_err(db_error)?;
        if actual != (entries, bodies, chunks) {
            return Err(StoreError::CorruptEvidence);
        }
        self.import_obligations(conn, plan, &directories, false)?;
        quota::verify_census(conn, self.policy)
    }

    /// Recreate or verify the full held census from independently decoded
    /// original reservations. The final body identity is joined by exact path.
    fn import_obligations(
        &self,
        conn: &Connection,
        plan: &SqliteImportPlan,
        directories: &BTreeMap<EntryPath, Token>,
        create: bool,
    ) -> Result<(), StoreError> {
        let root = EntryPath::root().child(V2_STORE_ROOT)?;
        let mut expected = 0usize;
        for snapshot in plan.snapshots() {
            if snapshot.disposition == SqliteImportDisposition::FileJoinCompleted {
                continue;
            }
            expected += 1;
            let parent = directories
                .get(&root.child(&snapshot.scope_key)?)
                .ok_or(StoreError::IncompleteEvidence)?;
            let record = &snapshot.record_id;
            let reserve = self
                .lookup_row(conn, parent, &format!("{record}.reserve"))?
                .filter(|entry| entry.kind == EntryKind::Metadata)
                .ok_or(StoreError::IncompleteEvidence)?;
            let body = snapshot
                .body
                .map(|(suffix, _)| {
                    let kind = if snapshot.disposition == SqliteImportDisposition::Unfinished {
                        EntryKind::Writing
                    } else {
                        EntryKind::Body
                    };
                    self.lookup_row(conn, parent, &format!("{record}.{suffix}"))?
                        .filter(|entry| entry.kind == kind)
                        .map(|entry| entry.object)
                        .ok_or(StoreError::IncompleteEvidence)
                })
                .transpose()?;
            if create {
                self.backfill_capture_obligation(
                    conn,
                    parent,
                    record,
                    &reserve,
                    snapshot.reserved_bytes,
                    snapshot.content_len,
                    body,
                )?;
            }
            let exact: bool = conn
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM recovery_obligations
                 WHERE token=?1 AND object_id=?2 AND bytes=?3 AND entries=?4 AND content_len=?5)",
                    params![
                        reserve.token.as_slice(),
                        reserve.object.as_slice(),
                        snapshot.reserved_bytes,
                        quota::CAPTURE_HELD_ENTRIES,
                        snapshot.content_len
                    ],
                    |row| row.get(0),
                )
                .map_err(db_error)?;
            if !exact {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        let count: usize = conn
            .query_row("SELECT count(*) FROM recovery_obligations", [], |row| {
                row.get(0)
            })
            .map_err(db_error)?;
        if count != expected {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(())
    }

    pub(crate) fn verify_side_db(
        self: &Arc<Self>,
        plan: &SqliteImportPlan,
    ) -> Result<(), StoreError> {
        if self.context != Self::import_context(plan) {
            return Err(StoreError::IncompleteEvidence);
        }
        plan.verify_source()?;
        self.verify_root()?;
        let head = self.lock_owner()?.head;
        self.with_connection(|conn| {
            let sealed: Vec<u8> = conn
                .query_row(
                    "SELECT sealed FROM recovery_import WHERE id=1 AND length(sealed) BETWEEN 1 AND 4096",
                    [],
                    |row| row.get(0),
                )
                .map_err(db_error)?;
            let actual = self.protector.open(&self.import_aad(), &sealed)
                .map_err(|_| StoreError::CorruptEvidence)?;
            if actual != provenance(plan)? {
                return Err(StoreError::IncompleteEvidence);
            }
            self.verify_import_rows(conn, plan)
        })?;
        let directory = crate::streamed_store::sqlite_recovery_directory::root(Arc::clone(self))?;
        let policy = plan.decode_policy();
        let mut budget = crate::streamed_store::DiscoveryBudget::new(policy);
        let decoded =
            crate::streamed_store::recovery_history_index::verify_sqlite_import_metadata_locked(
                directory,
                Arc::clone(&self.protector),
                policy,
                &mut budget,
            )?;
        if decoded.record_counts() != plan.decoded_record_counts()
            || decoded.into_sqlite_snapshots().as_slice() != plan.snapshots()
            || self.lock_owner()?.head != head
        {
            return Err(StoreError::IncompleteEvidence);
        }
        plan.verify_source()
    }
}

fn import_usage(plan: &SqliteImportPlan, root: &EntryPath) -> Result<(u64, usize), StoreError> {
    let mut root_present = false;
    let mut entries = 0usize;
    let mut bytes = 0u64;
    for row in plan.rows() {
        if row.path() == root {
            if root_present || !matches!(row.value(), EntryValue::Directory) {
                return Err(StoreError::CorruptEvidence);
            }
            root_present = true;
            continue;
        }
        let len = match row.value() {
            EntryValue::InlineProtectedMetadata { sealed } => sealed.len() as u64,
            EntryValue::Blob { extent, .. } => extent.length(),
            _ => 0,
        };
        entries = entries.checked_add(1).ok_or(StoreError::ScanLimit)?;
        bytes = bytes.checked_add(len).ok_or(StoreError::Quota)?;
    }
    if !root_present {
        return Err(StoreError::IncompleteEvidence);
    }
    Ok((bytes, entries))
}

/// Offline maintenance only. The caller retains the original pack's broker
/// exclusion and verified source plan throughout creation and independent reopen.
/// A failure leaves both the source and all newly created evidence in place.
pub(crate) fn import_and_reopen(
    source: &RecoveryStateRoot,
    plan: &SqliteImportPlan,
    storage: &DpapiSessionStore,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
) -> Result<(), StoreError> {
    policy.validate()?;
    source.verify_path().map_err(io_error)?;
    let original = source.identity();
    if original != plan.state_context().original_state() {
        return Err(StoreError::IncompleteEvidence);
    }
    plan.verify_source()?;
    let (bytes, entries) = import_usage(plan, &EntryPath::root().child(V2_STORE_ROOT)?)?;
    if entries > policy.max_entries {
        return Err(StoreError::ScanLimit);
    }
    if bytes > policy.max_state_bytes {
        return Err(StoreError::Quota);
    }
    let parent_path = source.path().parent().ok_or(StoreError::Invalid)?;
    let parent = PinnedDirectory::open(parent_path).map_err(io_error)?;
    // With rollback mode DELETE and temp storage MEMORY the new persistent
    // allocations are a DB plus its journal. This single transaction starts
    // from an empty schema, so its undo image covers the pre-import pages.
    // Existing retained files and backups on this volume reduce available_space.
    let max_db = bytes
        .checked_mul(2)
        .and_then(|n| n.checked_add((entries as u64).checked_mul(16 * 1024)?))
        .and_then(|n| n.checked_add(4 * 1024 * 1024))
        .ok_or(StoreError::Quota)?;
    let required = max_db
        .checked_add(1024 * 1024 * 1024)
        .ok_or(StoreError::Quota)?;
    if fs2::available_space(parent_path).map_err(io_error)? < required {
        return Err(StoreError::Quota);
    }
    if !storage
        .sqlite_recovery_checkpoint_absent(original)
        .map_err(io_error)?
    {
        return Err(StoreError::IncompleteEvidence);
    }
    let name = side_name(original);
    let name = OsStr::new(&name);
    let side = PrivateDirectory::create_new_under(&parent, name).map_err(io_error)?;
    let pinned_side = Arc::new(PrivateDirectory::open_under(&parent, name).map_err(io_error)?);
    let context = RecoveryNamespace::import_context(plan);
    let witness = Arc::new(
        storage
            .begin_sqlite_recovery_checkpoint(original, context)
            .map_err(io_error)?,
    );
    {
        let namespace = RecoveryNamespace::open_new(
            side,
            Arc::clone(&pinned_side),
            policy,
            Arc::clone(&protector),
            context,
            witness,
        )?;
        namespace.with_connection(|conn| {
            let page_size: u64 = conn
                .query_row("PRAGMA page_size", [], |row| row.get(0))
                .map_err(db_error)?;
            let original_pages = u64::from(read_pragma(conn, "page_count")?);
            let available = fs2::available_space(parent_path).map_err(io_error)?;
            let needed = original_pages
                .checked_mul(page_size)
                .and_then(|schema| schema.checked_mul(2))
                .and_then(|undo| undo.checked_add(required))
                .ok_or(StoreError::Quota)?;
            if available < needed {
                return Err(StoreError::Quota);
            }
            let pages = max_db.checked_div(page_size).ok_or(StoreError::Invalid)?;
            let applied: u64 = conn
                .query_row(&format!("PRAGMA max_page_count={pages}"), [], |row| {
                    row.get(0)
                })
                .map_err(db_error)?;
            if applied == 0 || applied > pages {
                return Err(StoreError::Quota);
            }
            Ok(())
        })?;
        namespace.import_side_db(plan)?;
    }
    verify_existing_side_import(source, plan, storage, protector, policy)
}

pub(in crate::streamed_store) fn side_name(original: PinnedFileIdentity) -> String {
    format!(
        "raiun-recovery-sqlite-{:x}-{:x}",
        original.volume_serial, original.file_index
    )
}

/// One-shot maintenance before account or file-save workers start. The agent
/// owns its normal broker lock for the whole call. No registry format switch.
pub fn precheck_sqlite_recovery(
    storage: &DpapiSessionStore,
    protector: Arc<crate::DpapiEditRecordProtector>,
    persistence: Arc<dyn crate::RecoveryJournalWitnessPersistence>,
    policy: StorePolicy,
    verify_existing: bool,
) -> Result<(), StoreError> {
    if storage.local_edit_state_directory() != protector.local_state_directory() {
        return Err(StoreError::IncompleteEvidence);
    }
    let source =
        crate::recovery_pack_runtime::open_state_root(storage.local_edit_state_directory(), true)?;
    let protector: Arc<dyn EditRecordProtector> = protector;
    let plan = crate::recovery_compaction_export::plan_sqlite_import(
        Arc::clone(&source),
        Arc::clone(&protector),
        policy,
        persistence,
    )?;
    if verify_existing {
        verify_existing_side_import(&source, &plan, storage, protector, policy)
    } else {
        import_and_reopen(&source, &plan, storage, protector, policy)
    }
}

/// Also used when the import commit succeeded but the process stopped before
/// it completed verification. No new files are seeded and an empty or partial
/// import cannot pass the source provenance, rows and semantic decoder checks.
pub(crate) fn verify_existing_side_import(
    source: &RecoveryStateRoot,
    plan: &SqliteImportPlan,
    storage: &DpapiSessionStore,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
) -> Result<(), StoreError> {
    open_verified_side_import(source, plan, storage, protector, policy).map(drop)
}

pub(in crate::streamed_store) fn open_verified_side_import(
    source: &RecoveryStateRoot,
    plan: &SqliteImportPlan,
    storage: &DpapiSessionStore,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
) -> Result<Arc<RecoveryNamespace>, StoreError> {
    plan.verify_source()?;
    source.verify_path().map_err(io_error)?;
    let original = source.identity();
    if original != plan.state_context().original_state() {
        return Err(StoreError::IncompleteEvidence);
    }
    let parent = PinnedDirectory::open(source.path().parent().ok_or(StoreError::Invalid)?)
        .map_err(io_error)?;
    let name = side_name(original);
    let side = PrivateDirectory::open_under(&parent, OsStr::new(&name)).map_err(io_error)?;
    let pinned_side =
        Arc::new(PrivateDirectory::open_under(&parent, OsStr::new(&name)).map_err(io_error)?);
    let context = RecoveryNamespace::import_context(plan);
    let witness = Arc::new(
        storage
            .open_sqlite_recovery_checkpoint(original, context)
            .map_err(io_error)?,
    );
    let reopened =
        RecoveryNamespace::open_existing(side, pinned_side, policy, protector, context, witness)?;
    reopened.with_connection(|conn| {
        conn.execute_batch("PRAGMA main.query_only=ON")
            .map_err(db_error)?;
        if read_pragma(conn, "query_only")? != 1 {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    })?;
    reopened.verify_side_db(plan)?;
    source.verify_path().map_err(io_error)?;
    reopened.with_connection(|conn| {
        conn.execute_batch("PRAGMA main.query_only=OFF")
            .map_err(db_error)?;
        if read_pragma(conn, "query_only")? != 0 {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    })?;
    Ok(reopened)
}

fn parent_token(
    directories: &BTreeMap<EntryPath, Token>,
    path: &EntryPath,
) -> Result<Token, StoreError> {
    directories
        .get(&path.parent().ok_or(StoreError::CorruptEvidence)?)
        .copied()
        .ok_or(StoreError::IncompleteEvidence)
}
