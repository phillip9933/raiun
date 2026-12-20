//! Read-only virtual Directory for the once-boot original semantic decoders.
//!
//! All descriptors came from a complete authenticated core visit, but the
//! namespace is still UNBOUND until the outer typed accounting/import fold
//! proves completeness. This adapter never grants Live, quota, dispatch or
//! recovery authority, and every mutation/lock operation refuses. It does not
//! reinterpret a logical object ID as an NTFS file ID.
use super::*;
use crate::recovery_body_pack::{BodyExtentReader, BodyPack};
use crate::recovery_journal::{JournalContext, JournalHead, RecoveryJournal};
use crate::recovery_pack_entries::{
    EntryPath, EntryValue, StoredEntry, UnboundEntries, validate_inline_payload,
};
use crate::recovery_state::RecoveryStateRoot;
use raiun_control_windows::PinnedFileIdentity;
use std::io::SeekFrom;
use std::sync::{
    Mutex,
    atomic::{AtomicBool, Ordering},
};

/// Immutable view of ONE expected metadata head and bodies tail. The complete
/// rebuild must run under the original unique owner/quota exclusion. No path,
/// registration, account or healthy-history proof is minted by this view.
struct SharedView {
    journal: Arc<Mutex<RecoveryJournal>>,
    entries: Arc<UnboundEntries>,
    bodies: Arc<Mutex<BodyPack>>,
    state: Arc<RecoveryStateRoot>,
    context: JournalContext,
    head: JournalHead,
    bodies_identity: PinnedFileIdentity,
    bodies_length: u64,
    live_owner_nonce: [u8; 32],
    held: AtomicBool,
    /// Boot/import views hold the core on any read failure. A runtime refold
    /// view (strict = false) only fails its own projection: a refold miss
    /// (e.g. a not-yet-coherent capture) must not hold the Live store. It is
    /// read-only exactly like a strict view; mutations still hold.
    strict: bool,
}

impl SharedView {
    fn verify_binding(&self) -> Result<(), StoreError> {
        if self.held.load(Ordering::Acquire) {
            return Err(StoreError::IncompleteEvidence);
        }
        self.state.verify_path().map_err(io_error)?;
        if self.state.identity() != self.context.original_state() {
            return Err(StoreError::IncompleteEvidence);
        }
        // Never retain both mutexes, or a registry/account mutex, across IO.
        {
            let mut journal = self.journal.lock().map_err(|_| StoreError::Io)?;
            if journal.context() != self.context
                || journal.live_owner_nonce() != self.live_owner_nonce
            {
                return Err(StoreError::IncompleteEvidence);
            }
            journal.verify_owned_view(self.head)?;
        }
        {
            let mut bodies = self.bodies.lock().map_err(|_| StoreError::Io)?;
            if bodies.context() != self.context
                || bodies.live_owner_nonce() != self.live_owner_nonce
                || bodies.identity() != self.bodies_identity
                || bodies.checked_length()? != self.bodies_length
            {
                return Err(StoreError::IncompleteEvidence);
            }
        }
        self.state.verify_path().map_err(io_error)?;
        Ok(())
    }

    /// No-IO continuity for reads served ONLY from the immutable authenticated
    /// descriptor snapshot (`entries`): directory listings, child lookups and
    /// inline protected metadata. The complete native binding above runs when
    /// the view is built, around every bodies.pack read and on every explicit
    /// Directory/PinnedRead `verify` (the pass-closing proof), so a head or
    /// owner change during a pass still fails that pass.
    fn verify_memory_binding(&self) -> Result<(), StoreError> {
        if self.held.load(Ordering::Acquire) {
            return Err(StoreError::IncompleteEvidence);
        }
        let journal = self.journal.lock().map_err(|_| StoreError::Io)?;
        if journal.context() != self.context || journal.live_owner_nonce() != self.live_owner_nonce
        {
            return Err(StoreError::IncompleteEvidence);
        }
        journal.matches_owned_view(self.head)
    }

    fn hold(&self) {
        self.held.store(true, Ordering::Release);
        // This method only reduces core authority. The outer root owner still
        // records the original error and stops all dependent work. Failure to
        // acquire a poisoned mutex is itself terminal; never replace/reopen it.
        if let Ok(mut journal) = self.journal.lock() {
            journal.hold_for_witness_failure();
        }
    }

    /// Complete native binding before and after `read` (bodies.pack reads and
    /// pass-opening/closing verification).
    fn checked_native<T>(
        &self,
        read: impl FnOnce() -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.checked_with(true, read)
    }

    /// Descriptor-snapshot-only read: in-memory continuity before and after.
    fn checked<T>(&self, read: impl FnOnce() -> Result<T, StoreError>) -> Result<T, StoreError> {
        self.checked_with(false, read)
    }

    fn checked_with<T>(
        &self,
        native: bool,
        read: impl FnOnce() -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let bind = || {
            if native {
                self.verify_binding()
            } else {
                self.verify_memory_binding()
            }
        };
        let result = (|| {
            bind()?;
            let value = read()?;
            bind()?;
            Ok(value)
        })();
        if result.is_err() {
            if self.strict {
                self.hold();
            } else {
                self.held.store(true, Ordering::Release);
            }
        }
        result
    }

    fn refuse<T>(&self) -> Result<T, StoreError> {
        if self.strict {
            self.hold();
        } else {
            // Non-holding views fail only their own pass; the write was
            // still refused before any effect.
            self.held.store(true, Ordering::Release);
        }
        Err(StoreError::IncompleteEvidence)
    }

    fn entry(&self, path: &EntryPath) -> Result<&StoredEntry, StoreError> {
        self.entries
            .get(path)?
            .map(|(_, value)| value)
            .ok_or(StoreError::IncompleteEvidence)
    }

    fn require_directory(&self, path: &EntryPath) -> Result<(), StoreError> {
        if path == &EntryPath::root() || matches!(self.entry(path)?.value(), EntryValue::Directory)
        {
            Ok(())
        } else {
            Err(StoreError::CorruptEvidence)
        }
    }

    fn open_entry(&self, path: &EntryPath) -> Result<(Identity, ReaderKind), StoreError> {
        let entry = self.entry(path)?;
        let identity = Identity::Packed {
            store_id: self.head.store_id(),
            object_id: entry.object_id(),
        };
        let body = match entry.value() {
            // Retired extents are never readable (stage-1 format support).
            EntryValue::Blob {
                purpose: crate::recovery_pack_entries::BlobPurpose::Retired,
                ..
            } => return Err(StoreError::IncompleteEvidence),
            EntryValue::Blob { extent, .. } => {
                ReaderKind::Body(BodyPack::reader(Arc::clone(&self.bodies), extent.clone())?)
            }
            EntryValue::EmptyLock => ReaderKind::EmptyLock,
            EntryValue::InlineProtectedMetadata { sealed } => {
                validate_inline_payload(sealed)?;
                ReaderKind::Inline(InlineMetadataRead::from_descriptor(
                    Arc::clone(&self.entries),
                    path.clone(),
                    entry.object_id(),
                    sealed.len(),
                )?)
            }
            // Published stages are retained accounting objects, never readable
            // aliases or dispatchable originals. Directories are not files.
            EntryValue::Directory | EntryValue::PublishedStage { .. } => {
                return Err(StoreError::IncompleteEvidence);
            }
        };
        Ok((identity, body))
    }
}

pub(super) struct PackedDecoderDirectory {
    view: Arc<SharedView>,
    path: EntryPath,
}

impl PackedDecoderDirectory {
    /// Storage-only attachment for a COMPLETE original semantic rebuild.
    /// The outer typed fold supplies its authenticated expected body ID/tail;
    /// sampling current length or a caller Boolean cannot substitute for that
    /// proof. This constructor itself grants no completeness/Live authority.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn unbound_for_rebuild(
        entries: Arc<UnboundEntries>,
        journal: Arc<Mutex<RecoveryJournal>>,
        bodies: Arc<Mutex<BodyPack>>,
        state: Arc<RecoveryStateRoot>,
        context: JournalContext,
        head: JournalHead,
        expected_bodies_identity: PinnedFileIdentity,
        expected_bodies_length: u64,
    ) -> Result<Arc<Self>, StoreError> {
        Self::view(
            entries,
            journal,
            bodies,
            state,
            context,
            head,
            expected_bodies_identity,
            expected_bodies_length,
            true,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn view(
        entries: Arc<UnboundEntries>,
        journal: Arc<Mutex<RecoveryJournal>>,
        bodies: Arc<Mutex<BodyPack>>,
        state: Arc<RecoveryStateRoot>,
        context: JournalContext,
        head: JournalHead,
        expected_bodies_identity: PinnedFileIdentity,
        expected_bodies_length: u64,
        strict: bool,
    ) -> Result<Arc<Self>, StoreError> {
        if expected_bodies_identity.file_index == 0 || context.original_state() != state.identity()
        {
            return Err(StoreError::IncompleteEvidence);
        }
        // Sample the ACTUAL core lifetime; no caller scalar can substitute
        // for this ephemeral binding. Every later view operation rechecks it
        // against both owned resources as well as the exact stored bindings.
        let live_owner_nonce = journal
            .lock()
            .map_err(|_| StoreError::Io)?
            .live_owner_nonce();
        if live_owner_nonce == [0; 32] {
            return Err(StoreError::IncompleteEvidence);
        }
        let view = Arc::new(SharedView {
            journal,
            entries,
            bodies,
            state,
            context,
            head,
            bodies_identity: expected_bodies_identity,
            bodies_length: expected_bodies_length,
            live_owner_nonce,
            held: AtomicBool::new(false),
            strict,
        });
        // The original SnapshotStore decoders consume the CONTENTS of v2,
        // not the outer preserved-roster wrapper containing that directory.
        let path = EntryPath::root().child(V2_STORE_ROOT)?;
        view.checked_native(|| view.require_directory(&path))?;
        Ok(Arc::new(Self { view, path }))
    }
}

/// Once-boot metadata reconstruction only. The enclosing owner supplies the
/// complete typed accounting/import proof and these exact stored bindings;
/// neither this function nor its returned index activates a mount or grants
/// current authentication, capacity, dispatch or native completion authority.
/// ProviderScope is supplied from the CURRENT admitted profile context, never
/// fabricated from an old stored catalog or a guessed auth generation.
/// Call only AFTER releasing the core-visit/BodyPack mutex guards; this view
/// obtains and releases those locks itself around bounded local operations.
#[allow(clippy::too_many_arguments)]
pub(crate) fn decode_complete_unbound(
    entries: Arc<UnboundEntries>,
    journal: Arc<Mutex<RecoveryJournal>>,
    bodies: Arc<Mutex<BodyPack>>,
    state: Arc<RecoveryStateRoot>,
    context: JournalContext,
    head: JournalHead,
    expected_bodies_identity: PinnedFileIdentity,
    expected_bodies_length: u64,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    provider: &crate::ProviderScope,
    physical: crate::ConfiguredRootIdentity,
    budget: &mut DiscoveryBudget,
) -> Result<super::recovery_history_index::DecodedHistoryIndex, StoreError> {
    // Runtime (Live) decode through a NON-holding view: an ordinary per-create
    // refusal (unknown/pending format, FSM refusal, budget/ScanLimit) fails only
    // this decode. The owner verifies its core/body binding before and after
    // and holds only when THAT fails. No partial index is ever returned.
    let directory = PackedDecoderDirectory::view(
        entries,
        journal,
        bodies,
        state,
        context,
        head,
        expected_bodies_identity,
        expected_bodies_length,
        false,
    )?;
    let root = Arc::clone(&directory) as Arc<dyn Directory>;
    let result = super::recovery_history_index::DecodedHistoryIndex::decode_complete_locked(
        root, protector, policy, provider, physical, budget,
    )
    // Pass-closing complete native binding for the descriptor-only reads.
    .and_then(|index| directory.verify().map(|()| index));
    if result.is_err() {
        directory.view.held.store(true, Ordering::Release);
    }
    result
}

/// Once-only all-imported-scope metadata integrity at one exact read view.
/// No Clone/Deserialize/scalar constructor or Live conversion is available.
/// It says all old FSM/join metadata was authenticated, NOT that pending work
/// is clean, current credentials exist, upload succeeded or native ACK occurred.
pub(crate) struct DecodedMigrationIntegrity {
    record_counts: (usize, usize),
    sqlite_snapshots: Vec<super::recovery_history_index::SqliteImportedSnapshot>,
    context: JournalContext,
    head: JournalHead,
    body_identity: PinnedFileIdentity,
    body_tail: u64,
    live_owner_nonce: [u8; 32],
}
impl DecodedMigrationIntegrity {
    pub(crate) fn record_counts(&self) -> (usize, usize) {
        self.record_counts
    }
    pub(crate) fn take_sqlite_snapshots(
        &mut self,
    ) -> Vec<super::recovery_history_index::SqliteImportedSnapshot> {
        std::mem::take(&mut self.sqlite_snapshots)
    }
    pub(crate) fn consume_for(
        self,
        context: JournalContext,
        head: JournalHead,
        body_identity: PinnedFileIdentity,
        body_tail: u64,
        live_owner_nonce: [u8; 32],
    ) -> Result<(), StoreError> {
        if self.context != context
            || self.head != head
            || self.body_identity != body_identity
            || self.body_tail != body_tail
            || self.live_owner_nonce != live_owner_nonce
        {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(())
    }
}

/// Global migration integrity BEFORE ImportVerified, without opening/restoring
/// credentials or fabricating a current ProviderScope from old sealed scopes.
/// Outer complete typed accounting/source-roster/cutover proofs remain required.
#[allow(clippy::too_many_arguments)]
pub(crate) fn verify_import_integrity_unbound(
    entries: Arc<UnboundEntries>,
    journal: Arc<Mutex<RecoveryJournal>>,
    bodies: Arc<Mutex<BodyPack>>,
    state: Arc<RecoveryStateRoot>,
    context: JournalContext,
    head: JournalHead,
    expected_bodies_identity: PinnedFileIdentity,
    expected_bodies_length: u64,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    budget: &mut DiscoveryBudget,
) -> Result<DecodedMigrationIntegrity, StoreError> {
    // Same storage-only view, exact context/native IDs/tails/head and fresh
    // native checks as the per-current-profile decoder. Release all caller
    // journal/body mutex guards BEFORE entering this function.
    let directory = PackedDecoderDirectory::unbound_for_rebuild(
        entries,
        journal,
        bodies,
        state,
        context,
        head,
        expected_bodies_identity,
        expected_bodies_length,
    )?;
    let root = Arc::clone(&directory) as Arc<dyn Directory>;
    let result = (|| {
        let complete = super::recovery_history_index::verify_imported_metadata_locked(
            root, protector, policy, budget,
        )?;
        directory.verify()?;
        Ok(DecodedMigrationIntegrity {
            record_counts: complete.record_counts(),
            sqlite_snapshots: Vec::new(),
            context: directory.view.context,
            head: directory.view.head,
            body_identity: directory.view.bodies_identity,
            body_tail: directory.view.bodies_length,
            live_owner_nonce: directory.view.live_owner_nonce,
        })
    })();
    if result.is_err() {
        directory.view.hold();
    }
    result
}

/// Reopen of an already import-sealed Live pack: the SAME all-scope original
/// decoder pass through a NON-holding view. A refusal fails only this pass
/// (the caller records it); it never holds the shared core, so a history
/// interrupted mid-protocol by a kill cannot brick the store. No Live,
/// dispatch or clean-history authority comes from either outcome.
#[allow(clippy::too_many_arguments)]
pub(crate) fn verify_import_integrity_reopen(
    entries: Arc<UnboundEntries>,
    journal: Arc<Mutex<RecoveryJournal>>,
    bodies: Arc<Mutex<BodyPack>>,
    state: Arc<RecoveryStateRoot>,
    context: JournalContext,
    head: JournalHead,
    expected_bodies_identity: PinnedFileIdentity,
    expected_bodies_length: u64,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    budget: &mut DiscoveryBudget,
    sqlite: bool,
) -> Result<DecodedMigrationIntegrity, StoreError> {
    let directory = PackedDecoderDirectory::view(
        entries,
        journal,
        bodies,
        state,
        context,
        head,
        expected_bodies_identity,
        expected_bodies_length,
        false,
    )?;
    let root = Arc::clone(&directory) as Arc<dyn Directory>;
    let result = (|| {
        let complete = if sqlite {
            super::recovery_history_index::verify_sqlite_import_metadata_locked(
                root, protector, policy, budget,
            )?
        } else {
            super::recovery_history_index::verify_imported_metadata_locked(
                root, protector, policy, budget,
            )?
        };
        directory.verify()?;
        Ok(DecodedMigrationIntegrity {
            record_counts: complete.record_counts(),
            sqlite_snapshots: complete.into_sqlite_snapshots(),
            context: directory.view.context,
            head: directory.view.head,
            body_identity: directory.view.bodies_identity,
            body_tail: directory.view.bodies_length,
            live_owner_nonce: directory.view.live_owner_nonce,
        })
    })();
    if result.is_err() {
        directory.view.held.store(true, Ordering::Release);
    }
    result
}

impl Directory for PackedDecoderDirectory {
    fn verify(&self) -> Result<(), StoreError> {
        self.view
            .checked_native(|| self.view.require_directory(&self.path))
    }

    fn external_recovery_usage(&self, _policy: StorePolicy) -> Result<(u64, usize), StoreError> {
        // These descriptor lengths are not full physical accounting, original
        // loose preservation bytes, uncommitted tails or escrow liabilities.
        self.view.refuse()
    }

    fn entries(&self, limit: usize) -> Result<Vec<String>, StoreError> {
        self.view.checked(|| {
            self.view.require_directory(&self.path)?;
            self.view.entries.children(&self.path, limit)
        })
    }

    /// Keyed lookup of ONE record's names (exact `id.` prefix range) in the
    /// authenticated in-memory snapshot. Without it every per-row decoder
    /// call fell back to listing (and charging) the WHOLE scope directory,
    /// making a refold O(changed rows x scope entries).
    fn selected_record_entries(
        &self,
        record_id: &str,
        limit: usize,
    ) -> Result<Option<Vec<String>>, StoreError> {
        self.view.checked(|| {
            self.view.require_directory(&self.path)?;
            self.view
                .entries
                .selected_record_entries(&self.path, record_id, limit)
                .map(Some)
        })
    }

    fn child(&self, name: &str, create: bool) -> Result<Arc<dyn Directory>, StoreError> {
        if create {
            return self.view.refuse();
        }
        self.view.checked(|| {
            self.view.require_directory(&self.path)?;
            let path = self.path.child(name)?;
            self.view.require_directory(&path)?;
            Ok(Arc::new(Self {
                view: Arc::clone(&self.view),
                path,
            }) as Arc<dyn Directory>)
        })
    }

    fn create(&self, _name: &str) -> Result<(Box<dyn StageWrite>, Identity), StoreError> {
        self.view.refuse()
    }

    fn persist_metadata_atomic(&self, _name: &str, _sealed: &[u8]) -> Result<bool, StoreError> {
        self.view.refuse()
    }

    fn open(&self, name: &str) -> Result<Box<dyn PinnedRead>, StoreError> {
        self.view.checked(|| {
            self.view.require_directory(&self.path)?;
            let path = self.path.child(name)?;
            let (identity, body) = self.view.open_entry(&path)?;
            Ok(Box::new(PackedDecoderRead {
                view: Arc::clone(&self.view),
                identity,
                body,
            }) as Box<dyn PinnedRead>)
        })
    }

    fn metadata_sizes(&self, names: &[String]) -> Result<Vec<u64>, StoreError> {
        // Observe descriptors/native bindings only. Never read protected body
        // bytes for physical accounting or a metadata-size-only scan.
        self.view.checked(|| {
            self.view.require_directory(&self.path)?;
            names
                .iter()
                .map(|name| {
                    let path = self.path.child(name)?;
                    let (_, reader) = self.view.open_entry(&path)?;
                    reader.checked_len()
                })
                .collect()
        })
    }

    fn publish(
        &self,
        _stage: &str,
        _final_name: &str,
        _identity: Identity,
    ) -> Result<(), StoreError> {
        self.view.refuse()
    }
}

enum ReaderKind {
    Body(BodyExtentReader),
    Inline(InlineMetadataRead),
    EmptyLock,
}
impl ReaderKind {
    /// bodies.pack reads keep the complete native binding around each call.
    fn is_native(&self) -> bool {
        matches!(self, Self::Body(_))
    }
    fn verify(&self) -> Result<(), StoreError> {
        match self {
            Self::Body(reader) => reader.verify(),
            Self::Inline(reader) => reader.verify(),
            Self::EmptyLock => Ok(()),
        }
    }
    fn checked_len(&self) -> Result<u64, StoreError> {
        self.verify()?;
        Ok(match self {
            Self::Body(reader) => reader.extent().length(),
            Self::Inline(reader) => reader.length as u64,
            Self::EmptyLock => 0,
        })
    }
}

/// ORIGINAL sealed ciphertext only. Descriptor bytes were authenticated by
/// the completed Core visit and remain bound to this fixed-head, nonce/native
/// exclusive boot view. The outer PackedDecoderRead checks that native view
/// before/after every operation; original metadata decoders still debit and
/// freshly DPAPI-open the returned bytes under their original AAD.
///
/// Clone ciphertext LAZILY on first Read, after the original read_metadata
/// length/debit step. open/len/seek/metadata_sizes allocate no ciphertext copy.
/// The bounded clone is Zeroizing, has no Write/Clone/OS-lock interface, and
/// never serves as a runtime/SDK body reader across unrelated head advances.
struct InlineMetadataRead {
    source: Arc<UnboundEntries>,
    path: EntryPath,
    object_id: [u8; 32],
    length: usize,
    position: usize,
    ciphertext: Option<Zeroizing<Vec<u8>>>,
}
impl InlineMetadataRead {
    fn from_descriptor(
        source: Arc<UnboundEntries>,
        path: EntryPath,
        object_id: [u8; 32],
        length: usize,
    ) -> Result<Self, StoreError> {
        if object_id == [0; 32] || length == 0 || length > MAX_SNAPSHOT_MANIFEST_BYTES {
            return Err(StoreError::CorruptEvidence);
        }
        let reader = Self {
            source,
            path,
            object_id,
            length,
            position: 0,
            ciphertext: None,
        };
        reader.verify()?;
        Ok(reader)
    }
    fn descriptor_bytes(&self) -> Result<&[u8], StoreError> {
        let (_, entry) = self
            .source
            .get(&self.path)?
            .ok_or(StoreError::IncompleteEvidence)?;
        if entry.object_id() != self.object_id {
            return Err(StoreError::CorruptEvidence);
        }
        let EntryValue::InlineProtectedMetadata { sealed } = entry.value() else {
            return Err(StoreError::CorruptEvidence);
        };
        validate_inline_payload(sealed)?;
        if sealed.len() != self.length {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(sealed)
    }
    fn verify(&self) -> Result<(), StoreError> {
        self.descriptor_bytes()?;
        if self.position > self.length
            || self
                .ciphertext
                .as_ref()
                .is_some_and(|bytes| bytes.len() != self.length)
        {
            return Err(StoreError::CorruptEvidence);
        }
        Ok(())
    }
    fn read(&mut self, output: &mut [u8]) -> Result<usize, StoreError> {
        self.verify()?;
        let count = self
            .length
            .checked_sub(self.position)
            .ok_or(StoreError::CorruptEvidence)?
            .min(output.len());
        if count == 0 {
            return Ok(0);
        }
        if self.ciphertext.is_none() {
            self.ciphertext = Some(Zeroizing::new(self.descriptor_bytes()?.to_vec()));
        }
        let bytes = self
            .ciphertext
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        let end = self
            .position
            .checked_add(count)
            .ok_or(StoreError::CorruptEvidence)?;
        output[..count].copy_from_slice(&bytes[self.position..end]);
        self.position = end;
        Ok(count)
    }
    fn seek(&mut self, from: SeekFrom) -> Result<u64, StoreError> {
        self.verify()?;
        let position = match from {
            SeekFrom::Start(value) => i128::from(value),
            SeekFrom::End(delta) => self.length as i128 + i128::from(delta),
            SeekFrom::Current(delta) => self.position as i128 + i128::from(delta),
        };
        if position < 0 || position > self.length as i128 {
            return Err(StoreError::Invalid);
        }
        self.position = usize::try_from(position).map_err(|_| StoreError::Invalid)?;
        Ok(self.position as u64)
    }
}

struct PackedDecoderRead {
    view: Arc<SharedView>,
    identity: Identity,
    body: ReaderKind,
}
impl PinnedRead for PackedDecoderRead {
    fn identity(&self) -> Identity {
        self.identity
    }
    fn len(&self) -> Result<u64, StoreError> {
        self.view
            .checked_with(self.body.is_native(), || self.body.checked_len())
    }
    fn verify(&self) -> Result<(), StoreError> {
        self.view
            .checked_with(self.body.is_native(), || self.body.verify())
    }
    fn lock_exclusive(&mut self) -> Result<(), StoreError> {
        self.view.refuse()
    }
}
impl Read for PackedDecoderRead {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        let view = Arc::clone(&self.view);
        let native = self.body.is_native();
        view.checked_with(native, || match &mut self.body {
            ReaderKind::Body(reader) => reader.read(output).map_err(io_error),
            ReaderKind::Inline(reader) => reader.read(output),
            ReaderKind::EmptyLock => Ok(0),
        })
        .map_err(io::Error::other)
    }
}
impl Seek for PackedDecoderRead {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        let view = Arc::clone(&self.view);
        let native = self.body.is_native();
        view.checked_with(native, || match &mut self.body {
            ReaderKind::Body(reader) => reader.seek(from).map_err(io_error),
            ReaderKind::Inline(reader) => reader.seek(from),
            ReaderKind::EmptyLock => {
                let position = match from {
                    SeekFrom::Start(v) => i128::from(v),
                    SeekFrom::End(v) | SeekFrom::Current(v) => i128::from(v),
                };
                if position == 0 {
                    Ok(0)
                } else {
                    Err(StoreError::Invalid)
                }
            }
        })
        .map_err(io::Error::other)
    }
}

/// Runtime refold of ONE bound history to the owner's CURRENT head, through a
/// non-holding read view (call under the owner lock, with no journal/body
/// guard held). Uses the original apply_duplicate_refolds (all changes) and
/// apply_refolds (changes whose scope selects this provider/root). Any error
/// leaves the index invalidated; the caller discards and re-decodes it.
#[allow(clippy::too_many_arguments)]
pub(crate) fn refold_complete_unbound(
    index: &mut super::recovery_history_index::DecodedHistoryIndex,
    entries: Arc<UnboundEntries>,
    journal: Arc<Mutex<RecoveryJournal>>,
    bodies: Arc<Mutex<BodyPack>>,
    state: Arc<RecoveryStateRoot>,
    context: JournalContext,
    head: JournalHead,
    expected_bodies_identity: PinnedFileIdentity,
    expected_bodies_length: u64,
    protector: Arc<dyn EditRecordProtector>,
    policy: StorePolicy,
    provider: &crate::ProviderScope,
    physical: crate::ConfiguredRootIdentity,
    changes: &[(EntryPath, EditJournalScope)],
    budget: &mut DiscoveryBudget,
) -> Result<(), StoreError> {
    use super::recovery_history_index::RefoldChange;
    let directory = PackedDecoderDirectory::view(
        entries,
        journal,
        bodies,
        state,
        context,
        head,
        expected_bodies_identity,
        expected_bodies_length,
        false,
    )?;
    let path = EntryPath::root().child(V2_STORE_ROOT)?;
    directory
        .view
        .checked(|| directory.view.require_directory(&path))?;
    let directory = Arc::new(PackedDecoderDirectory {
        view: Arc::clone(&directory.view),
        path,
    });
    let root = Arc::clone(&directory) as Arc<dyn Directory>;
    let all = changes
        .iter()
        .map(|(path, scope)| RefoldChange::changed(path, scope))
        .collect::<Vec<_>>();
    index.apply_duplicate_refolds(
        Arc::clone(&root),
        Arc::clone(&protector),
        policy,
        &all,
        budget,
    )?;
    let selected = changes
        .iter()
        .filter(|(_, scope)| {
            scope.profile_id == provider.profile_id()
                && scope.account_subject == provider.account_id()
                && scope.server_origin == provider.server_origin()
                && scope.root_volume_serial == physical.volume_serial
                && scope.root_file_index == physical.file_index
        })
        .map(|(path, scope)| RefoldChange::changed(path, scope))
        .collect::<Vec<_>>();
    if !selected.is_empty() {
        index.apply_refolds(
            root, protector, policy, provider, physical, &selected, budget,
        )?;
    }
    directory.verify()
}
