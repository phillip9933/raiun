//! Verified read binding and local publication fences. Constructing this object
//! does not register a native route or expose vault capability in the agent.
use crate::{
    BackendError, CancellationToken, MAX_DIRECTORY_CHILDREN, MAX_RANGE_BYTES, ProviderScope,
    PublishPermit,
};
use raiun_core::{
    backend::{CloudBackend, CloudError, ErrorKind, RemoteEntry},
    validate_remote_path,
};
use raiun_opencloud::TokenGenerationLease;
use raiun_opencloud::{OpenCloudClient, vault::VaultMetadataClient, vault_backend::VaultBackend};
use raiun_vault::session::{
    VaultSessionCoordinator, VaultSessionEpoch, VaultSessionEpochLease, VaultSessionScope,
};
use std::{
    io::{Read, Seek, SeekFrom},
    sync::{
        Arc, RwLock, RwLockReadGuard,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};
use zeroize::Zeroizing;

pub struct WindowsVaultReadBinding {
    #[cfg(windows)]
    cache_pin: Option<Arc<raiun_control_windows::PrivateDirectory>>,
    trusted: ProviderScope,
    client: Arc<OpenCloudClient>,
    sessions: Arc<VaultSessionCoordinator>,
    scope: VaultSessionScope,
    backend: VaultBackend,
    root_path: String,
    epoch: VaultSessionEpoch,
    identity: Arc<()>,
    revoked: AtomicBool,
    publication_gate: RwLock<()>,
    publication_revision: AtomicU64,
}
struct VaultPublishPermit<'a> {
    _route: RwLockReadGuard<'a, ()>,
    _token: TokenGenerationLease<'a>,
    _session: VaultSessionEpochLease<'a>,
}

fn refused() -> CloudError {
    CloudError::new(
        ErrorKind::Forbidden,
        "Vault read binding is no longer current",
    )
}
fn check_context(
    trusted: &ProviderScope,
    client: &OpenCloudClient,
    scope: &VaultSessionScope,
) -> Result<(), CloudError> {
    if trusted.profile_id() != scope.account_id()
        || trusted.server_origin() != scope.server_origin()
        || client.server_origin().as_deref() != Some(trusted.server_origin())
        || !client.provider_generation_is_current(trusted.token_generation())
        || !client.provider_credentials_match(trusted.account_id(), None, None)
    {
        return Err(refused());
    }
    Ok(())
}
fn normalized_inspected_path(path: &str) -> &str {
    if path == "/" {
        "/"
    } else {
        path.trim_end_matches('/')
    }
}
/// Private staging only: NOT a native route, revocation-safe reader, or
/// evidence that an unlocked route has been published.
#[cfg(windows)]
pub struct UnpublishedVaultStage {
    reader: raiun_control_windows::OwnedPrivateStagedReader,
    metadata: RemoteEntry,
    binding_identity: Arc<()>,
    publication_revision: u64,
    full_sha256: Option<[u8; 32]>,
}
impl UnpublishedVaultStage {
    pub fn metadata(&self) -> &RemoteEntry {
        &self.metadata
    }
    pub(crate) fn full_sha256(&self) -> Option<[u8; 32]> {
        self.full_sha256
    }
}
impl WindowsVaultReadBinding {
    /// Inputs are trusted runtime bindings, never credentials selected by UI.
    /// Provider account subject and local vault profile ID are intentionally
    /// distinct; the agent remains responsible for authenticating that subject.
    pub fn new_online(
        trusted: ProviderScope,
        client: Arc<OpenCloudClient>,
        sessions: Arc<VaultSessionCoordinator>,
        scope: VaultSessionScope,
        root_path: String,
    ) -> Result<Self, CloudError> {
        check_context(&trusted, &client, &scope)?;
        if root_path.len() > 4096 || validate_remote_path(&root_path).is_err() {
            return Err(refused());
        }
        let root_path = normalized_inspected_path(&root_path).to_owned();
        let epoch = sessions
            .capture_session_epoch(&scope)
            .map_err(|_| refused())?;
        let listing =
            VaultMetadataClient::new(&client).inspect_vault(scope.space_id(), &root_path)?;
        check_context(&trusted, &client, &scope)?;
        if listing.space_id != scope.space_id()
            || !listing.root.directory
            || listing.root.id != scope.resource_id()
            || normalized_inspected_path(&listing.root_path) != root_path
            || normalized_inspected_path(&listing.root.path) != root_path
        {
            return Err(refused());
        }
        // This constructor is always cache-free/online. Backend construction
        // independently revalidates root ID, token and exact unlocked session;
        // metadata presence alone never creates an unlocked session.
        let backend = VaultBackend::new(
            (*client).clone(),
            sessions.clone(),
            scope.clone(),
            root_path.clone(),
        )?;
        let binding = Self {
            #[cfg(windows)]
            cache_pin: None,
            trusted,
            client,
            sessions,
            scope,
            backend,
            root_path,
            epoch,
            identity: Arc::new(()),
            revoked: AtomicBool::new(false),
            publication_gate: RwLock::new(()),
            publication_revision: AtomicU64::new(1),
        };
        binding.check_current()?;
        Ok(binding)
    }
    /// Online route with the same exact-scope sealed journal used by cached
    /// sessions. Reconnection can reconcile the original queued revision only
    /// through this constructor; the browse-only constructor stays cache-free.
    #[cfg(windows)]
    pub fn new_online_with_offline_cache(
        trusted: ProviderScope,
        client: Arc<OpenCloudClient>,
        sessions: Arc<VaultSessionCoordinator>,
        scope: VaultSessionScope,
        root_path: String,
        cache: raiun_opencloud::vault_cache::VaultOfflineCache,
    ) -> Result<Self, CloudError> {
        check_context(&trusted, &client, &scope)?;
        if root_path.len() > 4096 || validate_remote_path(&root_path).is_err() {
            return Err(refused());
        }
        let root_path = normalized_inspected_path(&root_path).to_owned();
        let epoch = sessions
            .capture_session_epoch(&scope)
            .map_err(|_| refused())?;
        let listing =
            VaultMetadataClient::new(&client).inspect_vault(scope.space_id(), &root_path)?;
        check_context(&trusted, &client, &scope)?;
        if listing.space_id != scope.space_id()
            || !listing.root.directory
            || listing.root.id != scope.resource_id()
            || normalized_inspected_path(&listing.root_path) != root_path
            || normalized_inspected_path(&listing.root.path) != root_path
        {
            return Err(refused());
        }
        let backend = VaultBackend::new_with_offline_cache(
            (*client).clone(),
            sessions.clone(),
            scope.clone(),
            root_path.clone(),
            cache,
        )?;
        let binding = Self {
            cache_pin: None,
            trusted,
            client,
            sessions,
            scope,
            backend,
            root_path,
            epoch,
            identity: Arc::new(()),
            revoked: AtomicBool::new(false),
            publication_gate: RwLock::new(()),
            publication_revision: AtomicU64::new(1),
        };
        binding.check_current()?;
        Ok(binding)
    }
    /// Credential-free cached reads retain both the authenticated sealed root
    /// and the exact private cache directory for the entire route lifetime.
    #[cfg(windows)]
    pub fn new_offline(
        trusted: ProviderScope,
        client: Arc<OpenCloudClient>,
        sessions: Arc<VaultSessionCoordinator>,
        scope: VaultSessionScope,
        cache: raiun_opencloud::vault_cache::VaultOfflineCache,
        snapshot: raiun_vault::sealed_cache::SealedVaultSnapshot,
        cache_pin: Arc<raiun_control_windows::PrivateDirectory>,
    ) -> Result<Self, CloudError> {
        if !client.is_offline() {
            return Err(refused());
        }
        check_context(&trusted, &client, &scope)?;
        cache_pin.verify_path().map_err(|_| refused())?;
        let root_path = snapshot.root_path.clone();
        let epoch = sessions
            .capture_session_epoch(&scope)
            .map_err(|_| refused())?;
        let backend = VaultBackend::new_from_cached_root(
            (*client).clone(),
            sessions.clone(),
            scope.clone(),
            root_path.clone(),
            cache,
            snapshot,
        )?;
        let binding = Self {
            trusted,
            client,
            sessions,
            scope,
            backend,
            root_path,
            epoch,
            cache_pin: Some(cache_pin),
            identity: Arc::new(()),
            revoked: AtomicBool::new(false),
            publication_gate: RwLock::new(()),
            publication_revision: AtomicU64::new(1),
        };
        binding.check_current()?;
        Ok(binding)
    }

    #[cfg(windows)]
    pub(crate) fn prepare_child_directory_create(
        &self,
        path: &str,
        parent: &RemoteEntry,
        cancellation: &crate::vault_custody::VaultUploadCancellation<'_>,
        context: raiun_opencloud::RangeReadContext,
    ) -> Result<raiun_opencloud::vault_backend::VaultChildDirectoryCreateTarget, CloudError> {
        self.check_current()?;
        if !parent.directory
            || path
                .rsplit_once('/')
                .map(|(p, _)| if p.is_empty() { "/" } else { p })
                != Some(parent.path.as_str())
        {
            return Err(refused());
        }
        let stop = || self.is_revoked() || cancellation.is_cancelled();
        let request = raiun_opencloud::vault_backend::VaultChildDirectoryCreateRequest {
            scope: &self.scope,
            epoch: &self.epoch,
            vault_root_path: &self.root_path,
            logical_path: path,
            parent_resource_id: &parent.id,
            parent_etag: &parent.etag,
            expected_token_generation: self.trusted.token_generation(),
            provider_generation: cancellation.generation.clone(),
            expected_provider_generation: cancellation.expected,
            context,
            cancelled: &stop,
        };
        let target = self
            .backend
            .prepare_child_directory_create_guarded(&request)?;
        self.check_current()?;
        if stop() {
            return Err(refused());
        }
        Ok(target)
    }
    #[cfg(windows)]
    pub(crate) fn send_child_directory_create(
        &self,
        path: &str,
        parent: &RemoteEntry,
        target: raiun_opencloud::vault_backend::VaultChildDirectoryCreateTarget,
        cancellation: &crate::vault_custody::VaultUploadCancellation<'_>,
        before_send: &mut dyn FnMut() -> Result<(), CloudError>,
        context: raiun_opencloud::RangeReadContext,
    ) -> Result<raiun_opencloud::vault_backend::VaultChildDirectoryCreateOutcome, CloudError> {
        use raiun_opencloud::vault_backend::{
            VaultChildDirectoryCreateOutcome, VaultChildDirectoryCreateRequest,
        };
        self.check_current()?;
        if !parent.directory
            || path
                .rsplit_once('/')
                .map(|(p, _)| if p.is_empty() { "/" } else { p })
                != Some(parent.path.as_str())
        {
            return Err(refused());
        }
        let stop = || self.is_revoked() || cancellation.is_cancelled();
        let request = VaultChildDirectoryCreateRequest {
            scope: &self.scope,
            epoch: &self.epoch,
            vault_root_path: &self.root_path,
            logical_path: path,
            parent_resource_id: &parent.id,
            parent_etag: &parent.etag,
            expected_token_generation: self.trusted.token_generation(),
            provider_generation: cancellation.generation.clone(),
            expected_provider_generation: cancellation.expected,
            context,
            cancelled: &stop,
        };
        match self
            .backend
            .create_child_directory_guarded(&request, target, before_send)?
        {
            VaultChildDirectoryCreateOutcome::Verified(_)
                if stop() || self.check_current().is_err() =>
            {
                Ok(VaultChildDirectoryCreateOutcome::NeedsReconciliation {
                    reason: ErrorKind::Forbidden,
                })
            }
            other => Ok(other),
        }
    }
    /// Pure immutable comparison only; original exclusive route/auth/epoch
    /// fences are held by the child publication owner. Never acquire them here.
    #[cfg(windows)]
    pub(crate) fn child_directory_proof_matches(
        &self,
        proof: &raiun_opencloud::vault_backend::VaultVerifiedChildDirectory,
    ) -> bool {
        proof.scope() == &self.scope
            && proof.matches_epoch(&self.epoch)
            && proof.root_path() == self.root_path
            && proof.token_generation() == self.trusted.token_generation()
    }
    #[cfg(windows)]
    pub(crate) fn fresh_child_create_parent(
        &self,
        parent: &RemoteEntry,
        cancellation: &crate::CancellationToken,
    ) -> Result<RemoteEntry, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancellation.is_cancelled() || cancellation.is_expired();
        if stop() {
            return Err(refused());
        }
        if self.client.is_offline() {
            let actual = self.backend.stat(self.scope.space_id(), &parent.path)?;
            self.backend
                .parent_ref_for_directory(&parent.path, &parent.id, &parent.etag)?;
            self.check_current()?;
            if stop()
                || !actual.directory
                || actual.id != parent.id
                || actual.path != parent.path
                || actual.etag != parent.etag
            {
                return Err(refused());
            }
            return Ok(actual);
        }
        let entry = self.backend.child_create_parent_at_epoch_with_context(
            &self.scope,
            &self.epoch,
            parent,
            raiun_opencloud::RangeReadContext {
                deadline: cancellation.deadline(),
                token_generation: self.trusted.token_generation(),
            },
            &stop,
        )?;
        self.check_current()?;
        if stop() {
            return Err(refused());
        }
        Ok(entry)
    }
    #[cfg(windows)]
    pub(crate) fn child_create_descriptor(
        &self,
        root: crate::ConfiguredRootIdentity,
        parent_opaque: &[u8; 16],
        parent: &RemoteEntry,
        source: crate::VaultChildCreateSource,
        encoded: &str,
        integrity: &str,
    ) -> Result<crate::VaultChildCreateDescriptor, BackendError> {
        self.with_publication(|| {
            let leaf = source.components.last().ok_or_else(refused)?;
            let descriptor = crate::VaultChildCreateDescriptor {
                owner: self.trusted.clone(),
                vault: self.scope.clone(),
                remote_root: self.root_path.clone(),
                root,
                parent_identity: *parent_opaque,
                parent: parent.clone(),
                logical_path: format!("{}/{}", parent.path.trim_end_matches('/'), leaf),
                encoded_target: encoded.into(),
                integrity_token: integrity.into(),
                historical_unlock_epoch: self.epoch.historical_generation(),
                source,
            };
            descriptor.validate().map_err(|_| refused())?;
            Ok(descriptor)
        })
        .map_err(|_| BackendError::Unavailable)
    }
    #[cfg(windows)]
    pub(crate) fn cached_child_create_descriptor(
        &self,
        root: crate::ConfiguredRootIdentity,
        parent_opaque: &[u8; 16],
        parent: &RemoteEntry,
        source: crate::VaultChildCreateSource,
        encoded: &str,
        integrity: &str,
    ) -> Result<crate::VaultCachedChildCreateDescriptor, BackendError> {
        self.check_current()
            .map_err(|_| BackendError::Unavailable)?;
        let parent_ref = self
            .cached_parent_ref(parent, &|| false)
            .map_err(|_| BackendError::Unavailable)?;
        let leaf = source.components.last().ok_or(BackendError::Unavailable)?;
        let d = crate::VaultCachedChildCreateDescriptor {
            owner: self.trusted.clone(),
            vault: self.scope.clone(),
            remote_root: self.root_path.clone(),
            root,
            parent_identity: *parent_opaque,
            parent: parent.clone(),
            parent_ref,
            logical_path: format!("{}/{}", parent.path.trim_end_matches('/'), leaf),
            encoded_target: encoded.into(),
            integrity_token: integrity.into(),
            historical_unlock_epoch: self.epoch.historical_generation(),
            source,
        };
        d.validate()?;
        Ok(d)
    }
    #[cfg(windows)]
    pub(crate) fn rename_descriptor(
        &self,
        root: crate::ConfiguredRootIdentity,
        facts: crate::VaultFileRenameFacts,
    ) -> Result<crate::VaultFileRenameDescriptor, BackendError> {
        self.with_publication(|| {
            let mut facts = facts;
            facts.historical_epoch = self.epoch.historical_generation();
            let d = crate::VaultFileRenameDescriptor {
                owner: self.trusted.clone(),
                vault: self.scope.clone(),
                remote_root: self.root_path.clone(),
                root,
                facts,
            };
            d.validate().map_err(|_| refused())?;
            Ok(d)
        })
        .map_err(|_| BackendError::Unavailable)
    }
    #[cfg(windows)]
    #[cfg_attr(
        windows,
        expect(
            clippy::too_many_arguments,
            reason = "Keep the operation identity, authorization and cancellation inputs explicit at this vault boundary"
        )
    )]
    pub(crate) fn prepare_directory_rename(
        &self,
        original: &RemoteEntry,
        destination: &str,
        parent: &RemoteEntry,
        destination_parent: &RemoteEntry,
        expected: &[RemoteEntry],
        cancel: &crate::vault_custody::VaultUploadCancellation<'_>,
        context: raiun_opencloud::RangeReadContext,
    ) -> Result<raiun_opencloud::vault_backend::VaultDirectoryRenameTarget, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancel.is_cancelled();
        let r = raiun_opencloud::vault_backend::VaultFileRenameRequest {
            scope: &self.scope,
            epoch: &self.epoch,
            vault_root_path: &self.root_path,
            source: original,
            destination,
            parent,
            destination_parent: Some(destination_parent),
            context,
            provider_generation: cancel.generation.clone(),
            expected_provider_generation: cancel.expected,
            cancelled: &stop,
        };
        let target = self
            .backend
            .prepare_directory_rename_guarded(&r, expected)?;
        self.check_current()?;
        if stop() {
            return Err(refused());
        }
        Ok(target)
    }
    #[cfg(windows)]
    #[cfg_attr(
        windows,
        expect(
            clippy::too_many_arguments,
            reason = "Keep the operation identity, authorization and cancellation inputs explicit at this vault boundary"
        )
    )]
    pub(crate) fn send_directory_rename(
        &self,
        original: &RemoteEntry,
        destination: &str,
        parent: &RemoteEntry,
        destination_parent: &RemoteEntry,
        target: raiun_opencloud::vault_backend::VaultDirectoryRenameTarget,
        cancel: &crate::vault_custody::VaultUploadCancellation<'_>,
        context: raiun_opencloud::RangeReadContext,
        before: &mut dyn FnMut() -> Result<(), CloudError>,
    ) -> Result<raiun_opencloud::vault_backend::VaultDirectoryRenameOutcome, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancel.is_cancelled();
        let r = raiun_opencloud::vault_backend::VaultFileRenameRequest {
            scope: &self.scope,
            epoch: &self.epoch,
            vault_root_path: &self.root_path,
            source: original,
            destination,
            parent,
            destination_parent: Some(destination_parent),
            context,
            provider_generation: cancel.generation.clone(),
            expected_provider_generation: cancel.expected,
            cancelled: &stop,
        };
        let result = self.backend.rename_directory_guarded(&r, target, before)?;
        if stop() || self.check_current().is_err() {
            return Ok(
                raiun_opencloud::vault_backend::VaultDirectoryRenameOutcome::NeedsReconciliation,
            );
        }
        Ok(result)
    }
    #[cfg(windows)]
    pub(crate) fn prepare_file_rename(
        &self,
        original: &RemoteEntry,
        destination: &str,
        parent: &RemoteEntry,
        destination_parent: &RemoteEntry,
        cancel: &crate::vault_custody::VaultUploadCancellation<'_>,
        context: raiun_opencloud::RangeReadContext,
    ) -> Result<raiun_opencloud::vault_backend::VaultFileRenameTarget, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancel.is_cancelled();
        let r = raiun_opencloud::vault_backend::VaultFileRenameRequest {
            scope: &self.scope,
            epoch: &self.epoch,
            vault_root_path: &self.root_path,
            source: original,
            destination,
            parent,
            destination_parent: Some(destination_parent),
            context,
            provider_generation: cancel.generation.clone(),
            expected_provider_generation: cancel.expected,
            cancelled: &stop,
        };
        let target = self.backend.prepare_file_rename_guarded(&r)?;
        self.check_current()?;
        if stop() {
            return Err(refused());
        }
        Ok(target)
    }
    #[cfg(windows)]
    #[cfg_attr(
        windows,
        expect(
            clippy::too_many_arguments,
            reason = "Keep the operation identity, authorization and cancellation inputs explicit at this vault boundary"
        )
    )]
    pub(crate) fn send_file_rename(
        &self,
        original: &RemoteEntry,
        destination: &str,
        parent: &RemoteEntry,
        destination_parent: &RemoteEntry,
        target: raiun_opencloud::vault_backend::VaultFileRenameTarget,
        cancel: &crate::vault_custody::VaultUploadCancellation<'_>,
        context: raiun_opencloud::RangeReadContext,
        before: &mut dyn FnMut() -> Result<(), CloudError>,
    ) -> Result<raiun_opencloud::vault_backend::VaultFileRenameOutcome, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancel.is_cancelled();
        let r = raiun_opencloud::vault_backend::VaultFileRenameRequest {
            scope: &self.scope,
            epoch: &self.epoch,
            vault_root_path: &self.root_path,
            source: original,
            destination,
            parent,
            destination_parent: Some(destination_parent),
            context,
            provider_generation: cancel.generation.clone(),
            expected_provider_generation: cancel.expected,
            cancelled: &stop,
        };
        let result = self.backend.rename_file_guarded(&r, target, before)?;
        if stop() || self.check_current().is_err() {
            return Ok(raiun_opencloud::vault_backend::VaultFileRenameOutcome::NeedsReconciliation);
        }
        Ok(result)
    }
    #[cfg(windows)]
    pub(crate) fn file_rename_proof_matches(
        &self,
        p: &raiun_opencloud::vault_backend::VaultVerifiedFileRename,
    ) -> bool {
        p.scope() == &self.scope
            && p.matches_epoch(&self.epoch)
            && p.root_path() == self.root_path
            && p.token_generation() == self.trusted.token_generation()
    }
    #[cfg(windows)]
    pub(crate) fn prepare_child_file_create(
        &self,
        path: &str,
        parent: &RemoteEntry,
        len: u64,
        sha: [u8; 32],
        deadline: std::time::Instant,
        cancellation: &crate::vault_custody::VaultUploadCancellation<'_>,
    ) -> Result<raiun_opencloud::vault_backend::VaultChildFileCreateTarget, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancellation.is_cancelled();
        let request = raiun_opencloud::vault_backend::VaultChildFileCreateRequest {
            scope: &self.scope,
            epoch: &self.epoch,
            vault_root_path: &self.root_path,
            logical_path: path,
            parent_resource_id: &parent.id,
            parent_etag: &parent.etag,
            expected_token_generation: self.trusted.token_generation(),
            provider_generation: cancellation.generation.clone(),
            expected_provider_generation: cancellation.expected,
            deadline,
            cancelled: &stop,
        };
        let target = self
            .backend
            .prepare_child_file_create_guarded(&request, len, sha)?;
        self.check_current()?;
        if stop() {
            return Err(refused());
        }
        Ok(target)
    }
    #[cfg(windows)]
    #[cfg_attr(
        windows,
        expect(
            clippy::too_many_arguments,
            reason = "Keep the operation identity, authorization and cancellation inputs explicit at this vault boundary"
        )
    )]
    pub(crate) fn send_child_file_create<R: Read>(
        &self,
        path: &str,
        parent: &RemoteEntry,
        target: raiun_opencloud::vault_backend::VaultChildFileCreateTarget,
        source: &mut R,
        private: &raiun_control_windows::PrivateDirectory,
        deadline: std::time::Instant,
        cancellation: &crate::vault_custody::VaultUploadCancellation<'_>,
        before: &mut dyn FnMut() -> Result<(), CloudError>,
    ) -> Result<raiun_opencloud::vault_backend::VaultChildFileCreateOutcome, CloudError> {
        use raiun_opencloud::vault_backend::{
            VaultChildFileCreateOutcome, VaultChildFileCreateRequest,
        };
        self.check_current()?;
        private.verify_path().map_err(|_| refused())?;
        // Pure atomics/job only: this predicate also runs UNDER local crypto.
        let stop = || self.is_revoked() || cancellation.is_cancelled();
        let request = VaultChildFileCreateRequest {
            scope: &self.scope,
            epoch: &self.epoch,
            vault_root_path: &self.root_path,
            logical_path: path,
            parent_resource_id: &parent.id,
            parent_etag: &parent.etag,
            expected_token_generation: self.trusted.token_generation(),
            provider_generation: cancellation.generation.clone(),
            expected_provider_generation: cancellation.expected,
            deadline,
            cancelled: &stop,
        };
        let result = self.backend.create_child_file_guarded(
            &request,
            target,
            source,
            private.path(),
            before,
        )?;
        match result {
            VaultChildFileCreateOutcome::Verified(_)
                if stop() || self.check_current().is_err() || private.verify_path().is_err() =>
            {
                Ok(VaultChildFileCreateOutcome::NeedsReconciliation {
                    reason: ErrorKind::Forbidden,
                })
            }
            other => Ok(other),
        }
    }
    #[cfg(windows)]
    pub(crate) fn child_file_proof_matches(
        &self,
        proof: &raiun_opencloud::vault_backend::VaultVerifiedChildFile,
    ) -> bool {
        proof.scope() == &self.scope
            && proof.matches_epoch(&self.epoch)
            && proof.root_path() == self.root_path
            && proof.token_generation() == self.trusted.token_generation()
    }
    /// Pure immutable comparison; caller already holds publication fences.
    pub(crate) fn validate_upload_target(
        &self,
        target: &crate::ExistingVaultUploadTarget,
    ) -> Result<(), CloudError> {
        if target.owner() != &self.trusted
            || target.vault() != &self.scope
            || target.remote_root() != self.root_path
            || target
                .dispatch()
                .is_some_and(|dispatch| !dispatch.matches_binding(&self.identity))
        {
            return Err(refused());
        }
        Ok(())
    }

    /// Local capture already owns the publication/token/opaque-epoch fences.
    /// Copy only this immutable binding's weak identity, never its key or lease.
    /// Pure original-binding identity match for retired-route cleanup. This
    /// grants no session, upload or cleanup permission and deliberately does
    /// not reacquire a revoked key/epoch lease.
    pub(crate) fn matches_cleanup_dispatch(
        &self,
        dispatch: &crate::FreshVaultCaptureDispatch,
    ) -> bool {
        dispatch.matches_binding(&self.identity)
    }

    pub(crate) fn capture_dispatch_stamp(&self) -> crate::FreshVaultCaptureDispatch {
        crate::FreshVaultCaptureDispatch::from_binding(&self.identity)
    }

    #[cfg(windows)]
    pub(crate) fn upload_existing_capture<R: Read + Seek>(
        &self,
        target: &crate::ExistingVaultUploadTarget,
        source: &mut R,
        edited_len: u64,
        private: &raiun_control_windows::PrivateDirectory,
        cancellation: &crate::vault_custody::VaultUploadCancellation<'_>,
    ) -> Result<raiun_opencloud::vault_backend::VaultExistingOverwriteOutcome, CloudError> {
        use raiun_core::backend::WriteCondition;
        use raiun_opencloud::vault_backend::{
            VaultExistingOverwriteOutcome, VaultExistingOverwriteRequest,
        };
        self.validate_upload_target(target)?;
        self.check_current()?;
        if cancellation.is_cancelled() {
            return Err(refused());
        }
        private.verify_path().map_err(|_| refused())?;
        // No registry/auth/publication lease is retained over either HTTP call.
        // This is a fresh-admission ciphertext locator, never a captured one.
        let original = target.original();
        let encoded = self.backend.prepare_write_target(
            &original.path,
            &WriteCondition::Match(original.etag.clone()),
        )?;
        self.check_current()?;
        let stop = || self.revoked.load(Ordering::Acquire) || cancellation.is_cancelled();
        let request = VaultExistingOverwriteRequest {
            scope: &self.scope,
            epoch: &self.epoch,
            vault_root_path: &self.root_path,
            logical_path: &original.path,
            original_resource_id: &original.id,
            original_etag: &original.etag,
            encoded_target: &encoded,
            expected_token_generation: self.trusted.token_generation(),
            provider_generation: Arc::clone(&cancellation.generation),
            expected_provider_generation: cancellation.expected,
            cancelled: &stop,
        };
        let result = self.backend.overwrite_existing_reader_guarded(
            &request,
            source,
            edited_len,
            private.path(),
        );
        match result {
            Ok(VaultExistingOverwriteOutcome::Verified(_))
                if stop() || self.check_current().is_err() || private.verify_path().is_err() =>
            {
                Ok(VaultExistingOverwriteOutcome::NeedsReconciliation {
                    reason: ErrorKind::Forbidden,
                })
            }
            other => other,
        }
    }

    #[cfg(windows)]
    pub(crate) fn upload_existing_streamed_capture<R: Read>(
        &self,
        target: &crate::ExistingVaultUploadTarget,
        source: &mut R,
        edited_len: u64,
        expected_sha: [u8; 32],
        private: &raiun_control_windows::PrivateDirectory,
        cancellation: &crate::vault_custody::VaultUploadCancellation<'_>,
    ) -> Result<raiun_opencloud::vault_backend::VaultExistingOverwriteOutcome, CloudError> {
        use raiun_core::backend::WriteCondition;
        use raiun_opencloud::vault_backend::{
            VaultExistingOverwriteOutcome, VaultExistingOverwriteRequest,
        };
        self.validate_upload_target(target)?;
        self.check_current()?;
        if cancellation.is_cancelled() {
            return Err(refused());
        }
        private.verify_path().map_err(|_| refused())?;
        // No registry/auth/publication lease is retained over either HTTP call.
        // This is a fresh-admission ciphertext locator, never a captured one.
        let original = target.original();
        let encoded = self.backend.prepare_write_target(
            &original.path,
            &WriteCondition::Match(original.etag.clone()),
        )?;
        self.check_current()?;
        let stop = || self.revoked.load(Ordering::Acquire) || cancellation.is_cancelled();
        let request = VaultExistingOverwriteRequest {
            scope: &self.scope,
            epoch: &self.epoch,
            vault_root_path: &self.root_path,
            logical_path: &original.path,
            original_resource_id: &original.id,
            original_etag: &original.etag,
            encoded_target: &encoded,
            expected_token_generation: self.trusted.token_generation(),
            provider_generation: Arc::clone(&cancellation.generation),
            expected_provider_generation: cancellation.expected,
            cancelled: &stop,
        };
        let result = self.backend.overwrite_existing_streamed_reader_guarded(
            &request,
            source,
            edited_len,
            expected_sha,
            private.path(),
        );
        match result {
            Ok(VaultExistingOverwriteOutcome::Verified(_))
                if stop() || self.check_current().is_err() || private.verify_path().is_err() =>
            {
                Ok(VaultExistingOverwriteOutcome::NeedsReconciliation {
                    reason: ErrorKind::Forbidden,
                })
            }
            other => other,
        }
    }

    #[cfg(windows)]
    pub(crate) fn cached_edit_facts(
        &self,
        identity: [u8; 16],
        root: crate::ConfiguredRootIdentity,
        current: &RemoteEntry,
    ) -> Result<crate::vault_cached_edit::CachedVaultEditBaselineFacts, CloudError> {
        use crate::vault_cached_edit::*;
        self.check_current()?;
        let target = self
            .backend
            .prepare_cached_edit_capture(current, &self.epoch, &|| self.is_revoked())?;
        let pending = target
            .pending()
            .map(|p| {
                let operation = match p.operation {
                    raiun_opencloud::vault_cache::VaultPendingOperationKind::Overwrite => {
                        Ok(CachedVaultEditOperation::Overwrite)
                    }
                    raiun_opencloud::vault_cache::VaultPendingOperationKind::CreateFile => {
                        Ok(CachedVaultEditOperation::CreateFile)
                    }
                    _ => Err(refused()),
                }?;
                Ok(CachedVaultEditPending {
                    write_id: p.id.clone(),
                    revision: p.revision,
                    operation,
                })
            })
            .transpose()?;
        let mut original = target.original_base().cloned();
        if let Some(base) = &mut original {
            base.writable = false;
        }
        self.check_current()?;
        Ok(CachedVaultEditBaselineFacts {
            profile_id: self.trusted.profile_id().into(),
            account_id: self.trusted.account_id().into(),
            server_origin: self.trusted.server_origin().into(),
            space_id: self.scope.space_id().into(),
            root_resource_id: self.scope.resource_id().into(),
            remote_root: self.root_path.clone(),
            root: crate::LocalFileIdentity {
                volume_serial: root.volume_serial,
                file_index: root.file_index,
            },
            token_generation: self.trusted.token_generation(),
            historical_unlock_epoch: self.epoch.historical_generation(),
            identity,
            current: current.clone(),
            original_base: original,
            pending,
            file: crate::LocalFileIdentity {
                volume_serial: 0,
                file_index: 0,
            },
            usn: 0,
            components: Vec::new(),
            plaintext_len: 0,
            plaintext_sha256: [0; 32],
        })
    }
    #[cfg(windows)]
    pub(crate) fn validate_cached_capture(
        &self,
        facts: &crate::vault_cached_edit::CachedVaultEditBaselineFacts,
        dispatch: &crate::FreshVaultCaptureDispatch,
    ) -> Result<(), CloudError> {
        let root = crate::ConfiguredRootIdentity {
            volume_serial: facts.root.volume_serial,
            file_index: facts.root.file_index,
        };
        facts.validate(root).map_err(|_| refused())?;
        if !self.matches_cleanup_dispatch(dispatch) {
            return Err(refused());
        }
        let template = self.cached_edit_facts(facts.identity, root, &facts.current)?;
        let mut expected = facts.clone();
        expected.file = template.file;
        expected.usn = 0;
        expected.components.clear();
        expected.plaintext_len = 0;
        expected.plaintext_sha256 = [0; 32];
        if template != expected {
            return Err(refused());
        }
        Ok(())
    }
    #[cfg(windows)]
    pub(crate) fn queue_cached_capture<R: Read>(
        &self,
        facts: &crate::vault_cached_edit::CachedVaultEditBaselineFacts,
        dispatch: &crate::FreshVaultCaptureDispatch,
        source: &mut R,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_backend::VaultUploadOutcome, CloudError> {
        self.validate_cached_capture(facts, dispatch)?;
        let target =
            self.backend
                .prepare_cached_edit_capture(&facts.current, &self.epoch, cancelled)?;
        let result = self.backend.queue_cached_capture_reader(
            target,
            source,
            facts.plaintext_len,
            facts.plaintext_sha256,
            &self.epoch,
            cancelled,
        )?;
        self.check_current()?;
        if cancelled() {
            return Err(refused());
        }
        Ok(result)
    }

    #[cfg(windows)]
    pub(crate) fn validate_cached_child_descriptor(
        &self,
        d: &crate::VaultChildCreateDescriptor,
    ) -> Result<(), CloudError> {
        d.validate().map_err(|_| refused())?;
        if !self.client.is_offline()
            || d.owner != self.trusted
            || d.vault != self.scope
            || d.remote_root != self.root_path
            || d.historical_unlock_epoch != self.epoch.historical_generation()
        {
            return Err(refused());
        }
        Ok(())
    }

    #[cfg(windows)]
    pub(crate) fn is_cached_only(&self) -> bool {
        self.client.is_offline()
    }

    #[cfg(windows)]
    pub(crate) fn prepare_cached_child_create(
        &self,
        path: &str,
        parent: &RemoteEntry,
        directory: bool,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_backend::VaultCachedChildTarget, CloudError> {
        self.check_current()?;
        self.backend
            .prepare_cached_child_create(path, parent, directory, &self.epoch, cancelled)
    }

    #[cfg(windows)]
    pub(crate) fn queue_cached_child_create<R: Read>(
        &self,
        target: raiun_opencloud::vault_backend::VaultCachedChildTarget,
        source: &mut R,
        length: u64,
        sha: [u8; 32],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_backend::VaultUploadOutcome, CloudError> {
        self.check_current()?;
        let result = self.backend.queue_cached_child_create(
            target,
            source,
            length,
            sha,
            &self.epoch,
            cancelled,
        )?;
        self.check_current()?;
        if cancelled() {
            return Err(refused());
        }
        Ok(result)
    }

    #[cfg(windows)]
    pub(crate) fn queue_cached_file_rename(
        &self,
        from: &str,
        to: &str,
        original: &RemoteEntry,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_backend::VaultRenameOutcome, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancelled();
        let result = self.backend.queue_cached_file_rename(
            from,
            to,
            &original.id,
            &original.etag,
            &self.epoch,
            &stop,
        )?;
        self.check_current()?;
        if stop() {
            return Err(refused());
        }
        Ok(result)
    }

    #[cfg(windows)]
    pub(crate) fn queue_cached_file_delete(
        &self,
        original: &RemoteEntry,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_backend::VaultDeleteOutcome, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancelled();
        let result = self.backend.queue_cached_file_delete(
            &original.path,
            &original.id,
            &original.etag,
            &self.epoch,
            &stop,
        )?;
        self.check_current()?;
        if stop() {
            return Err(refused());
        }
        Ok(result)
    }

    #[cfg(windows)]
    pub(crate) fn cached_pending_operation(
        &self,
        id: &str,
        revision: u64,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_cache::VaultPendingEditMetadata, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancelled();
        self.backend
            .cached_pending_operation(id, revision, &self.epoch, &stop)
    }

    #[cfg(windows)]
    pub(crate) fn cancel_cached_directory_create(
        &self,
        original: &raiun_core::backend::RemoteEntry,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_backend::VaultCancelledPendingDirectory, CloudError> {
        self.check_current()?;
        let id = original
            .id
            .strip_prefix("raiun-pending-directory:")
            .ok_or_else(refused)?;
        let revision = original
            .etag
            .strip_prefix(&format!("raiun-pending-v1:{id}:"))
            .and_then(|text| text.parse::<u64>().ok())
            .filter(|revision| *revision != 0)
            .ok_or_else(refused)?;
        let stop = || self.is_revoked() || cancelled();
        self.backend
            .cancel_never_attempted_directory_create_retained(
                &original.path,
                id,
                revision,
                &original.id,
                &original.etag,
                &self.epoch,
                &stop,
            )
    }

    #[cfg(windows)]
    pub(crate) fn acknowledge_cancelled_cached_directory(
        &self,
        receipt: &raiun_opencloud::vault_backend::VaultCancelledPendingDirectory,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<(), CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancelled();
        self.backend
            .acknowledge_cancelled_directory_create_retained(receipt, &stop)
    }

    #[cfg(windows)]
    pub(crate) fn matches_cached_directory_cancel(
        &self,
        receipt: &raiun_opencloud::vault_backend::VaultCancelledPendingDirectory,
    ) -> bool {
        self.is_cached_only()
            && receipt.matches_scope(&self.scope)
            && receipt.matches_epoch(&self.epoch)
            && self.check_current().is_ok()
    }
    #[cfg(windows)]
    pub(crate) fn matches_cached_directory_cancel_held(
        &self,
        receipt: &raiun_opencloud::vault_backend::VaultCancelledPendingDirectory,
    ) -> bool {
        self.client.is_offline()
            && !self.is_revoked()
            && receipt.matches_scope(&self.scope)
            && receipt.matches_epoch(&self.epoch)
    }
    #[cfg(windows)]
    pub(crate) fn cached_pending_body_sha256(
        &self,
        id: &str,
        revision: u64,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<String, CloudError> {
        self.check_current()?;
        let original = cancelled.clone();
        let stop: Arc<dyn Fn() -> bool + Send + Sync> = Arc::new(move || original());
        self.backend
            .cached_pending_body_sha256(id, revision, &self.epoch, stop)
    }

    #[cfg(windows)]
    pub(crate) fn cached_parent_ref(
        &self,
        parent: &RemoteEntry,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_cache::VaultPendingParentRef, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancelled();
        self.backend.cached_parent_ref(parent, &self.epoch, &stop)
    }

    #[cfg(windows)]
    pub(crate) fn cached_namespace_descriptor_current(
        &self,
        owner: &ProviderScope,
        vault: &VaultSessionScope,
        remote_root: &str,
        historical_epoch: u64,
    ) -> bool {
        self.cached_namespace_descriptor_matches(owner, vault, remote_root, historical_epoch)
            && self.check_current().is_ok()
    }
    #[cfg(windows)]
    pub(crate) fn cached_namespace_descriptor_matches(
        &self,
        owner: &ProviderScope,
        vault: &VaultSessionScope,
        remote_root: &str,
        historical_epoch: u64,
    ) -> bool {
        owner == &self.trusted
            && vault == &self.scope
            && remote_root == self.root_path
            && historical_epoch == self.epoch.historical_generation()
            && self.client.is_offline()
            && !self.is_revoked()
    }
    #[cfg(windows)]
    pub(crate) fn cached_vault_scope(&self) -> VaultSessionScope {
        self.scope.clone()
    }
    #[cfg(windows)]
    pub(crate) fn cached_provider_scope(&self) -> ProviderScope {
        self.trusted.clone()
    }
    #[cfg(windows)]
    pub(crate) fn cached_remote_root(&self) -> String {
        self.root_path.clone()
    }

    #[cfg(windows)]
    pub(crate) fn reconcile_cached_pending_guarded(
        &self,
        id: &str,
        revision: u64,
        provider: Arc<AtomicU64>,
        expected_generation: u64,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<raiun_opencloud::vault_backend::VaultPendingReconcileOutcome, CloudError> {
        self.check_current()?;
        if self.client.is_offline() {
            return Err(refused());
        }
        self.backend.reconcile_pending_operation_guarded(
            id,
            revision,
            &self.epoch,
            provider,
            expected_generation,
            cancelled,
        )
    }

    #[cfg(windows)]
    pub(crate) fn matches_cached_reconciliation(
        &self,
        proof: &raiun_opencloud::vault_backend::VaultReconciledPending,
        provider: &Arc<AtomicU64>,
        generation: u64,
    ) -> bool {
        self.matches_cached_reconciliation_held(proof, provider, generation)
            && self.check_current().is_ok()
    }

    #[cfg(windows)]
    pub(crate) fn matches_cached_reconciliation_held(
        &self,
        proof: &raiun_opencloud::vault_backend::VaultReconciledPending,
        provider: &Arc<AtomicU64>,
        generation: u64,
    ) -> bool {
        proof.scope() == &self.scope
            && proof.matches_epoch(&self.epoch)
            && proof.matches_client(&self.client)
            && proof.matches_provider(provider, generation)
    }

    #[cfg(windows)]
    pub(crate) fn historical_unlock_epoch(&self) -> u64 {
        self.epoch.historical_generation()
    }

    #[cfg(windows)]
    pub(crate) fn retarget_cached_file_create(
        &self,
        original: &RemoteEntry,
        destination: &str,
        destination_parent_ref: &raiun_opencloud::vault_cache::VaultPendingParentRef,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_cache::VaultPendingEditMetadata, CloudError> {
        self.check_current()?;
        let stop = || self.is_revoked() || cancelled();
        self.backend.retarget_cached_file_create(
            &original.path,
            destination,
            &original.id,
            &original.etag,
            destination_parent_ref,
            &self.epoch,
            &stop,
        )
    }

    #[cfg(windows)]
    pub(crate) fn retarget_cached_directory_subtree(
        &self,
        original: &RemoteEntry,
        destination: &str,
        destination_parent_ref: &raiun_opencloud::vault_cache::VaultPendingParentRef,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_cache::VaultPendingDirectorySubtreeRetarget, CloudError>
    {
        self.check_current()?;
        let stop = || self.is_revoked() || cancelled();
        self.backend.retarget_cached_directory_subtree(
            &original.path,
            destination,
            &original.id,
            &original.etag,
            destination_parent_ref,
            &self.epoch,
            &stop,
        )
    }

    #[cfg(windows)]
    pub(crate) fn queue_cached_existing_capture<R: Read>(
        &self,
        target: &crate::ExistingVaultUploadTarget,
        source: &mut R,
        length: u64,
        sha256: [u8; 32],
        cancelled: &dyn Fn() -> bool,
    ) -> Result<raiun_opencloud::vault_backend::VaultUploadOutcome, CloudError> {
        self.check_current()?;
        self.validate_upload_target(target)?;
        if !self.client.is_offline() || cancelled() || target.dispatch().is_none() {
            return Err(refused());
        }
        let result = self.backend.queue_existing_cached_reader(
            target.original(),
            source,
            length,
            sha256,
            None,
            &self.epoch,
            cancelled,
        )?;
        // Failure after publication retains the journal and original capture.
        // It grants neither a receipt nor remote/native completion authority.
        self.check_current()?;
        if cancelled() {
            return Err(refused());
        }
        Ok(result)
    }

    /// Complete a verified online read into an admitted private immutable file.
    /// The result stays opaque/unpublished until parent integration obtains the
    /// required provider/root/session publication lease and lock lifecycle.
    #[cfg(windows)]
    pub fn open_private(
        &self,
        path: &str,
        expected: &RemoteEntry,
        private_dir: Arc<raiun_control_windows::PrivateDirectory>,
        unique_name: &std::ffi::OsStr,
        maximum_bytes: u64,
    ) -> Result<UnpublishedVaultStage, CloudError> {
        self.check_current()?;
        let revision = self.publication_revision();
        if expected.directory
            || expected.size > maximum_bytes
            || expected.path != path
            || expected.id.is_empty()
            || expected.etag.is_empty()
            || path.len() > 4096
            || validate_remote_path(path).is_err()
        {
            return Err(refused());
        }
        let mut original_error = None;
        let staged = private_dir.stage_immutable_file(unique_name, maximum_bytes, |writer| {
            let downloaded = self.backend.download_online_to_private_writer(
                self.scope.space_id(),
                path,
                &expected.etag,
                private_dir.path(),
                writer,
            );
            match downloaded {
                Ok(actual)
                    if !actual.directory
                        && actual.id == expected.id
                        && actual.etag == expected.etag
                        && actual.path == expected.path
                        && actual.size == expected.size =>
                {
                    Ok(actual)
                }
                result => {
                    original_error = Some(match result {
                        Err(error) => error,
                        Ok(_) => CloudError::new(
                            ErrorKind::Conflict,
                            "Vault read metadata changed before stage admission",
                        ),
                    });
                    // Do not format an underlying path, token or secret into
                    // the filesystem callback error channel.
                    Err(std::io::Error::other("Vault private stage fill refused"))
                }
            }
        });
        let (mut reader, mut metadata) = staged.map_err(|_| {
            original_error.unwrap_or_else(|| {
                CloudError::new(
                    ErrorKind::InvalidResponse,
                    "Could not admit private vault stage",
                )
            })
        })?;
        let full_sha256 = if expected.size <= crate::vault_custody::MAX_STREAMED_VAULT_EDIT_BYTES {
            reader.verify().map_err(|_| refused())?;
            if reader.metadata().map_err(|_| refused())?.len() != expected.size {
                return Err(refused());
            }
            reader.seek(SeekFrom::Start(0)).map_err(|_| refused())?;
            let digest = crate::vault_hydration::bounded_stage_sha(&mut reader, expected.size)
                .map_err(|_| refused())?;
            reader.verify().map_err(|_| refused())?;
            if reader.metadata().map_err(|_| refused())?.len() != expected.size {
                return Err(refused());
            }
            reader.seek(SeekFrom::Start(0)).map_err(|_| refused())?;
            Some(digest)
        } else {
            None
        };
        self.check_current()?; // failure drops the exact owned stage here
        self.with_publication_revision(revision, || Ok(()))?;
        metadata.writable = false;
        Ok(UnpublishedVaultStage {
            reader,
            metadata,
            binding_identity: Arc::clone(&self.identity),
            publication_revision: revision,
            full_sha256,
        })
    }

    /// Caller holds this binding's existing publication permit. No locks are
    /// reacquired here; the custody implementation must not reenter the binding.
    pub(crate) fn verify_custody_context(
        &self,
        custody: &dyn crate::vault_custody::VaultPublicationCustody,
    ) -> Result<(), BackendError> {
        custody.verify_context(&self.trusted, &self.scope, &self.root_path)
    }

    /// Caller already holds this binding's route/token/opaque epoch fence.
    /// Pure immutable metadata construction only: never reenter the coordinator,
    /// token gate, backend/network or check_current from this method.
    pub(crate) fn existing_edit_baseline(
        &self,
        identity: [u8; 16],
        metadata: RemoteEntry,
        root: crate::ConfiguredRootIdentity,
    ) -> Result<crate::vault_custody::ExistingVaultEditBaseline, BackendError> {
        crate::vault_custody::ExistingVaultEditBaseline::new(
            identity,
            metadata,
            self.trusted.clone(),
            self.scope.clone(),
            self.root_path.clone(),
            root,
            self.epoch.historical_generation(),
        )
    }

    /// Pure join to this immutable original owner. Works after revocation/key
    /// clear and grants no live route, bearer, unlock or mutation capability.
    pub(crate) fn matches_cleanup_route(
        &self,
        owner: &ProviderScope,
        space: &str,
        root_id: &str,
        path: &str,
    ) -> bool {
        owner == &self.trusted
            && self.scope.space_id() == space
            && self.scope.resource_id() == root_id
            && self.root_path == path
    }

    pub(crate) fn route_location(
        &self,
        owner: &ProviderScope,
    ) -> Result<(String, String, String), CloudError> {
        if owner != &self.trusted {
            return Err(refused());
        }
        self.with_publication(|| {
            Ok((
                self.scope.space_id().to_owned(),
                self.scope.resource_id().to_owned(),
                self.root_path.clone(),
            ))
        })
    }

    fn check_current(&self) -> Result<(), CloudError> {
        #[cfg(windows)]
        if let Some(pin) = &self.cache_pin {
            pin.verify_path().map_err(|_| refused())?;
        }
        if self.revoked.load(Ordering::Acquire) {
            return Err(refused());
        }
        check_context(&self.trusted, &self.client, &self.scope)?;
        self.sessions
            .with_session_epoch(&self.scope, &self.epoch, || ())
            .map_err(|_| refused())
    }

    /// Prevent later publication and wait for any already admitted short local
    /// publication to finish. The owner must revoke routes before key removal.
    pub fn revoke(&self) -> Result<(), CloudError> {
        self.revoked.store(true, Ordering::Release);
        let _exclusive = self.publication_gate.write().map_err(|_| refused())?;
        Ok(())
    }

    /// Hold route, auth generation, and exact verified unlock through a short
    /// local native publication. No network, auth-lock acquisition or coordinator
    /// re-entry is permitted in the callback. Lock order is route→token→session.
    pub fn with_publication<T>(
        &self,
        publish: impl FnOnce() -> Result<T, CloudError>,
    ) -> Result<T, CloudError> {
        let _route = self.publication_gate.read().map_err(|_| refused())?;
        self.check_current()?;
        self.client
            .with_provider_generation(self.trusted.token_generation(), || {
                self.sessions
                    .with_session_epoch(&self.scope, &self.epoch, || {
                        if self.revoked.load(Ordering::Acquire) {
                            Err(refused())
                        } else {
                            publish()
                        }
                    })
                    .map_err(|_| refused())?
            })?
    }

    /// Pure atomic revocation check, safe while token/epoch fences are held.
    pub(crate) fn is_revoked(&self) -> bool {
        self.revoked.load(Ordering::Acquire)
    }
    pub(crate) fn publication_revision(&self) -> u64 {
        self.publication_revision.load(Ordering::Acquire)
    }
    pub(crate) fn with_publication_revision<T>(
        &self,
        revision: u64,
        publish: impl FnOnce() -> Result<T, CloudError>,
    ) -> Result<T, CloudError> {
        self.with_publication(|| {
            if self.publication_revision() != revision {
                return Err(refused());
            }
            publish()
        })
    }
    pub(crate) fn try_begin_publish_revision<'a>(
        &'a self,
        revision: u64,
        cancellation: &CancellationToken,
    ) -> Result<Box<dyn PublishPermit + 'a>, BackendError> {
        let permit = self.try_begin_publish(cancellation)?;
        if self.publication_revision() != revision {
            return Err(BackendError::Unavailable);
        }
        Ok(permit)
    }
    pub(crate) fn mark_completion_failed(&self) {
        // Already under the exclusive route fence. Never recursively drain it.
        self.revoked.store(true, Ordering::Release);
    }
    pub(crate) fn with_exclusive_completion<T>(
        &self,
        operation: impl FnOnce() -> Result<T, crate::Error>,
    ) -> Result<T, crate::Error> {
        let unavailable = || crate::Error::EditRecoveryUnavailable;
        let _route = self.publication_gate.write().map_err(|_| unavailable())?;
        self.check_current().map_err(|_| unavailable())?;
        self.client
            .with_provider_generation(self.trusted.token_generation(), || {
                self.sessions
                    .with_session_epoch(&self.scope, &self.epoch, || {
                        if self.revoked.load(Ordering::Acquire) {
                            return Err(unavailable());
                        }
                        // This exclusive publication writer is the only revision
                        // mutator. Keep overflow refusal without a newer atomic API.
                        let revision = self.publication_revision.load(Ordering::Acquire);
                        let next = revision.checked_add(1).ok_or_else(unavailable)?;
                        self.publication_revision.store(next, Ordering::Release);
                        operation()
                    })
                    .map_err(|_| unavailable())?
            })
            .map_err(|_| unavailable())?
    }
    pub(crate) fn publish_stage_range_at_revision<T>(
        &self,
        revision: u64,
        stage: &mut UnpublishedVaultStage,
        offset: u64,
        length: usize,
        publish: impl FnOnce(&[u8]) -> Result<T, CloudError>,
    ) -> Result<T, CloudError> {
        self.publish_stage_range(stage, offset, length, |bytes| {
            if self.publication_revision() != revision {
                return Err(refused());
            }
            publish(bytes)
        })
    }

    /// Admit one native publication without blocking on route/auth/session
    /// locks. The returned opaque permit retains all three leases until dropped.
    pub fn try_begin_publish<'a>(
        &'a self,
        cancellation: &CancellationToken,
    ) -> Result<Box<dyn PublishPermit + 'a>, BackendError> {
        if cancellation.is_cancelled() {
            return Err(BackendError::Cancelled);
        }
        if cancellation.is_expired() {
            return Err(BackendError::Unavailable);
        }
        let route = self
            .publication_gate
            .try_read()
            .map_err(|_| BackendError::Unavailable)?;
        if self.revoked.load(Ordering::Acquire) {
            return Err(BackendError::Unavailable);
        }
        let token = self
            .client
            .try_lock_provider_generation(self.trusted.token_generation())
            .map_err(|_| BackendError::Unavailable)?
            .ok_or(BackendError::Unavailable)?;
        let session = self
            .sessions
            .try_lock_session_epoch(&self.scope, &self.epoch)
            .map_err(|_| BackendError::Unavailable)?
            .ok_or(BackendError::Unavailable)?;
        if self.revoked.load(Ordering::Acquire) || cancellation.is_expired() {
            return Err(BackendError::Unavailable);
        }
        if cancellation.is_cancelled() {
            return Err(BackendError::Cancelled);
        }
        Ok(Box::new(VaultPublishPermit {
            _route: route,
            _token: token,
            _session: session,
        }))
    }

    /// Read and publish one bounded range from this binding's immutable stage.
    /// An owned copy must remain unpublished and zeroized until a fresh native
    /// publication permit is held. The callback must not re-enter auth/session
    /// operations or perform network I/O.
    pub fn publish_stage_range<T>(
        &self,
        stage: &mut UnpublishedVaultStage,
        offset: u64,
        length: usize,
        publish: impl FnOnce(&[u8]) -> Result<T, CloudError>,
    ) -> Result<T, CloudError> {
        if !Arc::ptr_eq(&self.identity, &stage.binding_identity)
            || length == 0
            || length > MAX_RANGE_BYTES
            || offset
                .checked_add(length as u64)
                .is_none_or(|end| end > stage.metadata.size)
        {
            return Err(refused());
        }
        self.with_publication_revision(stage.publication_revision, || {
            let mut bytes = Zeroizing::new(vec![0u8; length]);
            stage
                .reader
                .seek(SeekFrom::Start(offset))
                .map_err(|_| refused())?;
            stage.reader.read_exact(&mut bytes).map_err(|_| refused())?;
            stage.reader.verify().map_err(|_| refused())?;
            publish(&bytes)
        })
    }

    pub fn stat(&self, path: &str) -> Result<RemoteEntry, CloudError> {
        self.check_current()?;
        let mut entry = self.backend.stat(self.scope.space_id(), path)?;
        self.check_current()?;
        entry.writable = false;
        Ok(entry)
    }
    /// Collect before returning; no external visitor sees a partial listing
    /// before the final generation and exact-session recheck.
    pub fn list(&self, path: &str) -> Result<Vec<RemoteEntry>, CloudError> {
        self.check_current()?;
        let mut entries = Vec::new();
        self.backend
            .list(self.scope.space_id(), path, &mut |mut entry| {
                if entries.len() >= MAX_DIRECTORY_CHILDREN {
                    return Err(CloudError::new(
                        ErrorKind::Unsupported,
                        "Vault directory exceeds the provider limit",
                    ));
                }
                entry.writable = false;
                entries.push(entry);
                Ok(())
            })?;
        self.check_current()?;
        Ok(entries)
    }
}
#[cfg(windows)]
include!("vault_read_delete.rs");

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn trusted_profile_origin_and_client_generation_are_distinct_from_subject() {
        let client =
            OpenCloudClient::new("https://synthetic.invalid", "synthetic-token".into()).unwrap();
        let profile = format!("profile-{}", "a".repeat(32));
        let trusted = ProviderScope::new(
            &client,
            profile.clone(),
            "actual-subject".into(),
            "https://synthetic.invalid".into(),
        )
        .unwrap();
        let own =
            VaultSessionScope::new(&profile, "https://synthetic.invalid", "space", "root").unwrap();
        assert!(check_context(&trusted, &client, &own).is_ok());
        let subject_as_profile = VaultSessionScope::new(
            "actual-subject",
            "https://synthetic.invalid",
            "space",
            "root",
        )
        .unwrap();
        assert!(check_context(&trusted, &client, &subject_as_profile).is_err());
        let foreign_origin =
            VaultSessionScope::new(&profile, "https://other.invalid", "space", "root").unwrap();
        assert!(check_context(&trusted, &client, &foreign_origin).is_err());
        client
            .set_bearer_token("rotated-synthetic-token".into())
            .unwrap();
        assert!(check_context(&trusted, &client, &own).is_err());
    }
}
