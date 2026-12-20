//! Ordered SHA-256 commitment to a fixed partition of the authority row set.
//! Only the live bucket digests are cached. Payload bytes are verified on use.

use super::{StoreError, Token, db_error};
use crate::recovery_checkpoint_timing::measure_sqlite_roster;
use raiun_core::windows_recovery_policy::MAX_STATE_ENTRIES_LIMIT;
use rusqlite::{Connection, Row, params, types::ValueRef};
use sha2::{Digest, Sha256};

const DOMAIN: &[u8] = b"raiun/recovery-sqlite/authority-roster/v2\0";
const BUCKETS: usize = 256;

#[derive(Clone, Eq, PartialEq)]
pub(super) struct Roster {
    buckets: [Token; BUCKETS],
    import: Token,
}

#[derive(Clone, Copy)]
pub(super) enum Touched<'a> {
    Keys(&'a [Token]),
    All,
}

impl Roster {
    pub(super) fn read(conn: &Connection) -> Result<Self, StoreError> {
        measure_sqlite_roster(|| Self::read_all(conn))
    }

    fn read_all(conn: &Connection) -> Result<Self, StoreError> {
        let buckets = read_buckets(conn, None)?
            .try_into()
            .map_err(|_| StoreError::CorruptEvidence)?;
        Ok(Self {
            buckets,
            import: digest_import(conn)?,
        })
    }

    /// Only All can change the import singleton, used by the audited bulk
    /// importer. Normal operations supply both old and new affected keys.
    pub(super) fn refresh(
        &self,
        conn: &Connection,
        touched: Touched<'_>,
    ) -> Result<Self, StoreError> {
        measure_sqlite_roster(|| {
            let Touched::Keys(keys) = touched else {
                return Self::read_all(conn);
            };
            let mut result = self.clone();
            let mut visited = [false; BUCKETS];
            for key in keys {
                let prefix = key[0];
                let index = usize::from(prefix);
                if !visited[index] {
                    result.buckets[index] = read_buckets(conn, Some(prefix))?
                        .pop()
                        .ok_or(StoreError::CorruptEvidence)?;
                    visited[index] = true;
                }
            }
            Ok(result)
        })
    }

    pub(super) fn digest(&self) -> Token {
        let mut digest = Sha256::new();
        digest.update(DOMAIN);
        digest.update(b"root\0");
        for bucket in &self.buckets {
            digest.update(bucket);
        }
        digest.update(self.import);
        digest.finalize().into()
    }
}

/// Selected lookups use secondary indexes. Prove on open that those indexes
/// agree with the primary table before trusting either for recovery discovery.
pub(super) fn validate_selection_indexes(conn: &Connection) -> Result<(), StoreError> {
    measure_sqlite_roster(|| {
        let mut statement = conn
            .prepare("PRAGMA main.integrity_check('recovery_entries')")
            .map_err(db_error)?;
        let mut rows = statement.query([]).map_err(db_error)?;
        let row = rows
            .next()
            .map_err(db_error)?
            .ok_or(StoreError::CorruptEvidence)?;
        if row.get_ref(0).map_err(db_error)?.as_str().ok() != Some("ok")
            || rows.next().map_err(db_error)?.is_some()
        {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(())
    })
}

fn read_buckets(conn: &Connection, prefix: Option<u8>) -> Result<Vec<Token>, StoreError> {
    let entries = read_table(conn, Table::Entries, prefix)?;
    let bodies = read_table(conn, Table::Bodies, prefix)?;
    let obligations = read_table(conn, Table::Obligations, prefix)?;
    Ok(entries
        .into_iter()
        .zip(bodies)
        .zip(obligations)
        .map(|((entries, bodies), obligations)| {
            let mut digest = Sha256::new();
            digest.update(DOMAIN);
            digest.update(b"bucket\0");
            digest.update(entries);
            digest.update(bodies);
            digest.update(obligations);
            digest.finalize().into()
        })
        .collect())
}

#[derive(Clone, Copy)]
enum Table {
    Entries,
    Bodies,
    Obligations,
}

impl Table {
    fn sql(self, range: bool) -> &'static str {
        // WITHOUT ROWID tables are keyed by the primary tree. Explicitly
        // disallow secondary indexes, including any that fail to cover the
        // authoritative primary records. The range uses the primary key.
        match (self, range) {
            (Self::Entries, false) => "SELECT token, parent, record_token, object_id, kind, byte_len, sealed_digest
                FROM recovery_entries NOT INDEXED ORDER BY token",
            (Self::Entries, true) => "SELECT token, parent, record_token, object_id, kind, byte_len, sealed_digest
                FROM recovery_entries NOT INDEXED WHERE token >= ?1 AND token < ?2 ORDER BY token",
            (Self::Bodies, false) => "SELECT id, byte_len, digest
                FROM recovery_bodies NOT INDEXED ORDER BY id",
            (Self::Bodies, true) => "SELECT id, byte_len, digest
                FROM recovery_bodies NOT INDEXED WHERE id >= ?1 AND id < ?2 ORDER BY id",
            (Self::Obligations, false) => "SELECT token, object_id, bytes, entries, content_len,
                stage_token, final_token, manifest_token, manifest_stage_token
                FROM recovery_obligations NOT INDEXED ORDER BY token",
            (Self::Obligations, true) => "SELECT token, object_id, bytes, entries, content_len,
                stage_token, final_token, manifest_token, manifest_stage_token
                FROM recovery_obligations NOT INDEXED WHERE token >= ?1 AND token < ?2 ORDER BY token",
        }
    }

    fn update(self, row: &Row<'_>, digest: &mut Sha256) -> Result<(), StoreError> {
        match self {
            Self::Entries => {
                digest.update(field(row, 1)?);
                match row.get_ref(2).map_err(db_error)? {
                    ValueRef::Null => digest.update([0; 33]),
                    _ => {
                        digest.update([1]);
                        digest.update(field(row, 2)?);
                    }
                }
                digest.update(field(row, 3)?);
                let kind: i64 = row.get(4).map_err(db_error)?;
                if !(0..=6).contains(&kind) {
                    return Err(StoreError::CorruptEvidence);
                }
                digest.update([kind as u8]);
                let len: u64 = row.get(5).map_err(db_error)?;
                digest.update(len.to_le_bytes());
                digest.update(field(row, 6)?);
            }
            Self::Bodies => {
                let len: u64 = row.get(1).map_err(db_error)?;
                match row.get_ref(2).map_err(db_error)? {
                    // A staged append changes only non-authoritative length
                    // and ciphertext. It must not change the roster.
                    ValueRef::Null => digest.update([0; 41]),
                    _ if len > 0 => {
                        digest.update([1]);
                        digest.update(len.to_le_bytes());
                        digest.update(field(row, 2)?);
                    }
                    _ => return Err(StoreError::CorruptEvidence),
                }
            }
            Self::Obligations => {
                digest.update(field(row, 1)?);
                for column in 2..5 {
                    let value: u64 = row.get(column).map_err(db_error)?;
                    digest.update(value.to_le_bytes());
                }
                for column in 5..9 {
                    digest.update(field(row, column)?);
                }
            }
        }
        Ok(())
    }
}

fn read_table(
    conn: &Connection,
    table: Table,
    prefix: Option<u8>,
) -> Result<Vec<Token>, StoreError> {
    let mut statement = conn
        .prepare_cached(table.sql(prefix.is_some()))
        .map_err(db_error)?;
    let bounds = prefix.map(Bounds::new);
    let mut rows = match &bounds {
        Some(bounds) => statement.query(params![&bounds.lower[..], bounds.upper()]),
        None => statement.query([]),
    }
    .map_err(db_error)?;
    let first = prefix.unwrap_or(0);
    let last = prefix.unwrap_or(u8::MAX);
    let mut buckets: Vec<_> = (first..=last)
        .map(|prefix| {
            let mut digest = Sha256::new();
            digest.update(DOMAIN);
            digest.update([table as u8, prefix]);
            (digest, 0u64)
        })
        .collect();
    let mut last_key = None;
    let mut total = 0;
    // A terminal upload retains multiple original entries in the witnessed
    // roster. Each receipt still has just one body and no open obligation.
    let row_limit = match table {
        Table::Entries => crate::streamed_store::HISTORY_SCAN_ENTRIES_CEILING,
        Table::Bodies | Table::Obligations => MAX_STATE_ENTRIES_LIMIT,
    };
    while let Some(row) = rows.next().map_err(db_error)? {
        let key = field(row, 0)?;
        if key == [0; 32] || last_key.is_some_and(|last| last >= key) {
            return Err(StoreError::CorruptEvidence);
        }
        last_key = Some(key);
        total += 1;
        if total > row_limit {
            return Err(StoreError::ScanLimit);
        }
        let index = key[0]
            .checked_sub(first)
            .ok_or(StoreError::CorruptEvidence)?;
        let (digest, count) = buckets
            .get_mut(usize::from(index))
            .ok_or(StoreError::CorruptEvidence)?;
        digest.update(key);
        table.update(row, digest)?;
        *count += 1;
    }
    Ok(buckets
        .into_iter()
        .map(|(mut digest, count)| {
            digest.update(count.to_le_bytes());
            digest.finalize().into()
        })
        .collect())
}

struct Bounds {
    lower: Token,
    upper: [u8; 33],
    upper_len: usize,
}

impl Bounds {
    fn new(prefix: u8) -> Self {
        let mut lower = [0; 32];
        lower[0] = prefix;
        let (upper, upper_len) = if let Some(next) = prefix.checked_add(1) {
            let mut upper = [0; 33];
            upper[0] = next;
            (upper, 32)
        } else {
            // A longer all-ones BLOB sorts after all 32-byte keys.
            ([u8::MAX; 33], 33)
        };
        Self {
            lower,
            upper,
            upper_len,
        }
    }

    fn upper(&self) -> &[u8] {
        &self.upper[..self.upper_len]
    }
}

fn digest_import(conn: &Connection) -> Result<Token, StoreError> {
    let mut statement = conn
        .prepare_cached(
            "SELECT id, CASE WHEN length(sealed) BETWEEN 1 AND 4096 THEN sealed END
             FROM recovery_import",
        )
        .map_err(db_error)?;
    let mut rows = statement.query([]).map_err(db_error)?;
    let mut digest = Sha256::new();
    digest.update(DOMAIN);
    digest.update(b"import\0");
    if let Some(row) = rows.next().map_err(db_error)? {
        if row.get::<_, i64>(0).map_err(db_error)? != 1 {
            return Err(StoreError::CorruptEvidence);
        }
        let bytes = match row.get_ref(1).map_err(db_error)? {
            ValueRef::Blob(bytes) if !bytes.is_empty() => bytes,
            _ => return Err(StoreError::CorruptEvidence),
        };
        digest.update([1]);
        digest.update(Sha256::digest(bytes));
        if rows.next().map_err(db_error)?.is_some() {
            return Err(StoreError::CorruptEvidence);
        }
    } else {
        digest.update([0]);
    }
    Ok(digest.finalize().into())
}

fn field(row: &Row<'_>, index: usize) -> Result<Token, StoreError> {
    row.get_ref(index)
        .map_err(db_error)?
        .as_blob()
        .map_err(|_| StoreError::CorruptEvidence)?
        .try_into()
        .map_err(|_| StoreError::CorruptEvidence)
}
