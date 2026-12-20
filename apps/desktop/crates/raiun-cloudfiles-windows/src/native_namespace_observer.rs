//! Owner-thread connected-root bridge to a worker-owned hint transport. This
//! module issues no cloud mutation, inventory adoption, conversion or clean ACK.
use super::*;
use raiun_control_windows::directory_notifications::{
    DirectoryObserverPump, NotificationBatch, ObserverPoll, RescanReason,
};
use std::os::windows::io::BorrowedHandle;
use std::sync::{OnceLock, Weak};
use std::time::Duration;

const MAX_WAIT: Duration = Duration::from_millis(250);
static NEXT_INSTANCE: AtomicU64 = AtomicU64::new(1);

fn next_instance(counter: &AtomicU64) -> Result<u64, Error> {
    let mut current = counter.load(Ordering::Acquire);
    loop {
        let next = current
            .checked_add(1)
            .ok_or(Error::ConnectionStateInvalid)?;
        match counter.compare_exchange(current, next, Ordering::AcqRel, Ordering::Acquire) {
            Ok(instance) => return Ok(instance),
            Err(observed) => current = observed,
        }
    }
}

#[derive(Clone)]
pub(super) struct NamespaceObserverBinding {
    backend: Weak<crate::OpenCloudPlaceholderBackend>,
    composite: crate::OpaqueIdentity,
    terminal: Arc<OnceLock<RescanReason>>,
}
impl NamespaceObserverBinding {
    pub(super) fn new(
        backend: &Arc<crate::OpenCloudPlaceholderBackend>,
        composite: crate::OpaqueIdentity,
    ) -> Self {
        Self {
            backend: Arc::downgrade(backend),
            composite,
            terminal: Arc::new(OnceLock::new()),
        }
    }
}
pub(super) struct NamespaceObserver {
    observer: DirectoryObserverPump,
    instance: u64,
}
impl OwnedConfiguredRoot {
    fn prepare_directory_observer(
        &self,
        binding: &NamespaceObserverBinding,
    ) -> Result<DirectoryObserverPump, Error> {
        self.verify_identity(true)?;
        self.verify_registered()?;
        let expected = raiun_control_windows::PinnedFileIdentity {
            volume_serial: self.identity.volume_serial,
            file_index: self.identity.file_index,
        };
        // SAFETY: root_handle is the final live owned RootInspectionLease
        // handle. Only an owned duplicate crosses to the worker; its same-object
        // factory uses a kernel locator and verifies the separate OVERLAPPED
        // handle's physical identity/type/tag before arming, without closing
        // the borrowed original or sharing a native observer across threads.
        // The complete no-follow root/ancestor lease stays in the connection.
        let borrowed = unsafe { BorrowedHandle::borrow_raw(self.root_handle()?) };
        let current_backend = binding.backend.clone();
        let terminal_backend = binding.backend.clone();
        let terminal = Arc::clone(&binding.terminal);
        let observer = DirectoryObserverPump::from_borrowed_directory(
            borrowed,
            expected,
            Arc::new(move || {
                current_backend
                    .upgrade()
                    .is_some_and(|backend| backend.namespace_notification_transport_is_live())
            }),
            Arc::new(move |reason| {
                // The fixed reason belongs to this original connection and
                // survives observer drain. Latch before one-way revocation so
                // the owner can report actual loss before a generic save error.
                let _ = terminal.set(reason);
                if let Some(backend) = terminal_backend.upgrade() {
                    backend.begin_revocation();
                }
            }),
        )
        .map_err(|error| io_error("prepare connected directory observer", error))?;
        self.verify_identity(true)?;
        self.verify_registered()?;
        if observer.root_identity() != expected {
            return Err(Error::ConfiguredRootChanged);
        }
        // The worker cannot construct/arm its observer until arm is called
        // after the connection publishes the complete supervisor owner.
        Ok(observer)
    }
}
impl ConfiguredRootConnection {
    fn namespace_observation_context(
        &self,
    ) -> Result<(crate::ConfiguredRootIdentity, crate::ProviderScope), Error> {
        if !self.connected
            || self.namespace_observation_closed
            || self.state.readiness.load(Ordering::Acquire) != CALLBACK_READY
        {
            return Err(Error::ConnectionStateInvalid);
        }
        let backend = self
            .namespace_binding
            .backend
            .upgrade()
            .ok_or(Error::ProviderUnavailable)?;
        if !backend.owns_composite_root_identity(self.namespace_binding.composite) {
            return Err(Error::ProviderUnavailable);
        }
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        root.verify_identity(true)?;
        root.verify_registered()?;
        let identity = crate::ConfiguredRootIdentity {
            volume_serial: root.identity.volume_serial,
            file_index: root.identity.file_index,
        };
        let recovery = self
            .state
            .recovery
            .as_ref()
            .ok_or(Error::EditRecoveryUnavailable)?;
        if recovery.root_identity() != identity
            || recovery.provider_scope() != backend.scope()
            || !backend.owns_composite_root_identity(self.namespace_binding.composite)
        {
            return Err(Error::ProviderUnavailable);
        }
        Ok((identity, backend.scope().clone()))
    }
    fn observation(
        &self,
        context: (crate::ConfiguredRootIdentity, crate::ProviderScope),
        poll: ObserverPoll,
    ) -> Result<crate::NamespaceObservation, Error> {
        let instance = self
            .namespace_observer
            .as_ref()
            .ok_or(Error::ConnectionStateInvalid)?
            .instance;
        Ok(crate::NamespaceObservation {
            root: context.0,
            provider_scope: context.1,
            instance,
            poll,
        })
    }
    pub(crate) fn attach_namespace_observer(
        &mut self,
    ) -> Result<crate::NamespaceObservation, Error> {
        if self.namespace_observer.is_some() {
            return Err(Error::ConnectionStateInvalid);
        }
        let context = self.namespace_observation_context()?;
        let observer = self
            .root
            .as_ref()
            .ok_or(Error::ConfiguredRootChanged)?
            .prepare_directory_observer(&self.namespace_binding)?;
        let instance = next_instance(&NEXT_INSTANCE)?;
        self.namespace_observation_context()?;
        // Publish ownership BEFORE arming so every subsequent error retains
        // all kernel storage; no local pending observer is accidentally dropped.
        self.namespace_observer = Some(NamespaceObserver { observer, instance });
        let poll = self
            .namespace_observer
            .as_mut()
            .ok_or(Error::ConnectionStateInvalid)?
            .observer
            .arm();
        if let Err(error) = self.namespace_observation_context() {
            let _ = self.stop_namespace_observer(Duration::ZERO);
            return Err(error);
        }
        if !matches!(poll, ObserverPoll::Pending) {
            let _ = self.stop_namespace_observer(Duration::ZERO);
            return Err(Error::ConnectionStateInvalid);
        }
        self.observation(context, poll)
    }
    pub(crate) fn poll_namespace_observer(
        &mut self,
        wait: Duration,
    ) -> Result<crate::NamespaceObservation, Error> {
        let context = match self.namespace_observation_context() {
            Ok(context) => context,
            Err(error) => {
                // Physical stop is deliberately unconditional on authorization.
                // Do not rearm or expose late hints from this retired binding.
                let _ = self.stop_namespace_observer(Duration::ZERO);
                return Err(error);
            }
        };
        let (instance, poll) = {
            let owner = self
                .namespace_observer
                .as_mut()
                .ok_or(Error::ConnectionStateInvalid)?;
            (owner.instance, owner.observer.poll(wait.min(MAX_WAIT)))
        };
        if let Err(error) = self.namespace_observation_context() {
            let _ = self.stop_namespace_observer(Duration::ZERO);
            return Err(error);
        }
        // Recheck the full backend/token/root binding before exposing a batch.
        // The transport independently checks its original backend and physical
        // handle before rearming; it never grants dispatch authority.
        let poll = match poll {
            ObserverPoll::Idle => self
                .namespace_observer
                .as_mut()
                .ok_or(Error::ConnectionStateInvalid)?
                .observer
                .arm(),
            ObserverPoll::Batch(NotificationBatch::Hints(hints)) => {
                match self
                    .namespace_observer
                    .as_mut()
                    .ok_or(Error::ConnectionStateInvalid)?
                    .observer
                    .arm()
                {
                    ObserverPoll::Pending => ObserverPoll::Batch(NotificationBatch::Hints(hints)),
                    _ => ObserverPoll::Batch(NotificationBatch::RescanRequired(
                        RescanReason::RootChanged,
                    )),
                }
            }
            other => other,
        };
        if let Err(error) = self.namespace_observation_context() {
            let _ = self.stop_namespace_observer(Duration::ZERO);
            return Err(error);
        }
        if matches!(
            poll,
            ObserverPoll::Stopped | ObserverPoll::Batch(NotificationBatch::RescanRequired(_))
        ) {
            // Unknown continuity ends this instance. A failed wait/cancel can
            // still have pending I/O; stop retains the same owner in that case.
            let _ = self.stop_namespace_observer(Duration::ZERO);
            return Ok(crate::NamespaceObservation {
                root: context.0,
                provider_scope: context.1,
                instance,
                poll,
            });
        }
        self.observation(context, poll)
    }
    pub(super) fn namespace_observer_drain_pending(&self) -> bool {
        self.namespace_observer
            .as_ref()
            .is_some_and(|owner| owner.observer.has_pending_io())
    }
    pub(crate) fn namespace_observer_terminal_reason(&self) -> Option<RescanReason> {
        self.namespace_binding.terminal.get().copied()
    }
    pub(crate) fn stop_namespace_observer(&mut self, wait: Duration) -> Result<(), Error> {
        self.namespace_observation_closed = true;
        let Some(owner) = self.namespace_observer.as_mut() else {
            return Ok(());
        };
        let _ = owner.observer.cancel_and_drain(wait.min(MAX_WAIT));
        if owner.observer.has_pending_io() {
            return Err(Error::NamespaceObserverDrainPending);
        }
        // Actual terminal completion, not CancelIoEx success/NOT_FOUND. Drop
        // is now nonblocking and the independent root lease remains owned.
        self.namespace_observer.take();
        Ok(())
    }
}

impl ConfiguredRootConnection {
    pub(crate) fn observe_namespace_entry(
        &self,
        components: &[&str],
    ) -> Result<crate::NamespaceEntryObservation, Error> {
        if !crate::namespace_entry_observation::observation_namespace(components)
            || components.iter().any(|part| !valid_component(part))
            || components.iter().map(|part| part.len() + 1).sum::<usize>() > 32_768
        {
            return Err(Error::InvalidConfiguredRoot);
        }
        let context = self.namespace_observation_context()?;
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        let mut path = root.path.clone();
        let mut ancestors = Vec::with_capacity(components.len() - 1);
        for component in &components[..components.len() - 1] {
            path.push(component);
            let handle = open_root(
                &path,
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
            )?;
            let snapshot = root_snapshot(handle.0)?;
            if snapshot.identity.volume_serial != root.identity.volume_serial
                || snapshot.identity.file_index == 0
                || snapshot.file_attributes & FILE_ATTRIBUTE_DIRECTORY == 0
                || !valid_callback_directory_snapshot(snapshot)
                || !windows_paths_equal(
                    &final_path_for_handle(handle.0).map_err(|_| Error::ConfiguredRootChanged)?,
                    &path,
                )
            {
                return Err(Error::ConfiguredRootChanged);
            }
            ancestors.push((handle, snapshot));
        }
        path.push(components.last().ok_or(Error::InvalidConfiguredRoot)?);
        let wide = wide_path(&path)?;
        // SAFETY: validated bounded path under this live registered root. Each
        // no-follow ancestor remains pinned without DELETE sharing. Metadata-only
        // BACKUP_SEMANTICS permits directories; OPEN_REPARSE_POINT never follows
        // the leaf. No data/WRITE/DELETE access or external handle is provided.
        let raw = unsafe {
            CreateFileW(
                wide.as_ptr(),
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if raw.is_null() || raw == INVALID_HANDLE_VALUE {
            return Err(win32_io_error("observe connected namespace entry metadata"));
        }
        let leaf = RawOwnedHandle(raw);
        let snapshot = root_snapshot(leaf.0)?;
        if snapshot.identity.volume_serial != root.identity.volume_serial
            || snapshot.identity.file_index == 0
            || !windows_paths_equal(
                &final_path_for_handle(leaf.0).map_err(|_| Error::ConfiguredRootChanged)?,
                &path,
            )
        {
            return Err(Error::ConfiguredRootChanged);
        }
        let kind = crate::namespace_entry_observation::classify(
            snapshot.file_attributes,
            snapshot.reparse_tag,
            snapshot.placeholder_state,
            cleanup_cloud_reparse_tag(snapshot.reparse_tag),
        )
        .ok_or(Error::ConfiguredRootChanged)?;
        // Concurrent metadata changes remain unknown. No prior observation or
        // path can substitute for this exact live handle/root check.
        let mut metadata = ancestors
            .iter()
            .map(|(handle, before)| (handle, *before))
            .collect::<Vec<_>>();
        metadata.push((&leaf, snapshot));
        for (handle, before) in metadata {
            let after = root_snapshot(handle.0)?;
            if after.identity != before.identity
                || after.file_attributes != before.file_attributes
                || after.reparse_tag != before.reparse_tag
                || after.placeholder_state != before.placeholder_state
            {
                return Err(Error::ConfiguredRootChanged);
            }
        }
        if self.namespace_observation_context()? != context {
            return Err(Error::ProviderUnavailable);
        }
        Ok(crate::NamespaceEntryObservation {
            local_file: LocalFileIdentity {
                volume_serial: snapshot.identity.volume_serial,
                file_index: snapshot.identity.file_index,
            },
            kind,
            attributes: snapshot.file_attributes,
            reparse_tag: snapshot.reparse_tag,
            placeholder_state: snapshot.placeholder_state,
            byte_len: snapshot.file_size,
        })
    }

    pub(crate) fn observe_namespace_file(
        &self,
        components: &[&str],
    ) -> Result<crate::NamespaceFileObservation, Error> {
        if components.len() < 2
            || components.len() > 256
            || components.first().copied() != Some("Personal")
            || components.iter().any(|part| !valid_component(part))
            || components.iter().map(|part| part.len() + 1).sum::<usize>() > 32_768
        {
            return Err(Error::InvalidConfiguredRoot);
        }
        let context = self.namespace_observation_context()?;
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        let mut path = root.path.clone();
        let mut ancestors = Vec::with_capacity(components.len() - 1);
        for component in &components[..components.len() - 1] {
            path.push(component);
            let handle = open_root(
                &path,
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
            )?;
            let snapshot = root_snapshot(handle.0)?;
            if snapshot.identity.volume_serial != root.identity.volume_serial
                || !valid_callback_directory_snapshot(snapshot)
                || !windows_paths_equal(
                    &final_path_for_handle(handle.0).map_err(|_| Error::ConfiguredRootChanged)?,
                    &path,
                )
            {
                return Err(Error::ConfiguredRootChanged);
            }
            // No FILE_SHARE_DELETE: retain every no-follow directory handle
            // until the final file and live root have both been rechecked.
            ancestors.push(handle);
        }
        path.push(components.last().ok_or(Error::InvalidConfiguredRoot)?);
        let wide = wide_path(&path)?;
        // SAFETY: bounded validated components under the live registered root;
        // all ancestors remain pinned and disallow replacement. Open only the
        // entry itself for metadata, never its reparse target or file data.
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
            return Err(win32_io_error("observe connected namespace file metadata"));
        }
        let file = RawOwnedHandle(raw);
        let snapshot = root_snapshot(file.0)?;
        if snapshot.identity.volume_serial != root.identity.volume_serial
            || snapshot.identity.file_index == 0
            || snapshot.file_attributes & FILE_ATTRIBUTE_DIRECTORY != 0
            || snapshot.file_attributes & FILE_ATTRIBUTE_REPARSE_POINT == 0
            || !cleanup_cloud_reparse_tag(snapshot.reparse_tag)
            || snapshot.placeholder_state & CF_PLACEHOLDER_STATE_PLACEHOLDER == 0
            || snapshot.placeholder_state & CF_PLACEHOLDER_STATE_SYNC_ROOT != 0
            || snapshot.placeholder_state & !0x3f != 0
            || !windows_paths_equal(
                &final_path_for_handle(file.0).map_err(|_| Error::ConfiguredRootChanged)?,
                &path,
            )
        {
            return Err(Error::ConfiguredRootChanged);
        }
        // This is a value-only observation. A subsequent rename attempt must
        // acquire its own pins and revalidate content, identity and currentness.
        if self.namespace_observation_context()? != context {
            return Err(Error::ProviderUnavailable);
        }
        Ok(crate::NamespaceFileObservation {
            local_file: LocalFileIdentity {
                volume_serial: snapshot.identity.volume_serial,
                file_index: snapshot.identity.file_index,
            },
            attributes: snapshot.file_attributes,
            reparse_tag: snapshot.reparse_tag,
            placeholder_state: snapshot.placeholder_state,
            byte_len: snapshot.file_size,
        })
    }

    /// Fixed synthetic-file metadata only, not a caller-selected path or
    /// publication/capture capability. Compiled solely with diagnostic feature.
    #[cfg(feature = "synthetic-agent-integration")]
    pub(crate) fn namespace_observer_fixture_file(
        &self,
    ) -> Result<(LocalFileIdentity, u32, u32, u64), Error> {
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        root.verify_identity(true)?;
        root.verify_registered()?;
        let path = root
            .path
            .join("Personal")
            .join("namespace-observer-owned.bin");
        let wide = wide_path(&path)?;
        // SAFETY: bounded fixed synthetic child, no-follow metadata-only open,
        // with exact connected-root registration checked around the operation.
        // No read, write, delete or native completion authority is returned.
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
            return Err(win32_io_error("inspect connected observer synthetic file"));
        }
        let handle = RawOwnedHandle(raw);
        let snapshot = root_snapshot(handle.0)?;
        root.verify_identity(true)?;
        root.verify_registered()?;
        Ok((
            LocalFileIdentity {
                volume_serial: snapshot.identity.volume_serial,
                file_index: snapshot.identity.file_index,
            },
            snapshot.file_attributes,
            snapshot.placeholder_state,
            snapshot.file_size,
        ))
    }
}

impl ConfiguredRootConnection {
    #[cfg(all(debug_assertions, feature = "synthetic-agent-integration"))]
    pub(crate) fn rename_public_entry_fixture_activity_source(
        &self,
    ) -> crate::RenamePublicEntryFixtureActivitySource {
        let state = Arc::downgrade(&self.state);
        Arc::new(move || {
            let state = state.upgrade()?;
            if state.readiness.load(Ordering::Acquire) != CALLBACK_READY {
                return None;
            }
            let activity = state.activity.try_lock().ok()?;
            Some(crate::RenamePublicEntryFixtureActivity {
                dirty_close_entries: state.fixture_dirty_close_entries.load(Ordering::Acquire),
                close_admission_unknown: state.close_capture_admission.fixture_admission_unknown(),
                active_callbacks: activity.active_callbacks,
                active_fetches: activity.active_fetches,
                staged_fetches: activity.staged_fetches,
                modified_closes: state.modified_placeholder_closes.load(Ordering::Acquire),
                journaled_closes: state.journaled_placeholder_closes.load(Ordering::Acquire),
                unverifiable_closes: state
                    .unverifiable_placeholder_closes
                    .load(Ordering::Acquire),
            })
        })
    }
    /// Diagnostic snapshot only; never callback/capture admission authority.
    #[cfg(all(debug_assertions, feature = "synthetic-agent-integration"))]
    pub(crate) fn rename_public_entry_fixture_callback_counts(
        &self,
    ) -> Option<(usize, usize, usize)> {
        if !self.connected || self.state.readiness.load(Ordering::Acquire) != CALLBACK_READY {
            return None;
        }
        let activity = self.state.activity.try_lock().ok()?;
        Some((
            activity.active_callbacks,
            activity.active_fetches,
            activity.staged_fetches,
        ))
    }
    /// Fixed R58 diagnostic metadata only. No arbitrary route/body or authority.
    #[cfg(all(debug_assertions, feature = "synthetic-agent-integration"))]
    pub(crate) fn rename_public_entry_fixture_observation(
        &self,
        selected: crate::RenamePublicEntryFixturePath,
    ) -> Result<crate::NamespaceDirectoryObservation, Error> {
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        root.verify_identity(true)?;
        root.verify_registered()?;
        let parent = root.path.join("Personal");
        let parent_handle = open_root(
            &parent,
            FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
        )?;
        let parent_snapshot = root_snapshot(parent_handle.0)?;
        if parent_snapshot.file_attributes & FILE_ATTRIBUTE_DIRECTORY == 0
            || !cleanup_cloud_reparse_tag(parent_snapshot.reparse_tag)
        {
            return Err(Error::ConfiguredRootChanged);
        }
        let name = match selected {
            crate::RenamePublicEntryFixturePath::Source => "source.bin",
            crate::RenamePublicEntryFixturePath::Destination => "renamed.bin",
        };
        let path = parent.join(name);
        let wide = wide_path(&path)?;
        // SAFETY: fixed synthetic child under the registered root; its no-follow
        // parent remains pinned without DELETE sharing. Metadata-only access
        // opens the file itself, never its reparse target. No handle escapes.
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
            return Err(win32_io_error("inspect rename public-entry synthetic file"));
        }
        let file = RawOwnedHandle(raw);
        let snapshot = root_snapshot(file.0)?;
        if snapshot.identity.volume_serial != root.identity.volume_serial
            || snapshot.identity.file_index == 0
            || snapshot.file_attributes & FILE_ATTRIBUTE_DIRECTORY != 0
            || snapshot.file_attributes & FILE_ATTRIBUTE_REPARSE_POINT == 0
            || !cleanup_cloud_reparse_tag(snapshot.reparse_tag)
            || snapshot.placeholder_state & CF_PLACEHOLDER_STATE_PLACEHOLDER == 0
            || snapshot.placeholder_state & CF_PLACEHOLDER_STATE_SYNC_ROOT != 0
            || snapshot.placeholder_state & !0x3f != 0
            || !windows_paths_equal(
                &final_path_for_handle(file.0).map_err(|_| Error::ConfiguredRootChanged)?,
                &path,
            )
        {
            return Err(Error::ConfiguredRootChanged);
        }
        let opaque = native_namespace_directory::opaque_directory_identity(file.0)?;
        root.verify_identity(true)?;
        root.verify_registered()?;
        Ok(crate::NamespaceDirectoryObservation {
            local_file: crate::LocalFileIdentity {
                volume_serial: snapshot.identity.volume_serial,
                file_index: snapshot.identity.file_index,
            },
            attributes: snapshot.file_attributes,
            reparse_tag: snapshot.reparse_tag,
            placeholder_state: snapshot.placeholder_state,
            opaque_identity: Some(opaque),
        })
    }
}

impl ConfiguredRootConnection {
    /// Fixed synthetic-only copied metadata. No body/handle/admission escapes.
    #[cfg(all(debug_assertions, feature = "synthetic-agent-integration"))]
    pub(crate) fn create_worker_subfolder_fixture_observation(
        &self,
    ) -> Result<
        (
            crate::NamespaceDirectoryObservation,
            crate::NamespaceDirectoryObservation,
        ),
        Error,
    > {
        let context = self.namespace_observation_context()?;
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        root.verify_identity(true)?;
        root.verify_registered()?;
        let mut path = root.path.clone();
        let mut pins = Vec::with_capacity(3);
        for (index, component) in ["Personal", "Courses & CEUs #1", "source.bin"]
            .iter()
            .enumerate()
        {
            path.push(component);
            // No DELETE sharing: every no-follow ancestor remains pinned.
            let handle = if index < 2 {
                open_root(
                    &path,
                    FILE_READ_ATTRIBUTES,
                    FILE_SHARE_READ | FILE_SHARE_WRITE,
                )?
            } else {
                let wide = wide_path(&path)?;
                // SAFETY: fixed synthetic source.bin under pinned no-follow
                // directories; metadata-only access opens the file itself,
                // never its reparse target. RAII keeps the handle local.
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
                    return Err(win32_io_error("inspect create-worker synthetic file"));
                }
                RawOwnedHandle(raw)
            };
            let snapshot = root_snapshot(handle.0)?;
            let kind = crate::namespace_entry_observation::classify(
                snapshot.file_attributes,
                snapshot.reparse_tag,
                snapshot.placeholder_state,
                cleanup_cloud_reparse_tag(snapshot.reparse_tag),
            );
            let expected = if index < 2 {
                crate::NamespaceEntryKind::CloudDirectory
            } else {
                crate::NamespaceEntryKind::CloudFile
            };
            if snapshot.identity.volume_serial != root.identity.volume_serial
                || snapshot.identity.file_index == 0
                || kind != Some(expected)
                || !windows_paths_equal(
                    &final_path_for_handle(handle.0).map_err(|_| Error::ConfiguredRootChanged)?,
                    &path,
                )
            {
                return Err(Error::ConfiguredRootChanged);
            }
            let opaque = native_namespace_directory::opaque_directory_identity(handle.0)?;
            pins.push((handle, snapshot, opaque, path.clone()));
        }
        for (handle, before, opaque, path) in &pins {
            let after = root_snapshot(handle.0)?;
            if after.identity != before.identity
                || after.file_attributes != before.file_attributes
                || after.reparse_tag != before.reparse_tag
                || after.placeholder_state != before.placeholder_state
                || after.file_size != before.file_size
                || native_namespace_directory::opaque_directory_identity(handle.0)? != *opaque
                || !windows_paths_equal(
                    &final_path_for_handle(handle.0).map_err(|_| Error::ConfiguredRootChanged)?,
                    path,
                )
            {
                return Err(Error::ConfiguredRootChanged);
            }
        }
        root.verify_identity(true)?;
        root.verify_registered()?;
        if self.namespace_observation_context()? != context {
            return Err(Error::ProviderUnavailable);
        }
        let copied = |index: usize| {
            let (_, snapshot, opaque, _) = &pins[index];
            crate::NamespaceDirectoryObservation {
                local_file: crate::LocalFileIdentity {
                    volume_serial: snapshot.identity.volume_serial,
                    file_index: snapshot.identity.file_index,
                },
                attributes: snapshot.file_attributes,
                reparse_tag: snapshot.reparse_tag,
                placeholder_state: snapshot.placeholder_state,
                opaque_identity: Some(*opaque),
            }
        };
        Ok((copied(1), copied(2)))
    }
}

/// One actual plain-file observation, not a notification, dispatch or capture
/// permit. A later accepted capture must independently match these facts and
/// every original SDK/native/custody/CAS guard. No scalar constructor/Serde/Clone.
pub struct NativeObservedStorageFile {
    components: Vec<String>,
    local_file: crate::LocalFileIdentity,
    positive_usn: i64,
    byte_len: u64,
}
impl NativeObservedStorageFile {
    pub fn components(&self) -> &[String] {
        &self.components
    }
    pub fn local_file(&self) -> crate::LocalFileIdentity {
        self.local_file
    }
    pub fn positive_usn(&self) -> i64 {
        self.positive_usn
    }
    pub fn byte_len(&self) -> u64 {
        self.byte_len
    }
}

/// Finite actual native resource observations under ONE real connection's
/// current ProviderScope and CF root. This grants no Space/account-currentness,
/// capture, upload, native publication, replay or inventory-completeness proof.
/// Sequential observations are not an atomic content snapshot. Later capture
/// must match every selected ID/USN/length, or obtain a NEW correct grant.
pub struct NativeObservedStorageRound {
    provider: crate::ProviderScope,
    root: crate::ConfiguredRootIdentity,
    policy: crate::streamed_store::StorePolicy,
    files: Vec<NativeObservedStorageFile>,
}
impl NativeObservedStorageRound {
    pub fn provider_scope(&self) -> &crate::ProviderScope {
        &self.provider
    }
    pub fn root(&self) -> crate::ConfiguredRootIdentity {
        self.root
    }
    pub fn policy(&self) -> crate::streamed_store::StorePolicy {
        self.policy
    }
    pub fn files(&self) -> &[NativeObservedStorageFile] {
        &self.files
    }
}

struct StorageRoundPins {
    components: Vec<String>,
    ancestors: Vec<(RawOwnedHandle, RootSnapshot)>,
    leaf: RawOwnedHandle,
    snapshot: RootSnapshot,
    usn: i64,
}

fn plain_round_snapshot(snapshot: RootSnapshot, links: u32, volume: u32) -> bool {
    links == 1
        && snapshot.identity.volume_serial == volume
        && snapshot.identity.file_index != 0
        && snapshot.file_attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) == 0
        && snapshot.reparse_tag == 0
        && snapshot.placeholder_state == 0
}

impl ConfiguredRootConnection {
    // Any error ONLY refuses this resource plan. It is not a root-health
    // observation, a file count, an accepted job or permission for a retry.
    pub(crate) fn observe_storage_round(
        &self,
        candidates: &[Vec<String>],
        policy: crate::streamed_store::StorePolicy,
    ) -> Result<NativeObservedStorageRound, Error> {
        policy
            .validate()
            .map_err(|_| Error::EditRecoveryUnavailable)?;
        let maximum = raiun_control_windows::directory_notifications::MAX_NOTIFICATION_HINTS;
        if candidates.is_empty() || candidates.len() > maximum {
            return Err(Error::InvalidConfiguredRoot);
        }
        // Check the whole finite input BEFORE native IO or retaining its pins.
        // Full component count bounds retained native handles by the ORIGINAL
        // entry policy; path copies stay within the original metadata allowance.
        let mut component_count = 0usize;
        let mut path_bytes = 0u64;
        let mut names = HashSet::new();
        for parts in candidates {
            // Reject excessive depth before allocating the borrowed-name view.
            if !(2..=256).contains(&parts.len()) {
                return Err(Error::InvalidConfiguredRoot);
            }
            let refs = parts.iter().map(String::as_str).collect::<Vec<_>>();
            if !crate::namespace_entry_observation::observation_namespace(&refs)
                || refs.iter().any(|part| !valid_component(part))
                || !names.insert(parts)
            {
                return Err(Error::InvalidConfiguredRoot);
            }
            let bytes = parts
                .iter()
                .try_fold(0usize, |n, part| n.checked_add(part.len())?.checked_add(1))
                .ok_or(Error::InvalidConfiguredRoot)?;
            if bytes > 32_768 {
                return Err(Error::InvalidConfiguredRoot);
            }
            component_count = component_count
                .checked_add(parts.len())
                .ok_or(Error::EditRecoveryUnavailable)?;
            path_bytes = path_bytes
                .checked_add(bytes as u64)
                .ok_or(Error::EditRecoveryUnavailable)?;
            if component_count > policy.max_entries
                || path_bytes > policy.max_metadata_bytes_per_scan
            {
                return Err(Error::EditRecoveryUnavailable);
            }
        }
        let context = self.namespace_observation_context()?;
        let root = self.root.as_ref().ok_or(Error::ConfiguredRootChanged)?;
        let mut pinned = Vec::with_capacity(candidates.len());
        let mut ids = HashSet::new();
        let mut total_bytes = 0u64;
        for components in candidates {
            if self.namespace_observation_context()? != context {
                return Err(Error::ProviderUnavailable);
            }
            let mut path = root.path.clone();
            let mut ancestors = Vec::with_capacity(components.len() - 1);
            for component in &components[..components.len() - 1] {
                path.push(component);
                let handle = open_root(
                    &path,
                    FILE_READ_ATTRIBUTES,
                    FILE_SHARE_READ | FILE_SHARE_WRITE,
                )?;
                let snapshot = root_snapshot(handle.0)?;
                if snapshot.identity.volume_serial != context.0.volume_serial
                    || snapshot.identity.file_index == 0
                    || snapshot.file_attributes & FILE_ATTRIBUTE_DIRECTORY == 0
                    || !valid_callback_directory_snapshot(snapshot)
                    || !windows_paths_equal(
                        &final_path_for_handle(handle.0)
                            .map_err(|_| Error::ConfiguredRootChanged)?,
                        &path,
                    )
                {
                    return Err(Error::ConfiguredRootChanged);
                }
                ancestors.push((handle, snapshot));
            }
            path.push(components.last().ok_or(Error::InvalidConfiguredRoot)?);
            let leaf = native_fresh_create_inspection::open_storage_round_leaf(&path)?;
            let (snapshot, links) = root_snapshot_with_links(leaf.0)?;
            if !plain_round_snapshot(snapshot, links, context.0.volume_serial)
                || snapshot.file_size > policy.max_content_bytes
                || snapshot.file_size > MAX_FILE_BYTES
                || !ids.insert((
                    snapshot.identity.volume_serial,
                    snapshot.identity.file_index,
                ))
                || !windows_paths_equal(
                    &final_path_for_handle(leaf.0).map_err(|_| Error::ConfiguredRootChanged)?,
                    &path,
                )
            {
                return Err(Error::ConfiguredRootChanged);
            }
            let usn = completion_usn(leaf.0, snapshot.identity.file_index)?;
            if usn <= 0 {
                return Err(Error::EditRecoveryUnavailable);
            }
            total_bytes = total_bytes
                .checked_add(snapshot.file_size)
                .ok_or(Error::EditRecoveryUnavailable)?;
            if total_bytes > policy.max_state_bytes {
                return Err(Error::EditRecoveryUnavailable);
            }
            pinned.push(StorageRoundPins {
                components: components.clone(),
                ancestors,
                leaf,
                snapshot,
                usn,
            });
        }
        // Recheck EVERY actual candidate while ALL original no-delete pins
        // remain held. Any missing/busy/changed object refuses the entire plan;
        // no failed observation is counted, adopted or silently retried.
        for entry in &pinned {
            if self.namespace_observation_context()? != context {
                return Err(Error::ProviderUnavailable);
            }
            let mut path = root.path.clone();
            for ((handle, before), component) in entry.ancestors.iter().zip(&entry.components) {
                path.push(component);
                let now = root_snapshot(handle.0)?;
                if now.identity != before.identity
                    || now.file_attributes != before.file_attributes
                    || now.reparse_tag != before.reparse_tag
                    || now.placeholder_state != before.placeholder_state
                    || now.file_attributes & FILE_ATTRIBUTE_DIRECTORY == 0
                    || !valid_callback_directory_snapshot(now)
                    || !windows_paths_equal(
                        &final_path_for_handle(handle.0)
                            .map_err(|_| Error::ConfiguredRootChanged)?,
                        &path,
                    )
                {
                    return Err(Error::ConfiguredRootChanged);
                }
            }
            path.push(
                entry
                    .components
                    .last()
                    .ok_or(Error::InvalidConfiguredRoot)?,
            );
            let (now, links) = root_snapshot_with_links(entry.leaf.0)?;
            if !plain_round_snapshot(now, links, context.0.volume_serial)
                || !same_edit_snapshot(now, entry.snapshot)
                || completion_usn(entry.leaf.0, now.identity.file_index)? != entry.usn
                || !windows_paths_equal(
                    &final_path_for_handle(entry.leaf.0)
                        .map_err(|_| Error::ConfiguredRootChanged)?,
                    &path,
                )
            {
                return Err(Error::ConfiguredRootChanged);
            }
            let (after, links) = root_snapshot_with_links(entry.leaf.0)?;
            if !plain_round_snapshot(after, links, context.0.volume_serial)
                || !same_edit_snapshot(after, entry.snapshot)
            {
                return Err(Error::ConfiguredRootChanged);
            }
        }
        if self.namespace_observation_context()? != context {
            return Err(Error::ProviderUnavailable);
        }
        let files = pinned
            .into_iter()
            .map(|entry| NativeObservedStorageFile {
                components: entry.components,
                local_file: crate::LocalFileIdentity {
                    volume_serial: entry.snapshot.identity.volume_serial,
                    file_index: entry.snapshot.identity.file_index,
                },
                positive_usn: entry.usn,
                byte_len: entry.snapshot.file_size,
            })
            .collect();
        // Pins may now drop: subsequent capture must MATCH, not trust this old
        // observation as permission. No body byte or native handle escapes.
        Ok(NativeObservedStorageRound {
            provider: context.1,
            root: context.0,
            policy,
            files,
        })
    }
}
