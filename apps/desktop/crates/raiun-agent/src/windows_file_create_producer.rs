//! Owner-only create phase driver. Candidates are hints, never replay authority.
use super::windows_create_executor::{CancelOnDrop, Completion, Executor, Failure, WORKERS};
use super::windows_namespace_dispatcher::{CreateKind, matching_create_completion};
use raiun_cloudfiles_windows::{
    CancellationToken, ConfiguredRootConnection, ConfiguredRootIdentity, DirectoryCreateReply,
    DirectoryCreateStep, DirectoryCreateTask, FileCreateReply, FileCreateStep, FileCreateTask,
    FreshFileCreateOutcome, OpenCloudPlaceholderBackend, PlaceholderBackend, StreamedRecoveryJob,
    StreamedRecoveryPolicy, namespace_intent::CapturedAuthorization,
};
use std::sync::{
    Arc, Weak,
    atomic::{AtomicU64, Ordering},
};
use std::time::{Duration, Instant};
pub(crate) enum Task {
    File(Box<FileCreateTask>),
    Vault(Box<raiun_cloudfiles_windows::VaultChildCreateTask>),
    Directory(Box<DirectoryCreateTask>),
}
pub(crate) enum Reply {
    File(Box<FileCreateReply>),
    Vault(Box<raiun_cloudfiles_windows::VaultChildCreateReply>),
    Directory(Box<DirectoryCreateReply>),
}
impl Task {
    fn activity_phase(&self) -> &'static str {
        match self {
            Self::File(task) => task.activity_phase(),
            Self::Directory(task) => task.activity_phase(),
            Self::Vault(_) => "unknown",
        }
    }

    fn directory_deadline_context(&self) -> Option<Arc<dyn Fn() -> &'static str + Send + Sync>> {
        match self {
            Self::Directory(task) => Some(task.deadline_context()),
            Self::File(_) | Self::Vault(_) => None,
        }
    }
    fn activity_phase_observer(&self) -> Option<Arc<dyn Fn() -> &'static str + Send + Sync>> {
        match self {
            Self::File(task) => task.activity_phase_observer(),
            Self::Directory(task) => Some(task.activity_phase_observer()),
            Self::Vault(_) => None,
        }
    }
    fn requires_pre_capture_barrier(&self) -> bool {
        match self {
            Self::File(task) => task.requires_pre_capture_barrier(),
            Self::Vault(_) | Self::Directory(_) => true,
        }
    }
    fn kind(&self) -> CreateKind {
        match self {
            Self::File(_) => CreateKind::File,
            Self::Vault(task) => match task.kind() {
                raiun_cloudfiles_windows::namespace_intent::NamespaceObjectKind::File => {
                    CreateKind::File
                }
                raiun_cloudfiles_windows::namespace_intent::NamespaceObjectKind::Directory => {
                    CreateKind::Directory
                }
            },
            Self::Directory(_) => CreateKind::Directory,
        }
    }
    pub(crate) fn execute(self) -> Reply {
        match self {
            Self::File(task) => Reply::File(Box::new((*task).execute())),
            Self::Vault(task) => Reply::Vault(Box::new((*task).execute())),
            Self::Directory(task) => Reply::Directory(Box::new((*task).execute())),
        }
    }
}
impl Reply {
    fn kind(&self) -> CreateKind {
        match self {
            Self::File(_) => CreateKind::File,
            Self::Vault(task) => match task.kind() {
                raiun_cloudfiles_windows::namespace_intent::NamespaceObjectKind::File => {
                    CreateKind::File
                }
                raiun_cloudfiles_windows::namespace_intent::NamespaceObjectKind::Directory => {
                    CreateKind::Directory
                }
            },
            Self::Directory(_) => CreateKind::Directory,
        }
    }
}
pub(crate) type Workers = Executor<Task, Reply>;

fn successful_file_send(completion: &Completion<Reply>, id: u64) -> bool {
    matching_create_completion(CreateKind::File, id, CreateKind::File, completion.id)
        && matches!(&completion.result, Ok(Reply::File(reply)) if reply.is_successful_send())
}
// These diagnostics name only boundaries/outcomes visible to this owner. They
// never format backend errors, paths, reply contents or credential state.
#[derive(Clone, Copy)]
enum Stage {
    Begin,
    Advance,
}
macro_rules! stage_hold {
    ($stage:expr, $route:literal, $outcome:literal) => {
        match $stage {
            Stage::Begin => concat!(
                "Creation sync needs attention: ",
                $route,
                " begin ",
                $outcome,
                ". Existing recovery files have been kept."
            ),
            Stage::Advance => concat!(
                "Creation sync needs attention: ",
                $route,
                " advance ",
                $outcome,
                ". Existing recovery files have been kept."
            ),
        }
    };
}
macro_rules! kind_hold {
    ($kind:expr, $reason:literal) => {
        match $kind {
            CreateKind::File => concat!(
                "Creation sync needs attention: file ",
                $reason,
                ". Existing recovery files have been kept."
            ),
            CreateKind::Directory => concat!(
                "Creation sync needs attention: directory ",
                $reason,
                ". Existing recovery files have been kept."
            ),
        }
    };
}
#[derive(Clone, Copy)]
pub(crate) struct FailureContext {
    message: &'static str,
    hresult: Option<u32>,
}
impl FailureContext {
    pub(crate) fn new(message: &'static str, hresult: Option<u32>) -> Self {
        Self { message, hresult }
    }
    pub(crate) fn message(self) -> &'static str {
        self.message
    }
    pub(crate) fn hresult(self) -> Option<u32> {
        self.hresult
    }
}
impl From<&'static str> for FailureContext {
    fn from(message: &'static str) -> Self {
        Self::new(message, None)
    }
}
enum Step {
    Task(Task),
    BusyFile,
    DeferredPrepareTask(Task),
    BusyVaultTask(Task),
    Ordinary,
    Completed,
    Held(&'static str),
    HeldNative(&'static str, u32),
}
fn file_step(step: FileCreateStep, stage: Stage, failure: Option<&'static str>) -> Step {
    match step {
        FileCreateStep::Task(task) => Step::Task(Task::File(Box::new(task))),
        FileCreateStep::DeferredBeforeCapture(task) => {
            Step::DeferredPrepareTask(Task::File(Box::new(task)))
        }
        FileCreateStep::Finished(FreshFileCreateOutcome::BusyBeforeCapture) => Step::BusyFile,
        FileCreateStep::Finished(FreshFileCreateOutcome::LocallyCompleted) => Step::Completed,
        FileCreateStep::Finished(FreshFileCreateOutcome::CapturedLocalIncomplete) => Step::Held(
            stage_hold!(stage, "ordinary file", "captured local incomplete"),
        ),
        FileCreateStep::Finished(FreshFileCreateOutcome::SubmittedUncertain) => Step::Held(
            failure.unwrap_or(stage_hold!(stage, "ordinary file", "submitted uncertain")),
        ),
        // Nothing was created; the record is Deferred (not Uncertain). New
        // sends would meet the same refusal, so creates for this root pause
        // with a plain fixed reason until the next connect.
        FileCreateStep::Finished(FreshFileCreateOutcome::RemoteRefused { storage_full: true }) => {
            Step::Held(
                "Upload paused: the server reports this location is out of storage space. Recovery files have been kept.",
            )
        }
        FileCreateStep::Finished(FreshFileCreateOutcome::RemoteRefused {
            storage_full: false,
        }) => Step::Held(
            "Upload paused: the server refused the upload for now and nothing was created. Recovery files have been kept.",
        ),
        FileCreateStep::Finished(FreshFileCreateOutcome::RemoteVerifiedLocalIncomplete) => {
            Step::Held(failure.unwrap_or(stage_hold!(
                stage,
                "ordinary file",
                "remote verified local incomplete"
            )))
        }
    }
}
fn directory_step(step: DirectoryCreateStep, stage: Stage) -> Step {
    use raiun_cloudfiles_windows::namespace_reconcile::DirectoryCreateOutcome as D;
    match step {
        DirectoryCreateStep::Task(task) => Step::Task(Task::Directory(Box::new(task))),
        DirectoryCreateStep::DeferredBeforeCapture(task) => {
            Step::DeferredPrepareTask(Task::Directory(Box::new(task)))
        }
        DirectoryCreateStep::BusyBeforeCapture => Step::BusyFile,
        DirectoryCreateStep::Finished(D::LocalCompleted) => Step::Completed,
        DirectoryCreateStep::Finished(D::RemoteVerifiedLocalPending) => Step::Held(stage_hold!(
            stage,
            "ordinary directory",
            "remote verified local pending"
        )),
        // Only explicit BusyBeforeCapture is retryable; Deferred can own an intent.
        DirectoryCreateStep::Finished(D::Deferred) => {
            Step::Held(stage_hold!(stage, "ordinary directory", "deferred"))
        }
        DirectoryCreateStep::Finished(D::Conflict) => {
            Step::Held(stage_hold!(stage, "ordinary directory", "conflict"))
        }
        DirectoryCreateStep::Finished(D::Uncertain) => {
            Step::Held(stage_hold!(stage, "ordinary directory", "uncertain"))
        }
        DirectoryCreateStep::Finished(D::Retained) => {
            Step::Held(stage_hold!(stage, "ordinary directory", "retained"))
        }
    }
}
fn vault_hold(stage: Stage, kind: CreateKind) -> &'static str {
    match kind {
        CreateKind::File => stage_hold!(stage, "vault file", "held"),
        CreateKind::Directory => stage_hold!(stage, "vault directory", "held"),
    }
}
fn vault_refused(stage: Stage, kind: CreateKind) -> &'static str {
    match kind {
        CreateKind::File => stage_hold!(stage, "vault file", "owner refused"),
        CreateKind::Directory => stage_hold!(stage, "vault directory", "owner refused"),
    }
}
fn vault_step(
    step: raiun_cloudfiles_windows::VaultChildCreateStep,
    stage: Stage,
    kind: CreateKind,
) -> Step {
    use raiun_cloudfiles_windows::VaultChildCreateStep as V;
    match step {
        V::Task(t) => Step::Task(Task::Vault(Box::new(t))),
        V::Ordinary => Step::Ordinary,
        V::Busy => Step::BusyFile,
        V::BusyBeforeCapture(task) => Step::BusyVaultTask(Task::Vault(Box::new(task))),
        V::Completed => Step::Completed,
        V::Held => Step::Held(vault_hold(stage, kind)),
    }
}
pub(crate) const PRODUCTION_ENABLED: bool = true;
pub(crate) const HOLD: &str =
    "Creation sync needs attention. Existing recovery files have been kept.";
struct Candidate {
    kind: CreateKind,
    components: Vec<String>,
    generation: u64,
    job: StreamedRecoveryJob,
    current: Arc<dyn Fn(CapturedAuthorization) -> bool + Send + Sync>,
}
#[derive(Clone, Copy)]
struct Flight {
    id: u64,
    requires_pre_capture_barrier: bool,
    /// The Prepare of an ordinary personal file (not a directory or vault task).
    ordinary_file_prepare: bool,
    remote_directory_step: bool,
    unsent_directory: bool,
    remote_file_discovery: bool,
    file_send_or_refresh: bool,
    snapshot_preparation: bool,
    completion_writer: bool,
    phase: &'static str,
    accepted_at: Instant,
}
#[derive(Clone, serde::Serialize)]
pub(crate) struct LaneObservation {
    pub(crate) kind: &'static str,
    pub(crate) phase: &'static str,
    pub(crate) last_wait: &'static str,
    pub(crate) active: bool,
    pub(crate) held: bool,
    pub(crate) deferred: bool,
    pub(crate) flight: bool,
    pub(crate) retry: bool,
    pub(crate) age_since_accepted_ms: Option<u64>,
}
struct Lane {
    backend: Weak<OpenCloudPlaceholderBackend>,
    generation: Arc<AtomicU64>,
    expected: u64,
    root: ConfiguredRootIdentity,
    candidate: Option<Candidate>,
    waiting_for_slot: bool,
    cancel_on_drop: Option<CancelOnDrop>,
    deferred: Option<Task>,
    flight: Option<Flight>,
    verified_send_failure: Option<FailureContext>,
    directory_deadline_context: Option<Arc<dyn Fn() -> &'static str + Send + Sync>>,
    activity_phase_observer: Option<Arc<dyn Fn() -> &'static str + Send + Sync>>,
    held: bool,
    allow_file: bool,
    allow_directory: bool,
    ordinary_candidate: bool,
    retry_after_wave: bool,
    prepare_retry_after: Option<Instant>,
    last_wait: &'static str,
    /// Diagnostic timing only: candidate start and completed flight phases.
    timing_started: Option<Instant>,
    timing_phases: Vec<(&'static str, u64)>,
}
impl Lane {
    pub(crate) fn new(
        backend: &Arc<OpenCloudPlaceholderBackend>,
        generation: &Arc<AtomicU64>,
        expected: u64,
        root: ConfiguredRootIdentity,
        allow_file: bool,
        allow_directory: bool,
    ) -> Self {
        Self {
            backend: Arc::downgrade(backend),
            generation: generation.clone(),
            expected,
            root,
            candidate: None,
            waiting_for_slot: false,
            cancel_on_drop: None,
            deferred: None,
            flight: None,
            verified_send_failure: None,
            directory_deadline_context: None,
            activity_phase_observer: None,
            held: false,
            allow_file,
            allow_directory,
            ordinary_candidate: false,
            retry_after_wave: false,
            prepare_retry_after: None,
            last_wait: "unknown",
            timing_started: None,
            timing_phases: Vec::new(),
        }
    }
    pub(crate) fn is_current(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        root: ConfiguredRootIdentity,
    ) -> bool {
        self.expected != 0
            && self.generation.load(Ordering::Acquire) == self.expected
            && root == self.root
            && !backend.recovery_job_revoked()
            && self
                .backend
                .upgrade()
                .is_some_and(|old| Arc::ptr_eq(&old, backend))
    }
    pub(crate) fn allows_file(&self) -> bool {
        self.allow_file
    }
    pub(crate) fn allows_directory(&self) -> bool {
        self.allow_directory
    }
    pub(crate) fn active(&self) -> bool {
        self.candidate.is_some()
    }
    /// An unheld ordinary file candidate neither inside `directory` nor in
    /// the same parent as `directory` (case-insensitive components).
    fn unrelated_ordinary_file(&self, directory: &[String]) -> bool {
        let Some((_, directory_parent)) = directory.split_last() else {
            return false;
        };
        self.ordinary_candidate
            && !self.held
            && !self.retry_after_wave
            && self.verified_send_failure.is_none()
            && self.prepare_retry_after.is_none()
            && self.candidate.as_ref().is_some_and(|candidate| {
                let same = |a: &[String], b: &[String]| {
                    a.len() == b.len() && a.iter().zip(b).all(|(a, b)| a.eq_ignore_ascii_case(b))
                };
                let inside = candidate.components.len() > directory.len()
                    && same(&candidate.components[..directory.len()], directory);
                let sibling = candidate
                    .components
                    .split_last()
                    .is_some_and(|(_, parent)| same(parent, directory_parent));
                candidate.kind == CreateKind::File && !inside && !sibling
            })
    }
    fn original_job_stop_reason(&self) -> Option<&'static str> {
        let candidate = self.candidate.as_ref()?;
        // Observe both original facts before stop() sets cancellation itself.
        // Cancellation includes owner revocation; it does not identify a cause.
        let cancelled = candidate.job.cancellation().is_cancelled();
        let expired = candidate.job.cancellation().is_expired();
        match (cancelled, expired) {
            (true, false) => Some(kind_hold!(
                candidate.kind,
                "original job cancellation observed"
            )),
            (false, true) if candidate.kind == CreateKind::Directory => Some(
                self.directory_deadline_context
                    .as_ref()
                    .map(|context| context())
                    .unwrap_or(kind_hold!(candidate.kind, "original job deadline elapsed")),
            ),
            (false, true) => Some(kind_hold!(candidate.kind, "original job deadline elapsed")),
            (true, true) => Some(kind_hold!(
                candidate.kind,
                "original job cancellation and elapsed deadline observed"
            )),
            (false, false) => None,
        }
    }
    fn consume_flight(&mut self, flight: Flight) {
        self.flight = None;
        if self.timing_phases.len() < 16 {
            self.timing_phases.push((
                flight.phase,
                u64::try_from(flight.accepted_at.elapsed().as_millis()).unwrap_or(u64::MAX),
            ));
        }
    }
    pub(crate) fn stop(&mut self, connection: &ConfiguredRootConnection) {
        self.last_wait = "stopped";
        self.held = true;
        self.activity_phase_observer = None;
        self.cancel_on_drop.take();
        if let Some(candidate) = &self.candidate {
            candidate.job.cancel();
        }
        // Cancel before dropping an unexecuted task. CF flight tracks its disposal.
        let _ = connection.close_fresh_personal_file_create();
        let _ = connection.close_fresh_personal_directory_create();
        let _ = connection.close_fresh_vault_child_create();
        self.deferred.take();
        self.verified_send_failure = None;
        self.prepare_retry_after = None;
    }
    /// Poll even on HOLD so completed/late replies cannot consume a slot forever.
    pub(crate) fn drain_held(
        &mut self,
        connection: &ConfiguredRootConnection,
        workers: &mut Workers,
    ) {
        if self.held {
            while workers.poll().is_some() {}
            let _ = connection.close_fresh_personal_file_create();
            let _ = connection.close_fresh_personal_directory_create();
            let _ = connection.close_fresh_vault_child_create();
        }
    }
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn step(
        &mut self,
        connection: &ConfiguredRootConnection,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        root: ConfiguredRootIdentity,
        components: &[String],
        record_generation: u64,
        kind: CreateKind,
        workers: &mut Workers,
        collect_only: bool,
        publication_pending: bool,
    ) -> Result<bool, FailureContext> {
        let supported_leaf = match components.first().map(String::as_str) {
            Some("Personal") => components.len() >= 2,
            Some("Spaces") => components.len() >= 3,
            _ => false,
        };
        let validation = if !supported_leaf || components.len() > 256 {
            Some(kind_hold!(kind, "candidate namespace refused"))
        } else if (kind == CreateKind::File && !self.allow_file)
            || (kind == CreateKind::Directory && !self.allow_directory)
        {
            Some(kind_hold!(kind, "creation disabled"))
        } else if self.held {
            Some(kind_hold!(kind, "owner already stopped"))
        } else if !self.is_current(backend, root) {
            Some(kind_hold!(kind, "original context changed"))
        } else {
            None
        };
        if let Some(reason) = validation {
            self.stop(connection);
            self.drain_held(connection, workers);
            return Err(reason.into());
        }
        if self.candidate.as_ref().is_some_and(|old| {
            old.components != components || old.generation != record_generation || old.kind != kind
        }) {
            self.stop(connection);
            return Err(kind_hold!(kind, "candidate identity changed").into());
        }
        if self.candidate.is_none() {
            self.directory_deadline_context = None;
            self.activity_phase_observer = None;
            // Capture the original backend transfer-cancel epoch BEFORE first prepare.
            let cancelled = backend
                .recovery_transfer_cancellation()
                .ok_or(kind_hold!(kind, "initial cancellation context unavailable"))?;
            let generations = self.generation.clone();
            let expected = self.expected;
            let original = Arc::downgrade(backend);
            let auth = CapturedAuthorization {
                agent_generation: expected,
                token_generation: backend.scope().token_generation(),
            };
            let current: Arc<dyn Fn(CapturedAuthorization) -> bool + Send + Sync> =
                Arc::new(move |value| {
                    value == auth
                        && generations.load(Ordering::Acquire) == expected
                        && !cancelled()
                        && original
                            .upgrade()
                            .is_some_and(|backend| !backend.recovery_job_revoked())
                });
            let check = current.clone();
            // One original deadline, captured before first prepare, includes queue wait.
            let job = match kind {
                CreateKind::File => {
                    CancellationToken::for_recovery_job(StreamedRecoveryPolicy::default())
                }
                CreateKind::Directory => CancellationToken::for_metadata_job(),
            }
            .with_revocation_check(Arc::new(move || !check(auth)));
            let original_job = job.clone();
            self.cancel_on_drop = Some(CancelOnDrop::new(Arc::new(move || original_job.cancel())));
            self.timing_started = Some(Instant::now());
            self.timing_phases.clear();
            self.candidate = Some(Candidate {
                kind,
                components: components.to_vec(),
                generation: record_generation,
                job,
                current,
            });
        }
        self.waiting_for_slot = collect_only;
        if collect_only {
            self.last_wait = "collect_only";
            return Ok(false);
        }
        if let Some(reason) = self.original_job_stop_reason() {
            self.stop(connection);
            self.drain_held(connection, workers);
            return Err(reason.into());
        }
        if let Some(failure) = self.verified_send_failure.take() {
            record_create_failure(&self.timing_phases);
            self.stop(connection);
            return Err(failure);
        }
        let candidate = self
            .candidate
            .as_ref()
            .ok_or(kind_hold!(kind, "candidate unavailable"))?;
        let step = if let Some(flight) = self.flight {
            let id = flight.id;
            let candidate_kind = candidate.kind;
            let Some(done) = workers.poll_for(id) else {
                self.last_wait = "own_reply";
                return Ok(false);
            };
            self.consume_flight(flight);
            let reply = match done.result {
                Ok(reply)
                    if matching_create_completion(candidate_kind, id, reply.kind(), done.id) =>
                {
                    reply
                }
                result => {
                    let reason = match result {
                        Ok(_) => kind_hold!(kind, "executor completion identity mismatch"),
                        Err(Failure::Cancelled) => kind_hold!(kind, "executor cancelled"),
                        Err(Failure::Panicked) => kind_hold!(kind, "executor panicked"),
                    };
                    self.stop(connection);
                    return Err(reason.into());
                }
            };
            Some(match reply {
                Reply::Vault(reply) => {
                    let failure = reply.failure_context();
                    vault_step(
                        connection
                            .advance_fresh_vault_child_create(*reply)
                            .map_err(|_| failure)?,
                        Stage::Advance,
                        kind,
                    )
                }
                Reply::File(reply) => {
                    let failure = reply.failure_context_after_advance();
                    let hresult = reply.failure_hresult_after_advance();
                    let step = file_step(
                        connection
                            .advance_fresh_personal_file_create(*reply)
                            .map_err(|_| FailureContext::new(failure(), hresult()))?,
                        Stage::Advance,
                        Some(failure()),
                    );
                    match (step, hresult()) {
                        (Step::Held(message), Some(code)) => Step::HeldNative(message, code),
                        (step, _) => step,
                    }
                }
                Reply::Directory(reply) => {
                    let failure = reply.failure_context_after_advance();
                    directory_step(
                        connection
                            .advance_fresh_personal_directory_create(*reply)
                            .map_err(|error| {
                                if let Some(reason) = self.original_job_stop_reason() {
                                    return FailureContext::from(reason);
                                }
                                let hresult = match &error {
                                    raiun_cloudfiles_windows::Error::Native { hresult, .. } => {
                                        Some(*hresult as u32)
                                    }
                                    _ => None,
                                };
                                FailureContext::new(failure(&error), hresult)
                            })?,
                        Stage::Advance,
                    )
                }
            })
        } else if self.deferred.is_none() {
            let auth = CapturedAuthorization {
                agent_generation: self.expected,
                token_generation: backend.scope().token_generation(),
            };
            let parents: Vec<_> = candidate.components[..candidate.components.len() - 1]
                .iter()
                .map(String::as_str)
                .collect();
            let name = candidate
                .components
                .last()
                .ok_or(kind_hold!(kind, "candidate leaf unavailable"))?;
            if !self.ordinary_candidate {
                let object_kind = match candidate.kind {
                    CreateKind::File => {
                        raiun_cloudfiles_windows::namespace_intent::NamespaceObjectKind::File
                    }
                    CreateKind::Directory => {
                        raiun_cloudfiles_windows::namespace_intent::NamespaceObjectKind::Directory
                    }
                };
                Some(vault_step(
                    connection
                        .begin_fresh_vault_child_create(
                            backend,
                            &parents,
                            name,
                            object_kind,
                            auth,
                            record_generation,
                            &candidate.job,
                            candidate.current.clone(),
                            self.generation.clone(),
                        )
                        .map_err(|error| match error {
                            raiun_cloudfiles_windows::Error::CreateAdmission { stage } => {
                                stage.reason()
                            }
                            _ => vault_refused(Stage::Begin, kind),
                        })?,
                    Stage::Begin,
                    kind,
                ))
            } else {
                Some(match candidate.kind {
                    CreateKind::File => file_step(
                        connection
                            .begin_fresh_personal_file_create_in_parent(
                                backend,
                                &parents,
                                name,
                                auth,
                                record_generation,
                                &candidate.job,
                                candidate.current.clone(),
                            )
                            .map_err(|_| {
                                stage_hold!(Stage::Begin, "ordinary file", "owner refused")
                            })?,
                        Stage::Begin,
                        None,
                    ),
                    CreateKind::Directory => directory_step(
                        connection
                            .begin_fresh_personal_directory_create(
                                backend,
                                &parents,
                                name,
                                auth,
                                record_generation,
                                &candidate.job,
                                candidate.current.clone(),
                            )
                            .map_err(|_| {
                                stage_hold!(Stage::Begin, "ordinary directory", "owner refused")
                            })?,
                        Stage::Begin,
                    ),
                })
            }
        } else {
            None
        };
        if let Some(step) = step {
            match step {
                Step::Task(task) => {
                    // Diagnostic observation follows this exact original task;
                    // it neither changes its deadline nor supplies authority.
                    self.directory_deadline_context = task.directory_deadline_context();
                    self.activity_phase_observer = task.activity_phase_observer();
                    self.deferred = Some(task);
                }
                Step::DeferredPrepareTask(task) => {
                    // Retain the exact original Prepare and candidate deadline.
                    // Sibling captures drain first; never immediately re-submit
                    // or replace the original job/ticket. The typed directory
                    // payload and owner limit its read-only deferral to one.
                    let delay = match task.kind() {
                        CreateKind::File => Duration::from_millis(10),
                        CreateKind::Directory => Duration::from_millis(100),
                    };
                    self.directory_deadline_context = task.directory_deadline_context();
                    self.activity_phase_observer = task.activity_phase_observer();
                    self.deferred = Some(task);
                    self.retry_after_wave = true;
                    self.prepare_retry_after = Some(Instant::now() + delay);
                    self.last_wait = "prepare_deferred";
                    return Ok(false);
                }
                Step::BusyVaultTask(task) => {
                    self.directory_deadline_context = task.directory_deadline_context();
                    self.activity_phase_observer = task.activity_phase_observer();
                    self.deferred = Some(task);
                    self.last_wait = "other_prepare_busy";
                    return Ok(false);
                }
                Step::BusyFile => {
                    // A closed-writer retry must not rediscover metadata while
                    // sibling captures are unresolved in the same wave.
                    self.retry_after_wave = self.ordinary_candidate;
                    self.last_wait = "admission_busy";
                    return Ok(false);
                }
                Step::Ordinary => {
                    self.ordinary_candidate = true;
                    self.last_wait = "ordinary_selected";
                    return Ok(false);
                }
                Step::Completed => {
                    if let Some(started) = self.timing_started.take() {
                        record_create_timing(kind, started.elapsed(), &self.timing_phases);
                    }
                    self.last_wait = "completed";
                    self.ordinary_candidate = false;
                    self.candidate = None;
                    self.directory_deadline_context = None;
                    self.activity_phase_observer = None;
                    self.cancel_on_drop.take();
                    return Ok(true);
                }
                Step::Held(reason) => {
                    record_create_failure(&self.timing_phases);
                    self.stop(connection);
                    return Err(reason.into());
                }
                Step::HeldNative(reason, code) => {
                    record_create_failure(&self.timing_phases);
                    self.stop(connection);
                    return Err(FailureContext::new(reason, Some(code)));
                }
            }
        }
        if self
            .prepare_retry_after
            .is_some_and(|deadline| Instant::now() < deadline)
        {
            self.last_wait = "prepare_retry_delay";
            return Ok(false);
        }
        if let Some(task) = self.deferred.take() {
            if task.kind() != kind {
                self.stop(connection);
                return Err(kind_hold!(kind, "executor task kind mismatch").into());
            }
            let requires_pre_capture_barrier = task.requires_pre_capture_barrier();
            let ordinary_file_prepare = requires_pre_capture_barrier
                && self.ordinary_candidate
                && matches!(task, Task::File(_));
            let remote_file_discovery = ordinary_file_prepare
                && matches!(&task, Task::File(file) if file.is_remote_file_discovery());
            let remote_directory_step =
                matches!(&task, Task::Directory(directory) if directory.is_remote_directory_step());
            // Drain existing scans while a sibling prepares publication or
            // settles an upload. Don't let a new history reader get ahead of
            // a completion still validating its lease before queueing. SDK
            // discovery stays independent. Reply barriers are unchanged.
            if publication_pending
                && requires_pre_capture_barrier
                && !remote_file_discovery
                && !remote_directory_step
            {
                self.deferred = Some(task);
                self.last_wait = "recovery_publication";
                return Ok(false);
            }
            let unsent_directory =
                matches!(&task, Task::Directory(dir) if dir.is_unsent_preflight());
            let file_send_or_refresh =
                matches!(&task, Task::File(file) if file.is_file_send_or_refresh());
            let snapshot_preparation =
                matches!(&task, Task::File(file) if file.is_snapshot_preparation());
            let completion_writer =
                matches!(&task, Task::File(file) if file.is_completion_writer());
            let phase = task.activity_phase();
            match workers.submit(task) {
                Ok(id) => {
                    // Retain classification only with this exact accepted ID.
                    // A refused submission retains its original task instead.
                    self.flight = Some(Flight {
                        id,
                        requires_pre_capture_barrier,
                        ordinary_file_prepare,
                        remote_directory_step,
                        unsent_directory,
                        remote_file_discovery,
                        file_send_or_refresh,
                        snapshot_preparation,
                        completion_writer,
                        phase,
                        accepted_at: Instant::now(),
                    });
                    self.prepare_retry_after = None;
                    self.last_wait = "accepted";
                }
                Err(task) => {
                    self.deferred = Some(task);
                    self.last_wait = "worker_capacity_or_unavailable";
                }
            }
        }
        Ok(false)
    }
}

impl Drop for Lane {
    fn drop(&mut self) {
        // Owner unwind must cancel before the enclosing worker executor joins.
        self.cancel_on_drop.take();
        self.deferred.take();
    }
}

// Extra candidates own only their original identity, cancellation and deadline.
// They have no native admission or worker until an execution slot opens.
const FILE_WINDOW: usize = WORKERS + WORKERS / 2;

/// At most WORKERS started creates, including any independent directory.
/// Directory/vault work and parent changes remain serial namespace barriers.
pub(crate) struct Producer {
    lanes: Vec<Lane>,
    round_ready: bool,
    reserve_directory: bool,
    last_wait: &'static str,
    /// Directories this producer completed (`LocalCompleted`) on an ordinary
    /// lane, newest last and bounded. Scheduling only: a file directly inside
    /// one may join a running ordinary wave of another folder. Every native
    /// admission, parent and remote check of that file is unchanged.
    ordinary_directories: Vec<Vec<String>>,
}
const MAX_ORDINARY_DIRECTORIES: usize = 64;
fn same_components(a: &[String], b: &[String]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(a, b)| a.eq_ignore_ascii_case(b))
}
fn starts_with_components(path: &[String], prefix: &[String]) -> bool {
    path.len() >= prefix.len() && same_components(&path[..prefix.len()], prefix)
}
impl Producer {
    pub(crate) fn new(
        backend: &Arc<OpenCloudPlaceholderBackend>,
        generation: &Arc<AtomicU64>,
        expected: u64,
        root: ConfiguredRootIdentity,
        allow_file: bool,
        allow_directory: bool,
    ) -> Self {
        Self {
            lanes: (0..if raiun_cloudfiles_windows::streamed_store::installed_sqlite_recovery()
                .is_some()
            {
                FILE_WINDOW
            } else {
                WORKERS
            })
                .map(|_| {
                    Lane::new(
                        backend,
                        generation,
                        expected,
                        root,
                        allow_file,
                        allow_directory,
                    )
                })
                .collect(),
            round_ready: false,
            reserve_directory: false,
            last_wait: "unknown",
            ordinary_directories: Vec::new(),
        }
    }
    pub(crate) fn last_wait(&self) -> &'static str {
        self.last_wait
    }
    pub(crate) fn lane_observations(&self) -> Vec<LaneObservation> {
        let now = Instant::now();
        self.lanes
            .iter()
            // Queued hints already contribute to pending_files.
            .filter(|lane| lane.active() && !lane.waiting_for_slot)
            .chain(self.lanes.iter().filter(|lane| !lane.active()))
            .take(WORKERS)
            .map(|lane| LaneObservation {
                kind: match lane.candidate.as_ref().map(|candidate| candidate.kind) {
                    Some(CreateKind::File) => "file",
                    Some(CreateKind::Directory) => "directory",
                    None => "other",
                },
                phase: lane
                    .activity_phase_observer
                    .as_ref()
                    .filter(|_| lane.flight.is_some() || lane.deferred.is_some())
                    // Resolve only at this existing publication boundary. The
                    // status cache still stores a fixed string, not a live reader.
                    .map(|observe| observe())
                    .or_else(|| lane.flight.map(|flight| flight.phase))
                    .or_else(|| lane.deferred.as_ref().map(Task::activity_phase))
                    .unwrap_or("unknown"),
                last_wait: lane.last_wait,
                active: lane.active(),
                held: lane.held,
                deferred: lane.deferred.is_some(),
                flight: lane.flight.is_some(),
                retry: lane.retry_after_wave || lane.prepare_retry_after.is_some(),
                age_since_accepted_ms: lane.flight.map(|flight| {
                    u64::try_from(
                        now.saturating_duration_since(flight.accepted_at)
                            .as_millis(),
                    )
                    .unwrap_or(u64::MAX)
                }),
            })
            .collect()
    }
    pub(crate) fn is_current(
        &self,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        root: ConfiguredRootIdentity,
    ) -> bool {
        self.lanes.iter().all(|lane| lane.is_current(backend, root))
    }
    pub(crate) fn allows_file(&self) -> bool {
        self.lanes[0].allows_file()
    }
    pub(crate) fn allows_directory(&self) -> bool {
        self.lanes[0].allows_directory()
    }
    pub(crate) fn active(&self) -> bool {
        self.lanes.iter().any(Lane::active)
    }
    pub(crate) fn active_kind_for(&self, generation: u64) -> Option<CreateKind> {
        self.lanes.iter().find_map(|lane| {
            lane.candidate
                .as_ref()
                .filter(|c| c.generation == generation)
                .map(|c| c.kind)
        })
    }
    fn started(&self) -> usize {
        self.lanes
            .iter()
            .filter(|lane| lane.active() && !lane.waiting_for_slot)
            .count()
    }
    pub(crate) fn has_collection_room(&self) -> bool {
        self.lanes.iter().any(|lane| !lane.active())
    }
    pub(crate) fn can_reserve_directory(&self) -> bool {
        self.lanes.len() > WORKERS
            && self.active_directory().is_none()
            && self.lanes.iter().any(|lane| lane.waiting_for_slot)
    }
    pub(crate) fn reserve_directory_slot(&mut self) {
        self.reserve_directory = true;
    }
    pub(crate) fn can_join(&self, components: &[String]) -> bool {
        !components.is_empty()
            && self.lanes.iter().any(|lane| !lane.active())
            && (self.same_parent_join(components) || self.cross_folder_join(components))
    }
    /// A file directly inside a directory this producer completed as ordinary
    /// may take a free lane of a running wave of another folder. Every other
    /// active lane must be an unheld ordinary file (not this same path) or a
    /// new directory that neither contains this file nor shares its parent
    /// (a MKCOL beside would move the parent revision its PUT is bound to).
    fn cross_folder_join(&self, components: &[String]) -> bool {
        let Some((_, parent)) = components.split_last() else {
            return false;
        };
        !parent.is_empty()
            && self
                .ordinary_directories
                .iter()
                .any(|directory| same_components(directory, parent))
            && self.lanes.iter().any(Lane::active)
            && self.lanes.iter().filter(|lane| lane.active()).all(|lane| {
                let Some(candidate) = lane.candidate.as_ref() else {
                    return false;
                };
                match candidate.kind {
                    CreateKind::File => {
                        lane.ordinary_candidate
                            && !lane.held
                            && !lane.retry_after_wave
                            && lane.verified_send_failure.is_none()
                            && lane.prepare_retry_after.is_none()
                            && !same_components(&candidate.components, components)
                    }
                    CreateKind::Directory => {
                        !starts_with_components(components, &candidate.components)
                            && candidate
                                .components
                                .split_last()
                                .is_some_and(|(_, own_parent)| !same_components(own_parent, parent))
                    }
                }
            })
    }
    fn same_parent_join(&self, components: &[String]) -> bool {
        self.lanes.iter().filter(|lane| lane.active()).all(|lane| {
            lane.ordinary_candidate
                && lane.candidate.as_ref().is_some_and(|candidate| {
                    candidate.kind == CreateKind::File
                        && candidate.components.len() == components.len()
                        && candidate.components[..components.len() - 1]
                            .iter()
                            .zip(&components[..components.len() - 1])
                            .all(|(a, b)| a.eq_ignore_ascii_case(b))
                })
        })
    }
    /// Scheduling only: a new directory's create may take a free lane beside
    /// running ordinary file uploads when every active lane is an unheld,
    /// undeferred ordinary file candidate outside that directory and outside
    /// its parent (a file PUT is conditional on its own parent's current
    /// revision, which a MKCOL beside it would move). No other directory,
    /// vault or rename lane may be active. Its flights may then advance like
    /// an ordinary file Prepare. Every recovery scan still gates capture.
    pub(crate) fn can_host_directory(&self, components: &[String]) -> bool {
        self.started() < WORKERS
            && self.has_collection_room()
            && self.independent_directory(components)
    }
    // Planning may reserve the first slot released during this pass, even
    // when all workers are busy now. Admission still requires actual room.
    pub(crate) fn independent_directory(&self, components: &[String]) -> bool {
        !components.is_empty()
            && self.started() > 0
            && self
                .lanes
                .iter()
                .filter(|lane| lane.active())
                .all(|lane| lane.unrelated_ordinary_file(components) && lane.deferred.is_none())
    }
    /// An active ordinary file lies at or below the new directory's parent.
    fn parent_holds_ordinary_file(&self, components: &[String]) -> bool {
        let Some((_, parent)) = components.split_last() else {
            return false;
        };
        !parent.is_empty()
            && self.lanes.iter().any(|lane| {
                lane.ordinary_candidate
                    && !lane.waiting_for_slot
                    && !lane.held
                    && lane.candidate.as_ref().is_some_and(|candidate| {
                        candidate.kind == CreateKind::File
                            && candidate.components.len() > parent.len() + 1
                            && candidate.components[..parent.len()]
                                .iter()
                                .zip(parent)
                                .all(|(a, b)| a.eq_ignore_ascii_case(b))
                    })
            })
    }
    /// A flight of the one active directory lane whose create still runs
    /// beside only unrelated ordinary files (rechecked at every advancement).
    fn beside_directory_flight(&self, flight: Flight) -> bool {
        let Some((index, lane)) = self
            .lanes
            .iter()
            .enumerate()
            .find(|(_, lane)| lane.flight.is_some_and(|own| own.id == flight.id))
        else {
            return false;
        };
        let Some(directory) = lane
            .candidate
            .as_ref()
            .filter(|candidate| candidate.kind == CreateKind::Directory)
        else {
            return false;
        };
        !lane.held
            && lane.verified_send_failure.is_none()
            && self
                .lanes
                .iter()
                .enumerate()
                .filter(|(other, lane)| *other != index && lane.active())
                .all(|(_, lane)| lane.unrelated_ordinary_file(&directory.components))
    }
    /// The active directory create lane's components, if one is running.
    pub(crate) fn active_directory(&self) -> Option<&[String]> {
        self.lanes.iter().find_map(|lane| {
            lane.candidate
                .as_ref()
                .filter(|candidate| candidate.kind == CreateKind::Directory)
                .map(|candidate| candidate.components.as_slice())
        })
    }
    /// Scheduling only: a started wave may take a new member only while no
    /// lane waits for its siblings to drain (a deferred Prepare or a busy
    /// closed-writer retry) and none is held, so a rolling window can never
    /// keep a waiting lane's siblings active indefinitely.
    pub(crate) fn admits_rolling_member(&self) -> bool {
        self.lanes.iter().all(|lane| {
            !lane.held
                && lane.verified_send_failure.is_none()
                && !lane.retry_after_wave
                && lane.prepare_retry_after.is_none()
        })
    }
    pub(crate) fn pipeline_ready(&self, generation: u64) -> bool {
        self.lanes.iter().any(|lane| {
            lane.ordinary_candidate
                && lane.candidate.as_ref().is_some_and(|candidate| {
                    candidate.generation == generation && candidate.kind == CreateKind::File
                })
        })
    }
    pub(crate) fn original_stop_reason(&self) -> Option<&'static str> {
        self.lanes.iter().find_map(Lane::original_job_stop_reason)
    }

    fn retry_waits_for_sibling(&self, index: usize) -> bool {
        let retry = &self.lanes[index];
        if !retry.retry_after_wave {
            return false;
        }
        // Only the original, uncaptured directory retry may overlap an
        // unrelated, already captured file transfer. File retries still drain
        // their siblings. A scan, snapshot or completion still blocks a retry.
        let directory = retry.candidate.as_ref().filter(|c| {
            c.kind == CreateKind::Directory
                && retry.ordinary_candidate
                && retry.prepare_retry_after.is_some()
                && !retry.held
                && retry.flight.is_none()
        });
        self.lanes.iter().enumerate().any(|(other, lane)| {
            if other == index || !lane.active() || lane.waiting_for_slot || lane.retry_after_wave {
                return false;
            }
            !directory.is_some_and(|directory| {
                lane.flight
                    .is_some_and(|flight| flight.file_send_or_refresh)
                    && lane.deferred.is_none()
                    && lane.unrelated_ordinary_file(&directory.components)
                    && lane.original_job_stop_reason().is_none()
            })
        })
    }

    pub(crate) fn begin_round(&mut self, workers: &mut Workers) {
        self.reserve_directory = false;
        self.round_ready = workers.all_completed();
    }
    fn flight_barrier_ready(
        &self,
        flight: Flight,
        full_round_ready: bool,
        workers: &mut Workers,
    ) -> bool {
        // A discovery reply can only hand its own admission back to a new
        // Prepare task. Do not make it wait for other read-only scans. The
        // new task has its own ID and is never exempted as discovery.
        if flight.remote_file_discovery {
            return true;
        }
        let beside_files = flight.requires_pre_capture_barrier
            && !flight.ordinary_file_prepare
            && self.beside_directory_flight(flight);
        if flight.requires_pre_capture_barrier && !flight.ordinary_file_prepare && !beside_files {
            return full_round_ready;
        }
        // Accepted ordinary-file Send/Refresh flights may overlap, and an
        // ordinary file's Prepare may advance to its owner capture while only
        // such flights run: they upload other, already captured files and the
        // capture refuses (Busy, then retries) if one holds the store's quota.
        // A new directory's flight beside only unrelated ordinary files
        // advances the same way (`beside_directory_flight`). Discovery can
        // only return a route to the owner, never enter a recovery scan. Every other
        // Prepare, vault or unknown task must finish. A disjoint ordinary
        // directory's SDK-only step has no recovery scan or native work.
        // It can overlap the same local file capture as a sibling upload.
        // Check the exact accepted flight, live jobs and paths again here.
        // Directory Prepare and all owner publication stay serialized.
        let independent = self
            .lanes
            .iter()
            .filter_map(|lane| {
                lane.flight
                    .filter(|other| {
                        !other.requires_pre_capture_barrier
                            || (other.remote_file_discovery
                                && lane.ordinary_candidate
                                && !lane.held
                                && lane.original_job_stop_reason().is_none()
                                && (flight.ordinary_file_prepare
                                    || !flight.requires_pre_capture_barrier
                                    || (beside_files && flight.remote_directory_step)))
                            || ((!flight.requires_pre_capture_barrier
                                || (flight.ordinary_file_prepare && lane.ordinary_candidate))
                                && other.remote_directory_step
                                && lane.original_job_stop_reason().is_none()
                                && self.beside_directory_flight(*other))
                    })
                    .map(|flight| flight.id)
            })
            .collect::<Vec<_>>();
        workers.all_completed_except(&independent)
    }
    /// Use the existing file-wave order. An unrelated, unfinished or failed
    /// reply keeps its own normal advancement and cannot be overtaken here.
    pub(crate) fn advance_ready_file_sends(
        &mut self,
        connection: &ConfiguredRootConnection,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        root: ConfiguredRootIdentity,
        pending: &[(Vec<String>, u64)],
        workers: &mut Workers,
    ) -> Result<(), FailureContext> {
        let mut ready: Vec<(usize, Flight)> = Vec::new();
        for (components, generation) in pending.iter().take(4) {
            let Some((index, lane)) = self.lanes.iter().enumerate().find(|(_, lane)| {
                lane.candidate.as_ref().is_some_and(|candidate| {
                    candidate.generation == *generation
                        && candidate.kind == CreateKind::File
                        && candidate.components == *components
                })
            }) else {
                break;
            };
            let Some(flight) = lane.flight else {
                break;
            };
            if lane.held
                || !lane.allow_file
                || !lane.ordinary_candidate
                || lane.deferred.is_some()
                || lane.verified_send_failure.is_some()
                || lane.retry_after_wave
                || lane.prepare_retry_after.is_some()
                || !lane.is_current(backend, root)
                || lane.original_job_stop_reason().is_some()
                || flight.phase != "send"
                || flight.requires_pre_capture_barrier
                || !self.flight_barrier_ready(flight, self.round_ready, workers)
                || !workers.ready_matches(flight.id, |reply| successful_file_send(reply, flight.id))
            {
                break;
            }
            if ready
                .iter()
                .any(|(existing, prior)| *existing == index || prior.id == flight.id)
            {
                return Err(HOLD.into());
            }
            ready.push((index, flight));
        }
        if ready.len() < 2 {
            return Ok(());
        }

        let mut replies = Vec::with_capacity(ready.len());
        let mut failures = Vec::with_capacity(ready.len());
        for &(index, flight) in &ready {
            let completion = workers
                .poll_for_if(flight.id, |reply| successful_file_send(reply, flight.id))
                .ok_or(HOLD)?;
            let Ok(Reply::File(reply)) = completion.result else {
                return Err(HOLD.into());
            };
            self.lanes[index].consume_flight(flight);
            failures.push(reply.failure_context_after_advance());
            replies.push(*reply);
        }
        let steps = connection.advance_verified_file_sends(replies);
        if steps.len() != ready.len() {
            return Err(HOLD.into());
        }
        for (((index, _), step), failure) in ready.into_iter().zip(steps).zip(failures) {
            let lane = &mut self.lanes[index];
            if let Ok(FileCreateStep::Task(task)) = step {
                let task = Task::File(Box::new(task));
                lane.activity_phase_observer = task.activity_phase_observer();
                lane.directory_deadline_context = task.directory_deadline_context();
                lane.deferred = Some(task);
            } else {
                lane.verified_send_failure = Some(failure().into());
            }
        }
        Ok(())
    }
    /// Scheduling only: a completed original flight may avoid the owner's idle
    /// sleep at its normal advancement barrier. The normal step still rechecks
    /// every admission and deadline.
    pub(crate) fn completed_flight_for_idle_wait(
        &self,
        workers: &mut Workers,
        already_observed: &[(u64, u64)],
    ) -> Option<(u64, u64)> {
        self.completed_matching(workers, |_, key| !already_observed.contains(&key))
    }

    /// Only prioritize work the normal file-wave loop can actually consume.
    /// Peeking reserves no capacity and grants no dispatch or capture rights.
    pub(crate) fn ready_pending_file(
        &self,
        workers: &mut Workers,
        pending: &[(Vec<String>, u64)],
    ) -> bool {
        self.completed_matching(workers, |candidate, _| {
            candidate.kind == CreateKind::File
                && pending.iter().any(|(path, generation)| {
                    *generation == candidate.generation && *path == candidate.components
                })
        })
        .is_some()
    }

    fn completed_matching(
        &self,
        workers: &mut Workers,
        eligible: impl Fn(&Candidate, (u64, u64)) -> bool,
    ) -> Option<(u64, u64)> {
        let full_round_ready = workers.all_completed();
        self.lanes.iter().find_map(|lane| {
            let candidate = lane.candidate.as_ref()?;
            let flight = lane.flight?;
            let key = (candidate.generation, flight.id);
            (!lane.held
                && lane.deferred.is_none()
                && !lane.retry_after_wave
                && lane.prepare_retry_after.is_none()
                && lane.original_job_stop_reason().is_none()
                && eligible(candidate, key)
                && workers.is_ready(flight.id)
                && self.flight_barrier_ready(flight, full_round_ready, workers))
            .then_some(key)
        })
    }
    pub(crate) fn stop(&mut self, connection: &ConfiguredRootConnection) {
        self.last_wait = "stopped";
        for lane in &mut self.lanes {
            lane.stop(connection);
        }
    }
    pub(crate) fn drain_held(
        &mut self,
        connection: &ConfiguredRootConnection,
        workers: &mut Workers,
    ) {
        for lane in &mut self.lanes {
            lane.drain_held(connection, workers);
        }
    }
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn step(
        &mut self,
        connection: &ConfiguredRootConnection,
        backend: &Arc<OpenCloudPlaceholderBackend>,
        root: ConfiguredRootIdentity,
        components: &[String],
        record_generation: u64,
        kind: CreateKind,
        workers: &mut Workers,
    ) -> Result<bool, FailureContext> {
        let index = self.lanes.iter().position(|lane| {
            lane.candidate
                .as_ref()
                .is_some_and(|candidate| candidate.generation == record_generation)
        });
        let inherit = index.is_none()
            && self.active()
            && kind == CreateKind::File
            && self.can_join(components);
        let beside = index.is_none()
            && self.active()
            && kind == CreateKind::Directory
            && self.can_host_directory(components);
        // Its parent contains (or is) the parent of an active ordinary file,
        // whose own classification found no vault there or above: the new
        // directory inherits that ordinary classification, like a rolling
        // file member, instead of a vault discovery under the root-wide ticket.
        let beside_ordinary = beside && self.parent_holds_ordinary_file(components);
        let index = match index {
            Some(index) => index,
            None => {
                if self.active() && !inherit && !beside {
                    self.last_wait = "active_lane_exclusive";
                    return Ok(false);
                }
                self.lanes
                    .iter()
                    .position(|lane| !lane.active())
                    .ok_or(HOLD)?
            }
        };
        // A scheduling barrier cannot hide a stopped original job. This only
        // closes/drains its existing owner; no reply is advanced here.
        if let Some(reason) = self.lanes[index].original_job_stop_reason() {
            let lane = &mut self.lanes[index];
            lane.stop(connection);
            lane.drain_held(connection, workers);
            return Err(reason.into());
        }
        // A collected hint owns no capture. Let retries drain before activating
        // it, and leave one slot for the validated directory head this round.
        if self.lanes[index].waiting_for_slot
            && (self.started() >= WORKERS - usize::from(self.reserve_directory)
                || !self.admits_rolling_member())
        {
            self.lanes[index].last_wait = "worker_capacity_or_unavailable";
            return Ok(false);
        }
        if self.retry_waits_for_sibling(index) {
            self.last_wait = "sibling_drain";
            self.lanes[index].last_wait = "sibling_drain";
            return Ok(false);
        }
        let reply_ready = self.lanes[index]
            .flight
            .is_none_or(|flight| self.flight_barrier_ready(flight, self.round_ready, workers));
        // A published sequence-zero directory is not yet eligible for the
        // history classifier's disjointness proof. Defer new file scans until
        // the owner advances preflight, including if submission was refused or
        // the reply is buffered. Preflight itself never waits on a queued scan.
        // File discovery, snapshots and settlement remain independently runnable.
        let publication_pending = self.lanes.iter().enumerate().any(|(other, lane)| {
            if other == index {
                return false;
            }
            if kind == CreateKind::File
                && (lane.flight.is_some_and(|flight| flight.unsent_directory)
                    || matches!(lane.deferred.as_ref(), Some(Task::Directory(dir)) if dir.is_unsent_preflight()))
            {
                return true;
            }
            lane.flight.is_some_and(|flight| {
                    flight.snapshot_preparation
                        || (flight.completion_writer && !workers.is_ready(flight.id))
                        // An earlier lane must not restart the scan barrier in
                        // front of a buffered verification or refresh reply.
                        // Only delay new work. Never consume or admit by phase.
                        || (lane.ordinary_candidate
                            && !lane.held
                            && !flight.requires_pre_capture_barrier
                            && matches!(flight.phase, "send" | "refresh")
                            && workers.is_ready(flight.id))
                })
        });
        let lane = &mut self.lanes[index];
        lane.retry_after_wave = false;
        if inherit || beside_ordinary {
            lane.ordinary_candidate = true;
        }
        // No capture or post-capture advancement bypasses a recovery scan.
        if !reply_ready {
            self.last_wait = "metadata_round";
            lane.last_wait = "metadata_round";
            return Ok(false);
        }
        self.last_wait = "lane_advance";
        let ordinary_directory = kind == CreateKind::Directory && lane.ordinary_candidate;
        let result = lane.step(
            connection,
            backend,
            root,
            components,
            record_generation,
            kind,
            workers,
            inherit,
            publication_pending,
        );
        if ordinary_directory && matches!(result, Ok(true)) {
            if self.ordinary_directories.len() >= MAX_ORDINARY_DIRECTORIES {
                self.ordinary_directories.remove(0);
            }
            self.ordinary_directories.push(components.to_vec());
        }
        result
    }
}

/// Diagnostic per-file create timing (fixed phase labels + ms; no names,
/// paths or ids). Last completed file plus rolling averages over 32.
struct TimingSample {
    total_ms: u64,
    phases: Vec<(&'static str, u64)>,
}
static CREATE_TIMINGS: std::sync::Mutex<std::collections::VecDeque<TimingSample>> =
    std::sync::Mutex::new(std::collections::VecDeque::new());

fn record_create_timing(kind: CreateKind, total: Duration, phases: &[(&'static str, u64)]) {
    if kind != CreateKind::File {
        return;
    }
    if let Ok(mut samples) = CREATE_TIMINGS.lock() {
        if samples.len() >= 32 {
            samples.pop_front();
        }
        samples.push_back(TimingSample {
            total_ms: u64::try_from(total.as_millis()).unwrap_or(u64::MAX),
            phases: phases.to_vec(),
        });
    }
}

/// `{last: {total_ms, sdk: {phase: ms}, owner_ms}, average: {...}, samples}`.
/// `sdk` is the time each SDK flight spent from acceptance to collection;
/// `owner_ms` is the rest (owner steps, barriers, waits between flights).
pub(crate) fn create_timing_summary() -> serde_json::Value {
    let Ok(samples) = CREATE_TIMINGS.lock() else {
        return serde_json::Value::Null;
    };
    let describe = |total: u64, phases: &std::collections::BTreeMap<&'static str, u64>| {
        let sdk: u64 = phases.values().sum();
        serde_json::json!({
            "total_ms": total,
            "sdk": phases,
            "owner_ms": total.saturating_sub(sdk),
        })
    };
    let Some(last) = samples.back() else {
        return serde_json::json!({ "samples": 0, "last_failure": failure_summary() });
    };
    let mut last_phases = std::collections::BTreeMap::new();
    for (phase, ms) in &last.phases {
        *last_phases.entry(*phase).or_insert(0u64) += ms;
    }
    let count = samples.len() as u64;
    let mut sums = std::collections::BTreeMap::new();
    let mut total = 0u64;
    for sample in samples.iter() {
        total = total.saturating_add(sample.total_ms);
        for (phase, ms) in &sample.phases {
            let entry = sums.entry(*phase).or_insert(0u64);
            *entry = entry.saturating_add(*ms);
        }
    }
    for value in sums.values_mut() {
        *value /= count;
    }
    serde_json::json!({
        "last_failure": failure_summary(),
        "prepare_stages": prepare_stages(),
        "last": describe(last.total_ms, &last_phases),
        "average": describe(total / count, &sums),
        "samples": count,
    })
}

/// Phase of the last flight collected before a create was held, and its ms.
static LAST_FAILED_PHASE: std::sync::Mutex<Option<(&'static str, u64)>> =
    std::sync::Mutex::new(None);

fn record_create_failure(phases: &[(&'static str, u64)]) {
    if let Ok(mut last) = LAST_FAILED_PHASE.lock() {
        *last = Some(phases.last().copied().unwrap_or(("before_first_flight", 0)));
    }
}

fn failure_summary() -> serde_json::Value {
    let phase = LAST_FAILED_PHASE.lock().ok().and_then(|last| *last);
    serde_json::json!({
        "phase": phase.map(|(phase, _)| phase),
        "phase_ms": phase.map(|(_, ms)| ms),
        "label": raiun_cloudfiles_windows::last_create_failure_label(),
    })
}

/// Slowest preparation stages: [stage, avg_ms, count] (fixed labels).
fn prepare_stages() -> serde_json::Value {
    serde_json::Value::Array(
        raiun_cloudfiles_windows::preparation_stage_times()
            .into_iter()
            .map(|(stage, avg, count)| serde_json::json!([stage, avg, count]))
            .collect(),
    )
}

#[cfg(test)]
mod beta_scheduling_tests {
    use super::*;

    // No provider, account, file handle or network operation is needed to
    // evaluate scheduling eligibility and retry barriers.
    fn wave(started: usize, queued: usize) -> Producer {
        let lanes = (0..FILE_WINDOW)
            .map(|i| {
                let active = i < started + queued;
                Lane {
                    backend: Weak::new(),
                    generation: Arc::new(AtomicU64::new(1)),
                    expected: 1,
                    root: ConfiguredRootIdentity {
                        volume_serial: 1,
                        file_index: 1,
                    },
                    candidate: active.then(|| Candidate {
                        kind: CreateKind::File,
                        components: vec!["Personal".into(), "A".into(), format!("f{i}")],
                        generation: i as u64 + 1,
                        job: CancellationToken::for_recovery_job(StreamedRecoveryPolicy::default()),
                        current: Arc::new(|_| true),
                    }),
                    waiting_for_slot: active && i >= started,
                    cancel_on_drop: None,
                    deferred: None,
                    flight: None,
                    verified_send_failure: None,
                    directory_deadline_context: None,
                    activity_phase_observer: None,
                    held: false,
                    allow_file: true,
                    allow_directory: true,
                    ordinary_candidate: active,
                    retry_after_wave: false,
                    prepare_retry_after: None,
                    last_wait: "unknown",
                    timing_started: None,
                    timing_phases: Vec::new(),
                }
            })
            .collect();
        Producer {
            lanes,
            round_ready: false,
            reserve_directory: false,
            last_wait: "unknown",
            ordinary_directories: Vec::new(),
        }
    }

    #[test]
    fn only_a_disjoint_transfer_can_run_beside_the_original_directory_retry() {
        let mut p = wave(2, 0);
        p.lanes[0].retry_after_wave = true;
        p.lanes[0].prepare_retry_after = Some(Instant::now());
        p.lanes[1].flight = Some(Flight {
            id: 1,
            requires_pre_capture_barrier: false,
            ordinary_file_prepare: false,
            remote_directory_step: false,
            unsent_directory: false,
            remote_file_discovery: false,
            file_send_or_refresh: true,
            snapshot_preparation: false,
            completion_writer: false,
            phase: "send",
            accepted_at: Instant::now(),
        });
        assert!(p.retry_waits_for_sibling(0));
        let c = p.lanes[0].candidate.as_mut().unwrap();
        c.kind = CreateKind::Directory;
        c.components = vec!["Personal".into(), "B".into()];
        c.job = CancellationToken::for_metadata_job();
        assert!(!p.retry_waits_for_sibling(0));
        p.lanes[1].flight.as_mut().unwrap().file_send_or_refresh = false;
        assert!(p.retry_waits_for_sibling(0));
        p.lanes[1].flight.as_mut().unwrap().file_send_or_refresh = true;
        p.lanes[0].candidate.as_mut().unwrap().components[1] = "A".into();
        assert!(p.retry_waits_for_sibling(0));
        p.lanes[0].candidate.as_mut().unwrap().components[1] = "B".into();
        p.lanes[1].candidate.as_ref().unwrap().job.cancel();
        assert!(p.retry_waits_for_sibling(0));
        assert!(p.original_stop_reason().is_some());
    }

    #[test]
    fn full_wave_can_plan_but_cannot_start_a_directory_before_a_worker_frees() {
        let mut p = wave(WORKERS, 1);
        let next = vec!["Personal".into(), "B".into()];
        assert_eq!(p.started(), WORKERS);
        assert!(p.independent_directory(&next));
        assert!(p.can_reserve_directory());
        assert!(!p.can_host_directory(&next));
        p.lanes[0].candidate = None;
        assert!(p.can_host_directory(&next));
        assert!(!p.can_host_directory(&["Personal".into(), "a".into()]));
        assert!(!p.can_host_directory(&["Personal".into(), "A".into(), "sibling".into()]));
        let mut full = wave(WORKERS, FILE_WINDOW - WORKERS);
        full.lanes[0].waiting_for_slot = true;
        assert!(!full.has_collection_room());
        assert!(!full.can_host_directory(&next));
    }

    #[test]
    fn queued_files_do_not_prove_parent_and_retry_cooldown_blocks_refill() {
        let mut p = wave(0, 2);
        let next = vec!["Personal".into(), "B".into()];
        assert!(!p.parent_holds_ordinary_file(&next));
        assert!(!p.can_host_directory(&next));
        p.lanes[0].waiting_for_slot = false;
        assert!(p.parent_holds_ordinary_file(&next));
        p.lanes[0].retry_after_wave = true;
        assert!(!p.admits_rolling_member());
        p.lanes[0].retry_after_wave = false;
        p.lanes[0].prepare_retry_after = Some(Instant::now() + Duration::from_secs(1));
        assert!(!p.admits_rolling_member());
        assert!(!p.can_host_directory(&next));
        p.lanes[0].prepare_retry_after = None;
        assert!(p.admits_rolling_member());
        assert!(p.can_host_directory(&next));
    }
}
