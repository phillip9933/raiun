//! Typed logical namespace for the format-3 journal. No host path is accepted.
//! A logical key/revision is deliberately distinct from a native file ID.
use crate::recovery_body_pack::BodyExtent;
use crate::recovery_journal::{EntryExpectation, RecordKey, VerifiedBatchAdvance, VerifiedRecord};
use crate::streamed_store::{StoreError, StorePolicy};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use zeroize::Zeroizing;

const VERSION: u32 = 3;
const DOMAIN: &[u8] = b"raiun/recovery-journal/logical-entry/format3\0";
const MAX_COMPONENTS: usize = 8;
const MAX_COMPONENT_BYTES: usize = 255;
const MAX_ENTRY_UPDATES: usize = 64; // Existing core transaction bound.

/// Recovery filenames are fixed ASCII format names, digests and record IDs.
/// User filenames live inside the existing encrypted metadata, not here.
#[derive(Clone, Eq, PartialEq, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(transparent)]
pub(super) struct EntryPath(Vec<String>);

impl EntryPath {
    pub(super) fn root() -> Self {
        Self(Vec::new())
    }
    pub(super) fn child(&self, name: &str) -> Result<Self, StoreError> {
        let mut path = self.0.clone();
        path.push(name.to_owned());
        let result = Self(path);
        result.validate()?;
        Ok(result)
    }
    pub(super) fn parent(&self) -> Option<Self> {
        if self.0.is_empty() {
            None
        } else {
            Some(Self(self.0[..self.0.len() - 1].to_vec()))
        }
    }
    pub(super) fn name(&self) -> Option<&str> {
        self.0.last().map(String::as_str)
    }
    pub(super) fn metadata_bytes(&self) -> Result<usize, StoreError> {
        self.0
            .iter()
            .try_fold(std::mem::size_of::<Self>(), |total, part| {
                total
                    .checked_add(part.len())
                    .and_then(|n| n.checked_add(std::mem::size_of::<String>()))
                    .ok_or(StoreError::ScanLimit)
            })
    }
    fn validate(&self) -> Result<(), StoreError> {
        if self.0.len() > MAX_COMPONENTS {
            return Err(StoreError::ScanLimit);
        }
        for component in &self.0 {
            if component.is_empty()
                || component.len() > MAX_COMPONENT_BYTES
                || component == "."
                || component == ".."
                || component.ends_with('.')
                || !component
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
            {
                return Err(StoreError::Invalid);
            }
        }
        Ok(())
    }
    pub(super) fn key(&self) -> Result<RecordKey, StoreError> {
        self.validate()?;
        let mut hash = Sha256::new();
        hash.update(DOMAIN);
        for component in &self.0 {
            hash.update((component.len() as u32).to_le_bytes());
            hash.update(component.as_bytes());
        }
        Ok(hash.finalize().into())
    }
    fn stage_destination(&self) -> Result<Self, StoreError> {
        let name = self
            .name()
            .and_then(|name| name.strip_suffix(".stage"))
            .ok_or(StoreError::CorruptEvidence)?;
        self.parent()
            .ok_or(StoreError::CorruptEvidence)?
            .child(name)
    }
    fn folded(&self) -> Vec<String> {
        self.0.iter().map(|v| v.to_ascii_lowercase()).collect()
    }
}

#[derive(Clone, Copy, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum BlobPurpose {
    ProtectedMetadata,
    ProtectedSnapshot,
    /// Retired body extent (stage 1, inert: nothing writes it yet). Lives only
    /// under RETIRED_ROOT, never readable, still tiles the body layout and stays
    /// charged for its bytes. HOOK for offline compaction (option b): these are
    /// the extents a future compaction may drop from bodies.pack.
    Retired,
}

/// Root of retired rows; outside the v2 tree, so original decoders never see it.
pub(super) const RETIRED_ROOT: &str = "retired-v3";

/// This observation commits migration provenance, not current old-file health.
/// Originals remain preserved; a copied blob's authenticated extent supplies
/// its new read identity instead of borrowing the old file's native identity.
#[derive(Clone, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct PreservedOrigin {
    pub(super) directory: bool,
    pub(super) volume_serial: u32,
    pub(super) file_index: u64,
    pub(super) length: u64,
    pub(super) ciphertext_sha256: [u8; 32],
}

#[derive(Clone, Eq, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", deny_unknown_fields)]
pub(super) enum EntryValue {
    Directory,
    /// Locks keep their logical namespace identity. Actual serialization is
    /// the one retained OS quota lease and the format-3 owner, never this flag.
    EmptyLock,
    /// ORIGINAL already-DPAPI-protected metadata bytes, never plaintext.
    /// Core seals the typed Entry envelope again; this is not an arbitrary
    /// Core record/escrow payload. New metadata publishes directly, no stage.
    InlineProtectedMetadata {
        sealed: Vec<u8>,
    },
    Blob {
        purpose: BlobPurpose,
        extent: BodyExtent,
    },
    /// Logical stage rename only. The exact ciphertext stays charged and
    /// retained in bodies.pack; this path is no longer readable/publishable.
    PublishedStage {
        destination: EntryPath,
    },
}

#[derive(Clone, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct StoredEntry {
    version: u32,
    path: EntryPath,
    object_id: [u8; 32],
    origin: Option<PreservedOrigin>,
    value: EntryValue,
}

impl StoredEntry {
    pub(super) fn new(
        path: EntryPath,
        object_id: [u8; 32],
        value: EntryValue,
        origin: Option<PreservedOrigin>,
    ) -> Result<Self, StoreError> {
        let result = Self {
            version: VERSION,
            path,
            object_id,
            origin,
            value,
        };
        result.validate()?;
        Ok(result)
    }
    pub(super) fn path(&self) -> &EntryPath {
        &self.path
    }
    pub(super) fn object_id(&self) -> [u8; 32] {
        self.object_id
    }
    pub(super) fn origin(&self) -> Option<&PreservedOrigin> {
        self.origin.as_ref()
    }
    pub(super) fn value(&self) -> &EntryValue {
        &self.value
    }
    fn validate(&self) -> Result<(), StoreError> {
        self.path.validate()?;
        if self.version != VERSION || self.path.0.is_empty() || self.object_id == [0; 32] {
            return Err(StoreError::CorruptEvidence);
        }
        if let EntryValue::InlineProtectedMetadata { sealed } = &self.value {
            validate_inline_payload(sealed)?;
        }
        // RETIRED_ROOT holds exactly its own Directory row and Retired blobs.
        if self.path.0.first().map(String::as_str) == Some(RETIRED_ROOT) {
            let shaped = match (&self.value, self.path.0.len()) {
                (EntryValue::Directory, 1) => self.origin.is_none(),
                (
                    EntryValue::Blob {
                        purpose: BlobPurpose::Retired,
                        ..
                    },
                    2,
                ) => true,
                _ => false,
            };
            if !shaped {
                return Err(StoreError::CorruptEvidence);
            }
        }
        if let EntryValue::Blob { purpose, extent } = &self.value {
            extent.validate()?;
            if *purpose == BlobPurpose::ProtectedMetadata
                && extent.length() > crate::streamed_snapshot::MAX_SNAPSHOT_MANIFEST_BYTES as u64
            {
                return Err(StoreError::ScanLimit);
            }
            if *purpose == BlobPurpose::Retired
                && (self.origin.is_some()
                    || self.path.0.first().map(String::as_str) != Some(RETIRED_ROOT)
                    || self.path.0.len() < 2)
            {
                return Err(StoreError::CorruptEvidence);
            }
        }
        if let Some(original) = &self.origin {
            if original.file_index == 0 {
                return Err(StoreError::CorruptEvidence);
            }
            let valid = match &self.value {
                EntryValue::Directory => {
                    original.directory
                        && original.length == 0
                        && original.ciphertext_sha256 == [0; 32]
                }
                EntryValue::EmptyLock => {
                    !original.directory
                        && original.length == 0
                        && original.ciphertext_sha256 == <[u8; 32]>::from(Sha256::digest([]))
                }
                EntryValue::Blob { extent, .. } => {
                    !original.directory
                        && original.length == extent.length()
                        && original.ciphertext_sha256 == extent.ciphertext_sha256()
                }
                // Imported originals retain their immutable body extents and
                // native provenance. New inline metadata cannot forge that
                // roster or turn a prior original into a mutable replacement.
                EntryValue::InlineProtectedMetadata { .. } | EntryValue::PublishedStage { .. } => {
                    false
                }
            };
            if !valid {
                return Err(StoreError::CorruptEvidence);
            }
        }
        if let EntryValue::PublishedStage { destination } = &self.value {
            destination.validate()?;
            if destination == &self.path || destination != &self.path.stage_destination()? {
                return Err(StoreError::CorruptEvidence);
            }
        }
        Ok(())
    }
    pub(super) fn encode(&self) -> Result<Zeroizing<Vec<u8>>, StoreError> {
        self.validate()?;
        let bytes = Zeroizing::new(serde_json::to_vec(self).map_err(|_| StoreError::Invalid)?);
        if bytes.is_empty() || bytes.len() > crate::streamed_snapshot::MAX_SNAPSHOT_MANIFEST_BYTES {
            return Err(StoreError::ScanLimit);
        }
        crate::recovery_pack_records::encode(
            crate::recovery_pack_records::RecordKind::Entry,
            &bytes,
        )
    }
    pub(super) fn decode(record: &VerifiedRecord) -> Result<Self, StoreError> {
        let (kind, payload) = crate::recovery_pack_records::decode(record)?;
        if kind != crate::recovery_pack_records::RecordKind::Entry {
            return Err(StoreError::CorruptEvidence);
        }
        let result: Self =
            serde_json::from_slice(payload).map_err(|_| StoreError::CorruptEvidence)?;
        result.validate()?;
        if result.path.key()? != record.key() {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(result)
    }
}

/// Allocation/shape bound ONLY. This does not authenticate plaintext,
/// authorize a write, mint capacity or classify arbitrary bytes as an escrow
/// event. Only the original typed producers supply DPAPI-sealed metadata.
pub(super) fn validate_inline_payload(sealed: &[u8]) -> Result<(), StoreError> {
    if sealed.is_empty() || sealed.len() > crate::streamed_snapshot::MAX_SNAPSHOT_MANIFEST_BYTES {
        return Err(StoreError::ScanLimit);
    }
    Ok(())
}

/// Mutable only inside the serialized owner. Bootstrap feeds this from EVERY
/// authenticated typed entry before finish. It cannot answer health queries;
/// the independent original semantic decoders build the history projection.
pub(super) struct EntryFold {
    entries: BTreeMap<EntryPath, (EntryExpectation, StoredEntry)>,
    folded_names: BTreeSet<Vec<String>>,
    policy: StorePolicy,
    held: bool,
}

impl EntryFold {
    pub(super) fn new(policy: StorePolicy) -> Result<Self, StoreError> {
        policy.validate()?;
        Ok(Self {
            entries: BTreeMap::new(),
            folded_names: BTreeSet::new(),
            policy,
            held: false,
        })
    }
    /// Current records, not historical revisions, are supplied exactly once.
    pub(super) fn observe(&mut self, record: &VerifiedRecord) -> Result<(), StoreError> {
        if self.held {
            return Err(StoreError::IncompleteEvidence);
        }
        let result = (|| {
            let entry = StoredEntry::decode(record)?;
            if self.entries.len() >= self.policy.max_entries
                || self.entries.contains_key(&entry.path)
                || !self.folded_names.insert(entry.path.folded())
            {
                return Err(StoreError::CorruptEvidence);
            }
            self.entries
                .insert(entry.path.clone(), (record.expectation(), entry));
            Ok(())
        })();
        if result.is_err() {
            self.held = true;
        }
        result
    }
    pub(super) fn finish(self) -> Result<UnboundEntries, StoreError> {
        if self.held {
            return Err(StoreError::IncompleteEvidence);
        }
        UnboundEntries::from_complete_entries(self.entries, self.policy)
    }
}

/// Decoded namespace only. The outer typed dispatcher must match the core's
/// COMPLETE current-record visit/advance, every accounting record and sealed
/// import activation before binding this to a live owner. No freshness, health,
/// capacity, dispatch or cutover authority is supplied by this table alone.
pub(super) struct UnboundEntries {
    entries: BTreeMap<EntryPath, (EntryExpectation, StoredEntry)>,
    folded_paths: BTreeMap<Vec<String>, EntryPath>,
    active_objects: BTreeMap<[u8; 32], EntryPath>,
    children: BTreeMap<EntryPath, BTreeSet<String>>,
    stage_destinations: BTreeMap<EntryPath, BTreeSet<EntryPath>>,
    source: SourceRoster,
    policy: StorePolicy,
    namespace_nonce: [u8; 32],
    generation: u64,
    held: bool,
    /// Maintained exactly with the table (O(changes) per advance): bytes of
    /// ProtectedMetadata Blob rows (history-scan basis, no per-create walk).
    metadata_blob_bytes: u64,
}

fn metadata_blob_len(entry: &StoredEntry) -> u64 {
    match entry.value() {
        EntryValue::Blob {
            purpose: BlobPurpose::ProtectedMetadata,
            extent,
        } => extent.length(),
        _ => 0,
    }
}

impl UnboundEntries {
    fn from_complete_entries(
        entries: BTreeMap<EntryPath, (EntryExpectation, StoredEntry)>,
        policy: StorePolicy,
    ) -> Result<Self, StoreError> {
        let mut folded_paths = BTreeMap::new();
        let mut active_objects = BTreeMap::new();
        let mut children: BTreeMap<EntryPath, BTreeSet<String>> = BTreeMap::new();
        let mut stage_destinations: BTreeMap<EntryPath, BTreeSet<EntryPath>> = BTreeMap::new();
        let mut roster = SourceRosterBuilder::new();
        children.insert(EntryPath::root(), BTreeSet::new());
        for (path, (_, entry)) in &entries {
            if path != entry.path() || folded_paths.insert(path.folded(), path.clone()).is_some() {
                return Err(StoreError::CorruptEvidence);
            }
            let parent = path.parent().ok_or(StoreError::CorruptEvidence)?;
            if parent != EntryPath::root()
                && !entries
                    .get(&parent)
                    .is_some_and(|(_, value)| matches!(value.value(), EntryValue::Directory))
            {
                return Err(StoreError::IncompleteEvidence);
            }
            if let Some(origin) = entry.origin() {
                roster.observe(path, origin)?;
            }
            match entry.value() {
                EntryValue::PublishedStage { destination } => {
                    if !entries.get(destination).is_some_and(|(_, target)| {
                        target.object_id == entry.object_id
                            && matches!(target.value(), EntryValue::Blob { .. })
                    }) {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    stage_destinations
                        .entry(destination.clone())
                        .or_default()
                        .insert(path.clone());
                }
                _ => {
                    if active_objects
                        .insert(entry.object_id, path.clone())
                        .is_some()
                    {
                        return Err(StoreError::CorruptEvidence);
                    }
                    children
                        .entry(parent)
                        .or_default()
                        .insert(path.name().ok_or(StoreError::CorruptEvidence)?.to_owned());
                    if matches!(entry.value(), EntryValue::Directory) {
                        children.entry(path.clone()).or_default();
                    }
                }
            }
        }
        let mut namespace_nonce = [0; 32];
        getrandom::fill(&mut namespace_nonce).map_err(|_| StoreError::Io)?;
        if namespace_nonce == [0; 32] {
            return Err(StoreError::Io);
        }
        let metadata_blob_bytes = entries
            .values()
            .map(|(_, entry)| metadata_blob_len(entry))
            .fold(0u64, u64::saturating_add);
        Ok(Self {
            metadata_blob_bytes,
            entries,
            folded_paths,
            active_objects,
            children,
            stage_destinations,
            source: roster.finish()?,
            policy,
            namespace_nonce,
            generation: 0,
            held: false,
        })
    }
    fn usable(&self) -> Result<(), StoreError> {
        if self.held {
            Err(StoreError::IncompleteEvidence)
        } else {
            Ok(())
        }
    }
    pub(super) fn is_held(&self) -> bool {
        self.held
    }
    /// Bytes of protected METADATA held in bodies.pack as Blob rows (an
    /// import stores every metadata file there). Part of the history scan
    /// basis: decoders read these bytes although they are not journal bytes.
    /// O(1): maintained incrementally by construction and `apply_updates`.
    pub(super) fn protected_metadata_blob_bytes(&self) -> u64 {
        self.metadata_blob_bytes
    }
    pub(super) fn count(&self) -> Result<usize, StoreError> {
        self.usable()?;
        Ok(self.entries.len())
    }
    pub(super) fn values(
        &self,
    ) -> Result<impl Iterator<Item = &(EntryExpectation, StoredEntry)> + '_, StoreError> {
        self.usable()?;
        Ok(self.entries.values())
    }
    /// Immutable original roster, built once from the complete sorted source.
    /// Ordinary updates cannot add origins or change any imported original.
    pub(super) fn source_roster(&self) -> Result<SourceRoster, StoreError> {
        self.usable()?;
        Ok(self.source)
    }
    pub(super) fn get(
        &self,
        path: &EntryPath,
    ) -> Result<Option<&(EntryExpectation, StoredEntry)>, StoreError> {
        self.usable()?;
        Ok(self.entries.get(path))
    }
    fn direct_children(&self, path: &EntryPath) -> Result<&BTreeSet<String>, StoreError> {
        self.usable()?;
        if path != &EntryPath::root()
            && !self
                .entries
                .get(path)
                .is_some_and(|(_, value)| matches!(value.value(), EntryValue::Directory))
        {
            return Err(StoreError::IncompleteEvidence);
        }
        self.children
            .get(path)
            .ok_or(StoreError::IncompleteEvidence)
    }
    pub(super) fn children(
        &self,
        path: &EntryPath,
        limit: usize,
    ) -> Result<Vec<String>, StoreError> {
        let children = self.direct_children(path)?;
        let limit = limit.min(self.policy.max_entries);
        if children.len() > limit {
            return Err(StoreError::ScanLimit);
        }
        Ok(children.iter().cloned().collect())
    }
    /// COMPLETE indexed immediate children with EXACT id+'.' boundary. Not a
    /// substring hint or an unknown-as-empty fallback. Errors return no page.
    pub(super) fn selected_record_entries(
        &self,
        path: &EntryPath,
        id: &str,
        limit: usize,
    ) -> Result<Vec<String>, StoreError> {
        if id.len() != 32
            || !id
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        {
            return Err(StoreError::Invalid);
        }
        let children = self.direct_children(path)?;
        let mut names = Vec::new();
        let limit = limit.min(self.policy.max_entries);
        for name in children.range(format!("{id}.")..format!("{id}/")) {
            if names.len() >= limit {
                return Err(StoreError::ScanLimit);
            }
            names.push(name.clone());
        }
        Ok(names)
    }

    /// Staged validation only. A failed or unwound preparation leaves this
    /// namespace held, never usable with partially validated rows.
    pub(super) fn prepare_updates(
        &mut self,
        builder: EntryUpdateBuilder,
    ) -> Result<ValidatedEntryUpdates, StoreError> {
        self.usable()?;
        self.held = true;
        let result = self.validate_updates(builder);
        if result.is_ok() {
            self.held = false;
        }
        result
    }
    fn validate_updates(
        &self,
        builder: EntryUpdateBuilder,
    ) -> Result<ValidatedEntryUpdates, StoreError> {
        if builder.failed
            || builder.updates.len().saturating_add(builder.removals.len()) > MAX_ENTRY_UPDATES
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let removals = self.resolve_removals(&builder.removals)?;
        let updates = builder.updates;
        if !removals.is_empty() {
            self.check_removals(
                &removals
                    .iter()
                    .map(|(path, (prior, _))| (path.clone(), *prior))
                    .collect(),
                &updates.keys().cloned().collect(),
            )?;
        }
        let overlay = updates
            .iter()
            .map(|(path, update)| {
                (
                    path.clone(),
                    UpdateRef {
                        prior: update.prior,
                        entry: &update.entry,
                    },
                )
            })
            .collect();
        self.check_overlay(&overlay)?;
        let next_generation = self
            .generation
            .checked_add(1)
            .ok_or(StoreError::ScanLimit)?;
        Ok(ValidatedEntryUpdates {
            updates,
            removals,
            namespace_nonce: self.namespace_nonce,
            generation: self.generation,
            next_generation,
        })
    }

    /// Resolve each deleted key to its exact current row (unique) and bind
    /// the prior expectation. A key that is not a current Entry row (escrow,
    /// import seal, unknown) refuses.
    fn resolve_removals(
        &self,
        removals: &BTreeMap<RecordKey, (EntryExpectation, EntryExpectation)>,
    ) -> Result<BTreeMap<EntryPath, (EntryExpectation, EntryExpectation)>, StoreError> {
        let mut resolved = BTreeMap::new();
        if removals.is_empty() {
            return Ok(resolved);
        }
        let mut found = 0usize;
        for (path, (expectation, _)) in &self.entries {
            let key = path.key()?;
            if let Some((prior, next)) = removals.get(&key) {
                if prior != expectation || resolved.insert(path.clone(), (*prior, *next)).is_some()
                {
                    return Err(StoreError::CorruptEvidence);
                }
                found += 1;
            }
        }
        if found != removals.len() {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(resolved)
    }

    /// Admitted retirement shapes (stage 2): COMPLETE metadata records of the
    /// namespace directory-intent store only (completed folder intents and
    /// closed-unsent intents). Default-deny: every removed row must be a
    /// non-imported inline-metadata or empty-lock row named `<32 hex id>.*`
    /// directly in `v2/namespace-v1/<scope>/`, and for every (directory, id)
    /// touched, ALL current names of that id must be removed in the same
    /// batch, with no insert/replace for that id. Blobs, directories, stages
    /// and every other store are refused (file units are a later stage).
    fn check_removals(
        &self,
        removals: &BTreeMap<EntryPath, EntryExpectation>,
        updated: &BTreeSet<EntryPath>,
    ) -> Result<(), StoreError> {
        self.check_removals_labeled(removals, updated)
            .map_err(|(_, error)| error)
    }

    /// `check_removals` with the fixed label of the rule that refused
    /// (`shape_<rule>`), for the writer's diagnostics only.
    fn check_removals_labeled(
        &self,
        removals: &BTreeMap<EntryPath, EntryExpectation>,
        updated: &BTreeSet<EntryPath>,
    ) -> Result<(), (&'static str, StoreError)> {
        let corrupt = |rule: &'static str| (rule, StoreError::CorruptEvidence);
        let mut groups: BTreeMap<(EntryPath, String), usize> = BTreeMap::new();
        for (path, prior) in removals {
            let (expectation, entry) = self
                .entries
                .get(path)
                .ok_or_else(|| corrupt("shape_missing"))?;
            if expectation != prior {
                return Err(corrupt("shape_prior"));
            }
            if updated.contains(path) {
                return Err(corrupt("shape_updated"));
            }
            let id = removal_row_rule(path, entry, false).map_err(corrupt)?;
            let parent = path.parent().ok_or_else(|| corrupt("shape_location"))?;
            *groups.entry((parent, id.to_owned())).or_default() += 1;
        }
        for ((parent, id), count) in &groups {
            let names = self
                .selected_record_entries(parent, id, self.policy.max_entries)
                .map_err(|error| ("shape_group", error))?;
            if names.len() != *count
                || names.iter().any(|name| {
                    parent
                        .child(name)
                        .map_or(true, |path| !removals.contains_key(&path))
                })
                || updated.iter().any(|path| {
                    path.parent().as_ref() == Some(parent)
                        && path
                            .name()
                            .and_then(record_id_prefix)
                            .is_some_and(|other| other == id)
                })
            {
                return Err(corrupt("shape_group"));
            }
        }
        Ok(())
    }

    /// Writer precheck: the exact rules the committed batch will meet. The
    /// error carries the fixed `shape_<rule>` label of the refusing rule.
    pub(super) fn dry_run_removals(
        &self,
        removals: &BTreeMap<EntryPath, EntryExpectation>,
    ) -> Result<(), (&'static str, StoreError)> {
        self.usable().map_err(|error| ("shape_usable", error))?;
        if removals.is_empty() || removals.len() > MAX_ENTRY_UPDATES {
            return Err(("shape_size", StoreError::Invalid));
        }
        self.check_removals_labeled(removals, &BTreeSet::new())
    }

    /// Writer SELECTION for one record (all current names of `id` directly
    /// in `directory`), applying the same per-row rules as check_removals.
    /// `Ok(Err(rule))` = this record is ineligible by shape (e.g. imported
    /// with a preserved origin): the caller skips it, never stops. `Err` is a
    /// real store failure. A pass is not authority; the batch is re-checked.
    pub(super) fn retirement_record_rows(
        &self,
        directory: &EntryPath,
        id: &str,
        limit: usize,
    ) -> Result<Result<Vec<(EntryPath, EntryExpectation)>, &'static str>, StoreError> {
        self.record_rows(directory, id, limit, false)
    }

    /// OFFLINE COMPACTION selection only (never an in-place delete): the same
    /// stage-2 per-row shape, except an imported row (preserved origin) is
    /// admitted, because the rewritten store seals a fresh roster that no
    /// longer contains it. In-place retirement keeps refusing such rows.
    pub(super) fn compaction_record_rows(
        &self,
        directory: &EntryPath,
        id: &str,
        limit: usize,
    ) -> Result<Result<Vec<(EntryPath, EntryExpectation)>, &'static str>, StoreError> {
        self.record_rows(directory, id, limit, true)
    }

    fn record_rows(
        &self,
        directory: &EntryPath,
        id: &str,
        limit: usize,
        allow_origin: bool,
    ) -> Result<Result<Vec<(EntryPath, EntryExpectation)>, &'static str>, StoreError> {
        let names = match self.selected_record_entries(directory, id, limit) {
            Ok(names) => names,
            Err(StoreError::ScanLimit) => return Ok(Err("shape_size")),
            Err(error) => return Err(error),
        };
        if names.is_empty() {
            return Ok(Err("shape_absent"));
        }
        let mut rows = Vec::with_capacity(names.len());
        for name in names {
            let path = directory.child(&name)?;
            let (expectation, entry) = self
                .entries
                .get(&path)
                .ok_or(StoreError::IncompleteEvidence)?;
            match removal_row_rule(&path, entry, allow_origin) {
                Ok(row_id) if row_id == id => {}
                Ok(_) => return Ok(Err("shape_name")),
                Err(rule) => return Ok(Err(rule)),
            }
            rows.push((path, *expectation));
        }
        Ok(Ok(rows))
    }

    /// PURE dry run of the exact validate_updates rules for a writer's
    /// prospective rows (prior expectation, entry), before any journal commit.
    /// No mutation, no hold, no capability: a pass is NOT a validated delta;
    /// the committed frame is still re-validated by the real advance.
    pub(super) fn dry_run_updates(
        &self,
        rows: &[(StoredEntry, Option<EntryExpectation>)],
    ) -> Result<(), StoreError> {
        self.usable()?;
        if rows.is_empty() || rows.len() > MAX_ENTRY_UPDATES {
            return Err(StoreError::IncompleteEvidence);
        }
        let mut overlay = BTreeMap::new();
        for (entry, prior) in rows {
            entry.validate()?;
            if overlay
                .insert(
                    entry.path().clone(),
                    UpdateRef {
                        prior: *prior,
                        entry,
                    },
                )
                .is_some()
            {
                return Err(StoreError::CorruptEvidence);
            }
        }
        self.check_overlay(&overlay)
    }

    /// The single shared rule set of validate_updates (unchanged logic).
    fn check_overlay(
        &self,
        updates: &BTreeMap<EntryPath, UpdateRef<'_>>,
    ) -> Result<(), StoreError> {
        let mut inserted = 0usize;
        let mut folded = BTreeSet::new();
        let mut deactivated = BTreeSet::new();
        let mut paired_destinations = BTreeSet::new();
        for (path, update) in updates {
            if self.entries.get(path).map(|(expectation, _)| *expectation) != update.prior {
                return Err(StoreError::IncompleteEvidence);
            }
            if !folded.insert(path.folded())
                || self
                    .folded_paths
                    .get(&path.folded())
                    .is_some_and(|existing| existing != path)
            {
                return Err(StoreError::CorruptEvidence);
            }
            if update.entry.origin().is_some() {
                return Err(StoreError::CorruptEvidence);
            }
            match self.entries.get(path) {
                None => {
                    inserted = inserted.checked_add(1).ok_or(StoreError::ScanLimit)?;
                    if matches!(update.entry.value(), EntryValue::PublishedStage { .. }) {
                        return Err(StoreError::CorruptEvidence);
                    }
                }
                Some((_, old)) => {
                    // ONLY immutable, nonimported snapshot stage publication
                    // may replace a row. No metadata/Directory/lock/original
                    // overwrite, repeated tombstone transition or adoption.
                    let (
                        EntryValue::Blob {
                            purpose: BlobPurpose::ProtectedSnapshot,
                            ..
                        },
                        EntryValue::PublishedStage { destination },
                    ) = (old.value(), update.entry.value())
                    else {
                        return Err(StoreError::CorruptEvidence);
                    };
                    if old.origin().is_some()
                        || old.object_id != update.entry.object_id
                        || destination != &path.stage_destination()?
                    {
                        return Err(StoreError::CorruptEvidence);
                    }
                    let target = updates
                        .get(destination)
                        .ok_or(StoreError::IncompleteEvidence)?;
                    if target.prior.is_some()
                        || self.entries.contains_key(destination)
                        || target.entry.object_id != old.object_id
                        || target.entry.origin().is_some()
                        || target.entry.value() != old.value()
                    {
                        return Err(StoreError::CorruptEvidence);
                    }
                    if self.active_objects.get(&old.object_id) != Some(path)
                        || !deactivated.insert(old.object_id)
                        || !paired_destinations.insert(destination.clone())
                    {
                        return Err(StoreError::CorruptEvidence);
                    }
                }
            }
        }
        if self
            .entries
            .len()
            .checked_add(inserted)
            .is_none_or(|count| count > self.policy.max_entries)
        {
            return Err(StoreError::ScanLimit);
        }
        let overlay = |path: &EntryPath| {
            updates
                .get(path)
                .map(|update| update.entry)
                .or_else(|| self.entries.get(path).map(|(_, entry)| entry))
        };
        let mut new_active = BTreeMap::new();
        for (path, update) in updates {
            let parent = path.parent().ok_or(StoreError::CorruptEvidence)?;
            if parent != EntryPath::root()
                && !overlay(&parent)
                    .is_some_and(|entry| matches!(entry.value(), EntryValue::Directory))
            {
                return Err(StoreError::IncompleteEvidence);
            }
            if let EntryValue::PublishedStage { destination } = update.entry.value() {
                if !overlay(destination).is_some_and(|entry| {
                    entry.object_id == update.entry.object_id
                        && matches!(entry.value(), EntryValue::Blob { .. })
                }) {
                    return Err(StoreError::IncompleteEvidence);
                }
            } else {
                if new_active.insert(update.entry.object_id, path).is_some()
                    || self
                        .active_objects
                        .get(&update.entry.object_id)
                        .is_some_and(|old| {
                            !deactivated.contains(&update.entry.object_id)
                                || !updates.contains_key(old)
                        })
                {
                    return Err(StoreError::CorruptEvidence);
                }
            }
            if let EntryValue::Blob { purpose, .. } = update.entry.value() {
                if !paired_destinations.contains(path)
                    && (*purpose != BlobPurpose::ProtectedSnapshot
                        || !path.name().is_some_and(|name| name.ends_with(".stage")))
                {
                    return Err(StoreError::CorruptEvidence);
                }
            }
            // Any existing stage which points at an affected destination must
            // still resolve to its same active object. No full history walk.
            if let Some(stages) = self.stage_destinations.get(path) {
                for stage in stages {
                    let source = overlay(stage).ok_or(StoreError::IncompleteEvidence)?;
                    if source.object_id != update.entry.object_id
                        || !matches!(update.entry.value(), EntryValue::Blob { .. })
                    {
                        return Err(StoreError::CorruptEvidence);
                    }
                }
            }
        }
        Ok(())
    }

    /// Parent validates EVERY typed participant/body/escrow delta and borrows
    /// the SAME opaque complete advance proof here; it consumes that full proof
    /// itself. This subtable never claims its Entry subset is a complete batch.
    pub(super) fn apply_updates(
        &mut self,
        delta: ValidatedEntryUpdates,
        proof: &VerifiedBatchAdvance,
    ) -> Result<Vec<EntryPath>, StoreError> {
        self.usable()?;
        if let Err(error) = delta.validate_for(self, proof) {
            self.held = true;
            return Err(error);
        }
        self.held = true;
        let mut removed = Vec::with_capacity(delta.removals.len());
        // Validated retirement removals: whole metadata records only (see
        // check_removals). No IO or fallible step follows.
        for path in delta.removals.keys() {
            if let Some((_, old)) = self.entries.remove(path) {
                self.metadata_blob_bytes = self
                    .metadata_blob_bytes
                    .saturating_sub(metadata_blob_len(&old));
                self.active_objects.remove(&old.object_id);
                self.folded_paths.remove(&path.folded());
                if let Some(parent) = path.parent()
                    && let Some(children) = self.children.get_mut(&parent)
                    && let Some(name) = path.name()
                {
                    children.remove(name);
                }
                removed.push(path.clone());
            }
        }
        // Deactivate stages before transferring their exact object IDs. No IO,
        // decoding or fallible validation follows the first local mutation.
        for (path, update) in &delta.updates {
            if let Some((_, old)) = self.entries.get(path) {
                self.active_objects.remove(&old.object_id);
                if let Some(parent) = path.parent()
                    && let Some(children) = self.children.get_mut(&parent)
                {
                    if let Some(name) = path.name() {
                        children.remove(name);
                    }
                }
            }
            if let EntryValue::PublishedStage { destination } = update.entry.value() {
                self.stage_destinations
                    .entry(destination.clone())
                    .or_default()
                    .insert(path.clone());
            }
        }
        let mut changed = removed;
        for (path, update) in delta.updates {
            self.folded_paths.insert(path.folded(), path.clone());
            if !matches!(update.entry.value(), EntryValue::PublishedStage { .. }) {
                self.active_objects
                    .insert(update.entry.object_id, path.clone());
                if let Some(parent) = path.parent()
                    && let Some(name) = path.name()
                {
                    self.children
                        .entry(parent)
                        .or_default()
                        .insert(name.to_owned());
                }
                if matches!(update.entry.value(), EntryValue::Directory) {
                    self.children.entry(path.clone()).or_default();
                }
            }
            let added = metadata_blob_len(&update.entry);
            if let Some((_, old)) = self
                .entries
                .insert(path.clone(), (update.next, update.entry))
            {
                self.metadata_blob_bytes = self
                    .metadata_blob_bytes
                    .saturating_sub(metadata_blob_len(&old));
            }
            self.metadata_blob_bytes = self.metadata_blob_bytes.saturating_add(added);
            changed.push(path);
        }
        self.generation = delta.next_generation;
        self.held = false;
        Ok(changed)
    }
}

struct PendingEntryUpdate {
    prior: Option<EntryExpectation>,
    next: EntryExpectation,
    entry: StoredEntry,
}
/// Borrowed (prior, entry) view shared by the real validation and dry run.
struct UpdateRef<'a> {
    prior: Option<EntryExpectation>,
    entry: &'a StoredEntry,
}

/// Only fresh verified Entry records can populate this staging builder. There
/// is no raw payload/serialized/scalar constructor or capability mint.
pub(super) struct EntryUpdateBuilder {
    updates: BTreeMap<EntryPath, PendingEntryUpdate>,
    /// Retirement deletes by record key: (prior, next) expectations.
    removals: BTreeMap<RecordKey, (EntryExpectation, EntryExpectation)>,
    failed: bool,
}
impl EntryUpdateBuilder {
    pub(super) fn new() -> Self {
        Self {
            updates: BTreeMap::new(),
            removals: BTreeMap::new(),
            failed: false,
        }
    }
    /// A verified delete item of the batch. Only its key is known here; the
    /// namespace validation resolves it to an exact current row and refuses
    /// anything outside the admitted retirement shapes.
    pub(super) fn observe_delete(
        &mut self,
        record: &VerifiedRecord,
        prior: Option<EntryExpectation>,
    ) -> Result<(), StoreError> {
        let result = (|| {
            if self.failed
                || self.updates.len().saturating_add(self.removals.len()) >= MAX_ENTRY_UPDATES
            {
                return Err(StoreError::ScanLimit);
            }
            let prior = prior.ok_or(StoreError::CorruptEvidence)?;
            let next = record.expectation();
            if !record.is_deleted()
                || prior.revision().checked_add(1) != Some(next.revision())
                || self.removals.insert(record.key(), (prior, next)).is_some()
            {
                return Err(StoreError::CorruptEvidence);
            }
            Ok(())
        })();
        if result.is_err() {
            self.failed = true;
        }
        result
    }
    pub(super) fn observe(
        &mut self,
        record: &VerifiedRecord,
        prior: Option<EntryExpectation>,
    ) -> Result<(), StoreError> {
        let result = (|| {
            if self.failed
                || self.updates.len().saturating_add(self.removals.len()) >= MAX_ENTRY_UPDATES
            {
                return Err(StoreError::ScanLimit);
            }
            // Deletes go through observe_delete; never decode the marker.
            if record.is_deleted() {
                return Err(StoreError::CorruptEvidence);
            }
            let entry = StoredEntry::decode(record)?;
            let next = record.expectation();
            if match prior {
                None => next.revision() != 1,
                Some(old) => old.revision().checked_add(1) != Some(next.revision()),
            } {
                return Err(StoreError::CorruptEvidence);
            }
            let path = entry.path().clone();
            if self.updates.contains_key(&path) {
                return Err(StoreError::CorruptEvidence);
            }
            self.updates
                .insert(path, PendingEntryUpdate { prior, next, entry });
            Ok(())
        })();
        if result.is_err() {
            self.failed = true;
        }
        result
    }
    pub(super) fn count(&self) -> Result<usize, StoreError> {
        if self.failed {
            Err(StoreError::IncompleteEvidence)
        } else {
            Ok(self.updates.len())
        }
    }
}

/// All affected structural checks have succeeded against one actual in-memory
/// namespace generation. No Clone/Deserialize/count constructor; still UNBOUND.
pub(super) struct ValidatedEntryUpdates {
    updates: BTreeMap<EntryPath, PendingEntryUpdate>,
    /// Validated retirement removals: exact current row path -> (prior, next).
    removals: BTreeMap<EntryPath, (EntryExpectation, EntryExpectation)>,
    namespace_nonce: [u8; 32],
    generation: u64,
    next_generation: u64,
}
impl ValidatedEntryUpdates {
    pub(super) fn count(&self) -> usize {
        self.updates.len().saturating_add(self.removals.len())
    }
    pub(super) fn removed_paths(&self) -> impl Iterator<Item = &EntryPath> {
        self.removals.keys()
    }
    pub(super) fn changed_paths(&self) -> impl Iterator<Item = &EntryPath> {
        self.updates.keys()
    }
    pub(super) fn changes(
        &self,
    ) -> impl Iterator<Item = (&StoredEntry, Option<EntryExpectation>, EntryExpectation)> {
        self.updates
            .values()
            .map(|update| (&update.entry, update.prior, update.next))
    }
    pub(super) fn validate_for(
        &self,
        base: &UnboundEntries,
        proof: &VerifiedBatchAdvance,
    ) -> Result<(), StoreError> {
        base.usable()?;
        if self.namespace_nonce != base.namespace_nonce
            || self.generation != base.generation
            || base.generation.checked_add(1) != Some(self.next_generation)
            || self.count() > proof.count()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        for (path, (prior, next)) in &self.removals {
            if next.frame_digest() != proof.head().digest()
                || base.entries.get(path).map(|(expectation, _)| *expectation) != Some(*prior)
            {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        for (path, update) in &self.updates {
            if update.next.frame_digest() != proof.head().digest()
                || base.entries.get(path).map(|(expectation, _)| *expectation) != update.prior
            {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        Ok(())
    }
}

/// Hashing metadata is not an observed-migration proof. The real plan issuer
/// must obtain each source ID/length/hash under its original native custody.
pub(super) struct SourceRosterBuilder {
    hash: Sha256,
    last_path: Option<EntryPath>,
    entries: usize,
    files: usize,
    bytes: u64,
}

#[derive(Clone, Copy, Eq, PartialEq)]
pub(super) struct SourceRoster {
    pub(super) digest: [u8; 32],
    pub(super) entries: usize,
    pub(super) files: usize,
    pub(super) bytes: u64,
}

impl SourceRosterBuilder {
    pub(super) fn new() -> Self {
        let mut hash = Sha256::new();
        hash.update(b"raiun/recovery-journal/preserved-original-roster/format3\0");
        Self {
            hash,
            last_path: None,
            entries: 0,
            files: 0,
            bytes: 0,
        }
    }
    pub(super) fn observe(
        &mut self,
        path: &EntryPath,
        origin: &PreservedOrigin,
    ) -> Result<(), StoreError> {
        path.validate()?;
        if path.0.is_empty()
            || origin.file_index == 0
            || self.last_path.as_ref().is_some_and(|last| last >= path)
            || (origin.directory && (origin.length != 0 || origin.ciphertext_sha256 != [0; 32]))
            || (!origin.directory && origin.ciphertext_sha256 == [0; 32])
        {
            return Err(StoreError::CorruptEvidence);
        }
        self.hash.update(path.key()?);
        self.hash.update([u8::from(origin.directory)]);
        self.hash.update(origin.volume_serial.to_le_bytes());
        self.hash.update(origin.file_index.to_le_bytes());
        self.hash.update(origin.length.to_le_bytes());
        self.hash.update(origin.ciphertext_sha256);
        self.entries = self.entries.checked_add(1).ok_or(StoreError::ScanLimit)?;
        if !origin.directory {
            self.files = self.files.checked_add(1).ok_or(StoreError::ScanLimit)?;
            self.bytes = self
                .bytes
                .checked_add(origin.length)
                .ok_or(StoreError::Quota)?;
        }
        self.last_path = Some(path.clone());
        Ok(())
    }
    pub(super) fn finish(mut self) -> Result<SourceRoster, StoreError> {
        self.hash.update((self.entries as u64).to_le_bytes());
        self.hash.update((self.files as u64).to_le_bytes());
        self.hash.update(self.bytes.to_le_bytes());
        Ok(SourceRoster {
            digest: self.hash.finalize().into(),
            entries: self.entries,
            files: self.files,
            bytes: self.bytes,
        })
    }
}

/// The namespace directory-intent store root inside v2 (must equal
/// `streamed_store::namespace_store::ROOT`).
pub(super) const RETIREMENT_DIRECTORY_STORE: &str = "namespace-v1";

/// Per-row retirement shape (default-deny), shared by writer selection and
/// the committed-batch check. Returns the row's record id, or the fixed
/// label of the first rule it fails.
/// `allow_origin` is true ONLY for offline compaction selection.
fn removal_row_rule<'a>(
    path: &'a EntryPath,
    entry: &StoredEntry,
    allow_origin: bool,
) -> Result<&'a str, &'static str> {
    if !allow_origin && entry.origin().is_some() {
        return Err("shape_origin");
    }
    if !matches!(
        entry.value(),
        EntryValue::InlineProtectedMetadata { .. } | EntryValue::EmptyLock
    ) {
        return Err("shape_value");
    }
    if path.0.len() != 4
        || path.0[0] != crate::streamed_store::V2_STORE_ROOT
        || path.0[1] != RETIREMENT_DIRECTORY_STORE
    {
        return Err("shape_location");
    }
    path.name().and_then(record_id_prefix).ok_or("shape_name")
}

/// `<32 lowercase hex>.<suffix>` record names only; returns the id.
fn record_id_prefix(name: &str) -> Option<&str> {
    let (id, rest) = name.split_at_checked(32)?;
    (rest.starts_with('.')
        && rest.len() > 1
        && id
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)))
    .then_some(id)
}
