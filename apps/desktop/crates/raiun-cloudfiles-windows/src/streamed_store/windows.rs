//! Windows-only safe adapter. Native policy remains in control-windows.
use super::*;
use crate::recovery_state::RecoveryStateRoot;
use raiun_control_windows::{
    OwnedPrivateReader, PinnedDirectory, PinnedFileIdentity, PrivateDirectory,
    PrivateMetadataReadError,
};
use std::{ffi::OsStr, fs::File, path::PathBuf, sync::Mutex};

const _: () = assert!(PrivateDirectory::MAX_METADATA_READ_BYTES >= META_LIMIT as u64);

struct WindowsDirectory {
    directory: Arc<PrivateDirectory>,
    _admitted_state: Arc<RecoveryStateRoot>,
    metadata_reads: Option<Arc<Mutex<QueryMetadataReads>>>,
}

// Scheduling bounds only; reaching either limit retains ordinary checked reads.
// The byte charge covers sealed/name/path capacities and each entry header.
// The reader cap also bounds retained pin/proof instances; their ancestor
// allocations and container overhead are additional, not total process memory.
const MAX_QUERY_METADATA_BYTES: usize = 4 * 1024 * 1024;
const MAX_QUERY_METADATA_READERS: usize = 256;

#[derive(Default)]
struct QueryMetadataReads {
    entries: Vec<Arc<PinnedMetadata>>,
    bytes: usize,
    pending: usize,
    pending_bytes: usize,
}
struct PinnedMetadata {
    directory: PinnedFileIdentity,
    directory_path: PathBuf,
    name: String,
    reader: OwnedPrivateReader,
    identity: PinnedFileIdentity,
    length: u64,
    sealed: Zeroizing<Vec<u8>>,
}
impl PinnedMetadata {
    fn base_charge(directory_path: &PathBuf, name: &String) -> Option<usize> {
        std::mem::size_of::<Self>()
            .checked_add(2 * std::mem::size_of::<usize>())?
            .checked_add(std::mem::size_of::<Arc<Self>>())?
            .checked_add(directory_path.capacity())?
            .checked_add(name.capacity())
    }
    fn charge(&self) -> Option<usize> {
        Self::base_charge(&self.directory_path, &self.name)?.checked_add(self.sealed.capacity())
    }
    fn reuse(
        &self,
        limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), StoreError>,
    ) -> Result<Vec<u8>, StoreError> {
        // Fresh native proof runs outside the short memo lookup mutex.
        if self.reader.identity() != self.identity
            || self.reader.checked_len().map_err(io_error)? != self.length
            || self.length == 0
            || self.length > limit
        {
            return Err(StoreError::CorruptEvidence);
        }
        debit(self.length)?;
        // Initial checked read proved EOF; the exact handle still excludes
        // write/delete sharing. Each logical reuse retains its own debit.
        let bytes = self.sealed.to_vec();
        self.reader.verify().map_err(io_error)?;
        Ok(bytes)
    }
}

// Pending immutable-reader admissions reserve both a slot and a conservative
// maximum payload charge before IO. Every exit releases the reservation.
struct PendingMetadata<'memo> {
    memo: &'memo Mutex<QueryMetadataReads>,
    charge: usize,
    active: bool,
}
impl<'memo> PendingMetadata<'memo> {
    fn reserve(
        memo: &'memo Mutex<QueryMetadataReads>,
        charge: usize,
    ) -> Result<Option<Self>, StoreError> {
        let mut state = memo.lock().map_err(|_| StoreError::Io)?;
        let total = state
            .bytes
            .checked_add(state.pending_bytes)
            .and_then(|bytes| bytes.checked_add(charge));
        if state
            .entries
            .len()
            .checked_add(state.pending)
            .is_none_or(|readers| readers >= MAX_QUERY_METADATA_READERS)
            || total.is_none_or(|bytes| bytes > MAX_QUERY_METADATA_BYTES)
        {
            return Ok(None);
        }
        state.pending += 1;
        state.pending_bytes += charge;
        Ok(Some(Self {
            memo,
            charge,
            active: true,
        }))
    }
    fn finish(mut self, entry: PinnedMetadata) -> Result<Vec<u8>, StoreError> {
        // Never copy ciphertext or validate native handles under the memo lock.
        let bytes = entry.sealed.to_vec();
        let charge = entry.charge();
        let mut state = self.memo.lock().map_err(|_| StoreError::Io)?;
        state.pending -= 1;
        state.pending_bytes -= self.charge;
        self.active = false;
        if !state.entries.iter().any(|prior| {
            prior.directory == entry.directory
                && prior.directory_path == entry.directory_path
                && prior.name == entry.name
        }) && state.entries.len() + state.pending < MAX_QUERY_METADATA_READERS
            && let Some(total) = charge.and_then(|charge| state.bytes.checked_add(charge))
            && total
                .checked_add(state.pending_bytes)
                .is_some_and(|bytes| bytes <= MAX_QUERY_METADATA_BYTES)
        {
            state.entries.push(Arc::new(entry));
            state.bytes = total;
        }
        Ok(bytes)
    }
}
impl Drop for PendingMetadata<'_> {
    fn drop(&mut self) {
        if self.active {
            let mut state = self
                .memo
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.pending -= 1;
            state.pending_bytes -= self.charge;
        }
    }
}

fn metadata_read_error(error: PrivateMetadataReadError) -> StoreError {
    match error {
        PrivateMetadataReadError::InvalidLength => StoreError::CorruptEvidence,
        PrivateMetadataReadError::Budget => StoreError::ScanLimit,
        PrivateMetadataReadError::Io(error) => io_error(error),
    }
}

// Control owns native validation. Preserve the caller's exact typed debit error
// instead of collapsing cancellation/exhaustion into a different StoreError.
fn with_native_debit<T>(
    debit: &mut dyn FnMut(u64) -> Result<(), StoreError>,
    read: impl FnOnce(
        &mut dyn FnMut(u64) -> Result<(), PrivateMetadataReadError>,
    ) -> Result<T, PrivateMetadataReadError>,
) -> Result<T, StoreError> {
    let mut debit_error = None;
    let result = read(&mut |length| {
        debit(length).map_err(|error| {
            debit_error = Some(error);
            PrivateMetadataReadError::Budget
        })
    });
    result.map_err(|error| debit_error.unwrap_or_else(|| metadata_read_error(error)))
}

impl WindowsDirectory {
    fn read_query_metadata(
        &self,
        memo: &Mutex<QueryMetadataReads>,
        name: &str,
        limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), StoreError>,
    ) -> Result<Vec<u8>, StoreError> {
        if limit > PrivateDirectory::MAX_METADATA_READ_BYTES {
            return Err(StoreError::CorruptEvidence);
        }
        let directory = self.directory.identity();
        let path = self.directory.path().as_os_str();
        let cached = {
            let memo = memo.lock().map_err(|_| StoreError::Io)?;
            memo.entries
                .iter()
                .find(|entry| {
                    entry.directory == directory
                        && entry.directory_path.as_os_str() == path
                        && entry.name == name
                })
                .cloned()
        };
        if let Some(entry) = cached {
            return entry.reuse(limit, debit);
        }
        let directory_path = self.directory.path().to_owned();
        let owned_name = name.to_owned();
        let reservation =
            PinnedMetadata::base_charge(&directory_path, &owned_name).and_then(|charge| {
                usize::try_from(limit)
                    .ok()
                    .and_then(|limit| charge.checked_add(limit))
            });
        let reservation = match reservation {
            Some(charge) => PendingMetadata::reserve(memo, charge)?,
            None => None,
        };
        let Some(reservation) = reservation else {
            return with_native_debit(debit, |debit| {
                self.directory
                    .read_metadata_with_debit(OsStr::new(name), limit, debit)
            });
        };
        let (bytes, reader) = with_native_debit(debit, |debit| {
            self.directory
                .read_metadata_pinned_with_debit(OsStr::new(name), limit, debit)
        })?;
        reservation.finish(PinnedMetadata {
            directory,
            directory_path,
            name: owned_name,
            identity: reader.identity(),
            length: bytes.len() as u64,
            reader,
            sealed: Zeroizing::new(bytes),
        })
    }
}
/// Routed v2 root. With a Live packed owner installed for this exact
/// physical state root, every open/create goes to the packed owner. A v3 pack
/// entry WITHOUT an installed owner fails closed: loose v2 state is never
/// read or written as authority beside a pack (no fallback).
pub(super) fn root(
    state: Arc<RecoveryStateRoot>,
    name: &str,
    create: bool,
) -> Result<Arc<dyn Directory>, StoreError> {
    if name != V2_STORE_ROOT {
        return Err(StoreError::Invalid);
    }
    if let Some(owner) = super::sqlite_recovery_runtime::installed_for(state.identity()) {
        return owner.root();
    }
    if let Some(owner) = super::packed_runtime_directory::installed_for(state.identity()) {
        return super::packed_runtime_directory::packed_root(owner);
    }
    require_no_unowned_pack(&state)?;
    loose_root(state, name, create)
}

/// Fail closed when a v3 pack entry (or any non-absent entry of that name)
/// exists but no Live owner is installed for this state root.
fn require_no_unowned_pack(state: &RecoveryStateRoot) -> Result<(), StoreError> {
    state.verify_path().map_err(io_error)?;
    match std::fs::symlink_metadata(state.path().join(crate::recovery_admission::PACK_ROOT)) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        _ => Err(StoreError::IncompleteEvidence),
    }
}

fn loose_root(
    state: Arc<RecoveryStateRoot>,
    name: &str,
    create: bool,
) -> Result<Arc<dyn Directory>, StoreError> {
    if create {
        crate::recovery_admission::require_legacy_writes(&state)?;
    }
    state.verify_path().map_err(io_error)?;
    let parent = PinnedDirectory::open(state.path()).map_err(io_error)?;
    let directory = if create {
        PrivateDirectory::create_or_open_under(&parent, OsStr::new(name))
    } else {
        PrivateDirectory::open_under(&parent, OsStr::new(name))
    }
    .map_err(io_error)?;
    state.verify_path().map_err(io_error)?;
    if create {
        crate::recovery_admission::require_legacy_writes(&state)?;
    }
    Ok(Arc::new(WindowsDirectory {
        directory: Arc::new(directory),
        _admitted_state: state,
        metadata_reads: None,
    }))
}
/// Open only an existing root. Preserve absence separately from every unsafe
/// entry/type/ACL failure; never recreate missing recovery evidence.
/// Routed existing root (see `root`): packed owner when installed, refusal
/// when an unowned pack exists, otherwise the original loose open.
pub(super) fn existing_root(
    state: Arc<RecoveryStateRoot>,
    name: &str,
) -> Result<Option<Arc<dyn Directory>>, StoreError> {
    if name != V2_STORE_ROOT {
        return Err(StoreError::Invalid);
    }
    if let Some(owner) = super::sqlite_recovery_runtime::installed_for(state.identity()) {
        return owner.root().map(Some);
    }
    if let Some(owner) = super::packed_runtime_directory::installed_for(state.identity()) {
        return super::packed_runtime_directory::packed_root(owner).map(Some);
    }
    require_no_unowned_pack(&state)?;
    existing_loose_root(state, name)
}

/// ORIGINAL loose open, unrouted. Only the admission's own inventory of the
/// preserved loose tree may call this directly.
pub(super) fn existing_loose_root(
    state: Arc<RecoveryStateRoot>,
    name: &str,
) -> Result<Option<Arc<dyn Directory>>, StoreError> {
    if name != V2_STORE_ROOT {
        return Err(StoreError::Invalid);
    }
    state.verify_path().map_err(io_error)?;
    let parent = PinnedDirectory::open(state.path()).map_err(io_error)?;
    let directory = match PrivateDirectory::open_under(&parent, OsStr::new(name)) {
        Ok(directory) => directory,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            // A dangling reparse point is existing unsafe evidence, not absence.
            match std::fs::symlink_metadata(state.path().join(name)) {
                Err(missing) if missing.kind() == io::ErrorKind::NotFound => {
                    state.verify_path().map_err(io_error)?;
                    parent.verify_path().map_err(io_error)?;
                    return Ok(None);
                }
                _ => return Err(StoreError::Io),
            }
        }
        Err(error) => return Err(io_error(error)),
    };
    state.verify_path().map_err(io_error)?;
    Ok(Some(Arc::new(WindowsDirectory {
        directory: Arc::new(directory),
        _admitted_state: state,
        metadata_reads: None,
    })))
}
impl Directory for WindowsDirectory {
    fn immutable_metadata_reads(&self) -> bool {
        true
    }
    fn with_query_metadata_reads(&self) -> Option<Arc<dyn Directory>> {
        Some(Arc::new(Self {
            directory: Arc::clone(&self.directory),
            _admitted_state: Arc::clone(&self._admitted_state),
            metadata_reads: Some(Arc::new(Mutex::new(QueryMetadataReads::default()))),
        }))
    }
    fn verify(&self) -> Result<(), StoreError> {
        self._admitted_state.verify_path().map_err(io_error)?;
        self.directory.verify_path().map_err(io_error)
    }
    fn external_recovery_usage(&self, policy: StorePolicy) -> Result<(u64, usize), StoreError> {
        crate::recovery_admission::legacy_recovery_usage(&self._admitted_state, policy)
    }
    fn entries(&self, limit: usize) -> Result<Vec<String>, StoreError> {
        self.verify()?;
        let mut names = Vec::new();
        for entry in std::fs::read_dir(self.directory.path()).map_err(io_error)? {
            if names.len() >= limit {
                return Err(StoreError::ScanLimit);
            }
            let name = entry
                .map_err(io_error)?
                .file_name()
                .into_string()
                .map_err(|_| StoreError::CorruptEvidence)?;
            if name.len() > 128 || !name.is_ascii() {
                return Err(StoreError::CorruptEvidence);
            }
            names.push(name);
        }
        self.verify()?;
        names.sort();
        Ok(names)
    }
    fn child(&self, name: &str, create: bool) -> Result<Arc<dyn Directory>, StoreError> {
        if create {
            crate::recovery_admission::require_legacy_writes(&self._admitted_state)?;
        }
        self.verify()?;
        let directory = if !create && self.metadata_reads.is_some() {
            // This quota-held query already owns the exact private parent and
            // its ancestor pins. The helper still freshly opens the full child
            // chain; it avoids rebuilding that parent chain a second time.
            self.directory.open_existing_child(OsStr::new(name))
        } else {
            let parent = PinnedDirectory::open(self.directory.path()).map_err(io_error)?;
            if create {
                PrivateDirectory::create_or_open_under(&parent, OsStr::new(name))
            } else {
                PrivateDirectory::open_under(&parent, OsStr::new(name))
            }
        }
        .map_err(io_error)?;
        self.verify()?;
        if create {
            crate::recovery_admission::require_legacy_writes(&self._admitted_state)?;
        }
        Ok(Arc::new(Self {
            directory: Arc::new(directory),
            _admitted_state: Arc::clone(&self._admitted_state),
            metadata_reads: self.metadata_reads.clone(),
        }))
    }
    fn create(&self, name: &str) -> Result<(Box<dyn StageWrite>, Identity), StoreError> {
        crate::recovery_admission::require_legacy_writes(&self._admitted_state)?;
        self.verify()?;
        let (file, identity) = self
            .directory
            .create_new_file(OsStr::new(name))
            .map_err(io_error)?;
        self.verify()?;
        crate::recovery_admission::require_legacy_writes(&self._admitted_state)?;
        Ok((Box::new(file), from_native(identity)))
    }
    fn open(&self, name: &str) -> Result<Box<dyn PinnedRead>, StoreError> {
        self.verify()?;
        let file = self
            .directory
            .open_owned_immutable_file(OsStr::new(name))
            .map_err(io_error)?;
        Ok(Box::new(file))
    }
    fn parallel_metadata_verification(&self) -> bool {
        self.metadata_reads.is_some()
    }
    fn read_metadata_checked(
        &self,
        name: &str,
        metadata_limit: u64,
        remaining: &mut u64,
    ) -> Result<Vec<u8>, StoreError> {
        self.read_metadata_with_debit(name, metadata_limit, &mut |length| {
            *remaining = (*remaining)
                .checked_sub(length)
                .ok_or(StoreError::ScanLimit)?;
            Ok(())
        })
    }
    fn read_metadata_with_debit(
        &self,
        name: &str,
        metadata_limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), StoreError>,
    ) -> Result<Vec<u8>, StoreError> {
        self._admitted_state.verify_path().map_err(io_error)?;
        let result = if let Some(memo) = &self.metadata_reads {
            self.read_query_metadata(memo, name, metadata_limit, debit)
        } else {
            with_native_debit(debit, |debit| {
                self.directory
                    .read_metadata_with_debit(OsStr::new(name), metadata_limit, debit)
            })
        };
        self._admitted_state.verify_path().map_err(io_error)?;
        result
    }
    fn metadata_sizes(&self, names: &[String]) -> Result<Vec<u64>, StoreError> {
        self.verify()?;
        let mut sizes = Vec::with_capacity(names.len());
        for chunk in names.chunks(PrivateDirectory::MAX_METADATA_SIZE_BATCH) {
            let names: Vec<_> = chunk.iter().map(OsStr::new).collect();
            sizes.extend(
                self.directory
                    .metadata_sizes_checked_parallel(&names)
                    .map_err(io_error)?,
            );
        }
        self.verify()?;
        Ok(sizes)
    }
    fn open_quota_lock(&self) -> Result<Box<dyn PinnedRead>, StoreError> {
        self.verify()?;
        let file = self
            .directory
            .open_owned_immutable_file(OsStr::new(V2_QUOTA_LOCK))
            .map_err(quota_lock_open_error)?;
        Ok(Box::new(file))
    }
    fn publish(&self, stage: &str, final_name: &str, identity: Identity) -> Result<(), StoreError> {
        crate::recovery_admission::require_legacy_writes(&self._admitted_state)?;
        self.verify()?;
        let Identity::Native { volume, file } = identity else {
            return Err(StoreError::Invalid);
        };
        self.directory
            .publish_staged_file(
                OsStr::new(stage),
                OsStr::new(final_name),
                PinnedFileIdentity {
                    volume_serial: u32::try_from(volume).map_err(|_| StoreError::Invalid)?,
                    file_index: file,
                },
            )
            .map_err(|_| StoreError::PublicationUncertain)?;
        self.verify()?;
        crate::recovery_admission::require_legacy_writes(&self._admitted_state)
    }
}
impl StageWrite for File {
    fn sync(&self) -> Result<(), StoreError> {
        self.sync_all().map_err(io_error)
    }
}
fn from_native(id: PinnedFileIdentity) -> Identity {
    Identity::Native {
        volume: id.volume_serial as u64,
        file: id.file_index,
    }
}
impl PinnedRead for OwnedPrivateReader {
    fn identity(&self) -> Identity {
        from_native(OwnedPrivateReader::identity(self))
    }
    fn len(&self) -> Result<u64, StoreError> {
        self.metadata().map(|m| m.len()).map_err(io_error)
    }
    fn verify(&self) -> Result<(), StoreError> {
        OwnedPrivateReader::verify(self).map_err(io_error)
    }
    fn lock_exclusive(&mut self) -> Result<(), StoreError> {
        // Any native quota lock attempt first ends this thread's kept owner
        // step hold, so it meets exactly the state it met before holds were kept.
        super::release_parked_quota();
        self.try_lock_exclusive().map_err(lock_error)
    }
}
// The concrete OwnedPrivateReader already provides checked Read and Seek.
// Do not extract or clone its raw file or alter share modes here.
