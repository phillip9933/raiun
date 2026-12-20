//! Explicit same-owner ordinary Personal file create; never recovered replay.
use super::*;
use crate::close_capture_admission::{IndependentCreateAdmission, IndependentCreateAdmissionError};
use crate::creation_preparation::{
    Failure, Stage as PreparationStage, Trace, wait_for_recovery_health,
};
use crate::file_create_completion_diagnostics::{
    Stage as CompletionStage, Trace as CompletionTrace,
};
use crate::file_create_phase::{Phase, ReplyDisposition, ReplyKey, TaskFlight};
use crate::fresh_create_target::{FreshCreateTargetKind, NativeCreateFacts};
use crate::namespace_intent::{
    CapturedAuthorization, LocalNamespaceEntry, NamespaceFileContent, NamespaceIntent,
    NamespaceObjectKind, NamespaceOperation, NamespaceParent, StorageClassification,
};
use crate::native::native_fresh_create_inspection::FreshNativeInspection;
use crate::opencloud::file_create::{
    Admission, FileDiscovery, RefreshedCreateReadback, VerifiedCreateReadback,
};
use crate::recovery_checkpoint_timing::{measure_capture_commit, measure_native_hash};
use crate::streamed_snapshot::SnapshotBinding;
use crate::streamed_store::PreparedCapture;
use crate::streamed_store::namespace_file_store::{CapturedCreatePath, FileCreateStore};
use crate::streamed_store::namespace_file_store::{
    FileCreateLease, StoredFileJoin, VerifiedFileJoin,
};
use crate::streamed_store::namespace_rename_store::FileRenameStore;
use crate::streamed_store::{SnapshotStore, StreamedRecordKey};
use std::io::{self, Read};
use std::os::windows::io::{AsRawHandle, BorrowedHandle, OwnedHandle};

const ERROR_SHARING_VIOLATION: u32 = 32;

#[path = "native_file_create_continuation.rs"]
mod continuation;
pub(crate) use continuation::{HistoricalNativeFileCreateCompletion, NativeFileCreateContinuation};

#[link(name = "CldApi")]
unsafe extern "system" {
    fn CfConvertToPlaceholder(
        file: Handle,
        identity: *const c_void,
        length: u32,
        flags: u32,
        usn: *mut i64,
        overlapped: *mut c_void,
    ) -> HResult;
}
const CF_CONVERT_FLAG_MARK_IN_SYNC: u32 = 1;
// Only this module can issue either witness. The worker borrows the guard
// that prevents the owner from releasing the exact converted reference.
enum CompletionReference<'a> {
    Direct {
        _pin: &'a SourceReference<'a>,
    },
    Retained {
        _guard: &'a std::sync::MutexGuard<'a, bool>,
    },
}

/// Live same-owner native custody, never serializable or reconstructible.
pub(crate) struct NativeFileCreateCompletion<'a> {
    _reference: CompletionReference<'a>,
    store: Arc<crate::streamed_store::SnapshotStore>,
    join: crate::streamed_store::namespace_file_store::StoredFileJoin,
    key: crate::streamed_store::StreamedRecordKey,
    report: crate::namespace_intent::NamespaceDestinationReport,
}
impl NativeFileCreateCompletion<'_> {
    pub(crate) fn binding_valid(&self) -> bool {
        self.matches(&self.store, &self.join, &self.report)
    }
    pub(crate) fn snapshot(
        &self,
    ) -> (
        &Arc<crate::streamed_store::SnapshotStore>,
        &crate::streamed_store::StreamedRecordKey,
    ) {
        (&self.store, &self.key)
    }
    pub(crate) fn matches(
        &self,
        store: &Arc<crate::streamed_store::SnapshotStore>,
        join: &crate::streamed_store::namespace_file_store::StoredFileJoin,
        report: &crate::namespace_intent::NamespaceDestinationReport,
    ) -> bool {
        Arc::ptr_eq(store, &self.store)
            && join.key() == self.join.key()
            && join.intent() == self.join.intent()
            && join.snapshot_id() == self.key.record_id()
            && join.manifest_commitment_sha256() == self.key.commitment_sha256()
            && report == &self.report
    }
}
/// Lexical source-issued capture target. Only this module can construct it,
/// at the existing SDK-qualified fresh native create boundary. It is neither
/// a round grant nor an owning RootActiveCapture/StorageCaptureLease. The
/// owner retains the source and original reference through body EOF, commit,
/// FileJoin and dispatch-lease acquisition. No Clone/Serde.
#[allow(dead_code)] // Read-only target facts are consumed by the separate typed runtime issuer.
pub(crate) struct NativeStorageCaptureTarget<'capture> {
    scope: crate::EditJournalScope,
    root: crate::ConfiguredRootIdentity,
    components: Vec<String>,
    relative_path: String,
    generation: u64,
    local_file: LocalFileIdentity,
    positive_usn: i64,
    content_len: u64,
    job: &'capture crate::StreamedRecoveryJob,
    verify: &'capture dyn Fn() -> Result<(), Error>,
    stopped: &'capture dyn Fn() -> bool,
}
#[allow(dead_code)]
impl NativeStorageCaptureTarget<'_> {
    pub(crate) fn scope(&self) -> &crate::EditJournalScope {
        &self.scope
    }
    pub(crate) fn root(&self) -> crate::ConfiguredRootIdentity {
        self.root
    }
    pub(crate) fn components(&self) -> &[String] {
        &self.components
    }
    pub(crate) fn relative_path(&self) -> &str {
        &self.relative_path
    }
    pub(crate) fn generation(&self) -> u64 {
        self.generation
    }
    pub(crate) fn local_file(&self) -> LocalFileIdentity {
        self.local_file
    }
    pub(crate) fn positive_usn(&self) -> i64 {
        self.positive_usn
    }
    pub(crate) fn content_len(&self) -> u64 {
        self.content_len
    }
    pub(crate) fn original_job(&self) -> &crate::StreamedRecoveryJob {
        self.job
    }
    pub(crate) fn is_stopped(&self) -> bool {
        (self.stopped)()
    }
    pub(crate) fn reverify(&self) -> Result<(), Error> {
        self.job
            .check()
            .map_err(|_| Error::EditRecoveryUnavailable)?;
        if (self.stopped)() {
            return Err(Error::EditRecoveryUnavailable);
        }
        (self.verify)()?;
        if (self.stopped)() {
            return Err(Error::EditRecoveryUnavailable);
        }
        Ok(())
    }
}

struct SourceOwner(Handle);
impl SourceOwner {
    fn open(path: &[u16]) -> Result<Self, Error> {
        let mut handle = null_mut();
        // SAFETY: bounded pinned path and owned output; normal files supported.
        let hr = unsafe { CfOpenFileWithOplock(path.as_ptr(), 1 | 2, &mut handle) };
        if hr < 0 {
            return Err(native_error("open fresh file-create source", hr));
        }
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return Err(Error::EditRecoveryUnavailable);
        }
        Ok(Self(handle))
    }
    fn reference(&self) -> Result<SourceReference<'_>, Error> {
        self.try_reference()?.ok_or(Error::EditRecoveryUnavailable)
    }

    // Only the initial capture may distinguish a broken oplock from an
    // invalid Win32 handle. All other callers keep their hard refusal.
    fn try_reference(&self) -> Result<Option<SourceReference<'_>>, Error> {
        // SAFETY: live opaque owner; every successful reference has one release.
        if unsafe { CfReferenceProtectedHandle(self.0) } == 0 {
            return Ok(None);
        }
        let result = SourceReference {
            owner: self,
            pin: Some(ProtectedPin(self.0)),
            raw: unsafe { CfGetWin32HandleFromProtectedHandle(self.0) },
        };
        if result.raw.is_null() || result.raw == INVALID_HANDLE_VALUE {
            return Err(Error::EditRecoveryUnavailable);
        }
        Ok(Some(result))
    }
}
impl Drop for SourceOwner {
    fn drop(&mut self) {
        unsafe { CfCloseHandle(self.0) };
    }
}
pub(super) struct SourceReference<'a> {
    owner: &'a SourceOwner,
    pub(super) raw: Handle,
    pin: Option<ProtectedPin>,
}
impl Drop for SourceReference<'_> {
    fn drop(&mut self) {
        // Retain the borrow of the owner through release. Only the final
        // post-conversion handoff below can take the pin out of this guard.
        drop(self.pin.take());
    }
}
// One release per successful reference. The normal borrowed reference keeps
// its owner alive. PendingSnapshot and PendingCompletion keep the pin locally,
// and its field order releases the pin before closing the source.
struct ProtectedPin(Handle);
impl Drop for ProtectedPin {
    fn drop(&mut self) {
        // SAFETY: never cloned, never sent, paired with CfReferenceProtectedHandle.
        unsafe { CfReleaseProtectedHandle(self.0) };
    }
}

fn plain_snapshot(reference: &SourceReference<'_>) -> Result<RootSnapshot, Error> {
    plain_handle_snapshot(reference.raw)
}

fn plain_handle_snapshot(raw: Handle) -> Result<RootSnapshot, Error> {
    let (snapshot, links) = root_snapshot_with_links(raw)?;
    if links != 1
        || snapshot.identity.file_index == 0
        || snapshot.file_attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) != 0
        || snapshot.reparse_tag != 0
        || snapshot.placeholder_state != 0
    {
        return Err(Error::ConfiguredRootChanged);
    }
    Ok(snapshot)
}
fn plain(reference: &SourceReference<'_>) -> Result<(RootSnapshot, i64), Error> {
    let snapshot = plain_snapshot(reference)?;
    Ok((
        snapshot,
        completion_usn(reference.raw, snapshot.identity.file_index)?,
    ))
}
pub(super) enum CaptureInput<'a, 'owner> {
    Original(&'a SourceReference<'owner>),
    Snapshot(&'a OwnedHandle),
}
impl CaptureInput<'_, '_> {
    pub(super) fn raw(&self) -> Handle {
        match self {
            Self::Original(source) => source.raw,
            Self::Snapshot(duplicate) => duplicate.as_raw_handle(),
        }
    }
}
struct Reader<'a, 'owner> {
    source: CaptureInput<'a, 'owner>,
    offset: u64,
    length: u64,
    eof: bool,
    hash: sha2::Sha256,
    job: &'a crate::StreamedRecoveryJob,
    stopped: &'a dyn Fn() -> bool,
}
impl Read for Reader<'_, '_> {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        use sha2::Digest;
        if bytes.is_empty() {
            return Ok(0);
        }
        if (self.stopped)() {
            return Err(io::Error::other("file-create capture stopped"));
        }
        let eof = self.offset == self.length;
        let bound = if eof {
            1
        } else {
            bytes
                .len()
                .min(65536)
                .min((self.length - self.offset) as usize)
        };
        let count = native_streamed_io::read_create_at(
            &self.source,
            self.offset,
            &mut bytes[..bound],
            eof,
            Some(self.job.cancellation()),
        )
        .map_err(io::Error::other)?;
        if (self.stopped)() || (eof && count != 0) || (!eof && count == 0) {
            return Err(io::Error::other("file-create source changed"));
        }
        self.eof |= eof;
        self.offset += count as u64;
        self.hash.update(&bytes[..count]);
        Ok(count)
    }
}

/// Private same-owner body guard for an admitted replacement. This supplies
/// no remote-create admission: the caller retains the original delete receipt
/// and existing remote baseline through this owner's complete lifetime.
pub(super) struct ReplacementBody {
    source: SourceOwner,
    snapshot: RootSnapshot,
    usn: i64,
    digest: [u8; 32],
    path: PathBuf,
    cloud_identity: Option<[u8; 16]>,
}
impl ReplacementBody {
    pub(super) fn capture<T>(
        path: &Path,
        volume: u32,
        original_file: u64,
        job: &crate::StreamedRecoveryJob,
        stopped: &dyn Fn() -> bool,
        capture: impl FnOnce(&mut dyn Read, RootSnapshot) -> Result<T, Error>,
    ) -> Result<(Self, T), Error> {
        Self::capture_with_usn(
            path,
            volume,
            original_file,
            job,
            stopped,
            |reader, snapshot, _| capture(reader, snapshot),
        )
    }
    pub(super) fn capture_with_usn<T>(
        path: &Path,
        volume: u32,
        original_file: u64,
        job: &crate::StreamedRecoveryJob,
        stopped: &dyn Fn() -> bool,
        capture: impl FnOnce(&mut dyn Read, RootSnapshot, i64) -> Result<T, Error>,
    ) -> Result<(Self, T), Error> {
        Self::capture_with_file_policy(
            path,
            volume,
            original_file,
            false,
            None,
            job,
            stopped,
            capture,
        )
    }

    pub(super) fn capture_same_file_with_usn<T>(
        path: &Path,
        volume: u32,
        original_file: u64,
        job: &crate::StreamedRecoveryJob,
        stopped: &dyn Fn() -> bool,
        capture: impl FnOnce(&mut dyn Read, RootSnapshot, i64) -> Result<T, Error>,
    ) -> Result<(Self, T), Error> {
        Self::capture_with_file_policy(
            path,
            volume,
            original_file,
            true,
            None,
            job,
            stopped,
            capture,
        )
    }

    pub(super) fn capture_continuation_with_usn<T>(
        path: &Path,
        volume: u32,
        original_file: u64,
        cloud_identity: [u8; 16],
        job: &crate::StreamedRecoveryJob,
        stopped: &dyn Fn() -> bool,
        capture: impl FnOnce(&mut dyn Read, RootSnapshot, i64) -> Result<T, Error>,
    ) -> Result<(Self, T), Error> {
        Self::capture_with_file_policy(
            path,
            volume,
            original_file,
            true,
            Some(cloud_identity),
            job,
            stopped,
            capture,
        )
    }

    #[cfg_attr(
        windows,
        expect(
            clippy::too_many_arguments,
            reason = "Each independent capture or reservation input must come from the caller"
        )
    )]
    fn capture_with_file_policy<T>(
        path: &Path,
        volume: u32,
        original_file: u64,
        same_file: bool,
        accepted_cloud_identity: Option<[u8; 16]>,
        job: &crate::StreamedRecoveryJob,
        stopped: &dyn Fn() -> bool,
        capture: impl FnOnce(&mut dyn Read, RootSnapshot, i64) -> Result<T, Error>,
    ) -> Result<(Self, T), Error> {
        use sha2::Digest;
        if stopped() || job.is_stopped() {
            return Err(Error::EditRecoveryUnavailable);
        }
        let source = SourceOwner::open(&wide_path(path)?)?;
        let reference = source.reference()?;
        let initial = root_snapshot(reference.raw)?;
        let cloud_identity = if initial.placeholder_state == 0 {
            None
        } else {
            Some(accepted_cloud_identity.ok_or(Error::ConfiguredRootChanged)?)
        };
        let (snapshot, usn) = Self::observe(&reference, initial, path, cloud_identity)?;
        if snapshot.identity.volume_serial != volume
            || (snapshot.identity.file_index == original_file) != same_file
            || usn <= 0
            || !windows_paths_equal(
                &final_path_for_handle(reference.raw).map_err(|_| Error::ConfiguredRootChanged)?,
                path,
            )
        {
            return Err(Error::ConfiguredRootChanged);
        }
        let mut reader = Reader {
            source: CaptureInput::Original(&reference),
            offset: 0,
            length: snapshot.file_size,
            eof: false,
            hash: sha2::Sha256::new(),
            job,
            stopped,
        };
        let value = capture(&mut reader, snapshot, usn)?;
        if !reader.eof || reader.offset != snapshot.file_size {
            return Err(Error::EditRecoveryUnavailable);
        }
        let digest: [u8; 32] = reader.hash.finalize().into();
        let after = Self::observe(&reference, snapshot, path, cloud_identity)?;
        if !same_edit_snapshot(snapshot, after.0) || after.1 != usn || stopped() {
            return Err(Error::ConfiguredRootChanged);
        }
        drop(reference);
        let body = Self {
            source,
            snapshot,
            usn,
            digest,
            path: path.to_owned(),
            cloud_identity,
        };
        body.check(job, stopped)?;
        Ok((body, value))
    }
    fn observe(
        reference: &SourceReference<'_>,
        expected: RootSnapshot,
        path: &Path,
        cloud_identity: Option<[u8; 16]>,
    ) -> Result<(RootSnapshot, i64), Error> {
        if let Some(identity) = cloud_identity {
            // validate_converted also requires exactly one hard link and the
            // full, nonpartial cloud body at this exact file and path.
            validate_converted(reference, expected, path, &identity, false)?;
            Ok((
                root_snapshot(reference.raw)?,
                completion_usn(reference.raw, expected.identity.file_index)?,
            ))
        } else {
            plain(reference)
        }
    }
    pub(super) fn len(&self) -> u64 {
        self.snapshot.file_size
    }
    pub(super) fn sha256(&self) -> [u8; 32] {
        self.digest
    }
    pub(super) fn usn(&self) -> i64 {
        self.usn
    }
    pub(super) fn completed_usn(&self, identity: &[u8; 16]) -> Result<i64, Error> {
        let reference = self.source.reference()?;
        validate_converted(&reference, self.snapshot, &self.path, identity, true)?;
        completion_usn(reference.raw, self.snapshot.identity.file_index)
    }
    pub(super) fn local_file(&self) -> LocalFileIdentity {
        LocalFileIdentity {
            volume_serial: self.snapshot.identity.volume_serial,
            file_index: self.snapshot.identity.file_index,
        }
    }
    pub(super) fn check(
        &self,
        job: &crate::StreamedRecoveryJob,
        stopped: &dyn Fn() -> bool,
    ) -> Result<(), Error> {
        if stopped() || job.is_stopped() {
            return Err(Error::EditRecoveryUnavailable);
        }
        let reference = self.source.reference()?;
        let now = Self::observe(&reference, self.snapshot, &self.path, self.cloud_identity)?;
        if !same_edit_snapshot(self.snapshot, now.0)
            || now.1 != self.usn
            || !windows_paths_equal(
                &final_path_for_handle(reference.raw).map_err(|_| Error::ConfiguredRootChanged)?,
                &self.path,
            )
        {
            return Err(Error::ConfiguredRootChanged);
        }
        hash_source(&reference, self.snapshot.file_size, job, &self.digest)?;
        let after = Self::observe(&reference, self.snapshot, &self.path, self.cloud_identity)?;
        if stopped() || !same_edit_snapshot(self.snapshot, after.0) || after.1 != self.usn {
            return Err(Error::ConfiguredRootChanged);
        }
        Ok(())
    }
    pub(super) fn convert(
        &self,
        identity: &[u8; 16],
        job: &crate::StreamedRecoveryJob,
        stopped: &dyn Fn() -> bool,
        claim: impl FnOnce() -> bool,
    ) -> Result<(), Error> {
        self.convert_with_phase(identity, job, stopped, claim, || {})
    }
    pub(super) fn convert_with_phase(
        &self,
        identity: &[u8; 16],
        job: &crate::StreamedRecoveryJob,
        stopped: &dyn Fn() -> bool,
        claim: impl FnOnce() -> bool,
        after_sync: impl FnOnce(),
    ) -> Result<(), Error> {
        self.check(job, stopped)?;
        let reference = self.source.reference()?;
        if let Some(expected) = self.cloud_identity {
            if expected != *identity {
                return Err(Error::EditRecoveryUnavailable);
            }
            validate_converted(&reference, self.snapshot, &self.path, identity, false)?;
            let mut usn = completion_usn(reference.raw, self.snapshot.identity.file_index)?;
            if usn != self.usn || usn <= 0 || stopped() || job.is_stopped() {
                return Err(Error::ConfiguredRootChanged);
            }
            let needs_sync = self.snapshot.placeholder_state & CF_PLACEHOLDER_STATE_IN_SYNC == 0;
            if needs_sync {
                // Establish an exact durable close revision under this owner,
                // as for a fresh conversion, before the guarded in-sync CAS.
                usn = journal_converted_usn(&reference, self.snapshot.identity.file_index)?;
                hash_source(&reference, self.snapshot.file_size, job, &self.digest)?;
                validate_converted(&reference, self.snapshot, &self.path, identity, false)?;
                if stopped()
                    || job.is_stopped()
                    || completion_usn(reference.raw, self.snapshot.identity.file_index)? != usn
                {
                    return Err(Error::ConfiguredRootChanged);
                }
            }
            if !claim() {
                return Err(Error::EditRecoveryUnavailable);
            }
            if needs_sync {
                const CF_UPDATE_FLAG_MARK_IN_SYNC: u32 = 0x0000_0002;
                // Update only the in-sync state on the same protected handle.
                // Keep the positive revision comparison and leave the file
                // identity, metadata and resident data unchanged.
                let hr = unsafe {
                    CfUpdatePlaceholder(
                        self.source.0,
                        null(),
                        null(),
                        0,
                        null(),
                        0,
                        CF_UPDATE_FLAG_MARK_IN_SYNC,
                        &mut usn,
                        null_mut(),
                    )
                };
                if hr != 0 {
                    return Err(native_error("complete held file-create continuation", hr));
                }
            }
            after_sync();
            validate_converted(&reference, self.snapshot, &self.path, identity, true)?;
            hash_source(&reference, self.snapshot.file_size, job, &self.digest)?;
            if stopped() || completion_usn(reference.raw, self.snapshot.identity.file_index)? != usn
            {
                return Err(Error::ConfiguredRootChanged);
            }
            return Ok(());
        }
        let mut converted_usn = 0i64;
        // Same protected WRITE_ACCESS owner and synchronous NONE conversion
        // used by the ordinary create path. No re-open or fallback handle.
        let hr = unsafe {
            CfConvertToPlaceholder(
                reference.raw,
                identity.as_ptr().cast(),
                16,
                0,
                &mut converted_usn,
                null_mut(),
            )
        };
        if hr != 0 {
            return Err(native_error("convert admitted replacement", hr));
        }
        if converted_usn < 0 {
            return Err(Error::EditRecoveryUnavailable);
        }
        verify_completion_identity(self.source.0, identity)?;
        validate_converted(&reference, self.snapshot, &self.path, identity, false)?;
        hash_source(&reference, self.snapshot.file_size, job, &self.digest)?;
        let observed_usn = completion_usn(reference.raw, self.snapshot.identity.file_index)?;
        if observed_usn <= 0
            || (converted_usn > 0 && observed_usn != converted_usn)
            || stopped()
            || job.is_stopped()
        {
            return Err(Error::ConfiguredRootChanged);
        }
        let mut usn = journal_converted_usn(&reference, self.snapshot.identity.file_index)?;
        hash_source(&reference, self.snapshot.file_size, job, &self.digest)?;
        validate_converted(&reference, self.snapshot, &self.path, identity, false)?;
        if stopped()
            || job.is_stopped()
            || completion_usn(reference.raw, self.snapshot.identity.file_index)? != usn
        {
            return Err(Error::ConfiguredRootChanged);
        }
        if !claim() {
            return Err(Error::EditRecoveryUnavailable);
        }
        let hr = unsafe { CfSetInSyncState(self.source.0, 1, 0, &mut usn) };
        if hr < 0 {
            return Err(native_error("complete admitted replacement", hr));
        }
        after_sync();
        validate_converted(&reference, self.snapshot, &self.path, identity, true)?;
        hash_source(&reference, self.snapshot.file_size, job, &self.digest)?;
        if stopped() || completion_usn(reference.raw, self.snapshot.identity.file_index)? != usn {
            return Err(Error::ConfiguredRootChanged);
        }
        Ok(())
    }
}

#[derive(Default)]
pub(super) struct CreateOwner {
    closed: bool,
    nonce: u64,
    attempts: Vec<OwnerAttempt>,
}
struct OwnerAttempt {
    // Drop the completion fence before retiring the ticket, even on unwind.
    preparing_snapshot: Option<PendingSnapshot>,
    completing: Option<PendingCompletion>,
    key: Arc<ReplyKey>,
    completion_trace: Arc<CompletionTrace>,
    phase: Phase,
    flight_done: Arc<std::sync::atomic::AtomicBool>,
    backend: Arc<crate::OpenCloudPlaceholderBackend>,
    recovery: Arc<dyn PreparedEditRecovery>,
    tracker: Arc<CloseCaptureAdmission>,
    ticket: IndependentCreateAdmission,
    name: String,
    parent_components: Vec<String>,
    job: crate::StreamedRecoveryJob,
    current: crate::opencloud::file_create::Current,
    dispatched: Arc<std::sync::atomic::AtomicBool>,
    local: Option<LocalCapture>,
}
#[cfg_attr(
    windows,
    expect(
        clippy::large_enum_variant,
        reason = "Preserve the existing by-value ownership and allocation behavior for this bounded operation"
    )
)]
enum CorrelatedFileAttempt {
    Current(OwnerAttempt),
    Retired(FileCreateStep),
}

struct VerifiedFileSend {
    index: usize,
    attempt: OwnerAttempt,
    admission: Admission,
    proof: VerifiedCreateReadback,
}

enum CaptureResult {
    Queue(Box<(PendingSnapshot, SnapshotWork)>),
    ReferenceLost,
    Busy,
    Incomplete,
    Ready(Box<(LocalCapture, VerifiedFileJoin)>),
}

enum CaptureCommitError {
    QuotaBusy,
    PublishedIncomplete,
    Failed(Error),
}

impl From<Error> for CaptureCommitError {
    fn from(error: Error) -> Self {
        Self::Failed(error)
    }
}
struct LocalCapture {
    source: SourceOwner,
    _parent: RawOwnedHandle,
    _ancestors: Vec<(RawOwnedHandle, RootSnapshot)>,
    parent_snapshot: RootSnapshot,
    snapshot: RootSnapshot,
    usn: i64,
    expected: PathBuf,
    digest: [u8; 32],
    store: Arc<FileCreateStore>,
    lease: FileCreateLease,
    original_join: StoredFileJoin,
    streamed_key: StreamedRecordKey,
    remote_verified: bool,
}
// Only the duplicate's read access crosses the thread boundary. The original
// reference and the ticket remain on the owner. Taking the duplicate back
// waits for PendingRead to drain on every path, including cancellation.
struct SnapshotInput(Arc<Mutex<Option<OwnedHandle>>>);
impl Drop for SnapshotInput {
    fn drop(&mut self) {
        self.0.lock().unwrap_or_else(|p| p.into_inner()).take();
    }
}
struct PendingSnapshot {
    entry: LocalNamespaceEntry,
    relative_path: String,
    input: SnapshotInput,
    pin: ProtectedPin,
    raw: Handle,
    source: SourceOwner,
    parent: RawOwnedHandle,
    ancestors: Vec<(RawOwnedHandle, RootSnapshot)>,
    parent_snapshot: RootSnapshot,
    snapshot: RootSnapshot,
    usn: i64,
    expected: PathBuf,
    store: Arc<FileCreateStore>,
    was_deferred: bool,
}

struct SnapshotWork {
    input: Arc<Mutex<Option<OwnedHandle>>>,
    state: Arc<CallbackState>,
    composite: crate::OpaqueIdentity,
    root_path: PathBuf,
    store: Arc<FileCreateStore>,
    ticket: Arc<dyn Fn() -> bool + Send + Sync>,
    current: crate::opencloud::file_create::Current,
    snapshot: RootSnapshot,
    usn: i64,
    expected: PathBuf,
    entry: LocalNamespaceEntry,
    relative_path: String,
}

impl SnapshotWork {
    fn prepare(
        self,
        task: &FileCreateTask,
        admission: &Admission,
    ) -> Result<PreparedCapture, Error> {
        use sha2::Digest;
        let Self {
            input,
            state,
            composite,
            root_path,
            store,
            ticket,
            current,
            snapshot,
            usn,
            expected,
            entry,
            relative_path,
        } = self;
        let backend = &task.backend;
        let trace = &task.completion_trace;
        let generation = task.key.generation;
        let captured = &admission.parent;
        let local_file = entry.local_file;
        let parent = entry.parent.local_file;
        let capture_job = admission.capture_job();
        let stopped = || {
            capture_job.is_stopped()
                || !current(task.key.authorization)
                || backend.is_revoked()
                || !ticket()
        };
        let guard = input.lock().map_err(|_| Error::EditRecoveryUnavailable)?;
        let file = guard.as_ref().ok_or(Error::EditRecoveryUnavailable)?;
        let raw = file.as_raw_handle();
        let erased: Arc<dyn PlaceholderBackend> = backend.clone();
        if stopped()
            || task
                .store
                .as_ref()
                .is_none_or(|s| !Arc::ptr_eq(s, store.snapshot_store()))
        {
            return Err(Error::EditRecoveryUnavailable);
        }
        let root = pin_registered_configured_root(&root_path, task.key.root)?;
        let full_components = entry
            .parent
            .local_components
            .iter()
            .cloned()
            .chain(std::iter::once(entry.name.clone()))
            .collect::<Vec<_>>();
        let components = full_components[..full_components.len() - 1]
            .iter()
            .map(String::as_str)
            .collect::<Vec<_>>();
        let verify = || {
            admission
                .check(backend)
                .map_err(|_| Error::ProviderUnavailable)?;
            if stopped()
                || state.readiness.load(Ordering::Acquire) != CALLBACK_READY
                || state.observed_unverifiable_closes.load(Ordering::Acquire) != 0
                || !Arc::ptr_eq(&state.backend, &erased)
                || !backend.owns_composite_root_identity(composite)
                || state.vault_dirty.try_has_pending().unwrap_or(true)
            {
                return Err(Error::EditRecoveryUnavailable);
            }
            let (_, now_parent, _pins) =
                native_namespace_directory::pin_reinspected_namespace_parent(
                    &root,
                    &root_path,
                    &captured.route,
                    captured.identity,
                    &components,
                )?;
            if now_parent.identity.volume_serial != parent.volume_serial
                || now_parent.identity.file_index != parent.file_index
                || !same_edit_snapshot(snapshot, plain_handle_snapshot(raw)?)
                || completion_usn(raw, snapshot.identity.file_index)? != usn
                || !windows_paths_equal(
                    &final_path_for_handle(raw).map_err(|_| Error::ConfiguredRootChanged)?,
                    &expected,
                )
            {
                return Err(Error::ConfiguredRootChanged);
            }
            Ok(())
        };
        let target = NativeStorageCaptureTarget {
            scope: captured.scope.clone(),
            root: task.key.root,
            components: full_components.clone(),
            relative_path: relative_path.clone(),
            generation,
            local_file,
            positive_usn: usn,
            content_len: snapshot.file_size,
            job: &capture_job,
            verify: &verify,
            stopped: &stopped,
        };
        // Reading and checking the sealed snapshot takes no database turn.
        // The owner still holds the source reference and the dispatch ticket.
        trace.enter(CompletionStage::CaptureSnapshot);
        let mut reader = Reader {
            source: CaptureInput::Snapshot(file),
            offset: 0,
            length: snapshot.file_size,
            eof: false,
            hash: sha2::Sha256::new(),
            job: &capture_job,
            stopped: &stopped,
        };
        let prepared = store
            .snapshot_store()
            .prepare_native_capture(
                SnapshotBinding {
                    record_id: String::new(),
                    scope: captured.scope.clone(),
                    generation,
                    local_file,
                    relative_path: relative_path.clone(),
                    remote: None,
                    content_len: snapshot.file_size,
                },
                &target,
                &mut reader,
                &mut || stopped(),
            )
            .map_err(|_| Error::EditRecoveryUnavailable)?;
        if !reader.eof || reader.offset != snapshot.file_size {
            return Err(Error::EditRecoveryUnavailable);
        }
        let digest: [u8; 32] = reader.hash.finalize().into();
        if prepared.digest() != &digest {
            return Err(Error::EditRecoveryUnavailable);
        }
        Ok(prepared)
    }
}

/// The native half never leaves the original owner. No reference or handle
/// is reconstructed. Closing admission cancels work and drains TaskFlight;
/// the fence also protects against abnormal disposal during a worker write.
struct PendingCompletion {
    live: Arc<Mutex<bool>>,
    _pin: ProtectedPin,
    _source: SourceOwner,
    _parent: RawOwnedHandle,
    _ancestors: Vec<(RawOwnedHandle, RootSnapshot)>,
    snapshot: RootSnapshot,
    store: Arc<SnapshotStore>,
}
impl Drop for PendingCompletion {
    fn drop(&mut self) {
        *self.live.lock().unwrap_or_else(|p| p.into_inner()) = false;
    }
}

struct CompletionWork {
    live: Arc<Mutex<bool>>,
    state: Arc<CallbackState>,
    root_path: PathBuf,
    composite: crate::OpaqueIdentity,
    tracker: Arc<CloseCaptureAdmission>,
    recovery: Arc<dyn PreparedEditRecovery>,
    admission: Admission,
    lease: FileCreateLease,
    join: StoredFileJoin,
    key: StreamedRecordKey,
    report: crate::namespace_intent::NamespaceDestinationReport,
}

impl CompletionWork {
    fn settle(self, task: &FileCreateTask) -> Result<(), crate::streamed_store::StoreError> {
        use crate::streamed_store::StoreError;
        let Self {
            live,
            state,
            root_path,
            composite,
            tracker,
            recovery,
            admission,
            mut lease,
            join,
            key,
            report,
        } = self;
        let store = task.store.as_ref().ok_or(StoreError::Invalid)?;
        let trace = &task.completion_trace;
        let backend = &task.backend;
        let guard = live.lock().map_err(|_| StoreError::IncompleteEvidence)?;
        if !*guard {
            return Err(StoreError::IncompleteEvidence);
        }
        let job = admission.capture_job();
        job.check().map_err(|_| StoreError::Invalid)?;
        let root = pin_registered_configured_root(&root_path, task.key.root)
            .map_err(|_| StoreError::IncompleteEvidence)?;
        let erased: Arc<dyn PlaceholderBackend> = backend.clone();
        let check = || {
            trace.enter(CompletionStage::CustodyAdmission);
            admission
                .check(backend)
                .map_err(|_| StoreError::IncompleteEvidence)?;
            trace.enter(CompletionStage::CustodyCurrent);
            if state.readiness.load(Ordering::Acquire) != CALLBACK_READY {
                return Err(StoreError::IncompleteEvidence);
            }
            if state.observed_unverifiable_closes.load(Ordering::Acquire) != 0 {
                trace.enter(CompletionStage::CustodyClose);
                return Err(StoreError::IncompleteEvidence);
            }
            if !Arc::ptr_eq(&state.backend, &erased)
                || !Arc::ptr_eq(&state.close_capture_admission, &tracker)
                || state
                    .recovery
                    .as_ref()
                    .is_none_or(|actual| !Arc::ptr_eq(actual, &recovery))
                || recovery.provider_scope() != backend.scope()
                || recovery.root_identity() != task.key.root
                || !backend.owns_composite_root_identity(composite)
            {
                return Err(StoreError::IncompleteEvidence);
            }
            trace.enter(CompletionStage::CustodyVaultLock);
            if state
                .vault_dirty
                .try_has_pending()
                .map_err(|_| StoreError::IncompleteEvidence)?
            {
                trace.enter(CompletionStage::CustodyVaultPending);
                return Err(StoreError::IncompleteEvidence);
            }
            trace.enter(CompletionStage::CustodyRoot);
            native_namespace_directory::verify_reinspected_namespace_root(&root, &root_path)
                .map_err(|_| StoreError::IncompleteEvidence)?;
            trace.enter(CompletionStage::CustodyCurrent);
            Ok(())
        };
        let completion = NativeFileCreateCompletion {
            _reference: CompletionReference::Retained { _guard: &guard },
            store: Arc::clone(store),
            join,
            key,
            report,
        };
        check()?;
        // Acquire the snapshot dispatch and quota locks on this worker, in
        // their original order. No active quota lease crosses threads.
        crate::streamed_store::with_completion_quota(job, || {
            let _step = crate::OwnerStepScope::enter();
            trace.enter(CompletionStage::SnapshotLease);
            let mut snapshot = store.acquire_dispatch(completion.snapshot().1)?;
            check()?;
            trace.enter(CompletionStage::SnapshotAck);
            trace.enter(CompletionStage::JoinCompletion);
            lease.record_create_completion(&completion, &mut snapshot)
        })
    }
}

/// A worker may borrow a fenced duplicate for snapshot reads. Only the
/// connection owner retains CF custody, dispatch and conversion authority.
pub struct FileCreateTask {
    key: Arc<ReplyKey>,
    completion_trace: Arc<CompletionTrace>,
    store: Option<Arc<SnapshotStore>>,
    backend: Arc<crate::OpenCloudPlaceholderBackend>,
    kind: Option<TaskKind>,
    preparation_trace: Option<Arc<Trace>>,
    _flight: TaskFlight, // LAST: all owned network/body data drops before done.
}
struct Preparation {
    root_path: PathBuf,
    parent_components: Vec<String>,
    name: String,
    recovery: Arc<dyn PreparedEditRecovery>,
    job: crate::StreamedRecoveryJob,
    current: crate::opencloud::file_create::Current,
    health_wait: Option<crate::CancellationToken>,
    first: Option<Box<Prepared>>,
}
enum TaskKind {
    Snapshot(Box<(Admission, SnapshotWork)>),
    Complete(Box<CompletionWork>),
    Discover(Box<Preparation>),
    Prepare(Box<Discovered>),
    Send(Box<(Admission, VerifiedFileJoin)>),
    Refresh(Box<(Admission, VerifiedCreateReadback)>),
}
// The network worker cannot inspect native state, query recovery or
// continue to capture by itself. Only the matched owner can submit the
// second half of this same preparation under the normal scan barrier.
struct Discovered {
    prep: Box<Preparation>,
    discovery: FileDiscovery,
    trace: Arc<Trace>,
}
struct Prepared {
    admission: Admission,
    rename: Arc<FileRenameStore>,
    native_facts: NativeCreateFacts,
}
enum ReplyKind {
    Snapshot(Result<Box<(Admission, PreparedCapture)>, Error>),
    Discovered(Result<Box<Discovered>, Failure>),
    Completed(bool),
    Prepared(Result<(Box<Prepared>, Box<Preparation>), Failure>),
    PrepareDeferred(Box<Preparation>, Failure),
    Sent(Box<(Admission, Result<VerifiedCreateReadback, BackendError>)>),
    Refreshed(Box<(Admission, Result<RefreshedCreateReadback, BackendError>)>),
}
/// Nonserializable original-attempt reply. Public fields/constructors are absent.
pub struct FileCreateReply {
    key: Arc<ReplyKey>,
    completion_trace: Arc<CompletionTrace>,
    store: Option<Arc<SnapshotStore>>,
    kind: ReplyKind,
}
impl FileCreateReply {
    /// Scheduling hint only. The native owner still checks the exact reply key.
    pub fn is_successful_send(&self) -> bool {
        matches!(&self.kind, ReplyKind::Sent(pair) if pair.1.is_ok())
    }

    /// Fixed failure boundary only; never exposes paths, credentials or server text.
    pub fn failure_context(&self) -> &'static str {
        match &self.kind {
            ReplyKind::Completed(_) => {
                "File creation paused: recording the verified local completion failed. Recovery files have been kept."
            }
            ReplyKind::Discovered(Err(failure)) | ReplyKind::Prepared(Err(failure)) => {
                failure.message("File")
            }
            ReplyKind::Discovered(Ok(_)) => {
                "File creation paused: the original remote discovery was no longer current. Recovery files have been kept."
            }
            ReplyKind::PrepareDeferred(_, failure) => failure.message("File"),
            ReplyKind::Prepared(Ok(_)) | ReplyKind::Snapshot(_) => {
                "File creation paused: local source admission or protected capture failed. Recovery files have been kept."
            }
            ReplyKind::Sent(pair) => match &pair.1 {
                Err(_) => {
                    "File creation paused: original upload send or readback returned no verified result. Recovery files have been kept."
                }
                Ok(_) => {
                    "File creation paused: verified readback returned, but the original attempt or result recording was held or refused. Recovery files have been kept."
                }
            },
            ReplyKind::Refreshed(pair) => match &pair.1 {
                Err(_) => {
                    "File creation paused: verified cloud metadata refresh failed. Recovery files have been kept."
                }
                Ok(_) => {
                    "File creation paused: verified file publication or native completion failed. Recovery files have been kept."
                }
            },
        }
    }
    /// Read after consuming this reply on its original owner. The retained
    /// invocation trace contains only fixed stages and grants no authority.
    pub fn failure_context_after_advance(
        &self,
    ) -> impl Fn() -> &'static str + Send + 'static + use<> {
        let trace = Arc::clone(&self.completion_trace);
        let fallback = self.failure_context();
        move || trace.failure_context().unwrap_or(fallback)
    }
    /// The original invocation's native HRESULT only, read after advance.
    pub fn failure_hresult_after_advance(
        &self,
    ) -> impl Fn() -> Option<u32> + Send + 'static + use<> {
        let trace = Arc::clone(&self.completion_trace);
        move || trace.failure_hresult()
    }
}
pub enum FileCreateStep {
    Task(FileCreateTask),
    /// Original uncaptured Prepare only; retain and schedule after sibling work.
    DeferredBeforeCapture(FileCreateTask),
    Finished(crate::FreshFileCreateOutcome),
}
impl ReplyKind {
    fn phase(&self) -> Phase {
        match self {
            Self::Discovered(_) => Phase::Discover,
            Self::Prepared(_) | Self::PrepareDeferred(_, _) => Phase::Prepare,
            Self::Snapshot(_) => Phase::Snapshot,
            Self::Sent(_) => Phase::Send,
            Self::Refreshed(_) => Phase::Refresh,
            Self::Completed(_) => Phase::Complete,
        }
    }
}
impl FileCreateTask {
    /// Fixed diagnostic classification only; no phase advancement or authority.
    pub fn activity_phase(&self) -> &'static str {
        match self.kind.as_ref() {
            Some(TaskKind::Discover(_) | TaskKind::Prepare(_)) => "prepare",
            Some(TaskKind::Snapshot(_)) => "snapshot",
            Some(TaskKind::Send(_)) => "send",
            Some(TaskKind::Refresh(_)) => "refresh",
            Some(TaskKind::Complete(_)) => "complete",
            None => "unknown",
        }
    }

    /// Observe the existing Prepare trace only. This captures no task, job,
    /// session, backend, record or native custody proof. Send/Refresh keep their
    /// existing static phase and do not allocate a preparation trace.
    pub fn activity_phase_observer(&self) -> Option<Arc<dyn Fn() -> &'static str + Send + Sync>> {
        let trace = Arc::clone(self.preparation_trace.as_ref()?);
        Some(Arc::new(move || match trace.directory_activity_phase() {
            // Before this Prepare starts, its existing trace has no stage yet.
            // Preserve the original queued-task label rather than infer work.
            "unknown" => "prepare",
            phase => phase,
        }))
    }

    /// This exact task ends at discovery. It cannot enter the native or
    /// recovery phase without returning to the owner and a new flight ID.
    pub fn is_remote_file_discovery(&self) -> bool {
        matches!(self.kind.as_ref(), Some(TaskKind::Discover(_)))
    }

    /// Used only to schedule a disjoint directory's pre-capture retry. Neither
    /// operation admits a new capture or advances the owner's recovery record.
    pub fn is_file_send_or_refresh(&self) -> bool {
        matches!(
            self.kind.as_ref(),
            Some(TaskKind::Send(_) | TaskKind::Refresh(_))
        )
    }

    /// A worker produces only an in-memory snapshot. Its exact reply needs
    /// the owner publication barrier before it can write any recovery state.
    pub fn is_snapshot_preparation(&self) -> bool {
        matches!(self.kind.as_ref(), Some(TaskKind::Snapshot(_)))
    }

    /// Scheduling hint only, valid for this single submission. The worker
    /// still obtains its own quota turn and verifies the dispatch lease.
    pub fn is_completion_writer(&self) -> bool {
        matches!(self.kind.as_ref(), Some(TaskKind::Complete(_)))
    }

    /// Scheduling classification only. Prepare must retain the complete wave
    /// barrier before any native capture. No result or mutation authority is
    /// exposed, and an absent/unclassified task retains that barrier.
    pub fn requires_pre_capture_barrier(&self) -> bool {
        !matches!(
            self.kind.as_ref(),
            Some(
                TaskKind::Snapshot(_)
                    | TaskKind::Send(_)
                    | TaskKind::Refresh(_)
                    | TaskKind::Complete(_)
            )
        )
    }

    /// No worker is spawned here. Every SDK source worker is joined before return.
    pub fn execute(mut self) -> FileCreateReply {
        let kind = match self.kind.take().expect("private single-use create task") {
            TaskKind::Discover(prep) => {
                let trace = Arc::clone(
                    self.preparation_trace
                        .as_ref()
                        .expect("private Prepare trace"),
                );
                let result = (|| {
                    trace.enter(PreparationStage::Job);
                    prep.job.check()?;
                    trace.enter(PreparationStage::Current);
                    if !(prep.current)(self.key.authorization) {
                        return Err(BackendError::Unavailable);
                    }
                    let parent_components: Vec<_> =
                        prep.parent_components.iter().map(String::as_str).collect();
                    let discovery = self.backend.admit_file_create_traced(
                        &parent_components,
                        self.key.root,
                        self.key.authorization,
                        &prep.job,
                        prep.current.clone(),
                        &trace,
                        None,
                    )?;
                    trace.enter(PreparationStage::Current);
                    if let FileDiscovery::Qualified(admission) = &discovery {
                        admission.check(&self.backend)?;
                    }
                    Ok(Box::new(Discovered {
                        prep,
                        discovery,
                        trace: Arc::clone(&trace),
                    }))
                })()
                .map_err(|error| {
                    trace.backend(error);
                    trace.failure()
                });
                ReplyKind::Discovered(result)
            }
            TaskKind::Prepare(discovered) => {
                let Discovered {
                    mut prep,
                    discovery,
                    trace,
                } = *discovered;
                // Keep the original quota allowance across both queries
                // and any later owner-scheduled pre-custody deferrals.
                let mut health_wait = prep.health_wait.take();
                let result = (|| {
                    trace.enter(PreparationStage::Job);
                    prep.job.check()?;
                    trace.enter(PreparationStage::Current);
                    if !(prep.current)(self.key.authorization) {
                        return Err(BackendError::Unavailable);
                    }
                    let admission = match discovery {
                        FileDiscovery::Qualified(admission) => admission,
                        FileDiscovery::NeedsListing(metadata) => {
                            let parts: Vec<_> =
                                prep.parent_components.iter().map(String::as_str).collect();
                            match self.backend.admit_file_create_traced(
                                &parts,
                                self.key.root,
                                self.key.authorization,
                                &prep.job,
                                prep.current.clone(),
                                &trace,
                                Some(metadata),
                            )? {
                                FileDiscovery::Qualified(admission) => admission,
                                FileDiscovery::NeedsListing(_) => {
                                    return Err(BackendError::Unavailable);
                                }
                            }
                        }
                    };
                    admission.check(&self.backend)?;
                    trace.enter(PreparationStage::NativeCreateInspection);
                    let inspection = FreshNativeInspection::inspect(
                        &prep.root_path,
                        self.key.root,
                        &admission.parent,
                        &prep.parent_components,
                        &prep.name,
                        FreshCreateTargetKind::File,
                    )
                    .map_err(|_| BackendError::Unavailable)?;
                    let mut space = admission
                        .fresh_create_space_for_child(&self.backend, &prep.name)?
                        .with_preparation_trace(Arc::clone(&trace));
                    trace.enter(PreparationStage::NativeCreateInspection);
                    inspection
                        .bind_space(&mut space)
                        .map_err(|_| BackendError::Unavailable)?;
                    trace.enter(PreparationStage::RecoveryStore);
                    let existing = prep.recovery.existing_file_rename_store(
                        &admission.parent.scope,
                        self.key.authorization,
                    )?;
                    let rename = if let Some(rename) = existing {
                        // Binding existing storage is read-only and grants no
                        // health or capture authority. The full joint query
                        // below still admits this exact original candidate.
                        rename
                    } else {
                        // Verified absence or unsupported implementations keep
                        // the original health/create/recheck initialization.
                        if wait_for_recovery_health(&prep.job, &trace, &mut health_wait, || {
                            trace.enter(PreparationStage::Job);
                            prep.job.check()?;
                            trace.enter(PreparationStage::Current);
                            if !(prep.current)(self.key.authorization) {
                                return Err(BackendError::Unavailable);
                            }
                            admission.check(&self.backend)?;
                            trace.enter(PreparationStage::RecoveryBefore);
                            prep.recovery
                                .has_unresolved_for_fresh_create_in_space(&space)
                        })? {
                            return Err(BackendError::Unavailable);
                        }
                        trace.enter(PreparationStage::Current);
                        admission.check(&self.backend)?;
                        trace.enter(PreparationStage::RecoveryStore);
                        prep.recovery
                            .file_rename_store(&admission.parent.scope, self.key.authorization)?
                            .ok_or(BackendError::Unavailable)?
                    };
                    trace.enter(PreparationStage::Current);
                    admission.check(&self.backend)?;
                    if wait_for_recovery_health(&prep.job, &trace, &mut health_wait, || {
                        trace.enter(PreparationStage::Job);
                        prep.job.check()?;
                        trace.enter(PreparationStage::Current);
                        if !(prep.current)(self.key.authorization) {
                            return Err(BackendError::Unavailable);
                        }
                        admission.check(&self.backend)?;
                        trace.enter(PreparationStage::RecoveryAfter);
                        prep.recovery
                            .has_unresolved_for_fresh_create_in_space(&space)
                    })? {
                        return Err(BackendError::Unavailable);
                    }
                    trace.enter(PreparationStage::NativeCreateInspection);
                    inspection.verify().map_err(|_| BackendError::Unavailable)?;
                    trace.enter(PreparationStage::Current);
                    admission.check(&self.backend)?;
                    Ok(Box::new(Prepared {
                        admission,
                        rename,
                        native_facts: inspection.facts().clone(),
                    }))
                })()
                .map_err(|error| {
                    trace.backend(error);
                    trace.failure()
                });
                prep.health_wait = health_wait;
                match result {
                    Err(failure)
                        if failure.is_recovery_quota_busy()
                            && !prep.job.is_stopped()
                            && (prep.current)(self.key.authorization) =>
                    {
                        ReplyKind::PrepareDeferred(prep, failure)
                    }
                    result => ReplyKind::Prepared(result.map(|prepared| (prepared, prep))),
                }
            }
            TaskKind::Snapshot(pair) => {
                let (admission, work) = *pair;
                let result = work.prepare(&self, &admission);
                if let Err(error) = &result {
                    self.completion_trace.fail_error(error);
                }
                ReplyKind::Snapshot(result.map(|prepared| Box::new((admission, prepared))))
            }
            TaskKind::Complete(work) => {
                let ok = work.settle(&self).is_ok();
                if !ok {
                    self.completion_trace.fail();
                }
                ReplyKind::Completed(ok)
            }
            TaskKind::Send(pair) => {
                let (mut admission, joined) = *pair;
                let result = admission.send(&self.backend, joined, || Ok(()));
                ReplyKind::Sent(Box::new((admission, result)))
            }
            TaskKind::Refresh(pair) => {
                let (admission, proof) = *pair;
                let result = admission.refresh(&self.backend, proof);
                ReplyKind::Refreshed(Box::new((admission, result)))
            }
        };
        FileCreateReply {
            key: self.key.clone(),
            completion_trace: Arc::clone(&self.completion_trace),
            store: self.store.clone(),
            kind,
        }
    }
}
impl OwnerAttempt {
    fn capture_store(&self) -> Option<&Arc<SnapshotStore>> {
        self.local
            .as_ref()
            .map(|local| local.store.snapshot_store())
            .or_else(|| {
                self.preparing_snapshot
                    .as_ref()
                    .map(|pending| pending.store.snapshot_store())
            })
            .or_else(|| self.completing.as_ref().map(|pending| &pending.store))
    }
    fn captured_identity(&self) -> Option<RootIdentity> {
        self.local
            .as_ref()
            .map(|local| local.snapshot.identity)
            .or_else(|| {
                self.preparing_snapshot
                    .as_ref()
                    .map(|pending| pending.snapshot.identity)
            })
            .or_else(|| {
                self.completing
                    .as_ref()
                    .map(|pending| pending.snapshot.identity)
            })
    }
    fn task(&mut self, phase: Phase, kind: TaskKind) -> FileCreateTask {
        let (done, flight) = TaskFlight::new();
        self.phase = phase;
        self.flight_done = done;
        let preparation_trace = match &kind {
            TaskKind::Discover(_) => Some(Arc::new(Trace::new())),
            TaskKind::Prepare(discovered) => Some(Arc::clone(&discovered.trace)),
            _ => None,
        };
        FileCreateTask {
            key: self.key.clone(),
            completion_trace: Arc::clone(&self.completion_trace),
            store: self.capture_store().cloned(),
            backend: self.backend.clone(),
            kind: Some(kind),
            preparation_trace,
            _flight: flight,
        }
    }
    fn incomplete(&self) -> crate::FreshFileCreateOutcome {
        use crate::FreshFileCreateOutcome::*;
        if self.completing.is_some() {
            return RemoteVerifiedLocalIncomplete;
        }
        self.local
            .as_ref()
            .map_or(CapturedLocalIncomplete, |local| {
                if local.remote_verified {
                    RemoteVerifiedLocalIncomplete
                } else {
                    SubmittedUncertain
                }
            })
    }
}

impl ConfiguredRootConnection {
    pub(crate) fn is_published_file_create_pending(
        &self,
        components: &[&str],
        generation: u64,
        local_file: LocalFileIdentity,
    ) -> bool {
        let Some((name, parents)) = components.split_last() else {
            return false;
        };
        let Ok(slot) = self.create_owner.try_borrow() else {
            return false;
        };
        if slot.closed || self.state.readiness.load(Ordering::Acquire) != CALLBACK_READY {
            return false;
        }
        slot.attempts.iter().any(|attempt| {
            attempt.phase == Phase::Complete
                && attempt.key.generation == generation
                && !attempt.flight_done.load(Ordering::Acquire)
                && attempt.name.as_str() == *name
                && attempt
                    .parent_components
                    .iter()
                    .map(String::as_str)
                    .eq(parents.iter().copied())
                && attempt.completing.as_ref().is_some_and(|pending| {
                    let identity = pending.snapshot.identity;
                    identity.volume_serial == local_file.volume_serial
                        && identity.file_index == local_file.file_index
                })
                && self.check_create_attempt_current(attempt).is_ok()
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn begin_fresh_personal_file_create(
        &self,
        backend: &Arc<crate::OpenCloudPlaceholderBackend>,
        name: &str,
        authorization: CapturedAuthorization,
        generation: u64,
        job: &crate::StreamedRecoveryJob,
        original_current: crate::opencloud::file_create::Current,
    ) -> Result<FileCreateStep, Error> {
        self.begin_fresh_personal_file_create_in_parent(
            backend,
            &["Personal"],
            name,
            authorization,
            generation,
            job,
            original_current,
        )
    }
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn begin_fresh_personal_file_create_in_parent(
        &self,
        backend: &Arc<crate::OpenCloudPlaceholderBackend>,
        parent_components: &[&str],
        name: &str,
        authorization: CapturedAuthorization,
        generation: u64,
        job: &crate::StreamedRecoveryJob,
        original_current: crate::opencloud::file_create::Current,
    ) -> Result<FileCreateStep, Error> {
        crate::recovery_checkpoint_timing::measure_owner_result(
            crate::recovery_checkpoint_timing::OwnerCost::BeginFile,
            || {
                self.begin_fresh_file_create_in_parent_untimed(
                    backend,
                    parent_components,
                    name,
                    authorization,
                    generation,
                    job,
                    original_current,
                )
            },
        )
    }
    #[allow(clippy::too_many_arguments)]
    fn begin_fresh_file_create_in_parent_untimed(
        &self,
        backend: &Arc<crate::OpenCloudPlaceholderBackend>,
        parent_components: &[&str],
        name: &str,
        authorization: CapturedAuthorization,
        generation: u64,
        job: &crate::StreamedRecoveryJob,
        original_current: crate::opencloud::file_create::Current,
    ) -> Result<FileCreateStep, Error> {
        if crate::personal_create_relative(parent_components, name).is_none()
            || parent_components.iter().any(|part| !valid_component(part))
            || !valid_component(name)
            || generation == 0
            || !original_current(authorization)
            || job.is_stopped()
        {
            return Err(Error::InvalidConfiguredRoot);
        }
        let mut slot = self
            .create_owner
            .try_borrow_mut()
            .map_err(|_| Error::ConnectionStateInvalid)?;
        if slot.closed {
            return Err(Error::ProviderUnavailable);
        }
        if slot.attempts.len() >= crate::MAX_INDEPENDENT_FILE_CREATES
            || slot.attempts.iter().any(|attempt| {
                let parts = attempt
                    .parent_components
                    .iter()
                    .chain(std::iter::once(&attempt.name));
                let incoming = parent_components
                    .iter()
                    .copied()
                    .chain(std::iter::once(name));
                parts.zip(incoming).all(|(a, b)| a.eq_ignore_ascii_case(b))
            })
        {
            return Ok(FileCreateStep::Finished(
                crate::FreshFileCreateOutcome::BusyBeforeCapture,
            ));
        }
        let (tracker, recovery) = self.file_create_guard_context(backend)?;
        let ticket = match tracker.try_begin_independent_create(
            parent_components
                .iter()
                .map(|part| (*part).to_owned())
                .chain(std::iter::once(name.to_owned()))
                .collect(),
        ) {
            Ok(ticket) => ticket,
            Err(IndependentCreateAdmissionError::Busy) => {
                return Ok(FileCreateStep::Finished(
                    crate::FreshFileCreateOutcome::BusyBeforeCapture,
                ));
            }
            Err(IndependentCreateAdmissionError::Refused) => {
                return Err(Error::CreateAdmission {
                    stage: crate::CreateAdmissionStage::CloseAdmission,
                });
            }
        };
        let observation = ticket.observation_probe();
        let dispatch = ticket.dispatch_probe();
        let dispatched = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let started = dispatched.clone();
        let current: crate::opencloud::file_create::Current = Arc::new(move |auth| {
            original_current(auth)
                && observation()
                && (!started.load(Ordering::Acquire) || dispatch())
        });
        let owner = current.clone();
        let original = Arc::downgrade(backend);
        let job = job.with_revocation_check(Arc::new(move || {
            !owner(authorization)
                || original.upgrade().is_none_or(|backend| {
                    backend.recovery_job_revoked()
                        || backend.scope().token_generation() != authorization.token_generation
                })
        }));
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        let nonce = slot
            .nonce
            .checked_add(1)
            .ok_or(Error::ConnectionStateInvalid)?;
        slot.nonce = nonce;
        let key = Arc::new(ReplyKey {
            nonce,
            context: self.context_key,
            root: crate::ConfiguredRootIdentity {
                volume_serial: root.identity.volume_serial,
                file_index: root.identity.file_index,
            },
            generation,
            authorization,
        });
        let mut attempt = OwnerAttempt {
            preparing_snapshot: None,
            completing: None,
            key,
            completion_trace: Arc::new(CompletionTrace::new()),
            phase: Phase::Discover,
            flight_done: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            backend: backend.clone(),
            recovery: recovery.clone(),
            tracker,
            ticket,
            name: name.into(),
            parent_components: parent_components
                .iter()
                .map(|part| (*part).to_owned())
                .collect(),
            job: job.clone(),
            current: current.clone(),
            dispatched,
            local: None,
        };
        self.check_create_attempt(&attempt)?;
        let task = attempt.task(
            Phase::Discover,
            TaskKind::Discover(Box::new(Preparation {
                root_path: root.path.clone(),
                parent_components: attempt.parent_components.clone(),
                name: attempt.name.clone(),
                recovery,
                job,
                current,
                health_wait: None,
                first: None,
            })),
        );
        slot.attempts.push(attempt);
        Ok(FileCreateStep::Task(task))
    }
    fn check_create_attempt_current(&self, attempt: &OwnerAttempt) -> Result<(), Error> {
        if !self.connected
            || self.namespace_observation_closed
            || self.context_key != attempt.key.context
            || !attempt.ticket.is_current()
            || attempt.job.is_stopped()
            || !(attempt.current)(attempt.key.authorization)
            || attempt.key.generation == 0
            || attempt.key.nonce == 0
        {
            return Err(Error::ProviderUnavailable);
        }
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        if root.identity.volume_serial != attempt.key.root.volume_serial
            || root.identity.file_index != attempt.key.root.file_index
        {
            return Err(Error::ConfiguredRootChanged);
        }
        Ok(())
    }

    fn check_create_attempt(&self, attempt: &OwnerAttempt) -> Result<(), Error> {
        self.check_create_attempt_current(attempt)?;
        let (tracker, recovery) = self.file_create_guard_context(&attempt.backend)?;
        if !Arc::ptr_eq(&tracker, &attempt.tracker) || !Arc::ptr_eq(&recovery, &attempt.recovery) {
            return Err(Error::ProviderUnavailable);
        }
        Ok(())
    }
    fn take_current_file_attempt(
        &self,
        slot: &mut CreateOwner,
        reply: &FileCreateReply,
    ) -> Result<CorrelatedFileAttempt, Error> {
        let index = slot
            .attempts
            .iter()
            .position(|attempt| Arc::ptr_eq(&attempt.key, &reply.key))
            .ok_or(Error::ConnectionStateInvalid)?;
        let expected = &slot.attempts[index];
        let disposition = ReplyKey::disposition(
            &expected.key,
            &reply.key,
            expected.phase,
            reply.kind.phase(),
            expected.flight_done.load(Ordering::Acquire),
            expected.job.is_stopped(),
            slot.closed,
        );
        if disposition == ReplyDisposition::Wrong
            || match (expected.capture_store(), &reply.store) {
                (None, None) => false,
                (Some(local), Some(store)) => !Arc::ptr_eq(local, store),
                _ => true,
            }
        {
            return Err(Error::ConnectionStateInvalid);
        }
        let attempt = slot.attempts.remove(index);
        if disposition == ReplyDisposition::Retire || self.check_create_attempt(&attempt).is_err() {
            attempt
                .completion_trace
                .fail_at(CompletionStage::OriginalContext);
            attempt.job.cancel();
            if attempt.capture_store().is_none() {
                return Err(Error::ProviderUnavailable);
            }
            return Ok(CorrelatedFileAttempt::Retired(FileCreateStep::Finished(
                attempt.incomplete(),
            )));
        }
        Ok(CorrelatedFileAttempt::Current(attempt))
    }

    pub(crate) fn advance_fresh_personal_file_create(
        &self,
        reply: FileCreateReply,
    ) -> Result<FileCreateStep, Error> {
        let trace = matches!(
            &reply.kind,
            ReplyKind::Prepared(Ok(_)) | ReplyKind::Snapshot(Ok(_))
        )
        .then(|| {
            let trace = Arc::clone(&reply.completion_trace);
            trace.enter(CompletionStage::CaptureAttempt);
            trace
        });
        use crate::recovery_checkpoint_timing::OwnerCost;
        let cost = match &reply.kind {
            ReplyKind::Prepared(_) | ReplyKind::Snapshot(_) => OwnerCost::AdvancePrepared,
            ReplyKind::Sent(_) => OwnerCost::AdvanceSent,
            ReplyKind::Refreshed(_) => OwnerCost::AdvanceRefreshed,
            ReplyKind::Discovered(_) | ReplyKind::PrepareDeferred(..) | ReplyKind::Completed(_) => {
                OwnerCost::AdvanceOther
            }
        };
        let result = crate::recovery_checkpoint_timing::measure_owner_result(cost, || {
            self.advance_file_create_reply(reply)
        });
        if let (Some(trace), Err(error)) = (trace, &result) {
            trace.fail_error(error);
        }
        result
    }

    fn advance_file_create_reply(&self, reply: FileCreateReply) -> Result<FileCreateStep, Error> {
        let mut slot = self
            .create_owner
            .try_borrow_mut()
            .map_err(|_| Error::ConnectionStateInvalid)?;
        let mut attempt = match self.take_current_file_attempt(&mut slot, &reply)? {
            CorrelatedFileAttempt::Current(attempt) => attempt,
            CorrelatedFileAttempt::Retired(step) => return Ok(step),
        };
        match reply.kind {
            ReplyKind::Discovered(result) => {
                let discovered = result.map_err(|_| Error::EditRecoveryUnavailable)?;
                // Correlation above checked the original key, phase, ticket,
                // context, job and disposal. This reply grants no custody.
                if let FileDiscovery::Qualified(admission) = &discovered.discovery {
                    admission
                        .check(&attempt.backend)
                        .map_err(|_| Error::ProviderUnavailable)?;
                }
                let task = attempt.task(Phase::Prepare, TaskKind::Prepare(discovered));
                slot.attempts.push(attempt);
                Ok(FileCreateStep::Task(task))
            }
            ReplyKind::PrepareDeferred(preparation, failure) => {
                // Correlation/disposition above proved the original Prepare's
                // task has actually disposed. Never defer custody or dispatch.
                // claim_dispatch occurs only after capture and immediately sets
                // dispatched; ticket currentness was checked on this owner.
                if !failure.is_recovery_quota_busy()
                    || attempt.phase != Phase::Prepare
                    || !attempt.flight_done.load(Ordering::Acquire)
                    || attempt.local.is_some()
                    || attempt.dispatched.load(Ordering::Acquire)
                    || self
                        .root
                        .as_ref()
                        .is_none_or(|root| preparation.root_path != root.path)
                    || preparation.parent_components != attempt.parent_components
                    || preparation.name != attempt.name
                    || !Arc::ptr_eq(&preparation.recovery, &attempt.recovery)
                    || !Arc::ptr_eq(&preparation.current, &attempt.current)
                    || preparation.job.deadline() != attempt.job.deadline()
                    || preparation.job.is_stopped()
                    || !(preparation.current)(attempt.key.authorization)
                {
                    return Err(Error::EditRecoveryUnavailable);
                }
                let task = attempt.task(Phase::Discover, TaskKind::Discover(preparation));
                slot.attempts.push(attempt);
                Ok(FileCreateStep::DeferredBeforeCapture(task))
            }
            ReplyKind::Prepared(result) => {
                let (prepared, mut preparation) =
                    result.map_err(|_| Error::EditRecoveryUnavailable)?;
                // A fresh worker must classify the SAME local object and
                // ancestry and bind the same store, authority and remote route.
                // Directory ETags can move, but no identity may be rebased.
                if let Some(first) = &preparation.first {
                    let old = &first.admission.parent;
                    let new = &prepared.admission.parent;
                    if first.native_facts != prepared.native_facts
                        || old.scope != new.scope
                        || old.identity != new.identity
                        || old.path != new.path
                        || old.remote.resource_id != new.remote.resource_id
                        || old.remote_ancestor_ids != new.remote_ancestor_ids
                        || !prepared
                            .rename
                            .same_admitted_binding(&first.rename)
                            .map_err(|_| Error::EditRecoveryUnavailable)?
                    {
                        return Err(Error::ConfiguredRootChanged);
                    }
                }
                attempt
                    .completion_trace
                    .enter(CompletionStage::CaptureStoreBinding);
                let expected = self
                    .file_rename_store(
                        &attempt.backend,
                        &prepared.admission.parent.scope,
                        attempt.key.authorization,
                    )?
                    .ok_or(Error::EditRecoveryUnavailable)?;
                if !prepared
                    .rename
                    .same_admitted_binding(&expected)
                    .map_err(|_| Error::EditRecoveryUnavailable)?
                {
                    return Err(Error::EditRecoveryUnavailable);
                }
                let (local, joined) = match self.capture_create_local(
                    &attempt,
                    &prepared.admission,
                    &prepared.rename,
                    &prepared.native_facts,
                    &slot.attempts,
                    preparation.first.is_some(),
                )? {
                    CaptureResult::Queue(queued) => {
                        let (pending, work) = *queued;
                        attempt.preparing_snapshot = Some(pending);
                        crate::release_step_quota();
                        let task = attempt.task(
                            Phase::Snapshot,
                            TaskKind::Snapshot(Box::new((prepared.admission, work))),
                        );
                        slot.attempts.push(attempt);
                        return Ok(FileCreateStep::Task(task));
                    }
                    CaptureResult::ReferenceLost => {
                        // CfReferenceProtectedHandle declined the initial
                        // reference. No reader, reservation or intent exists.
                        // All local pins have dropped. Reuse the original task
                        // budget and admission once, never a fresh job/ticket.
                        self.check_create_attempt(&attempt)?;
                        if preparation.first.is_some()
                            || attempt.phase != Phase::Prepare
                            || !attempt.flight_done.load(Ordering::Acquire)
                            || attempt.local.is_some()
                            || attempt.dispatched.load(Ordering::Acquire)
                            || preparation.job.is_stopped()
                            || preparation.job.deadline() != attempt.job.deadline()
                            || !Arc::ptr_eq(&preparation.current, &attempt.current)
                            || !Arc::ptr_eq(&preparation.recovery, &attempt.recovery)
                            || preparation.parent_components != attempt.parent_components
                            || preparation.name != attempt.name
                            || self
                                .root
                                .as_ref()
                                .is_none_or(|root| root.path != preparation.root_path)
                        {
                            return Err(Error::EditRecoveryUnavailable);
                        }
                        preparation.first = Some(prepared);
                        let task = attempt.task(Phase::Discover, TaskKind::Discover(preparation));
                        slot.attempts.push(attempt);
                        return Ok(FileCreateStep::DeferredBeforeCapture(task));
                    }
                    CaptureResult::Busy if preparation.first.is_some() => {
                        // BusyBeforeCapture would retire this owner and lose
                        // the original binding and consumed deferral allowance.
                        return Err(Error::EditRecoveryUnavailable);
                    }
                    CaptureResult::Busy => {
                        return Ok(FileCreateStep::Finished(
                            crate::FreshFileCreateOutcome::BusyBeforeCapture,
                        ));
                    }
                    CaptureResult::Incomplete => {
                        return Ok(FileCreateStep::Finished(
                            crate::FreshFileCreateOutcome::CapturedLocalIncomplete,
                        ));
                    }
                    CaptureResult::Ready(captured) => *captured,
                };
                self.dispatch_capture(&mut slot, attempt, prepared.admission, local, joined)
            }
            ReplyKind::Snapshot(result) => {
                let pending = attempt
                    .preparing_snapshot
                    .take()
                    .ok_or(Error::ConnectionStateInvalid)?;
                let (admission, prepared) = *result?;
                let was_deferred = pending.was_deferred;
                let (local, verified) =
                    match self.finish_snapshot(&attempt, pending, &admission, prepared) {
                        Ok(result) => result,
                        Err(CaptureCommitError::QuotaBusy) if !was_deferred => {
                            return Ok(FileCreateStep::Finished(
                                crate::FreshFileCreateOutcome::BusyBeforeCapture,
                            ));
                        }
                        Err(CaptureCommitError::QuotaBusy) => {
                            return Err(Error::EditRecoveryUnavailable);
                        }
                        Err(CaptureCommitError::PublishedIncomplete) => {
                            return Ok(FileCreateStep::Finished(
                                crate::FreshFileCreateOutcome::CapturedLocalIncomplete,
                            ));
                        }
                        Err(CaptureCommitError::Failed(error)) => return Err(error),
                    };
                self.dispatch_capture(&mut slot, attempt, admission, local, verified)
            }
            ReplyKind::Sent(pair) => {
                let (admission, proof) = *pair;
                let local = attempt
                    .local
                    .as_mut()
                    .ok_or(Error::ConnectionStateInvalid)?;
                let proof = match proof {
                    Ok(proof) => proof,
                    Err(_) => {
                        // A definite refusal of the PUT itself created nothing:
                        // record the existing Deferred (remote refused before
                        // creating) instead of Uncertain. Any other failure
                        // keeps the original conservative Uncertain record.
                        if let Some(refusal) = admission.remote_refusal() {
                            if local
                                .lease
                                .record_attention(
                                    crate::namespace_intent::NamespaceAttention::Deferred,
                                )
                                .is_ok()
                            {
                                return Ok(FileCreateStep::Finished(
                                    crate::FreshFileCreateOutcome::RemoteRefused {
                                        storage_full: refusal
                                            == crate::opencloud::file_create::RemoteCreateRefusal::StorageFull,
                                    },
                                ));
                            }
                            // The Deferred append itself failed: fall through
                            // to the original uncertain outcome (no record).
                            return Ok(FileCreateStep::Finished(
                                crate::FreshFileCreateOutcome::SubmittedUncertain,
                            ));
                        }
                        let _ = local.lease.record_attention(
                            crate::namespace_intent::NamespaceAttention::Uncertain,
                        );
                        return Ok(FileCreateStep::Finished(
                            crate::FreshFileCreateOutcome::SubmittedUncertain,
                        ));
                    }
                };
                if admission
                    .persist(&attempt.backend, &mut local.lease, &proof)
                    .is_err()
                {
                    return Ok(FileCreateStep::Finished(
                        crate::FreshFileCreateOutcome::SubmittedUncertain,
                    ));
                }
                self.advance_verified_file_send(&mut slot, attempt, admission, proof)
            }
            ReplyKind::Refreshed(pair) => {
                let (admission, refreshed) = *pair;
                let refreshed = match refreshed {
                    Ok(proof) => proof,
                    Err(_) => {
                        return Ok(FileCreateStep::Finished(
                            crate::FreshFileCreateOutcome::RemoteVerifiedLocalIncomplete,
                        ));
                    }
                };
                let local = attempt.local.take().ok_or(Error::ConnectionStateInvalid)?;
                let step = self.finish_create_local(&mut attempt, local, admission, refreshed)?;
                if matches!(&step, FileCreateStep::Task(_)) {
                    slot.attempts.push(attempt);
                }
                Ok(step)
            }
            ReplyKind::Completed(ok) => {
                if attempt.completing.is_none() || attempt.local.is_some() {
                    return Err(Error::ConnectionStateInvalid);
                }
                Ok(FileCreateStep::Finished(if ok {
                    crate::FreshFileCreateOutcome::LocallyCompleted
                } else {
                    crate::FreshFileCreateOutcome::RemoteVerifiedLocalIncomplete
                }))
            }
        }
    }

    fn advance_verified_file_send(
        &self,
        slot: &mut CreateOwner,
        mut attempt: OwnerAttempt,
        admission: Admission,
        proof: VerifiedCreateReadback,
    ) -> Result<FileCreateStep, Error> {
        attempt
            .local
            .as_mut()
            .ok_or(Error::ConnectionStateInvalid)?
            .remote_verified = true;
        if self.check_create_attempt(&attempt).is_err() {
            attempt
                .completion_trace
                .fail_at(CompletionStage::OriginalContext);
            return Ok(FileCreateStep::Finished(
                crate::FreshFileCreateOutcome::RemoteVerifiedLocalIncomplete,
            ));
        }
        let task = attempt.task(
            Phase::Refresh,
            TaskKind::Refresh(Box::new((admission, proof))),
        );
        slot.attempts.push(attempt);
        Ok(FileCreateStep::Task(task))
    }

    pub(crate) fn advance_verified_file_sends(
        &self,
        replies: Vec<FileCreateReply>,
    ) -> Vec<Result<FileCreateStep, Error>> {
        let rejected = || {
            (0..replies.len())
                .map(|_| Err(Error::ConnectionStateInvalid))
                .collect()
        };
        if !(2..=4).contains(&replies.len())
            || replies.iter().any(|reply| !reply.is_successful_send())
        {
            return rejected();
        }
        let Ok(mut slot) = self.create_owner.try_borrow_mut() else {
            return rejected();
        };
        let mut steps = rejected();
        let mut prepared = Vec::with_capacity(replies.len());
        for (index, reply) in replies.into_iter().enumerate() {
            let attempt = match self.take_current_file_attempt(&mut slot, &reply) {
                Ok(CorrelatedFileAttempt::Current(attempt)) => attempt,
                Ok(CorrelatedFileAttempt::Retired(step)) => {
                    steps[index] = Ok(step);
                    break;
                }
                Err(error) => {
                    steps[index] = Err(error);
                    break;
                }
            };
            let ReplyKind::Sent(pair) = reply.kind else {
                break;
            };
            let (admission, proof) = *pair;
            if let Ok(proof) = proof
                && attempt.local.is_some()
            {
                prepared.push(VerifiedFileSend {
                    index,
                    attempt,
                    admission,
                    proof,
                });
            } else {
                break;
            }
        }

        let grouped = if prepared.len() >= 2 {
            let mut checks = prepared
                .iter_mut()
                .map(|send| {
                    let attempt = &mut send.attempt;
                    let backend = &attempt.backend;
                    let current = &attempt.current;
                    let auth = attempt.key.authorization;
                    let ticket = &attempt.ticket;
                    let job = &attempt.job;
                    let admission = &send.admission;
                    let local = attempt.local.as_mut().expect("validated capture");
                    let check = move || {
                        if job.is_stopped() || !ticket.is_current() || !current(auth) {
                            return Err(crate::streamed_store::StoreError::IncompleteEvidence);
                        }
                        admission
                            .check(backend)
                            .map_err(|_| crate::streamed_store::StoreError::IncompleteEvidence)
                    };
                    (&mut local.lease, &send.proof, check)
                })
                .collect::<Vec<_>>();
            let mut requests = checks
                .iter_mut()
                .map(|(lease, proof, check)| {
                    (
                        &mut **lease,
                        *proof,
                        check as &dyn Fn() -> Result<(), crate::streamed_store::StoreError>,
                    )
                })
                .collect::<Vec<_>>();
            FileCreateLease::record_remote_verified_group(&mut requests)
        } else {
            Ok(false)
        };
        for mut send in prepared {
            if grouped == Ok(true) && send.admission.check(&send.attempt.backend).is_err() {
                send.attempt
                    .local
                    .as_mut()
                    .expect("validated capture")
                    .remote_verified = true;
                send.attempt
                    .completion_trace
                    .fail_at(CompletionStage::OriginalContext);
                steps[send.index] = Ok(FileCreateStep::Finished(
                    crate::FreshFileCreateOutcome::RemoteVerifiedLocalIncomplete,
                ));
                continue;
            }
            let persisted = match grouped {
                Ok(true) => true,
                Ok(false) => {
                    let local = send.attempt.local.as_mut().expect("validated capture");
                    send.admission
                        .persist(&send.attempt.backend, &mut local.lease, &send.proof)
                        .is_ok()
                }
                Err(_) => false,
            };
            steps[send.index] = if persisted {
                self.advance_verified_file_send(&mut slot, send.attempt, send.admission, send.proof)
            } else {
                Ok(FileCreateStep::Finished(
                    crate::FreshFileCreateOutcome::SubmittedUncertain,
                ))
            };
            if grouped == Ok(false) && !matches!(&steps[send.index], Ok(FileCreateStep::Task(_))) {
                break;
            }
        }
        steps
    }
    /// Close admission/cancel originals. False means task-owned SDK data has not
    /// drained yet; the root must remain connected until caller joins/drains it.
    pub(crate) fn close_fresh_personal_file_create(&self) -> bool {
        let Ok(mut slot) = self.create_owner.try_borrow_mut() else {
            return false;
        };
        slot.closed = true;
        for attempt in &slot.attempts {
            attempt.job.cancel();
        }
        // Keep every original native capture until its actual SDK/body flight
        // has disposed; no one result can release a sibling claim.
        slot.attempts
            .retain(|attempt| !attempt.flight_done.load(Ordering::Acquire));
        slot.attempts.is_empty()
    }
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn reconcile_fresh_personal_file_create(
        &self,
        backend: &Arc<crate::OpenCloudPlaceholderBackend>,
        name: &str,
        authorization: CapturedAuthorization,
        generation: u64,
        job: &crate::StreamedRecoveryJob,
        current: crate::opencloud::file_create::Current,
    ) -> Result<crate::FreshFileCreateOutcome, Error> {
        let mut step = self.begin_fresh_personal_file_create(
            backend,
            name,
            authorization,
            generation,
            job,
            current,
        )?;
        loop {
            step = match step {
                FileCreateStep::Finished(outcome) => return Ok(outcome),
                FileCreateStep::Task(task) => {
                    self.advance_fresh_personal_file_create(task.execute())?
                }
                FileCreateStep::DeferredBeforeCapture(task) => {
                    // This synchronous convenience caller has no scheduling
                    // owner. Dispose first, then retire only its original key;
                    // never execute repeatedly, cancel a shared job or close peers.
                    let key = Arc::clone(&task.key);
                    drop(task);
                    let mut slot = self
                        .create_owner
                        .try_borrow_mut()
                        .map_err(|_| Error::ConnectionStateInvalid)?;
                    let index = slot
                        .attempts
                        .iter()
                        .position(|attempt| Arc::ptr_eq(&attempt.key, &key))
                        .ok_or(Error::ConnectionStateInvalid)?;
                    let attempt = &slot.attempts[index];
                    if attempt.phase != Phase::Discover
                        || !attempt.flight_done.load(Ordering::Acquire)
                        || attempt.local.is_some()
                        || attempt.dispatched.load(Ordering::Acquire)
                    {
                        return Err(Error::ConnectionStateInvalid);
                    }
                    slot.attempts.remove(index);
                    return Ok(crate::FreshFileCreateOutcome::BusyBeforeCapture);
                }
            };
        }
    }
    fn finish_snapshot(
        &self,
        attempt: &OwnerAttempt,
        pending: PendingSnapshot,
        admission: &Admission,
        prepared: PreparedCapture,
    ) -> Result<(LocalCapture, VerifiedFileJoin), CaptureCommitError> {
        self.check_create_attempt(attempt)?;
        let PendingSnapshot {
            entry,
            relative_path,
            input,
            pin,
            raw,
            source,
            parent,
            ancestors,
            parent_snapshot,
            snapshot,
            usn,
            expected,
            store,
            ..
        } = pending;
        drop(input);
        let reference = SourceReference {
            owner: &source,
            raw,
            pin: Some(pin),
        };
        let components = attempt
            .parent_components
            .iter()
            .map(String::as_str)
            .collect::<Vec<_>>();
        let verify = || -> Result<(), Error> {
            self.check_create_attempt(attempt)?;
            admission
                .check(&attempt.backend)
                .map_err(|_| Error::ProviderUnavailable)?;
            let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
            let (_, checked_parent, _pins) = native_namespace_directory::pin_namespace_parent(
                root,
                &admission.parent.route,
                admission.parent.identity,
                &components,
                FILE_READ_ATTRIBUTES,
            )?;
            if checked_parent.identity != parent_snapshot.identity
                || !same_edit_snapshot(snapshot, plain_snapshot(&reference)?)
                || completion_usn(reference.raw, snapshot.identity.file_index)? != usn
                || !windows_paths_equal(
                    &final_path_for_handle(reference.raw)
                        .map_err(|_| Error::ConfiguredRootChanged)?,
                    &expected,
                )
            {
                return Err(Error::ConfiguredRootChanged);
            }
            Ok(())
        };
        let trace = &attempt.completion_trace;
        let generation = attempt.key.generation;
        let capture_job = admission.capture_job();
        let ticket = attempt.ticket.observation_probe();
        let stopped = || {
            capture_job.is_stopped()
                || !(attempt.current)(attempt.key.authorization)
                || attempt.backend.is_revoked()
                || !ticket()
        };
        let mut full_components = attempt.parent_components.clone();
        full_components.push(attempt.name.clone());
        let target = NativeStorageCaptureTarget {
            scope: admission.parent.scope.clone(),
            root: attempt.key.root,
            components: full_components.clone(),
            relative_path: relative_path.clone(),
            generation,
            local_file: LocalFileIdentity {
                volume_serial: snapshot.identity.volume_serial,
                file_index: snapshot.identity.file_index,
            },
            positive_usn: usn,
            content_len: snapshot.file_size,
            job: &capture_job,
            verify: &verify,
            stopped: &stopped,
        };
        // Consume the exact worker proof only in the original owner step.
        // Keep the native source pinned through publication and dispatch.
        let digest = *prepared.digest();
        trace.enter(CompletionStage::CaptureReservation);
        let committed = measure_capture_commit(|| -> Result<_, CaptureCommitError> {
            let stage = store
                .snapshot_store()
                .try_stage_prepared(prepared, &target)
                .map_err(|_| Error::EditRecoveryUnavailable)?
                .ok_or(CaptureCommitError::QuotaBusy)?;
            target.reverify()?;
            let committed = stage
                .verify_and_commit_retained(&mut || stopped())
                .map_err(|_| Error::EditRecoveryUnavailable)?;
            if committed.manifest().content_sha256() != &digest {
                return Err(Error::EditRecoveryUnavailable.into());
            }
            target.reverify()?;
            Ok(committed)
        })?;
        let joined = {
            trace.enter(CompletionStage::CaptureFileJoin);
            let _timer = crate::recovery_checkpoint_timing::owner_timer(
                crate::recovery_checkpoint_timing::OwnerCost::CapturePublish,
            );

            store
                .publish_fresh_retained(
                    NamespaceIntent {
                        schema_version: 1,
                        record_id: "0".repeat(32),
                        record_generation: generation,
                        operation: NamespaceOperation::CreateFile {
                            destination: entry,
                            content: NamespaceFileContent {
                                byte_len: snapshot.file_size,
                                sha256: digest.iter().map(|b| format!("{b:02x}")).collect(),
                            },
                        },
                    },
                    committed,
                    CapturedCreatePath::new(full_components.clone(), relative_path)
                        .map_err(|_| Error::EditRecoveryUnavailable)?,
                    &mut || stopped(),
                )
                .map_err(|_| Error::EditRecoveryUnavailable)?
        };
        let (lease, original_join, streamed_key) = (|| -> Result<_, Error> {
            target.reverify()?;
            verify()?;
            let _timer = crate::recovery_checkpoint_timing::owner_timer(
                crate::recovery_checkpoint_timing::OwnerCost::CaptureDispatch,
            );
            let lease = store
                .acquire_dispatch_fresh(&joined)
                .map_err(|_| Error::EditRecoveryUnavailable)?;
            let original_join = joined.record().clone();
            attempt
                .completion_trace
                .enter(CompletionStage::CaptureDispatchKey);
            let streamed_key = store
                .snapshot_store()
                .record_key(original_join.snapshot_id())
                .map_err(|_| Error::EditRecoveryUnavailable)?;
            verify()?;
            Ok((lease, original_join, streamed_key))
        })()
        .map_err(|error| {
            trace.fail_error(&error);
            CaptureCommitError::PublishedIncomplete
        })?;
        drop(reference);
        Ok((
            LocalCapture {
                source,
                _parent: parent,
                _ancestors: ancestors,
                parent_snapshot,
                snapshot,
                usn,
                expected,
                digest,
                store,
                lease,
                original_join,
                streamed_key,
                remote_verified: false,
            },
            joined.into_verified(),
        ))
    }

    fn dispatch_capture(
        &self,
        slot: &mut CreateOwner,
        mut attempt: OwnerAttempt,
        admission: Admission,
        mut local: LocalCapture,
        joined: VerifiedFileJoin,
    ) -> Result<FileCreateStep, Error> {
        if self.check_create_attempt(&attempt).is_err() {
            attempt
                .completion_trace
                .fail_at(CompletionStage::OriginalContext);
            return Ok(FileCreateStep::Finished(
                crate::FreshFileCreateOutcome::CapturedLocalIncomplete,
            ));
        }
        // Claim the original live ticket before writing Submitted. A
        // refused claim has no send and must retain a pending capture.
        if !attempt.ticket.claim_dispatch() {
            return Ok(FileCreateStep::Finished(
                crate::FreshFileCreateOutcome::CapturedLocalIncomplete,
            ));
        }
        attempt.dispatched.store(true, Ordering::Release);
        // Write-ahead history still precedes construction of any Send
        // task; a persistence refusal cannot dispatch the body.
        if crate::recovery_checkpoint_timing::measure_owner_result(
            crate::recovery_checkpoint_timing::OwnerCost::MarkSubmitted,
            || local.lease.mark_submitted(),
        )
        .is_err()
        {
            return Ok(FileCreateStep::Finished(
                crate::FreshFileCreateOutcome::CapturedLocalIncomplete,
            ));
        }
        attempt.local = Some(local);
        let task = attempt.task(Phase::Send, TaskKind::Send(Box::new((admission, joined))));
        slot.attempts.push(attempt);
        Ok(FileCreateStep::Task(task))
    }

    fn capture_create_local(
        &self,
        attempt: &OwnerAttempt,
        admission: &Admission,
        rename: &Arc<FileRenameStore>,
        native_facts: &NativeCreateFacts,
        siblings: &[OwnerAttempt],
        was_deferred: bool,
    ) -> Result<CaptureResult, Error> {
        use sha2::Digest;
        let trace = &attempt.completion_trace;
        trace.enter(CompletionStage::CaptureContext);
        self.check_create_attempt(attempt)?;
        let backend = &attempt.backend;
        let authorization = attempt.key.authorization;
        let generation = attempt.key.generation;
        let name = attempt.name.as_str();
        let components: Vec<_> = attempt
            .parent_components
            .iter()
            .map(String::as_str)
            .collect();
        let relative_path = crate::personal_create_relative(&components, name)
            .ok_or(Error::InvalidConfiguredRoot)?;
        let current = &attempt.current;
        let capture_job = admission.capture_job();
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        let physical = attempt.key.root;
        let captured = &admission.parent;
        trace.enter(CompletionStage::CaptureParent);
        let (parent, parent_snapshot, _ancestors) =
            native_namespace_directory::pin_namespace_parent(
                root,
                &captured.route,
                captured.identity,
                &components,
                FILE_READ_ATTRIBUTES,
            )?;
        trace.enter(CompletionStage::CapturePath);
        let path = attempt
            .parent_components
            .iter()
            .fold(root.path.clone(), |path, part| path.join(part))
            .join(name);
        let wide = wide_path(&path)?;
        trace.enter(CompletionStage::CaptureSourceProbe);
        // SAFETY: bounded no-follow metadata probe, no data or DELETE access.
        let raw = unsafe {
            CreateFileW(
                wide.as_ptr(),
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                null(),
                OPEN_EXISTING,
                FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if raw.is_null() || raw == INVALID_HANDLE_VALUE {
            // No source handle, reservation or dispatch exists yet.
            let code = unsafe { GetLastError() };
            if code == ERROR_SHARING_VIOLATION {
                return Ok(CaptureResult::Busy);
            }
            let hresult = if (code as i32) <= 0 {
                code as i32
            } else {
                ((code & 0xffff) | 0x8007_0000) as i32
            };
            return Err(native_error("probe fresh file-create source", hresult));
        }
        trace.enter(CompletionStage::CaptureProbeShape);
        let probe = RawOwnedHandle(raw);
        let before = root_snapshot(probe.0)?;
        if before.file_attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) != 0
            || before.reparse_tag != 0
            || before.placeholder_state != 0
        {
            return Err(Error::ConfiguredRootChanged);
        }
        let mut native_parents = Vec::with_capacity(_ancestors.len() + 2);
        native_parents.push(LocalFileIdentity {
            volume_serial: physical.volume_serial,
            file_index: physical.file_index,
        });
        native_parents.extend(_ancestors.iter().map(|(_, snapshot)| LocalFileIdentity {
            volume_serial: snapshot.identity.volume_serial,
            file_index: snapshot.identity.file_index,
        }));
        native_parents.push(LocalFileIdentity {
            volume_serial: parent_snapshot.identity.volume_serial,
            file_index: parent_snapshot.identity.file_index,
        });
        let mut full_components = attempt.parent_components.clone();
        full_components.push(attempt.name.clone());
        // A failed reference must never mask a substitution already
        // visible to the no-follow probe. Rejoin again on the held source.
        trace.enter(CompletionStage::CaptureWorkerFacts);
        if !native_facts.matches(
            physical,
            &full_components,
            FreshCreateTargetKind::File,
            LocalFileIdentity {
                volume_serial: before.identity.volume_serial,
                file_index: before.identity.file_index,
            },
            &native_parents,
        ) {
            return Err(Error::ConfiguredRootChanged);
        }
        trace.enter(CompletionStage::CaptureProtectedOpen);
        let source = match SourceOwner::open(&wide) {
            Ok(value) => value,
            Err(Error::Native { hresult, .. }) if hresult as u32 == 0x80070020 => {
                return Ok(CaptureResult::Busy);
            }
            Err(error) => return Err(error),
        };
        trace.enter(CompletionStage::CaptureReference);
        let Some(reference) = source.try_reference()? else {
            return Ok(CaptureResult::ReferenceLost);
        };
        trace.enter(CompletionStage::CaptureShape);
        let snapshot = plain_snapshot(&reference)?;
        trace.enter(CompletionStage::CaptureRevision);
        let usn = completion_usn(reference.raw, snapshot.identity.file_index)?;
        trace.enter(CompletionStage::CaptureIdentity);
        if before.identity != snapshot.identity
            || before.file_attributes != snapshot.file_attributes
            || before.reparse_tag != snapshot.reparse_tag
            || before.placeholder_state != snapshot.placeholder_state
            || snapshot.identity.volume_serial != physical.volume_serial
            || snapshot.identity == parent_snapshot.identity
            || siblings
                .iter()
                .any(|sibling| sibling.captured_identity() == Some(snapshot.identity))
        {
            return Err(Error::ConfiguredRootChanged);
        }
        trace.enter(CompletionStage::CapturePath);
        let parent_path =
            final_path_for_handle(parent.0).map_err(|_| Error::ConfiguredRootChanged)?;
        let expected = parent_path.join(name);
        if !windows_paths_equal(
            &final_path_for_handle(reference.raw).map_err(|_| Error::ConfiguredRootChanged)?,
            &expected,
        ) {
            return Err(Error::ConfiguredRootChanged);
        }
        // Explorer may finish its last write between the metadata probe and
        // the exclusive source open. No body, intent or dispatch exists yet.
        // Keep the original candidate/deadline and reacquire all admission on
        // the next turn; identity, shape, link and path mismatches above hold.
        if before.file_size != snapshot.file_size
            || before.last_write_time != snapshot.last_write_time
        {
            return Ok(CaptureResult::Busy);
        }
        drop(probe); // No leaf share restriction remains during network phases.
        // Only label the initial verification. Later checks retain their
        // reservation, snapshot or publication stage on any failure.
        let verify_source = |initial: bool| -> Result<(), Error> {
            let mark = |stage| {
                if initial {
                    trace.enter(stage);
                }
            };
            mark(CompletionStage::CaptureContext);
            if !attempt.ticket.is_current() {
                return Err(Error::EditRecoveryUnavailable);
            }
            admission
                .check(backend)
                .map_err(|_| Error::ProviderUnavailable)?;
            mark(CompletionStage::CaptureRoot);
            root.verify_identity(true)?;
            root.verify_registered()?;
            mark(CompletionStage::CaptureRecheckShape);
            let now = plain_snapshot(&reference)?;
            mark(CompletionStage::CaptureRecheckRevision);
            let revision = completion_usn(reference.raw, now.identity.file_index)?;
            mark(CompletionStage::CaptureRecheckParent);
            let (_, checked_parent, _pins) = native_namespace_directory::pin_namespace_parent(
                root,
                &captured.route,
                captured.identity,
                &components,
                FILE_READ_ATTRIBUTES,
            )?;
            mark(CompletionStage::CaptureRecheckShape);
            if !same_edit_snapshot(snapshot, now) {
                return Err(Error::ConfiguredRootChanged);
            }
            mark(CompletionStage::CaptureRecheckRevision);
            if revision != usn {
                return Err(Error::ConfiguredRootChanged);
            }
            mark(CompletionStage::CaptureRecheckParent);
            if checked_parent.identity != parent_snapshot.identity {
                return Err(Error::ConfiguredRootChanged);
            }
            mark(CompletionStage::CaptureRecheckPath);
            if !windows_paths_equal(
                &final_path_for_handle(reference.raw).map_err(|_| Error::ConfiguredRootChanged)?,
                &expected,
            ) {
                return Err(Error::ConfiguredRootChanged);
            }
            Ok(())
        };
        verify_source(true)?;
        let verify = || verify_source(false);
        trace.enter(CompletionStage::CaptureStoreBinding);
        let store = FileCreateStore::new(rename.snapshot_store().clone())
            .map_err(|_| Error::EditRecoveryUnavailable)?;
        trace.enter(CompletionStage::CaptureWorkerFacts);
        let local_file = LocalFileIdentity {
            volume_serial: snapshot.identity.volume_serial,
            file_index: snapshot.identity.file_index,
        };
        // Worker classification grants no capture authority. Match its native
        // facts against this owner's freshly pinned chain and protected source
        // before reserving or publishing any snapshot or dispatching a send.
        if !native_facts.matches(
            physical,
            &full_components,
            FreshCreateTargetKind::File,
            local_file,
            &native_parents,
        ) {
            return Err(Error::ConfiguredRootChanged);
        }
        let entry = LocalNamespaceEntry {
            parent: NamespaceParent {
                scope: captured.scope.clone(),
                authorization,
                classification: StorageClassification::Ordinary,
                local_file: LocalFileIdentity {
                    volume_serial: parent_snapshot.identity.volume_serial,
                    file_index: parent_snapshot.identity.file_index,
                },
                local_components: attempt.parent_components.clone(),
                remote: captured.remote.clone(),
            },
            name: name.into(),
            local_file,
            object_kind: NamespaceObjectKind::File,
        };
        self.check_create_attempt(attempt)?;
        let stopped = || {
            capture_job.is_stopped()
                || !current(authorization)
                || backend.is_revoked()
                || !attempt.ticket.is_current()
        };
        if store.snapshot_store().supports_worker_completion()
            && snapshot.file_size <= crate::streamed_store::MAX_PREPARED_CAPTURE_BYTES
        {
            verify()?;
            // SAFETY: the borrowed Win32 handle is live under the original CF
            // reference. Duplicate the file object, never the opaque CF owner.
            // The private duplicate closes before release, including cancellation.
            let duplicate = unsafe { BorrowedHandle::borrow_raw(reference.raw) }
                .try_clone_to_owned()
                .map_err(|_| Error::EditRecoveryUnavailable)?;
            let input = Arc::new(Mutex::new(Some(duplicate)));
            let work = SnapshotWork {
                input: Arc::clone(&input),
                state: Arc::clone(&self.state),
                composite: self.composite_root_identity,
                root_path: root.path.clone(),
                store: Arc::clone(&store),
                // The exact claim is owner-only and cannot transition until this
                // flight is returned. Use its lifetime/close epoch on workers:
                // contending on the callback try_lock itself poisons admission.
                ticket: attempt.ticket.observation_probe(),
                current: attempt.current.clone(),
                snapshot,
                usn,
                expected: expected.clone(),
                entry: entry.clone(),
                relative_path: relative_path.clone(),
            };
            let mut reference = reference;
            let raw = reference.raw;
            let pin = reference.pin.take().ok_or(Error::ConnectionStateInvalid)?;
            drop(reference);
            let pending = PendingSnapshot {
                entry,
                relative_path,
                input: SnapshotInput(input),
                pin,
                raw,
                source,
                parent,
                ancestors: _ancestors,
                parent_snapshot,
                snapshot,
                usn,
                expected,
                store,
                was_deferred,
            };
            return Ok(CaptureResult::Queue(Box::new((pending, work))));
        }
        // Large files and legacy stores use streaming capture with the SDK scope, pinned native
        // source/USN and original job/context closures; no hint-derived scope.
        let target = NativeStorageCaptureTarget {
            scope: captured.scope.clone(),
            root: physical,
            components: full_components,
            relative_path: relative_path.clone(),
            generation,
            local_file,
            positive_usn: usn,
            content_len: snapshot.file_size,
            job: &capture_job,
            verify: &verify,
            stopped: &stopped,
        };
        trace.enter(CompletionStage::CaptureReservation);
        let capture = measure_capture_commit(|| -> Result<_, CaptureCommitError> {
            let reservation = store
                .snapshot_store()
                .try_begin_native_capture(
                    SnapshotBinding {
                        record_id: String::new(),
                        scope: captured.scope.clone(),
                        generation,
                        local_file,
                        relative_path: relative_path.clone(),
                        remote: None,
                        content_len: snapshot.file_size,
                    },
                    &target,
                )
                .map_err(|_| Error::EditRecoveryUnavailable)?
                .ok_or(CaptureCommitError::QuotaBusy)?;
            trace.enter(CompletionStage::CaptureSnapshot);
            let mut reader = Reader {
                source: CaptureInput::Original(&reference),
                offset: 0,
                length: snapshot.file_size,
                eof: false,
                hash: sha2::Sha256::new(),
                job: &capture_job,
                stopped: &stopped,
            };
            let stage = reservation
                .capture(&mut reader, &mut || stopped())
                .map_err(|_| Error::EditRecoveryUnavailable)?;
            if !reader.eof || reader.offset != snapshot.file_size {
                return Err(Error::EditRecoveryUnavailable.into());
            }
            let digest: [u8; 32] = reader.hash.finalize().into();
            verify()?;
            let committed = stage
                .verify_and_commit(&mut || stopped())
                .map_err(|_| Error::EditRecoveryUnavailable)?;
            if committed.manifest().content_sha256() != &digest {
                return Err(Error::EditRecoveryUnavailable.into());
            }
            verify()?;
            Ok((committed, digest))
        });
        let (committed, digest) = match capture {
            Ok(value) => value,
            Err(CaptureCommitError::QuotaBusy) => return Ok(CaptureResult::Busy),
            Err(CaptureCommitError::PublishedIncomplete) => return Ok(CaptureResult::Incomplete),
            Err(CaptureCommitError::Failed(error)) => return Err(error),
        };
        trace.enter(CompletionStage::CaptureFileJoin);
        let publish_timer = crate::recovery_checkpoint_timing::owner_timer(
            crate::recovery_checkpoint_timing::OwnerCost::CapturePublish,
        );
        let joined = store
            .publish_fresh(
                NamespaceIntent {
                    schema_version: 1,
                    record_id: "0".repeat(32),
                    record_generation: generation,
                    operation: NamespaceOperation::CreateFile {
                        destination: entry,
                        content: NamespaceFileContent {
                            byte_len: snapshot.file_size,
                            sha256: digest.iter().map(|b| format!("{b:02x}")).collect(),
                        },
                    },
                },
                committed,
                CapturedCreatePath::new(
                    attempt
                        .parent_components
                        .iter()
                        .cloned()
                        .chain(std::iter::once(name.into()))
                        .collect(),
                    relative_path,
                )
                .map_err(|_| Error::EditRecoveryUnavailable)?,
                &mut || stopped(),
            )
            .map_err(|_| Error::EditRecoveryUnavailable)?;
        drop(publish_timer);
        if verify().is_err() {
            return Ok(CaptureResult::Incomplete);
        }
        let _dispatch_timer = crate::recovery_checkpoint_timing::owner_timer(
            crate::recovery_checkpoint_timing::OwnerCost::CaptureDispatch,
        );
        let lease = match store.acquire_dispatch_fresh(&joined) {
            Ok(lease) => lease,
            Err(_) => return Ok(CaptureResult::Incomplete),
        };
        let original_join = joined.record().clone();
        trace.enter(CompletionStage::CaptureDispatchKey);
        let streamed_key = store
            .snapshot_store()
            .record_key(original_join.snapshot_id())
            .map_err(|_| Error::EditRecoveryUnavailable)?;
        if target.reverify().is_err() {
            return Ok(CaptureResult::Incomplete);
        }
        // Target/source reference span local FileJoin AND dispatch acquisition;
        // the SAME opaque owner survives, with no network-long raw reference.
        drop(target);
        drop(reference);
        Ok(CaptureResult::Ready(Box::new((
            LocalCapture {
                source,
                _parent: parent,
                _ancestors,
                parent_snapshot,
                snapshot,
                usn,
                expected,
                digest,
                store,
                lease,
                original_join,
                streamed_key,
                remote_verified: false,
            },
            joined.into_verified(),
        ))))
    }
    fn finish_create_local(
        &self,
        attempt: &mut OwnerAttempt,
        local: LocalCapture,
        admission: Admission,
        proof: RefreshedCreateReadback,
    ) -> Result<FileCreateStep, Error> {
        let trace = Arc::clone(&attempt.completion_trace);
        trace.enter(CompletionStage::OriginalContext);
        let result = self.finish_create_local_traced(attempt, local, admission, proof, &trace);
        if let Err(error) = &result {
            trace.fail_error(error);
        }
        result
    }
    fn finish_create_local_traced(
        &self,
        attempt: &mut OwnerAttempt,
        local: LocalCapture,
        admission: Admission,
        proof: RefreshedCreateReadback,
        trace: &CompletionTrace,
    ) -> Result<FileCreateStep, Error> {
        use crate::FreshFileCreateOutcome::*;
        self.check_create_attempt(attempt)?;
        let components: Vec<_> = attempt
            .parent_components
            .iter()
            .map(String::as_str)
            .collect();
        let ticket = &mut attempt.ticket;
        let backend = &attempt.backend;
        let authorization = attempt.key.authorization;
        let current = attempt.current.clone();
        let recovery = attempt.recovery.clone();
        let tracker = attempt.tracker.clone();
        let capture_job = admission.capture_job();
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        let LocalCapture {
            source,
            _parent,
            _ancestors,
            parent_snapshot,
            snapshot,
            usn,
            expected,
            digest,
            store,
            mut lease,
            original_join,
            streamed_key,
            ..
        } = local;
        // Own Pending snapshot is covered by initialclean0 + same retained owned
        // ticket/observation. Never rescan it as unrelated pending content.
        let after_publication = || {
            current(authorization)
                && self
                    .file_create_guard_context(backend)
                    .is_ok_and(|(actual_tracker, actual)| {
                        Arc::ptr_eq(&actual, &recovery) && Arc::ptr_eq(&actual_tracker, &tracker)
                    })
        };
        // Full original context/recovery checks occur outside backend.state.
        if !after_publication() {
            trace.fail();
            return Ok(FileCreateStep::Finished(RemoteVerifiedLocalIncomplete));
        }
        let inside_publication = || {
            current(authorization)
                && self.connected
                && !self.namespace_observation_closed
                && self.state.readiness.load(Ordering::Acquire) == CALLBACK_READY
                && !backend.is_revoked()
                && self
                    .state
                    .observed_unverifiable_closes
                    .load(Ordering::Acquire)
                    == 0
        };
        let complete = |final_reference: &SourceReference<'_>| -> Result<(), Error> {
            trace.enter(CompletionStage::OriginalContext);
            if !inside_publication() {
                return Err(Error::EditRecoveryUnavailable);
            }
            admission
                .check(backend)
                .map_err(|_| Error::ProviderUnavailable)?;
            trace.enter(CompletionStage::RootIdentity);
            root.verify_identity(true)?;
            trace.enter(CompletionStage::RootRegistration);
            root.verify_registered()?;
            trace.enter(CompletionStage::SourceSnapshot);
            let (now, current_usn) = plain(final_reference)?;
            if !same_edit_snapshot(snapshot, now) || current_usn != usn {
                return Err(Error::ConfiguredRootChanged);
            }
            trace.enter(CompletionStage::ParentIdentity);
            let (_, actual_parent, _pins) = native_namespace_directory::pin_namespace_parent(
                root,
                &admission.parent.route,
                admission.parent.identity,
                &components,
                FILE_READ_ATTRIBUTES,
            )?;
            if actual_parent.identity != parent_snapshot.identity {
                return Err(Error::ConfiguredRootChanged);
            }
            trace.enter(CompletionStage::SourcePath);
            if !windows_paths_equal(
                &final_path_for_handle(final_reference.raw)
                    .map_err(|_| Error::ConfiguredRootChanged)?,
                &expected,
            ) {
                return Err(Error::ConfiguredRootChanged);
            }
            trace.enter(CompletionStage::SourceHashBeforeConvert);
            hash_source(final_reference, snapshot.file_size, &capture_job, &digest)?;
            trace.enter(CompletionStage::SourceSnapshotAfterHash);
            let after = plain(final_reference)?;
            if !same_edit_snapshot(snapshot, after.0) || after.1 != usn {
                return Err(Error::ConfiguredRootChanged);
            }
            Ok(())
        };
        trace.enter(CompletionStage::Publication);
        let final_reference = match admission.publish_and_complete(backend, &proof, |identity| {
            // Metadata HTTP has finished. Re-reference only this SAME owner;
            // a foreground break refuses completion, never reopen/rebase.
            trace.enter(CompletionStage::SourceReference);
            let final_reference = source.reference()?;
            complete(&final_reference)?;
            trace.enter(CompletionStage::OriginalContext);
            admission
                .check(backend)
                .map_err(|_| Error::ProviderUnavailable)?;
            trace.enter(CompletionStage::RootIdentity);
            root.verify_identity(true)?;
            trace.enter(CompletionStage::RootRegistration);
            root.verify_registered()?;
            trace.enter(CompletionStage::OriginalContext);
            if !inside_publication() {
                return Err(Error::EditRecoveryUnavailable);
            }
            trace.enter(CompletionStage::CompletionClaim);
            if !ticket.claim_completion() {
                return Err(Error::EditRecoveryUnavailable);
            }
            let mut converted_usn = 0i64;
            // SAFETY: same exclusive WRITE_ACCESS owner, continuously
            // referenced across original proofs and this one convert-and-mark.
            // All bytes remain resident; no dehydration, force or retry.
            trace.enter(CompletionStage::ConvertAndMarkInSync);
            let hr = unsafe {
                CfConvertToPlaceholder(
                    final_reference.raw,
                    identity.as_ptr().cast(),
                    16,
                    CF_CONVERT_FLAG_MARK_IN_SYNC,
                    &mut converted_usn,
                    null_mut(),
                )
            };
            if hr != 0 {
                return Err(native_error("convert fresh file-create", hr));
            }
            trace.enter(CompletionStage::ConvertedUsn);
            if converted_usn < 0 {
                return Err(Error::EditRecoveryUnavailable);
            }
            trace.enter(CompletionStage::PlaceholderIdentity);
            verify_completion_identity(source.0, identity)?;
            trace.enter(CompletionStage::ConvertedShape);
            validate_converted(&final_reference, snapshot, &expected, identity, true)?;
            trace.enter(CompletionStage::SourceHashAfterConvert);
            hash_source(&final_reference, snapshot.file_size, &capture_job, &digest)?;
            trace.enter(CompletionStage::ConvertedUsnRead);
            let observed_usn = completion_usn(final_reference.raw, snapshot.identity.file_index)?;
            trace.enter(CompletionStage::ConvertedUsnCompare);
            if observed_usn <= 0 || (converted_usn > 0 && observed_usn != converted_usn) {
                return Err(Error::ConfiguredRootChanged);
            }
            trace.enter(CompletionStage::OriginalContext);
            admission
                .check(backend)
                .map_err(|_| Error::ProviderUnavailable)?;
            trace.enter(CompletionStage::RootIdentity);
            root.verify_identity(true)?;
            trace.enter(CompletionStage::RootRegistration);
            root.verify_registered()?;
            trace.enter(CompletionStage::OriginalContext);
            if !inside_publication() {
                return Err(Error::EditRecoveryUnavailable);
            }
            trace.enter(CompletionStage::ConversionJournal);
            let compare_usn =
                journal_converted_usn(&final_reference, snapshot.identity.file_index)?;
            trace.enter(CompletionStage::ConversionJournalStable);
            hash_source(&final_reference, snapshot.file_size, &capture_job, &digest)?;
            validate_converted(&final_reference, snapshot, &expected, identity, true)?;
            admission
                .check(backend)
                .map_err(|_| Error::ProviderUnavailable)?;
            root.verify_identity(true)?;
            root.verify_registered()?;
            if !inside_publication() {
                return Err(Error::EditRecoveryUnavailable);
            }
            if completion_usn(final_reference.raw, snapshot.identity.file_index)? != compare_usn {
                return Err(Error::ConfiguredRootChanged);
            }
            trace.enter(CompletionStage::InSyncShape);
            validate_converted(&final_reference, snapshot, &expected, identity, true)?;
            trace.enter(CompletionStage::SourceHashAfterSync);
            hash_source(&final_reference, snapshot.file_size, &capture_job, &digest)?;
            trace.enter(CompletionStage::InSyncUsnRead);
            let after_usn = completion_usn(final_reference.raw, snapshot.identity.file_index)?;
            trace.enter(CompletionStage::InSyncUsnCompare);
            if compare_usn <= 0 || after_usn != compare_usn {
                return Err(Error::ConfiguredRootChanged);
            }
            trace.enter(CompletionStage::FinalRootIdentity);
            root.verify_identity(true)?;
            trace.enter(CompletionStage::FinalRootRegistration);
            root.verify_registered()?;
            trace.enter(CompletionStage::FinalCurrent);
            if !inside_publication() {
                return Err(Error::EditRecoveryUnavailable);
            }
            trace.enter(CompletionStage::Publication);
            Ok(final_reference)
        }) {
            Ok(reference) => {
                trace.enter(CompletionStage::PostPublicationCurrent);
                if !after_publication() {
                    trace.fail();
                    return Ok(FileCreateStep::Finished(RemoteVerifiedLocalIncomplete));
                }
                reference
            }
            Err(error) => {
                trace.fail_error(&error);
                return Ok(FileCreateStep::Finished(RemoteVerifiedLocalIncomplete));
            }
        };
        // Backend state/provider permit are now gone. Keep the SAME source
        // reference while taking record/quota locks for linked custody.
        trace.enter(CompletionStage::CompletionReport);
        let report = proof
            .report_for(lease.record().intent())
            .map_err(|_| Error::EditRecoveryUnavailable)?;
        if store.snapshot_store().supports_worker_completion() {
            if !after_publication() || admission.check(backend).is_err() {
                trace.fail();
                return Ok(FileCreateStep::Finished(RemoteVerifiedLocalIncomplete));
            }
            let live = Arc::new(Mutex::new(true));
            let work = CompletionWork {
                live: Arc::clone(&live),
                state: Arc::clone(&self.state),
                root_path: root.path.clone(),
                composite: self.composite_root_identity,
                tracker,
                recovery,
                admission,
                lease,
                join: original_join,
                key: streamed_key,
                report,
            };
            let mut final_reference = final_reference;
            let pin = final_reference
                .pin
                .take()
                .ok_or(Error::ConnectionStateInvalid)?;
            drop(final_reference);
            attempt.completing = Some(PendingCompletion {
                live,
                _pin: pin,
                _source: source,
                _parent,
                _ancestors,
                snapshot,
                store: Arc::clone(store.snapshot_store()),
            });
            // Don't leave a reusable owner quota hold in the worker's way.
            crate::release_step_quota();
            return Ok(FileCreateStep::Task(
                attempt.task(Phase::Complete, TaskKind::Complete(Box::new(work))),
            ));
        }
        let completion = NativeFileCreateCompletion {
            _reference: CompletionReference::Direct {
                _pin: &final_reference,
            },
            store: store.snapshot_store().clone(),
            join: original_join,
            key: streamed_key,
            report,
        };
        let custody = (|| {
            trace.enter(CompletionStage::CustodyCurrent);
            if !after_publication() || admission.check(backend).is_err() {
                return Err(crate::streamed_store::StoreError::Invalid);
            }
            trace.enter(CompletionStage::SnapshotLease);
            let mut snapshot_lease = store
                .snapshot_store()
                .acquire_dispatch(completion.snapshot().1)?;
            trace.enter(CompletionStage::CustodyCurrent);
            if !after_publication() || admission.check(backend).is_err() {
                return Err(crate::streamed_store::StoreError::Invalid);
            }
            // One write: the snapshot acknowledgement and LocalCompleted.
            trace.enter(CompletionStage::SnapshotAck);
            trace.enter(CompletionStage::JoinCompletion);
            lease.record_create_completion(&completion, &mut snapshot_lease)
        })();
        Ok(FileCreateStep::Finished(if custody.is_ok() {
            LocallyCompleted
        } else {
            trace.fail();
            RemoteVerifiedLocalIncomplete
        }))
    }
}

// One journal phase for an already verified conversion on the SAME referenced
// exclusive owner. Never repeat it to rebase a refused comparison or update.
// This is postproof, not a data flush, writer fence or completion authority.
// Each caller retains its original conversion and completion protocol; this
// helper grants no conversion, in-sync update or acknowledgment authority.
fn journal_converted_usn(
    source: &SourceReference<'_>,
    expected_file_id: u64,
) -> Result<i64, Error> {
    const FSCTL_WRITE_USN_CLOSE_RECORD: u32 = 0x0009_00ef;
    let mut usn = 0_i64;
    let mut io = CompletionIo::new()?;
    // SAFETY: the original referenced raw handle, exact aligned output and
    // owned OVERLAPPED/event remain live until definitive I/O completion.
    // This appends a close record without changing file data or permissions.
    let result = unsafe {
        DeviceIoControl(
            source.raw,
            FSCTL_WRITE_USN_CLOSE_RECORD,
            null(),
            0,
            (&mut usn as *mut i64).cast(),
            size_of::<i64>() as u32,
            null_mut(),
            (&mut io.overlapped as *mut CompletionOverlapped).cast(),
        )
    };
    if io.finish(source.raw, result)? != size_of::<i64>() as u32
        || usn <= 0
        || completion_usn(source.raw, expected_file_id)? != usn
    {
        return Err(Error::EditRecoveryUnavailable);
    }
    Ok(usn)
}

fn hash_source(
    source: &SourceReference<'_>,
    length: u64,
    job: &crate::StreamedRecoveryJob,
    expected: &[u8; 32],
) -> Result<(), Error> {
    measure_native_hash(|| {
        use sha2::Digest;
        let stopped = || job.is_stopped();
        let mut reader = Reader {
            source: CaptureInput::Original(source),
            offset: 0,
            length,
            eof: false,
            hash: sha2::Sha256::new(),
            job,
            stopped: &stopped,
        };
        io::copy(&mut reader, &mut io::sink()).map_err(|error| {
            error
                .get_ref()
                .and_then(|source| source.downcast_ref::<Error>())
                .copied()
                .unwrap_or(Error::EditRecoveryUnavailable)
        })?;
        if !reader.eof
            || reader.offset != length
            || <[u8; 32]>::from(reader.hash.finalize()) != *expected
        {
            return Err(Error::ConfiguredRootChanged);
        }
        Ok(())
    })
}
fn validate_converted(
    source: &SourceReference<'_>,
    before: RootSnapshot,
    expected_path: &Path,
    identity: &[u8; 16],
    require_in_sync: bool,
) -> Result<(), Error> {
    let (now, links) = root_snapshot_with_links(source.raw)?;
    if links != 1
        || now.identity != before.identity
        || now.file_size != before.file_size
        || now.last_write_time != before.last_write_time
        || now.file_attributes & FILE_ATTRIBUTE_DIRECTORY != 0
        || now.file_attributes & FILE_ATTRIBUTE_REPARSE_POINT == 0
        || !cleanup_cloud_reparse_tag(now.reparse_tag)
        || now.placeholder_state & CF_PLACEHOLDER_STATE_PLACEHOLDER == 0
        || now.placeholder_state
            & (CF_PLACEHOLDER_STATE_PARTIAL | CF_PLACEHOLDER_STATE_PARTIALLY_ON_DISK)
            != 0
        || now.placeholder_state
            & !(CF_PLACEHOLDER_STATE_PLACEHOLDER | 0x4 | CF_PLACEHOLDER_STATE_IN_SYNC)
            != 0
        || (require_in_sync && now.placeholder_state & CF_PLACEHOLDER_STATE_IN_SYNC == 0)
        || !windows_paths_equal(
            &final_path_for_handle(source.raw).map_err(|_| Error::ConfiguredRootChanged)?,
            expected_path,
        )
    {
        return Err(Error::ConfiguredRootChanged);
    }
    verify_completion_identity(source.owner.0, identity)
}

#[cfg(test)]
mod phase_type_tests {
    use super::*;
    #[test]
    fn only_owned_sdk_tasks_and_replies_can_travel() {
        fn send<T: Send>() {}
        send::<FileCreateTask>();
        send::<FileCreateReply>();
        trait AmbiguousIfSend<A> {
            fn check() {}
        }
        impl<T: ?Sized> AmbiguousIfSend<()> for T {}
        impl<T: ?Sized + Send> AmbiguousIfSend<u8> for T {}
        trait AmbiguousIfSync<A> {
            fn check() {}
        }
        impl<T: ?Sized> AmbiguousIfSync<()> for T {}
        impl<T: ?Sized + Sync> AmbiguousIfSync<u8> for T {}
        let _ = <OwnerAttempt as AmbiguousIfSend<_>>::check;
        let _ = <SourceOwner as AmbiguousIfSend<_>>::check;
        let _ = <ConfiguredRootConnection as AmbiguousIfSend<_>>::check;
        let _ = <ConfiguredRootConnection as AmbiguousIfSync<_>>::check;
    }
}
