//! Offline compaction, stage S1: a PURE plan over one complete typed
//! observation of the old packed store. No IO, no journal/body access, no
//! capability, no mutation. Inert: nothing in any runtime path calls it.
//!
//! The plan carries every current Entry row unchanged in meaning (same path,
//! object id, origin and value; Blob extents are only relocated into the new
//! bodies.pack), drops ONLY complete namespace directory-intent records that
//! pass the stage-2 default-deny shape (imported ones included), and drops
//! body bytes no carried Blob row references. Escrow history and the old seal
//! are not carried: the builder (S3) writes a fresh compaction grant, its one
//! materialized region and a version-4 seal. Any doubt refuses.
use crate::recovery_body_pack::BodyExtent;
use crate::recovery_escrow::BodyClaimDisposition;
use crate::recovery_pack_entries::{
    EntryPath, EntryValue, SourceRoster, SourceRosterBuilder, StoredEntry,
};
use crate::recovery_packed_owner::CompleteTypedAccounting;
use crate::streamed_store::StoreError;
use raiun_control_windows::PinnedFileIdentity;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

const CARRIED_DOMAIN: &[u8] = b"raiun/recovery-compaction/carried-rows/v4\0";

/// Fixed-label refusal plus the claim counts the diagnostics report.
#[derive(Clone, Copy, Debug)]
pub(super) struct CompactionRefusal {
    pub(super) label: &'static str,
    pub(super) error: StoreError,
    pub(super) pending_claims: usize,
    pub(super) uncertain_claims: usize,
}

/// One ciphertext range copied byte-exact from the old to the new bodies.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct BodyMove {
    pub(super) old_offset: u64,
    pub(super) length: u64,
    pub(super) ciphertext_sha256: [u8; 32],
    pub(super) new_offset: u64,
}

pub(super) struct CarriedRow {
    entry: StoredEntry,
    /// Index into `CompactionPlan::moves` for a Blob row.
    body: Option<usize>,
}

impl CarriedRow {
    pub(super) fn entry(&self) -> &StoredEntry {
        &self.entry
    }
}

pub(super) struct CompactionPlan {
    old_head_digest: [u8; 32],
    old_store_id: [u8; 16],
    old_rows: usize,
    old_body_length: u64,
    carried: Vec<CarriedRow>,
    dropped_rows: BTreeSet<EntryPath>,
    dropped_records: usize,
    skipped: BTreeMap<&'static str, usize>,
    moves: Vec<BodyMove>,
    new_body_length: u64,
    roster: SourceRoster,
    carried_rows_digest: [u8; 32],
}

impl CompactionPlan {
    /// `drops`: (scope directory, record id) candidates from the decoded
    /// history index (`retirable_directory_records`). Each is re-proved here
    /// by shape; an ineligible one is carried and counted, never a refusal.
    /// `drops_head` is the exact journal head the history projection that
    /// produced `drops` was decoded at; it must equal this accounting's head
    /// (never a cached projection of another head).
    pub(super) fn build(
        accounting: &CompleteTypedAccounting,
        drops_head: crate::recovery_journal::JournalHead,
        drops: &[(EntryPath, String)],
    ) -> Result<Self, CompactionRefusal> {
        let refuse = |label: &'static str, error: StoreError| CompactionRefusal {
            label,
            error,
            pending_claims: 0,
            uncertain_claims: 0,
        };
        if drops_head != accounting.head() {
            return Err(refuse("compact_drops_head", StoreError::IncompleteEvidence));
        }
        if !accounting.has_import_seal() {
            return Err(refuse("compact_unsealed", StoreError::IncompleteEvidence));
        }
        if accounting.unresolved_tail().is_some() {
            return Err(refuse(
                "compact_unresolved_tail",
                StoreError::IncompleteEvidence,
            ));
        }
        // Refuse while ANY claim is Pending or Uncertain (owner decision 2);
        // their bytes would otherwise be the only copy outside v3.prev.
        let (pending, uncertain) =
            claim_counts(accounting).map_err(|error| refuse("compact_escrow", error))?;
        if pending != 0 || uncertain != 0 {
            return Err(CompactionRefusal {
                label: "compact_open_claims",
                error: StoreError::IncompleteEvidence,
                pending_claims: pending,
                uncertain_claims: uncertain,
            });
        }
        let entries = accounting.entries();
        let limit = accounting.record_count();
        let mut dropped_rows = BTreeSet::new();
        let mut dropped_records = 0usize;
        let mut skipped = BTreeMap::<&'static str, usize>::new();
        let mut seen = BTreeSet::new();
        for (directory, id) in drops {
            if !seen.insert((directory.clone(), id.clone())) {
                return Err(refuse("compact_duplicate_drop", StoreError::Invalid));
            }
            match entries
                .compaction_record_rows(directory, id, limit)
                .map_err(|error| refuse("compact_drop_rows", error))?
            {
                Ok(rows) => {
                    for (path, _) in rows {
                        if !dropped_rows.insert(path) {
                            return Err(refuse(
                                "compact_drop_overlap",
                                StoreError::CorruptEvidence,
                            ));
                        }
                    }
                    dropped_records += 1;
                }
                Err(rule) => *skipped.entry(rule).or_default() += 1,
            }
        }
        let body_identity = accounting.body_identity();
        let old_body_length = accounting.body_bytes();
        let mut carried = Vec::new();
        let mut extents = BTreeMap::<(u64, u64, [u8; 32]), Vec<usize>>::new();
        let mut roster = SourceRosterBuilder::new();
        let mut digest = Sha256::new();
        digest.update(CARRIED_DOMAIN);
        let values = entries
            .values()
            .map_err(|error| refuse("compact_entries", error))?;
        // UnboundEntries iterates in path order: the roster's required order.
        for (_, entry) in values {
            if dropped_rows.contains(entry.path()) {
                continue;
            }
            if let EntryValue::PublishedStage { destination } = entry.value()
                && dropped_rows.contains(destination)
            {
                return Err(refuse(
                    "compact_dangling_stage",
                    StoreError::CorruptEvidence,
                ));
            }
            if let EntryValue::Blob { extent, .. } = entry.value() {
                let end = extent
                    .end()
                    .map_err(|error| refuse("compact_extent", error))?;
                if extent.native_identity() != body_identity || end > old_body_length {
                    return Err(refuse("compact_extent", StoreError::CorruptEvidence));
                }
                extents
                    .entry((extent.offset(), extent.length(), extent.ciphertext_sha256()))
                    .or_default()
                    .push(carried.len());
            }
            if let Some(origin) = entry.origin() {
                roster
                    .observe(entry.path(), origin)
                    .map_err(|error| refuse("compact_roster", error))?;
            }
            carried_row_digest(&mut digest, entry)
                .map_err(|error| refuse("compact_digest", error))?;
            carried.push(CarriedRow {
                entry: entry.clone(),
                body: None,
            });
        }
        // Byte-exact relocation in old offset order. Identical extents share
        // one move; any partial overlap is ambiguous and refuses.
        let mut moves = Vec::with_capacity(extents.len());
        let mut previous_end = 0u64;
        let mut new_offset = 0u64;
        for ((old_offset, length, sha), rows) in extents {
            if old_offset < previous_end {
                return Err(refuse(
                    "compact_extent_overlap",
                    StoreError::CorruptEvidence,
                ));
            }
            previous_end = old_offset
                .checked_add(length)
                .ok_or_else(|| refuse("compact_extent", StoreError::ScanLimit))?;
            for row in rows {
                carried[row].body = Some(moves.len());
            }
            moves.push(BodyMove {
                old_offset,
                length,
                ciphertext_sha256: sha,
                new_offset,
            });
            new_offset = new_offset
                .checked_add(length)
                .ok_or_else(|| refuse("compact_extent", StoreError::ScanLimit))?;
        }
        if carried.len() + dropped_rows.len() != limit_entry_rows(accounting)? {
            return Err(refuse("compact_row_count", StoreError::IncompleteEvidence));
        }
        digest.update((carried.len() as u64).to_le_bytes());
        let roster = roster
            .finish()
            .map_err(|error| refuse("compact_roster", error))?;
        let head = accounting.head();
        Ok(Self {
            old_head_digest: head.digest(),
            old_store_id: head.store_id(),
            old_rows: accounting.record_count(),
            old_body_length,
            carried,
            dropped_rows,
            dropped_records,
            skipped,
            moves,
            new_body_length: new_offset,
            roster,
            carried_rows_digest: digest.finalize().into(),
        })
    }

    pub(super) fn carried(&self) -> &[CarriedRow] {
        &self.carried
    }
    pub(super) fn moves(&self) -> &[BodyMove] {
        &self.moves
    }
    pub(super) fn dropped_rows(&self) -> &BTreeSet<EntryPath> {
        &self.dropped_rows
    }
    pub(super) fn dropped_records(&self) -> usize {
        self.dropped_records
    }
    /// Fixed shape label -> count of drop candidates carried instead.
    pub(super) fn skipped(&self) -> &BTreeMap<&'static str, usize> {
        &self.skipped
    }
    pub(super) fn new_body_length(&self) -> u64 {
        self.new_body_length
    }
    /// Old body bytes no carried row references (they stay in v3.prev).
    pub(super) fn dropped_body_bytes(&self) -> u64 {
        self.old_body_length.saturating_sub(self.new_body_length)
    }
    pub(super) fn roster(&self) -> SourceRoster {
        self.roster
    }
    pub(super) fn old_rows(&self) -> usize {
        self.old_rows
    }
    pub(super) fn provenance(
        &self,
        predecessor_source_commitment: [u8; 32],
    ) -> crate::recovery_packed_owner::CompactionProvenance {
        crate::recovery_packed_owner::CompactionProvenance {
            predecessor_store_id: self.old_store_id,
            predecessor_head_digest: self.old_head_digest,
            predecessor_source_commitment,
            carried_rows: self.carried.len(),
            carried_rows_digest: self.carried_rows_digest,
        }
    }
    /// The carried row with its Blob extent relocated into the new bodies
    /// file; every other field is the old row's, unchanged.
    pub(super) fn relocated(
        &self,
        row: &CarriedRow,
        new_bodies: PinnedFileIdentity,
    ) -> Result<StoredEntry, StoreError> {
        let entry = &row.entry;
        match (entry.value(), row.body) {
            (EntryValue::Blob { purpose, extent }, Some(index)) => {
                let moved = self
                    .moves
                    .get(index)
                    .ok_or(StoreError::IncompleteEvidence)?;
                if (moved.old_offset, moved.length, moved.ciphertext_sha256)
                    != (extent.offset(), extent.length(), extent.ciphertext_sha256())
                {
                    return Err(StoreError::CorruptEvidence);
                }
                StoredEntry::new(
                    entry.path().clone(),
                    entry.object_id(),
                    EntryValue::Blob {
                        purpose: *purpose,
                        extent: BodyExtent::describe(
                            new_bodies,
                            moved.new_offset,
                            moved.length,
                            moved.ciphertext_sha256,
                        )?,
                    },
                    entry.origin().cloned(),
                )
            }
            (EntryValue::Blob { .. }, None) | (_, Some(_)) => Err(StoreError::CorruptEvidence),
            (_, None) => Ok(entry.clone()),
        }
    }
}

const CONTENT_DOMAIN: &[u8] = b"raiun/recovery-compaction/content/v1\0";

/// Location- and representation-independent content of a set of Entry
/// rows: per row (path order) the path key, a class (0 directory, 1 empty
/// file, 2 file), the byte length and the SHA-256 of the bytes. Inline and
/// Blob rows with identical bytes are the same class (re-import turns inline
/// metadata into Blobs, and zero-length files into EmptyLock). Published
/// stages have no loose counterpart and are skipped.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) struct ContentDigest {
    pub(super) digest: [u8; 32],
    pub(super) rows: u64,
    /// (directories, empty files, files)
    pub(super) counts: [u64; 3],
}

pub(super) fn content_digest<'a>(
    rows: impl Iterator<Item = &'a StoredEntry>,
) -> Result<ContentDigest, StoreError> {
    let empty: [u8; 32] = Sha256::digest([]).into();
    let mut digest = Sha256::new();
    digest.update(CONTENT_DOMAIN);
    let mut counts = [0u64; 3];
    let mut last: Option<EntryPath> = None;
    for entry in rows {
        if last
            .as_ref()
            .is_some_and(|previous| previous >= entry.path())
        {
            return Err(StoreError::CorruptEvidence);
        }
        last = Some(entry.path().clone());
        let (class, length, sha): (u8, u64, [u8; 32]) = match entry.value() {
            EntryValue::Directory => (0, 0, [0; 32]),
            EntryValue::EmptyLock => (1, 0, empty),
            EntryValue::InlineProtectedMetadata { sealed } if sealed.is_empty() => (1, 0, empty),
            EntryValue::InlineProtectedMetadata { sealed } => {
                (2, sealed.len() as u64, Sha256::digest(sealed).into())
            }
            EntryValue::Blob { extent, .. } if extent.length() == 0 => (1, 0, empty),
            EntryValue::Blob { extent, .. } => (2, extent.length(), extent.ciphertext_sha256()),
            EntryValue::PublishedStage { .. } => continue,
        };
        digest.update(entry.path().key()?);
        digest.update([class]);
        digest.update(length.to_le_bytes());
        digest.update(sha);
        counts[class as usize] = counts[class as usize]
            .checked_add(1)
            .ok_or(StoreError::ScanLimit)?;
    }
    let rows = counts
        .iter()
        .try_fold(0u64, |sum, count| sum.checked_add(*count))
        .ok_or(StoreError::ScanLimit)?;
    digest.update(rows.to_le_bytes());
    Ok(ContentDigest {
        digest: digest.finalize().into(),
        rows,
        counts,
    })
}

/// Current Entry rows of the observation (all rows minus escrow and seal).
fn limit_entry_rows(accounting: &CompleteTypedAccounting) -> Result<usize, CompactionRefusal> {
    accounting
        .entries()
        .count()
        .map_err(|error| CompactionRefusal {
            label: "compact_entries",
            error,
            pending_claims: 0,
            uncertain_claims: 0,
        })
}

fn claim_counts(accounting: &CompleteTypedAccounting) -> Result<(usize, usize), StoreError> {
    let escrow = accounting.escrow_bookkeeping();
    let (mut pending, mut uncertain) = (0usize, 0usize);
    let mut count = |disposition: BodyClaimDisposition| match disposition {
        BodyClaimDisposition::Pending => pending += 1,
        BodyClaimDisposition::Uncertain => uncertain += 1,
        BodyClaimDisposition::Materialized { .. } => {}
    };
    escrow.visit_body_claims(|_, _, _, disposition, _| {
        count(disposition);
        Ok(())
    })?;
    escrow.visit_migration_claims(|_, _, _, _, claim| {
        if let Some((disposition, _)) = claim {
            count(disposition);
        }
        Ok(())
    })?;
    Ok((pending, uncertain))
}

/// Location-independent row digest: path key, object id, origin and value,
/// with a Blob identified by (purpose, length, ciphertext SHA-256) only.
fn carried_row_digest(digest: &mut Sha256, entry: &StoredEntry) -> Result<(), StoreError> {
    digest.update(entry.path().key()?);
    digest.update(entry.object_id());
    digest.update(serde_json::to_vec(&entry.origin()).map_err(|_| StoreError::Invalid)?);
    match entry.value() {
        EntryValue::Directory => digest.update([0]),
        EntryValue::EmptyLock => digest.update([1]),
        EntryValue::InlineProtectedMetadata { sealed } => {
            digest.update([2]);
            digest.update((sealed.len() as u64).to_le_bytes());
            digest.update(Sha256::digest(sealed));
        }
        EntryValue::Blob { purpose, extent } => {
            digest.update([3]);
            digest.update(serde_json::to_vec(purpose).map_err(|_| StoreError::Invalid)?);
            digest.update(extent.length().to_le_bytes());
            digest.update(extent.ciphertext_sha256());
        }
        EntryValue::PublishedStage { destination } => {
            digest.update([4]);
            digest.update(destination.key()?);
        }
    }
    Ok(())
}
