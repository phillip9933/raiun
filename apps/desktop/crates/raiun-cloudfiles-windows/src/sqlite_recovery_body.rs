//! Durable, bounded storage for already sealed snapshot containers. Container
//! authentication and scope binding remain the responsibility of the codec.

use super::sqlite_recovery_namespace::{
    CachedStatements, RecoveryNamespace, StageStep, check_body_usage, db_error,
};
use super::{StageWrite, StoreError, StorePolicy};
use rusqlite::{Connection, OptionalExtension, params, types::ValueRef};
use sha2::{Digest, Sha256};
use std::{
    io::{self, Read, Seek, SeekFrom, Write},
    sync::{Arc, Mutex},
};

pub(super) const CHUNK_BYTES: usize = 1024 * 1024;
const CHUNK_LEN: u64 = CHUNK_BYTES as u64;
// Bound transient encrypted input, independently of file size. The on-disk
// chunk size, checksums and the caller's explicit flush boundary do not change.
pub(super) const CAPTURE_BATCH_BYTES: usize = 8 * CHUNK_BYTES;

pub(super) fn initialize(db: &Connection) -> Result<(), StoreError> {
    db.execute_batch(&format!(
        "CREATE TABLE recovery_bodies (
            id BLOB PRIMARY KEY CHECK(length(id) = 32),
            byte_len INTEGER NOT NULL DEFAULT 0 CHECK(byte_len >= 0),
            digest BLOB CHECK(digest IS NULL OR (length(digest) = 32 AND byte_len > 0))
        ) STRICT, WITHOUT ROWID;
        CREATE TABLE recovery_body_chunks (
            body_id BLOB NOT NULL REFERENCES recovery_bodies(id),
            chunk_index INTEGER NOT NULL CHECK(chunk_index >= 0),
            ciphertext BLOB NOT NULL CHECK(length(ciphertext) BETWEEN 1 AND {CHUNK_BYTES}),
            digest BLOB NOT NULL CHECK(length(digest) = 32),
            PRIMARY KEY(body_id, chunk_index)
        ) STRICT;"
    ))
    .map_err(db_error)
}

pub(super) fn census(db: &Connection, max_bodies: usize) -> Result<(usize, u64), StoreError> {
    let (bodies, valid, bytes): (usize, usize, u64) = db
        .query_row(
            "SELECT count(*), count(valid_len), coalesce(sum(valid_len), 0) FROM (
                SELECT CASE WHEN typeof(byte_len) = 'integer' AND byte_len >= 0 THEN byte_len END
                       AS valid_len FROM recovery_bodies LIMIT ?1
             )",
            [max_bodies.checked_add(1).ok_or(StoreError::ScanLimit)?],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .map_err(db_error)?;
    if bodies > max_bodies || bodies != valid {
        return Err(StoreError::CorruptEvidence);
    }
    Ok((bodies, bytes))
}

pub(super) fn begin(db: &Connection, id: &[u8; 32]) -> Result<(), StoreError> {
    require_transaction(db)?;
    db.cached_execute(
        "INSERT INTO recovery_bodies(id) VALUES (?1)",
        [id.as_slice()],
    )
    .map_err(db_error)?;
    Ok(())
}

/// Immutable full blocks and one unfinished tail. An explicit flush may
/// commit a short tail, which the same writer can extend on its next write.
pub(super) fn append(
    db: &Connection,
    policy: StorePolicy,
    id: &[u8; 32],
    index: u64,
    offset: u64,
    ciphertext: &[u8],
) -> Result<(), StoreError> {
    require_transaction(db)?;
    let prefix = (offset % CHUNK_LEN) as usize;
    if index != offset / CHUNK_LEN
        || ciphertext.is_empty()
        || ciphertext.len() > CHUNK_BYTES - prefix
    {
        return Err(StoreError::Invalid);
    }
    let added = ciphertext.len() as u64;
    let next = offset.checked_add(added).ok_or(StoreError::Quota)?;
    let index = sql_len(index)?;
    check_body_usage(db, policy, id, added)?;
    let updated = db.cached_execute(
        "UPDATE recovery_bodies SET byte_len = ?3 WHERE id = ?1 AND byte_len = ?2 AND digest IS NULL",
        params![id.as_slice(), sql_len(offset)?, sql_len(next)?],
    ).map_err(db_error)?;
    if updated != 1 {
        return Err(StoreError::IncompleteEvidence);
    }
    if prefix == 0 {
        let digest = sha256(ciphertext);
        db.cached_execute(
            "INSERT INTO recovery_body_chunks(body_id, chunk_index, ciphertext, digest)
             VALUES (?1, ?2, ?3, ?4)",
            params![id.as_slice(), index, ciphertext, digest.as_slice()],
        )
        .map_err(db_error)?;
    } else {
        let mut chunk = load_chunk(db, id, index, prefix)?;
        chunk.extend_from_slice(ciphertext);
        let digest = sha256(&chunk);
        let changed = db
            .cached_execute(
                "UPDATE recovery_body_chunks SET ciphertext = ?3, digest = ?4
             WHERE body_id = ?1 AND chunk_index = ?2",
                params![id.as_slice(), index, chunk, digest.as_slice()],
            )
            .map_err(db_error)?;
        if changed != 1 {
            return Err(StoreError::CorruptEvidence);
        }
    }
    Ok(())
}

/// The writer validates the stored ciphertext before calling this CAS. The
/// namespace commits the stage state and the body descriptor together.
pub(super) fn finish(
    db: &Connection,
    id: &[u8; 32],
    len: u64,
    hash: &[u8; 32],
) -> Result<(), StoreError> {
    require_transaction(db)?;
    if len == 0 {
        return Err(StoreError::IncompleteEvidence);
    }
    let (count, last): (i64, Option<i64>) = db
        .cached_row(
            "SELECT COUNT(*), MAX(chunk_index) FROM recovery_body_chunks WHERE body_id = ?1",
            [id.as_slice()],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .map_err(db_error)?;
    let expected_last = sql_len((len - 1) / CHUNK_LEN)?;
    if count != expected_last + 1 || last != Some(expected_last) {
        return Err(StoreError::CorruptEvidence);
    }
    let changed = db.cached_execute(
        "UPDATE recovery_bodies SET digest = ?3 WHERE id = ?1 AND byte_len = ?2 AND digest IS NULL",
        params![id.as_slice(), sql_len(len)?, hash.as_slice()],
    ).map_err(db_error)?;
    if changed != 1 {
        return Err(StoreError::IncompleteEvidence);
    }
    Ok(())
}

pub(super) fn verify_finished(
    db: &Connection,
    id: &[u8; 32],
    len: u64,
    hash: &[u8; 32],
) -> Result<(), StoreError> {
    if len == 0 {
        return Err(StoreError::CorruptEvidence);
    }
    let matches: bool = db
        .cached_row(
            "SELECT EXISTS(SELECT 1 FROM recovery_bodies WHERE id = ?1 AND byte_len = ?2 AND digest = ?3)",
            params![id.as_slice(), sql_len(len)?, hash.as_slice()],
            |row| row.get(0),
        )
        .map_err(db_error)?;
    if !matches {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(())
}

/// Measure retained ciphertext without opening it as a finished snapshot.
pub(super) fn writing_len(db: &Connection, id: &[u8; 32], maximum: u64) -> Result<u64, StoreError> {
    let len: u64 = db
        .cached_row(
            "SELECT byte_len FROM recovery_bodies WHERE id = ?1 AND digest IS NULL",
            [id.as_slice()],
            |row| row.get(0),
        )
        .map_err(db_error)?;
    if len > maximum {
        return Err(StoreError::CorruptEvidence);
    }
    let chunks = len.div_ceil(CHUNK_LEN);
    let mut statement = db
        .prepare_cached(
            "SELECT chunk_index, length(ciphertext) FROM recovery_body_chunks
             WHERE body_id = ?1 ORDER BY chunk_index LIMIT ?2",
        )
        .map_err(db_error)?;
    let mut rows = statement
        .query(params![id.as_slice(), sql_len(chunks + 1)?])
        .map_err(db_error)?;
    let mut remaining = len;
    for index in 0..chunks {
        let row = rows
            .next()
            .map_err(db_error)?
            .ok_or(StoreError::CorruptEvidence)?;
        let actual_index: u64 = row.get(0).map_err(db_error)?;
        let actual_len: u64 = row.get(1).map_err(db_error)?;
        let expected_len = remaining.min(CHUNK_LEN);
        if actual_index != index || actual_len != expected_len {
            return Err(StoreError::CorruptEvidence);
        }
        remaining -= expected_len;
    }
    if rows.next().map_err(db_error)?.is_some() {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(len)
}

fn sql_len(len: u64) -> Result<i64, StoreError> {
    i64::try_from(len).map_err(|_| StoreError::Quota)
}

fn require_transaction(db: &Connection) -> Result<(), StoreError> {
    if db.is_autocommit() {
        return Err(StoreError::Invalid);
    }
    Ok(())
}

fn sha256(bytes: &[u8]) -> [u8; 32] {
    Sha256::digest(bytes).into()
}

pub(super) fn read_chunk(
    db: &Connection,
    id: &[u8; 32],
    index: u64,
    len: u64,
) -> Result<Vec<u8>, StoreError> {
    load_chunk(db, id, sql_len(index)?, chunk_size(index, len)?)
}

fn chunk_size(index: u64, len: u64) -> Result<usize, StoreError> {
    let offset = index
        .checked_mul(CHUNK_LEN)
        .ok_or(StoreError::CorruptEvidence)?;
    let remaining = len.checked_sub(offset).ok_or(StoreError::CorruptEvidence)?;
    if remaining == 0 {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(remaining.min(CHUNK_LEN) as usize)
}

fn decode_chunk(row: &rusqlite::Row<'_>, expected: usize) -> rusqlite::Result<Option<Vec<u8>>> {
    let (ValueRef::Blob(bytes), ValueRef::Blob(digest)) = (row.get_ref(0)?, row.get_ref(1)?) else {
        return Ok(None);
    };
    Ok((bytes.len() == expected && sha256(bytes).as_slice() == digest).then(|| bytes.to_vec()))
}

/// Bind the chunk to the exact finished descriptor in the same SQLite read.
/// Staging reads do not have a final digest and use load_chunk separately.
pub(super) fn read_finished_chunk(
    db: &Connection,
    id: &[u8; 32],
    index: u64,
    len: u64,
    digest: &[u8; 32],
) -> Result<Vec<u8>, StoreError> {
    let expected = chunk_size(index, len)?;
    db.cached_row(
        "SELECT c.ciphertext, c.digest FROM recovery_bodies AS b
         JOIN recovery_body_chunks AS c ON c.body_id = b.id
         WHERE b.id = ?1 AND b.byte_len = ?2 AND b.digest = ?3
         AND c.chunk_index = ?4 AND length(c.ciphertext) = ?5 AND length(c.digest) = 32",
        params![
            id.as_slice(),
            sql_len(len)?,
            digest.as_slice(),
            sql_len(index)?,
            expected as i64
        ],
        |row| decode_chunk(row, expected),
    )
    .optional()
    .map_err(db_error)?
    .flatten()
    .ok_or(StoreError::CorruptEvidence)
}

fn load_chunk(
    db: &Connection,
    id: &[u8; 32],
    index: i64,
    expected: usize,
) -> Result<Vec<u8>, StoreError> {
    // Reject bad lengths before asking SQLite to materialize the BLOB column.
    db.cached_row(
        "SELECT ciphertext, digest FROM recovery_body_chunks
         WHERE body_id = ?1 AND chunk_index = ?2 AND length(ciphertext) = ?3 AND length(digest) = 32",
        params![id.as_slice(), index, expected as i64],
        |row| decode_chunk(row, expected),
    )
    .optional()
    .map_err(db_error)?
    .flatten()
    .ok_or(StoreError::CorruptEvidence)
}

struct StageState {
    /// The stage row does not exist yet; its first commit creates it.
    begin: Option<Option<crate::LocalFileIdentity>>,
    pending: Vec<u8>,
    len: u64,
    digest: Sha256,
    status: StageStatus,
}

enum StageStatus {
    Writing,
    Finished,
    Failed(StoreError),
}

pub(super) struct BodyStage {
    namespace: Arc<RecoveryNamespace>,
    parent: [u8; 32],
    name: String,
    id: [u8; 32],
    batch_bytes: usize,
    state: Mutex<StageState>,
}

impl BodyStage {
    /// The first commit creates this fresh, unreadable stage with its bytes.
    pub(super) fn new(
        namespace: Arc<RecoveryNamespace>,
        parent: [u8; 32],
        name: String,
        id: [u8; 32],
        target: Option<crate::LocalFileIdentity>,
    ) -> Self {
        Self {
            namespace,
            parent,
            name,
            id,
            batch_bytes: if target.is_some() {
                CAPTURE_BATCH_BYTES
            } else {
                CHUNK_BYTES
            },
            state: Mutex::new(StageState {
                begin: Some(target),
                pending: Vec::new(),
                len: 0,
                digest: Sha256::new(),
                status: StageStatus::Writing,
            }),
        }
    }

    fn flush_pending(&self, state: &mut StageState) -> Result<(), StoreError> {
        if state.pending.is_empty() {
            return Ok(());
        }
        let next = state
            .len
            .checked_add(state.pending.len() as u64)
            .ok_or(StoreError::Quota)?;
        self.namespace.write_stage(
            &self.parent,
            &self.name,
            &self.id,
            &StageStep {
                begin: state.begin,
                append: Some((state.len, state.pending.as_slice())),
                finish: None,
            },
        )?;
        state.begin = None;
        state.len = next;
        state.digest.update(&state.pending);
        state.pending.clear();
        Ok(())
    }

    fn finish(&self, state: &mut StageState) -> Result<(), StoreError> {
        if !state.len.is_multiple_of(CHUNK_LEN) {
            // An explicit flush already committed part of this block.
            self.flush_pending(state)?;
        }
        let stored = state.len;
        let len = stored
            .checked_add(state.pending.len() as u64)
            .ok_or(StoreError::Quota)?;
        if len == 0 {
            return Err(StoreError::IncompleteEvidence);
        }
        // The final batch commits together with the finished state.
        state.digest.update(&state.pending);
        let expected: [u8; 32] = state.digest.clone().finalize().into();
        let mut observed = Sha256::new();
        for index in 0..stored.div_ceil(CHUNK_LEN) {
            // Re-read the durable bytes one indexed chunk at a time. Each
            // read drops the connection lock before the next so it does not
            // hold up other stages for an entire multi-GiB snapshot.
            let chunk = self.namespace.read_staging_chunk(
                &self.parent,
                &self.name,
                &self.id,
                index,
                stored,
            )?;
            observed.update(chunk);
        }
        observed.update(&state.pending);
        let observed: [u8; 32] = observed.finalize().into();
        if observed != expected {
            return Err(StoreError::CorruptEvidence);
        }
        self.namespace.write_stage(
            &self.parent,
            &self.name,
            &self.id,
            &StageStep {
                begin: state.begin,
                append: (!state.pending.is_empty()).then_some((stored, state.pending.as_slice())),
                finish: Some((len, &expected)),
            },
        )?;
        state.begin = None;
        state.len = len;
        state.pending.clear();
        Ok(())
    }
}

impl Write for BodyStage {
    fn write(&mut self, input: &[u8]) -> io::Result<usize> {
        let mut state = self
            .state
            .lock()
            .map_err(|_| io::Error::other(StoreError::Io))?;
        match state.status {
            StageStatus::Writing => (),
            StageStatus::Finished => return Err(io::Error::other(StoreError::Invalid)),
            StageStatus::Failed(error) => return Err(io::Error::other(error)),
        }
        // After an explicit partial flush finish that same row separately.
        let offset = (state.len % CHUNK_LEN) as usize;
        let capacity = if offset == 0 {
            self.batch_bytes
        } else {
            CHUNK_BYTES - offset
        };
        let count = (capacity - state.pending.len()).min(input.len());
        if count == 0 {
            return Ok(0);
        }
        state.pending.extend_from_slice(&input[..count]);
        if state.pending.len() == capacity {
            self.flush_pending(&mut state)
                .inspect_err(|error| state.status = StageStatus::Failed(*error))
                .map_err(io::Error::other)?;
        }
        Ok(count)
    }

    fn flush(&mut self) -> io::Result<()> {
        let mut state = self
            .state
            .lock()
            .map_err(|_| io::Error::other(StoreError::Io))?;
        match state.status {
            StageStatus::Finished => return Ok(()),
            StageStatus::Failed(error) => return Err(io::Error::other(error)),
            StageStatus::Writing => (),
        }
        self.flush_pending(&mut state)
            .inspect_err(|error| state.status = StageStatus::Failed(*error))
            .map_err(io::Error::other)
    }
}

impl StageWrite for BodyStage {
    fn sync(&self) -> Result<(), StoreError> {
        let mut state = self.state.lock().map_err(|_| StoreError::Io)?;
        match state.status {
            StageStatus::Finished => return Ok(()),
            StageStatus::Failed(error) => return Err(error),
            StageStatus::Writing => (),
        }
        let result = self.finish(&mut state);
        state.status = match result {
            Ok(()) => StageStatus::Finished,
            Err(error) => StageStatus::Failed(error),
        };
        result
    }
}

pub(super) struct BodyReader {
    namespace: Arc<RecoveryNamespace>,
    id: [u8; 32],
    len: u64,
    digest: [u8; 32],
    position: u64,
    cached: Option<(u64, Vec<u8>)>,
    sequential: Option<Sha256>,
    failed: bool,
}

impl BodyReader {
    pub(super) fn new(
        namespace: Arc<RecoveryNamespace>,
        id: [u8; 32],
        len: u64,
        digest: [u8; 32],
    ) -> Result<Self, StoreError> {
        let reader = Self {
            namespace,
            id,
            len,
            digest,
            position: 0,
            cached: None,
            sequential: Some(Sha256::new()),
            failed: false,
        };
        reader.verify()?;
        Ok(reader)
    }

    pub(super) fn verify(&self) -> Result<(), StoreError> {
        if self.failed {
            return Err(StoreError::CorruptEvidence);
        }
        self.namespace.verify_body(&self.id, self.len, &self.digest)
    }
}

impl Read for BodyReader {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if self.failed {
            return Err(io::Error::other(StoreError::CorruptEvidence));
        }
        if output.is_empty() {
            return Ok(0);
        }
        if self.position == self.len {
            self.verify().map_err(io::Error::other)?;
            return Ok(0);
        }
        let index = self.position / CHUNK_LEN;
        if self
            .cached
            .as_ref()
            .is_none_or(|(cached, _)| *cached != index)
        {
            let chunk = self
                .namespace
                .read_body_chunk(&self.id, index, self.len, &self.digest);
            match chunk {
                Ok(chunk) => self.cached = Some((index, chunk)),
                Err(error) => {
                    self.failed = true;
                    return Err(io::Error::other(error));
                }
            }
        }
        let (_, chunk) = self
            .cached
            .as_ref()
            .ok_or_else(|| io::Error::other(StoreError::CorruptEvidence))?;
        let start = (self.position % CHUNK_LEN) as usize;
        let count = (chunk.len() - start).min(output.len());
        let bytes = &chunk[start..start + count];
        let next = self.position + count as u64;
        if let Some(digest) = self.sequential.as_mut() {
            digest.update(bytes);
            if next == self.len {
                let observed: [u8; 32] = digest.finalize_reset().into();
                if observed != self.digest {
                    self.failed = true;
                    return Err(io::Error::other(StoreError::CorruptEvidence));
                }
            }
        }
        // Checksums detect storage inconsistency. The snapshot codec still
        // verifies the authenticated container, including after seeks.
        output[..count].copy_from_slice(bytes);
        self.position = next;
        Ok(count)
    }
}

impl Seek for BodyReader {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        if self.failed {
            return Err(io::Error::other(StoreError::CorruptEvidence));
        }
        let next = match from {
            SeekFrom::Start(offset) => i128::from(offset),
            SeekFrom::Current(delta) => i128::from(self.position) + i128::from(delta),
            SeekFrom::End(delta) => i128::from(self.len) + i128::from(delta),
        };
        if !(0..=i128::from(self.len)).contains(&next) {
            return Err(io::Error::other(StoreError::Invalid));
        }
        let next = next as u64;
        if next != self.position {
            self.sequential = (next == 0).then(Sha256::new);
            self.position = next;
        }
        Ok(next)
    }
}
