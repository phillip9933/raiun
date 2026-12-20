//! Read-only native observation of the original v2 protected recovery tree.
//! No old file is rewritten, removed, renamed, replayed or adopted. The plan
//! alone is neither quota, append, upload nor cutover authority.
use crate::recovery_admission::RecoveryAdmissionLease;
use crate::recovery_body_pack::BodyExtent;
use crate::recovery_journal::JournalContext;
use crate::recovery_pack_entries::{
    BlobPurpose, EntryPath, EntryValue, PreservedOrigin, SourceRoster, SourceRosterBuilder,
    StoredEntry,
};
use crate::recovery_state::RecoveryStateRoot;
use crate::streamed_store::{StoreError, StorePolicy, V2_STORE_ROOT};
use raiun_control_windows::{
    OwnedPrivateReader, PinnedDirectory, PinnedFileIdentity, PrivateDirectory,
};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::OsStr,
    io::{self, Read},
    sync::Arc,
};
use zeroize::Zeroizing;

const BUFFER_BYTES: usize = PrivateDirectory::MAX_METADATA_READ_BYTES as usize;

enum SourceValue {
    Directory(Arc<PrivateDirectory>),
    File {
        directory: Arc<PrivateDirectory>,
        name: String,
        offset: u64,
        purpose: BlobPurpose,
    },
}
struct SourceNode {
    path: EntryPath,
    object_id: [u8; 32],
    origin: PreservedOrigin,
    value: SourceValue,
}

/// Private fields/no Deserialize/Clone/count constructor. It is issued only
/// after every original node was freshly opened under the original quota lease.
pub(super) struct ObservedMigrationPlan {
    state: Arc<RecoveryStateRoot>,
    context: JournalContext,
    nodes: Vec<SourceNode>,
    children: BTreeMap<EntryPath, BTreeSet<String>>,
    roster: SourceRoster,
    concatenation_sha256: [u8; 32],
    nonce: [u8; 32],
    policy: StorePolicy,
}

impl ObservedMigrationPlan {
    pub(super) fn observe(
        lease: &RecoveryAdmissionLease,
        policy: StorePolicy,
    ) -> Result<Self, StoreError> {
        policy.validate()?;
        lease.verify()?;
        crate::recovery_admission::require_legacy_writes(lease.state())?;
        let parent = PinnedDirectory::open(lease.state().path()).map_err(|_| StoreError::Io)?;
        if parent.identity() != lease.state().identity() {
            return Err(StoreError::IncompleteEvidence);
        }
        let root = Arc::new(
            PrivateDirectory::open_under(&parent, OsStr::new(V2_STORE_ROOT))
                .map_err(|_| StoreError::Io)?,
        );
        let path = EntryPath::root().child(V2_STORE_ROOT)?;
        let mut builder = PlanBuilder {
            nodes: Vec::new(),
            children: BTreeMap::new(),
            bytes: 0,
            descriptor_bytes: 0,
            hash: Sha256::new(),
            policy,
        };
        builder.directory(root, path)?;
        // DFS over sorted component names has the same strict Vec-path order
        // used by the sealed roster fold. No unordered filesystem order leaks.
        let mut roster = SourceRosterBuilder::new();
        for node in &builder.nodes {
            roster.observe(&node.path, &node.origin)?;
        }
        let roster = roster.finish()?;
        if roster.bytes != builder.bytes || roster.entries != builder.nodes.len() {
            return Err(StoreError::CorruptEvidence);
        }
        let state = Arc::clone(lease.state());
        state.verify_path().map_err(|_| StoreError::Io)?;
        lease.verify()?;
        crate::recovery_admission::require_legacy_writes(&state)?;
        // These are logical AAD domains, not stored credentials or a claimed
        // account authorization. Native current-user policy and DPAPI remain
        // required independently at every protected access.
        let original = state.identity();
        let context = JournalContext::from_original_state_identity(original)?;
        let mut nonce = [0; 32];
        getrandom::fill(&mut nonce).map_err(|_| StoreError::Io)?;
        if nonce == [0; 32] {
            return Err(StoreError::Io);
        }
        Ok(Self {
            state,
            context,
            nodes: builder.nodes,
            children: builder.children,
            roster,
            concatenation_sha256: builder.hash.finalize().into(),
            nonce,
            policy,
        })
    }
    pub(super) fn context(&self) -> JournalContext {
        self.context
    }
    pub(super) fn source_commitment(&self) -> [u8; 32] {
        self.roster.digest
    }
    pub(super) fn source_entries(&self) -> usize {
        self.roster.entries
    }
    pub(super) fn source_files(&self) -> usize {
        self.roster.files
    }
    pub(super) fn source_bytes(&self) -> u64 {
        self.roster.bytes
    }
    /// Bytes the import will store as ProtectedMetadata Blobs, by the SAME
    /// classification the import applies (measured from the observed tree).
    pub(super) fn metadata_bytes(&self) -> u64 {
        self.nodes
            .iter()
            .filter_map(|node| match &node.value {
                SourceValue::File {
                    purpose: BlobPurpose::ProtectedMetadata,
                    ..
                } => Some(node.origin.length),
                _ => None,
            })
            .fold(0u64, u64::saturating_add)
    }
    pub(super) fn concatenation_sha256(&self) -> [u8; 32] {
        self.concatenation_sha256
    }
    pub(super) fn nonce(&self) -> [u8; 32] {
        self.nonce
    }
    pub(super) fn original_state(&self) -> PinnedFileIdentity {
        self.state.identity()
    }
    pub(super) fn policy(&self) -> StorePolicy {
        self.policy
    }

    /// Fresh current binding of every observed original node. Byte equality
    /// is additionally rechecked by the exact per-file and concatenation hash
    /// as the second pass streams into the precharged new owned body file.
    pub(super) fn verify_native_sources(&self) -> Result<(), StoreError> {
        self.state.verify_path().map_err(|_| StoreError::Io)?;
        for node in &self.nodes {
            match &node.value {
                SourceValue::Directory(directory) => {
                    directory.verify_path().map_err(|_| StoreError::Io)?;
                    if directory.identity() != native(&node.origin) {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    let expected = self
                        .children
                        .get(&node.path)
                        .ok_or(StoreError::IncompleteEvidence)?;
                    let mut actual = BTreeSet::new();
                    for child in std::fs::read_dir(directory.path()).map_err(|_| StoreError::Io)? {
                        if actual.len() >= expected.len() {
                            return Err(StoreError::IncompleteEvidence);
                        }
                        let name = child
                            .map_err(|_| StoreError::Io)?
                            .file_name()
                            .into_string()
                            .map_err(|_| StoreError::CorruptEvidence)?;
                        if !expected.contains(&name) || !actual.insert(name) {
                            return Err(StoreError::IncompleteEvidence);
                        }
                    }
                    if &actual != expected {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    directory.verify_path().map_err(|_| StoreError::Io)?;
                }
                SourceValue::File {
                    directory, name, ..
                } => {
                    let file = directory
                        .open_owned_immutable_file(OsStr::new(name))
                        .map_err(|_| StoreError::Io)?;
                    if file.identity() != native(&node.origin)
                        || file.checked_len().map_err(|_| StoreError::Io)? != node.origin.length
                    {
                        return Err(StoreError::IncompleteEvidence);
                    }
                    file.verify().map_err(|_| StoreError::Io)?;
                }
            }
        }
        self.state.verify_path().map_err(|_| StoreError::Io)
    }

    /// Descriptors only. Actual body identity/claim, copied bytes, full source
    /// roster and all semantic decoders must match before import activation.
    pub(super) fn entries_for_body(
        &self,
        body: PinnedFileIdentity,
    ) -> Result<Vec<StoredEntry>, StoreError> {
        let mut entries = Vec::with_capacity(self.nodes.len());
        for start in (0..self.nodes.len()).step_by(64) {
            entries.extend(self.entries_for_body_range(body, start, 64)?);
        }
        Ok(entries)
    }
    pub(super) fn entries_for_body_range(
        &self,
        body: PinnedFileIdentity,
        start: usize,
        limit: usize,
    ) -> Result<Vec<StoredEntry>, StoreError> {
        if body.file_index == 0 || body.volume_serial != self.state.identity().volume_serial {
            return Err(StoreError::Invalid);
        }
        if limit == 0 || limit > 64 || start > self.nodes.len() {
            return Err(StoreError::Invalid);
        }
        let end = start
            .checked_add(limit)
            .ok_or(StoreError::ScanLimit)?
            .min(self.nodes.len());
        self.nodes[start..end]
            .iter()
            .map(|node| {
                let value = match &node.value {
                    SourceValue::Directory(_) => EntryValue::Directory,
                    SourceValue::File { .. } if node.origin.length == 0 => EntryValue::EmptyLock,
                    SourceValue::File {
                        offset, purpose, ..
                    } => EntryValue::Blob {
                        purpose: *purpose,
                        extent: BodyExtent::describe(
                            body,
                            *offset,
                            node.origin.length,
                            node.origin.ciphertext_sha256,
                        )?,
                    },
                };
                StoredEntry::new(
                    node.path.clone(),
                    node.object_id,
                    value,
                    Some(node.origin.clone()),
                )
            })
            .collect()
    }
    pub(super) fn reader(self: &Arc<Self>) -> Result<OriginalCiphertextReader, StoreError> {
        self.verify_native_sources()?;
        Ok(OriginalCiphertextReader {
            plan: Arc::clone(self),
            next: 0,
            active: None,
            active_count: 0,
            active_hash: Sha256::new(),
            failed: false,
        })
    }
}

fn native(origin: &PreservedOrigin) -> PinnedFileIdentity {
    PinnedFileIdentity {
        volume_serial: origin.volume_serial,
        file_index: origin.file_index,
    }
}

/// Per-node descriptor debit `observe` charges against the metadata scan
/// budget; exposed so the compaction export check mirrors it exactly.
pub(super) const SOURCE_NODE_DESCRIPTOR_BYTES: u64 = std::mem::size_of::<SourceNode>() as u64;
/// Per-listed-name descriptor overhead `observe` charges (plus name length).
pub(super) const SOURCE_NAME_DESCRIPTOR_BYTES: u64 = (std::mem::size_of::<String>() * 2) as u64;

struct PlanBuilder {
    nodes: Vec<SourceNode>,
    children: BTreeMap<EntryPath, BTreeSet<String>>,
    bytes: u64,
    descriptor_bytes: u64,
    hash: Sha256,
    policy: StorePolicy,
}
impl PlanBuilder {
    fn debit(&mut self, path: &EntryPath) -> Result<(), StoreError> {
        if self.nodes.len() >= self.policy.max_entries {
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
    fn object_id() -> Result<[u8; 32], StoreError> {
        let mut id = [0; 32];
        getrandom::fill(&mut id).map_err(|_| StoreError::Io)?;
        if id == [0; 32] {
            Err(StoreError::Io)
        } else {
            Ok(id)
        }
    }
    fn directory(
        &mut self,
        directory: Arc<PrivateDirectory>,
        path: EntryPath,
    ) -> Result<(), StoreError> {
        self.debit(&path)?;
        directory.verify_path().map_err(|_| StoreError::Io)?;
        let id = directory.identity();
        self.nodes.push(SourceNode {
            path: path.clone(),
            object_id: Self::object_id()?,
            origin: PreservedOrigin {
                directory: true,
                volume_serial: id.volume_serial,
                file_index: id.file_index,
                length: 0,
                ciphertext_sha256: [0; 32],
            },
            value: SourceValue::Directory(Arc::clone(&directory)),
        });
        let mut names = BTreeSet::new();
        let mut folded = BTreeSet::new();
        for item in std::fs::read_dir(directory.path()).map_err(|_| StoreError::Io)? {
            if names
                .len()
                .checked_add(self.nodes.len())
                .is_none_or(|n| n > self.policy.max_entries)
            {
                return Err(StoreError::ScanLimit);
            }
            let name = item
                .map_err(|_| StoreError::Io)?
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
        self.children.insert(path.clone(), names.clone());
        for name in names {
            let child_path = path.child(&name)?;
            match directory.open_existing_child(OsStr::new(&name)) {
                Ok(child) => self.directory(Arc::new(child), child_path)?,
                Err(_) => self.file(Arc::clone(&directory), name, child_path)?,
            }
        }
        directory.verify_path().map_err(|_| StoreError::Io)
    }
    fn file(
        &mut self,
        directory: Arc<PrivateDirectory>,
        name: String,
        path: EntryPath,
    ) -> Result<(), StoreError> {
        self.debit(&path)?;
        let mut file = directory
            .open_owned_immutable_file(OsStr::new(&name))
            .map_err(|_| StoreError::Io)?;
        let id = file.identity();
        let length = file.checked_len().map_err(|_| StoreError::Io)?;
        let offset = self.bytes;
        self.bytes = self.bytes.checked_add(length).ok_or(StoreError::Quota)?;
        if self.bytes > self.policy.max_state_bytes {
            return Err(StoreError::Quota);
        }
        let mut buffer = Zeroizing::new(vec![0; BUFFER_BYTES]);
        let mut hash = Sha256::new();
        let mut remaining = length;
        let mut prefix = Vec::new();
        while remaining != 0 {
            let count = remaining.min(BUFFER_BYTES as u64) as usize;
            file.read_exact(&mut buffer[..count])
                .map_err(|_| StoreError::Io)?;
            if prefix.is_empty() {
                prefix.extend_from_slice(&buffer[..count.min(8)]);
            }
            hash.update(&buffer[..count]);
            self.hash.update(&buffer[..count]);
            remaining -= count as u64;
        }
        // Zero-length quota locks may be held by another exact immutable lock
        // handle; no byte-range read is needed to prove their checked EOF.
        if length != 0 {
            let mut extra = [0];
            if file.read(&mut extra).map_err(|_| StoreError::Io)? != 0 {
                return Err(StoreError::CorruptEvidence);
            }
        }
        if file.checked_len().map_err(|_| StoreError::Io)? != length {
            return Err(StoreError::IncompleteEvidence);
        }
        file.verify().map_err(|_| StoreError::Io)?;
        let purpose = if prefix == b"RAIUNSC2"
            || length > crate::streamed_snapshot::MAX_SNAPSHOT_MANIFEST_BYTES as u64
        {
            BlobPurpose::ProtectedSnapshot
        } else {
            BlobPurpose::ProtectedMetadata
        };
        self.nodes.push(SourceNode {
            path,
            object_id: Self::object_id()?,
            origin: PreservedOrigin {
                directory: false,
                volume_serial: id.volume_serial,
                file_index: id.file_index,
                length,
                ciphertext_sha256: hash.finalize().into(),
            },
            value: SourceValue::File {
                directory,
                name,
                offset,
                purpose,
            },
        });
        Ok(())
    }
}

/// Sequential concatenation of already protected ORIGINAL bytes. No plaintext
/// decoding or host path/handle escape. Each selected immutable source is
/// freshly rebound and its exact hash checked before moving to the next one.
pub(super) struct OriginalCiphertextReader {
    plan: Arc<ObservedMigrationPlan>,
    next: usize,
    active: Option<(usize, OwnedPrivateReader)>,
    active_count: u64,
    active_hash: Sha256,
    failed: bool,
}
impl OriginalCiphertextReader {
    fn read_checked(&mut self, buffer: &mut [u8]) -> Result<usize, StoreError> {
        if buffer.is_empty() {
            return Ok(0);
        }
        loop {
            if let Some((index, file)) = &mut self.active {
                let origin = &self.plan.nodes[*index].origin;
                let left = origin
                    .length
                    .checked_sub(self.active_count)
                    .ok_or(StoreError::CorruptEvidence)?;
                if left == 0 {
                    let mut extra = [0];
                    if file.read(&mut extra).map_err(|_| StoreError::Io)? != 0
                        || <[u8; 32]>::from(self.active_hash.clone().finalize())
                            != origin.ciphertext_sha256
                    {
                        return Err(StoreError::CorruptEvidence);
                    }
                    file.verify().map_err(|_| StoreError::Io)?;
                    self.active = None;
                    self.active_count = 0;
                    self.active_hash = Sha256::new();
                    continue;
                }
                let count = left.min(buffer.len() as u64).min(BUFFER_BYTES as u64) as usize;
                let got = file
                    .read(&mut buffer[..count])
                    .map_err(|_| StoreError::Io)?;
                if got == 0 {
                    return Err(StoreError::CorruptEvidence);
                }
                self.active_hash.update(&buffer[..got]);
                self.active_count += got as u64;
                return Ok(got);
            }
            if self.next == self.plan.nodes.len() {
                self.plan.verify_native_sources()?;
                return Ok(0);
            }
            let index = self.next;
            self.next += 1;
            let node = &self.plan.nodes[index];
            if let SourceValue::File {
                directory, name, ..
            } = &node.value
            {
                let file = directory
                    .open_owned_immutable_file(OsStr::new(name))
                    .map_err(|_| StoreError::Io)?;
                if file.identity() != native(&node.origin)
                    || file.checked_len().map_err(|_| StoreError::Io)? != node.origin.length
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                if node.origin.length == 0 {
                    file.verify().map_err(|_| StoreError::Io)?;
                    continue;
                }
                self.active = Some((index, file));
            }
        }
    }
}
impl Read for OriginalCiphertextReader {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if self.failed {
            return Err(io::Error::other(StoreError::IncompleteEvidence));
        }
        let result = self.read_checked(buffer);
        if result.is_err() {
            self.failed = true;
        }
        result.map_err(io::Error::other)
    }
}
