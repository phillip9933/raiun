//! Logical usage accounting. Mutations charge the same transaction as their
//! namespace row or stored ciphertext. The counter covers committed bytes and
//! entries, including incomplete stages and tombstones for published names.
//! Capture liabilities are held separately from committed logical usage.

use super::{CachedStatements, body, db_error, fresh_bytes};
use super::{
    Descriptor, Entry, EntryKind, Head, META_LIMIT, OwnerState, RecoveryNamespace, StoreError,
    StorePolicy, Token, require_data_version, roster,
};
use crate::streamed_store::{
    SealedCaptureReservation, decode_reservation_record, decode_scope_catalog, open_manifest,
    packed_body_bound, reservation_bound, valid_id,
};
use crate::{EditJournalScope, LocalFileIdentity};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

// The existing capture precheck reserves seven names: two scope entries, the
// reserve itself, and four stage/final body/manifest names. The first three
// are actual rows by the time this obligation is created.
pub(super) const CAPTURE_HELD_ENTRIES: usize = 4;

const SCHEMA: &str = "
    CREATE TABLE recovery_usage (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        entries INTEGER NOT NULL CHECK (entries >= 0),
        metadata_bytes INTEGER NOT NULL CHECK (metadata_bytes >= 0),
        body_bytes INTEGER NOT NULL CHECK (body_bytes >= 0),
        held_bytes INTEGER NOT NULL CHECK (held_bytes >= 0),
        held_entries INTEGER NOT NULL CHECK (held_entries >= 0)
    ) STRICT;
    INSERT INTO recovery_usage VALUES (1, 0, 0, 0, 0, 0);
    CREATE TABLE recovery_obligations (
        token BLOB PRIMARY KEY CHECK (length(token) = 32) REFERENCES recovery_entries(token),
        object_id BLOB NOT NULL CHECK (length(object_id) = 32),
        bytes INTEGER NOT NULL CHECK (bytes > 0),
        entries INTEGER NOT NULL CHECK (entries > 0),
        content_len INTEGER NOT NULL CHECK (content_len >= 0),
        stage_token BLOB NOT NULL CHECK (length(stage_token) = 32),
        final_token BLOB NOT NULL CHECK (length(final_token) = 32),
        manifest_token BLOB NOT NULL CHECK (length(manifest_token) = 32),
        manifest_stage_token BLOB NOT NULL CHECK (length(manifest_stage_token) = 32),
        CHECK (token != stage_token AND token != final_token AND token != manifest_token
            AND stage_token != final_token AND stage_token != manifest_token AND final_token != manifest_token
            AND manifest_stage_token NOT IN (token, stage_token, final_token, manifest_token))
    ) STRICT, WITHOUT ROWID;
    CREATE UNIQUE INDEX recovery_obligations_stage ON recovery_obligations(stage_token);
    CREATE UNIQUE INDEX recovery_obligations_final ON recovery_obligations(final_token);
    CREATE UNIQUE INDEX recovery_obligations_manifest ON recovery_obligations(manifest_token);
    CREATE UNIQUE INDEX recovery_obligations_manifest_stage ON recovery_obligations(manifest_stage_token);

    CREATE VIEW recovery_capture_coverage AS
      SELECT o.token, o.bytes - COALESCE(r.byte_len, 0) - COALESCE(b.byte_len, 0)
                           - COALESCE(m.byte_len, 0) AS bytes,
             o.entries - (s.token IS NOT NULL) - (f.token IS NOT NULL)
                       - (m.token IS NOT NULL) - (ms.token IS NOT NULL) AS entries,
             CASE WHEN r.kind = 2 AND r.object_id = o.object_id AND r.record_token IS NOT NULL
               AND (s.token IS NULL OR (s.parent = r.parent AND s.record_token = r.record_token AND (
                   (s.kind IN (3,4) AND f.token IS NULL) OR
                   (s.kind = 6 AND f.kind IN (3,5) AND s.object_id = f.object_id))))
               AND (f.token IS NULL OR (f.kind IN (3,5) AND f.parent = r.parent AND f.record_token = r.record_token))
               AND ((s.token IS NULL AND f.token IS NULL) OR b.id IS NOT NULL)
               AND (s.kind IS NOT 4 OR s.byte_len = b.byte_len)
               AND (f.kind IS NOT 5 OR f.byte_len = b.byte_len)
               AND (m.token IS NULL OR (m.kind = 2 AND m.parent = r.parent
                    AND m.record_token = r.record_token AND f.kind = 5))
               AND (ms.token IS NULL OR (ms.parent = r.parent AND ms.record_token = r.record_token
                    AND (ms.kind IN (2,3,4) OR (ms.kind = 6 AND m.kind = 2 AND ms.object_id = m.object_id))))
             THEN 0 ELSE 1 END AS invalid
      FROM recovery_obligations o
      LEFT JOIN recovery_entries r ON r.token = o.token
      LEFT JOIN recovery_entries s ON s.token = o.stage_token
      LEFT JOIN recovery_entries f ON f.token = o.final_token
      LEFT JOIN recovery_bodies b ON b.id = COALESCE(f.object_id, s.object_id)
      LEFT JOIN recovery_entries m ON m.token = o.manifest_token
      LEFT JOIN recovery_entries ms ON ms.token = o.manifest_stage_token;

    CREATE VIEW recovery_capture_bodies AS
        SELECT e.object_id FROM recovery_entries e INDEXED BY recovery_entries_objects
        WHERE e.kind != 6 AND e.kind IN (3,4,5) AND (
            EXISTS(SELECT 1 FROM recovery_obligations WHERE stage_token = e.token)
            OR EXISTS(SELECT 1 FROM recovery_obligations WHERE final_token = e.token));

    CREATE TRIGGER recovery_usage_obligation_insert AFTER INSERT ON recovery_obligations BEGIN
        SELECT RAISE(ABORT, 'missing recovery usage')
            WHERE NOT EXISTS (SELECT 1 FROM recovery_usage WHERE id = 1);
        SELECT RAISE(ABORT, 'invalid recovery obligation') WHERE NOT EXISTS (
            SELECT 1 FROM recovery_capture_coverage WHERE token = NEW.token
              AND invalid = 0 AND bytes >= 0 AND entries >= 0
        );
        UPDATE recovery_usage SET
            held_bytes = held_bytes + (SELECT bytes FROM recovery_capture_coverage WHERE token = NEW.token),
            held_entries = held_entries + (SELECT entries FROM recovery_capture_coverage WHERE token = NEW.token)
            WHERE id = 1;
    END;
    CREATE TRIGGER recovery_usage_obligation_delete BEFORE DELETE ON recovery_obligations BEGIN
        SELECT RAISE(ABORT, 'missing recovery usage')
            WHERE NOT EXISTS (SELECT 1 FROM recovery_usage WHERE id = 1);
        SELECT RAISE(ABORT, 'invalid recovery obligation') WHERE NOT EXISTS (
            SELECT 1 FROM recovery_capture_coverage WHERE token = OLD.token
              AND invalid = 0 AND bytes >= 0 AND entries >= 0
        );
        UPDATE recovery_usage SET
            held_bytes = held_bytes - (SELECT bytes FROM recovery_capture_coverage WHERE token = OLD.token),
            held_entries = held_entries - (SELECT entries FROM recovery_capture_coverage WHERE token = OLD.token)
            WHERE id = 1;
    END;

    CREATE TRIGGER recovery_usage_entry_insert AFTER INSERT ON recovery_entries BEGIN
        SELECT RAISE(ABORT, 'missing recovery usage')
            WHERE NOT EXISTS (SELECT 1 FROM recovery_usage WHERE id = 1);
        UPDATE recovery_usage SET entries = entries + 1,
            metadata_bytes = metadata_bytes + CASE WHEN NEW.kind = 2 THEN NEW.byte_len ELSE 0 END,
            held_entries = held_entries - EXISTS(SELECT 1 FROM recovery_obligations WHERE stage_token = NEW.token)
                - EXISTS(SELECT 1 FROM recovery_obligations WHERE final_token = NEW.token)
                - EXISTS(SELECT 1 FROM recovery_obligations WHERE manifest_stage_token = NEW.token)
                - EXISTS(SELECT 1 FROM recovery_obligations WHERE manifest_token = NEW.token),
            held_bytes = held_bytes - CASE WHEN NEW.kind = 2 AND EXISTS(
                SELECT 1 FROM recovery_obligations WHERE manifest_token = NEW.token
            ) THEN NEW.byte_len ELSE 0 END
            WHERE id = 1;
    END;
    CREATE TRIGGER recovery_usage_entry_delete AFTER DELETE ON recovery_entries BEGIN
        SELECT RAISE(ABORT, 'missing recovery usage')
            WHERE NOT EXISTS (SELECT 1 FROM recovery_usage WHERE id = 1);
        UPDATE recovery_usage SET entries = entries - 1,
            metadata_bytes = metadata_bytes - CASE WHEN OLD.kind = 2 THEN OLD.byte_len ELSE 0 END,
            held_entries = held_entries + EXISTS(SELECT 1 FROM recovery_obligations WHERE stage_token = OLD.token)
                + EXISTS(SELECT 1 FROM recovery_obligations WHERE final_token = OLD.token)
                + EXISTS(SELECT 1 FROM recovery_obligations WHERE manifest_stage_token = OLD.token)
                + EXISTS(SELECT 1 FROM recovery_obligations WHERE manifest_token = OLD.token),
            held_bytes = held_bytes + CASE WHEN OLD.kind = 2 AND EXISTS(
                SELECT 1 FROM recovery_obligations WHERE manifest_token = OLD.token
            ) THEN OLD.byte_len ELSE 0 END
            WHERE id = 1;
    END;
    CREATE TRIGGER recovery_usage_entry_update AFTER UPDATE OF kind, byte_len ON recovery_entries
        WHEN OLD.kind = 2 OR NEW.kind = 2
    BEGIN
        SELECT RAISE(ABORT, 'missing recovery usage')
            WHERE NOT EXISTS (SELECT 1 FROM recovery_usage WHERE id = 1);
        UPDATE recovery_usage SET metadata_bytes = metadata_bytes
            - CASE WHEN OLD.kind = 2 THEN OLD.byte_len ELSE 0 END
            + CASE WHEN NEW.kind = 2 THEN NEW.byte_len ELSE 0 END,
            held_bytes = held_bytes + CASE WHEN EXISTS(
                SELECT 1 FROM recovery_obligations WHERE manifest_token = NEW.token
            ) THEN (CASE WHEN OLD.kind = 2 THEN OLD.byte_len ELSE 0 END)
                 - (CASE WHEN NEW.kind = 2 THEN NEW.byte_len ELSE 0 END) ELSE 0 END
            WHERE id = 1;
    END;

    CREATE TRIGGER recovery_usage_chunk_insert AFTER INSERT ON recovery_body_chunks BEGIN
        SELECT RAISE(ABORT, 'missing recovery usage')
            WHERE NOT EXISTS (SELECT 1 FROM recovery_usage WHERE id = 1);
        UPDATE recovery_usage SET body_bytes = body_bytes + length(NEW.ciphertext),
            held_bytes = held_bytes - CASE WHEN EXISTS(
                SELECT 1 FROM recovery_capture_bodies WHERE object_id = NEW.body_id
            ) THEN length(NEW.ciphertext) ELSE 0 END WHERE id = 1;
    END;
    CREATE TRIGGER recovery_usage_chunk_delete AFTER DELETE ON recovery_body_chunks BEGIN
        SELECT RAISE(ABORT, 'missing recovery usage')
            WHERE NOT EXISTS (SELECT 1 FROM recovery_usage WHERE id = 1);
        UPDATE recovery_usage SET body_bytes = body_bytes - length(OLD.ciphertext),
            held_bytes = held_bytes + CASE WHEN EXISTS(
                SELECT 1 FROM recovery_capture_bodies WHERE object_id = OLD.body_id
            ) THEN length(OLD.ciphertext) ELSE 0 END WHERE id = 1;
    END;
    CREATE TRIGGER recovery_usage_chunk_update AFTER UPDATE OF ciphertext ON recovery_body_chunks
        WHEN length(OLD.ciphertext) != length(NEW.ciphertext)
    BEGIN
        SELECT RAISE(ABORT, 'missing recovery usage')
            WHERE NOT EXISTS (SELECT 1 FROM recovery_usage WHERE id = 1);
        UPDATE recovery_usage SET body_bytes = body_bytes - length(OLD.ciphertext)
            + length(NEW.ciphertext), held_bytes = held_bytes + CASE WHEN EXISTS(
                SELECT 1 FROM recovery_capture_bodies WHERE object_id = NEW.body_id
            ) THEN length(OLD.ciphertext) - length(NEW.ciphertext) ELSE 0 END WHERE id = 1;
    END;
";

pub(super) fn initialize(conn: &Connection) -> Result<(), StoreError> {
    conn.execute_batch(SCHEMA).map_err(db_error)
}

pub(super) fn is_usage_trigger(name: &str) -> bool {
    matches!(
        name,
        "recovery_usage_entry_insert"
            | "recovery_usage_entry_delete"
            | "recovery_usage_entry_update"
            | "recovery_usage_chunk_insert"
            | "recovery_usage_chunk_delete"
            | "recovery_usage_chunk_update"
            | "recovery_usage_obligation_insert"
            | "recovery_usage_obligation_delete"
    )
}

pub(super) fn is_usage_view(name: &str) -> bool {
    matches!(
        name,
        "recovery_capture_coverage" | "recovery_capture_bodies"
    )
}

#[derive(Eq, PartialEq)]
struct Usage {
    entries: usize,
    metadata_bytes: u64,
    body_bytes: u64,
    held_bytes: u64,
    held_entries: usize,
}

impl Usage {
    fn total_bytes(&self) -> Result<u64, StoreError> {
        self.metadata_bytes
            .checked_add(self.body_bytes)
            .ok_or(StoreError::Quota)
    }
}

fn counters(conn: &Connection) -> Result<Usage, StoreError> {
    conn.cached_row(
        "SELECT entries, metadata_bytes, body_bytes, held_bytes, held_entries
         FROM recovery_usage WHERE id = 1",
        [],
        |row| {
            Ok(Usage {
                entries: row.get(0)?,
                metadata_bytes: row.get(1)?,
                body_bytes: row.get(2)?,
                held_bytes: row.get(3)?,
                held_entries: row.get(4)?,
            })
        },
    )
    .map_err(db_error)
}

pub(super) fn admission_usage(conn: &Connection) -> Result<(u64, usize), StoreError> {
    let usage = counters(conn)?;
    let bytes = usage
        .total_bytes()?
        .checked_add(usage.held_bytes)
        .ok_or(StoreError::Quota)?;
    let entries = usage
        .entries
        .checked_add(usage.held_entries)
        .ok_or(StoreError::ScanLimit)?;
    Ok((bytes, entries))
}

/// Physical limits remain independent of any discount for a verified receipt.
pub(super) fn physical_entry_limit(policy: StorePolicy) -> usize {
    policy
        .max_entries
        .saturating_mul(crate::streamed_store::HISTORY_SCAN_FACTOR as usize)
        .min(crate::streamed_store::HISTORY_SCAN_ENTRIES_CEILING)
}

/// The owner derives this read model from a complete authenticated decode.
/// It is never stored as a mutable SQLite counter.
#[derive(Default)]
pub(super) struct TerminalReceipts {
    head: Option<Head>,
    covered_entries: usize,
    receipts: BTreeMap<(String, String), TerminalReceipt>,
    protected: BTreeSet<Token>,
    families: BTreeSet<(Token, Token)>,
}

impl TerminalReceipts {
    pub(super) fn len(&self) -> usize {
        self.receipts.len()
    }

    pub(super) fn project_usage(
        &self,
        head: &Head,
        (bytes, raw_entries): (u64, usize),
    ) -> Result<(u64, usize), StoreError> {
        if self.head.is_some_and(|expected| expected != *head) {
            return Err(StoreError::IncompleteEvidence);
        }
        let entries = raw_entries
            .checked_sub(self.covered_entries)
            .ok_or(StoreError::CorruptEvidence)?;
        Ok((bytes, entries))
    }

    pub(super) fn advance_witnessed_head(&mut self, next: Head) {
        if self.head.is_some() {
            self.head = Some(next);
        }
    }
}

struct TerminalReceipt {
    original_id: String,
    proof: (Token, Token),
    membership: TerminalMembership,
}

#[derive(Clone)]
pub(super) struct TerminalMembership {
    pub(super) members: Vec<Token>,
    pub(super) anchors: Vec<Token>,
    pub(super) families: [(Token, Token); 2],
}

impl RecoveryNamespace {
    pub(super) fn install_terminal_receipts(
        &self,
        state: &mut OwnerState,
        index: &crate::streamed_store::recovery_history_index::DecodedHistoryIndex,
    ) -> Result<(), StoreError> {
        let conn = state.db.borrow_recovery_connection();
        let snapshot =
            Transaction::new_unchecked(conn, TransactionBehavior::Deferred).map_err(db_error)?;
        self.check_current(&snapshot, &state.head)?;
        let raw_usage = admission_usage(&snapshot)?;
        if raw_usage != state.raw_usage {
            return Err(StoreError::CorruptEvidence);
        }
        let mut next = TerminalReceipts::default();
        let mut charged = BTreeSet::new();
        let mut newly_verified = Vec::new();
        for receipt in index.verified_upload_receipts()? {
            let scope_key = crate::streamed_store::scope_key(receipt.scope())?;
            let join_id = receipt.join_id();
            let original_id = receipt.snapshot().record_id();
            let key = (scope_key.clone(), join_id.to_owned());
            let proof = (
                *receipt.join_commitment(),
                *receipt.snapshot().commitment_sha256(),
            );
            let membership = if let Some(previous) = state.receipts.receipts.get(&key)
                && previous.original_id == original_id
                && previous.proof == proof
            {
                previous.membership.clone()
            } else {
                let Some(membership) =
                    self.terminal_receipt_membership(&snapshot, &scope_key, join_id, original_id)?
                else {
                    continue;
                };
                newly_verified.extend(membership.anchors.iter().copied());
                newly_verified.extend(membership.members.iter().copied());
                membership
            };
            if membership.members.iter().any(|key| !charged.insert(*key))
                || membership
                    .families
                    .iter()
                    .any(|family| !next.families.insert(*family))
                || charged.len() > physical_entry_limit(self.policy)
            {
                return Err(StoreError::CorruptEvidence);
            }
            next.protected.extend(membership.anchors.iter().copied());
            next.protected.extend(membership.members.iter().copied());
            next.receipts.insert(
                key,
                TerminalReceipt {
                    original_id: original_id.to_owned(),
                    proof,
                    membership,
                },
            );
        }
        if !newly_verified.is_empty()
            && state
                .roster
                .refresh(&snapshot, roster::Touched::Keys(&newly_verified))?
                != state.roster
        {
            return Err(StoreError::CorruptEvidence);
        }
        // This is a quota-only projection of durable completion. The owner
        // cannot mutate any covered row, ancestor, or record family while
        // carrying credit to a witnessed successor. Input authentication and
        // recovery still read their original evidence independently.
        next.head = Some(state.head);
        next.covered_entries = charged.len();
        next.project_usage(&state.head, raw_usage)?;
        snapshot.commit().map_err(db_error)?;
        require_data_version(conn, state.data_version)?;
        state.receipts = next;
        Ok(())
    }

    /// Certified rows stay immutable. Check new names by record family as
    /// well as existing tokens. The caller has verified the old touched
    /// roster, and runs the same check on the typed transaction's postimage.
    pub(super) fn touches_receipt(
        conn: &Connection,
        terminal: &TerminalReceipts,
        touched: roster::Touched<'_>,
    ) -> Result<bool, StoreError> {
        if terminal.receipts.is_empty() {
            return Ok(false);
        }
        let roster::Touched::Keys(keys) = touched else {
            return Ok(true);
        };
        let mut statement = conn
            .prepare_cached(
                "SELECT parent, record_token FROM recovery_entries
             WHERE token = ?1 AND record_token IS NOT NULL",
            )
            .map_err(db_error)?;
        for key in keys {
            if terminal.protected.contains(key) {
                return Ok(true);
            }
            let family: Option<(Token, Token)> = statement
                .query_row([key.as_slice()], |row| Ok((row.get(0)?, row.get(1)?)))
                .optional()
                .map_err(db_error)?;
            if family.is_some_and(|family| terminal.families.contains(&family)) {
                return Ok(true);
            }
        }
        Ok(false)
    }
}

pub(super) fn body_charge(conn: &Connection, object: &Token, len: u64) -> Result<u64, StoreError> {
    let covered: bool = conn
        .cached_row(
            "SELECT EXISTS(SELECT 1 FROM recovery_capture_bodies WHERE object_id = ?1)",
            [object.as_slice()],
            |row| row.get(0),
        )
        .map_err(db_error)?;
    Ok(if covered { 0 } else { len })
}

/// Net change for one materialized name. The caller validates typed snapshot
/// body or manifest evidence before using a covered name.
pub(super) fn entry_charge(
    conn: &Connection,
    key: &Token,
    len: u64,
) -> Result<(u64, usize), StoreError> {
    let (bodies, manifests): (usize, usize) = conn
        .cached_row(
            "SELECT EXISTS(SELECT 1 FROM recovery_obligations WHERE stage_token = ?1)
                  + EXISTS(SELECT 1 FROM recovery_obligations WHERE final_token = ?1)
                  + EXISTS(SELECT 1 FROM recovery_obligations WHERE manifest_stage_token = ?1),
                EXISTS(SELECT 1 FROM recovery_obligations WHERE manifest_token = ?1)",
            [key.as_slice()],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .map_err(db_error)?;
    match (bodies, manifests) {
        (0, 0) => Ok((len, 1)),
        (1, 0) if len == 0 => Ok((0, 0)),
        (0, 1) if len != 0 => Ok((0, 0)),
        _ => Err(StoreError::CorruptEvidence),
    }
}

impl RecoveryNamespace {
    pub(in crate::streamed_store) fn reserve_capture(
        &self,
        parent: &Token,
        input: &SealedCaptureReservation<'_>,
    ) -> Result<(), StoreError> {
        let record = input.record;
        let content_len = record.binding.content_len;
        if input.sealed.is_empty() || input.sealed.len() > META_LIMIT {
            return Err(StoreError::Invalid);
        }
        if content_len > self.policy.max_content_bytes {
            return Err(StoreError::Quota);
        }
        let id = &record.binding.record_id;
        let name = format!("{id}.reserve");
        let token = self.name_token(parent, &name);
        let active = self.has_live_external_admission()?;
        self.transaction_buckets(&[token], |conn| {
            // Side imports retain historical evidence; their outstanding
            // obligations are not initialized by this fresh-capture path.
            let imported: bool = conn
                .cached_row("SELECT EXISTS(SELECT 1 FROM recovery_import)", [], |row| {
                    row.get(0)
                })
                .map_err(db_error)?;
            if imported && !active {
                return Err(StoreError::IncompleteEvidence);
            }
            let scope = self.capture_scope(conn, parent, input.scope_key)?;
            let authenticated = decode_reservation_record(
                &*self.protector,
                input.scope_key,
                id,
                &scope,
                input.sealed,
            )?;
            if &authenticated != record {
                return Err(StoreError::CorruptEvidence);
            }

            let (charged_bytes, charged_entries) = admission_usage(conn)?;
            let sealed_len = input.sealed.len() as u64;
            if charged_entries
                .checked_add(1 + CAPTURE_HELD_ENTRIES)
                .is_none_or(|total| total > physical_entry_limit(self.policy))
            {
                return Err(StoreError::ScanLimit);
            }
            if charged_bytes
                .checked_add(record.reserved_bytes)
                .is_none_or(|total| total > self.policy.max_state_bytes)
            {
                return Err(StoreError::Quota);
            }

            let entry = self.insert(
                conn,
                parent,
                Descriptor {
                    name,
                    object: fresh_bytes()?,
                    kind: EntryKind::Metadata,
                    len: sealed_len,
                    digest: Sha256::digest(input.sealed).into(),
                },
                Some(input.sealed),
            )?;
            self.backfill_capture_obligation(
                conn,
                parent,
                id,
                &entry,
                record.reserved_bytes,
                content_len,
                None,
            )
        })
    }

    /// Called under an existing write transaction after either authenticating
    /// a new reserve or decoding an exact imported capture. A present body
    /// must be the same immutable object at the captured stage or final name.
    #[cfg_attr(
        windows,
        expect(
            clippy::too_many_arguments,
            reason = "Each independent capture or reservation input must come from the caller"
        )
    )]
    pub(super) fn backfill_capture_obligation(
        &self,
        conn: &Connection,
        parent: &Token,
        id: &str,
        entry: &Entry,
        bytes: u64,
        content_len: u64,
        body: Option<Token>,
    ) -> Result<(), StoreError> {
        if conn.is_autocommit()
            || !valid_id(id)
            || entry.kind != EntryKind::Metadata
            || entry.token != self.name_token(parent, &format!("{id}.reserve"))
            || bytes != reservation_bound(content_len)?
            || entry.len > bytes
        {
            return Err(StoreError::CorruptEvidence);
        }
        let stage_name = format!("{id}.body.stage");
        let final_name = format!("{id}.body");
        let manifest_name = format!("{id}.manifest");
        let manifest_stage_name = format!("{id}.manifest.stage");
        let stage = self.lookup_row(conn, parent, &stage_name)?;
        let final_entry = self.lookup_row(conn, parent, &final_name)?;
        let actual = final_entry.or(stage).map(|entry| entry.object);
        if actual != body {
            return Err(StoreError::CorruptEvidence);
        }
        if let Some(object) = body {
            let len: u64 = conn
                .cached_row(
                    "SELECT byte_len FROM recovery_bodies WHERE id = ?1",
                    [object.as_slice()],
                    |row| row.get(0),
                )
                .map_err(db_error)?;
            if len > packed_body_bound(content_len)? {
                return Err(StoreError::Quota);
            }
        }
        conn.cached_execute(
            "INSERT INTO recovery_obligations(token, object_id, bytes, entries, content_len,
                 stage_token, final_token, manifest_token, manifest_stage_token)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            params![
                entry.token.as_slice(),
                entry.object.as_slice(),
                bytes,
                CAPTURE_HELD_ENTRIES,
                content_len,
                self.name_token(parent, &stage_name).as_slice(),
                self.name_token(parent, &final_name).as_slice(),
                self.name_token(parent, &manifest_name).as_slice(),
                self.name_token(parent, &manifest_stage_name).as_slice()
            ],
        )
        .map_err(db_error)?;
        Ok(())
    }

    fn capture_scope(
        &self,
        conn: &Connection,
        parent: &Token,
        scope_key: &str,
    ) -> Result<EditJournalScope, StoreError> {
        let directory = self
            .lookup_row(conn, &self.root, scope_key)?
            .ok_or(StoreError::IncompleteEvidence)?;
        if directory.kind != EntryKind::Directory || directory.token != *parent {
            return Err(StoreError::CorruptEvidence);
        }
        let sealed = self.capture_metadata(conn, &self.root, &format!("{scope_key}.scope"))?;
        decode_scope_catalog(&*self.protector, scope_key, &sealed)
    }

    fn capture_metadata(
        &self,
        conn: &Connection,
        parent: &Token,
        name: &str,
    ) -> Result<Vec<u8>, StoreError> {
        let entry = self
            .lookup_row(conn, parent, name)?
            .ok_or(StoreError::IncompleteEvidence)?;
        if entry.kind != EntryKind::Metadata || entry.len == 0 || entry.len > META_LIMIT as u64 {
            return Err(StoreError::CorruptEvidence);
        }
        let sealed: Vec<u8> = conn
            .cached_row(
                "SELECT metadata FROM recovery_entries WHERE token = ?1 AND length(metadata) = ?2",
                params![entry.token.as_slice(), entry.len],
                |row| row.get(0),
            )
            .map_err(db_error)?;
        if <Token>::from(Sha256::digest(&sealed)) != entry.digest {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(sealed)
    }

    /// The ordinary capture caller carries the original local-file identity.
    /// Authenticate the fixed historical scope and exact reserve before
    /// creating a Writing row. Other stage families never call this path.
    pub(super) fn authenticate_capture_stage(
        &self,
        conn: &Connection,
        parent: &Token,
        id: &str,
        target: LocalFileIdentity,
    ) -> Result<(), StoreError> {
        let content_len = self.capture_hold_len(conn, parent, id)?;
        let (_, scope_key, _) = self.get_row(conn, parent)?;
        let scope = self.capture_scope(conn, parent, &scope_key)?;
        let sealed = self.capture_metadata(conn, parent, &format!("{id}.reserve"))?;
        let record = decode_reservation_record(&*self.protector, &scope_key, id, &scope, &sealed)?;
        if record.binding.local_file != target || record.binding.content_len != content_len {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    }

    pub(super) fn authenticate_capture_manifest(
        &self,
        conn: &Connection,
        parent: &Token,
        name: &str,
        sealed: &[u8],
    ) -> Result<(), StoreError> {
        let id = name
            .strip_suffix(".manifest")
            .ok_or(StoreError::CorruptEvidence)?;
        let content_len = self.capture_hold_len(conn, parent, id)?;
        let (_, scope_key, _) = self.get_row(conn, parent)?;
        let scope = self.capture_scope(conn, parent, &scope_key)?;
        let reserve = self.capture_metadata(conn, parent, &format!("{id}.reserve"))?;
        let record = decode_reservation_record(&*self.protector, &scope_key, id, &scope, &reserve)?;
        let manifest = open_manifest(sealed, &*self.protector, &scope, id, self.policy.codec()?)?;
        let body = self
            .lookup_row(conn, parent, &format!("{id}.body"))?
            .ok_or(StoreError::IncompleteEvidence)?;
        if body.kind != EntryKind::Body
            || record.binding.content_len != content_len
            || manifest.binding() != &record.binding
            || manifest.container_len() != body.len
            || manifest.container_sha256() != &body.digest
        {
            return Err(StoreError::CorruptEvidence);
        }
        super::body::verify_finished(conn, &body.object, body.len, &body.digest)
    }

    pub(super) fn check_capture_body_size(
        &self,
        conn: &Connection,
        parent: &Token,
        id: &str,
        container_len: u64,
    ) -> Result<(), StoreError> {
        if container_len > packed_body_bound(self.capture_hold_len(conn, parent, id)?)? {
            return Err(StoreError::Quota);
        }
        Ok(())
    }

    fn capture_hold_len(
        &self,
        conn: &Connection,
        parent: &Token,
        id: &str,
    ) -> Result<u64, StoreError> {
        if !valid_id(id) {
            return Err(StoreError::Invalid);
        }
        let token = self.name_token(parent, &format!("{id}.reserve"));
        let (content_len, bytes): (u64, u64) = conn
            .cached_row(
                "SELECT o.content_len, o.bytes FROM recovery_obligations o
             JOIN recovery_entries e ON e.token = o.token AND e.object_id = o.object_id
                 WHERE o.token = ?1 AND e.parent = ?2 AND e.kind = 2 AND o.entries = ?3
                   AND o.stage_token = ?4 AND o.final_token = ?5 AND o.manifest_token = ?6
                   AND o.manifest_stage_token = ?7",
                params![
                    token.as_slice(),
                    parent.as_slice(),
                    CAPTURE_HELD_ENTRIES,
                    self.name_token(parent, &format!("{id}.body.stage"))
                        .as_slice(),
                    self.name_token(parent, &format!("{id}.body")).as_slice(),
                    self.name_token(parent, &format!("{id}.manifest"))
                        .as_slice(),
                    self.name_token(parent, &format!("{id}.manifest.stage"))
                        .as_slice()
                ],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .map_err(db_error)?;
        if content_len > self.policy.max_content_bytes {
            return Err(StoreError::Quota);
        }
        if bytes != reservation_bound(content_len)? {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(content_len)
    }
}

/// Compare independent counts before a store becomes usable or an import can
/// publish. Limit each walk by the applicable policy or by an already checked
/// count. SQL evaluates BLOB lengths without copying the bodies into Rust.
/// Refuse on drift so opening a store can never change or refund evidence.
pub(super) fn verify_census(conn: &Connection, policy: StorePolicy) -> Result<(), StoreError> {
    let physical_limit = physical_entry_limit(policy);
    let (entries, metadata_bytes): (usize, u64) = conn
        .query_row(
            "SELECT count(*), coalesce(sum(metadata_len), 0) FROM (
                SELECT CASE WHEN kind = 2 THEN length(metadata) ELSE 0 END AS metadata_len
                FROM recovery_entries LIMIT ?1
             )",
            [physical_limit.checked_add(1).ok_or(StoreError::ScanLimit)?],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .map_err(db_error)?;
    if entries > physical_limit {
        return Err(StoreError::ScanLimit);
    }
    let (bodies, body_bytes) = body::census(conn, entries)?;
    let (obligations, held_bytes, held_entries, invalid): (usize, u64, usize, usize) = conn
        .query_row(
            "SELECT count(*), coalesce(sum(bytes), 0), coalesce(sum(entries), 0), coalesce(sum(bad), 0)
             FROM (SELECT bytes, entries,
                          CASE WHEN invalid = 0 AND bytes >= 0 AND entries >= 0 THEN 0 ELSE 1 END AS bad
                   FROM recovery_capture_coverage LIMIT ?1)",
            [entries.checked_add(1).ok_or(StoreError::ScanLimit)?],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .map_err(db_error)?;
    if obligations > entries || invalid != 0 {
        return Err(StoreError::CorruptEvidence);
    }
    let actual = Usage {
        entries,
        metadata_bytes,
        body_bytes,
        held_bytes,
        held_entries,
    };
    if actual
        .total_bytes()?
        .checked_add(actual.held_bytes)
        .is_none_or(|used| used > policy.max_state_bytes)
    {
        return Err(StoreError::Quota);
    }
    if actual
        .entries
        .checked_add(actual.held_entries)
        .is_none_or(|used| used > physical_limit)
    {
        return Err(StoreError::ScanLimit);
    }
    if actual != counters(conn)? {
        return Err(StoreError::CorruptEvidence);
    }

    // Each body is made of full indexed chunks and at most one partial tail,
    // including a live writer's flushed but unsealed tail.
    let chunk_size = body::CHUNK_BYTES as u64;
    let max_chunks = (body_bytes / chunk_size)
        .checked_add(bodies as u64)
        .ok_or(StoreError::ScanLimit)?;
    // Walk the primary chunk records. The covering index lookup must resolve
    // each (body, ordinal) to this row, so a missing mapping or duplicate
    // cannot hide an orphan or fill in for a missing ordinal. The left join
    // reads only the corresponding body header. Each ordinal has an exact
    // required length, so any missing ordinal lowers the total.
    let mut statement = conn
        .prepare(
            "SELECT c.chunk_index, length(c.ciphertext), b.byte_len,
                    c.rowid IS (SELECT i.rowid FROM recovery_body_chunks AS i
                                INDEXED BY sqlite_autoindex_recovery_body_chunks_1
                                WHERE i.body_id = c.body_id AND i.chunk_index = c.chunk_index)
             FROM recovery_body_chunks AS c NOT INDEXED
             LEFT JOIN recovery_bodies AS b ON b.id = c.body_id LIMIT ?1",
        )
        .map_err(db_error)?;
    let mut rows = statement
        .query([max_chunks.checked_add(1).ok_or(StoreError::ScanLimit)?])
        .map_err(db_error)?;
    let mut chunks = 0;
    let mut chunk_bytes = 0u64;
    while let Some(row) = rows.next().map_err(db_error)? {
        chunks += 1;
        if chunks > max_chunks {
            return Err(StoreError::CorruptEvidence);
        }
        let index: u64 = row.get(0).map_err(db_error)?;
        let len: u64 = row.get(1).map_err(db_error)?;
        let body_len: Option<u64> = row.get(2).map_err(db_error)?;
        let indexed: bool = row.get(3).map_err(db_error)?;
        let body_len = body_len.ok_or(StoreError::CorruptEvidence)?;
        let offset = index
            .checked_mul(chunk_size)
            .ok_or(StoreError::CorruptEvidence)?;
        if !indexed || len == 0 || len != body_len.saturating_sub(offset).min(chunk_size) {
            return Err(StoreError::CorruptEvidence);
        }
        chunk_bytes = chunk_bytes
            .checked_add(len)
            .ok_or(StoreError::CorruptEvidence)?;
    }
    // The forward checks prove each physical row has its exact index entry.
    // Count the small covering index independently to reject surplus mappings.
    let mappings: u64 = conn
        .query_row(
            "SELECT count(*) FROM (SELECT chunk_index FROM recovery_body_chunks
             INDEXED BY sqlite_autoindex_recovery_body_chunks_1 LIMIT ?1)",
            [max_chunks.checked_add(1).ok_or(StoreError::ScanLimit)?],
            |row| row.get(0),
        )
        .map_err(db_error)?;
    if chunk_bytes != body_bytes || mappings != chunks {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(())
}

/// Finished receipts taken out of the read model for one retirement batch.
pub(super) struct DetachedReceipts {
    receipts: Vec<((String, String), TerminalReceipt)>,
}

impl TerminalReceipts {
    /// Take up to `max` finished receipts out of the read model, so the
    /// write path stops protecting exactly their member rows and families
    /// and the usage projection no longer covers them. Rows shared with any
    /// remaining receipt (scope directories, catalogs) stay protected.
    fn detach(&mut self, max: usize) -> DetachedReceipts {
        let keys: Vec<_> = self.receipts.keys().take(max).cloned().collect();
        let receipts = keys
            .into_iter()
            .filter_map(|key| self.receipts.remove(&key).map(|receipt| (key, receipt)))
            .collect();
        self.rebuild();
        DetachedReceipts { receipts }
    }

    /// Restore receipts after a refused batch; nothing was deleted.
    fn reattach(&mut self, detached: DetachedReceipts) {
        self.receipts.extend(detached.receipts);
        self.rebuild();
    }

    fn rebuild(&mut self) {
        self.protected.clear();
        self.families.clear();
        let mut covered = 0usize;
        for receipt in self.receipts.values() {
            covered += receipt.membership.members.len();
            self.protected
                .extend(receipt.membership.anchors.iter().copied());
            self.protected
                .extend(receipt.membership.members.iter().copied());
            self.families
                .extend(receipt.membership.families.iter().copied());
        }
        self.covered_entries = covered;
    }
}

impl RecoveryNamespace {
    /// Retire up to `max` finished fresh-create uploads: delete exactly the
    /// member rows of their verified terminal receipts (the original join
    /// family and snapshot family, as `terminal_receipt_membership` proved
    /// them) and the stored body each one exclusively owns, in one ordinary
    /// write transaction that advances the roster, checkpoint and witness.
    /// The caller holds the original global quota on this thread. Returns
    /// the number of receipts retired (0 when none is current).
    ///
    /// Retired history is forgotten: a later decode no longer sees those
    /// uploads. Every other record, anchor and open obligation is untouched,
    /// and any refusal restores the read model with nothing deleted.
    pub(in crate::streamed_store) fn retire_terminal_receipts(
        &self,
        source: raiun_control_windows::PinnedFileIdentity,
        max: usize,
    ) -> Result<usize, StoreError> {
        let mut state = self.lock_owner()?;
        if !state.external.as_ref().is_some_and(|active| {
            active.source == source && active.holder == Some(std::thread::current().id())
        }) {
            return Err(StoreError::IncompleteEvidence);
        }
        if max == 0 || state.receipts.head != Some(state.head) || state.receipts.receipts.is_empty()
        {
            return Ok(0);
        }
        let detached = state.receipts.detach(max);
        let mut members = Vec::new();
        let mut families = BTreeSet::new();
        let mut bodies = Vec::new();
        for (_, receipt) in &detached.receipts {
            members.extend(receipt.membership.members.iter().copied());
            families.extend(receipt.membership.families.iter().copied());
            // `terminal_receipt_membership` appends the finished body object
            // as the last anchor.
            if let Some(body) = receipt.membership.anchors.last() {
                bodies.push(*body);
            }
        }
        let retired = detached.receipts.len();
        // Roster buckets digest entries, bodies and obligations by key
        // prefix together: deleted bodies must refresh their buckets too.
        let touched: Vec<Token> = members.iter().chain(&bodies).copied().collect();
        let result =
            self.transact_locked(&mut state, Some(roster::Touched::Keys(&touched)), |conn| {
                let mut family = conn
                    .prepare_cached(
                        "SELECT parent, record_token FROM recovery_entries WHERE token = ?1",
                    )
                    .map_err(db_error)?;
                let mut obligated = conn
                    .prepare_cached(
                        "SELECT EXISTS(SELECT 1 FROM recovery_obligations WHERE token = ?1
                             OR stage_token = ?1 OR final_token = ?1
                             OR manifest_token = ?1 OR manifest_stage_token = ?1)",
                    )
                    .map_err(db_error)?;
                for token in &members {
                    let (parent, record): (Token, Option<Token>) = family
                        .query_row([token.as_slice()], |row| Ok((row.get(0)?, row.get(1)?)))
                        .optional()
                        .map_err(db_error)?
                        .ok_or(StoreError::CorruptEvidence)?;
                    let record = record.ok_or(StoreError::CorruptEvidence)?;
                    let open: bool = obligated
                        .query_row([token.as_slice()], |row| row.get(0))
                        .map_err(db_error)?;
                    if !families.contains(&(parent, record)) || open {
                        return Err(StoreError::CorruptEvidence);
                    }
                }
                for token in &members {
                    let deleted = conn
                        .execute(
                            "DELETE FROM recovery_entries WHERE token = ?1",
                            [token.as_slice()],
                        )
                        .map_err(db_error)?;
                    if deleted != 1 {
                        return Err(StoreError::CorruptEvidence);
                    }
                }
                for body in &bodies {
                    let referenced: bool = conn
                        .query_row(
                            "SELECT EXISTS(SELECT 1 FROM recovery_entries WHERE object_id = ?1)",
                            [body.as_slice()],
                            |row| row.get(0),
                        )
                        .map_err(db_error)?;
                    if referenced {
                        // Still named by a retained row: keep its bytes.
                        continue;
                    }
                    conn.execute(
                        "DELETE FROM recovery_body_chunks WHERE body_id = ?1",
                        [body.as_slice()],
                    )
                    .map_err(db_error)?;
                    let deleted = conn
                        .execute(
                            "DELETE FROM recovery_bodies WHERE id = ?1",
                            [body.as_slice()],
                        )
                        .map_err(db_error)?;
                    if deleted != 1 {
                        return Err(StoreError::CorruptEvidence);
                    }
                }
                Ok(())
            });
        match result {
            Ok(()) => {
                // Cached history and FileJoin listings were folded over the
                // retired rows: the next use decodes the retained history
                // in full instead of refolding across removals.
                state.delta.invalidate();
                state.file_join_listing = None;
                state.file_join_touched = None;
                Ok(retired)
            }
            Err(error) => {
                state.receipts.reattach(detached);
                Err(error)
            }
        }
    }
}

#[cfg(test)]
impl RecoveryNamespace {
    /// Test only: raw (uncredited) recovery usage at the current head.
    pub(in crate::streamed_store) fn raw_usage_for_test(&self) -> (u64, usize) {
        let state = self.lock_owner().unwrap();
        admission_usage(state.db.borrow_recovery_connection()).unwrap()
    }

    /// Test only: the number of verified terminal receipts in the read model.
    pub(in crate::streamed_store) fn terminal_receipts_for_test(&self) -> usize {
        self.lock_owner().unwrap().receipts.len()
    }
}
