//! Writable virtual Directory over the installed Live packed owner.
//!
//! Reads copy the CURRENT committed object out under the owner lock and never
//! retain an Arc of the entry table, so writes on any thread are never blocked
//! by a reader view. Every mutation is one typed, prepaid, witnessed owner
//! commit; there is no loose-file fallback. Logical object IDs are never NTFS
//! file IDs. This adapter grants no upload, dispatch or native authority.
use super::*;
use crate::recovery_body_pack::BodyExtentReader;
use crate::recovery_pack_entries::{EntryPath, EntryValue, StoredEntry};
use crate::recovery_pack_runtime::{PackedObject, PackedRuntimeOwner};
use raiun_control_windows::{PinnedFileIdentity, PrivateDirectory};
use std::ffi::OsString;
use std::io::SeekFrom;
use std::sync::Mutex;
use std::time::{Duration, Instant};

// No artificial per-file cap: a `.stage` body streams through a private
// CIPHERTEXT-ONLY spool file (see SpoolStage). Its size is bounded only by the
// original capture checks (max_content_bytes, 2x reservation inventory) and
// by the escrow grant that must admit the body before its single append.
/// Bounded in-directory retry for cross-thread Busy from a writer while the
/// owner is briefly not exclusive; never surfaced to upload code before this.
const BUSY_DEADLINE: Duration = Duration::from_millis(30_000);

static OWNERS: Mutex<Vec<(PinnedFileIdentity, Arc<PackedRuntimeOwner>)>> = Mutex::new(Vec::new());

/// Process-global installation keyed by the physical state-root identity.
/// A second owner for the same root is refused.
pub(crate) fn install(owner: Arc<PackedRuntimeOwner>) -> Result<(), StoreError> {
    let mut owners = OWNERS.lock().map_err(|_| StoreError::Io)?;
    let identity = owner.state_identity();
    if owners.iter().any(|(installed, _)| *installed == identity) {
        return Err(StoreError::Busy);
    }
    owners.push((identity, owner));
    Ok(())
}

/// The only installed owner, when exactly one exists in this process.
pub(crate) fn single_installed() -> Option<Arc<PackedRuntimeOwner>> {
    let owners = OWNERS.lock().ok()?;
    match owners.as_slice() {
        [(_, owner)] => Some(Arc::clone(owner)),
        _ => None,
    }
}

pub(crate) fn installed_for(identity: PinnedFileIdentity) -> Option<Arc<PackedRuntimeOwner>> {
    OWNERS
        .lock()
        .ok()?
        .iter()
        .find(|(installed, _)| *installed == identity)
        .map(|(_, owner)| Arc::clone(owner))
}

/// The packed v2 root (`cloud-files-edit-journal-v2` inside the namespace).
pub(super) fn packed_root(
    owner: Arc<PackedRuntimeOwner>,
) -> Result<Arc<dyn Directory>, StoreError> {
    // The v2 Directory row may be absent on a store that had no loose v2
    // tree at migration; it is created together with its first child row.
    let path = EntryPath::root().child(V2_STORE_ROOT)?;
    let directory = PackedRuntimeDirectory { owner, path };
    directory.verify()?;
    Ok(Arc::new(directory))
}

fn retry_busy<T>(mut operation: impl FnMut() -> Result<T, StoreError>) -> Result<T, StoreError> {
    let deadline = Instant::now() + BUSY_DEADLINE;
    loop {
        match operation() {
            Err(StoreError::Busy) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(1));
            }
            result => return result,
        }
    }
}

fn fresh_object_id() -> Result<[u8; 32], StoreError> {
    let mut id = [0; 32];
    getrandom::fill(&mut id).map_err(|_| StoreError::Io)?;
    if id == [0; 32] {
        return Err(StoreError::Io);
    }
    Ok(id)
}

struct PackedRuntimeDirectory {
    owner: Arc<PackedRuntimeOwner>,
    path: EntryPath,
}

impl PackedRuntimeDirectory {
    fn identity(&self, object_id: [u8; 32]) -> Result<Identity, StoreError> {
        Ok(Identity::Packed {
            store_id: self.owner.store_id()?,
            object_id,
        })
    }
    /// Only the namespace's v2 root itself may be virtually absent.
    fn is_virtual_root(&self) -> Result<bool, StoreError> {
        Ok(self.path == EntryPath::root().child(V2_STORE_ROOT)?)
    }
    /// Ok(true) present Directory, Ok(false) absent virtual root, else refuse.
    fn present(&self) -> Result<bool, StoreError> {
        match self.owner.read_object(&self.path)? {
            Some(PackedObject::Directory) => Ok(true),
            None if self.is_virtual_root()? => Ok(false),
            _ => Err(StoreError::IncompleteEvidence),
        }
    }
    fn commit_new(&self, path: EntryPath, value: EntryValue) -> Result<[u8; 32], StoreError> {
        let object_id = fresh_object_id()?;
        let entry = StoredEntry::new(path, object_id, value, None)?;
        let mut rows = Vec::new();
        if !self.present()? {
            rows.push((
                StoredEntry::new(
                    self.path.clone(),
                    fresh_object_id()?,
                    EntryValue::Directory,
                    None,
                )?,
                None,
            ));
        }
        rows.push((entry, None));
        retry_busy(|| self.owner.commit_entries(None, rows.clone()))?;
        Ok(object_id)
    }
    fn create_with_target(
        &self,
        name: &str,
        target: Option<crate::LocalFileIdentity>,
    ) -> Result<(Box<dyn StageWrite>, Identity), StoreError> {
        let path = self.path.child(name)?;
        if name.ends_with(".lock") {
            // Create-only, exactly like CREATE_NEW: an existing lock refuses.
            if self.owner.read_object(&path)?.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            let object_id = self.commit_new(path, EntryValue::EmptyLock)?;
            return Ok((Box::new(EmptyStage), self.identity(object_id)?));
        }
        if name.ends_with(".stage") {
            if self.owner.read_object(&path)?.is_some() {
                return Err(StoreError::IncompleteEvidence);
            }
            let object_id = fresh_object_id()?;
            let identity = self.identity(object_id)?;
            let directory = self.owner.spool_directory()?;
            let name = OsString::from(format!("{}.spool", hex(&object_id)));
            let (file, file_identity) = directory.create_new_file(&name).map_err(io_error)?;
            return Ok((
                Box::new(SpoolStage {
                    owner: Arc::clone(&self.owner),
                    path,
                    object_id,
                    target,
                    directory,
                    name,
                    file_identity,
                    spool: Mutex::new(Spool {
                        file: Some(file),
                        digest: Sha256::new(),
                        length: 0,
                        committed: false,
                        failed: false,
                    }),
                }),
                identity,
            ));
        }
        Err(StoreError::Invalid)
    }
}

impl Directory for PackedRuntimeDirectory {
    fn verify(&self) -> Result<(), StoreError> {
        self.present().map(|_| ())
    }
    fn external_recovery_usage(&self, _policy: StorePolicy) -> Result<(u64, usize), StoreError> {
        // Packed inventory comes entirely from packed_usage (typed accounting,
        // which already includes every escrow liability and the bootstrap).
        Ok((0, 0))
    }
    fn packed_usage(&self) -> Option<Result<(u64, usize), StoreError>> {
        Some(self.owner.capacity_usage())
    }
    fn note_scope(&self, key: &str, scope: &EditJournalScope) -> Result<(), StoreError> {
        self.owner.note_scope(key, scope)
    }
    fn entries(&self, limit: usize) -> Result<Vec<String>, StoreError> {
        if !self.present()? {
            return Ok(Vec::new());
        }
        self.owner.read_children(&self.path, limit)
    }
    fn selected_record_entries(
        &self,
        record_id: &str,
        limit: usize,
    ) -> Result<Option<Vec<String>>, StoreError> {
        if !self.present()? {
            return Ok(Some(Vec::new()));
        }
        Ok(Some(self.owner.read_selected_record_entries(
            &self.path, record_id, limit,
        )?))
    }
    fn child(&self, name: &str, create: bool) -> Result<Arc<dyn Directory>, StoreError> {
        let path = self.path.child(name)?;
        match self.owner.read_object(&path)? {
            Some(PackedObject::Directory) => {}
            None if create => {
                self.commit_new(path.clone(), EntryValue::Directory)?;
            }
            _ => return Err(StoreError::IncompleteEvidence),
        }
        Ok(Arc::new(Self {
            owner: Arc::clone(&self.owner),
            path,
        }))
    }
    fn create(&self, name: &str) -> Result<(Box<dyn StageWrite>, Identity), StoreError> {
        self.create_with_target(name, None)
    }
    fn create_stage_for(
        &self,
        name: &str,
        target: crate::LocalFileIdentity,
    ) -> Result<(Box<dyn StageWrite>, Identity), StoreError> {
        self.create_with_target(name, Some(target))
    }
    fn persist_metadata_atomic(&self, name: &str, sealed: &[u8]) -> Result<bool, StoreError> {
        // Create-only InlineProtectedMetadata insert. An existing row refuses
        // (CAS/dry run), exactly as validate_updates refuses any replace.
        let path = self.path.child(name)?;
        self.commit_new(
            path,
            EntryValue::InlineProtectedMetadata {
                sealed: sealed.to_vec(),
            },
        )?;
        Ok(true)
    }
    fn file_create_duplicate(
        &self,
        scope: &EditJournalScope,
        snapshot_commitment: &[u8; 32],
        file: crate::LocalFileIdentity,
        parent: crate::LocalFileIdentity,
        name: &str,
    ) -> Result<Option<bool>, StoreError> {
        self.owner
            .file_create_duplicate(scope, snapshot_commitment, file, parent, name)
    }
    fn open(&self, name: &str) -> Result<Box<dyn PinnedRead>, StoreError> {
        let path = self.path.child(name)?;
        let (object_id, kind) = match self
            .owner
            .read_object(&path)?
            .ok_or(StoreError::IncompleteEvidence)?
        {
            PackedObject::EmptyLock { object_id } => (object_id, ReadKind::Lock),
            PackedObject::Inline { object_id, sealed } => (
                object_id,
                ReadKind::Inline {
                    sealed,
                    position: 0,
                },
            ),
            PackedObject::Body { object_id, extent } => {
                (object_id, ReadKind::Body(self.owner.open_body(extent)?))
            }
            PackedObject::Directory | PackedObject::PublishedStage => {
                return Err(StoreError::IncompleteEvidence);
            }
        };
        Ok(Box::new(PackedRuntimeRead {
            identity: self.identity(object_id)?,
            owner: Arc::clone(&self.owner),
            path,
            object_id,
            kind,
            locked: false,
        }))
    }
    fn metadata_sizes(&self, names: &[String]) -> Result<Vec<u64>, StoreError> {
        self.owner.read_sizes(&self.path, names)
    }
    fn publish(&self, stage: &str, final_name: &str, identity: Identity) -> Result<(), StoreError> {
        let Identity::Packed {
            store_id,
            object_id,
        } = identity
        else {
            return Err(StoreError::IncompleteEvidence);
        };
        if store_id != self.owner.store_id()? {
            return Err(StoreError::IncompleteEvidence);
        }
        let stage = self.path.child(stage)?;
        let destination = self.path.child(final_name)?;
        retry_busy(|| self.owner.publish_stage(&stage, &destination, object_id))?;
        Ok(())
    }
}

struct Spool {
    file: Option<std::fs::File>,
    digest: Sha256,
    length: u64,
    committed: bool,
    failed: bool,
}

/// Streams the already-sealed snapshot CONTAINER ciphertext written by
/// encode_snapshot (never plaintext) into a private create-new spool file in
/// the state root's SPOOL_ROOT, hashing and counting as it goes. sync()
/// streams the same file into exactly one prepaid body commit (the native
/// append re-hashes and checks EOF/length). The spool is never read as
/// recovery evidence and is deleted by exact identity when this stage drops;
/// a crash leftover stays and is charged by every full inventory.
struct SpoolStage {
    owner: Arc<PackedRuntimeOwner>,
    path: EntryPath,
    object_id: [u8; 32],
    target: Option<crate::LocalFileIdentity>,
    directory: Arc<PrivateDirectory>,
    name: OsString,
    file_identity: PinnedFileIdentity,
    spool: Mutex<Spool>,
}
impl Write for SpoolStage {
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        let spool = self
            .spool
            .get_mut()
            .map_err(|_| io::Error::other(StoreError::Io))?;
        if spool.committed || spool.failed {
            return Err(io::Error::other(StoreError::IncompleteEvidence));
        }
        let file = spool
            .file
            .as_mut()
            .ok_or_else(|| io::Error::other(StoreError::IncompleteEvidence))?;
        let next = spool.length.checked_add(buffer.len() as u64);
        if next.is_none() || file.write_all(buffer).is_err() {
            spool.failed = true;
            return Err(io::Error::other(StoreError::Io));
        }
        spool.digest.update(buffer);
        spool.length = next.unwrap_or(spool.length);
        Ok(buffer.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        let spool = self
            .spool
            .get_mut()
            .map_err(|_| io::Error::other(StoreError::Io))?;
        match spool.file.as_mut() {
            Some(file) => file.flush(),
            None => Ok(()),
        }
    }
}
impl StageWrite for SpoolStage {
    fn sync(&self) -> Result<(), StoreError> {
        let mut guard = self.spool.lock().map_err(|_| StoreError::Io)?;
        let spool = &mut *guard;
        if spool.committed {
            return Ok(());
        }
        if spool.failed || spool.length == 0 {
            return Err(StoreError::IncompleteEvidence);
        }
        let length = spool.length;
        let sha256: [u8; 32] = spool.digest.clone().finalize().into();
        let file = spool.file.as_mut().ok_or(StoreError::IncompleteEvidence)?;
        file.flush().map_err(io_error)?;
        let result = retry_busy(|| {
            // Busy is refused before any byte of the source is consumed.
            file.seek(SeekFrom::Start(0)).map_err(io_error)?;
            let mut source = (&mut *file).take(length);
            self.owner.commit_body(
                None,
                self.target,
                &mut source,
                length,
                sha256,
                self.path.clone(),
                self.object_id,
            )
        });
        match result {
            Ok(_) => {
                spool.committed = true;
                Ok(())
            }
            Err(error) => {
                spool.failed = true;
                Err(error)
            }
        }
    }
}
impl Drop for SpoolStage {
    fn drop(&mut self) {
        // Release the write handle first (no-delete sharing), then delete the
        // exact spool identity. Failure retains a charged, non-authoritative file.
        if let Ok(spool) = self.spool.get_mut() {
            drop(spool.file.take());
        }
        if let Ok(file) = self
            .directory
            .open_delete_candidate(&self.name, self.file_identity)
        {
            let _ = file.delete();
        }
    }
}

enum ReadKind {
    Body(BodyExtentReader),
    Inline {
        sealed: Zeroizing<Vec<u8>>,
        position: usize,
    },
    Lock,
}

struct PackedRuntimeRead {
    owner: Arc<PackedRuntimeOwner>,
    path: EntryPath,
    object_id: [u8; 32],
    identity: Identity,
    kind: ReadKind,
    locked: bool,
}
impl Drop for PackedRuntimeRead {
    fn drop(&mut self) {
        if self.locked {
            self.owner.unlock_path(&self.path);
        }
    }
}
impl PinnedRead for PackedRuntimeRead {
    fn identity(&self) -> Identity {
        self.identity
    }
    fn len(&self) -> Result<u64, StoreError> {
        self.verify()?;
        Ok(match &self.kind {
            ReadKind::Body(reader) => reader.extent().length(),
            ReadKind::Inline { sealed, .. } => sealed.len() as u64,
            ReadKind::Lock => 0,
        })
    }
    fn verify(&self) -> Result<(), StoreError> {
        self.owner.object_current(&self.path, self.object_id)?;
        if let ReadKind::Body(reader) = &self.kind {
            reader.verify()?;
        }
        Ok(())
    }
    fn lock_exclusive(&mut self) -> Result<(), StoreError> {
        if !matches!(self.kind, ReadKind::Lock) || self.locked {
            return Err(StoreError::IncompleteEvidence);
        }
        self.verify()?;
        self.owner.try_lock_path(&self.path)?;
        self.locked = true;
        Ok(())
    }
}
impl Read for PackedRuntimeRead {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        match &mut self.kind {
            ReadKind::Body(reader) => reader.read(output),
            ReadKind::Inline { sealed, position } => {
                let count = sealed.len().saturating_sub(*position).min(output.len());
                output[..count].copy_from_slice(&sealed[*position..*position + count]);
                *position += count;
                Ok(count)
            }
            ReadKind::Lock => Ok(0),
        }
    }
}
impl Seek for PackedRuntimeRead {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        let length = match &mut self.kind {
            ReadKind::Body(reader) => return reader.seek(from),
            ReadKind::Inline { sealed, .. } => sealed.len() as i128,
            ReadKind::Lock => 0,
        };
        let current = match &self.kind {
            ReadKind::Inline { position, .. } => *position as i128,
            _ => 0,
        };
        let next = match from {
            SeekFrom::Start(value) => i128::from(value),
            SeekFrom::End(delta) => length + i128::from(delta),
            SeekFrom::Current(delta) => current + i128::from(delta),
        };
        if next < 0 || next > length {
            return Err(io::Error::other(StoreError::Invalid));
        }
        if let ReadKind::Inline { position, .. } = &mut self.kind {
            *position = next as usize;
        }
        Ok(next as u64)
    }
}
