//! One explicit create attempt; remote facts never authorize native completion.
use super::namespace::preparation_stage;
use super::*;
use crate::creation_preparation::{Stage as PreparationStage, Trace as PreparationTrace};
use crate::namespace_intent::{
    CapturedAuthorization, NamespaceDestinationReport, NamespaceIntent, NamespaceOperation,
};
use crate::streamed_store::namespace_file_store::VerifiedFileJoin;
use raiun_core::backend::CloudError;

#[path = "file_create_continuation.rs"]
pub(crate) mod continuation;

pub(crate) type Current = Arc<dyn Fn(CapturedAuthorization) -> bool + Send + Sync>;
#[cfg_attr(
    windows,
    expect(
        clippy::large_enum_variant,
        reason = "Preserve the existing by-value ownership and allocation behavior for this bounded operation"
    )
)]
pub(crate) enum FileDiscovery {
    Qualified(Admission),
    NeedsListing(PendingListing),
}

pub(crate) struct PendingListing {
    metadata: crate::CancellationToken,
    lookup: namespace::ParentLookup,
}

pub(crate) struct Admission {
    pub(crate) parent: namespace::CapturedDirectoryParent,
    parent_components: Vec<String>,
    catalog: Arc<dyn ProviderIdentityCatalog>,
    catalog_scope: ProviderIdentityCatalogScope,
    auth: CapturedAuthorization,
    job: crate::StreamedRecoveryJob,
    current: Current,
    attempted: bool,
    /// Set only when the server DEFINITELY refused the create PUT itself.
    refusal: Option<RemoteCreateRefusal>,
    backend: std::sync::Weak<OpenCloudPlaceholderBackend>,
}

/// A definite server refusal of the create PUT: the SDK requires HTTP 201
/// for success, the request is `If-None-Match: *` plus a tagged `If`
/// precondition, and each of these statuses is a final answer to THAT
/// request that it was not performed (RFC 9110/4918 semantics), so this
/// request created nothing. Only statuses received for the PUT itself
/// (phase `put`) qualify; anything after a 201 is a verification failure.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum RemoteCreateRefusal {
    /// 507 Insufficient Storage / 413 Content Too Large: no space for it.
    StorageFull,
    /// 412 (precondition evaluated before any write), 423 Locked,
    /// 425 Too Early, 429 Too Many Requests: refused, not now.
    NotNow,
}
impl RemoteCreateRefusal {
    pub(crate) fn classify(phase: &str, status: Option<u16>) -> Option<Self> {
        if phase != "put" {
            return None;
        }
        match status? {
            507 | 413 => Some(Self::StorageFull),
            412 | 423 | 425 | 429 => Some(Self::NotNow),
            _ => None,
        }
    }
}
impl Admission {
    /// The definite refusal recorded by the last `send`, if any.
    pub(crate) fn remote_refusal(&self) -> Option<RemoteCreateRefusal> {
        self.refusal
    }
    /// This token describes only the exact freshly verified parent used by
    /// this admission. It is never selected from an event or caller scope.
    #[allow(dead_code)] // Scope-only callers retain the conservative health policy.
    pub(crate) fn fresh_create_space(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
    ) -> Result<crate::FreshCreateSpace, BackendError> {
        self.check(backend)?;
        let space = crate::FreshCreateSpace::from_verified_scope(self.parent.scope.clone());
        self.check(backend)?;
        Ok(space)
    }
    pub(crate) fn fresh_create_space_for_child(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        name: &str,
    ) -> Result<crate::FreshCreateSpace, BackendError> {
        self.check(backend)?;
        if !valid_windows_component(name) {
            return Err(BackendError::Unavailable);
        }
        let target = crate::fresh_create_target::FreshCreateTarget::from_verified_parent(
            &self.parent.path,
            &self.parent.remote.resource_id,
            name,
            crate::fresh_create_target::FreshCreateTargetKind::File,
        )
        .and_then(|target| {
            target.with_verified_parent_ancestry(
                &self.parent.scope.root_resource_id,
                &self.parent.remote_ancestor_ids,
            )
        })
        .ok_or(BackendError::Unavailable)?;
        let space =
            crate::FreshCreateSpace::from_verified_target(self.parent.scope.clone(), target);
        self.check(backend)?;
        Ok(space)
    }
    fn child_path(&self, leaf: &str) -> Result<String, BackendError> {
        let components: Vec<_> = self.parent_components.iter().map(String::as_str).collect();
        let relative =
            crate::personal_create_relative(&components, leaf).ok_or(BackendError::Unavailable)?;
        Ok(format!("/{relative}"))
    }
    // HTTP only in worker metadata phases, never under native/catalog publication.
    fn qualify_target(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
    ) -> Result<(), BackendError> {
        self.qualify_target_with_trace(backend, None, None)
    }
    fn qualify_target_with_trace(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        trace: Option<&PreparationTrace>,
        discovery: Option<&[raiun_core::backend::CloudSpace]>,
    ) -> Result<(), BackendError> {
        preparation_stage(trace, PreparationStage::Current);
        self.check(backend)?;
        let metadata = self.job.cancellation().bounded_request();
        namespace::qualify_create_from_discovery(
            backend,
            &self.parent.scope,
            &self.parent_components,
            RangeReadContext {
                deadline: metadata.deadline(),
                token_generation: self.auth.token_generation,
            },
            trace,
            discovery,
        )
        .map_err(|error| backend.reject_cached_cloud_error(error))?;
        preparation_stage(trace, PreparationStage::Current);
        self.check(backend)
    }
    pub(crate) fn capture_job(&self) -> crate::StreamedRecoveryJob {
        self.job.clone()
    }
    pub(crate) fn persist(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        lease: &mut crate::streamed_store::namespace_file_store::FileCreateLease,
        proof: &VerifiedCreateReadback,
    ) -> Result<(), BackendError> {
        self.check(backend)?;
        lease
            .record_remote_verified(proof)
            .map_err(|_| BackendError::Unavailable)?;
        self.check(backend)
    }
    pub(crate) fn refresh(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        proof: VerifiedCreateReadback,
    ) -> Result<RefreshedCreateReadback, BackendError> {
        let unavailable = || BackendError::Unavailable;
        self.check(backend).map_err(|_| BackendError::Unavailable)?;
        let report = proof
            .report_for(&proof.intent)
            .map_err(|_| BackendError::Unavailable)?;
        if report.destination.parent.scope != self.parent.scope
            || report.destination.parent.authorization != self.auth
            || report.destination.parent.remote != self.parent.remote
        {
            return Err(unavailable());
        }
        let scope = &self.parent.scope;
        let path = self.child_path(&report.destination.name)?;
        // Refresh the exact historical readback tuple before entering the local
        // publication fence. This is bounded metadata observation, not remote CAS.
        let metadata = self.job.cancellation().bounded_request();
        let context = RangeReadContext {
            deadline: metadata.deadline(),
            token_generation: self.auth.token_generation,
        };
        let mut requalified = false;
        let observed = if self.parent.path != "/" && !path.contains(['?', '#']) {
            let route = namespace::discover_create_walk_route(
                backend,
                scope,
                &self.parent_components,
                context,
            )
            .map_err(|error| backend.reject_cached_cloud_error(error))?;
            self.check(backend)?;
            // Fence a rejected root exactly as during standalone qualification.
            // Descendant errors retain their own handling after this boundary.
            let qualified = std::cell::Cell::new(false);
            // The SDK performs the root-after request only after the child
            // was read. Run the final Graph and Personal checks at that point,
            // then validate the same fresh root as both SDK and provider.
            // Different URL spellings keep both independent root requests.
            let refresh_route = || {
                qualified.set(false);
                self.check(backend).map_err(|_| {
                    CloudError::new(
                        raiun_core::backend::ErrorKind::Conflict,
                        "file refresh context changed",
                    )
                })?;
                namespace::discover_create_route(
                    backend,
                    scope,
                    &self.parent_components,
                    context,
                    None,
                    None,
                )
            };
            let refresh: Option<&dyn Fn() -> Result<raiun_core::backend::CloudSpace, CloudError>> =
                route.dav_url.ends_with('/').then_some(&refresh_route);
            let entry = backend
                .client
                .recovery_stat_nested_child_with_route_refresh(
                    &route,
                    &scope.root_resource_id,
                    path.trim_start_matches('/'),
                    context,
                    &|root| {
                        namespace::validate_create_root(backend, scope, root, None)?;
                        qualified.set(true);
                        self.check(backend).map_err(|_| {
                            CloudError::new(
                                raiun_core::backend::ErrorKind::Conflict,
                                "file refresh context changed",
                            )
                        })
                    },
                    &|parent| {
                        if self.check(backend).is_err()
                            || parent.path != self.parent.path
                            || parent.id != self.parent.remote.resource_id
                            || !parent.directory
                            || parent.encrypted
                            || !parent.writable
                            || !namespace::strong(&parent.etag)
                        {
                            return Err(CloudError::new(
                                raiun_core::backend::ErrorKind::Conflict,
                                "file refresh parent changed",
                            ));
                        }
                        Ok(())
                    },
                    refresh,
                )
                .map_err(|error| {
                    if qualified.get() {
                        BackendError::Unavailable
                    } else {
                        backend.reject_cached_cloud_error(error)
                    }
                })?
                .ok_or_else(unavailable)?;
            requalified = refresh.is_some();
            entry
        } else {
            let (_, root) = namespace::qualify_create_target_route(
                backend,
                scope,
                &self.parent_components,
                context,
                None,
            )
            .map_err(|error| backend.reject_cached_cloud_error(error))?;
            self.check(backend).map_err(|_| BackendError::Unavailable)?;
            if !root.directory
                || root.encrypted
                || !root.writable
                || root.id != scope.root_resource_id
            {
                return Err(unavailable());
            }
            if self.parent.path != "/" {
                let parent = backend
                    .client
                    .stat_with_context(&scope.space_id, &self.parent.path, context)
                    .map_err(|_| BackendError::Unavailable)?;
                self.check(backend)?;
                if parent.path != self.parent.path
                    || parent.id != self.parent.remote.resource_id
                    || !parent.directory
                    || parent.encrypted
                    || !parent.writable
                    || !namespace::strong(&parent.etag)
                {
                    return Err(unavailable());
                }
            }
            backend
                .client
                .stat_with_context(&scope.space_id, &path, context)
                .map_err(|_| BackendError::Unavailable)?
        };
        self.check(backend).map_err(|_| BackendError::Unavailable)?;
        if observed.path != path
            || observed.directory
            || observed.encrypted
            || !observed.writable
            || observed.id != report.remote.resource_id
            || observed.etag != report.remote.etag
            || !namespace::strong(&observed.etag)
            || observed.size != report.remote.byte_len
        {
            return Err(unavailable());
        }
        if !requalified {
            self.qualify_target(backend)?;
        }
        Ok(RefreshedCreateReadback { proof })
    }
    /// Local publication only; all HTTP finished in the consumed refresh task.
    pub(crate) fn publish_and_complete<T>(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        refreshed: &RefreshedCreateReadback,
        complete: impl FnOnce(&[u8; 16]) -> Result<T, crate::Error>,
    ) -> Result<T, crate::Error> {
        let unavailable = || crate::Error::EditRecoveryUnavailable;
        self.check(backend).map_err(|_| unavailable())?;
        let proof = &refreshed.proof;
        let report = proof.report_for(&proof.intent).map_err(|_| unavailable())?;
        if report.destination.parent.scope != self.parent.scope
            || report.destination.parent.authorization != self.auth
            || report.destination.parent.remote != self.parent.remote
        {
            return Err(unavailable());
        }
        self.publish_verified_binding(backend, &report, complete)
    }

    // Called only after the live or historical readback. Publication has no HTTP.
    fn publish_verified_binding<T>(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        report: &NamespaceDestinationReport,
        complete: impl FnOnce(&[u8; 16]) -> Result<T, crate::Error>,
    ) -> Result<T, crate::Error> {
        let unavailable = || crate::Error::EditRecoveryUnavailable;
        self.check(backend).map_err(|_| unavailable())?;
        let scope = &self.parent.scope;
        let path = self
            .child_path(&report.destination.name)
            .map_err(|_| unavailable())?;
        let identity = binding_identity(
            &self.catalog_scope,
            "file",
            &[
                &scope.space_id,
                &scope.root_resource_id,
                &path,
                &report.remote.resource_id,
            ],
        );
        let binding = FileBinding {
            space_id: scope.space_id.clone(),
            root_resource_id: scope.root_resource_id.clone(),
            path,
            remote_id: report.remote.resource_id.clone(),
            etag: report.remote.etag.clone(),
            size: report.remote.byte_len,
        };
        let _permit = backend
            .begin_scoped_publish(self.job.cancellation())
            .map_err(|_| unavailable())?;
        self.check(backend).map_err(|_| unavailable())?;
        let mut state =
            super::namespace::lock_state_bounded(&backend.state, self.job.cancellation())
                .ok_or_else(unavailable)?;
        self.check(backend).map_err(|_| unavailable())?;
        // Inspect the original tuples under this already-held state guard;
        // never recurse through owns_composite_root_identity/state.lock here.
        let composite = composite_root_identity(
            &backend.scope,
            self.catalog_scope.personal_space_id(),
            self.catalog_scope.personal_root_resource_id(),
        );
        let root_current = matches!(state.namespace_directories.get(&composite),
            Some(NamespaceDirectory::Root { account_id, personal_space_id, personal_root_id })
                if account_id == backend.scope.account_id()
                && personal_space_id == self.catalog_scope.personal_space_id() && personal_root_id == self.catalog_scope.personal_root_resource_id());
        let parent_current = state
            .directories
            .get(&self.parent.identity)
            .is_some_and(|parent| {
                parent.space_id == scope.space_id
                    && parent.root_resource_id == scope.root_resource_id
                    && parent.path == self.parent.path
                    && parent.remote_id == self.parent.remote.resource_id
            });
        if !root_current || !parent_current {
            return Err(unavailable());
        }
        if (binding_count(&state) >= MAX_IDENTITY_CATALOG_ENTRIES
            && !state.files.contains_key(&identity))
            || state.directories.contains_key(&identity)
            || state.namespace_directories.contains_key(&identity)
            || state.files.iter().any(|(key, prior)| {
                (*key == identity && prior != &binding)
                    || (*key != identity
                        && prior.space_id == binding.space_id
                        && prior.root_resource_id == binding.root_resource_id
                        && prior.path == binding.path)
            })
        {
            return Err(unavailable());
        }
        backend
            .upsert_identity_binding(
                &self.catalog_scope,
                &ProviderIdentityBinding::File {
                    identity: *identity.as_bytes(),
                    space_id: binding.space_id.clone(),
                    root_resource_id: binding.root_resource_id.clone(),
                    path: binding.path.clone(),
                    remote_id: binding.remote_id.clone(),
                    etag: binding.etag.clone(),
                    size: binding.size,
                },
            )
            .map_err(|_| unavailable())?;
        state.files.insert(identity, binding);
        self.check(backend).map_err(|_| unavailable())?;
        let result = complete(identity.as_bytes())?;
        self.check(backend).map_err(|_| unavailable())?;
        Ok(result)
    }
    pub(crate) fn check(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
    ) -> Result<(), BackendError> {
        self.job.check()?;
        if self
            .backend
            .upgrade()
            .is_none_or(|b| !Arc::ptr_eq(&b, backend))
            || !(self.current)(self.auth)
            || self.auth.token_generation != backend.token_generation
            || backend
                .identity_catalog
                .as_ref()
                .is_none_or(|c| !Arc::ptr_eq(c, &self.catalog))
            || self.catalog_scope.local_root().volume_serial != self.parent.scope.root_volume_serial
            || self.catalog_scope.local_root().file_index != self.parent.scope.root_file_index
        {
            return Err(BackendError::Unavailable);
        }
        backend.ensure_active()
    }
    pub(crate) fn send(
        &mut self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        joined: VerifiedFileJoin,
        before_sdk: impl FnOnce() -> Result<(), BackendError>,
    ) -> Result<VerifiedCreateReadback, BackendError> {
        self.check(backend)
            .inspect_err(|e| send_note("file_send_not_current", Some(format!("{e:?}"))))?;
        if self.attempted {
            send_note("file_send_reattempt", None);
            return Err(BackendError::Unavailable);
        }
        self.attempted = true;
        // Check the local join first. The SDK runs the provider's live
        // qualification below on its own fresh pre-PUT discovery, after
        // acquiring the preparation turn and before any descendant access.
        let intent = joined.record().intent().clone();
        let NamespaceOperation::CreateFile {
            destination,
            content,
        } = &intent.operation
        else {
            return Err(BackendError::Unavailable);
        };
        if destination.parent.scope != self.parent.scope
            || destination.parent.authorization != self.auth
            || destination.parent.local_components != self.parent_components
            || destination.parent.remote != self.parent.remote
            || joined.manifest().binding().remote.is_some()
            || joined.manifest().binding().generation != intent.record_generation
            || joined.manifest().binding().local_file != destination.local_file
            || joined.manifest().binding().content_len != content.byte_len
            || joined.manifest().binding().relative_path
                != self.child_path(&destination.name)?.trim_start_matches('/')
            || joined.manifest().binding().scope != self.parent.scope
            || joined
                .manifest()
                .content_sha256()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
                != content.sha256
        {
            send_note("file_send_intent_mismatch", None);
            return Err(BackendError::Unavailable);
        }
        let digest = *joined.manifest().content_sha256();
        let job = self.job.clone();
        let current = self.current.clone();
        let auth = self.auth;
        let original = self.backend.clone();
        let cancelled: Arc<dyn Fn() -> bool + Send + Sync> = Arc::new(move || {
            job.is_stopped()
                || !current(auth)
                || original.upgrade().is_none_or(|b| {
                    b.revoked.load(Ordering::Acquire)
                        || !b
                            .client
                            .provider_generation_is_current(auth.token_generation)
                })
        });
        // Diagnostic only: distinguish a cancelled/held job from a transport
        // failure when the SDK reports Offline (it uses that kind for both).
        let cancelled_probe = cancelled.clone();
        let reader = joined.into_reader(cancelled.clone()).map_err(|_| {
            send_note("file_send_reader", None);
            BackendError::Unavailable
        })?;
        #[cfg(windows)]
        let gate_start = std::time::Instant::now();
        let preparation = backend
            .fresh_create_send_gates
            .prepare(
                &self.parent.scope.space_id,
                &self.parent.scope.root_resource_id,
                || self.check(backend),
            )
            .inspect_err(|e| {
                let stopped = self.job.is_stopped();
                send_note(
                    "file_send_gate",
                    Some(format!(
                        "{e:?}{}",
                        if stopped { " job_cancelled" } else { "" }
                    )),
                )
            })?;
        #[cfg(windows)]
        let gate_wait = std::cell::Cell::new(gate_start.elapsed());
        // No backend lease, account guard or parent callback spans SDK recursion.
        before_sdk().inspect_err(|e| send_note("file_send_before_sdk", Some(format!("{e:?}"))))?;
        let path = self.child_path(&destination.name)?;
        let relative = path.trim_start_matches('/');
        let context = RangeReadContext {
            deadline: self.job.deadline(),
            token_generation: self.auth.token_generation,
        };
        // The SDK selects the first transport revision from its own fresh
        // ordinary ancestry walk and rechecks it before the conditional PUT.
        let parent = (self.parent.path != "/").then_some((
            self.parent.path.as_str(),
            self.parent.remote.resource_id.as_str(),
        ));
        self.check(backend)?;
        let qualification_failure = std::cell::Cell::new(None);
        let rendezvous = std::cell::Cell::new(None::<crate::fresh_create_send_gate::Preflight>);
        let write_refused = || {
            CloudError::new(
                raiun_core::backend::ErrorKind::Conflict,
                "fresh create write group unavailable",
            )
        };
        let checks = raiun_opencloud::FreshCreateChecks {
            before_put: &|| {
                let arrival = rendezvous.take().ok_or_else(write_refused)?;
                arrival
                    .finish(|| self.check(backend))
                    .map_err(|_| write_refused())
            },
            observe_http: crate::recovery_checkpoint_timing::observe_create_http,
            max_spaces: MAX_PROVIDER_SPACES,
            check_spaces: &|spaces, observation| {
                namespace::discover_create_route(
                    backend,
                    &self.parent.scope,
                    &self.parent_components,
                    observation,
                    None,
                    Some(spaces),
                )
                .map(|_| ())
            },
            check_root: &|root| {
                namespace::validate_create_root(backend, &self.parent.scope, root, None)
            },
            reject: &|error| {
                qualification_failure.set(Some(backend.reject_cached_cloud_error(error.clone())));
                send_note(
                    "file_send_target_qualify",
                    Some(format!("{:?}", error.kind)),
                );
            },
        };
        let proof = backend
            .client
            .fresh_create_with_checked_parent(
                &self.parent.scope.space_id,
                &self.parent.scope.root_resource_id,
                relative,
                parent,
                reader,
                content.byte_len,
                digest,
                context,
                cancelled,
                Some(checks),
                || {
                    #[cfg(windows)]
                    let turn_start = std::time::Instant::now();
                    let mut permit = preparation
                        .begin_write(&self.parent.remote.resource_id, relative, || {
                            self.check(backend)
                        })
                        .map_err(|_| write_refused())?;
                    rendezvous.set(Some(permit.preflight().map_err(|_| write_refused())?));
                    #[cfg(windows)]
                    gate_wait.set(gate_wait.get().saturating_add(turn_start.elapsed()));
                    Ok(Box::new(move || permit.accepted()))
                },
            )
            .map_err(|error| {
                if let Some(failure) = qualification_failure.take() {
                    return failure;
                }
                let status = raiun_opencloud::cloud_error_http_status(&error);
                self.refusal = RemoteCreateRefusal::classify(
                    raiun_opencloud::last_recovery_create_phase(),
                    status,
                );
                if self.refusal == Some(RemoteCreateRefusal::StorageFull) {
                    send_note(
                        "file_send_upload",
                        Some(format!(
                            "RemoteStorageFull http_{}",
                            status.unwrap_or_default()
                        )),
                    );
                    return BackendError::Unavailable;
                }
                send_note(
                    "file_send_upload",
                    Some(format!(
                        "{:?} {} phase={} {}",
                        error.kind,
                        raiun_opencloud::cloud_error_http_status(&error).map_or_else(
                            || "no_status".to_owned(),
                            |status| format!("http_{status}")
                        ),
                        raiun_opencloud::last_recovery_create_phase(),
                        if cancelled_probe() {
                            "job_cancelled"
                        } else {
                            "transport"
                        }
                    )),
                );
                BackendError::Unavailable
            })?;
        #[cfg(windows)]
        if let Some(stages) = raiun_opencloud::take_fresh_create_durations() {
            crate::recovery_checkpoint_timing::record_create_send(gate_wait.get(), stages);
        }
        self.qualify_target(backend)
            .inspect_err(|e| send_note("file_send_target_requalify", Some(format!("{e:?}"))))?;
        let observed = proof.observed;
        if observed.entry.path != path
            || observed.entry.directory
            || observed.entry.encrypted
            || !observed.entry.writable
            || !valid_remote_id(&observed.entry.id)
            || !namespace::strong(&observed.entry.etag)
            || observed.entry.size != content.byte_len
            || observed.bytes != content.byte_len
            || observed.sha256 != digest
        {
            send_note(
                "file_send_readback_mismatch",
                Some(
                    if observed.entry.path != path {
                        "path"
                    } else if observed.entry.directory || observed.entry.encrypted {
                        "kind"
                    } else if !observed.entry.writable {
                        "writable"
                    } else if !valid_remote_id(&observed.entry.id) {
                        "id"
                    } else if !namespace::strong(&observed.entry.etag) {
                        "etag"
                    } else if observed.entry.size != content.byte_len
                        || observed.bytes != content.byte_len
                    {
                        "size"
                    } else {
                        "sha256"
                    }
                    .to_owned(),
                ),
            );
            return Err(BackendError::Unavailable);
        }
        let report = NamespaceDestinationReport {
            destination: destination.clone(),
            remote: crate::RemoteEditBaseline {
                resource_id: observed.entry.id,
                etag: observed.entry.etag,
                byte_len: observed.bytes,
            },
            content: Some(content.clone()),
        };
        Ok(VerifiedCreateReadback { intent, report })
    }
}
/// Move-only evidence that exact original metadata was refreshed off-owner.
pub(crate) struct RefreshedCreateReadback {
    proof: VerifiedCreateReadback,
}
impl RefreshedCreateReadback {
    pub(crate) fn report_for(
        &self,
        intent: &NamespaceIntent,
    ) -> Result<NamespaceDestinationReport, BackendError> {
        self.proof.report_for(intent)
    }
}
/// Constructor is private: only this original live SDK call can mint this fact.
pub(crate) struct VerifiedCreateReadback {
    intent: NamespaceIntent,
    report: NamespaceDestinationReport,
}
impl VerifiedCreateReadback {
    pub(crate) fn report_for(
        &self,
        intent: &NamespaceIntent,
    ) -> Result<NamespaceDestinationReport, BackendError> {
        if &self.intent != intent {
            return Err(BackendError::Unavailable);
        }
        Ok(self.report.clone())
    }
}
impl OpenCloudPlaceholderBackend {
    pub(crate) fn admit_file_create(
        self: &Arc<Self>,
        components: &[&str],
        root: crate::ConfiguredRootIdentity,
        auth: CapturedAuthorization,
        job: &crate::StreamedRecoveryJob,
        current: Current,
    ) -> Result<Admission, BackendError> {
        match self.admit_file_create_with_trace(
            components,
            root,
            auth,
            job,
            current,
            None,
            namespace::ParentLookup::PreferHints,
            None,
        )? {
            FileDiscovery::Qualified(admission) => Ok(admission),
            FileDiscovery::NeedsListing(_) => Err(BackendError::Unavailable),
        }
    }
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn admit_file_create_traced(
        self: &Arc<Self>,
        components: &[&str],
        root: crate::ConfiguredRootIdentity,
        auth: CapturedAuthorization,
        job: &crate::StreamedRecoveryJob,
        current: Current,
        trace: &PreparationTrace,
        resume: Option<PendingListing>,
    ) -> Result<FileDiscovery, BackendError> {
        let (lookup, resume) = match resume {
            Some(pending) => (pending.lookup, Some(pending.metadata)),
            None => (namespace::ParentLookup::HintsOnly, None),
        };
        self.admit_file_create_with_trace(
            components,
            root,
            auth,
            job,
            current,
            Some(trace),
            lookup,
            resume,
        )
    }
    #[allow(clippy::too_many_arguments)]
    fn admit_file_create_with_trace(
        self: &Arc<Self>,
        components: &[&str],
        root: crate::ConfiguredRootIdentity,
        auth: CapturedAuthorization,
        job: &crate::StreamedRecoveryJob,
        current: Current,
        trace: Option<&PreparationTrace>,
        lookup: namespace::ParentLookup,
        resume: Option<crate::CancellationToken>,
    ) -> Result<FileDiscovery, BackendError> {
        preparation_stage(trace, PreparationStage::Job);
        job.check()?;
        preparation_stage(trace, PreparationStage::Current);
        if !current(auth) {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::ParentRoute);
        if crate::personal_create_relative(components, "probe").is_none() {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::Catalog);
        let catalog = self
            .identity_catalog
            .clone()
            .ok_or(BackendError::Unavailable)?;
        let catalog_scope = self
            .catalog_scope_snapshot()?
            .ok_or(BackendError::Unavailable)?;
        let original = Arc::downgrade(self);
        let owner = current.clone();
        let job = job.with_revocation_check(Arc::new(move || {
            !owner(auth)
                || original.upgrade().is_none_or(|b| {
                    b.revoked.load(Ordering::Acquire)
                        || !b
                            .client
                            .provider_generation_is_current(auth.token_generation)
                })
        }));
        // Bound this complete metadata phase while keeping the ORIGINAL job
        // deadline/epoch for admission/body. No backend lease escapes discovery.
        let metadata = resume.unwrap_or_else(|| job.cancellation().bounded_request());
        if metadata.is_cancelled() || metadata.is_expired() {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::ParentRoute);
        let (parent, discovery) = {
            let _lease = self
                .lease_gate
                .read()
                .map_err(|_| BackendError::Unavailable)?;
            if lookup == namespace::ParentLookup::PreferHints {
                self.capture_namespace_parent_under_lease_with_trace(
                    components, root, auth, &metadata, trace,
                )?
            } else {
                let mut used_local = false;
                let result = self.capture_namespace_parent_inner(
                    components,
                    root,
                    auth,
                    &metadata,
                    trace,
                    lookup,
                    &mut used_local,
                );
                match result {
                    Ok(Some(captured)) => captured,
                    // A missing or rejected hint gets the original listing fallback,
                    // under the same request deadline, only on the guarded worker.
                    Ok(None) | Err(_)
                        if lookup == namespace::ParentLookup::HintsOnly
                            && (result.is_ok() || used_local)
                            && !metadata.is_cancelled()
                            && !metadata.is_expired()
                            && auth.token_generation == self.token_generation =>
                    {
                        // A missing hint stopped before network validation.
                        // Keep the original mixed hint/listing walk in that case.
                        // A rejected hint instead requires a full listing.
                        let lookup = if result.is_ok() {
                            namespace::ParentLookup::PreferHints
                        } else {
                            namespace::ParentLookup::ListingsOnly
                        };
                        return Ok(FileDiscovery::NeedsListing(PendingListing {
                            metadata,
                            lookup,
                        }));
                    }
                    Err(error) => return Err(error),
                    Ok(None) => return Err(BackendError::Unavailable),
                }
            }
        };
        let prefix = if components.first().copied() == Some("Personal") {
            1
        } else {
            2
        };
        preparation_stage(trace, PreparationStage::Catalog);
        if catalog_scope.local_root() != root {
            return Err(BackendError::Unavailable);
        }
        preparation_stage(trace, PreparationStage::ParentRoute);
        if parent.path != format!("/{}", components[prefix..].join("/")) {
            return Err(BackendError::Unavailable);
        }
        let result = Admission {
            parent,
            parent_components: components.iter().map(|part| (*part).to_owned()).collect(),
            catalog,
            catalog_scope,
            auth,
            job,
            current,
            attempted: false,
            refusal: None,
            backend: Arc::downgrade(self),
        };
        // This borrow ends before Admission escapes. A live Send, readback
        // and publication refresh all perform independent discovery.
        result.qualify_target_with_trace(self, trace, Some(&discovery))?;
        Ok(FileDiscovery::Qualified(result))
    }
}

/// Fixed-label send diagnostics (packed_diagnostics); variants/kinds only.
fn send_note(label: &'static str, detail: Option<String>) {
    #[cfg(windows)]
    crate::recovery_pack_runtime::native_note_detail(label, detail);
    #[cfg(not(windows))]
    let _ = (label, detail);
}
