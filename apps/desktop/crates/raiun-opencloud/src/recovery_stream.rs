//! Streaming recovery/create of an ordinary file, with independent full-body
//! readback. These checks do not establish namespace atomicity on the server.
//! Errors after dispatch leave delivery uncertain: callers must retain their
//! immutable snapshot and original condition, and must not automatically retry.

use super::*;
use bytes::Bytes;
use futures_util::{Stream, StreamExt, stream};
use sha2::{Digest, Sha256};
use std::pin::Pin;
use std::sync::atomic::AtomicBool;
use tokio::io::{AsyncRead, AsyncReadExt};

const CHUNK: usize = 64 * 1024;

enum CreateParent<'a> {
    Captured(&'a RecoveryCreateParent<'a>),
    // Only the first native send may select its transport revision. The
    // original intent's path and resource ID are already fixed.
    Fresh { path: &'a str, resource_id: &'a str },
}

type SpaceCheck<'a> = dyn Fn(&[CloudSpace], RangeReadContext) -> Result<(), CloudError> + 'a;
type Accepted = Box<dyn FnOnce() + Send + 'static>;

/// Extra provider checks within one fresh conditional create. The caller
/// can veto the SDK's discovery, never supply or substitute its own route.
/// The hooks run synchronously and are dropped before the send returns.
pub struct FreshCreateChecks<'a> {
    pub max_spaces: usize,
    pub check_spaces: &'a SpaceCheck<'a>,
    pub check_root: &'a dyn Fn(&RemoteEntry) -> Result<(), CloudError>,
    pub reject: &'a dyn Fn(&CloudError),
    /// Scheduling rendezvous after all mutable checks. No authority to
    /// modify the selected endpoint, conditions, body or deadline.
    pub before_put: &'a dyn Fn() -> Result<Box<dyn FnOnce() -> bool + Send>, CloudError>,
    /// Aggregate HTTP activity only. No identifiers, payload or response.
    pub observe_http: fn(bool),
}

struct HttpActivity(fn(bool));
impl Drop for HttpActivity {
    fn drop(&mut self) {
        (self.0)(false);
    }
}

enum CreateSchedule<'a> {
    Active(Accepted),
    BeforeParent(
        Box<dyn FnOnce() -> Result<Accepted, CloudError> + 'a>,
        Option<FreshCreateChecks<'a>>,
    ),
}

enum ReadbackPath {
    Recovery,
    ParentCreate,
    SpaceRootCreate {
        literal_names: bool,
        initial: Option<(CloudSpace, Url, u64)>,
    },
}

/// HTTP 201 plus independent observed metadata/content. The observed ID is
/// not an atomic server-created-ID receipt, parent CAS, or native authority.
pub struct RecoveryCreateReadback {
    pub observed: RecoveryStreamReadback,
}

/// Immutable expected parent tuple for one create. These inputs are not an
/// authorization capability or proof that a server atomically enforces DAV If.
/// Debug formatting is intentionally absent for remote metadata.
pub struct RecoveryCreateParent<'a> {
    pub path: &'a str,
    pub resource_id: &'a str,
    pub etag: &'a str,
}

fn validate_create_parent(
    root: &str,
    target: &str,
    parent: &RecoveryCreateParent<'_>,
) -> Result<(), CloudError> {
    for path in [root, parent.path] {
        if path.len() > 32 * 1024 || path.contains("//") || (path != "/" && path.ends_with('/')) {
            return Err(invalid("create parent path is not canonical"));
        }
        validate_logical_path(path)?;
    }
    if parent.path != logical_parent(target)
        || parent.resource_id.len() > 4096
        || parent.resource_id.trim() != parent.resource_id
        || parent.resource_id.starts_with('/')
        || Url::parse(parent.resource_id).is_ok()
        || parent.etag.len() > 4096
    {
        return Err(invalid("create parent binding is invalid"));
    }
    stream_metadata(parent.resource_id, parent.etag)
}

/// A complete, revision-conditioned readback; not authority to discard local
/// recovery data or acknowledge a native file without its separate guards.
pub struct RecoveryStreamReadback {
    pub entry: RemoteEntry,
    pub bytes: u64,
    pub sha256: [u8; 32],
}

fn source_error() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "recovery source validation failed",
    )
}

struct StrictReader<R, C> {
    reader: R,
    remaining: u64,
    hash: Sha256,
    digest: [u8; 32],
    budget: TransferBudget,
    cancelled: C,
    progress: async_body::BodyProgress,
    verified: Arc<AtomicBool>,
}

impl<R, C> StrictReader<R, C>
where
    R: AsyncRead + Unpin,
    C: Fn() -> bool,
{
    async fn next(&mut self) -> io::Result<Option<Bytes>> {
        if (self.cancelled)() {
            return Err(source_error());
        }
        let mut bytes = Zeroizing::new(Vec::new());
        if self.remaining != 0 {
            self.progress.budget_wait_started();
            let reservation = self
                .budget
                .acquire_cancellable_async(
                    TransferDirection::Upload,
                    self.remaining.min(CHUNK as u64) as usize,
                    &self.cancelled,
                )
                .await;
            self.progress.budget_wait_finished();
            let reservation = reservation?;
            bytes.resize(reservation.granted(), 0);
            // Do not expose source errors: their messages may contain local paths.
            let count = self
                .reader
                .read(&mut bytes)
                .await
                .map_err(|_| source_error())?;
            reservation.settle(count);
            if count == 0 || (self.cancelled)() {
                return Err(source_error());
            }
            bytes.truncate(count);
            self.remaining -= count as u64;
            self.hash.update(bytes.as_slice());
        }
        if self.remaining == 0 && !self.verified.load(Ordering::Acquire) {
            // Hyper need not poll again after Content-Length bytes. Validate
            // digest AND EOF before yielding that last chunk (also for empty files).
            let mut extra = Zeroizing::new([0u8; 1]);
            let count = self
                .reader
                .read(extra.as_mut())
                .await
                .map_err(|_| source_error())?;
            if count != 0
                || (self.cancelled)()
                || self.hash.clone().finalize().as_slice() != self.digest
            {
                return Err(source_error());
            }
            self.verified.store(true, Ordering::Release);
        }
        if bytes.is_empty() {
            Ok(None)
        } else {
            self.progress.bytes_progressed();
            // Only one bounded plaintext chunk enters the HTTP body at a time;
            // the local source buffer is zeroized when it leaves this scope.
            Ok(Some(Bytes::copy_from_slice(&bytes)))
        }
    }
}

type UploadStream = Pin<Box<dyn Stream<Item = io::Result<Bytes>> + Send>>;

async fn strict_upload<R, C>(mut source: StrictReader<R, C>) -> io::Result<UploadStream>
where
    R: AsyncRead + Unpin + Send + 'static,
    C: Fn() -> bool + Send + Sync + 'static,
{
    // Empty bodies may never be polled by the HTTP stack. Preflight the first
    // chunk, which proves EOF for empty sources before dispatching any request.
    let first = source.next().await?;
    let initial = stream::iter(first.map(Ok));
    let rest = stream::try_unfold(source, |mut source| async move {
        if source.verified.load(Ordering::Acquire) {
            return Ok(None);
        }
        Ok(source.next().await?.map(|bytes| (bytes, source)))
    });
    Ok(Box::pin(initial.chain(rest)))
}

fn stream_metadata_context(context: RangeReadContext) -> RangeReadContext {
    RangeReadContext {
        deadline: context
            .deadline
            .min(Instant::now() + Duration::from_secs(30)),
        token_generation: context.token_generation,
    }
}

fn stream_metadata_step<T>(
    client: &OpenCloudClient,
    context: RangeReadContext,
    operation: impl FnOnce() -> Result<T, CloudError>,
) -> Result<T, CloudError> {
    let child = stream_metadata_context(context);
    client.ensure_context_current(child)?;
    let _guard = RangeContextGuard::enter(child);
    let result = operation()?;
    client.ensure_context_current(child)?;
    Ok(result)
}

impl OpenCloudClient {
    fn stream_context_current(&self, context: RangeReadContext) -> Result<(), CloudError> {
        self.ensure_context_current(context)?;
        if self.transfer_budget.is_paused() {
            return Err(CloudError::new(
                ErrorKind::Offline,
                "recovery transfer was cancelled or paused",
            ));
        }
        Ok(())
    }

    fn stream_entry(
        &self,
        space: &str,
        path: &str,
        id: &str,
        etag: &str,
        size: u64,
    ) -> Result<RemoteEntry, CloudError> {
        let entry = CloudBackend::stat(self, space, path)?;
        validate_stream_entry(&entry, path, id, etag, size)?;
        Ok(entry)
    }

    fn observe_space_root_create_target(
        &self,
        space: &str,
        path: &str,
        expected_root_id: &str,
        context: RangeReadContext,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<(CloudSpace, Url, RemoteEntry), CloudError> {
        validate_recovery_root_input("/", expected_root_id)?;
        let security = self.security_generation.load(Ordering::Acquire);
        // Resolve once for this observation. The ordinary walk checks the
        // root before any child request and stats the same URL returned here.
        let (selected, url) = {
            let discovery = stream_metadata_context(context);
            self.stream_context_current(discovery)?;
            ensure_not_cancelled(&cancelled)?;
            let _guard = RangeContextGuard::enter(discovery);
            let target = self.resolve_dav_with_context(space, path, Some(discovery))?;
            self.stream_context_current(discovery)?;
            self.ensure_security_current(security)?;
            ensure_not_cancelled(&cancelled)?;
            target
        };
        let context = stream_metadata_context(context);
        let check_root = |_: &CloudSpace, root: &RemoteEntry| {
            self.stream_context_current(context)?;
            self.ensure_security_current(security)?;
            ensure_not_cancelled(&cancelled)?;
            if root.id != expected_root_id {
                return Err(conflict("recovery root identity changed"));
            }
            Ok(())
        };
        let entry = self.stat_discovered_ordinary_observed_with_context(
            &selected,
            path,
            context,
            Some(&check_root),
        )?;
        self.stream_context_current(context)?;
        self.ensure_security_current(security)?;
        ensure_not_cancelled(&cancelled)?;
        Ok((selected, url, entry))
    }

    /// Upload a protected blocking reader on a dedicated, demand-driven worker.
    /// Call on a synchronous engine worker: shutdown joins the source worker and
    /// can block if its underlying synchronous read never returns. The same
    /// source/pin remains owned through independent remote GET and final metadata
    /// checks. A verified transport result is accepted only after actual EOF and
    /// successful joined source destruction; failures retain caller recovery data.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_upload_blocking_reader_with_context<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        expected_resource_id: &str,
        expected_etag: &str,
        expected_size: u64,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
    ) -> Result<RecoveryStreamReadback, CloudError>
    where
        R: std::io::Read + Send + 'static,
    {
        self.recovery_upload_blocking_reader_cancellable_with_context(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            expected_resource_id,
            expected_etag,
            expected_size,
            reader,
            content_length,
            expected_sha256,
            context,
            Arc::new(|| false),
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn recovery_upload_blocking_reader_cancellable_with_context<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        expected_resource_id: &str,
        expected_etag: &str,
        expected_size: u64,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<RecoveryStreamReadback, CloudError>
    where
        R: std::io::Read + Send + 'static,
    {
        let cancellation = self.transfer_budget.cancellation();
        let (mut worker, reader) = crate::blocking_reader::start(reader)
            .map_err(|_| invalid("recovery source worker could not start"))?;
        let result = self.recovery_upload_reader_cancellable_with_context(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            expected_resource_id,
            expected_etag,
            expected_size,
            reader,
            content_length,
            expected_sha256,
            context,
            Arc::clone(&cancelled),
        );
        // Always join, including admission/transport/readback failures. Never
        // replace an existing transport error with a later shutdown diagnosis.
        let completion = worker.cancel_and_join();
        match result {
            Err(error) => Err(error),
            Ok(proof) if completion == crate::blocking_reader::WorkerCompletion::Eof => {
                self.stream_context_current(context)?;
                ensure_not_cancelled(&|| cancelled())?;
                ensure_not_cancelled(&|| cancellation.is_cancelled())?;
                Ok(proof)
            }
            Ok(_) => Err(invalid("recovery source worker did not complete safely")),
        }
    }

    /// Upload an immutable source to an existing file using its original strong
    /// ETag, then independently GET/hash the complete resulting revision.
    /// A successful PUT alone is never returned as verified delivery.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_upload_reader_with_context<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        expected_resource_id: &str,
        expected_etag: &str,
        expected_size: u64,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
    ) -> Result<RecoveryStreamReadback, CloudError>
    where
        R: AsyncRead + Unpin + Send + 'static,
    {
        self.recovery_upload_reader_cancellable_with_context(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            expected_resource_id,
            expected_etag,
            expected_size,
            reader,
            content_length,
            expected_sha256,
            context,
            Arc::new(|| false),
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn recovery_upload_reader_cancellable_with_context<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        expected_resource_id: &str,
        expected_etag: &str,
        expected_size: u64,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<RecoveryStreamReadback, CloudError>
    where
        R: AsyncRead + Unpin + Send + 'static,
    {
        stream_metadata(expected_resource_id, expected_etag)?;
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        let _guard = RangeContextGuard::enter(context);
        let path = recovery_target_path(remote_root_path, relative_path)?;
        stream_metadata_step(self, context, || {
            self.validate_recovery_root(space, remote_root_path, expected_root_id)
        })?;
        stream_metadata_step(self, context, || {
            self.stream_entry(
                space,
                &path,
                expected_resource_id,
                expected_etag,
                expected_size,
            )
        })?;
        let (selected, url) =
            stream_metadata_step(self, context, || self.transfer_url(space, &path))?;
        stream_metadata_step(self, context, || {
            self.ensure_writable_target(&selected, &url, &path)
        })?;
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        let (request, token) = self.request_async(Method::PUT, &url)?;
        let budget = self.transfer_budget.clone();
        let cancel = budget.cancellation();
        let pause_budget = budget.clone();
        let body_cancel = cancel.clone();
        let generation = self.context_generation_fence();
        let body_generation = generation.clone();
        let body_job_cancelled = Arc::clone(&cancelled);
        let timeout = transfer_timeout_for_context(
            context,
            &budget,
            TransferDirection::Upload,
            content_length,
        )?;
        let verified = Arc::new(AtomicBool::new(false));
        let witness = Arc::clone(&verified);
        let result = async_body::run_body_operation_cancellable(
            &self.body_runtime,
            self.body_idle_timeout,
            timeout,
            || {
                cancelled()
                    || pause_budget.is_paused()
                    || cancel.is_cancelled()
                    || !generation.matches(context.token_generation)
            },
            move |progress| async move {
                let body = strict_upload(StrictReader {
                    reader,
                    remaining: content_length,
                    hash: Sha256::new(),
                    digest: expected_sha256,
                    budget,
                    cancelled: move || {
                        body_job_cancelled()
                            || body_cancel.is_cancelled()
                            || !body_generation.matches(context.token_generation)
                    },
                    progress,
                    verified: witness,
                })
                .await
                .map_err(|_| invalid("recovery source validation failed"))?;
                let response = request
                    .header(CONTENT_LENGTH, content_length)
                    .header(CONTENT_TYPE, "application/octet-stream")
                    .header(IF_MATCH, expected_etag)
                    .timeout(timeout)
                    .body(reqwest::Body::wrap_stream(body))
                    .send()
                    .await
                    .map_err(network)?;
                checked_async(
                    response,
                    &[StatusCode::CREATED, StatusCode::NO_CONTENT],
                    &token,
                )?;
                Ok(())
            },
        );
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        ensure_not_cancelled(&|| cancel.is_cancelled())?;
        result?;
        if !verified.load(Ordering::Acquire) {
            return Err(invalid("recovery source was not completely consumed"));
        }
        stream_metadata_step(self, context, || {
            self.validate_recovery_root(space, remote_root_path, expected_root_id)
        })?;
        let after = stream_metadata_step(self, context, || CloudBackend::stat(self, space, &path))?;
        validate_recovery_entry(&after, &path)?;
        stream_metadata(expected_resource_id, &after.etag)?;
        if after.id != expected_resource_id
            || after.size != content_length
            || !after.writable
            || after.directory
            || after.encrypted
        {
            return Err(conflict("recovery upload could not be verified"));
        }
        let readback = self.recovery_read_digest_cancellable_with_context(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            expected_resource_id,
            &after.etag,
            content_length,
            expected_sha256,
            context,
            Arc::clone(&cancelled),
        )?;
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        ensure_not_cancelled(&|| cancel.is_cancelled())?;
        Ok(readback)
    }

    /// Blocking-source create sibling. Retains the source worker through full
    /// readback and joins on every return path, including failed admission.
    /// A synchronous read/destructor must return before shutdown can finish.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_create_blocking_reader_cancellable_with_context<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<RecoveryCreateReadback, CloudError>
    where
        R: std::io::Read + Send + 'static,
    {
        let original_cancel = self.transfer_budget.cancellation();
        let cancelled: Arc<dyn Fn() -> bool + Send + Sync> =
            Arc::new(move || cancelled() || original_cancel.is_cancelled());
        let (mut worker, reader) = crate::blocking_reader::start(reader)
            .map_err(|_| invalid("create source worker could not start"))?;
        let result = self.recovery_create_reader_cancellable_with_context(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            reader,
            content_length,
            expected_sha256,
            context,
            Arc::clone(&cancelled),
        );
        let completion = worker.cancel_and_join();
        match result {
            Err(error) => Err(error),
            Ok(proof) if completion == crate::blocking_reader::WorkerCompletion::Eof => {
                self.stream_context_current(context)?;
                ensure_not_cancelled(&|| cancelled())?;
                Ok(proof)
            }
            Ok(_) => Err(invalid("create source worker did not complete safely")),
        }
    }

    /// Parent-bound sibling; same joined source-worker disposal and original
    /// context/cancellation. No fallback to an unbound create is performed.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_create_blocking_reader_with_parent_cancellable_with_context<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        parent: &RecoveryCreateParent<'_>,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<RecoveryCreateReadback, CloudError>
    where
        R: std::io::Read + Send + 'static,
    {
        let original_cancel = self.transfer_budget.cancellation();
        let cancelled: Arc<dyn Fn() -> bool + Send + Sync> =
            Arc::new(move || cancelled() || original_cancel.is_cancelled());
        let (mut worker, reader) = crate::blocking_reader::start(reader)
            .map_err(|_| invalid("create source worker could not start"))?;
        let result = self.recovery_create_reader_with_parent_cancellable_with_context(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            parent,
            reader,
            content_length,
            expected_sha256,
            context,
            Arc::clone(&cancelled),
        );
        let completion = worker.cancel_and_join();
        match result {
            Err(error) => Err(error),
            Ok(proof) if completion == crate::blocking_reader::WorkerCompletion::Eof => {
                self.stream_context_current(context)?;
                ensure_not_cancelled(&|| cancelled())?;
                Ok(proof)
            }
            Ok(_) => Err(invalid("create source worker did not complete safely")),
        }
    }

    /// Opt-in first live create with a scheduling-only accepted notification.
    /// The hook runs after HTTP 201 and strict body consumption, before the
    /// unchanged independent readback. It grants no recovery or native proof.
    #[allow(clippy::too_many_arguments)]
    pub fn fresh_create_blocking_reader_with_parent_accepted_cancellable_with_context<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        parent: Option<&RecoveryCreateParent<'_>>,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
        accepted: Box<dyn FnOnce() + Send + 'static>,
    ) -> Result<RecoveryCreateReadback, CloudError>
    where
        R: std::io::Read + Send + 'static,
    {
        self.fresh_create_with_acceptance(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            parent.map(CreateParent::Captured),
            reader,
            content_length,
            expected_sha256,
            context,
            cancelled,
            CreateSchedule::Active(accepted),
        )
    }

    /// Start a new Space-root upload with the original parent identity. Capture
    /// its transport revision in the same fresh ancestry walk, then check that
    /// exact revision again before PUT. Never use for a resumed operation.
    /// The scheduler must grant the write turn before the parent lookup.
    /// The returned release hook fires only on checked, fully consumed 201.
    #[allow(clippy::too_many_arguments)]
    pub fn fresh_create_with_live_parent<R>(
        &self,
        space: &str,
        expected_root_id: &str,
        relative_path: &str,
        parent: Option<(&str, &str)>,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
        begin_write: impl FnOnce() -> Result<Box<dyn FnOnce() + Send + 'static>, CloudError>,
    ) -> Result<RecoveryCreateReadback, CloudError>
    where
        R: std::io::Read + Send + 'static,
    {
        self.fresh_create_with_checked_parent(
            space,
            expected_root_id,
            relative_path,
            parent,
            reader,
            content_length,
            expected_sha256,
            context,
            cancelled,
            None,
            begin_write,
        )
    }

    /// The provider's checks must succeed on this operation's fresh Space
    /// list and root before any descendant lookup or write. All independent
    /// postflight checks remain outside this observation. For a checked
    /// provider, the scheduling callback runs after the first fresh target
    /// stat validates the created file and before conditional content GET.
    #[allow(clippy::too_many_arguments)]
    pub fn fresh_create_with_checked_parent<R>(
        &self,
        space: &str,
        expected_root_id: &str,
        relative_path: &str,
        parent: Option<(&str, &str)>,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
        checks: Option<FreshCreateChecks<'_>>,
        begin_write: impl FnOnce() -> Result<Box<dyn FnOnce() + Send + 'static>, CloudError>,
    ) -> Result<RecoveryCreateReadback, CloudError>
    where
        R: std::io::Read + Send + 'static,
    {
        self.fresh_create_with_acceptance(
            space,
            "/",
            expected_root_id,
            relative_path,
            parent.map(|(path, resource_id)| CreateParent::Fresh { path, resource_id }),
            reader,
            content_length,
            expected_sha256,
            context,
            cancelled,
            CreateSchedule::BeforeParent(Box::new(begin_write), checks),
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn fresh_create_with_acceptance<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        parent: Option<CreateParent<'_>>,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
        schedule: CreateSchedule<'_>,
    ) -> Result<RecoveryCreateReadback, CloudError>
    where
        R: std::io::Read + Send + 'static,
    {
        let original_cancel = self.transfer_budget.cancellation();
        let cancelled: Arc<dyn Fn() -> bool + Send + Sync> =
            Arc::new(move || cancelled() || original_cancel.is_cancelled());
        let (mut worker, mut reader) = crate::blocking_reader::start(reader)
            .map_err(|_| invalid("create source worker could not start"))?;
        if matches!(&schedule, CreateSchedule::BeforeParent(_, Some(_))) {
            self.stream_context_current(context)?;
            ensure_not_cancelled(&|| cancelled())?;
            if !self.transfer_budget.is_paused() {
                // This only starts local authenticated decoding. StrictReader
                // still reserves every byte, checks EOF and digest, and is
                // the sole path to the conditional HTTP body.
                reader.pipeline_upload();
            }
        }
        let result = self.recovery_create_reader_inner(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            reader,
            content_length,
            expected_sha256,
            context,
            Arc::clone(&cancelled),
            parent,
            Some(schedule),
        );
        let completion = worker.cancel_and_join();
        match result {
            Err(error) => Err(error),
            Ok(proof) if completion == crate::blocking_reader::WorkerCompletion::Eof => {
                self.stream_context_current(context)?;
                ensure_not_cancelled(&|| cancelled())?;
                Ok(proof)
            }
            Ok(_) => Err(invalid("create source worker did not complete safely")),
        }
    }

    /// Create an ordinary file with one Absent/root-conditioned PUT and require
    /// HTTP 201 followed by an independent exact-ETag/ID/length/hash full GET.
    /// Not an atomic created-ID receipt. OC9 normal PUT can resolve an existing
    /// node if a competitor appears before initiation, despite If-None-Match;
    /// its zero-byte TouchFile route is not proven no-clobber. Pre-stat, 201
    /// and GET do not establish atomic absence and cannot undo an overwrite. No fallback/retry is performed. After any possible
    /// dispatch error callers retain source/intent and treat delivery as uncertain.
    /// An async body may be dropped after sending: protected-source callers keep
    /// a separate master pin or use the joined blocking-reader sibling.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_create_reader_cancellable_with_context<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<RecoveryCreateReadback, CloudError>
    where
        R: AsyncRead + Unpin + Send + 'static,
    {
        self.recovery_create_reader_inner(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            reader,
            content_length,
            expected_sha256,
            context,
            cancelled,
            None,
            None,
        )
    }

    /// One parent-bound Absent/root-conditioned create. The exact captured
    /// parent ID/revision is freshly checked before PUT and emitted as an
    /// additional tagged If condition. Post-create parent revision may change;
    /// its original ID/path/plain writable role must still match after readback.
    /// These observations/headers do not prove server-side atomicity or justify
    /// retry, local ACK or production activation on an unqualified server.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_create_reader_with_parent_cancellable_with_context<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        parent: &RecoveryCreateParent<'_>,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<RecoveryCreateReadback, CloudError>
    where
        R: AsyncRead + Unpin + Send + 'static,
    {
        self.recovery_create_reader_inner(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            reader,
            content_length,
            expected_sha256,
            context,
            cancelled,
            Some(CreateParent::Captured(parent)),
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn recovery_create_reader_inner<R>(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        reader: R,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
        parent: Option<CreateParent<'_>>,
        schedule: Option<CreateSchedule<'_>>,
    ) -> Result<RecoveryCreateReadback, CloudError>
    where
        R: AsyncRead + Unpin + Send + 'static,
    {
        // Capture the original cancellation epoch before metadata/source work;
        // composed callback also fences the independently invoked readback.
        let original_cancel = self.transfer_budget.cancellation();
        let cancelled: Arc<dyn Fn() -> bool + Send + Sync> =
            Arc::new(move || cancelled() || original_cancel.is_cancelled());
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        let _guard = RangeContextGuard::enter(context);
        set_create_phase("pre_put_metadata");
        let path = if parent.is_some() {
            recovery_parent_create_target_path(remote_root_path, relative_path)?
        } else {
            recovery_target_path(remote_root_path, relative_path)?
        };
        let (mut parent, live) = match parent {
            Some(CreateParent::Captured(parent)) => {
                validate_create_parent(remote_root_path, &path, parent)?;
                (Some(parent), None)
            }
            Some(CreateParent::Fresh {
                path: folder,
                resource_id,
            }) => {
                if remote_root_path != "/"
                    || folder != logical_parent(&path)
                    || folder == "/"
                    || resource_id.is_empty()
                {
                    return Err(invalid("invalid fresh create parent"));
                }
                (None, Some((folder, resource_id)))
            }
            None => (None, None),
        };
        let (mut accepted, mut begin_write, provider) = match schedule {
            None => (None, None, None),
            Some(CreateSchedule::Active(release)) => (Some(release), None, None),
            Some(CreateSchedule::BeforeParent(enter, checks)) => (None, Some(enter), checks),
        };
        let transport_revision;
        let transport_parent;
        let (selected, url, condition) = if remote_root_path == "/" {
            if expected_root_id.is_empty()
                || expected_root_id.len() > MAX_DAV_ENTRY
                || expected_root_id.chars().any(char::is_control)
            {
                return Err(invalid("recovery root identity is invalid"));
            }
            // Use one fresh discovery and ordered ordinary ancestry/absence
            // observation for THIS preparation only. It cannot authorize a
            // later operation, a replay, or independent postflight readback.
            let observation = stream_metadata_step(self, context, || {
                self.scheduled_create_metadata(
                    space,
                    &path,
                    Some(expected_root_id),
                    parent
                        .map(|parent| parent.resource_id)
                        .or_else(|| live.map(|(_, id)| id)),
                    true,
                    &|| !cancelled() && self.stream_context_current(context).is_ok(),
                    provider.as_ref(),
                    || {
                        if let Some(enter) = begin_write.take() {
                            ensure_not_cancelled(&|| cancelled())?;
                            set_create_phase("write_turn");
                            accepted = Some(enter()?);
                            set_create_phase("pre_put_ancestry");
                            ensure_not_cancelled(&|| cancelled())?;
                        }
                        Ok(())
                    },
                )
            })?;
            if begin_write.is_some() {
                return Err(invalid("missing conditional create write turn"));
            }
            if observation.target.is_some() {
                set_create_phase("pre_put_existing");
                return Err(conflict("create target already exists"));
            }
            self.stream_context_current(context)?;
            ensure_not_cancelled(&|| cancelled())?;
            let mut selected = observation.space;
            let root_url = self.validate_identity_addressed_root(&selected, expected_root_id)?;
            let url = append_logical_path(&root_url, &path)?;
            selected.dav_url = root_url.to_string();
            if let Some((folder, resource_id)) = live {
                let observed = observation
                    .ancestors
                    .last()
                    .ok_or_else(|| invalid("missing fresh parent"))?;
                transport_revision = observed.etag.clone();
                transport_parent = RecoveryCreateParent {
                    path: folder,
                    resource_id,
                    etag: &transport_revision,
                };
                validate_create_parent(remote_root_path, &path, &transport_parent)?;
                parent = Some(&transport_parent);
            }
            let parent_condition = if let Some(parent) = parent {
                if !root_url.username().is_empty() || root_url.password().is_some() {
                    return Err(invalid(
                        "create parent DAV root is outside the original origin",
                    ));
                }
                let observed = observation.ancestors.last().unwrap_or(&observation.root);
                // Do not rebase the captured parent revision to a new one.
                // The exact original ID/path/revision is both observed here
                // and emitted in the conditional PUT below.
                validate_recovery_entry(observed, parent.path)?;
                stream_metadata(&observed.id, &observed.etag)?;
                if observed.id != parent.resource_id
                    || observed.etag != parent.etag
                    || !observed.directory
                    || observed.encrypted
                    || !observed.writable
                    || observed.etag.len() > 4096
                {
                    return Err(conflict("create parent identity, revision or role changed"));
                }
                if live.is_some() {
                    // The first observation supplies the transport tag. A
                    // direct re-stat must still match it after the absence check.
                    ensure_not_cancelled(&|| cancelled())?;
                    Some(stream_metadata_step(self, context, || {
                        set_create_phase("pre_put_parent_revision");
                        self.create_parent_condition(&selected, parent, true)
                    })?)
                } else {
                    let parent_url = append_logical_path(&root_url, parent.path)?;
                    Some(format!("<{parent_url}> ([{}])", parent.etag))
                }
            } else {
                None
            };
            // Keep the separate late root revision observation, even though
            // the rest of the ancestry was already checked in this operation.
            let root_condition = stream_metadata_step(self, context, || {
                set_create_phase("pre_put_root_revision");
                self.root_write_condition_after_observation(
                    &selected,
                    &observation.root,
                    expected_root_id,
                )
            })?;
            let condition = match parent_condition {
                Some(parent) => format!("{root_condition} {parent}"),
                None => root_condition,
            };
            (selected, url, condition)
        } else {
            // Keep the established non-Space-root recovery route separate.
            stream_metadata_step(self, context, || {
                self.validate_recovery_root(space, remote_root_path, expected_root_id)
            })?;
            stream_metadata_step(self, context, || {
                match CloudBackend::stat(self, space, &path) {
                    Err(error) if error.kind == ErrorKind::NotFound => Ok(()),
                    Err(error) => Err(error),
                    Ok(_) => Err(conflict("create target already exists")),
                }
            })?;
            let (mut selected, url) =
                stream_metadata_step(self, context, || self.transfer_url(space, &path))?;
            let root_condition = stream_metadata_step(self, context, || {
                selected.dav_url = self
                    .validate_identity_addressed_root(&selected, expected_root_id)?
                    .to_string();
                self.ensure_writable_target(&selected, &url, &path)?;
                self.root_write_condition(&selected, &path, expected_root_id)
            })?;
            let condition = if let Some(parent) = parent {
                ensure_not_cancelled(&|| cancelled())?;
                let tag = stream_metadata_step(self, context, || {
                    self.create_parent_condition(&selected, parent, true)
                })?;
                format!("{root_condition} {tag}")
            } else {
                root_condition
            };
            (selected, url, condition)
        };
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        // Never hold metadata admission across the group rendezvous. Validate
        // cancellation, credential generation and original deadline again after it.
        let dispatch = if let Some(checks) = provider.as_ref() {
            let dispatch = (checks.before_put)()?;
            self.stream_context_current(context)?;
            ensure_not_cancelled(&|| cancelled())?;
            Some(dispatch)
        } else {
            None
        };
        let observe_http = provider.as_ref().map(|checks| checks.observe_http);
        set_create_phase("put");
        let (request, token) = self.request_async(Method::PUT, &url)?;
        let budget = self.transfer_budget.clone();
        let cancel = budget.cancellation();
        let pause_budget = budget.clone();
        let body_cancel = cancel.clone();
        let generation = self.context_generation_fence();
        let body_generation = generation.clone();
        let body_job_cancelled = Arc::clone(&cancelled);
        let timeout = transfer_timeout_for_context(
            context,
            &budget,
            TransferDirection::Upload,
            content_length,
        )?;
        let verified = Arc::new(AtomicBool::new(false));
        let witness = Arc::clone(&verified);
        let result = async_body::run_body_operation_cancellable(
            &self.body_runtime,
            self.body_idle_timeout,
            timeout,
            || {
                cancelled()
                    || pause_budget.is_paused()
                    || cancel.is_cancelled()
                    || !generation.matches(context.token_generation)
            },
            move |progress| async move {
                let body = strict_upload(StrictReader {
                    reader,
                    remaining: content_length,
                    hash: Sha256::new(),
                    digest: expected_sha256,
                    budget,
                    cancelled: move || {
                        body_job_cancelled()
                            || body_cancel.is_cancelled()
                            || !body_generation.matches(context.token_generation)
                    },
                    progress,
                    verified: witness,
                })
                .await
                .map_err(|_| invalid("recovery source validation failed"))?;
                if let Some(dispatch) = dispatch
                    && !dispatch()
                {
                    return Err(conflict("fresh create group closed before dispatch"));
                }
                let _activity = observe_http.map(|observe| {
                    observe(true);
                    HttpActivity(observe)
                });
                let response = request
                    .header(CONTENT_LENGTH, content_length)
                    .header(CONTENT_TYPE, "application/octet-stream")
                    .header(IF_NONE_MATCH, "*")
                    .header("If", condition)
                    .header("Cache-Control", "no-cache")
                    .timeout(timeout)
                    .body(reqwest::Body::wrap_stream(body))
                    .send()
                    .await
                    .map_err(network)?;
                checked_async(response, &[StatusCode::CREATED], &token)?;
                Ok(())
            },
        );
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        ensure_not_cancelled(&|| cancel.is_cancelled())?;
        result?;
        if !verified.load(Ordering::Acquire) {
            return Err(invalid("recovery source was not completely consumed"));
        }
        // Existing non-provider callers signal at checked HTTP acceptance.
        // A concurrent provider group retains its permit through the initial
        // independent observation below. A failed observation closes the
        // group by dropping the unused callback, without replaying the PUT.
        if provider.is_none()
            && let Some(release) = accepted.take()
        {
            release();
        }
        // HTTP 201 was received: the file now exists remotely. Every later
        // failure is a verification failure, never an unknown create.
        set_create_phase("post_put_stat");
        // The just-created file's metadata can be briefly incomplete or
        // unavailable while the server post-processes it, as for the readback
        // below. This step only READS: retry the same stat and validation with
        // the same bounded backoff inside the original context deadline. A
        // response that stays invalid fails exactly as before.
        let mut delay = std::time::Duration::from_millis(250);
        let mut initial = None;
        let after = loop {
            let observed = (|| -> Result<RemoteEntry, CloudError> {
                let entry = if remote_root_path == "/" {
                    let security = self.security_generation.load(Ordering::Acquire);
                    let (route, url, entry) = self.observe_space_root_create_target(
                        space,
                        &path,
                        expected_root_id,
                        context,
                        cancelled.as_ref(),
                    )?;
                    self.ensure_security_current(security)?;
                    initial = Some((route, url, security));
                    entry
                } else {
                    stream_metadata_step(self, context, || {
                        self.validate_recovery_root(space, remote_root_path, expected_root_id)
                    })?;
                    stream_metadata_step(self, context, || CloudBackend::stat(self, space, &path))?
                };
                validate_recovery_entry(&entry, &path)?;
                stream_metadata(&entry.id, &entry.etag)?;
                Ok(entry)
            })();
            match observed {
                Err(error)
                    if post_put_metadata_not_ready(&error)
                        && !cancelled()
                        && std::time::Instant::now() + delay < context.deadline =>
                {
                    POST_PUT_STAT_RETRIES.fetch_add(1, Ordering::Relaxed);
                    std::thread::sleep(delay);
                    delay = (delay * 2).min(std::time::Duration::from_secs(4));
                    self.stream_context_current(context)?;
                }
                result => break result?,
            }
        };
        if after.id.starts_with('/')
            || Url::parse(&after.id).is_ok()
            || after.size != content_length
            || !after.writable
            || after.directory
            || after.encrypted
        {
            return Err(conflict("recovery upload could not be verified"));
        }
        validate_stream_entry(&after, &path, &after.id, &after.etag, content_length)?;
        if let Some(release) = accepted {
            self.stream_context_current(context)?;
            ensure_not_cancelled(&|| cancelled())?;
            release();
        }
        set_create_phase("readback");
        // The created file can be temporarily unreadable while the server
        // post-processes it (OpenCloud/oCIS: HTTP 425 Too Early, 423 Locked,
        // 429/503 back-pressure). These answers come from a READ of an
        // already-created file, so re-reading is idempotent: retry the SAME
        // conditional GET (exact id/ETag/length/hash) with bounded backoff
        // inside the original context deadline. Nothing is re-sent or adopted.
        let mut delay = std::time::Duration::from_millis(250);
        let readback = loop {
            match self.recovery_read_digest_inner(
                space,
                remote_root_path,
                expected_root_id,
                relative_path,
                &after.id,
                &after.etag,
                content_length,
                expected_sha256,
                context,
                Arc::clone(&cancelled),
                if remote_root_path == "/" {
                    ReadbackPath::SpaceRootCreate {
                        literal_names: parent.is_some(),
                        initial: initial.take(),
                    }
                } else if parent.is_some() {
                    ReadbackPath::ParentCreate
                } else {
                    ReadbackPath::Recovery
                },
            ) {
                Err(error)
                    if readback_not_ready(&error)
                        && !cancelled()
                        && std::time::Instant::now() + delay < context.deadline =>
                {
                    std::thread::sleep(delay);
                    delay = (delay * 2).min(std::time::Duration::from_secs(4));
                    self.stream_context_current(context)?;
                }
                result => break result?,
            }
        };
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        ensure_not_cancelled(&|| cancel.is_cancelled())?;
        set_create_phase("post_parent_check");
        if let Some(parent) = parent {
            stream_metadata_step(self, context, || {
                self.create_parent_condition(&selected, parent, false)
            })?;
            self.stream_context_current(context)?;
            ensure_not_cancelled(&|| cancelled())?;
            ensure_not_cancelled(&|| cancel.is_cancelled())?;
        }
        Ok(RecoveryCreateReadback { observed: readback })
    }

    fn create_parent_condition(
        &self,
        selected: &CloudSpace,
        parent: &RecoveryCreateParent<'_>,
        captured_revision: bool,
    ) -> Result<String, CloudError> {
        let root = Url::parse(&selected.dav_url)
            .map_err(|_| invalid("create parent DAV root is invalid"))?;
        if !same_origin(&self.server, &root)
            || !root.username().is_empty()
            || root.password().is_some()
            || root.query().is_some()
            || root.fragment().is_some()
        {
            return Err(invalid(
                "create parent DAV root is outside the original origin",
            ));
        }
        let url = append_logical_path(&root, parent.path)?;
        let entry = self.stat_at_dav(&url, parent.path)?;
        validate_recovery_entry(&entry, parent.path)?;
        stream_metadata(&entry.id, &entry.etag)?;
        if entry.id != parent.resource_id
            || !entry.directory
            || entry.encrypted
            || !entry.writable
            || entry.etag.len() > 4096
            || (captured_revision && entry.etag != parent.etag)
        {
            return Err(conflict("create parent identity, revision or role changed"));
        }
        // Always emit the ORIGINAL captured revision, never a refreshed rebase.
        Ok(format!("<{url}> ([{}])", parent.etag))
    }

    /// Compare an uncertain create's retained bytes with the current cloud
    /// copy, without PUT or adoption. The original parent ID is checked before
    /// and after observation; its historical revision may have changed. An
    /// unknown created ID is observed only for this conditional full GET and
    /// never becomes an original-created-ID receipt or mutation authority.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_check_created_copy_with_parent_cancellable_with_context(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        parent: &RecoveryCreateParent<'_>,
        expected_resource_id: Option<&str>,
        content_length: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<RecoveryStreamReadback, CloudError> {
        let original_cancel = self.transfer_budget.cancellation();
        let cancelled: Arc<dyn Fn() -> bool + Send + Sync> =
            Arc::new(move || cancelled() || original_cancel.is_cancelled());
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        let _guard = RangeContextGuard::enter(context);
        let path = recovery_parent_create_target_path(remote_root_path, relative_path)?;
        validate_create_parent(remote_root_path, &path, parent)?;
        if expected_resource_id
            .is_some_and(|id| id.is_empty() || id.len() > 4096 || id.chars().any(char::is_control))
        {
            return Err(invalid("created copy identity is invalid"));
        }
        let (selected, target_url) =
            stream_metadata_step(self, context, || self.transfer_url(space, &path)).map_err(
                |error| {
                    if error.kind == ErrorKind::NotFound {
                        CloudError::new(
                            ErrorKind::Forbidden,
                            "created copy location is unavailable",
                        )
                    } else {
                        error
                    }
                },
            )?;
        let check_location = || {
            ensure_not_cancelled(&|| cancelled())?;
            stream_metadata_step(self, context, || {
                self.validate_recovery_root(space, remote_root_path, expected_root_id)?;
                self.create_parent_condition(&selected, parent, false)?;
                Ok(())
            })
            .map_err(|error| {
                // A missing root/parent is never a qualified missing child.
                if error.kind == ErrorKind::NotFound {
                    CloudError::new(ErrorKind::Forbidden, "created copy location is unavailable")
                } else {
                    error
                }
            })?;
            self.stream_context_current(context)?;
            ensure_not_cancelled(&|| cancelled())
        };
        check_location()?;
        // This leaf-only request has no nested root/ancestor lookup whose
        // NotFound could be confused with target absence. The independently
        // qualified original root and parent still bracket it.
        let observed = stream_metadata_step(self, context, || self.stat_at_dav(&target_url, &path));
        check_location()?;
        let observed = observed?;
        validate_recovery_entry(&observed, &path)?;
        stream_metadata(&observed.id, &observed.etag)?;
        if observed.directory
            || observed.encrypted
            || observed.size != content_length
            || observed.id.starts_with('/')
            || Url::parse(&observed.id).is_ok()
            || expected_resource_id.is_some_and(|expected| expected != observed.id)
        {
            return Err(conflict("created copy differs from retained content"));
        }
        let result = self.recovery_read_digest_inner(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            &observed.id,
            &observed.etag,
            content_length,
            expected_sha256,
            context,
            Arc::clone(&cancelled),
            ReadbackPath::ParentCreate,
        );
        check_location()?;
        // The generic full-body helper performs nested metadata checks. Their
        // NotFound identifies no particular leaf even if the location is now
        // available, so only the direct preflight above can report Missing.
        result.map_err(|error| {
            if error.kind == ErrorKind::NotFound {
                CloudError::new(ErrorKind::Forbidden, "created copy readback is unavailable")
            } else {
                error
            }
        })
    }

    /// Verify the entire decoded HTTP entity without returning its plaintext.
    /// Requires a full 200 response, exact length, strong ETag and SHA-256, plus
    /// unchanged root/resource/revision/role before and after the body.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_read_digest_with_context(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        expected_resource_id: &str,
        expected_etag: &str,
        expected_size: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
    ) -> Result<RecoveryStreamReadback, CloudError> {
        self.recovery_read_digest_cancellable_with_context(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            expected_resource_id,
            expected_etag,
            expected_size,
            expected_sha256,
            context,
            Arc::new(|| false),
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn recovery_read_digest_cancellable_with_context(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        expected_resource_id: &str,
        expected_etag: &str,
        expected_size: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Result<RecoveryStreamReadback, CloudError> {
        self.recovery_read_digest_inner(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            expected_resource_id,
            expected_etag,
            expected_size,
            expected_sha256,
            context,
            cancelled,
            ReadbackPath::Recovery,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn recovery_read_digest_inner(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        expected_resource_id: &str,
        expected_etag: &str,
        expected_size: u64,
        expected_sha256: [u8; 32],
        context: RangeReadContext,
        cancelled: Arc<dyn Fn() -> bool + Send + Sync>,
        readback_path: ReadbackPath,
    ) -> Result<RecoveryStreamReadback, CloudError> {
        stream_metadata(expected_resource_id, expected_etag)?;
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        let _guard = RangeContextGuard::enter(context);
        let path = if matches!(
            readback_path,
            ReadbackPath::ParentCreate
                | ReadbackPath::SpaceRootCreate {
                    literal_names: true,
                    ..
                }
        ) {
            recovery_parent_create_target_path(remote_root_path, relative_path)?
        } else {
            recovery_target_path(remote_root_path, relative_path)?
        };
        let space_root_create = matches!(readback_path, ReadbackPath::SpaceRootCreate { .. });
        let observe_exact_create_target = || {
            let (selected, url, entry) = self.observe_space_root_create_target(
                space,
                &path,
                expected_root_id,
                context,
                cancelled.as_ref(),
            )?;
            validate_stream_entry(
                &entry,
                &path,
                expected_resource_id,
                expected_etag,
                expected_size,
            )?;
            Ok::<_, CloudError>((selected, url, entry))
        };
        let url = if space_root_create {
            // The completed post-PUT walk just established the exact target
            // for this conditional GET. Consume it once, never on a retry.
            // The independent full GET and fresh post-GET walk are mandatory.
            let (selected, url) = match readback_path {
                ReadbackPath::SpaceRootCreate {
                    initial: Some((selected, url, security)),
                    ..
                } => {
                    self.ensure_security_current(security)?;
                    (selected, url)
                }
                _ => {
                    let (selected, url, _) = observe_exact_create_target()?;
                    (selected, url)
                }
            };
            if !selected.writable {
                return Err(CloudError::new(
                    ErrorKind::Forbidden,
                    "OpenCloud Space is read only",
                ));
            }
            url
        } else {
            stream_metadata_step(self, context, || {
                self.validate_recovery_root(space, remote_root_path, expected_root_id)
            })?;
            stream_metadata_step(self, context, || {
                self.stream_entry(
                    space,
                    &path,
                    expected_resource_id,
                    expected_etag,
                    expected_size,
                )
            })?;
            let (selected, url) =
                stream_metadata_step(self, context, || self.transfer_url(space, &path))?;
            stream_metadata_step(self, context, || {
                self.ensure_writable_target(&selected, &url, &path)
            })?;
            url
        };
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        let (request, token) = self.request_async(Method::GET, &url)?;
        let budget = self.transfer_budget.clone();
        let cancel = budget.cancellation();
        let pause_budget = budget.clone();
        let body_cancel = cancel.clone();
        let generation = self.context_generation_fence();
        let body_generation = generation.clone();
        let body_job_cancelled = Arc::clone(&cancelled);
        let timeout = transfer_timeout_for_context(
            context,
            &budget,
            TransferDirection::Download,
            expected_size,
        )?;
        let result = async_body::run_body_operation_cancellable(
            &self.body_runtime,
            self.body_idle_timeout,
            timeout,
            || {
                cancelled()
                    || pause_budget.is_paused()
                    || cancel.is_cancelled()
                    || !generation.matches(context.token_generation)
            },
            move |progress| async move {
                let response = request
                    .header(IF_MATCH, expected_etag)
                    .timeout(timeout)
                    .send()
                    .await
                    .map_err(network)?;
                let mut response = checked_async(response, &[StatusCode::OK], &token)?;
                if response.content_length() != Some(expected_size)
                    || response
                        .headers()
                        .contains_key(reqwest::header::CONTENT_RANGE)
                    || response.headers().get(ETAG).and_then(|v| v.to_str().ok())
                        != Some(expected_etag)
                {
                    return Err(conflict("recovery readback length or revision changed"));
                }
                let mut count = 0u64;
                let mut hash = Sha256::new();
                // Await EOF even for empty bodies. No file-sized accumulation.
                while let Some(chunk) = response.chunk().await.map_err(network)? {
                    count = count
                        .checked_add(chunk.len() as u64)
                        .ok_or_else(|| invalid("recovery readback length overflow"))?;
                    if count > expected_size {
                        return Err(invalid("recovery readback body exceeded its length"));
                    }
                    let mut offset = 0;
                    while offset < chunk.len() {
                        let cancelled = || {
                            body_job_cancelled()
                                || body_cancel.is_cancelled()
                                || !body_generation.matches(context.token_generation)
                        };
                        if cancelled() {
                            return Err(invalid("recovery readback cancelled"));
                        }
                        progress.budget_wait_started();
                        let reservation = budget
                            .acquire_cancellable_async(
                                TransferDirection::Download,
                                (chunk.len() - offset).min(CHUNK),
                                cancelled,
                            )
                            .await;
                        progress.budget_wait_finished();
                        let reservation =
                            reservation.map_err(|_| invalid("recovery readback cancelled"))?;
                        let end = offset + reservation.granted();
                        hash.update(&chunk[offset..end]);
                        reservation.settle(end - offset);
                        offset = end;
                        progress.bytes_progressed();
                    }
                }
                if count != expected_size || hash.finalize().as_slice() != expected_sha256 {
                    return Err(conflict("recovery readback content did not match"));
                }
                Ok(())
            },
        );
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        ensure_not_cancelled(&|| cancel.is_cancelled())?;
        result?;
        let entry = if space_root_create {
            let (_, _, entry) = observe_exact_create_target()?;
            entry
        } else {
            stream_metadata_step(self, context, || {
                self.validate_recovery_root(space, remote_root_path, expected_root_id)
            })?;
            stream_metadata_step(self, context, || {
                self.stream_entry(
                    space,
                    &path,
                    expected_resource_id,
                    expected_etag,
                    expected_size,
                )
            })?
        };
        self.stream_context_current(context)?;
        ensure_not_cancelled(&|| cancelled())?;
        ensure_not_cancelled(&|| cancel.is_cancelled())?;
        Ok(RecoveryStreamReadback {
            entry,
            bytes: expected_size,
            sha256: expected_sha256,
        })
    }
}

fn validate_stream_entry(
    entry: &RemoteEntry,
    path: &str,
    id: &str,
    etag: &str,
    size: u64,
) -> Result<(), CloudError> {
    validate_recovery_entry(entry, path)?;
    if entry.id != id
        || entry.etag != etag
        || entry.size != size
        || !entry.writable
        || entry.directory
        || entry.encrypted
    {
        return Err(conflict(
            "recovery target identity, revision or role changed",
        ));
    }
    Ok(())
}

fn stream_metadata(id: &str, etag: &str) -> Result<(), CloudError> {
    if id.is_empty()
        || id.len() > MAX_DAV_ENTRY
        || id.chars().any(char::is_control)
        || !is_strong_etag(etag)
        || HeaderValue::from_str(etag).is_err()
    {
        return Err(invalid("recovery stream metadata is invalid"));
    }
    Ok(())
}

#[cfg(test)]
#[path = "recovery_stream_tests.rs"]
mod tests;

thread_local! {
    /// Diagnostic only: the last phase the current worker thread entered in
    /// a fresh create (fixed labels). Read by the caller after an error.
    static CREATE_PHASE: std::cell::Cell<&'static str> = const { std::cell::Cell::new("none") };
}

// Synchronous worker boundaries only. The body runs asynchronously, but
// this caller waits for its checked response before releasing the turn.
// No account, path, request or credential is retained.
#[cfg(windows)]
thread_local! {
    static CREATE_BOUNDARIES: std::cell::Cell<[Option<std::time::Instant>; 3]> =
        const { std::cell::Cell::new([None; 3]) };
}

fn set_create_phase(phase: &'static str) {
    CREATE_PHASE.with(|cell| cell.set(phase));
    #[cfg(windows)]
    CREATE_BOUNDARIES.with(|cell| {
        let mut stamps = cell.get();
        match phase {
            "pre_put_metadata" => stamps = [None; 3],
            "pre_put_ancestry" => stamps[0] = Some(std::time::Instant::now()),
            "put" => stamps[1] = Some(std::time::Instant::now()),
            "post_put_stat" => stamps[2] = Some(std::time::Instant::now()),
            _ => return,
        }
        cell.set(stamps);
    });
}

/// Consume the current worker's last fresh write metadata, PUT and readback
/// intervals. Read immediately after SDK success. Timing conveys no authority.
#[cfg(windows)]
pub fn take_fresh_create_durations() -> Option<[std::time::Duration; 3]> {
    let [Some(write), Some(put), Some(post)] = CREATE_BOUNDARIES.with(|cell| cell.take()) else {
        return None;
    };
    Some([
        put.checked_duration_since(write)?,
        post.checked_duration_since(put)?,
        post.elapsed(),
    ])
}

/// The fixed phase label of the last fresh create on THIS thread
/// (`pre_put_metadata`, `put`, `post_put_stat`, `readback`, `post_parent_check`).
pub fn last_recovery_create_phase() -> &'static str {
    CREATE_PHASE.with(std::cell::Cell::get)
}

/// HTTP status of a checked-response error, from its fixed message format.
pub fn cloud_error_http_status(error: &CloudError) -> Option<u16> {
    let rest = error.message.split("with HTTP ").nth(1)?;
    rest.get(..3)?.parse().ok()
}

/// "Not ready yet" answers to a READ of an already-created file.
fn readback_not_ready(error: &CloudError) -> bool {
    matches!(cloud_error_http_status(error), Some(423 | 425 | 429 | 503))
}

/// Post-upload metadata that is not ready yet: the readback's statuses, or an
/// incomplete/unparseable DAV answer (no HTTP error status) for the file just
/// created.
fn post_put_metadata_not_ready(error: &CloudError) -> bool {
    readback_not_ready(error)
        || (error.kind == ErrorKind::InvalidResponse && cloud_error_http_status(error).is_none())
}

/// Retries of the post-upload metadata read, for diagnostics only.
static POST_PUT_STAT_RETRIES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Post-upload metadata retries so far in this process (diagnostic only).
pub fn post_put_stat_retries() -> u64 {
    POST_PUT_STAT_RETRIES.load(Ordering::Relaxed)
}
