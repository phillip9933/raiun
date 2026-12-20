//! Offline compaction, export stage: write the carried rows of a pure
//! `CompactionPlan` as a fresh loose v2 tree under a CALLER-GIVEN, empty
//! staging directory, then independently re-walk that tree and prove it is
//! exactly the plan (names, kinds, lengths, ciphertext digests). Inert: no
//! runtime path calls it, and it never derives or touches the live state
//! directory; every path comes from the caller. The unchanged migration
//! (`ObservedMigrationPlan::observe` + `migrate_once`) consumes the tree only
//! after the S5 swap, and its roster must equal `ExportedTree::roster`.
//!
//! Mapping (the loose shape the packed rows were captured from):
//! Directory -> directory; EmptyLock -> zero-length file; inline protected
//! metadata -> file holding the same sealed bytes; Blob -> file holding the
//! same ciphertext; PublishedStage -> nothing (a loose publish is a rename,
//! and packed listings already exclude published stage names).
use crate::EditRecordProtector;
use crate::recovery_body_pack::{BodyExtentReader, BodyPack};
use crate::recovery_compaction::{CompactionPlan, ContentDigest, content_digest};
use crate::recovery_journal::{JournalContext, WitnessPersistence};
use crate::recovery_pack_driver::StorageParts;
use crate::recovery_pack_entries::{
    BlobPurpose, EntryPath, EntryValue, PreservedOrigin, RETIRED_ROOT, SourceRoster,
    SourceRosterBuilder, StoredEntry,
};
use crate::recovery_pack_migration::{SOURCE_NAME_DESCRIPTOR_BYTES, SOURCE_NODE_DESCRIPTOR_BYTES};
use crate::recovery_pack_runtime::open_verify_only;
use crate::recovery_state::RecoveryStateRoot;
use crate::streamed_store::packed_decoder_directory::verify_import_integrity_reopen;
use crate::streamed_store::recovery_history_index::{
    SqliteImportDisposition, SqliteImportedSnapshot,
};
use crate::streamed_store::{DiscoveryBudget, StoreError, StorePolicy, V2_STORE_ROOT};
use raiun_control_windows::{PinnedDirectory, PrivateDirectory};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use zeroize::Zeroizing;

const COPY_BYTES: usize = 1024 * 1024;

/// A read-only source for a side database. Completed file intents still
/// drive duplicate detection and their original and successor snapshots can
/// still be required by the join decoder. Carry every authenticated logical
/// row, including historical scope catalogs and hidden name reservations.
/// Physical escrow, witness history, verified `retired-v3` rows and
/// unreferenced extents have no active SQLite row here. An unresolved
/// physical claim refuses planning through the
/// existing compaction checks; its only evidence stays in the original pack.
pub(super) struct SqliteImportPlan {
    decode_policy: StorePolicy,
    decoded_record_counts: (usize, usize),
    state: Arc<RecoveryStateRoot>,
    source: StorageParts,
    persistence: Arc<dyn WitnessPersistence>,
    witness: ([u8; 84], [u8; 32]),
    plan: CompactionPlan,
    content: ContentDigest,
    published_stages: usize,
    retired_root: EntryPath,
    snapshots: Vec<SqliteImportedSnapshot>,
    partial_bodies: BTreeSet<EntryPath>,
}

pub(super) enum SqliteImportRow<'a> {
    Directory,
    EmptyLock,
    SealedMetadata(&'a [u8]),
    /// Includes older metadata stored as an extent as well as body bytes.
    Ciphertext {
        bytes: &'a mut dyn Read,
        len: u64,
        digest: [u8; 32],
        purpose: BlobPurpose,
        unfinished: bool,
    },
    PublishedStage {
        destination: &'a EntryPath,
        unfinished: bool,
    },
}

/// Requires the same external broker exclusion as the existing compaction
/// precheck. Does not activate a store, create a side database or touch live
/// recovery contents. Unknown formats or failed original FSM/dependency
/// proofs refuse instead of selecting a subset.
pub(super) fn plan_sqlite_import(
    state: Arc<RecoveryStateRoot>,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    persistence: Arc<dyn WitnessPersistence>,
) -> Result<SqliteImportPlan, StoreError> {
    policy.validate()?;
    require_no_detached_spool(&state)?;
    let source = open_verify_only(
        Arc::clone(&state),
        Arc::clone(&protector),
        policy,
        Arc::clone(&persistence),
    )?;
    let accounting = source.accounting();
    let head = accounting.head();
    let witness = persistence.read_live_authenticated(&accounting.context())?;
    if witness.0 != head.to_witness_bytes() {
        return Err(StoreError::IncompleteEvidence);
    }
    let policy =
        policy.retained_history(accounting.history_scan_basis(), accounting.record_count());
    let mut budget = DiscoveryBudget::new(policy);
    let mut decoded = verify_import_integrity_reopen(
        Arc::clone(accounting.entries()),
        Arc::clone(source.journal()),
        Arc::clone(source.bodies()),
        Arc::clone(&state),
        accounting.context(),
        head,
        accounting.body_identity(),
        accounting.body_bytes(),
        protector,
        policy,
        &mut budget,
        true,
    )?;
    let decoded_record_counts = decoded.record_counts();
    let snapshots = decoded.take_sqlite_snapshots();
    decoded.consume_for(
        accounting.context(),
        head,
        accounting.body_identity(),
        accounting.body_bytes(),
        accounting.live_owner_nonce(),
    )?;
    let plan = CompactionPlan::build(accounting, head, &[]).map_err(|refusal| {
        crate::recovery_pack_runtime::open_stage(refusal.label);
        refusal.error
    })?;
    let retired_root = EntryPath::root().child(RETIRED_ROOT)?;
    let mut logical = Vec::new();
    for row in plan.carried() {
        let entry = row.entry();
        if !retired_row(entry, &retired_root)? {
            logical.push(entry);
        }
    }
    let (visible, published_stages) = expected_nodes_for(logical.iter().copied())?;
    let content = content_digest(logical.iter().copied())?;
    if content.rows != visible.len() as u64
        || visible.len().checked_add(published_stages) != Some(logical.len())
    {
        return Err(StoreError::CorruptEvidence);
    }
    let v2 = EntryPath::root().child(V2_STORE_ROOT)?;
    let mut referenced = BTreeMap::new();
    let mut partial_bodies = BTreeSet::new();
    for snapshot in &snapshots {
        if let Some((suffix, length)) = snapshot.body {
            let path = v2
                .child(&snapshot.scope_key)?
                .child(&format!("{}.{suffix}", snapshot.record_id))?;
            if referenced.insert(path.clone(), length).is_some() {
                return Err(StoreError::CorruptEvidence);
            }
            if snapshot.disposition == SqliteImportDisposition::Unfinished {
                partial_bodies.insert(path);
            }
        }
    }
    for entry in &logical {
        if let EntryValue::Blob {
            extent,
            purpose: BlobPurpose::ProtectedSnapshot,
        } = entry.value()
            && referenced.remove(entry.path()) != Some(extent.length())
        {
            crate::recovery_pack_runtime::open_stage("sqlite_import_unbound_snapshot_extent");
            return Err(StoreError::IncompleteEvidence);
        }
    }
    if !referenced.is_empty() {
        crate::recovery_pack_runtime::open_stage("sqlite_import_missing_snapshot_extent");
        return Err(StoreError::IncompleteEvidence);
    }
    require_no_detached_spool(&state)?;
    let result = SqliteImportPlan {
        decode_policy: policy,
        decoded_record_counts,
        state,
        source,
        persistence,
        witness,
        plan,
        content,
        published_stages,
        retired_root,
        snapshots,
        partial_bodies,
    };
    result.verify_source()?;
    Ok(result)
}

impl SqliteImportPlan {
    pub(super) fn decode_policy(&self) -> StorePolicy {
        self.decode_policy
    }
    pub(super) fn decoded_record_counts(&self) -> (usize, usize) {
        self.decoded_record_counts
    }
    pub(super) fn source_head(&self) -> [u8; 84] {
        self.witness.0
    }

    pub(super) fn state_context(&self) -> JournalContext {
        self.source.accounting().context()
    }

    /// The location-independent digest covers visible paths and bytes.
    /// Hidden reservations are separately carried by exact name and target.
    pub(super) fn expected_content(&self) -> (ContentDigest, usize) {
        (self.content, self.published_stages)
    }

    pub(super) fn snapshots(&self) -> &[SqliteImportedSnapshot] {
        &self.snapshots
    }

    pub(super) fn is_partial_body(&self, path: &EntryPath) -> bool {
        self.partial_bodies.contains(path)
    }

    /// The same authenticated descriptors exposed by `visit`, without any
    /// ciphertext read. Useful when independently verifying the destination.
    pub(super) fn rows(&self) -> impl Iterator<Item = &StoredEntry> {
        self.plan
            .carried()
            .iter()
            .map(|row| row.entry())
            .filter(|entry| {
                // Construction already proved that every row in this subtree is
                // a typed, nonactive retired row, and rejected retired blobs elsewhere.
                entry.path() != &self.retired_root && !is_under(entry.path(), &self.retired_root)
            })
    }

    /// Pass every logical row to a destination one at a time. A consumer must
    /// exhaust each bounded ciphertext reader and return success. The source
    /// then checks the length and digest of those same bytes without another
    /// body read. A refusal invalidates this visit as an import proof.
    pub(super) fn visit(
        &self,
        mut row: impl FnMut(&EntryPath, [u8; 32], SqliteImportRow<'_>) -> Result<(), StoreError>,
    ) -> Result<(), StoreError> {
        self.verify_source()?;
        for entry in self.rows() {
            let path = entry.path();
            let object = entry.object_id();
            match entry.value() {
                EntryValue::Directory => row(path, object, SqliteImportRow::Directory)?,
                EntryValue::EmptyLock => row(path, object, SqliteImportRow::EmptyLock)?,
                EntryValue::InlineProtectedMetadata { sealed } => {
                    row(path, object, SqliteImportRow::SealedMetadata(sealed))?;
                }
                EntryValue::Blob { extent, purpose } => {
                    let len = extent.length();
                    let digest = extent.ciphertext_sha256();
                    let mut body = ImportCiphertext {
                        reader: BodyPack::reader(Arc::clone(self.source.bodies()), extent.clone())?,
                        remaining: len,
                        digest: Sha256::new(),
                    };
                    row(
                        path,
                        object,
                        SqliteImportRow::Ciphertext {
                            bytes: &mut body,
                            len,
                            digest,
                            purpose: *purpose,
                            unfinished: self.is_partial_body(path),
                        },
                    )?;
                    if body.remaining != 0 {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    if <[u8; 32]>::from(body.digest.finalize()) != digest {
                        return Err(StoreError::CorruptEvidence);
                    }
                    body.reader.verify()?;
                }
                EntryValue::PublishedStage { destination } => {
                    row(
                        path,
                        object,
                        SqliteImportRow::PublishedStage {
                            destination,
                            unfinished: self.is_partial_body(destination),
                        },
                    )?;
                }
            }
        }
        self.verify_source()
    }

    pub(super) fn verify_source(&self) -> Result<(), StoreError> {
        require_no_detached_spool(&self.state)?;
        let accounting = self.source.accounting();
        if self
            .persistence
            .read_live_authenticated(&accounting.context())?
            != self.witness
        {
            return Err(StoreError::IncompleteEvidence);
        }
        self.source
            .journal()
            .lock()
            .map_err(|_| StoreError::Io)?
            .verify_owned_view(accounting.head())?;
        let mut body = self.source.bodies().lock().map_err(|_| StoreError::Io)?;
        if body.identity() != accounting.body_identity()
            || body.context() != accounting.context()
            || body.live_owner_nonce() != accounting.live_owner_nonce()
            || body.checked_length()? != accounting.body_bytes()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    }
}

fn require_no_detached_spool(state: &RecoveryStateRoot) -> Result<(), StoreError> {
    io(state.verify_path())?;
    let parent = io(PinnedDirectory::open(state.path()))?;
    if parent.identity() != state.identity() {
        return Err(StoreError::IncompleteEvidence);
    }
    match PrivateDirectory::open_under(&parent, OsStr::new(crate::recovery_admission::SPOOL_ROOT)) {
        Ok(spool) => {
            if io(std::fs::read_dir(spool.path()))?.next().is_some() {
                crate::recovery_pack_runtime::open_stage("sqlite_import_detached_spool");
                return Err(StoreError::IncompleteEvidence);
            }
            io(spool.verify_path())?;
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => (),
        Err(error) => return io(Err(error)),
    }
    io(state.verify_path())
}

/// The typed pack fold already prohibits aliases or active rows in the
/// retirement namespace. Check that exact shape again before excluding it
/// from the SQLite namespace. Its bytes and rows stay in the original pack.
fn retired_row(entry: &StoredEntry, retired_root: &EntryPath) -> Result<bool, StoreError> {
    let path = entry.path();
    let retired_extent = matches!(
        entry.value(),
        EntryValue::Blob {
            purpose: BlobPurpose::Retired,
            ..
        }
    );
    let valid = if path == retired_root {
        matches!(entry.value(), EntryValue::Directory)
    } else if is_under(path, retired_root) {
        path.parent().as_ref() == Some(retired_root) && retired_extent
    } else if retired_extent {
        return Err(StoreError::CorruptEvidence);
    } else {
        return Ok(false);
    };
    if !valid || entry.origin().is_some() {
        return Err(StoreError::CorruptEvidence);
    }
    Ok(true)
}

struct ImportCiphertext {
    reader: BodyExtentReader,
    remaining: u64,
    digest: Sha256,
}

impl Read for ImportCiphertext {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        let count = self.reader.read(buffer)?;
        self.remaining = self
            .remaining
            .checked_sub(count as u64)
            .ok_or_else(|| std::io::Error::other(StoreError::CorruptEvidence))?;
        self.digest.update(&buffer[..count]);
        Ok(count)
    }
}

/// What one exported node must be: a directory, or a file of exact length
/// and ciphertext/sealed-byte SHA-256.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Expected {
    Directory,
    File { length: u64, sha256: [u8; 32] },
}

/// Proven export. `roster` is computed exactly as the migration observation
/// computes it (sorted pre-order, native identities of the staged nodes);
/// NTFS same-volume renames keep those identities, so S5 must require the
/// real post-move `observe` roster to equal it before any registry change.
pub(super) struct ExportedTree {
    root: PathBuf,
    root_identity: crate::recovery_compaction_marker::RecoveryCompactionIdentity,
    roster: SourceRoster,
    nodes: usize,
    bytes: u64,
    omitted_stages: usize,
}

impl ExportedTree {
    /// The staged `cloud-files-edit-journal-v2` directory.
    pub(super) fn root(&self) -> &Path {
        &self.root
    }
    pub(super) fn roster(&self) -> SourceRoster {
        self.roster
    }
    pub(super) fn root_identity(
        &self,
    ) -> crate::recovery_compaction_marker::RecoveryCompactionIdentity {
        self.root_identity
    }
    pub(super) fn nodes(&self) -> usize {
        self.nodes
    }
    pub(super) fn bytes(&self) -> u64 {
        self.bytes
    }
    pub(super) fn omitted_stages(&self) -> usize {
        self.omitted_stages
    }
}

/// The exact node list the plan implies, in path order (PublishedStage rows
/// excluded and counted). Every row must live under the v2 root.
fn expected_nodes(
    plan: &CompactionPlan,
) -> Result<(BTreeMap<EntryPath, Expected>, usize), StoreError> {
    expected_nodes_for(plan.carried().iter().map(|row| row.entry()))
}

fn expected_nodes_for<'a>(
    entries: impl Iterator<Item = &'a StoredEntry>,
) -> Result<(BTreeMap<EntryPath, Expected>, usize), StoreError> {
    let v2 = EntryPath::root().child(V2_STORE_ROOT)?;
    let mut nodes = BTreeMap::new();
    let mut stages = 0usize;
    for entry in entries {
        let path = entry.path();
        if path != &v2 && !is_under(path, &v2) {
            return Err(StoreError::IncompleteEvidence);
        }
        let expected = match entry.value() {
            EntryValue::Directory => Expected::Directory,
            EntryValue::EmptyLock => Expected::File {
                length: 0,
                sha256: Sha256::digest([]).into(),
            },
            EntryValue::InlineProtectedMetadata { sealed } => Expected::File {
                length: sealed.len() as u64,
                sha256: Sha256::digest(sealed).into(),
            },
            EntryValue::Blob { extent, .. } => Expected::File {
                length: extent.length(),
                sha256: extent.ciphertext_sha256(),
            },
            EntryValue::PublishedStage { .. } => {
                stages += 1;
                continue;
            }
        };
        if nodes.insert(path.clone(), expected).is_some() {
            return Err(StoreError::CorruptEvidence);
        }
    }
    if nodes.get(&v2) != Some(&Expected::Directory) {
        return Err(StoreError::IncompleteEvidence);
    }
    // The staged root must carry its own EMPTY quota.lock: no later
    // reservation may create one (that would change the observed roster).
    let lock = v2.child(crate::streamed_store::V2_QUOTA_LOCK)?;
    if nodes.get(&lock)
        != Some(&Expected::File {
            length: 0,
            sha256: Sha256::digest([]).into(),
        })
    {
        return Err(StoreError::IncompleteEvidence);
    }
    Ok((nodes, stages))
}

fn is_under(path: &EntryPath, root: &EntryPath) -> bool {
    let mut current = path.parent();
    while let Some(parent) = current {
        if &parent == root {
            return true;
        }
        current = parent.parent();
    }
    false
}

fn io<T>(result: std::io::Result<T>) -> Result<T, StoreError> {
    result.map_err(|_| StoreError::Io)
}

/// Write the plan's carried rows under `staging` (which must exist and be
/// EMPTY), then run `verify_export`. Never replaces anything: every node is
/// created new. On any error the partial tree stays for inspection.
pub(super) fn export_loose_v2(
    plan: &CompactionPlan,
    bodies: &Arc<Mutex<BodyPack>>,
    staging: &Path,
    policy: StorePolicy,
) -> Result<ExportedTree, StoreError> {
    policy.validate()?;
    // Held without delete sharing for the whole export (no swap underneath).
    let staging_pin = io(PinnedDirectory::open(staging))?;
    if io(std::fs::read_dir(staging))?.next().is_some() {
        return Err(StoreError::IncompleteEvidence);
    }
    io(staging_pin.verify_path())?;
    let (expected, _) = expected_nodes(plan)?;
    let v2 = EntryPath::root().child(V2_STORE_ROOT)?;
    let mut directories = BTreeMap::<EntryPath, PrivateDirectory>::new();
    for row in plan.carried() {
        let entry = row.entry();
        let path = entry.path();
        if !expected.contains_key(path) {
            continue; // PublishedStage: no loose counterpart.
        }
        let name = path.name().ok_or(StoreError::CorruptEvidence)?;
        let parent_path = if path == &v2 {
            staging.to_path_buf()
        } else {
            directories
                .get(&path.parent().ok_or(StoreError::CorruptEvidence)?)
                .ok_or(StoreError::IncompleteEvidence)?
                .path()
                .to_path_buf()
        };
        // Create-only: an existing name means the staging was not ours.
        match std::fs::symlink_metadata(parent_path.join(name)) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            _ => return Err(StoreError::IncompleteEvidence),
        }
        if let EntryValue::Directory = entry.value() {
            let parent = io(PinnedDirectory::open(&parent_path))?;
            let directory = io(PrivateDirectory::create_or_open_under(
                &parent,
                OsStr::new(name),
            ))?;
            directories.insert(path.clone(), directory);
            continue;
        }
        let parent = if path == &v2 {
            return Err(StoreError::CorruptEvidence);
        } else {
            directories
                .get(&path.parent().ok_or(StoreError::CorruptEvidence)?)
                .ok_or(StoreError::IncompleteEvidence)?
        };
        let (mut file, _) = io(parent.create_new_file(OsStr::new(name)))?;
        match entry.value() {
            EntryValue::EmptyLock => {}
            EntryValue::InlineProtectedMetadata { sealed } => io(file.write_all(sealed))?,
            EntryValue::Blob { extent, .. } => {
                let mut reader = BodyPack::reader(Arc::clone(bodies), extent.clone())?;
                let mut buffer = Zeroizing::new(vec![0; COPY_BYTES]);
                let mut hash = Sha256::new();
                let mut remaining = extent.length();
                while remaining != 0 {
                    let count = remaining.min(COPY_BYTES as u64) as usize;
                    io(reader.read_exact(&mut buffer[..count]))?;
                    hash.update(&buffer[..count]);
                    io(file.write_all(&buffer[..count]))?;
                    remaining -= count as u64;
                }
                if <[u8; 32]>::from(hash.finalize()) != extent.ciphertext_sha256() {
                    return Err(StoreError::CorruptEvidence);
                }
            }
            _ => return Err(StoreError::CorruptEvidence),
        }
        io(file.sync_all())?;
    }
    drop(directories);
    verify_export(plan, staging, policy)
}

/// Independent read-only proof: re-walk `staging/<v2 root>` exactly like the
/// migration observation (sorted names, UTF-8, case-fold unique, valid entry
/// paths, directory-else-immutable-file, full hash of every file) and require
/// the node list to EQUAL the plan's carried rows minus published stages.
/// Also enforces the observation's own entry/byte limits up front.
pub(super) fn verify_export(
    plan: &CompactionPlan,
    staging: &Path,
    policy: StorePolicy,
) -> Result<ExportedTree, StoreError> {
    policy.validate()?;
    let (expected, omitted_stages) = expected_nodes(plan)?;
    let staging_pin = io(PinnedDirectory::open(staging))?;
    let mut top = io(std::fs::read_dir(staging))?;
    let only = io(top.next().ok_or(StoreError::IncompleteEvidence)?)?.file_name();
    if only != OsStr::new(V2_STORE_ROOT) || top.next().is_some() {
        return Err(StoreError::IncompleteEvidence);
    }
    let root = io(PrivateDirectory::open_under(
        &staging_pin,
        OsStr::new(V2_STORE_ROOT),
    ))?;
    let root_path = root.path().to_path_buf();
    let root_id = root.identity();
    let mut walk = Walk {
        observed: Vec::new(),
        roster: SourceRosterBuilder::new(),
        bytes: 0,
        descriptor_bytes: 0,
        policy,
    };
    walk.directory(Arc::new(root), EntryPath::root().child(V2_STORE_ROOT)?)?;
    if walk.observed.len() != expected.len()
        || walk
            .observed
            .iter()
            .zip(expected.iter())
            .any(|((path, kind), (want_path, want))| path != want_path || kind != want)
    {
        return Err(StoreError::CorruptEvidence);
    }
    let roster = walk.roster.finish()?;
    if roster.entries != walk.observed.len() || roster.bytes != walk.bytes {
        return Err(StoreError::CorruptEvidence);
    }
    io(staging_pin.verify_path())?;
    Ok(ExportedTree {
        root: root_path,
        root_identity: (root_id.volume_serial, root_id.file_index),
        roster,
        nodes: walk.observed.len(),
        bytes: walk.bytes,
        omitted_stages,
    })
}

struct Walk {
    observed: Vec<(EntryPath, Expected)>,
    roster: SourceRosterBuilder,
    bytes: u64,
    descriptor_bytes: u64,
    policy: StorePolicy,
}

impl Walk {
    /// Exactly `PlanBuilder::debit`: node count, then the per-node descriptor
    /// charge against the metadata scan budget.
    fn debit(&mut self, path: &EntryPath) -> Result<(), StoreError> {
        if self.observed.len() >= self.policy.max_entries {
            return Err(StoreError::ScanLimit);
        }
        self.descriptor_bytes = self
            .descriptor_bytes
            .checked_add(path.metadata_bytes()? as u64)
            .and_then(|n| n.checked_add(SOURCE_NODE_DESCRIPTOR_BYTES))
            .ok_or(StoreError::ScanLimit)?;
        if self.descriptor_bytes > self.policy.max_metadata_bytes_per_scan {
            return Err(StoreError::ScanLimit);
        }
        Ok(())
    }
    fn directory(
        &mut self,
        directory: Arc<PrivateDirectory>,
        path: EntryPath,
    ) -> Result<(), StoreError> {
        self.debit(&path)?;
        io(directory.verify_path())?;
        let id = directory.identity();
        let origin = PreservedOrigin {
            directory: true,
            volume_serial: id.volume_serial,
            file_index: id.file_index,
            length: 0,
            ciphertext_sha256: [0; 32],
        };
        self.roster.observe(&path, &origin)?;
        self.observed.push((path.clone(), Expected::Directory));
        let mut names = std::collections::BTreeSet::new();
        let mut folded = std::collections::BTreeSet::new();
        for item in io(std::fs::read_dir(directory.path()))? {
            // Same per-directory listing limits as PlanBuilder::directory.
            if names
                .len()
                .checked_add(self.observed.len())
                .is_none_or(|n| n > self.policy.max_entries)
            {
                return Err(StoreError::ScanLimit);
            }
            let name = io(item)?
                .file_name()
                .into_string()
                .map_err(|_| StoreError::CorruptEvidence)?;
            path.child(&name)?;
            self.descriptor_bytes = self
                .descriptor_bytes
                .checked_add(name.len() as u64 + SOURCE_NAME_DESCRIPTOR_BYTES)
                .ok_or(StoreError::ScanLimit)?;
            if self.descriptor_bytes > self.policy.max_metadata_bytes_per_scan {
                return Err(StoreError::ScanLimit);
            }
            if !folded.insert(name.to_ascii_lowercase()) || !names.insert(name) {
                return Err(StoreError::CorruptEvidence);
            }
        }
        for name in names {
            let child = path.child(&name)?;
            match directory.open_existing_child(OsStr::new(&name)) {
                Ok(sub) => self.directory(Arc::new(sub), child)?,
                Err(_) => self.file(&directory, &name, child)?,
            }
        }
        io(directory.verify_path())
    }
    fn file(
        &mut self,
        directory: &Arc<PrivateDirectory>,
        name: &str,
        path: EntryPath,
    ) -> Result<(), StoreError> {
        self.debit(&path)?;
        let mut file = io(directory.open_owned_immutable_file(OsStr::new(name)))?;
        let id = file.identity();
        let length = io(file.checked_len())?;
        self.bytes = self.bytes.checked_add(length).ok_or(StoreError::Quota)?;
        if self.bytes > self.policy.max_state_bytes {
            return Err(StoreError::Quota);
        }
        let mut buffer = Zeroizing::new(vec![0; COPY_BYTES]);
        let mut hash = Sha256::new();
        let mut remaining = length;
        while remaining != 0 {
            let count = remaining.min(COPY_BYTES as u64) as usize;
            io(file.read_exact(&mut buffer[..count]))?;
            hash.update(&buffer[..count]);
            remaining -= count as u64;
        }
        if length != 0 {
            let mut extra = [0];
            if io(file.read(&mut extra))? != 0 {
                return Err(StoreError::CorruptEvidence);
            }
        }
        if io(file.checked_len())? != length {
            return Err(StoreError::IncompleteEvidence);
        }
        io(file.verify())?;
        let sha256: [u8; 32] = hash.finalize().into();
        self.roster.observe(
            &path,
            &PreservedOrigin {
                directory: false,
                volume_serial: id.volume_serial,
                file_index: id.file_index,
                length,
                ciphertext_sha256: sha256,
            },
        )?;
        self.observed
            .push((path, Expected::File { length, sha256 }));
        Ok(())
    }
}
