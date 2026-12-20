//! Directory-only live route. Bare201 plus observed path IDs is deliberately
//! not represented as an atomic created-ID or arbitrary-parent-CAS receipt.
use super::*;
use crate::RemoteEditBaseline;
use crate::creation_preparation::{Stage as PreparationStage, Trace as PreparationTrace};
use crate::namespace_intent::{
    CapturedAuthorization, NamespaceDestinationReport, NamespaceIntent, NamespaceOperation,
};
use crate::namespace_reconcile::{
    DirectoryCompletionError, DirectoryCreateDispatch, DirectoryCreateReadback,
    DirectoryCreateRemote,
};
use raiun_core::backend::{CloudError, CloudSpace, RemoteEntry};
use raiun_opencloud::DirectoryCreateResponse;
use std::{
    cell::{Cell, RefCell},
    time::{Duration, Instant},
};

pub(super) fn preparation_stage(trace: Option<&PreparationTrace>, stage: PreparationStage) {
    if let Some(trace) = trace {
        trace.enter(stage);
    }
}

/// Shared create metadata qualification, outside publication/catalog locks.
/// Personal identifies the account; the captured target Space is independent.
pub(super) fn qualify_create_target(
    backend: &OpenCloudPlaceholderBackend,
    scope: &crate::EditJournalScope,
    components: &[String],
    context: RangeReadContext,
) -> Result<RemoteEntry, CloudError> {
    qualify_create_target_with_trace(backend, scope, components, context, None)
}

pub(super) fn qualify_create_target_with_trace(
    backend: &OpenCloudPlaceholderBackend,
    scope: &crate::EditJournalScope,
    components: &[String],
    context: RangeReadContext,
    trace: Option<&PreparationTrace>,
) -> Result<RemoteEntry, CloudError> {
    qualify_create_target_route(backend, scope, components, context, trace).map(|(_, root)| root)
}

/// Keep a freshly discovered route only within this metadata observation.
/// Every subsequent observation rediscovers it; DAV ancestry remains fresh.
pub(super) fn qualify_create_target_route(
    backend: &OpenCloudPlaceholderBackend,
    scope: &crate::EditJournalScope,
    components: &[String],
    context: RangeReadContext,
    trace: Option<&PreparationTrace>,
) -> Result<(raiun_core::backend::CloudSpace, RemoteEntry), CloudError> {
    qualify_create_from_discovery(backend, scope, components, context, trace, None)
}

/// Consume only the successful parent capture's discovery in this Prepare.
/// The Personal and target roots are still read independently after capture.
pub(super) fn qualify_create_from_discovery(
    backend: &OpenCloudPlaceholderBackend,
    scope: &crate::EditJournalScope,
    components: &[String],
    context: RangeReadContext,
    trace: Option<&PreparationTrace>,
    discovery: Option<&[CloudSpace]>,
) -> Result<(CloudSpace, RemoteEntry), CloudError> {
    let target = discover_create_route(backend, scope, components, context, trace, discovery)?;
    let root = backend
        .client
        .stat_discovered_space_root_with_context(&target, context)
        .inspect_err(|error| {
            if let Some(trace) = trace {
                trace.cloud(error.kind);
            }
        })?;
    validate_create_root(backend, scope, &root, trace)?;
    Ok((target, root))
}

/// Discovery alone does not grant access. Before any descendant request,
/// validate the freshly read root against the captured scope.
pub(super) fn discover_create_route(
    backend: &OpenCloudPlaceholderBackend,
    scope: &crate::EditJournalScope,
    components: &[String],
    context: RangeReadContext,
    trace: Option<&PreparationTrace>,
    discovery: Option<&[CloudSpace]>,
) -> Result<raiun_core::backend::CloudSpace, CloudError> {
    preparation_stage(trace, PreparationStage::TargetQualification);
    backend
        .ensure_active()
        .map_err(|_| refusal(ErrorKind::Unauthorized))?;
    let refs = components.iter().map(String::as_str).collect::<Vec<_>>();
    if crate::personal_create_relative(&refs, "probe").is_none()
        || context.token_generation != backend.token_generation
    {
        return Err(refusal(ErrorKind::Conflict));
    }
    preparation_stage(trace, PreparationStage::Catalog);
    let catalog = backend
        .catalog_scope_snapshot()
        .map_err(|_| refusal(ErrorKind::Conflict))?
        .ok_or_else(|| refusal(ErrorKind::Conflict))?;
    if catalog.local_root().volume_serial != scope.root_volume_serial
        || catalog.local_root().file_index != scope.root_file_index
        || catalog.profile_id != scope.profile_id
        || catalog.account_id != scope.account_subject
        || catalog.server_origin != scope.server_origin
    {
        return Err(refusal(ErrorKind::Conflict));
    }
    preparation_stage(trace, PreparationStage::AccountRoot);
    let owned;
    let spaces = if let Some(spaces) = discovery {
        backend
            .validate_personal_discovery(
                spaces,
                backend.scope.account_id(),
                catalog.personal_space_id(),
                catalog.personal_root_resource_id(),
                context.deadline,
                trace,
            )
            .map_err(|_| refusal(ErrorKind::Io))?;
        spaces
    } else {
        owned = match trace {
            Some(trace) => backend.validate_namespace_scope_traced(
                backend.scope.account_id(),
                catalog.personal_space_id(),
                catalog.personal_root_resource_id(),
                context.deadline,
                trace,
            ),
            None => backend.validate_namespace_scope(
                backend.scope.account_id(),
                catalog.personal_space_id(),
                catalog.personal_root_resource_id(),
                context.deadline,
            ),
        }
        // Scope validation fences authoritative denials and identity mismatches at
        // their source. Its remaining opaque failures may be transient; they are
        // not evidence of a conflicting account/root and must not revoke it here.
        .map_err(|_| refusal(ErrorKind::Io))?;
        &owned
    };
    preparation_stage(trace, PreparationStage::TargetQualification);
    let mut targets = spaces.iter().filter(|space| space.id == scope.space_id);
    let target = targets.next().ok_or_else(|| refusal(ErrorKind::Conflict))?;
    if targets.next().is_some() {
        return Err(refusal(ErrorKind::Conflict));
    }
    preparation_stage(trace, PreparationStage::RootWritable);
    if !target.writable {
        return Err(refusal(ErrorKind::Conflict));
    }
    preparation_stage(trace, PreparationStage::RootEncryption);
    if target.encrypted {
        return Err(refusal(ErrorKind::Conflict));
    }
    preparation_stage(trace, PreparationStage::TargetQualification);
    if match components.first().map(String::as_str) {
        Some("Personal") => !target.personal || target.id != catalog.personal_space_id,
        Some("Spaces") => target.personal || target.id == catalog.personal_space_id,
        _ => true,
    } {
        return Err(refusal(ErrorKind::Conflict));
    }
    Ok(target.clone())
}

/// Reuse a root response only when the Graph URL and the DAV walk address
/// the same endpoint. If Graph omits the slash, inspect both spellings.
pub(super) fn discover_create_walk_route(
    backend: &OpenCloudPlaceholderBackend,
    scope: &crate::EditJournalScope,
    components: &[String],
    context: RangeReadContext,
) -> Result<raiun_core::backend::CloudSpace, CloudError> {
    let target = discover_create_route(backend, scope, components, context, None, None)?;
    if !target.dav_url.ends_with('/') {
        let root = backend
            .client
            .stat_discovered_space_root_with_context(&target, context)?;
        validate_create_root(backend, scope, &root, None)?;
    }
    Ok(target)
}

pub(super) fn validate_create_root(
    backend: &OpenCloudPlaceholderBackend,
    scope: &crate::EditJournalScope,
    root: &RemoteEntry,
    trace: Option<&PreparationTrace>,
) -> Result<(), CloudError> {
    preparation_stage(trace, PreparationStage::RootKind);
    if !root.directory {
        return Err(refusal(ErrorKind::Conflict));
    }
    preparation_stage(trace, PreparationStage::RootEncryption);
    if root.encrypted {
        return Err(refusal(ErrorKind::Conflict));
    }
    preparation_stage(trace, PreparationStage::RootWritable);
    if !root.writable {
        return Err(refusal(ErrorKind::Conflict));
    }
    preparation_stage(trace, PreparationStage::RootIdentity);
    if root.id != scope.root_resource_id {
        return Err(refusal(ErrorKind::Conflict));
    }
    preparation_stage(trace, PreparationStage::TargetQualification);
    if !valid_remote_path(&scope.space_id, &scope.root_resource_id, &root.path, true) {
        return Err(refusal(ErrorKind::Conflict));
    }
    backend
        .ensure_active()
        .map_err(|_| refusal(ErrorKind::Unauthorized))?;
    Ok(())
}

impl OpenCloudPlaceholderBackend {
    /// Retain the backend lease through the entire closure. The owner guard must
    /// freshly compare the supplied captured agent generation on every call.
    /// Parent identity comes from current pinned provider metadata, never names.
    pub fn with_directory_create_session<T>(
        &self,
        intent: &NamespaceIntent,
        parent_identity: OpaqueIdentity,
        owner_current: &dyn Fn(CapturedAuthorization) -> bool,
        run: impl FnOnce(&dyn DirectoryCreateRemote) -> T,
    ) -> Result<T, BackendError> {
        self.with_directory_publication_session(intent, parent_identity, owner_current, |session| {
            run(session.remote())
        })
    }

    /// One lease spans dispatch, readback and native publication. A nested
    /// backend read acquisition would deadlock behind a waiting revoke writer.
    pub fn with_directory_publication_session<T>(
        &self,
        intent: &NamespaceIntent,
        parent_identity: OpaqueIdentity,
        owner_current: &dyn Fn(CapturedAuthorization) -> bool,
        run: impl FnOnce(&DirectoryCreateSession<'_>) -> T,
    ) -> Result<T, BackendError> {
        intent.validate().map_err(|_| BackendError::Unavailable)?;
        let NamespaceOperation::CreateDirectory { destination } = &intent.operation else {
            return Err(BackendError::Unavailable);
        };
        let scope = &destination.parent.scope;
        // The owner carries the ORIGINAL connection cancellation epoch. Refuse
        // before waiting behind a revoke writer, then check again under lease.
        if !owner_current(destination.parent.authorization) {
            return Err(BackendError::Unavailable);
        }
        let _lease = self
            .lease_gate
            .read()
            .map_err(|_| BackendError::Unavailable)?;
        self.ensure_active()?;
        let catalog = self
            .catalog_scope_snapshot()?
            .ok_or(BackendError::Unavailable)?;
        if scope.profile_id != self.scope.profile_id()
            || scope.account_subject != self.scope.account_id()
            || scope.server_origin != self.scope.server_origin()
            || scope.root_volume_serial != catalog.local_root().volume_serial
            || scope.root_file_index != catalog.local_root().file_index
            || destination.parent.authorization.token_generation != self.token_generation
            || !owner_current(destination.parent.authorization)
        {
            return Err(BackendError::Unavailable);
        }
        let parent = self
            .state
            .lock()
            .map_err(|_| BackendError::Unavailable)?
            .directories
            .get(&parent_identity)
            .cloned()
            .ok_or(BackendError::NotFound)?;
        if parent.space_id != scope.space_id
            || parent.root_resource_id != scope.root_resource_id
            || parent.remote_id != destination.parent.remote.resource_id
        {
            return Err(BackendError::Unavailable);
        }
        let deadline = Instant::now() + Duration::from_secs(30);
        let context = RangeReadContext {
            deadline,
            token_generation: self.token_generation,
        };
        let root =
            qualify_create_target(self, scope, &destination.parent.local_components, context)
                .map_err(|error| self.reject_cached_cloud_error(error))?;
        let path = format!("{}/{}", parent.path.trim_end_matches('/'), destination.name);
        if !valid_remote_path(&scope.space_id, &scope.root_resource_id, &path, false) {
            return Err(BackendError::Unavailable);
        }
        let transfer_cancellation = self.client.transfer_budget().cancellation();
        let remote = LiveDirectoryCreate {
            backend: self,
            intent: intent.clone(),
            parent,
            path,
            root_path: root.path,
            context,
            owner_current,
            attempted: Cell::new(false),
            created: Cell::new(false),
            observed: RefCell::new(None),
            cancelled: Arc::new(move || transfer_cancellation.is_cancelled()),
        };
        remote
            .ensure_authorized(intent)
            .map_err(|_| BackendError::Unavailable)?;
        Ok(run(&DirectoryCreateSession { remote }))
    }
}
struct LiveDirectoryCreate<'a> {
    backend: &'a OpenCloudPlaceholderBackend,
    intent: NamespaceIntent,
    parent: DirectoryBinding,
    path: String,
    root_path: String,
    context: RangeReadContext,
    owner_current: &'a dyn Fn(CapturedAuthorization) -> bool,
    attempted: Cell<bool>,
    created: Cell<bool>,
    observed: RefCell<Option<NamespaceDestinationReport>>,
    cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
}
fn refusal(kind: ErrorKind) -> CloudError {
    CloudError::new(kind, "directory create evidence unavailable")
}
pub(super) fn strong(etag: &str) -> bool {
    etag.len() >= 2
        && etag.len() <= 4096
        && etag.starts_with('"')
        && etag.ends_with('"')
        && !etag[1..etag.len() - 1]
            .bytes()
            .any(|b| b < 0x21 || b == b'"' || b == 0x7f)
}
impl LiveDirectoryCreate<'_> {
    fn destination(&self) -> &crate::namespace_intent::LocalNamespaceEntry {
        match &self.intent.operation {
            NamespaceOperation::CreateDirectory { destination } => destination,
            _ => unreachable!("constructor admits directory only"),
        }
    }
    fn relative_path(&self) -> Result<&str, CloudError> {
        let root = self.root_path.trim_end_matches('/');
        let relative = self
            .path
            .strip_prefix(root)
            .filter(|s| s.starts_with('/'))
            .ok_or_else(|| refusal(ErrorKind::Conflict))?;
        Ok(relative.trim_start_matches('/'))
    }
    fn qualify_parent_route(
        &self,
    ) -> Result<(raiun_core::backend::CloudSpace, RemoteEntry), CloudError> {
        let scope = &self.destination().parent.scope;
        let (selected, root) = qualify_create_target_route(
            self.backend,
            scope,
            &self.destination().parent.local_components,
            self.context,
            None,
        )?;
        if root.path.trim_end_matches('/') != self.root_path.trim_end_matches('/') {
            return Err(refusal(ErrorKind::Conflict));
        }
        Ok((selected, root))
    }
    fn check_parent(
        &self,
        captured_etag: bool,
    ) -> Result<raiun_core::backend::CloudSpace, CloudError> {
        // Qualify this fresh root before walking to the parent. The final
        // parent read still follows both independent child observations.
        let scope = &self.destination().parent.scope;
        let selected = discover_create_walk_route(
            self.backend,
            scope,
            &self.destination().parent.local_components,
            self.context,
        )?;
        let parent = self
            .backend
            .client
            .stat_qualified_ordinary_parent_with_context(
                &selected,
                &self.parent.path,
                self.context,
                &|root| {
                    validate_create_root(self.backend, scope, root, None)?;
                    if root.path.trim_end_matches('/') != self.root_path.trim_end_matches('/') {
                        return Err(refusal(ErrorKind::Conflict));
                    }
                    Ok(())
                },
            )?;
        self.validate_parent(&parent, captured_etag)?;
        Ok(selected)
    }
    /// The parent is matched by exact path, resource id, kind, encryption and
    /// writability with a strong ETag. Its captured ETag is intentionally NOT
    /// required to be unchanged: OpenCloud moves an ancestor's ETag on every
    /// upload below it, so the exact match refused every new folder beside
    /// uploads into a sibling folder. A replaced or moved parent still fails
    /// the id/path match, an existing child still refuses before the single
    /// MKCOL, and MKCOL itself refuses an existing target.
    fn validate_parent(
        &self,
        parent: &RemoteEntry,
        _captured_etag: bool,
    ) -> Result<(), CloudError> {
        if parent.path.trim_end_matches('/') != self.parent.path.trim_end_matches('/')
            || !parent.directory
            || parent.encrypted
            || !parent.writable
            || parent.id != self.parent.remote_id
            || !strong(&parent.etag)
        {
            return Err(refusal(ErrorKind::Conflict));
        }
        Ok(())
    }
    fn observe_child(&self, captured_etag: bool) -> Result<Option<RemoteEntry>, CloudError> {
        let scope = &self.destination().parent.scope;
        if self.root_path == "/" && self.parent.path != "/" {
            // Keep fresh account/Space qualification. Within this one
            // observation, the child's fresh DAV walk also proves the exact
            // immediate parent before the child is requested.
            let selected = discover_create_route(
                self.backend,
                scope,
                &self.destination().parent.local_components,
                self.context,
                None,
                None,
            )?;
            return self.backend.client.recovery_stat_nested_child_checked(
                &selected,
                &scope.root_resource_id,
                self.relative_path()?,
                self.context,
                &|root| {
                    validate_create_root(self.backend, scope, root, None)?;
                    self.ensure_authorized(&self.intent)
                },
                &|parent| self.validate_parent(parent, captured_etag),
            );
        }
        let selected = self.check_parent(captured_etag)?;
        match self
            .backend
            .client
            .recovery_stat_discovered_space_with_context(
                &selected,
                &self.root_path,
                &scope.root_resource_id,
                self.relative_path()?,
                self.context,
            ) {
            Ok(entry) => Ok(Some(entry)),
            Err(error) if error.kind == ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }
    fn child(&self) -> Result<RemoteEntry, CloudError> {
        let scope = &self.destination().parent.scope;
        let entry = self
            .observe_child(false)?
            .ok_or_else(|| refusal(ErrorKind::NotFound))?;
        if entry.path.trim_end_matches('/') != self.path
            || !entry.directory
            || entry.encrypted
            || !entry.writable
            || !valid_remote_id(&entry.id)
            || !strong(&entry.etag)
            || entry.id == self.parent.remote_id
            || entry.id == scope.root_resource_id
        {
            return Err(refusal(ErrorKind::Conflict));
        }
        Ok(entry)
    }
}
impl DirectoryCreateRemote for LiveDirectoryCreate<'_> {
    fn ensure_authorized(&self, intent: &NamespaceIntent) -> Result<(), CloudError> {
        self.backend
            .ensure_active()
            .map_err(|_| refusal(ErrorKind::Unauthorized))?;
        let parent = &self.destination().parent;
        if intent != &self.intent
            || self.context.deadline <= Instant::now()
            || parent.authorization.token_generation != self.backend.token_generation
            || !(self.owner_current)(parent.authorization)
            || (self.cancelled)()
        {
            return Err(refusal(ErrorKind::Unauthorized));
        }
        self.backend
            .ensure_ordinary_location(&parent.scope.space_id, &self.path)
            .map_err(|_| refusal(ErrorKind::Forbidden))?;
        // This also compares the client's current bearer generation, without
        // any HTTP or credential exposure. The lease is only held for the check.
        self.backend
            .client
            .with_provider_generation(self.context.token_generation, || ())?;
        Ok(())
    }
    fn preflight(&self, intent: &NamespaceIntent) -> Result<(), CloudError> {
        self.ensure_authorized(intent)?;
        if self.observe_child(true)?.is_some() {
            return Err(refusal(ErrorKind::Conflict));
        }
        self.ensure_authorized(intent)
    }
    fn create(
        &self,
        dispatch: &DirectoryCreateDispatch<'_>,
    ) -> Result<DirectoryCreateResponse, CloudError> {
        let intent = dispatch.intent();
        if self.attempted.get() {
            return Err(refusal(ErrorKind::Conflict));
        }
        let scope = &self.destination().parent.scope;
        let cancelled = || {
            // Final SDK admission after its own metadata work. Only the
            // ORIGINAL atomic owner/job/backend/token observations; no
            // HTTP, state/catalog/route lock, journal or new epoch here.
            self.context.deadline <= Instant::now()
                || !(self.owner_current)(self.destination().parent.authorization)
                || (self.cancelled)()
                || self.backend.revoked.load(Ordering::Acquire)
                || self.backend.token_generation != self.context.token_generation
                || self.destination().parent.authorization.token_generation
                    != self.context.token_generation
                || !self
                    .backend
                    .client
                    .provider_generation_is_current(self.context.token_generation)
        };
        let response = if self.root_path == "/" && self.parent.path != "/" {
            // The original durable preflight is separate. Repeat its parent
            // and absence checks inside the SDK's final write walk so the
            // checked route and parent are the ones actually used by MKCOL.
            self.ensure_authorized(intent)?;
            let (selected, _) = self.qualify_parent_route()?;
            self.ensure_authorized(intent)?;
            self.attempted.set(true);
            self.backend.client.mkdir_fresh_nested_with_context(
                &selected,
                &scope.root_resource_id,
                self.relative_path()?,
                self.context,
                &|parent| self.validate_parent(parent, true),
                cancelled,
            )?
        } else {
            self.preflight(intent)?;
            self.attempted.set(true);
            self.backend.client.mkdir_with_context_and_cancellation(
                &scope.space_id,
                &self.root_path,
                &scope.root_resource_id,
                self.relative_path()?,
                self.context,
                cancelled,
            )?
        };
        if let Err(error) = self.ensure_authorized(intent) {
            return Ok(DirectoryCreateResponse::Uncertain(error));
        }
        self.created
            .set(matches!(response, DirectoryCreateResponse::Created));
        Ok(response)
    }
    fn observe(&self, intent: &NamespaceIntent) -> Result<NamespaceDestinationReport, CloudError> {
        self.ensure_authorized(intent)?;
        let before = self.child()?;
        let after = self.child()?;
        if before.id != after.id || before.etag != after.etag {
            return Err(refusal(ErrorKind::Conflict));
        }
        self.check_parent(false)?;
        self.ensure_authorized(intent)?;
        let report = NamespaceDestinationReport {
            destination: self.destination().clone(),
            remote: RemoteEditBaseline {
                resource_id: after.id,
                etag: after.etag,
                byte_len: 0,
            },
            content: None,
        };
        self.observed.replace(Some(report.clone()));
        Ok(report)
    }
}

#[cfg(test)]
#[path = "namespace_tests.rs"]
mod tests;

/// The enclosing closure owns exactly one backend lease for this entire
/// nonserializable session. Remote-only compatibility uses the same object.
pub struct DirectoryCreateSession<'backend> {
    remote: LiveDirectoryCreate<'backend>,
}
/// Fresh qualified path readback + catalog publication, never reconstructed
/// from a stored RemoteVerified/LocalCompleted report.
pub struct VerifiedDirectoryPublication<'session, 'backend> {
    session: &'session DirectoryCreateSession<'backend>,
    readback: &'session DirectoryCreateReadback,
    identity: OpaqueIdentity,
}
impl<'backend> DirectoryCreateSession<'backend> {
    pub fn remote(&self) -> &dyn DirectoryCreateRemote {
        &self.remote
    }
    pub fn intent(&self) -> &NamespaceIntent {
        &self.remote.intent
    }
    pub(crate) fn backend(&self) -> &OpenCloudPlaceholderBackend {
        self.remote.backend
    }
    fn fresh_readback(&self, readback: &DirectoryCreateReadback) -> Result<(), BackendError> {
        if !self.remote.created.get()
            || self.remote.observed.borrow().as_ref() != Some(readback.report())
        {
            return Err(BackendError::Unavailable);
        }
        let latest = self
            .remote
            .observe(&self.remote.intent)
            .map_err(|_| BackendError::Unavailable)?;
        if &latest != readback.report() {
            return Err(BackendError::Unavailable);
        }
        Ok(())
    }
    /// Admission linearizes before invoking the durable append. An already
    /// admitted append may finish FS sync; a postcheck error preserves any
    /// written factual report, rather than pretending it was never written.
    pub(crate) fn record_directory_completion<F>(
        &self,
        readback: &DirectoryCreateReadback,
        identity: &[u8; 16],
        record: F,
    ) -> Result<(), DirectoryCompletionError>
    where
        F: FnOnce() -> Result<(), DirectoryCompletionError>,
    {
        self.fresh_readback(readback)
            .map_err(|_| DirectoryCompletionError::Unavailable)?;
        let remaining = self
            .remote
            .context
            .deadline
            .checked_duration_since(Instant::now())
            .ok_or(DirectoryCompletionError::Unavailable)?;
        let cancellation = CancellationToken::with_timeout(remaining);
        let _permit = self
            .backend()
            .begin_scoped_publish(&cancellation)
            .map_err(|_| DirectoryCompletionError::Unavailable)?;
        let current = || {
            self.remote.context.deadline > Instant::now()
                && (self.remote.owner_current)(self.remote.destination().parent.authorization)
                && !(self.remote.cancelled)()
                && self.backend().ensure_active().is_ok()
        };
        if !current() {
            return Err(DirectoryCompletionError::Unavailable);
        }
        let state = lock_state_bounded(&self.backend().state, &cancellation).ok_or_else(|| {
            completion_note("dir_completion_catalog_lock");
            DirectoryCompletionError::Unavailable
        })?;
        let expected = self.remote.destination();
        let binding = state
            .directories
            .get(&OpaqueIdentity(*identity))
            .ok_or(DirectoryCompletionError::Unavailable)?;
        if binding.space_id != expected.parent.scope.space_id
            || binding.root_resource_id != expected.parent.scope.root_resource_id
            || binding.path != self.remote.path
            || binding.remote_id != readback.report().remote.resource_id
        {
            return Err(DirectoryCompletionError::Unavailable);
        }
        record()?;
        if !current() {
            return Err(DirectoryCompletionError::Uncertain);
        }
        Ok(())
    }
    pub fn prepare_verified_directory<'session>(
        &'session self,
        readback: &'session DirectoryCreateReadback,
    ) -> Result<VerifiedDirectoryPublication<'session, 'backend>, BackendError> {
        self.fresh_readback(readback)?;
        let scope = &self.remote.destination().parent.scope;
        let identity = self.remote.backend.register_observed_directory_in_session(
            scope,
            &self.remote.path,
            &readback.report().remote,
            self.remote.context,
        )?;
        self.fresh_readback(readback)?;
        Ok(VerifiedDirectoryPublication {
            session: self,
            readback,
            identity,
        })
    }
}
impl VerifiedDirectoryPublication<'_, '_> {
    pub fn identity(&self) -> &[u8; 16] {
        self.identity.as_bytes()
    }
    pub fn intent(&self) -> &NamespaceIntent {
        self.session.intent()
    }
    pub(crate) fn backend(&self) -> &OpenCloudPlaceholderBackend {
        self.session.backend()
    }
    fn atomic_current(&self) -> Result<(), crate::Error> {
        let remote = &self.session.remote;
        if remote.context.deadline <= Instant::now()
            || !(remote.owner_current)(remote.destination().parent.authorization)
            || (remote.cancelled)()
            || remote.backend.ensure_active().is_err()
        {
            return Err(crate::Error::EditRecoveryUnavailable);
        }
        Ok(())
    }
    /// No recursive backend read or token lock: fresh HTTP runs outside the
    /// local publication fence, while the SAME outer backend lease stays held.
    pub fn publish_and_complete<T>(
        &self,
        complete: impl FnOnce() -> Result<T, crate::Error>,
    ) -> Result<T, crate::Error> {
        let unavailable = || crate::Error::EditRecoveryUnavailable;
        self.session
            .fresh_readback(self.readback)
            .map_err(|_| unavailable())?;
        let remaining = self
            .session
            .remote
            .context
            .deadline
            .checked_duration_since(Instant::now())
            .ok_or_else(unavailable)?;
        let cancellation = CancellationToken::with_timeout(remaining);
        let permit = self
            .backend()
            .begin_scoped_publish(&cancellation)
            .map_err(|_| unavailable())?;
        self.atomic_current()?;
        let result = complete()?;
        self.atomic_current()?;
        drop(permit);
        self.session
            .fresh_readback(self.readback)
            .map_err(|_| unavailable())?;
        self.atomic_current()?;
        Ok(result)
    }
}

/// Borrowed live parent context for LOCAL capture only. No public constructor,
/// Clone or serialization; the lease/context cannot escape the callback.
#[cfg(any(windows, test))]
pub struct PlainFileCaptureParent<'lease> {
    backend: &'lease OpenCloudPlaceholderBackend,
    captured: CapturedDirectoryParent,
    components: Vec<String>,
    authorization: CapturedAuthorization,
    job: &'lease crate::StreamedRecoveryJob,
    owner_current: &'lease dyn Fn(CapturedAuthorization) -> bool,
}
#[cfg(any(windows, test))]
impl PlainFileCaptureParent<'_> {
    pub(crate) fn check_current(&self) -> Result<(), BackendError> {
        self.job.check()?;
        if !(self.owner_current)(self.authorization) {
            return Err(BackendError::Unavailable);
        }
        self.backend.ensure_active()
    }
    #[cfg(windows)]
    pub(crate) fn backend(&self) -> &OpenCloudPlaceholderBackend {
        self.backend
    }
    #[cfg(windows)]
    pub(crate) fn captured(&self) -> &CapturedDirectoryParent {
        &self.captured
    }
    #[cfg(windows)]
    pub(crate) fn components(&self) -> &[String] {
        &self.components
    }
    #[cfg(windows)]
    pub(crate) fn authorization(&self) -> CapturedAuthorization {
        self.authorization
    }
}
#[cfg(any(windows, test))]
impl OpenCloudPlaceholderBackend {
    /// HTTP discovery happens here, BEFORE the native-only callback. One lease
    /// spans discovery/callback; neither callback nor its native code may acquire
    /// another backend read or AccountState guard. Only local evidence returns.
    pub fn with_plain_file_capture_parent<T>(
        &self,
        root: crate::ConfiguredRootIdentity,
        components: &[&str],
        authorization: CapturedAuthorization,
        job: &crate::StreamedRecoveryJob,
        owner_current: &dyn Fn(CapturedAuthorization) -> bool,
        run: impl FnOnce(&PlainFileCaptureParent<'_>) -> T,
    ) -> Result<T, BackendError> {
        job.check()?;
        if !owner_current(authorization) {
            return Err(BackendError::Unavailable);
        }
        let original = job.clone();
        let metadata = CancellationToken::for_recovery_job_with_deadline(
            crate::StreamedRecoveryPolicy::default(),
            Some(job.deadline().min(Instant::now() + Duration::from_secs(30))),
        )
        .with_revocation_check(Arc::new(move || original.is_stopped()));
        let _lease = self
            .lease_gate
            .read()
            .map_err(|_| BackendError::Unavailable)?;
        if metadata.is_stopped() || !owner_current(authorization) {
            return Err(BackendError::Unavailable);
        }
        let captured = self.capture_namespace_parent_under_lease(
            components,
            root,
            authorization,
            metadata.cancellation(),
        )?;
        let parent = PlainFileCaptureParent {
            backend: self,
            captured,
            components: components.iter().map(|s| (*s).to_owned()).collect(),
            authorization,
            job,
            owner_current,
        };
        parent.check_current()?;
        let result = run(&parent);
        parent.check_current()?;
        Ok(result)
    }
}

#[cfg(any(windows, test))]
pub(crate) struct CapturedDirectoryParent {
    pub(crate) route: Vec<crate::PlaceholderChild>,
    pub(crate) identity: OpaqueIdentity,
    pub(crate) scope: crate::EditJournalScope,
    pub(crate) remote: RemoteEditBaseline,
    pub(crate) path: String,
    /// Fresh remote root-to-parent IDs from this original bounded capture.
    #[cfg(windows)]
    pub(crate) remote_ancestor_ids: Vec<String>,
}
#[derive(Clone, Copy, Eq, PartialEq)]
pub(super) enum ParentLookup {
    PreferHints,
    HintsOnly,
    ListingsOnly,
}
impl OpenCloudPlaceholderBackend {
    /// Resolve hints only through a freshly authenticated managed namespace.
    /// Each expected opaque directory identity is later checked on native pins.
    #[cfg(windows)]
    pub(crate) fn capture_namespace_parent(
        &self,
        components: &[&str],
        root: crate::ConfiguredRootIdentity,
        authorization: CapturedAuthorization,
    ) -> Result<CapturedDirectoryParent, BackendError> {
        let _lease = self
            .lease_gate
            .read()
            .map_err(|_| BackendError::Unavailable)?;
        let cancellation = CancellationToken::with_timeout(Duration::from_secs(30));
        self.capture_namespace_parent_under_lease(components, root, authorization, &cancellation)
    }
    #[cfg(any(windows, test))]
    pub(super) fn capture_namespace_parent_under_lease(
        &self,
        components: &[&str],
        root: crate::ConfiguredRootIdentity,
        authorization: CapturedAuthorization,
        cancellation: &CancellationToken,
    ) -> Result<CapturedDirectoryParent, BackendError> {
        self.capture_namespace_parent_under_lease_with_trace(
            components,
            root,
            authorization,
            cancellation,
            None,
        )
        .map(|(parent, _)| parent)
    }
    #[cfg(any(windows, test))]
    pub(super) fn capture_namespace_parent_under_lease_with_trace(
        &self,
        components: &[&str],
        root: crate::ConfiguredRootIdentity,
        authorization: CapturedAuthorization,
        cancellation: &CancellationToken,
        trace: Option<&PreparationTrace>,
    ) -> Result<(CapturedDirectoryParent, Vec<CloudSpace>), BackendError> {
        // Fast route from held bindings first; any refusal (including a stale
        // binding the fresh stat chain rejects) repeats the ORIGINAL capture
        // with server listings, which also refresh those bindings.
        let mut used_local = false;
        match self.capture_namespace_parent_inner(
            components,
            root,
            authorization,
            cancellation,
            trace,
            ParentLookup::PreferHints,
            &mut used_local,
        ) {
            Ok(captured) => captured.ok_or(BackendError::Unavailable),
            // Retry with listings ONLY when a local hint was used, and never
            // after cancellation, expiry or an authorization change.
            Err(_)
                if used_local
                    && !cancellation.is_cancelled()
                    && !cancellation.is_expired()
                    && authorization.token_generation == self.token_generation =>
            {
                self.capture_namespace_parent_inner(
                    components,
                    root,
                    authorization,
                    cancellation,
                    trace,
                    ParentLookup::ListingsOnly,
                    &mut used_local,
                )?
                .ok_or(BackendError::Unavailable)
            }
            Err(error) => Err(error),
        }
    }

    #[allow(
        clippy::too_many_arguments,
        reason = "Keep authorization, cancellation and per-attempt lookup state explicit"
    )]
    pub(super) fn capture_namespace_parent_inner(
        &self,
        components: &[&str],
        root: crate::ConfiguredRootIdentity,
        authorization: CapturedAuthorization,
        cancellation: &CancellationToken,
        trace: Option<&PreparationTrace>,
        lookup: ParentLookup,
        used_local: &mut bool,
    ) -> Result<Option<(CapturedDirectoryParent, Vec<CloudSpace>)>, BackendError> {
        let allow_local = lookup != ParentLookup::ListingsOnly;
        preparation_stage(trace, PreparationStage::Current);
        // The cached vault delete callback has its own exact encrypted route.
        // An ordinary namespace parent must never be promoted from a cached
        // catalogue into a live Personal/Spaces mutation authority.
        if self.is_cached_only() {
            return Err(BackendError::Unavailable);
        }
        self.ensure_active()?;
        preparation_stage(trace, PreparationStage::ParentRoute);
        if components.is_empty() || components.len() > 256 {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::Current);
        if authorization.agent_generation == 0
            || authorization.token_generation != self.token_generation
        {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::Catalog);
        let catalog = self
            .catalog_scope_snapshot()?
            .ok_or(BackendError::Unavailable)?;
        if catalog.local_root() != root {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::ParentRoute);
        let mut identity = {
            let state = self.state.lock().map_err(|_| BackendError::Unavailable)?;
            let mut roots = state.namespace_directories.iter().filter_map(|(id, kind)|
                matches!(kind, NamespaceDirectory::Root { account_id, .. } if account_id == self.scope.account_id()).then_some(*id));
            let selected = roots.next().ok_or(BackendError::Unavailable)?;
            if roots.next().is_some() {
                return Err(BackendError::Unavailable);
            }
            selected
        };
        let mut route = Vec::with_capacity(components.len());
        let mut ancestor_bindings = Vec::with_capacity(components.len());
        let mut steps = Vec::with_capacity(components.len());
        // Space-name level resolved from a remembered hint (not a listing):
        // re-proved below against the same fresh Graph set the listing uses.
        let mut hinted_space_name: Option<String> = None;
        for component in components {
            preparation_stage(trace, PreparationStage::Job);
            if cancellation.is_cancelled() || cancellation.is_expired() {
                return Err(BackendError::Unavailable);
            }
            preparation_stage(trace, PreparationStage::ParentRoute);
            // Route hint only: under a REAL remote directory, resolve the child
            // from the exact (space, root, parent-path/component) binding this
            // process already holds, when exactly one exists. It authorizes
            // nothing: every ancestor binding is re-qualified below against
            // a fresh per-create stat chain by path (id, path, kind,
            // encryption, writable, ETag), and the native pin then checks
            // each route identity against the on-disk placeholders. A stale
            // or renamed ancestor fails there exactly as a listing miss would.
            // Virtual levels (account root, Spaces) and any miss/ambiguity use
            // the original server listing.
            let local = if !allow_local {
                None
            } else {
                let state = self.state.lock().map_err(|_| BackendError::Unavailable)?;
                state.directories.get(&identity).and_then(|parent| {
                    let path = if parent.path == "/" {
                        format!("/{component}")
                    } else {
                        format!("{}/{component}", parent.path)
                    };
                    let mut matches = state.directories.iter().filter(|(id, binding)| {
                        binding.space_id == parent.space_id
                            && binding.root_resource_id == parent.root_resource_id
                            && binding.path == path
                            && !binding.remote_id.is_empty()
                            && !state.namespace_directories.contains_key(id)
                    });
                    let first = matches.next().map(|(id, _)| *id);
                    if matches.next().is_some() {
                        None
                    } else {
                        first
                    }
                })
            };
            // Second hint source (covers the virtual account-root / Spaces
            // levels): the exact child this process resolved under the same
            // parent in an earlier fully QUALIFIED capture. Same hint-only
            // rules: requalified below and by the native pin.
            let remembered = if allow_local && local.is_none() {
                route_hint_get(self.scope.account_id(), &identity, component)
            } else {
                None
            };
            let child = if let Some(child) = remembered {
                *used_local = true;
                if matches!(
                    self.state
                        .lock()
                        .map_err(|_| BackendError::Unavailable)?
                        .namespace_directories
                        .get(&identity),
                    Some(NamespaceDirectory::Spaces { .. })
                ) {
                    hinted_space_name = Some((*component).to_owned());
                }
                child
            } else if let Some(local) = local {
                *used_local = true;
                crate::PlaceholderChild {
                    name: (*component).to_owned(),
                    identity: local.as_bytes().to_vec(),
                    metadata: crate::PlaceholderMetadata {
                        is_directory: true,
                        length: 0,
                    },
                    last_write_time: 0,
                }
            } else {
                // Enumerating a miss can publish durable identity bindings.
                // The parallel lookup must return to its owner first.
                if lookup == ParentLookup::HintsOnly {
                    return Ok(None);
                }
                let namespace = self
                    .state
                    .lock()
                    .map_err(|_| BackendError::Unavailable)?
                    .namespace_directories
                    .get(&identity)
                    .cloned();
                let children = match namespace {
                    Some(namespace @ NamespaceDirectory::Spaces { .. }) => self
                        .enumerate_namespace_for_parent(namespace, cancellation, Some(component))?,
                    _ => self.enumerate_scoped(identity.as_bytes(), cancellation)?,
                };
                children
                    .into_iter()
                    .find(|child| child.name == *component && child.metadata.is_directory)
                    .ok_or(BackendError::NotFound)?
            };
            let parent_identity = identity;
            identity = OpaqueIdentity(
                child
                    .identity
                    .as_slice()
                    .try_into()
                    .map_err(|_| BackendError::Unavailable)?,
            );
            // Listings may legitimately fall back to cached entries. Retain
            // their expected bindings now, then qualify every remote ancestor
            // below with fresh stats under the ORIGINAL request context.
            if let Some(binding) = self
                .state
                .lock()
                .map_err(|_| BackendError::Unavailable)?
                .directories
                .get(&identity)
                .cloned()
            {
                ancestor_bindings.push(binding);
            }
            steps.push((parent_identity, (*component).to_owned(), child.clone()));
            route.push(child);
        }
        preparation_stage(trace, PreparationStage::ParentLookup);
        let parent = self
            .state
            .lock()
            .map_err(|_| BackendError::Unavailable)?
            .directories
            .get(&identity)
            .cloned()
            .ok_or(BackendError::Unavailable)?;
        preparation_stage(trace, PreparationStage::ParentOrdinary);
        self.ensure_ordinary_location(&parent.space_id, &parent.path)?;
        let context = RangeReadContext {
            deadline: cancellation.deadline(),
            token_generation: self.token_generation,
        };
        preparation_stage(trace, PreparationStage::ParentRootStat);
        // Retain only this invocation's fresh Graph route. Every metadata
        // observation below still freshly walks its ordinary DAV ancestry;
        // no root, permission or encryption result is cached across calls.
        let spaces = self.client.spaces_with_context(context).map_err(|error| {
            if let Some(trace) = trace {
                trace.cloud(error.kind);
            }
            BackendError::Unavailable
        })?;
        let selected = spaces
            .iter()
            .find(|space| space.id == parent.space_id)
            .ok_or_else(|| {
                if let Some(trace) = trace {
                    trace.cloud(ErrorKind::NotFound);
                }
                BackendError::Unavailable
            })?;
        // A hinted Space-name component must still be exactly how the
        // namespace listing would name THIS Space in the fresh Graph set
        // (unique sanitized base name; any collision is not reproducible and
        // counts as a miss). Mismatch = hint miss: the caller's listing pass
        // decides, exactly as without hints.
        if let Some(name) = hinted_space_name.as_deref()
            && super::unique_space_parent_target(&spaces, name).map(|space| &space.id)
                != Some(&parent.space_id)
        {
            return Err(BackendError::Unavailable);
        }
        // Read every distinct path afresh once during this capture.
        // The chain does not survive into preflight, send or refresh.
        let ancestry = self
            .client
            .stat_discovered_ordinary_directory_chain_with_context(selected, &parent.path, context)
            .map_err(|error| {
                if let Some(trace) = trace {
                    trace.cloud(error.kind);
                }
                BackendError::Unavailable
            })?;
        preparation_stage(trace, PreparationStage::ParentStat);
        let root_entry = ancestry.first().ok_or(BackendError::Unavailable)?;
        let entry = ancestry.last().ok_or(BackendError::Unavailable)?;
        // Preserve the original root/parent validation order and conditions;
        // fixed diagnostic stages never record metadata values.
        preparation_stage(trace, PreparationStage::RootIdentity);
        if root_entry.id != parent.root_resource_id || root_entry.path != "/" {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::RootEncryption);
        if root_entry.encrypted {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::RootWritable);
        if !root_entry.writable {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::RootKind);
        if !root_entry.directory {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::ParentIdentity);
        if entry.id != parent.remote_id || entry.path != parent.path {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::ParentEncryption);
        if entry.encrypted {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::ParentKind);
        if !entry.directory {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::ParentWritable);
        if !entry.writable {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(
            trace,
            if parent.path == "/" {
                PreparationStage::RootParentEtag
            } else {
                PreparationStage::ParentEtag
            },
        );
        if !strong(&entry.etag) {
            return Err(BackendError::Unavailable);
        }
        let prefix = match components.first().copied() {
            Some("Personal") => 1,
            Some("Spaces") if components.len() >= 2 => 2,
            _ => return Err(BackendError::Unavailable),
        };
        if ancestor_bindings.len() != components.len() - prefix + 1
            || ancestry.len() != ancestor_bindings.len()
            || parent.path != format!("/{}", components[prefix..].join("/"))
        {
            return Err(BackendError::Unavailable);
        }
        let mut remote_ancestor_ids = Vec::with_capacity(ancestor_bindings.len());
        for (depth, (binding, ancestor)) in ancestor_bindings.iter().zip(&ancestry).enumerate() {
            self.ensure_active()?;
            if cancellation.is_cancelled() || cancellation.is_expired() {
                return Err(BackendError::Unavailable);
            }
            let expected_path = format!("/{}", components[prefix..prefix + depth].join("/"));
            if binding.space_id != parent.space_id
                || binding.root_resource_id != root_entry.id
                || binding.path != expected_path
                || binding.remote_id.is_empty()
                || remote_ancestor_ids.contains(&binding.remote_id)
            {
                return Err(BackendError::Unavailable);
            }
            if depth == 0 {
                if binding.remote_id != root_entry.id {
                    return Err(BackendError::Unavailable);
                }
            } else if depth + 1 == ancestor_bindings.len() {
                if binding.remote_id != entry.id {
                    return Err(BackendError::Unavailable);
                }
            } else {
                self.ensure_ordinary_location(&parent.space_id, &binding.path)?;
                if ancestor.id != binding.remote_id
                    || ancestor.path != binding.path
                    || !ancestor.directory
                    || ancestor.encrypted
                    || !ancestor.writable
                {
                    return Err(BackendError::Unavailable);
                }
            }
            remote_ancestor_ids.push(binding.remote_id.clone());
        }
        if cancellation.is_cancelled()
            || cancellation.is_expired()
            || remote_ancestor_ids.last() != Some(&entry.id)
        {
            return Err(BackendError::Unavailable);
        }
        // Fully qualified: remember each step as a future route HINT only.
        if lookup != ParentLookup::HintsOnly {
            for (parent, name, child) in steps {
                route_hint_put(self.scope.account_id(), &parent, name, child);
            }
        }
        preparation_stage(trace, PreparationStage::Current);
        self.ensure_active()?;
        Ok(Some((
            CapturedDirectoryParent {
                path: parent.path,
                #[cfg(windows)]
                remote_ancestor_ids,
                route,
                identity,
                scope: crate::EditJournalScope {
                    profile_id: self.scope.profile_id().into(),
                    account_subject: self.scope.account_id().into(),
                    server_origin: self.scope.server_origin().into(),
                    space_id: parent.space_id,
                    root_resource_id: parent.root_resource_id,
                    root_volume_serial: root.volume_serial,
                    root_file_index: root.file_index,
                },
                remote: RemoteEditBaseline {
                    resource_id: entry.id.clone(),
                    etag: entry.etag.clone(),
                    byte_len: 0,
                },
            },
            spaces,
        )))
    }
}

/// Owned SDK-only directory context. No native pin, journal or backend lease.
#[cfg(windows)]
pub(crate) struct OwnedDirectorySession {
    pub(crate) captured: CapturedDirectoryParent,
    backend: Arc<OpenCloudPlaceholderBackend>,
    catalog: Arc<dyn ProviderIdentityCatalog>,
    catalog_scope: ProviderIdentityCatalogScope,
    auth: CapturedAuthorization,
    job: crate::StreamedRecoveryJob,
    current: Arc<dyn Fn(CapturedAuthorization) -> bool + Send + Sync>,
}
#[cfg(windows)]
pub(crate) enum OwnedDirectorySend {
    Verified(Box<NamespaceDestinationReport>),
    Rejected(CloudError),
    Uncertain,
}
#[cfg(windows)]
pub(crate) struct RefreshedDirectory {
    report: Box<NamespaceDestinationReport>,
}
#[cfg(windows)]
impl OwnedDirectorySession {
    /// Mint only from this original SDK-verified parent, which is retained
    /// through directory send/publication. The token grants no native custody.
    #[allow(dead_code)] // Scope-only callers retain the conservative health policy.
    pub(crate) fn fresh_create_space(&self) -> Result<crate::FreshCreateSpace, BackendError> {
        self.check()?;
        let space = crate::FreshCreateSpace::from_verified_scope(self.captured.scope.clone());
        self.check()?;
        Ok(space)
    }
    pub(crate) fn fresh_create_space_for_child(
        &self,
        original_components: &[String],
        name: &str,
    ) -> Result<crate::FreshCreateSpace, BackendError> {
        self.check()?;
        let components: Vec<_> = original_components.iter().map(String::as_str).collect();
        let prefix = match components.first().copied() {
            Some("Personal") => 1,
            Some("Spaces") if components.len() >= 2 => 2,
            _ => return Err(BackendError::Unavailable),
        };
        if !valid_windows_component(name)
            || crate::personal_create_relative(&components, name).is_none()
            || self.captured.path != format!("/{}", components[prefix..].join("/"))
            || self.captured.route.len() != original_components.len()
            || !self
                .captured
                .route
                .iter()
                .zip(original_components)
                .all(|(child, component)| child.name == *component)
        {
            return Err(BackendError::Unavailable);
        }
        let target = crate::fresh_create_target::FreshCreateTarget::from_verified_parent(
            &self.captured.path,
            &self.captured.remote.resource_id,
            name,
            crate::fresh_create_target::FreshCreateTargetKind::Directory,
        )
        .and_then(|target| {
            target.with_verified_parent_ancestry(
                &self.captured.scope.root_resource_id,
                &self.captured.remote_ancestor_ids,
            )
        })
        .ok_or(BackendError::Unavailable)?;
        let space =
            crate::FreshCreateSpace::from_verified_target(self.captured.scope.clone(), target);
        self.check()?;
        Ok(space)
    }
    #[allow(dead_code)] // Retain the original untraced SDK entrypoint.
    pub(crate) fn prepare(
        backend: Arc<OpenCloudPlaceholderBackend>,
        components: &[&str],
        root: crate::ConfiguredRootIdentity,
        auth: CapturedAuthorization,
        job: crate::StreamedRecoveryJob,
        current: Arc<dyn Fn(CapturedAuthorization) -> bool + Send + Sync>,
    ) -> Result<Self, BackendError> {
        Self::prepare_with_trace(backend, components, root, auth, job, current, None)
    }
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn prepare_traced(
        backend: Arc<OpenCloudPlaceholderBackend>,
        components: &[&str],
        root: crate::ConfiguredRootIdentity,
        auth: CapturedAuthorization,
        job: crate::StreamedRecoveryJob,
        current: Arc<dyn Fn(CapturedAuthorization) -> bool + Send + Sync>,
        trace: &PreparationTrace,
    ) -> Result<Self, BackendError> {
        Self::prepare_with_trace(backend, components, root, auth, job, current, Some(trace))
    }
    #[allow(clippy::too_many_arguments)]
    fn prepare_with_trace(
        backend: Arc<OpenCloudPlaceholderBackend>,
        components: &[&str],
        root: crate::ConfiguredRootIdentity,
        auth: CapturedAuthorization,
        job: crate::StreamedRecoveryJob,
        current: Arc<dyn Fn(CapturedAuthorization) -> bool + Send + Sync>,
        trace: Option<&PreparationTrace>,
    ) -> Result<Self, BackendError> {
        preparation_stage(trace, PreparationStage::Job);
        job.check()?;
        preparation_stage(trace, PreparationStage::ParentRoute);
        if crate::personal_create_relative(components, "probe").is_none() {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::Current);
        if !(current)(auth) {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::Catalog);
        let catalog = backend
            .identity_catalog
            .clone()
            .ok_or(BackendError::Unavailable)?;
        let catalog_scope = backend
            .catalog_scope_snapshot()?
            .ok_or(BackendError::Unavailable)?;
        if catalog_scope.local_root() != root {
            return Err(BackendError::Unavailable);
        }
        // Original deadline; no new cancellation epoch. No outer read lease spans
        // metadata: discovery itself takes only short state locks and checks the
        // original token/context; all observations are revalidated by the owner.
        preparation_stage(trace, PreparationStage::AccountRoot);
        match trace {
            Some(trace) => backend.validate_namespace_scope_traced(
                backend.scope.account_id(),
                catalog_scope.personal_space_id(),
                catalog_scope.personal_root_resource_id(),
                job.deadline(),
                trace,
            ),
            None => backend.validate_namespace_scope(
                backend.scope.account_id(),
                catalog_scope.personal_space_id(),
                catalog_scope.personal_root_resource_id(),
                job.deadline(),
            ),
        }?;
        let (captured, discovery) = backend.capture_namespace_parent_under_lease_with_trace(
            components,
            root,
            auth,
            job.cancellation(),
            trace,
        )?;
        let result = Self {
            captured,
            backend,
            catalog,
            catalog_scope,
            auth,
            job,
            current,
        };
        preparation_stage(trace, PreparationStage::Current);
        result.check()?;
        preparation_stage(trace, PreparationStage::TargetQualification);
        let metadata = result.job.cancellation().bounded_request();
        qualify_create_from_discovery(
            &result.backend,
            &result.captured.scope,
            &components
                .iter()
                .map(|part| (*part).to_owned())
                .collect::<Vec<_>>(),
            RangeReadContext {
                deadline: metadata.deadline(),
                token_generation: auth.token_generation,
            },
            trace,
            Some(&discovery),
        )
        .map_err(|_| BackendError::Unavailable)?;
        preparation_stage(trace, PreparationStage::Current);
        result.check()?;
        Ok(result)
    }
    pub(crate) fn check(&self) -> Result<(), BackendError> {
        self.job.check()?;
        if !(self.current)(self.auth)
            || self.auth.token_generation != self.backend.token_generation
            || self
                .backend
                .identity_catalog
                .as_ref()
                .is_none_or(|c| !Arc::ptr_eq(c, &self.catalog))
            || !self
                .backend
                .client
                .provider_generation_is_current(self.auth.token_generation)
        {
            return Err(BackendError::Unavailable);
        }
        self.backend.ensure_active()
    }
    pub(crate) fn original_backend(&self, backend: &Arc<OpenCloudPlaceholderBackend>) -> bool {
        Arc::ptr_eq(&self.backend, backend)
    }
    fn live<'a>(&'a self, intent: &NamespaceIntent) -> Result<LiveDirectoryCreate<'a>, CloudError> {
        self.check().map_err(|_| refusal(ErrorKind::Unauthorized))?;
        let NamespaceOperation::CreateDirectory { destination } = &intent.operation else {
            return Err(refusal(ErrorKind::Conflict));
        };
        if destination.parent.scope != self.captured.scope
            || destination.parent.authorization != self.auth
            || destination.parent.remote != self.captured.remote
        {
            return Err(refusal(ErrorKind::Conflict));
        }
        let path = format!(
            "{}/{}",
            self.captured.path.trim_end_matches('/'),
            destination.name
        );
        if !valid_remote_path(
            &self.captured.scope.space_id,
            &self.captured.scope.root_resource_id,
            &path,
            false,
        ) {
            return Err(refusal(ErrorKind::Conflict));
        }
        let job = self.job.clone();
        Ok(LiveDirectoryCreate {
            backend: &self.backend,
            intent: intent.clone(),
            parent: DirectoryBinding {
                space_id: self.captured.scope.space_id.clone(),
                root_resource_id: self.captured.scope.root_resource_id.clone(),
                path: self.captured.path.clone(),
                remote_id: self.captured.remote.resource_id.clone(),
            },
            path,
            root_path: "/".into(),
            context: RangeReadContext {
                deadline: self.job.deadline(),
                token_generation: self.auth.token_generation,
            },
            owner_current: self.current.as_ref(),
            attempted: Cell::new(false),
            created: Cell::new(false),
            observed: RefCell::new(None),
            cancelled: Arc::new(move || job.is_stopped()),
        })
    }
    pub(crate) fn preflight(&self, intent: &NamespaceIntent) -> Result<(), CloudError> {
        self.live(intent)?.preflight(intent)
    }
    pub(crate) fn send(&self, dispatch: &DirectoryCreateDispatch<'_>) -> OwnedDirectorySend {
        let remote = match self.live(dispatch.intent()) {
            Ok(remote) => remote,
            Err(error) => return OwnedDirectorySend::Rejected(error),
        };
        match remote.create(dispatch) {
            Err(error) | Ok(DirectoryCreateResponse::Rejected(error)) => {
                OwnedDirectorySend::Rejected(error)
            }
            Ok(DirectoryCreateResponse::Uncertain(_)) => OwnedDirectorySend::Uncertain,
            Ok(DirectoryCreateResponse::Created) => match remote.observe(dispatch.intent()) {
                Ok(report) => OwnedDirectorySend::Verified(Box::new(report)),
                Err(_) => OwnedDirectorySend::Uncertain,
            },
        }
    }
    /// Diagnostic observation of the original total job budget only.
    /// It grants no authority and never starts or extends a deadline.
    pub(crate) fn original_budget_remaining(&self) -> Option<Duration> {
        self.job.cancellation().remaining()
    }
    pub(crate) fn refresh(
        &self,
        intent: &NamespaceIntent,
        report: &NamespaceDestinationReport,
    ) -> Result<RefreshedDirectory, BackendError> {
        let latest = self
            .live(intent)
            .map_err(|_| BackendError::Unavailable)?
            .observe(intent)
            .map_err(|_| BackendError::Unavailable)?;
        self.check()?;
        if &latest != report {
            return Err(BackendError::Unavailable);
        }
        Ok(RefreshedDirectory {
            report: Box::new(latest),
        })
    }
    /// Only local catalog/native work spans the original publication fence.
    pub(crate) fn publish<T>(
        &self,
        proof: &RefreshedDirectory,
        run: impl FnOnce(&[u8; 16]) -> Result<T, crate::Error>,
    ) -> Result<T, crate::Error> {
        let unavailable = || crate::Error::EditRecoveryUnavailable;
        let refuse = |step: &'static str| {
            completion_note(step);
            crate::Error::EditRecoveryUnavailable
        };
        self.check()
            .map_err(|_| refuse("dir_publish_not_current"))?;
        let report = &proof.report;
        if report.destination.parent.scope != self.captured.scope
            || report.destination.parent.remote != self.captured.remote
        {
            return Err(refuse("dir_publish_report_parent"));
        }
        let scope = &self.captured.scope;
        let path = format!(
            "{}/{}",
            self.captured.path.trim_end_matches('/'),
            report.destination.name
        );
        let identity = binding_identity(
            &self.catalog_scope,
            "directory",
            &[
                &scope.space_id,
                &scope.root_resource_id,
                &path,
                &report.remote.resource_id,
            ],
        );
        let _permit = self
            .backend
            .begin_scoped_publish(self.job.cancellation())
            .map_err(|_| refuse("dir_publish_gate"))?;
        self.check()
            .map_err(|_| refuse("dir_publish_not_current"))?;
        // Readiness, not a settle delay: a concurrent SDK worker or callback
        // may hold the catalog mutex for a moment. Wait for it, bounded by
        // this operation's own original cancellation/deadline, instead of
        // failing the verified folder (nothing has been changed yet).
        let mut state = lock_state_bounded(&self.backend.state, self.job.cancellation())
            .ok_or_else(|| {
                completion_note("dir_publish_catalog_lock");
                unavailable()
            })?;
        let composite = composite_root_identity(
            &self.backend.scope,
            self.catalog_scope.personal_space_id(),
            self.catalog_scope.personal_root_resource_id(),
        );
        if !matches!(state.namespace_directories.get(&composite), Some(NamespaceDirectory::Root { account_id, personal_space_id, personal_root_id }) if account_id == self.backend.scope.account_id() && personal_space_id == self.catalog_scope.personal_space_id() && personal_root_id == self.catalog_scope.personal_root_resource_id())
        {
            return Err(refuse("dir_publish_account_root"));
        }
        if state
            .directories
            .get(&self.captured.identity)
            .is_none_or(|parent| {
                parent.space_id != scope.space_id
                    || parent.root_resource_id != scope.root_resource_id
                    || parent.path != self.captured.path
                    || parent.remote_id != self.captured.remote.resource_id
            })
        {
            return Err(refuse("dir_publish_parent_binding"));
        }
        if state.files.contains_key(&identity)
            || state.namespace_directories.contains_key(&identity)
        {
            return Err(refuse("dir_publish_identity_kind"));
        }
        // The identity is a pure function of (catalog, space, root, path,
        // VERIFIED remote id). A concurrent listing of the parent may already
        // have bound exactly this verified folder: that exact binding is what
        // this publication would write, so it is accepted as already bound.
        // Any OTHER binding at this path (or this identity bound differently)
        // still refuses.
        let already_bound = state.directories.get(&identity).is_some_and(|prior| {
            prior.space_id == scope.space_id
                && prior.root_resource_id == scope.root_resource_id
                && prior.path == path
                && prior.remote_id == report.remote.resource_id
        });
        if state.directories.iter().any(|(key, prior)| {
            (*key == identity && !already_bound)
                || (*key != identity && prior.space_id == scope.space_id && prior.path == path)
        }) {
            return Err(refuse("dir_publish_binding_conflict"));
        }
        if !already_bound {
            if binding_count(&state) >= MAX_IDENTITY_CATALOG_ENTRIES {
                return Err(refuse("dir_publish_catalog_full"));
            }
            // Bounded readiness for a transiently busy protected catalog
            // (e.g. a concurrent commit holding the store), within this
            // operation's own cancellation/deadline. The write is an exact
            // idempotent upsert of the same binding.
            let binding = ProviderIdentityBinding::Directory {
                identity: *identity.as_bytes(),
                space_id: scope.space_id.clone(),
                root_resource_id: scope.root_resource_id.clone(),
                path: path.clone(),
                remote_id: report.remote.resource_id.clone(),
            };
            let cap = std::time::Instant::now() + std::time::Duration::from_secs(5);
            loop {
                match self
                    .backend
                    .upsert_identity_binding(&self.catalog_scope, &binding)
                {
                    Ok(_) => break,
                    Err(_)
                        if std::time::Instant::now() < cap
                            && !self.job.cancellation().is_cancelled()
                            && !self.job.cancellation().is_expired() =>
                    {
                        std::thread::sleep(std::time::Duration::from_millis(50));
                    }
                    Err(_) => return Err(refuse("dir_publish_catalog_persist")),
                }
            }
            state.directories.insert(
                identity,
                DirectoryBinding {
                    space_id: scope.space_id.clone(),
                    root_resource_id: scope.root_resource_id.clone(),
                    path,
                    remote_id: report.remote.resource_id.clone(),
                },
            );
        }
        self.check()
            .map_err(|_| refuse("dir_publish_not_current"))?;
        let result = run(identity.as_bytes())?;
        self.check()
            .map_err(|_| refuse("dir_publish_not_current_after"))?;
        let _ = unavailable;
        Ok(result)
    }
}

/// Fixed-label native completion diagnostic (packed_diagnostics).
fn completion_note(label: &'static str) {
    #[cfg(windows)]
    crate::recovery_pack_runtime::native_note(label, None);
    #[cfg(not(windows))]
    let _ = label;
}

/// Acquire the backend catalog mutex, waiting while another thread holds it,
/// bounded by the caller's own original cancellation/deadline. None means
/// cancelled, expired or poisoned: the caller fails exactly as before.
pub(super) fn lock_state_bounded<'a, T>(
    mutex: &'a std::sync::Mutex<T>,
    cancellation: &CancellationToken,
) -> Option<std::sync::MutexGuard<'a, T>> {
    // Momentary holders only: also capped well below any original deadline.
    let cap = std::time::Instant::now() + std::time::Duration::from_secs(2);
    loop {
        match mutex.try_lock() {
            Ok(guard) => return Some(guard),
            Err(std::sync::TryLockError::WouldBlock) => {
                if cancellation.is_cancelled()
                    || cancellation.is_expired()
                    || std::time::Instant::now() >= cap
                {
                    return None;
                }
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            Err(std::sync::TryLockError::Poisoned(_)) => return None,
        }
    }
}

/// Process-wide route HINTS from fully qualified captures, keyed by account,
/// parent identity and exact component. Never authority: every use is
/// requalified by the fresh stat chain and the native pin, and a refusal
/// after a hint retries with server listings. Bounded; cleared when full.
type RouteHintKey = (String, [u8; 16], String);
static ROUTE_HINTS: std::sync::Mutex<
    Option<std::collections::HashMap<RouteHintKey, crate::PlaceholderChild>>,
> = std::sync::Mutex::new(None);
const MAX_ROUTE_HINTS: usize = 8192;

fn route_hint_get(
    account: &str,
    parent: &OpaqueIdentity,
    name: &str,
) -> Option<crate::PlaceholderChild> {
    let hints = ROUTE_HINTS.lock().ok()?;
    hints
        .as_ref()?
        .get(&(account.to_owned(), *parent.as_bytes(), name.to_owned()))
        .cloned()
}

fn route_hint_put(
    account: &str,
    parent: &OpaqueIdentity,
    name: String,
    child: crate::PlaceholderChild,
) {
    if let Ok(mut hints) = ROUTE_HINTS.lock() {
        let map = hints.get_or_insert_with(std::collections::HashMap::new);
        if map.len() >= MAX_ROUTE_HINTS {
            map.clear();
        }
        map.insert((account.to_owned(), *parent.as_bytes(), name), child);
    }
}
