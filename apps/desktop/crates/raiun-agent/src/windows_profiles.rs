//! Account routing and durable exclusion reservations. Production activation
//! is enabled in non-test candidates after focused native broker acceptance.
use super::windows_profile_registry::{Registry, RootReservation, SourceKind, SourceReservation};
use super::*;
use std::collections::BTreeMap;

#[allow(dead_code)] // Activated only by the verified recovery-store migration.
#[path = "windows_recovery_witness.rs"]
mod recovery_witness;

#[cfg(all(test, debug_assertions))]
#[path = "windows_headless_broker_test.rs"]
mod windows_headless_broker_test;

#[cfg(all(test, debug_assertions))]
#[path = "windows_headless_mount_test.rs"]
mod windows_headless_mount_test;

#[cfg(all(test, debug_assertions))]
#[path = "windows_headless_cli_test.rs"]
mod windows_headless_cli_test;

#[cfg(all(test, debug_assertions))]
#[path = "windows_headless_write_test.rs"]
mod windows_headless_write_test;

#[cfg(all(test, debug_assertions))]
#[path = "windows_headless_edits_native_test.rs"]
mod windows_headless_edits_native_test;

#[cfg(all(test, debug_assertions))]
#[path = "windows_headless_busy_test.rs"]
mod windows_headless_busy_test;

#[cfg(all(test, debug_assertions))]
#[path = "windows_headless_streamed_test.rs"]
pub(super) mod windows_headless_streamed_test;

#[cfg(test)]
#[path = "windows_headless_directory_test.rs"]
pub(super) mod windows_headless_directory_test;

struct BrokerState {
    registry: Registry,
    runtimes: BTreeMap<String, Arc<WindowsAgent>>,
}
pub(super) struct WindowsProfiles {
    source_admissions: SharedSourceAdmissions,
    vault_sessions: Arc<raiun_vault::session::VaultSessionCoordinator>,
    storage: Option<DpapiSessionStore>,
    #[cfg(test)]
    synthetic_registry: Option<Arc<Mutex<Vec<u8>>>>,
    state: Mutex<BrokerState>,
    mutation_gate: Mutex<()>,
}

impl WindowsProfiles {
    fn open(storage: DpapiSessionStore) -> Result<Arc<Self>, String> {
        let bytes = storage
            .load_profile_registry()
            .map_err(|_| "Could not read the account registry")?;
        let mut registry = Registry::decode_or_default(bytes.as_deref())?;
        let sqlite = if cfg!(test) {
            None
        } else {
            selected_sqlite_recovery(&storage, &registry)?
        };
        if sqlite.is_some()
            && !raiun_cloudfiles_windows::streamed_store::SQLITE_RECOVERY_RUNTIME_READY
        {
            return Err("The selected SQLite recovery backend is unavailable in this build".into());
        }
        // A version-1 registry (no recovery journal) is upgraded to Registry2
        // by the first protected witness of the one-way packed migration
        // below; an Importing/Live Registry2 reopens the existing pack. No
        // legacy producer or store opens before that owner is installed.
        // Active-session pointers are deliberately insufficient here: logout
        // preserves registered roots while revoking startup credentials.
        let ids = registry.profiles().keys().cloned().collect::<Vec<_>>();
        for id in &ids {
            let profile = storage
                .for_profile(id)
                .map_err(|_| "Account storage is unavailable")?;
            for bytes in profile
                .load_root_config_inventory(id)
                .map_err(|_| "Could not inventory saved account roots")?
            {
                let metadata = decode_root_metadata(&bytes, id)?;
                registry = registry.with_reserved_root(
                    id,
                    RootReservation::new(
                        metadata.path,
                        metadata.volume_serial,
                        metadata.file_index,
                        true,
                    )?,
                )?;
            }
        }
        registry = inventory_saved_source_exclusions(&storage, registry)?;
        validate_separation(&registry)?;
        let encoded = registry.encode()?;
        if bytes.as_deref() != Some(encoded.as_slice()) {
            storage
                .save_profile_registry(&encoded)
                .map_err(|_| "Could not save the account registry")?;
        }
        // No runtime/auth refresh starts until every profile's metadata and
        // exclusions have been admitted and the migration is durable.
        let source_admissions = Arc::new(Mutex::new(Arc::new(registry.clone())));
        // One application-wide owner enforces the global unlocked-session cap
        // and KDF permit across every account, including newly added profiles.
        let vault_sessions = Arc::new(raiun_vault::session::VaultSessionCoordinator::new());
        // The broker exists (no runtimes yet) so the protected registry
        // witness can bind its exact current registry image during migration.
        let broker = Arc::new(Self {
            source_admissions: source_admissions.clone(),
            vault_sessions: vault_sessions.clone(),
            storage: Some(storage),
            #[cfg(test)]
            synthetic_registry: None,
            state: Mutex::new(BrokerState {
                registry: registry.clone(),
                runtimes: BTreeMap::new(),
            }),
            mutation_gate: Mutex::new(()),
        });
        if let Some(selection) = sqlite {
            broker.attach_sqlite_recovery(&selection)?;
        } else {
            broker.attach_packed_recovery()?;
        }
        let mut runtimes = BTreeMap::new();
        // Reservation inventory above includes retired profiles. Only active
        // profiles receive runtimes or restore credentials at startup.
        for id in ids.into_iter().filter(|id| {
            registry
                .profiles()
                .get(id)
                .is_some_and(|record| !record.removed())
        }) {
            let store = DpapiStore::for_profile(&id)?;
            let runtime = Arc::new(WindowsAgent::new_for_profile_with_services(
                &id,
                store,
                Some(source_admissions.clone()),
                vault_sessions.clone(),
            )?);
            runtime.attach_existing_file_save_owner()?;
            runtimes.insert(id.clone(), runtime);
        }
        broker
            .state
            .lock()
            .map_err(|_| "Account broker state is unavailable")?
            .runtimes = runtimes;
        Ok(broker)
    }

    fn attach_sqlite_recovery(
        self: &Arc<Self>,
        selection: &raiun_cloudfiles_windows::streamed_store::SqliteRecoverySelection,
    ) -> Result<(), String> {
        let storage = DpapiSessionStore::current_user_existing_desktop_recovery()
            .map_err(|_| "The selected SQLite recovery state needs attention")?;
        if !self.storage.as_ref().is_some_and(|base| {
            base.local_edit_state_directory() == storage.local_edit_state_directory()
        }) {
            return Err("The selected SQLite recovery state does not match the broker".into());
        }
        let protector = Arc::new(
            raiun_cloudfiles_windows::DpapiEditRecordProtector::from_existing_desktop_recovery_store(&storage)
                .map_err(|_| "The selected SQLite recovery protector needs attention")?,
        );
        let witness = self.recovery_witness_store(protector.clone(), None);
        raiun_cloudfiles_windows::streamed_store::open_selected_sqlite_recovery(
            &storage,
            protector,
            super::windows_recovery_policy::directory_storage_policy()?,
            selection,
            witness,
        )
        .map_err(|error| format!("The selected SQLite recovery state needs attention ({error:?})"))
    }

    /// One-way format-3 cutover for this user's protected recovery state root:
    /// migrate the loose tree once (first start of this binary) or reopen the
    /// Live pack, then install the single process-wide owner every store open
    /// is routed to. Any failure keeps its retained native capsule for the
    /// process lifetime (sticky hold) and refuses startup; there is no retry,
    /// repair or loose fallback.
    fn attach_packed_recovery(self: &Arc<Self>) -> Result<(), String> {
        const ATTENTION: &str =
            "Protected recovery storage needs attention; pending files have been kept";
        // Broker unit tests (incl. the durable-reopen lifecycle test, which
        // opens a second broker in one process) run against the current-user
        // DPAPI store: they must never migrate or reopen a REAL recovery root,
        // and a second install per process is refused (Busy) by design.
        if cfg!(test) {
            return Ok(());
        }
        let storage = self
            .storage
            .as_ref()
            .ok_or_else(|| format!("{ATTENTION} (open: broker_storage)"))?;
        let dpapi = raiun_cloudfiles_windows::DpapiEditRecordProtector::current_user()
            .map_err(|_| format!("{ATTENTION} (open: protector)"))?;
        // The witness binds storage.local_edit_state_directory(); the stores
        // use the protector's state directory. They must be the same root.
        if dpapi.local_state_directory() != storage.local_edit_state_directory() {
            return Err(format!("{ATTENTION} (open: state_root_mismatch)"));
        }
        let state_directory = storage.local_edit_state_directory().to_path_buf();
        let protector: Arc<dyn raiun_cloudfiles_windows::EditRecordProtector> = Arc::new(dpapi);
        let policy = super::windows_recovery_policy::directory_storage_policy()?;
        let gui_state = !super::mount_only();
        let broker = Arc::clone(self);
        let witness_protector = Arc::clone(&protector);
        // Offline compaction (inert while disabled; never reached when off):
        // resolve a pending marker strictly before the open and before any
        // runtime, under this process's lifetime broker.lock. A fresh run
        // needs the one-shot request file (S7).
        // Fixed-label startup errors are also persisted (compaction builds
        // only) because the GUI discards the agent's stderr.
        let record = |detail: String| {
            raiun_cloudfiles_windows::record_recovery_startup_error(&state_directory, &detail);
            detail
        };
        if raiun_cloudfiles_windows::RECOVERY_COMPACTION_ENABLED {
            raiun_cloudfiles_windows::run_recovery_compaction_before_attach(
                &state_directory,
                gui_state,
                Arc::clone(&protector),
                policy,
                &|planned| broker.recovery_witness_store(Arc::clone(&witness_protector), planned),
            )
            .map_err(|stop| record(format!("{ATTENTION} (compaction: {})", stop.label)))?;
        }
        let result = raiun_cloudfiles_windows::open_or_migrate_packed_recovery(
            &state_directory,
            gui_state,
            protector,
            policy,
            &|planned| broker.recovery_witness_store(Arc::clone(&witness_protector), planned),
        );
        match result {
            // The installed owner (and this handle's owner) live for the
            // process; stores and the dispatcher look it up process-wide.
            // Compaction post-Live content check (inert while disabled):
            // before attach returns, so no runtime or mount starts on a
            // mismatched store. Nothing is rolled back or deleted.
            Ok(handle) if raiun_cloudfiles_windows::RECOVERY_COMPACTION_ENABLED => {
                raiun_cloudfiles_windows::finish_recovery_compaction_after_live(
                    &handle,
                    &state_directory,
                    gui_state,
                    &|planned| {
                        broker.recovery_witness_store(Arc::clone(&witness_protector), planned)
                    },
                )
                .map_err(|stop| record(format!("{ATTENTION} (compaction: {})", stop.label)))
            }
            Ok(_handle) => Ok(()),
            Err(error) => {
                // Fixed stage label + error variant only: no path/id/content.
                let detail = format!(
                    "{ATTENTION} (open: {} {:?})",
                    raiun_cloudfiles_windows::packed_recovery_open_stage(),
                    error.error()
                );
                // Keep the actual native owners retained (sticky RootHold).
                std::mem::forget(error);
                Err(record(detail))
            }
        }
    }

    /// Metadata-only broker for the preserving migration. The caller retains
    /// the original process-wide broker lease. No profile runtime, credential
    /// refresh, provider, file-save owner, registration or network work starts.
    /// Existing registry bytes are not rewritten merely by opening this view.
    pub(super) fn open_for_recovery_migration(
        storage: DpapiSessionStore,
    ) -> Result<Arc<Self>, String> {
        storage
            .verify_existing_desktop_recovery()
            .map_err(|_| "Could not verify the existing Desktop account storage")?;
        let bytes = storage
            .load_profile_registry()
            .map_err(|_| "Could not read the account registry")?
            .ok_or("The Desktop account registry is missing")?;
        let registry = Registry::decode_or_default(Some(&bytes))?;
        Self::recovery_maintenance_broker(storage, registry)
    }

    fn recovery_maintenance_broker(
        storage: DpapiSessionStore,
        registry: Registry,
    ) -> Result<Arc<Self>, String> {
        validate_separation(&registry)?;
        let source_admissions = Arc::new(Mutex::new(Arc::new(registry.clone())));
        Ok(Arc::new(Self {
            source_admissions,
            vault_sessions: Arc::new(raiun_vault::session::VaultSessionCoordinator::new()),
            storage: Some(storage),
            #[cfg(test)]
            synthetic_registry: None,
            state: Mutex::new(BrokerState {
                registry,
                runtimes: BTreeMap::new(),
            }),
            mutation_gate: Mutex::new(()),
        }))
    }

    #[cfg(test)]
    pub(super) fn for_isolated_lifecycle_fixture(
        storage: DpapiSessionStore,
        registry: Registry,
        runtime: Arc<WindowsAgent>,
    ) -> Result<Self, String> {
        if registry.selected() != Some(runtime.profile_scope.as_str()) {
            return Err("Fixture profile mismatch".into());
        }
        let source_admissions = runtime
            .source_admissions
            .clone()
            .ok_or("Fixture admissions missing")?;
        storage
            .save_profile_registry(&registry.encode()?)
            .map_err(|_| "Fixture registry persistence failed")?;
        let mut runtimes = BTreeMap::new();
        runtimes.insert(runtime.profile_scope.clone(), runtime.clone());
        Ok(Self {
            source_admissions,
            vault_sessions: runtime.vault_sessions.clone(),
            storage: Some(storage),
            #[cfg(test)]
            synthetic_registry: None,
            state: Mutex::new(BrokerState { registry, runtimes }),
            mutation_gate: Mutex::new(()),
        })
    }

    #[cfg(test)]
    fn for_synthetic_lifecycle_fixture(
        registry: Registry,
        runtimes: Vec<Arc<WindowsAgent>>,
    ) -> Result<Self, String> {
        let source_admissions = runtimes
            .first()
            .and_then(|runtime| runtime.source_admissions.clone())
            .ok_or("Synthetic fixture admissions missing")?;
        let vault_sessions = runtimes
            .first()
            .map(|runtime| runtime.vault_sessions.clone())
            .ok_or("Synthetic fixture runtimes missing")?;
        let mut runtime_map = BTreeMap::new();
        for runtime in runtimes {
            if registry
                .profiles()
                .get(&runtime.profile_scope)
                .is_none_or(|record| record.removed())
            {
                return Err("Synthetic runtime is not an active profile".into());
            }
            runtime_map.insert(runtime.profile_scope.clone(), runtime);
        }
        if registry
            .selected()
            .is_some_and(|selected| !runtime_map.contains_key(selected))
        {
            return Err("Synthetic selected runtime is missing".into());
        }
        if registry
            .profiles()
            .iter()
            .any(|(id, record)| !record.removed() && !runtime_map.contains_key(id))
        {
            return Err("Synthetic active runtime is missing".into());
        }
        let encoded = registry.encode()?;
        Ok(Self {
            source_admissions,
            vault_sessions,
            storage: None,
            #[cfg(test)]
            synthetic_registry: Some(Arc::new(Mutex::new(encoded))),
            state: Mutex::new(BrokerState {
                registry,
                runtimes: runtime_map,
            }),
            mutation_gate: Mutex::new(()),
        })
    }

    #[cfg(test)]
    pub(super) fn handle_isolated_lifecycle_session(
        &self,
        request: Value,
    ) -> Result<(Value, bool), String> {
        // Private component seam; public handle_owned keeps its false gate.
        self.dispatch_vault_session(
            windows_vault_requests::OwnedControlRequest::new(request).decode_session()?,
        )
    }

    fn resolve(&self, request: &Value) -> Result<(String, Arc<WindowsAgent>), String> {
        let state = self
            .state
            .lock()
            .map_err(|_| "Account state is unavailable")?;
        let id = match request.get("profile_id") {
            None => state
                .registry
                .selected()
                .ok_or("No active account is selected")?,
            Some(Value::String(id)) => id,
            Some(_) => return Err("Invalid profile_id".into()),
        };
        if state
            .registry
            .profiles()
            .get(id)
            .is_none_or(|record| record.removed())
        {
            return Err("Account has been removed".into());
        }
        let runtime = state
            .runtimes
            .get(id)
            .cloned()
            .ok_or("Unknown profile_id")?;
        Ok((id.into(), runtime))
    }

    fn persist(&self, registry: &Registry) -> Result<(), String> {
        // Independent snapshot lock only. Workers clone and release it before
        // any I/O and never acquire broker state/mutation/lifecycle locks.
        let mut published = self
            .source_admissions
            .lock()
            .map_err(|_| "Source admission is unavailable")?;
        let bytes = registry.encode()?;
        if let Some(storage) = &self.storage {
            storage
                .save_profile_registry(&bytes)
                .map_err(|_| "Could not save the account registry".to_owned())?;
        } else {
            #[cfg(test)]
            {
                *self
                    .synthetic_registry
                    .as_ref()
                    .ok_or("Synthetic account persistence is unavailable")?
                    .lock()
                    .map_err(|_| "Synthetic account persistence is unavailable")? = bytes;
            }
            #[cfg(not(test))]
            return Err("Account storage is unavailable".into());
        }
        *published = Arc::new(registry.clone());
        Ok(())
    }

    fn new_runtime(&self, id: &str) -> Result<Arc<WindowsAgent>, String> {
        #[cfg(test)]
        if self.storage.is_none() {
            return Ok(super::tests::synthetic_profile_runtime(
                id,
                Some(self.source_admissions.clone()),
                self.vault_sessions.clone(),
            )
            .0);
        }
        let runtime = Arc::new(WindowsAgent::new_for_profile_with_services(
            id,
            DpapiStore::for_profile(id)?,
            Some(self.source_admissions.clone()),
            self.vault_sessions.clone(),
        )?);
        runtime.attach_existing_file_save_owner()?;
        Ok(runtime)
    }

    pub(super) fn refresh_all(&self) -> Result<(), String> {
        let runtimes = self
            .state
            .lock()
            .map_err(|_| "Account state is unavailable")?
            .runtimes
            .values()
            .cloned()
            .collect::<Vec<_>>();
        for runtime in runtimes {
            runtime.maybe_start_refresh()?;
            if let Some(request) = runtime.headless_configured_mount_request()? {
                if let Err(error) = self.handle(&request) {
                    if let Ok(mut state) = runtime.state.lock() {
                        state.error = Some(error);
                    }
                }
            }
        }
        Ok(())
    }

    pub(super) fn stop_all(&self) -> Result<(), String> {
        let runtimes = self
            .state
            .lock()
            .map_err(|_| "Account state is unavailable")?
            .runtimes
            .values()
            .cloned()
            .collect::<Vec<_>>();
        let mut error = None;
        for runtime in runtimes {
            if let Err(next) = runtime.stop_and_join() {
                error.get_or_insert(next);
            }
        }
        error.map_or(Ok(()), Err)
    }

    fn handle_owned(
        &self,
        request: windows_vault_requests::OwnedControlRequest,
    ) -> Result<(Value, bool), String> {
        runtime_mode()?.validate_request(request.value())?;
        if request.value().get("action").and_then(Value::as_str) == Some("vault_create") {
            let request = request.decode_create()?;
            if !WINDOWS_VAULT_SESSIONS_ENABLED {
                return Err("Windows vault sessions are not available yet".into());
            }
            return self.dispatch_vault_create(request);
        }
        if request.value().get("action").and_then(Value::as_str) == Some("vault_copy_verify_start")
        {
            reject_control_secret_request(request.value())?;
            if !WINDOWS_VAULT_SESSIONS_ENABLED {
                return Err("Windows vault sessions are unavailable".into());
            }
            let gate = self
                .mutation_gate
                .lock()
                .map_err(|_| "Vault changes are unavailable")?;
            let (_, runtime) = self.resolve(request.value())?;
            let (result, release) =
                runtime.prepare_windows_vault_copy_verification(request.value())?;
            drop(gate);
            if let Some(release) = release {
                let _ = release.send(());
            }
            return Ok((result, false));
        }
        if matches!(
            request.value().get("action").and_then(Value::as_str),
            Some("vault_copy_start" | "vault_move_start")
        ) {
            reject_control_secret_request(request.value())?;
            if !WINDOWS_VAULT_SESSIONS_ENABLED {
                return Err("Windows vault sessions are unavailable".into());
            }
            let gate = self
                .mutation_gate
                .lock()
                .map_err(|_| "Vault changes are unavailable")?;
            let (_, runtime) = self.resolve(request.value())?;
            let (result, release) = runtime.prepare_windows_vault_copy(request.value())?;
            drop(gate);
            if let Some(release) = release {
                let _ = release.send(());
            }
            return Ok((result, false));
        }
        let session_action = request
            .value()
            .get("action")
            .and_then(Value::as_str)
            .is_some_and(|action| {
                matches!(
                    action,
                    "vault_unlock" | "vault_unlock_offline" | "vault_lock" | "vault_forget"
                )
            });
        if !session_action {
            return self.handle(request.value());
        }
        let request = request.decode_session()?;
        if !WINDOWS_VAULT_SESSIONS_ENABLED {
            return Err("Windows vault sessions are not available yet".into());
        }
        self.dispatch_vault_session(request)
    }

    fn dispatch_vault_create(
        &self,
        request: windows_vault_requests::create_requests::VaultCreateRequest,
    ) -> Result<(Value, bool), String> {
        let _gate = self
            .mutation_gate
            .lock()
            .map_err(|_| "Vault changes are unavailable")?;
        let (profile, runtime) = {
            let state = self
                .state
                .lock()
                .map_err(|_| "Account state is unavailable")?;
            let profile = request
                .target
                .profile_id
                .as_deref()
                .or(state.registry.selected())
                .ok_or("No active account is selected")?
                .to_owned();
            if state
                .registry
                .profiles()
                .get(&profile)
                .is_none_or(|record| record.removed())
            {
                return Err("Account has been removed".into());
            }
            let runtime = state
                .runtimes
                .get(&profile)
                .cloned()
                .ok_or("Unknown profile_id")?;
            (profile, runtime)
        };
        let _credential_operation = runtime
            .vault_credential_operation
            .lock()
            .map_err(|_| "Vault credential changes are unavailable")?;
        let prepared = runtime.prepare_windows_vault_create(request)?;
        {
            let mut state = self
                .state
                .lock()
                .map_err(|_| "Account state is unavailable")?;
            if state
                .runtimes
                .get(&profile)
                .is_none_or(|active| !Arc::ptr_eq(active, &runtime))
            {
                return Err("The vault account runtime changed".into());
            }
            runtime.check_vault_preparation(&prepared)?;
            // Write the historical encrypted-location exclusion BEFORE
            // any live route can expose a native decrypted identity.
            let next = state
                .registry
                .with_reserved_vault(&profile, prepared.reservation.clone())?;
            self.persist(&next)?;
            state.registry = next;
        }
        Ok((runtime.publish_windows_vault_unlock(prepared)?, false))
    }

    // The public action gate is deliberately outside this shared implementation.
    // Isolated component fixtures can call this private seam without enabling
    // production RPC acceptance or replacing any authority checks below.
    fn dispatch_vault_session(
        &self,
        request: windows_vault_requests::session_requests::VaultSessionRequest,
    ) -> Result<(Value, bool), String> {
        let _gate = self
            .mutation_gate
            .lock()
            .map_err(|_| "Vault changes are unavailable")?;
        match request {
            windows_vault_requests::session_requests::VaultSessionRequest::OfflineUnlock {
                target,
                mut password,
                pin,
            } => {
                let runtime = {
                    let state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    let profile = target
                        .profile_id
                        .as_deref()
                        .or(state.registry.selected())
                        .ok_or("No active account is selected")?;
                    if state
                        .registry
                        .profiles()
                        .get(profile)
                        .is_none_or(|p| p.removed())
                    {
                        return Err("Account has been removed".into());
                    }
                    state
                        .runtimes
                        .get(profile)
                        .cloned()
                        .ok_or("Unknown profile_id")?
                };
                let _operation = runtime
                    .vault_credential_operation
                    .lock()
                    .map_err(|_| "Vault changes are unavailable")?;
                Ok((
                    runtime.unlock_windows_cached_vault(&target, &mut password, pin.as_ref())?,
                    false,
                ))
            }
            windows_vault_requests::session_requests::VaultSessionRequest::Unlock {
                target,
                mut credential,
            } => {
                let (profile, runtime) = {
                    let state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    let profile = target
                        .profile_id
                        .as_deref()
                        .or(state.registry.selected())
                        .ok_or("No active account is selected")?
                        .to_owned();
                    if state
                        .registry
                        .profiles()
                        .get(&profile)
                        .is_none_or(|record| record.removed())
                    {
                        return Err("Account has been removed".into());
                    }
                    let runtime = state
                        .runtimes
                        .get(&profile)
                        .cloned()
                        .ok_or("Unknown profile_id")?;
                    (profile, runtime)
                };
                let _credential_operation = runtime
                    .vault_credential_operation
                    .lock()
                    .map_err(|_| "Vault credential changes are unavailable")?;
                let prepared = runtime.prepare_windows_vault_unlock(&target, &mut credential)?;
                {
                    let mut state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    if state
                        .runtimes
                        .get(&profile)
                        .is_none_or(|active| !Arc::ptr_eq(active, &runtime))
                    {
                        return Err("The vault account runtime changed".into());
                    }
                    runtime.check_vault_preparation(&prepared)?;
                    // Write the historical encrypted-location exclusion BEFORE
                    // any live route can expose a native decrypted identity.
                    let next = state
                        .registry
                        .with_reserved_vault(&profile, prepared.reservation.clone())?;
                    self.persist(&next)?;
                    state.registry = next;
                }
                Ok((runtime.publish_windows_vault_unlock(prepared)?, false))
            }
            windows_vault_requests::session_requests::VaultSessionRequest::ForgetSaved {
                target,
            } => {
                let runtime = {
                    let state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    let profile = target
                        .profile_id
                        .as_deref()
                        .or(state.registry.selected())
                        .ok_or("No active account is selected")?;
                    if state
                        .registry
                        .profiles()
                        .get(profile)
                        .is_none_or(|record| record.removed())
                    {
                        return Err("Account has been removed".into());
                    }
                    state
                        .runtimes
                        .get(profile)
                        .cloned()
                        .ok_or("Unknown profile_id")?
                };
                let _credential_operation = runtime
                    .vault_credential_operation
                    .lock()
                    .map_err(|_| "Vault credential changes are unavailable")?;
                Ok((runtime.forget_windows_vault_password(&target)?, false))
            }
            windows_vault_requests::session_requests::VaultSessionRequest::Lock { target } => {
                let runtime = {
                    let state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    let profile = target
                        .profile_id
                        .as_deref()
                        .or(state.registry.selected())
                        .ok_or("No active account is selected")?;
                    if state
                        .registry
                        .profiles()
                        .get(profile)
                        .is_none_or(|record| record.removed())
                    {
                        return Err("Account has been removed".into());
                    }
                    state
                        .runtimes
                        .get(profile)
                        .cloned()
                        .ok_or("Unknown profile_id")?
                };
                let _credential_operation = runtime
                    .vault_credential_operation
                    .lock()
                    .map_err(|_| "Vault credential changes are unavailable")?;
                Ok((runtime.lock_windows_vault(&target)?, false))
            }
        }
    }

    pub(super) fn handle(&self, request: &Value) -> Result<(Value, bool), String> {
        runtime_mode()?.validate_request(request)?;
        reject_control_secret_request(request)?;
        let action = request
            .get("action")
            .and_then(Value::as_str)
            .ok_or("Missing action")?;
        if action == "status" && request.get("profile_id").is_none() {
            let no_active_account = self
                .state
                .lock()
                .map_err(|_| "Account state is unavailable")?
                .registry
                .selected()
                .is_none();
            if no_active_account {
                let mut status = json!({
                    "connected":false,
                    "offline":false,
                    "mounted":false,
                    "account_switch_supported":true,
                    "accounts_empty":true,
                    "agent_version":env!("CARGO_PKG_VERSION"),
                    "session_cleanup_uncertain":false
                });
                windows_headless::annotate_status(&mut status, runtime_mode()?);
                return Ok((status, false));
            }
        }
        match action {
            "shutdown" => Ok((json!({"stopping":true}), true)),
            "accounts" => {
                let (selected, profiles, removed_items) = {
                    let state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    (
                        state.registry.selected().map(str::to_owned),
                        state
                            .registry
                            .profiles()
                            .iter()
                            .filter(|(_, record)| !record.removed())
                            .map(|(id, record)| {
                                (
                                    id.clone(),
                                    record.label().to_owned(),
                                    state.runtimes[id].clone(),
                                )
                            })
                            .collect::<Vec<_>>(),
                        state
                            .registry
                            .profiles()
                            .iter()
                            .filter(|(_, record)| record.removed())
                            .map(|(id, record)| {
                                json!({
                                    "id":id,
                                    "label":record.label(),
                                    "local_data_preserved":true
                                })
                            })
                            .collect::<Vec<_>>(),
                    )
                };
                let mut items = Vec::new();
                for (id, label, runtime) in profiles {
                    let mut status = runtime.status()?;
                    status["profile_label"] = json!(label);
                    status["account_setup_requires_sign_in"] = json!(true);
                    status["account_switch_supported"] = json!(WINDOWS_ACCOUNTS_ENABLED);
                    items.push(json!({"id":id,"label":label,"status":status}));
                }
                Ok((
                    json!({
                        "account_removal_supported": !mount_only(),
                        "selected": selected,
                        "items": items,
                        "removed_items": removed_items
                    }),
                    false,
                ))
            }
            "windows_recovery_retry" => {
                let (id, runtime) = self.resolve(request)?;
                if self
                    .state
                    .lock()
                    .map_err(|_| "Account state is unavailable")?
                    .registry
                    .selected()
                    != Some(id.as_str())
                {
                    return Err("The selected account changed; review saved edits again".into());
                }
                // Do not hold broker mutation/state locks through a file
                // transfer. Runtime generation/root fences govern the admitted
                // operation, and account shutdown must remain able to revoke it.
                runtime.handle_request(request)
            }
            "guest_permissions" | "guest_invite" | "guest_update" | "guest_revoke" => {
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Account changes are unavailable")?;
                let (id, runtime) = self.resolve(request)?;
                if action != "guest_permissions"
                    && self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?
                        .registry
                        .selected()
                        != Some(id.as_str())
                {
                    return Err("The selected account changed; review guest access again".into());
                }
                runtime.handle_request(request)
            }
            "sharing_capabilities"
            | "sharing_inventory"
            | "sharing_owned_settings"
            | "sharing_owned_update"
            | "sharing_owned_revoke"
            | "sharing_permissions"
            | "sharing_recipients"
            | "sharing_invite"
            | "sharing_update"
            | "sharing_revoke"
            | "sharing_link_create"
            | "sharing_link_revoke" => {
                let parsed = crate::sharing_wire::Request::parse(request)?;
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Account changes are unavailable")?;
                let (id, runtime) = self.resolve(request)?;
                if parsed.mutating()
                    && self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?
                        .registry
                        .selected()
                        != Some(id.as_str())
                {
                    return Err("The selected account changed; review sharing again".into());
                }
                runtime.handle_request(request)
            }
            "windows_device_cache_quota_set" => {
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Account changes are unavailable")?;
                let (id, runtime) = self.resolve(request)?;
                if request.get("profile_id").and_then(Value::as_str) != Some(id.as_str())
                    || self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?
                        .registry
                        .selected()
                        != Some(id.as_str())
                {
                    return Err(
                        "The selected account changed; review storage settings again".into(),
                    );
                }
                runtime.handle_request(request)
            }
            "account_select" => {
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Account changes are unavailable")?;
                let id = request
                    .get("profile_id")
                    .and_then(Value::as_str)
                    .ok_or("Missing profile_id")?;
                let mut state = self
                    .state
                    .lock()
                    .map_err(|_| "Account state is unavailable")?;
                let next = state.registry.with_selected(id)?;
                self.persist(&next)?;
                state.registry = next;
                // Selection neither revokes credentials nor drains any runtime.
                Ok((json!({}), false))
            }
            "vault_list" => {
                // Hold selection/removal stable through read-only publication.
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Encrypted folder browsing is unavailable")?;
                let (id, runtime) = self.resolve(request)?;
                {
                    let state = self
                        .state
                        .lock()
                        .map_err(|_| "Encrypted folder browsing is unavailable")?;
                    if state.registry.selected() != Some(id.as_str()) {
                        return Err(
                            "Encrypted folder browsing requires the selected account".into()
                        );
                    }
                }
                Ok((runtime.browse_windows_vault(request)?, false))
            }
            "account_rename" => {
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Account changes are unavailable")?;
                let id = request
                    .get("profile_id")
                    .and_then(Value::as_str)
                    .ok_or("Missing profile_id")?;
                let expected_label = request
                    .get("expected_label")
                    .and_then(Value::as_str)
                    .ok_or("Missing expected_label")?;
                let label = request
                    .get("label")
                    .and_then(Value::as_str)
                    .ok_or("Missing label")?;
                let mut state = self
                    .state
                    .lock()
                    .map_err(|_| "Account state is unavailable")?;
                let next = state.registry.with_renamed(id, expected_label, label)?;
                self.persist(&next)?;
                state.registry = next;
                let label = state.registry.profiles()[id].label();
                Ok((
                    json!({
                        "renamed_profile_id":id,
                        "label":label,
                        "selected":id
                    }),
                    false,
                ))
            }
            "account_remove" => {
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Account changes are unavailable")?;
                if request.get("confirm").and_then(Value::as_bool) != Some(true) {
                    return Err("Confirm removal of this account".into());
                }
                let id = request
                    .get("profile_id")
                    .and_then(Value::as_str)
                    .ok_or("Missing profile_id")?;
                let expected_generation = request
                    .get("expected_auth_generation")
                    .and_then(Value::as_u64)
                    .ok_or("Missing expected_auth_generation")?;
                let fallback = {
                    let state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    if state.registry.selected() != Some(id) {
                        return Err("Only the selected account can be removed".into());
                    }
                    state
                        .registry
                        .profiles()
                        .get(id)
                        .filter(|record| !record.removed())
                        .ok_or("Account has already been removed")?;
                    state
                        .registry
                        .profiles()
                        .iter()
                        .find(|(other, record)| other.as_str() != id && !record.removed())
                        .map(|(other, _)| other.clone())
                };
                let runtime = {
                    let state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    state
                        .runtimes
                        .get(id)
                        .cloned()
                        .ok_or("Account runtime is unavailable")?
                };
                runtime.begin_retirement(expected_generation)?;
                let removal = (|| {
                    let result = runtime.logout()?;
                    if result["session_cleanup_uncertain"] == true {
                        return Err(
                            "Signed out, but protected sign-in cleanup is uncertain; retry removal"
                                .into(),
                        );
                    }
                    runtime.stop_and_join()?;
                    let mut state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    if state.registry.selected() != Some(id)
                        || state
                            .runtimes
                            .get(id)
                            .is_none_or(|active| !Arc::ptr_eq(active, &runtime))
                    {
                        return Err("The account changed during removal".into());
                    }
                    let next = state.registry.with_retired(id, fallback.as_deref())?;
                    self.persist(&next)?;
                    state.registry = next;
                    state.runtimes.remove(id);
                    Ok(json!({
                        "removed_profile_id":id,
                        "selected":fallback,
                        "local_data_preserved":true,
                        "credentials_revoked":true
                    }))
                })();
                if removal.is_err() {
                    runtime.cancel_retirement();
                }
                removal.map(|response| (response, false))
            }
            "account_restore" => {
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Account changes are unavailable")?;
                if request.get("confirm").and_then(Value::as_bool) != Some(true) {
                    return Err("Confirm restoration of this account".into());
                }
                let id = request
                    .get("profile_id")
                    .and_then(Value::as_str)
                    .ok_or("Missing profile_id")?;
                let mut state = self
                    .state
                    .lock()
                    .map_err(|_| "Account state is unavailable")?;
                if !state
                    .registry
                    .profiles()
                    .get(id)
                    .is_some_and(|record| record.removed())
                {
                    return Err("Account is not removed".into());
                }
                let runtime = self.new_runtime(id)?;
                // Retired profiles must never silently regain OAuth or saved
                // vault-password authority, including tombstones from an older
                // process that exited before its final cleanup.
                let had_restored_sign_in_state = {
                    let runtime_state = runtime
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    runtime_state.session.is_some()
                        || runtime_state.online_authenticated
                        || runtime_state.root_configuration.is_some()
                };
                let result = runtime.logout()?;
                if result["session_cleanup_uncertain"] == true {
                    return Err(
                        "Protected sign-in cleanup is uncertain; account was not restored".into(),
                    );
                }
                if had_restored_sign_in_state {
                    return Err(
                        "Saved sign-in state was cleared; retry account restoration while signed out"
                            .into(),
                    );
                }
                {
                    let runtime_state = runtime
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    if runtime_state.session.is_some()
                        || runtime_state.online_authenticated
                        || runtime_state.root_configuration.is_some()
                    {
                        return Err(
                            "The restored account still has sign-in state; it was not activated"
                                .into(),
                        );
                    }
                }
                let next = state.registry.with_restored(id)?;
                self.persist(&next)?;
                state.registry = next;
                state.runtimes.insert(id.to_owned(), runtime);
                Ok((
                    json!({
                        "restored_profile_id":id,
                        "selected":state.registry.selected(),
                        "sign_in_required":true
                    }),
                    false,
                ))
            }
            "account_add" => {
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Account changes are unavailable")?;
                if request.get("cloud_root").is_some() {
                    return Err(
                        "Add the Windows account first, then sign in and choose its drive folder"
                            .into(),
                    );
                }
                let label = request
                    .get("label")
                    .and_then(Value::as_str)
                    .ok_or("Missing label")?;
                let mut state = self
                    .state
                    .lock()
                    .map_err(|_| "Account state is unavailable")?;
                let mut allocated = None;
                for _ in 0..8 {
                    let mut bytes = [0_u8; 16];
                    getrandom::fill(&mut bytes).map_err(|_| "Could not allocate an account ID")?;
                    let id = format!(
                        "profile-{}",
                        bytes
                            .iter()
                            .map(|byte| format!("{byte:02x}"))
                            .collect::<String>()
                    );
                    if !state.registry.profiles().contains_key(&id) {
                        allocated = Some(id);
                        break;
                    }
                }
                let id = allocated.ok_or("Could not allocate an account ID")?;
                let next = state.registry.with_added(&id, label)?;
                let runtime = self.new_runtime(&id)?;
                self.persist(&next)?;
                state.registry = next;
                state.runtimes.insert(id.clone(), runtime);
                Ok((json!({"id":id}), false))
            }
            "configure" | "configure_root" | "mount" => {
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Account changes are unavailable")?;
                let (id, runtime) = self.resolve(request)?;
                if action == "mount" && request.get("cloud_root").is_none() {
                    return runtime.handle_request(request);
                }
                let path = request
                    .get("cloud_root")
                    .and_then(Value::as_str)
                    .ok_or("Choose a Windows drive folder")?;
                let previous = {
                    let state = runtime
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    if state.session.is_none()
                        || !state.online_authenticated
                        || state.authenticating
                        || state.refreshing
                        || state.logout_pending
                        || state.session_cleanup_uncertain
                    {
                        return Err("Connect this account before choosing a drive folder".into());
                    }
                    state.root_configuration.clone()
                };
                // Keep the same root pinned across reservation publication and
                // the existing authenticated configure operation's revalidation.
                let lease = match previous.as_ref().filter(|root| {
                    root.registration_ownership
                        .as_ref()
                        .is_some_and(|owner| owner.state != "prepared_not_registered")
                }) {
                    Some(root) => pin_registered_configured_root(
                        Path::new(path),
                        raiun_cloudfiles_windows::ConfiguredRootIdentity {
                            volume_serial: root.volume_serial,
                            file_index: root.file_index,
                        },
                    ),
                    None => pin_configured_root(Path::new(path)),
                }
                .map_err(root_error_text)?;
                let identity = lease.identity();
                let reservation = RootReservation::new(
                    path.into(),
                    identity.volume_serial,
                    identity.file_index,
                    true,
                )?;
                {
                    let mut state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    let next = state.registry.with_reserved_root(&id, reservation)?;
                    validate_separation(&next)?;
                    // Write ahead even if configure later fails. Retaining an
                    // extra exclusion never grants registration/account access.
                    self.persist(&next)?;
                    state.registry = next;
                }
                runtime.handle_request(request)
            }
            "pair_add" | "media_job_set" => {
                if (action == "pair_add" && !WINDOWS_FOLDER_SYNC_ENABLED)
                    || (action == "media_job_set" && !WINDOWS_MEDIA_METADATA_ENABLED)
                {
                    return Err("Cross-account folder and media setup is not enabled yet".into());
                }
                let _gate = self
                    .mutation_gate
                    .lock()
                    .map_err(|_| "Account changes are unavailable")?;
                let (id, runtime) = self.resolve(request)?;
                if matches!(windows_folder_requests::decode(request)?,
                    windows_folder_requests::FolderRequest::Media(
                        windows_media_requests::MediaRequest::Set { job, .. }) if !job.enabled)
                {
                    // The worker alone proves an exact existing-job disable
                    // before skipping its source pin. New/changed disabled jobs
                    // still require a matching durable receipt and live pin.
                    return runtime.handle_request(request);
                }
                let (reservation, pin) = runtime.prepare_source_reservation(request)?;
                {
                    let mut state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    let next = state.registry.with_reserved_source(&id, reservation)?;
                    validate_separation(&next)?;
                    // Publish the exclusion/worker receipt durably before the
                    // existing authenticated worker's document CAS or policy.
                    self.persist(&next)?;
                    state.registry = next;
                }
                let result = runtime.handle_request(request);
                pin.verify_path()
                    .map_err(|_| "The source changed; settings and recovery were preserved")?;
                result
            }
            "pair_exclusions_set" | "pair_update" => {
                if !WINDOWS_FOLDER_SYNC_ENABLED {
                    return Err("Cross-account folder setup is not enabled yet".into());
                }
                let (_, runtime) = self.resolve(request)?;
                runtime.handle_request(request)
            }
            _ => {
                let (id, runtime) = self.resolve(request)?;
                let (mut response, stop) = runtime.handle_request(request)?;
                if action == "status" {
                    let state = self
                        .state
                        .lock()
                        .map_err(|_| "Account state is unavailable")?;
                    response["profile_label"] = json!(state.registry.profiles()[&id].label());
                    response["account_setup_requires_sign_in"] = json!(true);
                    response["account_switch_supported"] = json!(WINDOWS_ACCOUNTS_ENABLED);
                }
                Ok((response, stop))
            }
        }
    }
}

// Saved engine documents reserve paths only; they cannot restore credentials or
// authorize worker execution. Run before any account runtime is constructed.
fn inventory_saved_source_exclusions(
    storage: &DpapiSessionStore,
    mut registry: Registry,
) -> Result<Registry, String> {
    use raiun_control_windows::{PinnedDirectory, PrivateDirectory};
    use raiun_engine::folder_pairs::SavedSourceExclusions;
    let parent = PinnedDirectory::open(storage.local_edit_state_directory())
        .map_err(|_| "Could not pin saved folder settings")?;
    let profiles = registry.profiles().keys().cloned().collect::<Vec<_>>();
    let known = profiles.iter().map(String::as_str).collect::<Vec<_>>();
    let entries = std::fs::read_dir(storage.local_edit_state_directory())
        .map_err(|_| "Could not inventory saved folder settings")?;
    let mut stores = 0;
    for (index, entry) in entries.enumerate() {
        if index >= 4096 {
            return Err("Saved folder inventory exceeds its entry limit".into());
        }
        let entry = entry.map_err(|_| "Saved folder inventory is unavailable")?;
        let name = entry.file_name();
        let Some(text) = name.to_str() else {
            return Err("Saved folder inventory has an invalid name".into());
        };
        if !text.to_ascii_lowercase().starts_with("folder-sync-") {
            continue;
        }
        let digest = text
            .strip_prefix("folder-sync-")
            .ok_or("Saved folder settings use a noncanonical name")?;
        if digest.len() != 64
            || !digest
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err("Saved folder settings use a noncanonical name".into());
        }
        stores += 1;
        if stores > 64 {
            return Err("Too many saved folder settings stores".into());
        }
        parent
            .verify_path()
            .map_err(|_| "Saved folder settings changed")?;
        let directory = PrivateDirectory::open_under(&parent, &name)
            .map_err(|_| "Saved folder settings are not private or changed")?;
        let Some((profile, exclusions)) =
            SavedSourceExclusions::read_windows_existing(directory, &known)
                .map_err(|_| "Saved folder settings could not be safely inventoried")?
        else {
            continue;
        };
        for source in exclusions.sources() {
            let pin = PinnedDirectory::open(source.path())
                .map_err(|_| "A saved source is unavailable; its settings were preserved")?;
            let identity = pin.identity();
            let path = source
                .path()
                .to_str()
                .ok_or("Saved source path is invalid")?;
            let kind = match source.kind() {
                raiun_engine::folder_pairs::SavedSourceKind::FolderPair => SourceKind::FolderPair,
                raiun_engine::folder_pairs::SavedSourceKind::MediaJob => SourceKind::MediaJob,
            };
            registry = registry.with_reserved_source(
                &profile,
                SourceReservation::new(
                    exclusions.scope_digest().into(),
                    kind,
                    source.id().into(),
                    RootReservation::new(
                        path.into(),
                        identity.volume_serial,
                        identity.file_index,
                        false,
                    )?,
                )?,
            )?;
            pin.verify_path()
                .map_err(|_| "A saved source changed during inventory")?;
        }
    }
    parent
        .verify_path()
        .map_err(|_| "Saved folder settings changed")?;
    Ok(registry)
}

// A reservation can be a plain directory (including an unpopulated registered
// root) or an exactly OS-registered Cloud Files root. Neither grants account
// authority. Missing/replaced/unreadable roots are never declared disjoint.
enum ReservedPin {
    Plain(raiun_control_windows::PinnedDirectory),
    Registered(raiun_cloudfiles_windows::ConfiguredRootLease),
}
fn pin_reservation(root: &RootReservation) -> Result<ReservedPin, String> {
    if let Ok(pin) = raiun_control_windows::PinnedDirectory::open(Path::new(root.path())) {
        let identity = pin.identity();
        if identity.volume_serial != root.volume_serial()
            || identity.file_index != root.file_index()
        {
            return Err("A reserved account folder changed identity".into());
        }
        return Ok(ReservedPin::Plain(pin));
    }
    if !root.may_be_registered() {
        return Err("A reserved account folder is unavailable".into());
    }
    pin_registered_configured_root(
        Path::new(root.path()),
        raiun_cloudfiles_windows::ConfiguredRootIdentity {
            volume_serial: root.volume_serial(),
            file_index: root.file_index(),
        },
    )
    .map(ReservedPin::Registered)
    .map_err(root_error_text)
}
fn validate_separation(registry: &Registry) -> Result<(), String> {
    let mut roots = Vec::new();
    for (id, profile) in registry.profiles() {
        for (root, source) in profile
            .root_reservations()
            .iter()
            .map(|root| (root, false))
            .chain(
                profile
                    .source_reservations()
                    .iter()
                    .map(|row| (row.root(), true)),
            )
        {
            let pin = pin_reservation(root)?;
            let registered = match &pin {
                ReservedPin::Plain(_) => None,
                ReservedPin::Registered(held) => Some(held.identity()),
            };
            if overlaps_private_state(Path::new(root.path()), registered)? {
                return Err("A reserved account folder overlaps private application data".into());
            }
            roots.push((id, root, pin, source));
        }
    }
    for (index, (left_id, left, left_pin, left_source)) in roots.iter().enumerate() {
        for (right_id, right, right_pin, right_source) in roots.iter().skip(index + 1) {
            // Same-account cloud/source overlap is also forbidden: choosing a
            // drive folder must never register over an existing sync source.
            if left_id == right_id && left_source == right_source {
                continue;
            }
            let left_path = Path::new(left.path());
            let right_path = Path::new(right.path());
            let identity =
                |root: &RootReservation| raiun_cloudfiles_windows::ConfiguredRootIdentity {
                    volume_serial: root.volume_serial(),
                    file_index: root.file_index(),
                };
            let overlap = match (left_pin, right_pin) {
                (ReservedPin::Plain(left_held), ReservedPin::Plain(right_held)) => {
                    left_held
                        .verify_path()
                        .map_err(|_| "Reserved folder changed")?;
                    right_held
                        .verify_path()
                        .map_err(|_| "Reserved folder changed")?;
                    configured_roots_overlap(left_path, right_path)
                }
                (ReservedPin::Registered(left_held), ReservedPin::Plain(right_held)) => {
                    let _ = left_held.identity();
                    right_held
                        .verify_path()
                        .map_err(|_| "Reserved folder changed")?;
                    raiun_cloudfiles_windows::registered_configured_root_overlaps(
                        left_path,
                        identity(left),
                        right_path,
                    )
                }
                (ReservedPin::Plain(left_held), ReservedPin::Registered(right_held)) => {
                    left_held
                        .verify_path()
                        .map_err(|_| "Reserved folder changed")?;
                    let _ = right_held.identity();
                    raiun_cloudfiles_windows::registered_configured_root_overlaps(
                        right_path,
                        identity(right),
                        left_path,
                    )
                }
                (ReservedPin::Registered(left_held), ReservedPin::Registered(right_held)) => {
                    let _ = (left_held.identity(), right_held.identity());
                    raiun_cloudfiles_windows::registered_configured_roots_overlap(
                        left_path,
                        identity(left),
                        right_path,
                        identity(right),
                    )
                }
            }
            .map_err(root_error_text)?;
            if overlap {
                return Err(
                    "Account drive folders overlap; each account needs a separate folder".into(),
                );
            }
        }
    }
    Ok(())
}

/// A standalone process verifies a side store under the same exclusion as the
/// broker. No account worker starts and no control pipe is claimed.
pub(super) fn precheck_sqlite_recovery(verify_existing: bool) -> Result<(), String> {
    let storage = DpapiSessionStore::current_user_existing_desktop_recovery()
        .map_err(|error| format!("Could not open existing Desktop account storage ({error})"))?;
    let _owner = storage
        .lock_existing_broker_for_recovery()
        .map_err(|_| "The Windows account broker is running or its lock is unavailable")?;
    let broker = WindowsProfiles::open_for_recovery_migration(storage)?;
    let storage = broker
        .storage
        .as_ref()
        .ok_or("Account storage is unavailable")?;
    {
        let state = broker
            .state
            .lock()
            .map_err(|_| "Account broker state is unavailable")?;
        if selected_sqlite_recovery(storage, &state.registry)?.is_some() {
            return Err("SQLite recovery is already selected".into());
        }
    }
    let protector = Arc::new(
        raiun_cloudfiles_windows::DpapiEditRecordProtector::from_existing_desktop_recovery_store(
            storage,
        )
        .map_err(|_| "Could not open the existing Desktop recovery protector")?,
    );
    let witness = broker.recovery_witness_store(protector.clone(), None);
    raiun_cloudfiles_windows::streamed_store::precheck_sqlite_recovery(
        storage,
        protector,
        witness,
        super::windows_recovery_policy::directory_storage_policy()?,
        verify_existing,
    )
    .map_err(|error| format!("Recovery side database precheck stopped ({error:?})"))?;
    println!("Recovery side database verified against the original packed store");
    Ok(())
}

fn selected_sqlite_recovery(
    storage: &DpapiSessionStore,
    registry: &Registry,
) -> Result<Option<raiun_cloudfiles_windows::streamed_store::SqliteRecoverySelection>, String> {
    let independent = storage
        .load_sqlite_recovery_selection()
        .map_err(|_| "The recovery backend selection is incomplete")?;
    match (registry.sqlite_recovery_selection(), independent) {
        (None, None) => {
            if registry.requires_packed_recovery() {
                raiun_cloudfiles_windows::streamed_store::verify_unselected_sqlite_recovery(storage)
                    .map_err(|_| "The SQLite recovery checkpoint requires attention before opening the packed store")?;
            }
            Ok(None)
        }
        (Some(expected), Some(bytes)) => {
            let selection =
                raiun_cloudfiles_windows::streamed_store::SqliteRecoverySelection::decode(&bytes)
                    .map_err(|_| "The SQLite recovery selection is invalid")?;
            if selection.commitment() != expected
                || !registry
                    .recovery_journal()
                    .is_some_and(|original| original.head() == selection.original_head())
            {
                return Err(
                    "The recovery backend selection does not match the original registry".into(),
                );
            }
            Ok(Some(selection))
        }
        _ => Err("The recovery backend selection is incomplete".into()),
    }
}

/// One-shot selection of a previously imported side database. This never
/// opens workers, changes packed bytes, restores a profile or sends uploads.
pub(super) fn activate_sqlite_recovery() -> Result<(), String> {
    use raiun_cloudfiles_windows::streamed_store::{
        SQLITE_RECOVERY_RUNTIME_READY, prepare_sqlite_recovery_activation,
    };
    if !SQLITE_RECOVERY_RUNTIME_READY {
        return Err("SQLite recovery is not ready to replace the packed backend".into());
    }
    let storage = DpapiSessionStore::current_user_existing_desktop_recovery()
        .map_err(|_| "Could not open existing Desktop account storage")?;
    let owner = storage
        .lock_existing_broker_for_recovery()
        .map_err(|_| "The Windows account broker is running or its lock is unavailable")?;
    let original = storage
        .load_profile_registry()
        .map_err(|_| "Could not read the account registry")?
        .ok_or("The Desktop account registry is missing")?;
    let broker = WindowsProfiles::open_for_recovery_migration(storage)?;
    let storage = broker
        .storage
        .as_ref()
        .ok_or("Account storage is unavailable")?;
    let registry = broker
        .state
        .lock()
        .map_err(|_| "Account broker state is unavailable")?
        .registry
        .clone();
    if selected_sqlite_recovery(storage, &registry)?.is_some() {
        return Err("SQLite recovery is already selected".into());
    }
    let protector = Arc::new(
        raiun_cloudfiles_windows::DpapiEditRecordProtector::from_existing_desktop_recovery_store(
            storage,
        )
        .map_err(|_| "Could not open the existing Desktop recovery protector")?,
    );
    let witness = broker.recovery_witness_store(protector.clone(), None);
    let prepared = prepare_sqlite_recovery_activation(
        storage,
        protector,
        super::windows_recovery_policy::directory_storage_policy()?,
        witness,
    )
    .map_err(|error| format!("The SQLite recovery selection could not be verified ({error:?})"))?;
    let selection = prepared
        .selection()
        .map_err(|error| format!("The SQLite recovery source changed ({error:?})"))?;
    let candidate = registry
        .with_sqlite_recovery_selection(selection.original_head(), selection.commitment())?
        .encode()?;
    owner.publish_sqlite_recovery_selection(&selection.bytes(), &original, &candidate)
        .map_err(|_| "The SQLite recovery selection requires attention. Both recovery stores have been kept")?;
    println!("SQLite recovery selected. The original packed store was preserved");
    Ok(())
}

/// Offline maintenance after the operator removed the old recovery-only
/// state. Seed the ordinary empty packed predecessor under the broker lease.
/// A separate stopped process can then run the normal SQLite import/switch.
pub(super) fn bootstrap_empty_sqlite_recovery() -> Result<(), String> {
    use raiun_control_windows::PinnedDirectory;

    let storage = DpapiSessionStore::current_user_existing_desktop_recovery()
        .map_err(|_| "Could not open existing Desktop account storage")?;
    let owner = storage
        .lock_existing_broker_for_recovery()
        .map_err(|_| "The Windows account broker is running or its lock is unavailable")?;
    let original = storage
        .load_profile_registry()
        .map_err(|_| "Could not read the account registry")?
        .ok_or("The Desktop account registry is missing")?;
    let registry = Registry::decode_or_default(Some(&original))?;
    validate_separation(&registry)?;
    let reset = registry.without_removed_recovery()?;
    let candidate = reset.encode()?;
    let root = PinnedDirectory::open(storage.local_edit_state_directory())
        .map_err(|_| "Could not pin existing Desktop account storage")?;
    let identity = root.identity();
    let parent = storage
        .local_edit_state_directory()
        .parent()
        .ok_or("The Desktop recovery parent is missing")?;
    let sqlite_side = parent.join(format!(
        "raiun-recovery-sqlite-{:x}-{:x}",
        identity.volume_serial, identity.file_index
    ));
    for name in [
        "cloud-files-edit-journal-v1",
        "cloud-files-edit-scopes-v1",
        "cloud-files-edit-journal-v2",
        "cloud-files-edit-journal-v3",
        "cloud-files-edit-spool-v3",
    ]
    .into_iter()
    .map(|name| storage.local_edit_state_directory().join(name))
    .chain(std::iter::once(sqlite_side))
    {
        match std::fs::symlink_metadata(name) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            _ => return Err("Could not prove the old recovery-only storage is absent".into()),
        }
    }
    root.verify_path()
        .map_err(|_| "Desktop account storage changed")?;
    let protector = Arc::new(
        raiun_cloudfiles_windows::DpapiEditRecordProtector::from_existing_desktop_recovery_store(
            &storage,
        )
        .map_err(|_| "Could not open the existing Desktop recovery protector")?,
    );
    let writable = DpapiSessionStore::current_user()
        .map_err(|_| "Could not open writable Desktop account storage")?;
    if writable.local_edit_state_directory() != storage.local_edit_state_directory() {
        return Err("Writable Desktop account storage changed".into());
    }
    root.verify_path()
        .map_err(|_| "Desktop account storage changed")?;
    let policy = super::windows_recovery_policy::directory_storage_policy()?;
    owner
        .publish_registry_after_recovery_removal(identity, &original, &candidate)
        .map_err(|_| "The recovery registry reset requires attention")?;
    let broker = WindowsProfiles::recovery_maintenance_broker(writable, reset)?;
    let persistence = |planned| broker.recovery_witness_store(protector.clone(), planned);
    let state_directory = storage.local_edit_state_directory();
    raiun_cloudfiles_windows::prepare_empty_v2_predecessor(
        state_directory,
        true,
        protector.clone(),
        policy,
        &persistence,
    )
    .map_err(|error| format!("Empty recovery predecessor preparation stopped ({error:?})"))?;
    raiun_cloudfiles_windows::open_or_migrate_packed_recovery(
        state_directory,
        true,
        protector.clone(),
        policy,
        &persistence,
    )
    .map_err(|error| {
        format!(
            "Empty recovery predecessor initialization stopped ({:?})",
            error.error()
        )
    })?;
    println!("Empty recovery predecessor initialized. Account settings were preserved");
    Ok(())
}

type ProfileControlRequest = (
    raiun_control_windows::PipeStream,
    Result<windows_vault_requests::OwnedControlRequest, String>,
);

fn next_profile_listener(
    first: &mut Option<NamedPipeListener>,
) -> Result<NamedPipeListener, String> {
    first.take().map_or_else(
        || {
            NamedPipeListener::bind(Duration::from_millis(500))
                .map_err(|_| "Could not claim the current-user control pipe".into())
        },
        Ok,
    )
}

fn read_profile_control_request(
    listener: NamedPipeListener,
) -> Result<Option<ProfileControlRequest>, String> {
    let mut stream = match listener.accept() {
        Ok(stream) => stream,
        Err(error)
            if error.kind() == std::io::ErrorKind::TimedOut || disconnected_pipe_client(&error) =>
        {
            return Ok(None);
        }
        Err(_) => return Err("Could not accept an account control request".into()),
    };
    let request =
        read_json_value(&mut stream).map(windows_vault_requests::OwnedControlRequest::new);
    Ok(Some((stream, request)))
}

/// Claim the pipe and a persistent exact-file ownership lease before registry
/// access. The lease spans pipe gaps and outlives every account shutdown join.
pub(super) fn serve_profiles() -> Result<(), String> {
    let storage =
        DpapiSessionStore::current_user().map_err(|_| "Account storage is unavailable")?;
    let owner = storage.lock_profile_registry().map_err(
        |_| "Another account broker owns this Windows profile, or its lock is unavailable",
    )?;
    // A competing broker must lose the lifetime lock before it can briefly
    // claim a pipe gap and disrupt the current owner's next listener bind.
    let first = NamedPipeListener::bind(Duration::from_millis(500))
        .map_err(|_| "Could not claim the current-user control pipe")?;
    let (broker, mut listener, mut pending, startup_pipe_result) = thread::scope(|scope| {
        let startup = thread::Builder::new()
            .name("raiun-profile-startup".into())
            .spawn_scoped(scope, move || WindowsProfiles::open(storage))
            .map_err(|_| "Could not start account broker initialization")?;
        let mut listener = Some(first);
        let mut pending = None;
        let pipe_result = (|| {
            while !startup.is_finished() {
                let owned = next_profile_listener(&mut listener)?;
                let Some((mut stream, request)) = read_profile_control_request(owned)? else {
                    continue;
                };
                if startup.is_finished() {
                    pending = Some((stream, request));
                    break;
                }
                drop(request);
                let _ = write_json_line(
                    &mut stream,
                    &json!({"ok":false,"error":"The account broker is initializing"}),
                );
            }
            Ok(())
        })();
        // Even a fatal pipe error cannot release the owner lease while the
        // existing protected startup work is still running.
        let broker = startup
            .join()
            .map_err(|_| "Account broker initialization stopped unexpectedly")??;
        Ok::<_, String>((broker, listener, pending, pipe_result))
    })?;
    let result = startup_pipe_result.and_then(|()| {
        loop {
            let incoming = match pending.take() {
                Some(incoming) => {
                    broker.refresh_all()?;
                    Some(incoming)
                }
                None => {
                    let owned = next_profile_listener(&mut listener)?;
                    broker.refresh_all()?;
                    read_profile_control_request(owned)?
                }
            };
            let Some((mut stream, request)) = incoming else {
                continue;
            };
            let response = request.and_then(|request| broker.handle_owned(request));
            let (body, stop) = match response {
                Ok((body, stop)) => (json!({"ok":true,"data":body}), stop),
                Err(error) => (json!({"ok":false,"error":error}), false),
            };
            let _ = write_json_line(&mut stream, &body);
            if stop {
                break;
            }
        }
        Ok(())
    });
    let stopped = broker.stop_all();
    // Shutdown barrier: wait for any in-flight packed commit (including an
    // upload body append) to finish, then refuse further packed writes.
    if let Some(packed) = raiun_cloudfiles_windows::installed_packed_recovery() {
        packed.shutdown();
    }
    if let Some(sqlite) = raiun_cloudfiles_windows::streamed_store::installed_sqlite_recovery() {
        sqlite.shutdown();
    }
    if stopped.is_err() {
        // Fail closed until process exit if any runtime could remain alive.
        // Do not hand its registry to another broker after a failed drain.
        std::mem::forget(owner);
    }
    result.and(stopped)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saved_edit_retry_must_target_the_selected_account_before_dispatch() {
        let other = "profile-0123456789abcdef0123456789abcdef";
        let registry = Registry::decode_or_default(None)
            .unwrap()
            .with_added(other, "Synthetic Work")
            .unwrap()
            .with_selected("default")
            .unwrap();
        let admissions = Arc::new(Mutex::new(Arc::new(registry.clone())));
        let vaults = Arc::new(raiun_vault::session::VaultSessionCoordinator::new());
        let (default_runtime, _) = super::super::tests::synthetic_profile_runtime(
            "default",
            Some(admissions.clone()),
            vaults.clone(),
        );
        let (other_runtime, _) =
            super::super::tests::synthetic_profile_runtime(other, Some(admissions), vaults);
        let broker = WindowsProfiles::for_synthetic_lifecycle_fixture(
            registry,
            vec![default_runtime, other_runtime],
        )
        .unwrap();
        let mut request = json!({"action":"windows_recovery_retry","profile_id":other,
            "expected_generation":1,"expected_recovery_scope_token":"a".repeat(64),
            "record_id":"aabbccdd","generation":1});
        assert_eq!(
            broker.handle(&request).unwrap_err(),
            "The selected account changed; review saved edits again"
        );
        request["profile_id"] = json!("default");
        assert!(
            broker
                .handle(&request)
                .unwrap_err()
                .contains("Connect this account")
        );
        broker.stop_all().unwrap();
    }

    #[test]
    fn broker_routes_strict_vault_listing_to_exact_selected_runtime() {
        let registry = Registry::decode_or_default(None).unwrap();
        let admissions = Arc::new(Mutex::new(Arc::new(registry.clone())));
        let (runtime, _) = super::super::tests::synthetic_profile_runtime(
            "default",
            Some(admissions),
            Arc::new(raiun_vault::session::VaultSessionCoordinator::new()),
        );
        let broker =
            WindowsProfiles::for_synthetic_lifecycle_fixture(registry, vec![runtime]).unwrap();
        let request = json!({"action":"vault_list","profile_id":"default","expected_auth_generation":1,"space_id":"space","root_path":"/Vault","root_resource_id":"root","path":"/"});
        // Signed-out fixtures reach the dedicated read-only handler, which
        // refuses before any remote or native enumeration work.
        assert_eq!(
            broker.handle(&request).unwrap_err(),
            "Encrypted folder browsing is unavailable; reconnect and unlock this location"
        );
        let mut invalid = request.clone();
        invalid["offline"] = json!(false);
        assert_eq!(
            broker.handle(&invalid).unwrap_err(),
            "Invalid encrypted folder browsing request"
        );
        invalid = request;
        invalid["profile_id"] = json!("profile-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        assert!(broker.handle(&invalid).is_err());
        broker.stop_all().unwrap();
    }

    #[test]
    fn broker_admits_only_valid_public_link_password_requests_to_the_selected_runtime() {
        let registry = Registry::decode_or_default(None).unwrap();
        let admissions = Arc::new(Mutex::new(Arc::new(registry.clone())));
        let vault_sessions = Arc::new(raiun_vault::session::VaultSessionCoordinator::new());
        let (runtime, _) = super::super::tests::synthetic_profile_runtime(
            "default",
            Some(admissions),
            vault_sessions,
        );
        let generation = runtime
            .generation
            .load(std::sync::atomic::Ordering::Acquire);
        let broker =
            WindowsProfiles::for_synthetic_lifecycle_fixture(registry, vec![runtime]).unwrap();
        let valid = json!({
            "action":"sharing_link_create",
            "profile_id":"default",
            "expected_auth_generation":generation,
            "space_id":"space-1",
            "path":"/folder",
            "expected_item_id":"item-1",
            "link_type":"view",
            "password":"synthetic-link-password"
        });
        // The account-state gate is reached, proving the secret-bearing
        // request passed broker admission; the offline synthetic runtime then
        // refuses it before constructing a network client.
        assert_eq!(
            broker.handle(&valid).unwrap_err(),
            "The account changed; refresh sharing before continuing"
        );

        for invalid in [
            json!({
                "action":"sharing_link_create",
                "profile_id":"default",
                "expected_auth_generation":generation,
                "space_id":"space-1",
                "path":"/folder",
                "expected_item_id":"item-1",
                "link_type":"view",
                "password":"x".repeat(73)
            }),
            json!({"action":"sharing_invite","profile_id":"default","password":"synthetic"}),
            json!({"action":"vault_unlock","profile_id":"default","password":"synthetic"}),
        ] {
            let error = broker.handle(&invalid).unwrap_err();
            assert_ne!(
                error,
                "The account changed; refresh sharing before continuing"
            );
        }
    }

    #[test]
    fn source_separation_refuses_cross_profile_and_same_account_drive_overlap() {
        let mut nonce = [0_u8; 16];
        getrandom::fill(&mut nonce).unwrap();
        let nonce = nonce.iter().map(|v| format!("{v:02x}")).collect::<String>();
        let root = std::env::temp_dir().join(format!("raiun-source-separation-{nonce}"));
        std::fs::create_dir(&root).unwrap();
        eprintln!("synthetic_source_separation_fixture={}", root.display());
        let cloud = root.join("drive");
        let source = root.join("photos");
        let child = source.join("child");
        std::fs::create_dir(&cloud).unwrap();
        std::fs::create_dir_all(&child).unwrap();
        let reservation = |path: &Path| {
            let pin = raiun_control_windows::PinnedDirectory::open(path).unwrap();
            let identity = pin.identity();
            RootReservation::new(
                path.to_str().unwrap().into(),
                identity.volume_serial,
                identity.file_index,
                false,
            )
            .unwrap()
        };
        let digest = "a".repeat(64);
        let registry = Registry::decode_or_default(None)
            .unwrap()
            .with_reserved_root("default", reservation(&cloud))
            .unwrap()
            .with_reserved_source(
                "default",
                SourceReservation::new(
                    digest.clone(),
                    SourceKind::MediaJob,
                    "photos".into(),
                    reservation(&source),
                )
                .unwrap(),
            )
            .unwrap();
        assert!(validate_separation(&registry).is_ok());
        let same_account_overlap = registry
            .with_reserved_source(
                "default",
                SourceReservation::new(
                    digest.clone(),
                    SourceKind::FolderPair,
                    "drive-as-source".into(),
                    reservation(&cloud),
                )
                .unwrap(),
            )
            .unwrap();
        assert!(validate_separation(&same_account_overlap).is_err());
        let other = "profile-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        let cross_account_overlap = registry
            .with_added(other, "Other")
            .unwrap()
            .with_reserved_source(
                other,
                SourceReservation::new(
                    digest,
                    SourceKind::FolderPair,
                    "nested".into(),
                    reservation(&child),
                )
                .unwrap(),
            )
            .unwrap();
        assert!(validate_separation(&cross_account_overlap).is_err());
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn synthetic_broker_removal_is_confirmed_generation_bound_and_restorable() {
        let id = "profile-0123456789abcdef0123456789abcdef";
        let registry = Registry::decode_or_default(None)
            .unwrap()
            .with_added(id, "Synthetic Work")
            .unwrap()
            .with_reserved_root(
                id,
                RootReservation::new(r"C:\SyntheticWork".into(), 7, 9, true).unwrap(),
            )
            .unwrap()
            .with_selected(id)
            .unwrap();
        let admissions = Arc::new(Mutex::new(Arc::new(registry.clone())));
        let vault_sessions = Arc::new(raiun_vault::session::VaultSessionCoordinator::new());
        let (default_runtime, _) = super::super::tests::synthetic_profile_runtime(
            "default",
            Some(admissions.clone()),
            vault_sessions.clone(),
        );
        let (work_runtime, work_store) =
            super::super::tests::synthetic_profile_runtime(id, Some(admissions), vault_sessions);
        let broker = WindowsProfiles::for_synthetic_lifecycle_fixture(
            registry,
            vec![default_runtime, work_runtime.clone()],
        )
        .unwrap();
        let generation = work_runtime
            .generation
            .load(std::sync::atomic::Ordering::Acquire);

        assert!(
            broker
                .handle(&json!({
                    "action":"account_rename",
                    "profile_id":id,
                    "expected_label":"Stale label",
                    "label":"Renamed Work"
                }))
                .is_err()
        );
        assert!(
            broker
                .handle(&json!({
                    "action":"account_rename",
                    "profile_id":"default",
                    "expected_label":"Default",
                    "label":"Renamed Work"
                }))
                .is_err()
        );
        let renamed = broker
            .handle(&json!({
                "action":"account_rename",
                "profile_id":id,
                "expected_label":"Synthetic Work",
                "label":"  Renamed Work  "
            }))
            .unwrap()
            .0;
        assert_eq!(renamed["renamed_profile_id"], id);
        assert_eq!(renamed["label"], "Renamed Work");
        assert_eq!(renamed["selected"], id);
        let after_rename = broker.state.lock().unwrap();
        assert_eq!(after_rename.registry.selected(), Some(id));
        assert_eq!(after_rename.registry.profiles()[id].label(), "Renamed Work");
        assert_eq!(
            after_rename.registry.profiles()[id]
                .root_reservations()
                .len(),
            1
        );
        assert!(Arc::ptr_eq(&after_rename.runtimes[id], &work_runtime));
        drop(after_rename);
        assert_eq!(
            work_runtime
                .generation
                .load(std::sync::atomic::Ordering::Acquire),
            generation,
            "renaming must not change auth generation"
        );
        let accounts_after_rename = broker.handle(&json!({"action":"accounts"})).unwrap().0;
        let renamed_item = accounts_after_rename["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["id"] == id)
            .unwrap();
        assert_eq!(renamed_item["label"], "Renamed Work");
        assert_eq!(renamed_item["status"]["profile_id"], id);
        assert_eq!(renamed_item["status"]["auth_generation"], generation);

        assert!(
            broker
                .handle(&json!({
                    "action":"account_remove",
                    "profile_id":id,
                    "expected_auth_generation":generation,
                    "confirm":false
                }))
                .is_err()
        );
        assert!(
            broker
                .handle(&json!({
                    "action":"account_remove",
                    "profile_id":"default",
                    "expected_auth_generation":generation,
                    "confirm":true
                }))
                .is_err()
        );
        assert!(
            broker
                .handle(&json!({
                    "action":"account_remove",
                    "profile_id":id,
                    "expected_auth_generation":generation.saturating_add(1),
                    "confirm":true
                }))
                .is_err()
        );

        super::super::tests::set_synthetic_revoke_failure(&work_store, true);
        let current_generation = work_runtime
            .generation
            .load(std::sync::atomic::Ordering::Acquire);
        assert!(
            broker
                .handle(&json!({
                    "action":"account_remove",
                    "profile_id":id,
                    "expected_auth_generation":current_generation,
                    "confirm":true
                }))
                .is_err()
        );
        assert_eq!(broker.state.lock().unwrap().registry.selected(), Some(id));
        assert!(!broker.state.lock().unwrap().registry.profiles()[id].removed());

        super::super::tests::set_synthetic_revoke_failure(&work_store, false);
        let current_generation = work_runtime
            .generation
            .load(std::sync::atomic::Ordering::Acquire);
        let removed = broker
            .handle(&json!({
                "action":"account_remove",
                "profile_id":id,
                "expected_auth_generation":current_generation,
                "confirm":true
            }))
            .unwrap()
            .0;
        assert_eq!(removed["local_data_preserved"], true);
        assert_eq!(removed["credentials_revoked"], true);
        assert_eq!(removed["selected"], "default");
        let accounts = broker.handle(&json!({"action":"accounts"})).unwrap().0;
        assert_eq!(accounts["account_removal_supported"], true);
        assert_eq!(accounts["items"].as_array().unwrap().len(), 1);
        assert_eq!(accounts["removed_items"][0]["id"], id);
        assert_eq!(accounts["removed_items"][0]["local_data_preserved"], true);
        assert_eq!(
            broker.state.lock().unwrap().registry.profiles()[id]
                .root_reservations()
                .len(),
            1
        );

        let default_runtime = broker.state.lock().unwrap().runtimes["default"].clone();
        let default_generation = default_runtime
            .generation
            .load(std::sync::atomic::Ordering::Acquire);
        broker
            .handle(&json!({
                "action":"account_remove",
                "profile_id":"default",
                "expected_auth_generation":default_generation,
                "confirm":true
            }))
            .unwrap();
        let empty_accounts = broker.handle(&json!({"action":"accounts"})).unwrap().0;
        assert_eq!(empty_accounts["selected"], Value::Null);
        assert_eq!(empty_accounts["items"].as_array().unwrap().len(), 0);
        let empty_status = broker.handle(&json!({"action":"status"})).unwrap().0;
        assert_eq!(empty_status["connected"], false);
        assert_eq!(empty_status["mounted"], false);
        assert_eq!(empty_status["account_switch_supported"], true);
        assert_eq!(empty_status["accounts_empty"], true);

        let restored = broker
            .handle(&json!({"action":"account_restore","profile_id":id,"confirm":true}))
            .unwrap()
            .0;
        assert_eq!(restored["restored_profile_id"], id);
        assert_eq!(restored["sign_in_required"], true);
        assert_eq!(broker.state.lock().unwrap().registry.selected(), Some(id));
        assert!(!broker.state.lock().unwrap().registry.profiles()[id].removed());
        assert_eq!(
            broker
                .resolve(&json!({"profile_id":id}))
                .unwrap()
                .1
                .status()
                .unwrap()["connected"],
            false
        );
    }

    #[test]
    #[ignore = "one-shot NIC-less lab VM; task-qualified ordinary RaiunLabUser; leaves registry evidence"]
    fn fresh_lab_broker_persists_profiles_without_stopping_other_runtimes() {
        assert_eq!(
            std::env::var("USERNAME").as_deref(),
            Ok("RaiunLabUser"),
            "requires dedicated synthetic user"
        );
        // Ordinary-user admission is also required by the operator task. This
        // fixed read-only child checks inherited token membership, no auth/data.
        let token = std::process::Command::new("powershell.exe")
            .env_remove("PSModulePath")
            .args(["-NoProfile", "-NonInteractive", "-Command",
                "$p=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()); if($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){exit 7}; exit 0"])
            .output().expect("qualify ordinary inherited Windows token");
        assert!(
            token.status.success(),
            "requires qualified ordinary-user token"
        );
        let storage = DpapiSessionStore::current_user().expect("open synthetic user's storage");
        let owner = storage
            .lock_profile_registry()
            .expect("own registry before first read");
        assert!(
            storage
                .load_profile_registry()
                .expect("read fresh registry")
                .is_none(),
            "existing registry forbids replay: preserve it, never reset"
        );
        assert!(
            storage
                .active_identity()
                .expect("read fresh active pointer")
                .is_none(),
            "existing active identity forbids this acceptance case"
        );
        let mut default_before = storage
            .load_root_config_inventory("default")
            .expect("capture only root metadata");
        default_before.sort();
        let broker =
            WindowsProfiles::open(storage.clone()).expect("open fresh broker while lease held");
        let a = broker
            .handle(&json!({"action":"account_add","label":"Synthetic A"}))
            .unwrap()
            .0["id"]
            .as_str()
            .unwrap()
            .to_owned();
        let b = broker
            .handle(&json!({"action":"account_add","label":"Synthetic B"}))
            .unwrap()
            .0["id"]
            .as_str()
            .unwrap()
            .to_owned();
        assert_ne!(a, b);
        let runtime_a = broker.resolve(&json!({"profile_id":a})).unwrap().1;
        let runtime_b = broker.resolve(&json!({"profile_id":b})).unwrap().1;
        assert!(!Arc::ptr_eq(&runtime_a, &runtime_b));
        let generation_a = runtime_a
            .generation
            .load(std::sync::atomic::Ordering::Acquire);
        let generation_b = runtime_b
            .generation
            .load(std::sync::atomic::Ordering::Acquire);
        for selected in [&a, &b] {
            broker
                .handle(&json!({"action":"account_select","profile_id":selected}))
                .unwrap();
            assert_eq!(
                runtime_a
                    .generation
                    .load(std::sync::atomic::Ordering::Acquire),
                generation_a
            );
            assert_eq!(
                runtime_b
                    .generation
                    .load(std::sync::atomic::Ordering::Acquire),
                generation_b
            );
            let persisted = Registry::decode_or_default(Some(
                &storage.load_profile_registry().unwrap().unwrap(),
            ))
            .unwrap();
            assert_eq!(persisted.selected(), Some(selected.as_str()));
            let (resolved, selected_runtime) = broker.resolve(&json!({"action":"status"})).unwrap();
            assert_eq!(&resolved, selected);
            assert!(Arc::ptr_eq(
                &selected_runtime,
                if selected == &a {
                    &runtime_a
                } else {
                    &runtime_b
                }
            ));
            assert!(Arc::ptr_eq(
                &broker.resolve(&json!({"profile_id":a})).unwrap().1,
                &runtime_a
            ));
            assert!(Arc::ptr_eq(
                &broker.resolve(&json!({"profile_id":b})).unwrap().1,
                &runtime_b
            ));
        }
        assert!(broker.handle(&json!({"action":"status","profile_id":"profile-ffffffffffffffffffffffffffffffff"})).is_err());
        assert!(
            runtime_a
                .handle_request(&json!({"action":"status","profile_id":b}))
                .is_err()
        );
        assert!(
            broker
                .handle(&json!({"action":"status","profile_id":17}))
                .is_err()
        );
        broker.stop_all().expect("stop/join every runtime");
        drop(runtime_a);
        drop(runtime_b);
        drop(broker);
        // Keep the SAME owner lease through restart; never release a live
        // broker to another process between durable selection and reopen.
        let reopened = WindowsProfiles::open(storage.clone()).expect("reopen durable broker");
        {
            let state = reopened.state.lock().unwrap();
            assert_eq!(state.registry.selected(), Some(b.as_str()));
            assert_eq!(state.registry.profiles().len(), 3);
            assert_eq!(state.registry.profiles()[&a].label(), "Synthetic A");
            assert_eq!(state.registry.profiles()[&b].label(), "Synthetic B");
            assert!(state.runtimes.contains_key("default"));
            assert!(state.runtimes.contains_key(&a));
            assert!(state.runtimes.contains_key(&b));
        }
        let mut default_after = storage.load_root_config_inventory("default").unwrap();
        default_after.sort();
        assert!(
            default_before == default_after,
            "default root metadata bytes must remain unchanged"
        );
        assert!(storage.active_identity().unwrap().is_none());
        reopened.stop_all().expect("stop/join reopened runtimes");
        drop(reopened);
        drop(owner);
        // Deliberately no cleanup/reset: new registry and synthetic profiles
        // remain as evidence on success/failure; the absence gate prevents replay.
    }
}
