//! OpenCloud Graph and WebDAV client used by the desktop engine.
//!
//! The client is deliberately blocking: callers must run it on engine workers.
//! It never follows redirects, and keeps authorization values out of Debug output.

mod async_body;
mod blocking_reader;
#[cfg(test)]
mod dav_text_tests;
#[cfg(test)]
mod dav_upload_regressions;
#[cfg(test)]
mod mkdir_cancellation_tests;
#[cfg(test)]
mod operation_cancellation_tests;
mod provider_credentials;
mod recovery_stream;
use provider_credentials::ProviderCredentialBinding;
#[cfg(windows)]
pub use recovery_stream::take_fresh_create_durations;
pub use recovery_stream::{
    FreshCreateChecks, RecoveryCreateParent, RecoveryCreateReadback, RecoveryStreamReadback,
    cloud_error_http_status, last_recovery_create_phase, post_put_stat_retries,
};
pub mod avatar;
pub mod guest_permissions;
pub mod sharing_inventory;
pub mod transfer_budget;
pub mod vault;
pub mod vault_backend;
pub mod vault_cache;
pub mod vault_create;

mod conditional_delete;
pub use conditional_delete::{ConditionalDeleteRequest, ConditionalDeleteResponse};

mod conditional_directory_rename;
mod conditional_move;
pub use conditional_move::{ConditionalMoveRequest, ConditionalMoveResponse};
mod conditional_rename;
pub use conditional_rename::{ConditionalRenameRequest, ConditionalRenameResponse};
mod ordinary_presence;
pub use ordinary_presence::{OrdinaryPresenceRequest, OrdinaryTargetPresence};

#[cfg(test)]
mod conditional_rename_tests;
#[cfg(test)]
mod ordinary_presence_tests;

use std::{
    cell::Cell,
    collections::HashMap,
    fs::File,
    io::{self, Read, Write},
    marker::PhantomData,
    path::Path,
    rc::Rc,
    sync::{
        Arc, Condvar, Mutex, MutexGuard,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    thread::{self, ThreadId},
    time::{Duration, Instant},
};

use base64::{Engine as _, engine::general_purpose::STANDARD};
use futures_util::StreamExt;
use percent_encoding::percent_decode_str;
use quick_xml::{NsReader, events::Event, name::ResolveResult};
use raiun_core::backend::{
    CloudBackend, CloudError, CloudSpace, ErrorKind, OperationCancellation, OrdinaryCreateMetadata,
    OrdinaryDirectorySnapshot, OrdinaryStatSnapshot, RemoteEntry, WriteCondition,
};
use reqwest::{
    Method, Proxy, StatusCode,
    blocking::{Client, Response},
    header::{
        ACCEPT_RANGES, AUTHORIZATION, CONTENT_LENGTH, CONTENT_RANGE, CONTENT_TYPE, ETAG,
        HeaderValue, IF_MATCH, IF_NONE_MATCH, RANGE,
    },
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tempfile::NamedTempFile;
use transfer_budget::{TransferBudget, TransferDirection};
use url::Url;
use zeroize::{Zeroize, Zeroizing};

const MAX_GRAPH_BODY: usize = 8 * 1024 * 1024;
const MAX_DAV_RESPONSE: u64 = 32 * 1024 * 1024;
type EntryCheck<'a> = dyn Fn(&RemoteEntry) -> Result<(), CloudError> + 'a;
type RootObserver<'a> = dyn Fn(&CloudSpace, &RemoteEntry) -> Result<(), CloudError> + 'a;
const MAX_DAV_ENTRY: usize = 256 * 1024;
const MAX_ERROR_BODY: usize = 16 * 1024;
const MAX_RANGE_READ: usize = 64 * 1024;
/// Maximum atomic byte range staged by one Windows Cloud Files callback.
pub const MAX_CALLBACK_RANGE_BYTES: usize = 16 * 1024 * 1024;
/// Maximum body staged by the Cloud Files edit-recovery conditional uploader.
pub const MAX_RECOVERY_UPLOAD_BYTES: usize = 16 * 1024 * 1024;
const MAX_ENTRIES: usize = 100_000;
const NAMESPACE_PROBE_TIMEOUT: Duration = Duration::from_secs(3);
const NAMESPACE_PROBE_CONNECT_TIMEOUT: Duration = Duration::from_secs(1);
const MAX_PAGES: usize = 1_000;
const MAX_VAULT_GUARD_DEPTH: usize = 64;
const VAULT_CONTENT_TYPE: &str = "application/vnd.opencloud.vault";
#[cfg(test)]
const TRANSFER_TIMEOUT_BASE_SECS: u64 = 120;
#[cfg(test)]
const TRANSFER_MIN_BYTES_PER_SECOND: u64 = 256 * 1024;
const TRANSFER_TIMEOUT_MAX_SECS: u64 = 24 * 60 * 60;

#[cfg(all(feature = "synthetic-test-ca", not(debug_assertions)))]
compile_error!("synthetic-test-ca is restricted to debug test builds");

/// Immutable account transport routing policy. `System` preserves reqwest's
/// existing proxy discovery behavior; `Direct` explicitly disables proxies.
#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "mode", rename_all = "snake_case", deny_unknown_fields)]
pub enum ProxyConfig {
    #[default]
    System,
    Direct,
    Explicit {
        url: String,
    },
}

impl ProxyConfig {
    /// Validate without returning or echoing the configured URL on failure.
    pub fn validate(&self) -> Result<(), CloudError> {
        if let Self::Explicit { url } = self {
            if url.is_empty()
                || url.len() > 2_048
                || url.trim() != url
                || url.chars().any(char::is_control)
                || url.chars().any(char::is_whitespace)
            {
                return Err(invalid("proxy URL is malformed"));
            }
            let parsed = Url::parse(url).map_err(|_| invalid("proxy URL is malformed"))?;
            let scheme = parsed.scheme();
            if !matches!(scheme, "http" | "https")
                || parsed.host_str().is_none_or(str::is_empty)
                || !parsed.username().is_empty()
                || parsed.password().is_some()
                || parsed.query().is_some()
                || parsed.fragment().is_some()
                || !matches!(parsed.path(), "" | "/")
                || authority_contains_userinfo(url)
            {
                return Err(invalid(
                    "proxy must be an HTTP(S) origin without credentials or URL components",
                ));
            }
        }
        Ok(())
    }

    /// Apply this route to a reqwest builder. Shared by authentication and
    /// cloud clients so discovery/token/Graph/DAV cannot silently diverge.
    pub fn apply_to_client_builder(
        &self,
        builder: reqwest::blocking::ClientBuilder,
    ) -> Result<reqwest::blocking::ClientBuilder, CloudError> {
        apply_proxy(builder, self)
    }

    fn apply_to_async_client_builder(
        &self,
        builder: reqwest::ClientBuilder,
    ) -> Result<reqwest::ClientBuilder, CloudError> {
        apply_proxy_async(builder, self)
    }
}

fn authority_contains_userinfo(value: &str) -> bool {
    let Some((_, after_scheme)) = value.split_once("://") else {
        return true;
    };
    let authority = after_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or_default();
    authority.contains('@')
}

/// Exact ordinary DAV identity and offset for a bounded range read.
#[derive(Clone, Copy)]
pub struct RemoteRangeRequest<'a> {
    pub space: &'a str,
    /// DAV resource ID of the Space root captured by the trusted provider.
    pub expected_root_id: &'a str,
    pub path: &'a str,
    pub expected_id: &'a str,
    pub expected_etag: &'a str,
    pub expected_size: u64,
    pub offset: u64,
}

/// One fixed deadline and bearer-token generation for a provider range read.
/// Created by the trusted adapter and never derived from callback data.
#[derive(Clone, Copy, Debug)]
pub struct RangeReadContext {
    pub deadline: Instant,
    pub token_generation: u64,
}

/// Outcome of one MKCOL send. A successful response is kept separate from
/// later path observations; it contains no server-created resource identity.
#[derive(Debug)]
pub enum DirectoryCreateResponse {
    Created,
    Rejected(CloudError),
    Uncertain(CloudError),
}

/// A token-generation lease held across a short local publish operation.
/// The credential itself is never exposed through this type.
pub struct TokenGenerationLease<'a> {
    _token: MutexGuard<'a, String>,
}

thread_local! {
    // Range reads are fully synchronous and all helper requests remain on the
    // calling worker thread. Thread-local scope lets the existing metadata
    // helpers share one absolute budget without storing request state on a
    // client that may be used concurrently by unrelated operations.
    static ACTIVE_RANGE_CONTEXT: Cell<Option<RangeReadContext>> = const { Cell::new(None) };
}

struct RangeContextGuard(Option<RangeReadContext>);

/// A benign refresh closes admission before waiting for bounded operations.
/// This is deliberately separate from the token mutex used by every request.
#[derive(Default)]
struct BoundedOperationAdmission {
    state: Mutex<BoundedOperationAdmissionState>,
    changed: Condvar,
}

#[derive(Default)]
struct BoundedOperationAdmissionState {
    active: HashMap<ThreadId, usize>,
    refreshing: bool,
}

struct BoundedOperationPermit {
    admission: Arc<BoundedOperationAdmission>,
    owner: ThreadId,
    _same_thread: PhantomData<Rc<()>>,
}

/// Keeps new bounded metadata/mutation operations out during same-account
/// token refresh. It grants no authentication or remote mutation authority.
pub struct BearerRefreshAdmission {
    admission: Arc<BoundedOperationAdmission>,
    token_generation: u64,
    security_generation: u64,
    used: bool,
    _same_thread: PhantomData<Rc<()>>,
}

struct BoundedOperationContext {
    context: RangeReadContext,
    // Restore the outer thread-local context before reopening admission.
    _context: RangeContextGuard,
    _permit: BoundedOperationPermit,
}

impl BoundedOperationAdmission {
    fn wait<'a>(
        &self,
        state: MutexGuard<'a, BoundedOperationAdmissionState>,
        deadline: Instant,
    ) -> Result<MutexGuard<'a, BoundedOperationAdmissionState>, CloudError> {
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .filter(|remaining| !remaining.is_zero())
            .ok_or_else(|| {
                CloudError::new(
                    ErrorKind::Offline,
                    "authentication admission deadline elapsed",
                )
            })?;
        self.changed
            .wait_timeout(state, remaining)
            .map(|(state, _)| state)
            .map_err(|_| invalid("authentication admission state unavailable"))
    }

    fn enter(self: &Arc<Self>, deadline: Instant) -> Result<BoundedOperationPermit, CloudError> {
        let owner = thread::current().id();
        let mut state = self
            .state
            .lock()
            .map_err(|_| invalid("authentication admission state unavailable"))?;
        // Already-admitted synchronous helpers may nest while a refresh is
        // waiting. Blocking them behind that refresh would deadlock the drain.
        while state.refreshing && !state.active.contains_key(&owner) {
            state = self.wait(state, deadline)?;
        }
        if Instant::now() >= deadline {
            return Err(CloudError::new(
                ErrorKind::Offline,
                "authentication admission deadline elapsed",
            ));
        }
        let depth = state.active.entry(owner).or_default();
        *depth = depth
            .checked_add(1)
            .ok_or_else(|| invalid("authentication admission nesting exhausted"))?;
        Ok(BoundedOperationPermit {
            admission: Arc::clone(self),
            owner,
            _same_thread: PhantomData,
        })
    }

    fn refresh(
        self: &Arc<Self>,
        deadline: Instant,
        token_generation: u64,
        security_generation: u64,
    ) -> Result<BearerRefreshAdmission, CloudError> {
        let owner = thread::current().id();
        let mut state = self
            .state
            .lock()
            .map_err(|_| invalid("authentication admission state unavailable"))?;
        if state.active.contains_key(&owner) {
            return Err(invalid(
                "cannot refresh authentication inside a bounded operation",
            ));
        }
        while state.refreshing {
            state = self.wait(state, deadline)?;
        }
        if Instant::now() >= deadline {
            return Err(CloudError::new(
                ErrorKind::Offline,
                "authentication admission deadline elapsed",
            ));
        }
        state.refreshing = true;
        let admission = BearerRefreshAdmission {
            admission: Arc::clone(self),
            token_generation,
            security_generation,
            used: false,
            _same_thread: PhantomData,
        };
        while !state.active.is_empty() {
            // Release the state lock before dropping the admission on errors.
            state = match self.wait(state, deadline) {
                Ok(state) => state,
                Err(error) => {
                    drop(admission);
                    return Err(error);
                }
            };
        }
        drop(state);
        Ok(admission)
    }
}

impl Drop for BoundedOperationPermit {
    fn drop(&mut self) {
        if let Ok(mut state) = self.admission.state.lock() {
            if let Some(depth) = state.active.get_mut(&self.owner) {
                if *depth > 1 {
                    *depth -= 1;
                } else {
                    state.active.remove(&self.owner);
                }
            }
            self.admission.changed.notify_all();
        }
    }
}

impl Drop for BearerRefreshAdmission {
    fn drop(&mut self) {
        if let Ok(mut state) = self.admission.state.lock() {
            state.refreshing = false;
            self.admission.changed.notify_all();
        }
    }
}

impl RangeContextGuard {
    fn enter(context: RangeReadContext) -> Self {
        let previous = ACTIVE_RANGE_CONTEXT.with(|slot| slot.replace(Some(context)));
        Self(previous)
    }
}

impl Drop for RangeContextGuard {
    fn drop(&mut self) {
        ACTIVE_RANGE_CONTEXT.with(|slot| slot.set(self.0));
    }
}

impl RangeReadContext {
    fn remaining(self) -> Result<Duration, CloudError> {
        self.deadline
            .checked_duration_since(Instant::now())
            .filter(|remaining| !remaining.is_zero())
            .ok_or_else(|| CloudError::new(ErrorKind::Offline, "range request deadline elapsed"))
    }
}

// Metadata/control requests keep the 120-second client timeout. Content bodies
// use an async client with a separate inactivity watchdog; only time explicitly
// spent waiting for the local rate bucket pauses that idle clock. The total
// deadline remains active during pacing (and is strict for RangeReadContext),
// while cancellation drops the request future rather than leaving a worker
// blocked behind a synchronous body read. A configured cap uses a 24-hour hard
// ceiling because the account-wide rate may change or contend after request
// start; the 30-second body-idle bound independently catches stalled peers.
// Failed downloads discard staged output, and conditional uploads keep their
// existing exact-scope recovery behavior.
#[cfg(test)]
fn transfer_timeout(bytes: u64) -> Duration {
    let transfer_seconds =
        bytes.saturating_add(TRANSFER_MIN_BYTES_PER_SECOND - 1) / TRANSFER_MIN_BYTES_PER_SECOND;
    Duration::from_secs(
        TRANSFER_TIMEOUT_BASE_SECS
            .saturating_add(transfer_seconds)
            .min(TRANSFER_TIMEOUT_MAX_SECS),
    )
}

fn transfer_timeout_with_budget(
    _budget: &TransferBudget,
    _direction: TransferDirection,
    _bytes: u64,
) -> Duration {
    // The shared controller can change from unlimited to finite while a body
    // is active. Snapshotting an unlimited transfer's size estimate would
    // create an early deadline after such a change. Keep one hard ceiling for
    // every mutable-budget request; the independent inactivity watchdog
    // still bounds stalled peers, and callback contexts apply their stricter
    // absolute deadline below.
    Duration::from_secs(TRANSFER_TIMEOUT_MAX_SECS)
}

fn transfer_timeout_for_context(
    context: RangeReadContext,
    budget: &TransferBudget,
    direction: TransferDirection,
    bytes: u64,
) -> Result<Duration, CloudError> {
    Ok(async_body::bounded_total_timeout(
        transfer_timeout_with_budget(budget, direction, bytes),
        Some(context.remaining()?),
    ))
}

/// Check captured server-origin text against the existing transport policy.
/// This performs no I/O and creates no client, session or credential authority.
/// Callers still enforce their canonical origin-only serialization shape.
pub fn validate_captured_server_origin(origin: &str) -> Result<(), CloudError> {
    if origin.len() > 2_048
        || origin.trim() != origin
        || origin.chars().any(char::is_control)
        || authority_contains_userinfo(origin)
    {
        return Err(invalid("captured server origin is malformed"));
    }
    let url = Url::parse(origin).map_err(|_| invalid("captured server origin is invalid"))?;
    validate_server(&url)
}

/// Authentication method is immutable for a client and all of its clones.
#[derive(Clone)]
enum Authentication {
    Offline,
    Bearer,
    AppToken { username: String },
}

/// Validate an app-token origin using the same TLS policy as cloud traffic.
pub fn validate_app_token_server(server: &str) -> Result<(), CloudError> {
    validate_captured_server_origin(server)
}

/// Validate Basic app credentials without reflecting either value in errors.
pub fn validate_app_token_credentials(username: &str, token: &str) -> Result<(), CloudError> {
    if username.trim().is_empty()
        || username.len() > 512
        || username.trim() != username
        || username.contains(':')
        || username.chars().any(char::is_control)
        || token.trim().is_empty()
        || token.len() > 65_536
        || token.chars().any(char::is_control)
    {
        return Err(invalid("app-token username or token is empty or malformed"));
    }
    Ok(())
}

#[derive(Clone)]
pub struct OpenCloudClient {
    server: Url,
    http: Client,
    conditional_http: Client,
    async_http: reqwest::Client,
    // Keep the shared executor alive until this clone's HTTP pool is dropped.
    body_runtime: Arc<async_body::BodyRuntime>,
    body_idle_timeout: Duration,
    token: Arc<Mutex<String>>,
    authentication: Authentication,
    token_generation: Arc<AtomicU64>,
    credentials_revoked: Arc<AtomicBool>,
    provider_credentials: Option<Arc<ProviderCredentialBinding>>,
    // Routine bearer rotation changes token leases, not an already-admitted
    // ordinary transfer's account/security ownership.
    security_generation: Arc<AtomicU64>,
    bounded_operation_admission: Arc<BoundedOperationAdmission>,
    initiator_id: String,
    transfer_budget: TransferBudget,
}

impl std::fmt::Debug for OpenCloudClient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OpenCloudClient")
            .field("server", &self.server)
            .field("token", &"[REDACTED]")
            .finish_non_exhaustive()
    }
}

impl OpenCloudClient {
    /// A separate account-authenticated client for explicitly requested guest
    /// sharing. Transport retries are disabled so invitations are never resent.
    pub fn new_for_guest_sharing(
        server: &str,
        bearer_token: String,
        proxy: &ProxyConfig,
    ) -> Result<Self, CloudError> {
        let mut client = Self::new_with_proxy(server, bearer_token, proxy)?;
        client.http = proxy
            .apply_to_client_builder(
                Client::builder()
                    .redirect(reqwest::redirect::Policy::none())
                    .retry(reqwest::retry::never())
                    .connect_timeout(Duration::from_secs(5))
                    .timeout(Duration::from_secs(15)),
            )?
            .build()
            .map_err(|_| invalid("guest sharing transport is unavailable"))?;
        Ok(client)
    }

    /// Bound synchronous guest sharing, including DAV identity resolution,
    /// to one token generation and an absolute deadline.
    pub fn with_guest_sharing_deadline<T>(&self, operation: impl FnOnce() -> T) -> T {
        let _context = RangeContextGuard::enter(RangeReadContext {
            deadline: Instant::now() + Duration::from_secs(45),
            token_generation: self.provider_context_generation(),
        });
        operation()
    }

    /// Bound synchronous encrypted-root inspection and directory metadata to
    /// one token generation and at most twenty seconds. Nested callers retain
    /// the outer generation and any shorter deadline. Not for payload transfers.
    pub fn with_vault_metadata_deadline<T>(
        &self,
        operation: impl FnOnce() -> Result<T, CloudError>,
    ) -> Result<T, CloudError> {
        let deadline = Instant::now() + Duration::from_secs(20);
        let context = ACTIVE_RANGE_CONTEXT.with(Cell::get).map_or_else(
            || RangeReadContext {
                deadline,
                token_generation: self.provider_context_generation(),
            },
            |outer| RangeReadContext {
                deadline: outer.deadline.min(deadline),
                token_generation: outer.token_generation,
            },
        );
        let _guard = RangeContextGuard::enter(context);
        self.ensure_context_current(context)?;
        let result = operation()?;
        self.ensure_context_current(context)?;
        Ok(result)
    }

    fn validate_identity_addressed_root(
        &self,
        selected: &CloudSpace,
        expected_root: &str,
    ) -> Result<Url, CloudError> {
        let url = Url::parse(&selected.dav_url).map_err(|_| invalid("space DAV URL is invalid"))?;
        let mut segments = url
            .path_segments()
            .ok_or_else(|| invalid("space DAV URL has no path"))?
            .collect::<Vec<_>>();
        if segments.last() == Some(&"") {
            segments.pop();
        }
        let canonical = segments.len() >= 3
            && segments[segments.len() - 3] == "dav"
            && segments[segments.len() - 2] == "spaces"
            && decode_safe_segment(segments[segments.len() - 1])? == selected.id;
        // OpenCloud's /dav/spaces/{spaceID}/ endpoint selects a unique Space,
        // bypassing mutable user aliases. Keep the full fileid as a separate
        // pre/post identity proof; it is not a documented endpoint selector.
        if !canonical
            || !same_origin(&self.server, &url)
            || url.query().is_some()
            || url.fragment().is_some()
            || expected_root.split_once('!').map(|(space, _)| space) != Some(selected.id.as_str())
        {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "Space has no identity-addressed DAV root; local bytes were preserved",
            ));
        }
        append_logical_path(&url, "/")
    }

    /// Create a client for an HTTPS OpenCloud server. Plain HTTP is accepted
    /// only for literal IPv4 or IPv6 loopback addresses used by local fixtures.
    pub fn new(server: &str, bearer_token: String) -> Result<Self, CloudError> {
        Self::new_with_proxy(server, bearer_token, &ProxyConfig::System)
    }

    /// Credential-free, immutable cache-only capability. No request builder
    /// can be created, including async/conditional paths, and token replacement
    /// refuses this mode. Online reconnect must construct a fresh client.
    pub fn new_offline(server: &str) -> Result<Self, CloudError> {
        Self::new_with_timeouts(
            server,
            String::new(),
            Duration::from_secs(15),
            Duration::from_secs(120),
            &ProxyConfig::Direct,
            TransferBudget::new(),
            Authentication::Offline,
        )
    }
    pub fn is_offline(&self) -> bool {
        matches!(self.authentication, Authentication::Offline)
    }

    /// Create a client using the caller's immutable account proxy policy.
    pub fn new_with_proxy(
        server: &str,
        bearer_token: String,
        proxy: &ProxyConfig,
    ) -> Result<Self, CloudError> {
        Self::new_with_proxy_and_transfer_budget(server, bearer_token, proxy, TransferBudget::new())
    }

    /// Use OpenCloud auth-app's Basic username:app-token authentication.
    /// The credential is scoped to the configured origin; redirects stay disabled.
    pub fn new_with_app_token(
        server: &str,
        username: &str,
        app_token: String,
        proxy: &ProxyConfig,
    ) -> Result<Self, CloudError> {
        validate_app_token_server(server)?;
        validate_app_token_credentials(username, &app_token)?;
        let mut client = Self::new_with_proxy(server, app_token, proxy)?;
        client.authentication = Authentication::AppToken {
            username: username.to_owned(),
        };
        Ok(client)
    }

    /// Construct an authenticated account client with a caller-owned shared
    /// content-transfer budget. Pass the same budget to every rebuilt client
    /// for this account; clients cloned from it already share the budget.
    pub fn new_with_proxy_and_transfer_budget(
        server: &str,
        bearer_token: String,
        proxy: &ProxyConfig,
        transfer_budget: TransferBudget,
    ) -> Result<Self, CloudError> {
        Self::new_with_timeouts(
            server,
            bearer_token,
            Duration::from_secs(15),
            Duration::from_secs(120),
            proxy,
            transfer_budget,
            Authentication::Bearer,
        )
    }

    /// Create a client for one bounded startup namespace probe. This is
    /// intentionally separate from normal cloud operations, which keep their
    /// transfer-appropriate timeout. A server that accepts TCP but stalls
    /// must not leave a saved offline account indefinitely in `restoring`.
    pub fn new_for_namespace_probe(server: &str, bearer_token: String) -> Result<Self, CloudError> {
        Self::new_for_namespace_probe_with_proxy(server, bearer_token, &ProxyConfig::System)
    }

    /// Create a short-deadline probe client using the same proxy policy as
    /// ordinary account traffic.
    pub fn new_for_namespace_probe_with_proxy(
        server: &str,
        bearer_token: String,
        proxy: &ProxyConfig,
    ) -> Result<Self, CloudError> {
        Self::new_with_timeouts(
            server,
            bearer_token,
            NAMESPACE_PROBE_CONNECT_TIMEOUT,
            NAMESPACE_PROBE_TIMEOUT,
            proxy,
            TransferBudget::new(),
            Authentication::Bearer,
        )
    }

    /// Apply the short namespace-probe deadline to one synchronous operation
    /// using this client's existing backend and token generation. This keeps
    /// recovery probes bounded without replacing the long-timeout client used
    /// for ordinary listing and file transfers. Every Graph page shares the
    /// same absolute deadline, and the request fails if authentication rotates
    /// while the probe is in flight.
    pub fn with_bounded_namespace_probe<T>(
        &self,
        probe: impl FnOnce() -> Result<T, CloudError>,
    ) -> Result<T, CloudError> {
        let deadline = Instant::now()
            .checked_add(NAMESPACE_PROBE_TIMEOUT)
            .ok_or_else(|| invalid("namespace probe deadline is invalid"))?;
        let context = RangeReadContext {
            deadline,
            token_generation: self.provider_context_generation(),
        };
        let _guard = RangeContextGuard::enter(context);
        let result = probe()?;
        if !self.provider_generation_is_current(context.token_generation) {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        Ok(result)
    }

    fn new_with_timeouts(
        server: &str,
        bearer_token: String,
        connect_timeout: Duration,
        request_timeout: Duration,
        proxy: &ProxyConfig,
        transfer_budget: TransferBudget,
        authentication: Authentication,
    ) -> Result<Self, CloudError> {
        let server = Url::parse(server).map_err(|_| invalid("server URL is invalid"))?;
        validate_server(&server)?;
        if (!matches!(authentication, Authentication::Offline) && bearer_token.trim().is_empty())
            || bearer_token.chars().any(char::is_control)
            || (matches!(authentication, Authentication::Offline) && !bearer_token.is_empty())
        {
            return Err(invalid("bearer token is empty or malformed"));
        }
        let builder = apply_proxy(Client::builder(), proxy)?
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(connect_timeout)
            .timeout(request_timeout);
        #[cfg(feature = "synthetic-test-ca")]
        let builder = add_synthetic_test_ca(builder, &server)?;
        #[cfg(not(feature = "synthetic-test-ca"))]
        let _ = &server;
        let http = builder.build().map_err(|_| {
            CloudError::new(ErrorKind::Offline, "could not initialize HTTPS client")
        })?;
        let conditional_builder = apply_proxy(Client::builder(), proxy)?
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(connect_timeout)
            .timeout(request_timeout)
            .retry(reqwest::retry::never());
        #[cfg(feature = "synthetic-test-ca")]
        let conditional_builder = add_synthetic_test_ca(conditional_builder, &server)?;
        #[cfg(not(feature = "synthetic-test-ca"))]
        let _ = &server;
        let conditional_http = conditional_builder.build().map_err(|_| {
            CloudError::new(
                ErrorKind::Offline,
                "could not initialize conditional request client",
            )
        })?;
        let async_builder = proxy
            .apply_to_async_client_builder(reqwest::Client::builder())?
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .connect_timeout(connect_timeout)
            .read_timeout(async_body::BODY_IDLE_TIMEOUT)
            .timeout(request_timeout);
        #[cfg(feature = "synthetic-test-ca")]
        let async_builder = add_synthetic_test_ca_async(async_builder, &server)?;
        #[cfg(not(feature = "synthetic-test-ca"))]
        let _ = &server;
        let async_http = async_builder.build().map_err(|_| {
            CloudError::new(ErrorKind::Offline, "could not initialize HTTPS body client")
        })?;
        let body_runtime = async_body::BodyRuntime::new()?;
        Ok(Self {
            server: normalized_server(server),
            http,
            conditional_http,
            async_http,
            body_runtime,
            body_idle_timeout: async_body::BODY_IDLE_TIMEOUT,
            token: Arc::new(Mutex::new(bearer_token)),
            authentication,
            token_generation: Arc::new(AtomicU64::new(1)),
            credentials_revoked: Arc::new(AtomicBool::new(false)),
            provider_credentials: None,
            security_generation: Arc::new(AtomicU64::new(1)),
            bounded_operation_admission: Arc::new(BoundedOperationAdmission::default()),
            initiator_id: format!("raiun-{}", std::process::id()),
            transfer_budget,
        })
    }

    /// Clone the account's shared transfer controller for configuration and
    /// pause/cancel coordination. Ordinary clones use this same controller.
    pub fn transfer_budget(&self) -> TransferBudget {
        self.transfer_budget.clone()
    }

    pub(crate) fn body_idle_timeout(&self) -> Duration {
        self.body_idle_timeout
    }

    #[cfg(test)]
    fn with_body_idle_timeout_for_test(mut self, timeout: Duration) -> Self {
        self.body_idle_timeout = timeout;
        self
    }

    /// Rebind a freshly authenticated client to its account's retained
    /// controller before publishing it to engine, mount, and vault services.
    pub fn with_transfer_budget(mut self, transfer_budget: TransferBudget) -> Self {
        self.transfer_budget = transfer_budget;
        self
    }

    /// Immediately replace authentication and invalidate existing leases and
    /// transfers. Routine same-account refresh must use the admitted setter.
    pub fn set_bearer_token(&self, bearer_token: String) -> Result<(), CloudError> {
        self.replace_bearer_token(bearer_token, None)
    }

    /// Apply one benign same-account refresh while its exact admission remains
    /// closed. The caller must also retain its account/runtime ownership check.
    /// An immediate invalidation during the drain or token HTTP rejects this
    /// stale refresh, and the guard cannot authorize a second update.
    pub fn set_refreshed_bearer_token(
        &self,
        bearer_token: String,
        admission: &mut BearerRefreshAdmission,
    ) -> Result<(), CloudError> {
        if admission.used {
            return Err(invalid("authentication refresh admission was already used"));
        }
        admission.used = true;
        if !Arc::ptr_eq(&admission.admission, &self.bounded_operation_admission) {
            return Err(invalid(
                "authentication refresh admission belongs to another client",
            ));
        }
        self.replace_bearer_token(bearer_token, Some(admission))
    }

    fn replace_bearer_token(
        &self,
        bearer_token: String,
        admission: Option<&BearerRefreshAdmission>,
    ) -> Result<(), CloudError> {
        if !matches!(self.authentication, Authentication::Bearer) {
            return Err(invalid(
                "an app-token client cannot accept OAuth token updates",
            ));
        }
        if bearer_token.trim().is_empty() || bearer_token.chars().any(char::is_control) {
            return Err(invalid("bearer token is empty or malformed"));
        }
        let mut token = self
            .token
            .lock()
            .map_err(|_| invalid("authentication state unavailable"))?;
        if self.credentials_revoked.load(Ordering::Acquire) {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "credentials were invalidated",
            ));
        }
        let current = self.token_generation.load(Ordering::Acquire);
        let security = self.security_generation.load(Ordering::Acquire);
        if admission.is_some_and(|admission| {
            admission.token_generation != current || admission.security_generation != security
        }) {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authentication changed during token refresh",
            ));
        }
        let next = current
            .checked_add(1)
            .ok_or_else(|| invalid("authentication generation exhausted"))?;
        let next_security = if admission.is_some() {
            security
        } else {
            security
                .checked_add(1)
                .ok_or_else(|| invalid("authentication security generation exhausted"))?
        };
        *token = bearer_token;
        self.security_generation
            .store(next_security, Ordering::Release);
        self.token_generation.store(next, Ordering::Release);
        Ok(())
    }

    /// Drain only the short ordinary metadata/mutation contexts before a
    /// benign same-account refresh. Callers must not hold application locks
    /// needed by those operations while waiting. Immediate security/account
    /// invalidation continues to use `set_bearer_token` without this admission.
    pub fn begin_bearer_refresh(&self) -> Result<BearerRefreshAdmission, CloudError> {
        // Capture before waiting, under the same mutex used by both setters.
        // Never let a concurrent invalidation become this refresh's new base.
        let (token_generation, security_generation) = {
            let _token = self
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            (
                self.token_generation(),
                self.security_generation.load(Ordering::Acquire),
            )
        };
        self.bounded_operation_admission.refresh(
            Instant::now() + Duration::from_secs(30),
            token_generation,
            security_generation,
        )
    }

    /// Compare retained authentication ownership without exposing credentials.
    pub fn shares_authentication_with(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.token, &other.token)
            && Arc::ptr_eq(&self.token_generation, &other.token_generation)
            && Arc::ptr_eq(&self.security_generation, &other.security_generation)
            && Arc::ptr_eq(&self.credentials_revoked, &other.credentials_revoked)
            && Arc::ptr_eq(
                &self.bounded_operation_admission,
                &other.bounded_operation_admission,
            )
    }

    /// Current in-memory bearer generation, captured when a provider lease is
    /// created. Replacing the token invalidates every prior lease.
    pub fn token_generation(&self) -> u64 {
        self.token_generation.load(Ordering::Acquire)
    }

    /// Canonical configured server URL without credentials, query, or fragment.
    /// This is for trusted account-identity derivation; callback data must not
    /// choose or alter the server.
    pub fn configured_server_url(&self) -> String {
        self.server.as_str().trim_end_matches('/').to_owned()
    }

    /// Run a short local publication step only while the captured token
    /// generation remains current. The token lock makes this check and the
    /// caller's output copy atomic with respect to `set_bearer_token`.
    pub fn with_token_generation<T>(
        &self,
        expected: u64,
        publish: impl FnOnce() -> T,
    ) -> Result<T, CloudError> {
        let _token = self
            .token
            .lock()
            .map_err(|_| invalid("authentication state unavailable"))?;
        if self.credentials_revoked.load(Ordering::Acquire)
            || self.token_generation.load(Ordering::Acquire) != expected
        {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        Ok(publish())
    }

    /// Run a local completion step while both account clients retain the
    /// captured bearer generations. Token refresh/logout through
    /// `set_bearer_token` blocks until the closure returns. The locks are
    /// acquired in stable pointer order; clones sharing one token lock are
    /// handled without attempting to lock that mutex twice.
    pub(crate) fn with_token_generations<T>(
        &self,
        other: &Self,
        self_expected: u64,
        other_expected: u64,
        publish: impl FnOnce() -> T,
    ) -> Result<T, CloudError> {
        let generation_matches = |client: &Self, expected| {
            !client.credentials_revoked.load(Ordering::Acquire)
                && client.token_generation.load(Ordering::Acquire) == expected
        };
        if Arc::ptr_eq(&self.token, &other.token) {
            let _token = self
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            if self_expected != other_expected
                || !generation_matches(self, self_expected)
                || !generation_matches(other, other_expected)
            {
                return Err(CloudError::new(
                    ErrorKind::Unauthorized,
                    "authenticated provider generation changed",
                ));
            }
            return Ok(publish());
        }

        let self_first = (Arc::as_ptr(&self.token) as usize) < (Arc::as_ptr(&other.token) as usize);
        let (_first, _second) = if self_first {
            let first = self
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            let second = other
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            (first, second)
        } else {
            let first = other
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            let second = self
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            (first, second)
        };
        if !generation_matches(self, self_expected) || !generation_matches(other, other_expected) {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        Ok(publish())
    }

    /// Scoped counterpart used only by verified native credential owners.
    /// Retains both original proof generations and the stable lock order.
    pub(crate) fn with_provider_generations<T>(
        &self,
        other: &Self,
        self_expected: u64,
        other_expected: u64,
        publish: impl FnOnce() -> T,
    ) -> Result<T, CloudError> {
        if self.provider_credentials.is_none() && other.provider_credentials.is_none() {
            return self.with_token_generations(other, self_expected, other_expected, publish);
        }
        let generation_matches =
            |client: &Self, expected| client.provider_generation_is_current(expected);
        if Arc::ptr_eq(&self.token, &other.token) {
            let _token = self
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            if !generation_matches(self, self_expected)
                || !generation_matches(other, other_expected)
            {
                return Err(CloudError::new(
                    ErrorKind::Unauthorized,
                    "authenticated provider generation changed",
                ));
            }
            return Ok(publish());
        }

        let self_first = (Arc::as_ptr(&self.token) as usize) < (Arc::as_ptr(&other.token) as usize);
        let (_first, _second) = if self_first {
            let first = self
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            let second = other
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            (first, second)
        } else {
            let first = other
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            let second = self
                .token
                .lock()
                .map_err(|_| invalid("authentication state unavailable"))?;
            (first, second)
        };
        if !generation_matches(self, self_expected) || !generation_matches(other, other_expected) {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        Ok(publish())
    }

    /// Non-blocking counterpart for callback publication, whose absolute
    /// request deadline must include waiting for the short auth-state lock.
    pub fn try_lock_token_generation(
        &self,
        expected: u64,
    ) -> Result<Option<TokenGenerationLease<'_>>, CloudError> {
        let token = match self.token.try_lock() {
            Ok(token) => token,
            Err(std::sync::TryLockError::WouldBlock) => return Ok(None),
            Err(std::sync::TryLockError::Poisoned(_)) => {
                return Err(invalid("authentication state unavailable"));
            }
        };
        if self.credentials_revoked.load(Ordering::Acquire)
            || self.token_generation.load(Ordering::Acquire) != expected
        {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        Ok(Some(TokenGenerationLease { _token: token }))
    }

    fn authorization(&self, token: &str) -> Result<(HeaderValue, String), CloudError> {
        if !self.provider_generation_is_current(self.token_generation()) {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "native credential owner changed",
            ));
        }
        if token.is_empty() {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "credentials were invalidated",
            ));
        }
        let (value, redactions) = match &self.authentication {
            Authentication::Offline => {
                return Err(CloudError::new(
                    ErrorKind::Offline,
                    "cache-only client cannot issue network requests",
                ));
            }
            Authentication::Bearer => (format!("Bearer {token}"), token.to_owned()),
            Authentication::AppToken { username } => {
                let pair = Zeroizing::new(format!("{username}:{token}"));
                let encoded = Zeroizing::new(STANDARD.encode(pair.as_bytes()));
                (
                    format!("Basic {}", encoded.as_str()),
                    format!("{token}\n{}", encoded.as_str()),
                )
            }
        };
        let mut header = HeaderValue::from_str(&value)
            .map_err(|_| invalid("authentication header is malformed"))?;
        header.set_sensitive(true);
        Ok((header, redactions))
    }

    fn request(
        &self,
        method: Method,
        url: &Url,
    ) -> Result<(reqwest::blocking::RequestBuilder, String), CloudError> {
        let context = ACTIVE_RANGE_CONTEXT.with(Cell::get);
        self.request_with_context(method, url, context)
    }

    fn request_with_context(
        &self,
        method: Method,
        url: &Url,
        context: Option<RangeReadContext>,
    ) -> Result<(reqwest::blocking::RequestBuilder, String), CloudError> {
        if self.is_offline() {
            return Err(CloudError::new(
                ErrorKind::Offline,
                "cache-only client cannot issue network requests",
            ));
        }
        let context = context.or_else(|| ACTIVE_RANGE_CONTEXT.with(Cell::get));
        if !same_origin(&self.server, url) {
            return Err(invalid(
                "server returned a URL outside the configured origin",
            ));
        }
        let token_guard = self
            .token
            .lock()
            .map_err(|_| invalid("authentication state unavailable"))?;
        if context
            .is_some_and(|context| !self.provider_generation_is_current(context.token_generation))
        {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        let (authorization, token) = self.authorization(&token_guard)?;
        let mut request = self
            .http
            .request(method, url.clone())
            .header(AUTHORIZATION, authorization)
            .header("Initiator-ID", &self.initiator_id)
            .header("X-Requested-With", "XMLHttpRequest");
        if let Some(context) = context {
            request = request.timeout(context.remaining()?);
        }
        Ok((request, token))
    }

    fn request_async(
        &self,
        method: Method,
        url: &Url,
    ) -> Result<(reqwest::RequestBuilder, String), CloudError> {
        self.request_async_with_context(method, url, ACTIVE_RANGE_CONTEXT.with(Cell::get))
    }

    fn request_async_with_context(
        &self,
        method: Method,
        url: &Url,
        context: Option<RangeReadContext>,
    ) -> Result<(reqwest::RequestBuilder, String), CloudError> {
        if self.is_offline() {
            return Err(CloudError::new(
                ErrorKind::Offline,
                "cache-only client cannot issue network requests",
            ));
        }
        let context = context.or_else(|| ACTIVE_RANGE_CONTEXT.with(Cell::get));
        if !same_origin(&self.server, url) {
            return Err(invalid(
                "server returned a URL outside the configured origin",
            ));
        }
        let token_guard = self
            .token
            .lock()
            .map_err(|_| invalid("authentication state unavailable"))?;
        if context
            .is_some_and(|context| !self.provider_generation_is_current(context.token_generation))
        {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        let (authorization, token) = self.authorization(&token_guard)?;
        let mut request = self
            .async_http
            .request(method, url.clone())
            .header(AUTHORIZATION, authorization)
            .header("Initiator-ID", &self.initiator_id)
            .header("X-Requested-With", "XMLHttpRequest");
        if let Some(context) = context {
            request = request.timeout(context.remaining()?);
        }
        Ok((request, token))
    }

    fn graph_get_with_context(
        &self,
        url: &Url,
        context: Option<RangeReadContext>,
    ) -> Result<Vec<u8>, CloudError> {
        let (request, token) = self.request_with_context(Method::GET, url, context)?;
        let response = request
            .header("Accept", "application/json")
            .send()
            .map_err(network)?;
        let mut response = checked(response, &[StatusCode::OK], &token)?;
        read_bounded(&mut response, MAX_GRAPH_BODY)
    }

    fn resolve_dav(&self, space: &str, path: &str) -> Result<(CloudSpace, Url), CloudError> {
        self.resolve_dav_with_context(space, path, None)
    }

    fn resolve_dav_with_context(
        &self,
        space: &str,
        path: &str,
        context: Option<RangeReadContext>,
    ) -> Result<(CloudSpace, Url), CloudError> {
        let spaces = self.discover_spaces(context, MAX_ENTRIES)?;
        self.resolve_from_discovery(space, path, spaces)
    }

    fn resolve_from_discovery(
        &self,
        space: &str,
        path: &str,
        spaces: Vec<CloudSpace>,
    ) -> Result<(CloudSpace, Url), CloudError> {
        let selected = spaces
            .into_iter()
            .find(|candidate| candidate.id == space)
            .ok_or_else(|| CloudError::new(ErrorKind::NotFound, "cloud space was not found"))?;
        if selected.encrypted {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "encrypted Spaces are unavailable to ordinary DAV operations",
            ));
        }
        if is_vault_path(path) {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "encrypted vault folders are unavailable to ordinary DAV operations",
            ));
        }
        let url = append_logical_path(
            &Url::parse(&selected.dav_url).map_err(|_| invalid("space DAV URL is invalid"))?,
            path,
        )?;
        if !same_origin(&self.server, &url) {
            return Err(invalid("space DAV URL is outside the configured origin"));
        }
        Ok((selected, url))
    }

    fn propfind(
        &self,
        url: &Url,
        depth: &str,
        logical_path: &str,
        visit: &mut dyn FnMut(RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<(), CloudError> {
        self.propfind_with_context(url, depth, logical_path, visit, None)
    }

    fn propfind_with_context(
        &self,
        url: &Url,
        depth: &str,
        logical_path: &str,
        visit: &mut dyn FnMut(RemoteEntry) -> Result<(), CloudError>,
        context: Option<RangeReadContext>,
    ) -> Result<(), CloudError> {
        let body = b"<?xml version=\"1.0\" encoding=\"utf-8\"?><d:propfind xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:lg=\"http://graph.opencloud.eu/ns\" xmlns:ocrclone=\"ocrclone\"><d:prop><d:resourcetype/><d:getcontentlength/><d:getetag/><d:getlastmodified/><d:getcontenttype/><oc:fileid/><oc:permissions/><lg:encrypted/><lg:contentType/><ocrclone:integrity-id/></d:prop></d:propfind>";
        let (request, token) = self.request_with_context(
            Method::from_bytes(b"PROPFIND").expect("static method"),
            url,
            context,
        )?;
        let response = request
            .header("Depth", depth)
            .header(CONTENT_TYPE, "application/xml; charset=utf-8")
            .header("Initiator-ID", &self.initiator_id)
            .body(body.as_slice())
            .send()
            .map_err(network)?;
        let mut response = checked(response, &[StatusCode::MULTI_STATUS], &token)?;
        let bytes = read_bounded(&mut response, MAX_DAV_RESPONSE as usize)?;
        if depth == "0" {
            parse_multistatus_with_depth(&bytes, url, logical_path, true, visit)
        } else {
            parse_multistatus(&bytes, url, logical_path, visit)
        }
    }

    fn ensure_writable_target(
        &self,
        space: &CloudSpace,
        target_url: &Url,
        logical_path: &str,
    ) -> Result<RemoteEntry, CloudError> {
        self.ensure_writable_target_with_root(space, target_url, logical_path)
            .map(|(target, _)| target)
    }

    fn ensure_writable_target_with_root(
        &self,
        space: &CloudSpace,
        target_url: &Url,
        logical_path: &str,
    ) -> Result<(RemoteEntry, RemoteEntry), CloudError> {
        self.ensure_writable_target_with_root_observed(space, target_url, logical_path, None)
    }

    fn ensure_writable_target_with_root_observed(
        &self,
        space: &CloudSpace,
        target_url: &Url,
        logical_path: &str,
        root_observer: Option<&RootObserver<'_>>,
    ) -> Result<(RemoteEntry, RemoteEntry), CloudError> {
        if space.encrypted {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "encrypted Spaces do not accept plaintext writes",
            ));
        }
        if !space.writable {
            return Err(CloudError::new(
                ErrorKind::Forbidden,
                "OpenCloud Space is read only",
            ));
        }
        let context = ACTIVE_RANGE_CONTEXT.with(Cell::get);
        let (root, parent) = self.ordinary_ancestor_root_and_last_observed_with_context(
            space,
            logical_path,
            false,
            context,
            root_observer,
            None,
        )?;
        let mut entry = None;
        let target_result = self.propfind(target_url, "0", logical_path, &mut |value| {
            if entry.is_some() {
                return Err(invalid("DAV write check returned multiple entries"));
            }
            if value.path.trim_end_matches('/') != logical_path.trim_end_matches('/') {
                return Err(invalid(
                    "DAV write check returned an item other than the requested path",
                ));
            }
            entry = Some(value);
            Ok(())
        });
        let target = match target_result {
            Ok(()) => entry,
            Err(error) if error.kind == ErrorKind::NotFound => None,
            Err(error) => return Err(error),
        };
        let checked_entry = if let Some(target) = target {
            target
        } else {
            // This admission just observed the exact ordinary parent while
            // walking its ancestry. Reuse those facts only inside this call.
            if let Some(context) = context {
                self.ensure_context_current(context)?;
            }
            let parent_path = logical_parent(logical_path);
            if parent.path.trim_end_matches('/') != parent_path.trim_end_matches('/')
                || !parent.directory
                || parent.id.is_empty()
                || parent.id.chars().any(char::is_control)
            {
                return Err(invalid("DAV parent check returned an invalid identity"));
            }
            parent
        };
        if checked_entry.encrypted {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "encrypted remote content does not accept plaintext writes",
            ));
        }
        if !checked_entry.writable {
            return Err(CloudError::new(
                ErrorKind::Forbidden,
                "remote folder or item is read only",
            ));
        }
        Ok((checked_entry, root))
    }

    /// Freshly inspect each ancestor because encryption metadata can appear
    /// without a `.vault` path suffix, and cached negative checks are unsafe.
    /// List callers include the requested directory itself; file operations
    /// check the root and parent chain while their target check handles leaf.
    fn ensure_plain_ancestors(
        &self,
        space: &CloudSpace,
        logical_path: &str,
        include_self: bool,
    ) -> Result<(), CloudError> {
        self.ensure_plain_ancestors_with_context(space, logical_path, include_self, None)
            .map(|_| ())
    }

    fn ensure_plain_ancestors_with_context(
        &self,
        space: &CloudSpace,
        logical_path: &str,
        include_self: bool,
        context: Option<RangeReadContext>,
    ) -> Result<String, CloudError> {
        self.ordinary_ancestor_root_entry_with_context(space, logical_path, include_self, context)
            .map(|root| root.id)
    }

    fn ordinary_ancestor_root_entry_with_context(
        &self,
        space: &CloudSpace,
        logical_path: &str,
        include_self: bool,
        context: Option<RangeReadContext>,
    ) -> Result<RemoteEntry, CloudError> {
        self.ordinary_ancestor_root_and_last_with_context(
            space,
            logical_path,
            include_self,
            context,
        )
        .map(|(root, _)| root)
    }

    fn ordinary_ancestor_root_and_last_with_context(
        &self,
        space: &CloudSpace,
        logical_path: &str,
        include_self: bool,
        context: Option<RangeReadContext>,
    ) -> Result<(RemoteEntry, RemoteEntry), CloudError> {
        self.ordinary_ancestor_root_and_last_observed_with_context(
            space,
            logical_path,
            include_self,
            context,
            None,
            None,
        )
    }

    fn ordinary_ancestor_root_and_last_observed_with_context(
        &self,
        space: &CloudSpace,
        logical_path: &str,
        include_self: bool,
        context: Option<RangeReadContext>,
        root_observer: Option<&RootObserver<'_>>,
        directory_chain: Option<&mut Vec<RemoteEntry>>,
    ) -> Result<(RemoteEntry, RemoteEntry), CloudError> {
        self.walk_ordinary_ancestors(
            space,
            logical_path,
            include_self,
            context,
            root_observer,
            directory_chain,
            None,
        )
    }

    // A provider may need to inspect the Space root (including an encryption
    // marker) before the usual ordinary-directory checks. Always read it here,
    // under this request context. Never accept a caller-supplied root entry.
    #[allow(clippy::too_many_arguments)]
    fn walk_ordinary_ancestors(
        &self,
        space: &CloudSpace,
        logical_path: &str,
        include_self: bool,
        context: Option<RangeReadContext>,
        root_observer: Option<&RootObserver<'_>>,
        mut directory_chain: Option<&mut Vec<RemoteEntry>>,
        qualify_root: Option<&EntryCheck<'_>>,
    ) -> Result<(RemoteEntry, RemoteEntry), CloudError> {
        validate_logical_path(logical_path)?;
        let parts: Vec<_> = logical_path
            .split('/')
            .filter(|part| !part.is_empty())
            .collect();
        if parts.len() > MAX_VAULT_GUARD_DEPTH {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "remote path exceeds the vault metadata guard depth limit",
            ));
        }

        let ancestors = if include_self {
            parts.len()
        } else {
            parts.len().saturating_sub(1)
        };
        let root_url =
            Url::parse(&space.dav_url).map_err(|_| invalid("space DAV URL is invalid"))?;
        let mut paths = vec!["/".to_owned()];
        let mut prefix = String::new();
        for part in parts.iter().take(ancestors) {
            prefix.push('/');
            prefix.push_str(part);
            paths.push(prefix.clone());
        }

        let mut root_entry = None;
        let mut last_entry = None;
        for path in paths {
            let url = append_logical_path(&root_url, &path)?;
            let entry = if path == "/" && qualify_root.is_some() && url == root_url {
                let context =
                    context.ok_or_else(|| invalid("missing root qualification context"))?;
                self.stat_discovered_space_root_with_context(space, context)?
            } else {
                let mut found = None;
                self.propfind_with_context(
                    &url,
                    "0",
                    &path,
                    &mut |entry| {
                        if found.is_some() {
                            return Err(invalid("vault ancestor check returned multiple entries"));
                        }
                        found = Some(entry);
                        Ok(())
                    },
                    context,
                )?;
                found.ok_or_else(|| {
                    CloudError::new(
                        ErrorKind::Unsupported,
                        "could not confirm that the remote parent is ordinary content",
                    )
                })?
            };
            if entry.path.trim_end_matches('/') != path.trim_end_matches('/') {
                return Err(invalid(
                    "vault ancestor check returned an item other than the requested path",
                ));
            }
            if path == "/"
                && let Some(qualify) = qualify_root
            {
                self.ensure_context_current(
                    context.ok_or_else(|| invalid("missing root qualification context"))?,
                )?;
                qualify(&entry)?;
            }
            if entry.encrypted {
                return Err(CloudError::new(
                    ErrorKind::Unsupported,
                    "encrypted vault folders are unavailable to ordinary DAV operations",
                ));
            }
            if path == "/" {
                if entry.id.is_empty() || entry.id.chars().any(char::is_control) {
                    return Err(invalid("Space root identity is invalid"));
                }
                root_entry = Some(entry.clone());
            }
            if !entry.directory {
                return Err(CloudError::new(
                    ErrorKind::Unsupported,
                    "remote path ancestor is not a directory",
                ));
            }
            if path == "/"
                && let Some(observer) = root_observer
            {
                if let Some(context) = context {
                    self.ensure_context_current(context)?;
                }
                // Report the validated fresh root before a descendant request
                // can fail Offline; callers must not fall back to an old root.
                observer(space, &entry)?;
            }
            if let Some(chain) = directory_chain.as_deref_mut() {
                chain.push(entry.clone());
            }
            last_entry = Some(entry);
        }
        let root = root_entry.ok_or_else(|| invalid("Space root identity was not checked"))?;
        let last = last_entry.ok_or_else(|| invalid("Space root identity was not checked"))?;
        Ok((root, last))
    }

    fn operation_context(&self) -> Result<BoundedOperationContext, CloudError> {
        // Start the deadline before admission waiting. Preserve an inherited
        // context's generation even when refresh completes while we wait.
        let deadline = Instant::now() + Duration::from_secs(30);
        let outer = ACTIVE_RANGE_CONTEXT.with(Cell::get);
        let deadline = outer.map_or(deadline, |outer| outer.deadline.min(deadline));
        let permit = self.bounded_operation_admission.enter(deadline)?;
        let context = outer.map_or_else(
            || RangeReadContext {
                deadline,
                token_generation: self.provider_context_generation(),
            },
            |outer| RangeReadContext {
                deadline: outer.deadline.min(deadline),
                token_generation: outer.token_generation,
            },
        );
        self.ensure_context_current(context)?;
        Ok(BoundedOperationContext {
            context,
            _context: RangeContextGuard::enter(context),
            _permit: permit,
        })
    }

    fn confirm_operation_root(
        &self,
        selected: &CloudSpace,
        path: &str,
        expected_root: &str,
        context: RangeReadContext,
    ) -> Result<(), CloudError> {
        self.ensure_context_current(context)?;
        let root =
            self.ordinary_ancestor_root_entry_with_context(selected, path, false, Some(context))?;
        self.ensure_context_current(context)?;
        if root.id != expected_root {
            return Err(conflict("Space root identity changed during mutation"));
        }
        Ok(())
    }

    fn transfer_url(&self, space: &str, path: &str) -> Result<(CloudSpace, Url), CloudError> {
        self.resolve_dav(space, path)
    }

    /// Read one bounded byte range from an ordinary file without staging the
    /// whole object. The caller supplies metadata captured when it registered
    /// an opaque provider identity; every invocation revalidates that exact
    /// file identity, entity tag, and length before and after the conditional
    /// range request. Encrypted Spaces and vault ancestors are rejected by the
    /// same DAV resolution and ancestor checks used by ordinary transfers.
    pub fn read_range(
        &self,
        request: RemoteRangeRequest<'_>,
        output: &mut [u8],
    ) -> Result<usize, CloudError> {
        self.read_range_cancellable(request, output, || false)
    }

    /// Cancellable form of [`OpenCloudClient::read_range`]. Cancellation is
    /// checked before and between metadata, response, and bounded body-read
    /// steps. The blocking HTTP request itself remains bounded by its timeout.
    pub fn read_range_cancellable<F>(
        &self,
        request: RemoteRangeRequest<'_>,
        output: &mut [u8],
        is_cancelled: F,
    ) -> Result<usize, CloudError>
    where
        F: Fn() -> bool,
    {
        self.read_range_cancellable_inner(
            request,
            output,
            None,
            MAX_RANGE_READ,
            is_cancelled,
            || {},
        )
    }

    /// Deadline- and token-generation-bound form for the Windows provider
    /// seam. The same absolute deadline is applied to every Graph/DAV request
    /// and body read in the operation; a changed bearer generation fails
    /// before another request is sent.
    pub fn read_range_cancellable_with_context<F>(
        &self,
        request: RemoteRangeRequest<'_>,
        output: &mut [u8],
        context: RangeReadContext,
        is_cancelled: F,
    ) -> Result<usize, CloudError>
    where
        F: Fn() -> bool,
    {
        let _guard = RangeContextGuard::enter(context);
        self.read_range_cancellable_inner(
            request,
            output,
            Some(context),
            MAX_RANGE_READ,
            is_cancelled,
            || {},
        )
    }

    #[cfg(test)]
    fn read_range_cancellable_with_context_and_body_hook<F, H>(
        &self,
        request: RemoteRangeRequest<'_>,
        output: &mut [u8],
        context: RangeReadContext,
        is_cancelled: F,
        on_body_chunk_consumed: H,
    ) -> Result<usize, CloudError>
    where
        F: Fn() -> bool,
        H: Fn() + Send + Sync + 'static,
    {
        let _guard = RangeContextGuard::enter(context);
        self.read_range_cancellable_inner(
            request,
            output,
            Some(context),
            MAX_RANGE_READ,
            is_cancelled,
            on_body_chunk_consumed,
        )
    }

    /// Fetch and validate one whole Cloud Files callback range. Unlike the
    /// small range API, this stages up to 16 MiB and performs one conditional
    /// GET so file/root metadata is not revalidated for every 64 KiB native
    /// transfer slice. The caller must reserve memory before allocating
    /// `output` and retain its authorization/revocation lease until publish.
    pub fn read_callback_range_cancellable_with_context<F>(
        &self,
        request: RemoteRangeRequest<'_>,
        output: &mut [u8],
        context: RangeReadContext,
        is_cancelled: F,
    ) -> Result<usize, CloudError>
    where
        F: Fn() -> bool,
    {
        let _guard = RangeContextGuard::enter(context);
        self.read_range_cancellable_inner(
            request,
            output,
            Some(context),
            MAX_CALLBACK_RANGE_BYTES,
            is_cancelled,
            || {},
        )
    }

    /// Callback form that owns its staging buffer and returns it only after
    /// complete response, post-metadata, and token-generation validation.
    /// This avoids keeping a second 16 MiB temporary alongside the provider's
    /// staging permit.
    pub fn read_callback_range_to_vec_cancellable_with_context<F>(
        &self,
        request: RemoteRangeRequest<'_>,
        length: usize,
        context: RangeReadContext,
        is_cancelled: F,
    ) -> Result<Vec<u8>, CloudError>
    where
        F: Fn() -> bool,
    {
        if length > MAX_CALLBACK_RANGE_BYTES {
            return Err(invalid("callback range exceeds its bounded size"));
        }
        let mut bytes = vec![0; length];
        let _guard = RangeContextGuard::enter(context);
        self.read_range_cancellable_inner(
            request,
            &mut bytes,
            Some(context),
            MAX_CALLBACK_RANGE_BYTES,
            is_cancelled,
            || {},
        )?;
        Ok(bytes)
    }

    fn read_range_cancellable_inner<F>(
        &self,
        request: RemoteRangeRequest<'_>,
        output: &mut [u8],
        context: Option<RangeReadContext>,
        max_range_read: usize,
        is_cancelled: F,
        on_body_chunk_consumed: impl Fn() + Send + Sync + 'static,
    ) -> Result<usize, CloudError>
    where
        F: Fn() -> bool,
    {
        let RemoteRangeRequest {
            space,
            expected_root_id,
            path,
            expected_id,
            expected_etag,
            expected_size,
            offset,
        } = request;
        let transfer_cancellation = self.transfer_budget.cancellation();
        let expected_token_generation = context.map(|context| context.token_generation);
        let token_generation = self.context_generation_fence();
        let cancelled = || {
            is_cancelled()
                || transfer_cancellation.is_cancelled()
                || expected_token_generation
                    .is_some_and(|expected| !token_generation.matches(expected))
        };
        ensure_not_cancelled(&cancelled)?;
        if output.len() > max_range_read
            || expected_id.is_empty()
            || expected_etag.is_empty()
            || expected_id.len() > MAX_DAV_ENTRY
            || expected_etag.len() > MAX_DAV_ENTRY
            || expected_id.chars().any(char::is_control)
            || expected_etag.chars().any(char::is_control)
            || !is_strong_etag(expected_etag)
            || HeaderValue::from_str(expected_etag).is_err()
            || offset > expected_size
            || expected_root_id.is_empty()
            || expected_root_id.len() > MAX_DAV_ENTRY
            || expected_root_id.chars().any(char::is_control)
        {
            return Err(invalid("range request metadata is invalid"));
        }
        let (selected, url) = self.transfer_url(space, path)?;
        ensure_not_cancelled(&cancelled)?;
        self.ensure_plain_ancestors(&selected, path, false)?;
        ensure_not_cancelled(&cancelled)?;
        let root_before =
            self.ensure_plain_ancestors_with_context(&selected, path, false, context)?;
        ensure_not_cancelled(&cancelled)?;
        if root_before != expected_root_id {
            return Err(conflict("Space root identity changed"));
        }
        let before = self.stat(space, path)?;
        ensure_not_cancelled(&cancelled)?;
        validate_range_identity(&before, expected_id, expected_etag, expected_size)?;
        if before.encrypted {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "encrypted remote content cannot be read through ordinary DAV",
            ));
        }
        if before.directory {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "directories do not have readable file ranges",
            ));
        }
        if output.is_empty() || offset == expected_size {
            return Ok(0);
        }
        let length = output
            .len()
            .min((expected_size - offset).min(usize::MAX as u64) as usize);
        let end = offset
            .checked_add(length as u64)
            .and_then(|value| value.checked_sub(1))
            .ok_or_else(|| invalid("range request bounds overflow"))?;

        let transfer_timeout = match context {
            Some(context) => transfer_timeout_for_context(
                context,
                &self.transfer_budget,
                TransferDirection::Download,
                length as u64,
            )?,
            None => transfer_timeout_with_budget(
                &self.transfer_budget,
                TransferDirection::Download,
                length as u64,
            ),
        };
        let (request, token) = self.request_async(Method::GET, &url)?;
        let budget = self.transfer_budget.clone();
        let operation_cancellation = transfer_cancellation.clone();
        let watchdog_cancellation = operation_cancellation.clone();
        let watchdog_token_generation = token_generation.clone();
        let body_token_generation = token_generation.clone();
        let caller_cancelled = &is_cancelled;
        let range_header = format!("bytes={offset}-{end}");
        let expected_etag_owned = expected_etag.to_owned();
        let expected_size_for_body = expected_size;
        let length_for_body = length;
        let body_result = async_body::run_body_operation_cancellable(
            &self.body_runtime,
            self.body_idle_timeout,
            transfer_timeout,
            || {
                caller_cancelled()
                    || watchdog_cancellation.is_cancelled()
                    || expected_token_generation
                        .is_some_and(|expected| !watchdog_token_generation.matches(expected))
            },
            move |progress| async move {
                let response = request
                    .header(RANGE, range_header)
                    .header(IF_MATCH, expected_etag_owned.as_str())
                    .timeout(transfer_timeout)
                    .send()
                    .await
                    .map_err(network)?;
                let mut response = checked_async(response, &[StatusCode::PARTIAL_CONTENT], &token)?;
                if response.headers().get(ACCEPT_RANGES).is_some_and(|value| {
                    value
                        .to_str()
                        .ok()
                        .is_some_and(|text| !text.eq_ignore_ascii_case("bytes"))
                }) {
                    return Err(invalid("server returned an unsupported range unit"));
                }
                let response_etag = response
                    .headers()
                    .get(ETAG)
                    .and_then(|value| value.to_str().ok())
                    .ok_or_else(|| invalid("range response omitted its entity tag"))?;
                if response_etag != expected_etag_owned {
                    return Err(conflict("remote item changed during range read"));
                }
                let content_range = response
                    .headers()
                    .get(CONTENT_RANGE)
                    .and_then(|value| value.to_str().ok())
                    .ok_or_else(|| invalid("range response omitted Content-Range"))?;
                validate_content_range(content_range, offset, end, expected_size_for_body)?;
                let advertised = response
                    .content_length()
                    .ok_or_else(|| invalid("range response omitted Content-Length"))?;
                if advertised != length_for_body as u64 {
                    return Err(invalid(
                        "range response length does not match the requested range",
                    ));
                }
                let mut staged = async_body::VecAsyncWriter::default();
                let copied = async_body::copy_response_body_observed(
                    &mut response,
                    &mut staged,
                    length_for_body as u64,
                    &budget,
                    || {
                        caller_cancelled()
                            || operation_cancellation.is_cancelled()
                            || expected_token_generation
                                .is_some_and(|expected| !body_token_generation.matches(expected))
                    },
                    &progress,
                    on_body_chunk_consumed,
                )
                .await?;
                if copied != length_for_body as u64 {
                    return Err(invalid("range response body is shorter than requested"));
                }
                Ok(staged.into_inner())
            },
        );
        let body = match body_result {
            Ok(body) => body,
            Err(_)
                if expected_token_generation
                    .is_some_and(|expected| !token_generation.matches(expected)) =>
            {
                return Err(CloudError::new(
                    ErrorKind::Unauthorized,
                    "authenticated provider generation changed during range read",
                ));
            }
            Err(error) => return Err(error),
        };
        ensure_not_cancelled(&cancelled)?;

        // Re-stat after the body is received to reject path replacement or a
        // revision/identity change that raced the conditional GET.
        let after = self.stat(space, path)?;
        ensure_not_cancelled(&cancelled)?;
        validate_range_identity(&after, expected_id, expected_etag, expected_size)?;
        if after.encrypted {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "encrypted remote content cannot be read through ordinary DAV",
            ));
        }
        if after.directory {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "directories do not have readable file ranges",
            ));
        }
        let (selected_after, _) = self.resolve_dav_with_context(space, path, context)?;
        let root_after =
            self.ensure_plain_ancestors_with_context(&selected_after, path, false, context)?;
        ensure_not_cancelled(&is_cancelled)?;
        if root_after != expected_root_id {
            return Err(conflict("Space root identity changed"));
        }
        if context
            .is_some_and(|context| !self.provider_generation_is_current(context.token_generation))
        {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        if let Some(context) = context {
            self.with_provider_generation(context.token_generation, || {
                output[..length].copy_from_slice(&body);
                length
            })
        } else {
            output[..length].copy_from_slice(&body);
            Ok(length)
        }
    }
}

fn apply_proxy(
    builder: reqwest::blocking::ClientBuilder,
    proxy: &ProxyConfig,
) -> Result<reqwest::blocking::ClientBuilder, CloudError> {
    proxy.validate()?;
    match proxy {
        ProxyConfig::System => Ok(builder),
        ProxyConfig::Direct => Ok(builder.no_proxy()),
        ProxyConfig::Explicit { url } => {
            let proxy = Proxy::all(url).map_err(|_| invalid("proxy URL is malformed"))?;
            Ok(builder.no_proxy().proxy(proxy))
        }
    }
}

fn apply_proxy_async(
    builder: reqwest::ClientBuilder,
    proxy: &ProxyConfig,
) -> Result<reqwest::ClientBuilder, CloudError> {
    proxy.validate()?;
    match proxy {
        ProxyConfig::System => Ok(builder),
        ProxyConfig::Direct => Ok(builder.no_proxy()),
        ProxyConfig::Explicit { url } => {
            let proxy = Proxy::all(url).map_err(|_| invalid("proxy URL is malformed"))?;
            Ok(builder.no_proxy().proxy(proxy))
        }
    }
}

#[cfg(feature = "synthetic-test-ca")]
fn add_synthetic_test_ca(
    builder: reqwest::blocking::ClientBuilder,
    server: &Url,
) -> Result<reqwest::blocking::ClientBuilder, CloudError> {
    let origin = std::env::var("RAIUN_SYNTHETIC_TEST_CA_ORIGIN").ok();
    let pem_path = std::env::var_os("RAIUN_SYNTHETIC_TEST_CA_PEM");
    let (origin, pem_path) = match (origin, pem_path) {
        (None, None) => return Ok(builder),
        (Some(origin), Some(path)) => (normalize_synthetic_ca_origin(&origin)?, path),
        _ => return Err(invalid("synthetic test CA requires origin and PEM path")),
    };
    if server.origin().ascii_serialization() != origin
        || server.scheme() != "https"
        || !server.host_str().is_some_and(|host| {
            host.parse::<std::net::IpAddr>()
                .is_ok_and(|ip| ip.is_loopback())
        })
    {
        return Err(invalid(
            "synthetic test CA is limited to its exact HTTPS loopback origin",
        ));
    }
    let pem = std::fs::read(pem_path)
        .map_err(|_| invalid("could not read explicit synthetic test CA"))?;
    if pem.is_empty() || pem.len() > 65_536 {
        return Err(invalid("synthetic test CA exceeds the size limit"));
    }
    let certificate = reqwest::Certificate::from_pem(&pem)
        .map_err(|_| invalid("synthetic test CA certificate is invalid"))?;
    Ok(builder.add_root_certificate(certificate))
}

#[cfg(feature = "synthetic-test-ca")]
fn add_synthetic_test_ca_async(
    builder: reqwest::ClientBuilder,
    server: &Url,
) -> Result<reqwest::ClientBuilder, CloudError> {
    let origin = std::env::var("RAIUN_SYNTHETIC_TEST_CA_ORIGIN").ok();
    let pem_path = std::env::var_os("RAIUN_SYNTHETIC_TEST_CA_PEM");
    let (origin, pem_path) = match (origin, pem_path) {
        (None, None) => return Ok(builder),
        (Some(origin), Some(path)) => (normalize_synthetic_ca_origin(&origin)?, path),
        _ => return Err(invalid("synthetic test CA requires origin and PEM path")),
    };
    if server.origin().ascii_serialization() != origin
        || server.scheme() != "https"
        || !server.host_str().is_some_and(|host| {
            host.parse::<std::net::IpAddr>()
                .is_ok_and(|ip| ip.is_loopback())
        })
    {
        return Err(invalid(
            "synthetic test CA is limited to its exact HTTPS loopback origin",
        ));
    }
    let pem = std::fs::read(pem_path)
        .map_err(|_| invalid("could not read explicit synthetic test CA"))?;
    if pem.is_empty() || pem.len() > 65_536 {
        return Err(invalid("synthetic test CA exceeds the size limit"));
    }
    let certificate = reqwest::Certificate::from_pem(&pem)
        .map_err(|_| invalid("synthetic test CA certificate is invalid"))?;
    Ok(builder.add_root_certificate(certificate))
}

#[cfg(feature = "synthetic-test-ca")]
fn normalize_synthetic_ca_origin(origin: &str) -> Result<String, CloudError> {
    let parsed = Url::parse(origin).map_err(|_| invalid("synthetic CA origin is invalid"))?;
    let loopback = parsed.host_str().is_some_and(|host| {
        host.parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback())
    });
    if parsed.scheme() != "https"
        || !loopback
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.query().is_some()
        || parsed.fragment().is_some()
        || !matches!(parsed.path(), "" | "/")
    {
        return Err(invalid(
            "synthetic CA origin must be an HTTPS literal loopback origin",
        ));
    }
    let normalized = parsed.origin().ascii_serialization();
    if origin.trim_end_matches('/') != normalized {
        return Err(invalid("synthetic CA origin must not include a path"));
    }
    Ok(normalized)
}

fn validate_range_identity(
    entry: &RemoteEntry,
    expected_id: &str,
    expected_etag: &str,
    expected_size: u64,
) -> Result<(), CloudError> {
    if entry.id != expected_id || entry.etag != expected_etag || entry.size != expected_size {
        return Err(conflict("remote item identity or revision changed"));
    }
    Ok(())
}

fn is_strong_etag(value: &str) -> bool {
    let bytes = value.as_bytes();
    bytes.len() >= 2
        && bytes.first() == Some(&b'"')
        && bytes.last() == Some(&b'"')
        && bytes[1..bytes.len() - 1]
            .iter()
            .all(|byte| *byte == 0x21 || (0x23..=0x7e).contains(byte))
}

fn require_directory_mutation_validator(
    entry: &RemoteEntry,
    logical_path: &str,
) -> Result<(), CloudError> {
    if entry.directory
        && (entry.path.trim_end_matches('/') != logical_path.trim_end_matches('/')
            || !is_strong_etag(&entry.etag))
    {
        return Err(invalid(
            "conditional directory mutation requires a strong entity tag",
        ));
    }
    Ok(())
}

fn recovery_target_path(root: &str, relative: &str) -> Result<String, CloudError> {
    recovery_target_path_checked(root, relative, false)
}
// Only the explicit bound-parent create/readback accepts literal filename ?/#.
// URL construction still goes exclusively through append_logical_path segments.
fn recovery_parent_create_target_path(root: &str, relative: &str) -> Result<String, CloudError> {
    recovery_target_path_checked(root, relative, true)
}
fn recovery_target_path_checked(
    root: &str,
    relative: &str,
    literal_names: bool,
) -> Result<String, CloudError> {
    const MAX_RECOVERY_PATH: usize = 32 * 1024;
    if root.is_empty()
        || root.len() > MAX_RECOVERY_PATH
        || !root.starts_with('/')
        || root.contains('\\')
        || (!literal_names && (root.contains('?') || root.contains('#')))
        || root.chars().any(char::is_control)
        || root.split('/').any(|part| matches!(part, "." | ".."))
        || relative.is_empty()
        || relative.len() > MAX_RECOVERY_PATH
        || relative.starts_with('/')
        || relative.ends_with('/')
        || relative.contains('\\')
        || (!literal_names && (relative.contains('?') || relative.contains('#')))
        || relative.chars().any(char::is_control)
        || relative
            .split('/')
            .any(|part| part.is_empty() || matches!(part, "." | ".."))
    {
        return Err(invalid("recovery target path is invalid"));
    }
    let normalized_root = root.trim_end_matches('/');
    let target = if normalized_root.is_empty() {
        format!("/{relative}")
    } else {
        format!("{normalized_root}/{relative}")
    };
    if target.len() > MAX_RECOVERY_PATH {
        return Err(invalid("recovery target path exceeds its limit"));
    }
    Ok(target)
}

fn validate_recovery_entry(entry: &RemoteEntry, expected_path: &str) -> Result<(), CloudError> {
    if entry.id.is_empty()
        || entry.id.len() > MAX_DAV_ENTRY
        || entry.id.chars().any(char::is_control)
        || entry.path.trim_end_matches('/') != expected_path.trim_end_matches('/')
    {
        return Err(conflict(
            "recovery lookup returned a different remote object",
        ));
    }
    Ok(())
}

fn validate_recovery_root_with_stat(
    remote_root_path: &str,
    expected_root_id: &str,
    stat: impl FnOnce() -> Result<RemoteEntry, CloudError>,
) -> Result<(), CloudError> {
    validate_recovery_root_input(remote_root_path, expected_root_id)?;
    let root = stat()?;
    if root.id != expected_root_id || !root.directory || root.encrypted {
        return Err(conflict("recovery root identity changed"));
    }
    Ok(())
}

fn validate_recovery_root_input(
    remote_root_path: &str,
    expected_root_id: &str,
) -> Result<(), CloudError> {
    if expected_root_id.is_empty()
        || expected_root_id.len() > MAX_DAV_ENTRY
        || expected_root_id.chars().any(char::is_control)
        || !remote_root_path.starts_with('/')
        || remote_root_path.contains('\\')
        || remote_root_path.chars().any(char::is_control)
        || remote_root_path
            .split('/')
            .any(|part| matches!(part, "." | ".."))
        || (remote_root_path != "/"
            && remote_root_path
                .trim_end_matches('/')
                .split('/')
                .skip(1)
                .any(str::is_empty))
    {
        return Err(invalid("recovery root identity is invalid"));
    }
    Ok(())
}

fn ensure_operation_active(operation: Option<&OperationCancellation>) -> Result<(), CloudError> {
    if operation.is_some_and(OperationCancellation::is_cancelled) {
        Err(CloudError::new(
            ErrorKind::Offline,
            "content operation was cancelled",
        ))
    } else {
        Ok(())
    }
}

fn transfer_metadata_boundary(error: CloudError, phase: &'static str) -> CloudError {
    if let Some(reason) = incomplete_metadata_reason(&error) {
        // Both fragments are local constants. Never include server payloads,
        // request URLs or authentication information in this diagnostic.
        invalid(&format!("{phase}: {reason}"))
    } else {
        error
    }
}

fn incomplete_metadata(error: &CloudError) -> bool {
    incomplete_metadata_reason(error).is_some()
}

fn incomplete_metadata_reason(error: &CloudError) -> Option<&'static str> {
    if error.kind != ErrorKind::InvalidResponse {
        return None;
    }
    match error.message.as_str() {
        "DAV response omitted an entity tag" => Some("DAV response omitted an entity tag"),
        "DAV response omitted successful properties" => {
            Some("DAV response omitted successful properties")
        }
        _ => None,
    }
}

fn read_metadata_observation<T>(
    operation: Option<&OperationCancellation>,
    mut read: impl FnMut() -> Result<T, CloudError>,
    incomplete: impl Fn(&Result<T, CloudError>) -> Result<bool, CloudError>,
) -> Result<T, CloudError> {
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        ensure_operation_active(operation)?;
        let result = read();
        ensure_operation_active(operation)?;
        if !incomplete(&result)? || Instant::now() >= deadline {
            return result;
        }
        // Only metadata observations may be repeated. Their entire scope and
        // ancestry proof runs again under the caller's original context;
        // bodies, mutations and journal claims stay outside this loop.
        let remaining = deadline.saturating_duration_since(Instant::now());
        std::thread::sleep(remaining.min(Duration::from_millis(100)));
        ensure_operation_active(operation)?;
        // A caller's original deadline may expire during the delay. Preserve
        // its completed observation instead of starting a new, failed proof.
        if !incomplete(&result)? || Instant::now() >= deadline {
            return result;
        }
    }
}

fn read_transfer_metadata(
    operation: Option<&OperationCancellation>,
    phase: &'static str,
    read: impl FnMut() -> Result<RemoteEntry, CloudError>,
) -> Result<RemoteEntry, CloudError> {
    read_metadata_observation(operation, read, |result| {
        Ok(result.as_ref().is_err_and(incomplete_metadata))
    })
    .map_err(|error| transfer_metadata_boundary(error, phase))
}

fn ensure_not_cancelled(is_cancelled: &impl Fn() -> bool) -> Result<(), CloudError> {
    if is_cancelled() {
        Err(CloudError::new(ErrorKind::Offline, "range read cancelled"))
    } else {
        Ok(())
    }
}

fn validate_content_range(
    value: &str,
    expected_start: u64,
    expected_end: u64,
    expected_size: u64,
) -> Result<(), CloudError> {
    let (unit, range) = value
        .split_once(' ')
        .ok_or_else(|| invalid("range response Content-Range is malformed"))?;
    let (bounds, total) = range
        .split_once('/')
        .ok_or_else(|| invalid("range response Content-Range is malformed"))?;
    let (start, end) = bounds
        .split_once('-')
        .ok_or_else(|| invalid("range response Content-Range is malformed"))?;
    let parsed = (
        start.parse::<u64>(),
        end.parse::<u64>(),
        total.parse::<u64>(),
    );
    let (Ok(start), Ok(end), Ok(total)) = parsed else {
        return Err(invalid("range response Content-Range is malformed"));
    };
    if !unit.eq_ignore_ascii_case("bytes")
        || start != expected_start
        || end != expected_end
        || total != expected_size
        || end < start
    {
        return Err(invalid(
            "range response Content-Range does not match the request",
        ));
    }
    Ok(())
}

impl OpenCloudClient {
    /// Perform one bounded direct-child listing under the captured provider
    /// deadline and bearer generation. Visitors must stage entries until this
    /// returns successfully; an error means the listing is incomplete.
    pub fn list_with_context(
        &self,
        space: &str,
        path: &str,
        context: RangeReadContext,
        visit: &mut dyn FnMut(RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<(), CloudError> {
        let _guard = RangeContextGuard::enter(context);
        CloudBackend::list(self, space, path, visit)?;
        if !self.provider_generation_is_current(context.token_generation) {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        Ok(())
    }

    /// Perform one metadata lookup under a fixed provider-operation deadline
    /// and captured bearer generation. Intended for trusted provider setup,
    /// not general user-facing DAV operations.
    pub fn stat_with_context(
        &self,
        space: &str,
        path: &str,
        context: RangeReadContext,
    ) -> Result<RemoteEntry, CloudError> {
        let _guard = RangeContextGuard::enter(context);
        let entry = CloudBackend::stat(self, space, path)?;
        if !self.provider_generation_is_current(context.token_generation) {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        Ok(entry)
    }

    /// Stat ordinary metadata using a Space from this client's immediately
    /// preceding fresh Graph discovery in the same bounded provider check.
    /// Only the Graph route is reused: root and every ancestor are inspected
    /// afresh through DAV on every call. Never retain this route across checks,
    /// mutations, preflight, send or refresh phases.
    pub fn stat_discovered_ordinary_with_context(
        &self,
        space: &CloudSpace,
        path: &str,
        context: RangeReadContext,
    ) -> Result<RemoteEntry, CloudError> {
        self.stat_discovered_ordinary_observed_with_context(space, path, context, None)
    }

    /// Return the fresh root from this same ordinary-ancestry lookup alongside
    /// its entry. Both observations pass the original final context/security
    /// checks; neither may be reused across calls, phases or mutations.
    pub fn stat_discovered_ordinary_with_root_with_context(
        &self,
        space: &CloudSpace,
        path: &str,
        context: RangeReadContext,
    ) -> Result<(RemoteEntry, RemoteEntry), CloudError> {
        self.stat_discovered_ordinary_and_root_observed_with_context(space, path, context, None)
    }

    /// Read the ordinary directories from the discovered Space root through
    /// `path`, in order, with one fresh DAV observation per directory.
    /// The caller must still match every returned entry to its expected
    /// identity and permissions within this capture.
    pub fn stat_discovered_ordinary_directory_chain_with_context(
        &self,
        space: &CloudSpace,
        path: &str,
        context: RangeReadContext,
    ) -> Result<Vec<RemoteEntry>, CloudError> {
        let _guard = RangeContextGuard::enter(context);
        let security = self.security_generation.load(Ordering::Acquire);
        self.ensure_context_current(context)?;
        self.ensure_security_current(security)?;
        let result = (|| {
            self.discovered_space_root_url(space, context)?;
            if space.encrypted || is_vault_path(path) {
                return Err(CloudError::new(
                    ErrorKind::Unsupported,
                    "encrypted directories are unavailable to ordinary DAV operations",
                ));
            }
            let mut chain = Vec::new();
            self.ordinary_ancestor_root_and_last_observed_with_context(
                space,
                path,
                true,
                Some(context),
                None,
                Some(&mut chain),
            )?;
            Ok(chain)
        })();
        self.ensure_context_current(context)?;
        self.ensure_security_current(security)?;
        result
    }

    fn stat_discovered_ordinary_observed_with_context(
        &self,
        space: &CloudSpace,
        path: &str,
        context: RangeReadContext,
        root_observer: Option<&RootObserver<'_>>,
    ) -> Result<RemoteEntry, CloudError> {
        self.stat_discovered_ordinary_and_root_observed_with_context(
            space,
            path,
            context,
            root_observer,
        )
        .map(|(_, entry)| entry)
    }

    fn stat_discovered_ordinary_and_root_observed_with_context(
        &self,
        space: &CloudSpace,
        path: &str,
        context: RangeReadContext,
        root_observer: Option<&RootObserver<'_>>,
    ) -> Result<(RemoteEntry, RemoteEntry), CloudError> {
        let (root, entry) = self.stat_discovered_ordinary_target_observed_with_context(
            space,
            path,
            context,
            root_observer,
            None,
            None,
        )?;
        Ok((
            root,
            entry.ok_or_else(|| invalid("expected a remote entry"))?,
        ))
    }

    /// Inspect a freshly discovered route's root before any descendant.
    /// The callback must accept the root before this call can return a parent.
    pub fn stat_qualified_ordinary_parent_with_context(
        &self,
        space: &CloudSpace,
        path: &str,
        context: RangeReadContext,
        qualify_root: &dyn Fn(&RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<RemoteEntry, CloudError> {
        let (_, entry) = self.stat_discovered_ordinary_target_observed_with_context(
            space,
            path,
            context,
            None,
            Some(qualify_root),
            None,
        )?;
        entry.ok_or_else(|| invalid("expected an ordinary parent"))
    }

    fn stat_discovered_ordinary_target_observed_with_context(
        &self,
        space: &CloudSpace,
        path: &str,
        context: RangeReadContext,
        root_observer: Option<&RootObserver<'_>>,
        qualify_root: Option<&EntryCheck<'_>>,
        check_parent: Option<&EntryCheck<'_>>,
    ) -> Result<(RemoteEntry, Option<RemoteEntry>), CloudError> {
        let _guard = RangeContextGuard::enter(context);
        let security = self.security_generation.load(Ordering::Acquire);
        self.ensure_context_current(context)?;
        self.ensure_security_current(security)?;
        let result = (|| {
            let root_url = self.discovered_space_root_url(space, context)?;
            if space.encrypted {
                return Err(CloudError::new(
                    ErrorKind::Unsupported,
                    "encrypted Spaces are unavailable to ordinary DAV operations",
                ));
            }
            if is_vault_path(path) {
                return Err(CloudError::new(
                    ErrorKind::Unsupported,
                    "encrypted vault folders are unavailable to ordinary DAV operations",
                ));
            }
            let url = append_logical_path(&root_url, path)?;
            let (root, parent) = self.walk_ordinary_ancestors(
                space,
                path,
                false,
                Some(context),
                root_observer,
                None,
                qualify_root,
            )?;
            self.ensure_context_current(context)?;
            self.ensure_security_current(security)?;
            if let Some(check_parent) = check_parent {
                check_parent(&parent)?;
            }
            // Exact root metadata was just read and fully validated by the
            // ordinary ancestor guard. Reuse it only inside this call; another
            // root-before/root-after invocation still performs its own DAV.
            let entry = if path == "/" {
                Some(root.clone())
            } else {
                match self.stat_at_dav(&url, path) {
                    Ok(entry) => Some(entry),
                    Err(error) if check_parent.is_some() && error.kind == ErrorKind::NotFound => {
                        None
                    }
                    Err(error) => return Err(error),
                }
            };
            Ok((root, entry))
        })();
        self.ensure_context_current(context)?;
        self.ensure_security_current(security)?;
        result
    }

    /// Send at most one ordinary MKCOL under an exact recovery root/context.
    /// `Err` means no MKCOL was sent. Once send begins, transport/unknown-status
    /// failures are uncertain. Bare 201 is not an atomic created-ID receipt.
    pub fn mkdir_with_context(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        context: RangeReadContext,
    ) -> Result<DirectoryCreateResponse, CloudError> {
        self.mkdir_with_context_and_cancellation(
            space,
            remote_root_path,
            expected_root_id,
            relative_path,
            context,
            || false,
        )
    }

    /// As `mkdir_with_context`, with the original owner's cancellation probe
    /// checked after metadata admission and immediately before the single send.
    /// Cancellation observed after send starts is uncertain, never a safe retry.
    /// The probe must be local and must not perform network or journal work.
    pub fn mkdir_with_context_and_cancellation(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        context: RangeReadContext,
        is_cancelled: impl Fn() -> bool,
    ) -> Result<DirectoryCreateResponse, CloudError> {
        let _guard = RangeContextGuard::enter(context);
        ensure_not_cancelled(&is_cancelled)?;
        self.ensure_context_current(context)?;
        let path = recovery_target_path(remote_root_path, relative_path)?;
        if path.trim_end_matches('/') == remote_root_path.trim_end_matches('/') {
            return Err(invalid("cannot create a Space root"));
        }
        let url = if remote_root_path == "/" {
            validate_recovery_root_input(remote_root_path, expected_root_id)?;
            ensure_not_cancelled(&is_cancelled)?;
            let (selected, url) = self.transfer_url(space, &path)?;
            // This fresh write-admission walk checks the exact root before
            // any descendant lookup. No observation crosses an SDK call.
            self.ensure_writable_target_with_root_observed(
                &selected,
                &url,
                &path,
                Some(&|_, root| {
                    validate_recovery_root_with_stat(remote_root_path, expected_root_id, || {
                        Ok(root.clone())
                    })?;
                    ensure_not_cancelled(&is_cancelled)
                }),
            )?;
            url
        } else {
            self.validate_recovery_root(space, remote_root_path, expected_root_id)?;
            ensure_not_cancelled(&is_cancelled)?;
            let (selected, url) = self.transfer_url(space, &path)?;
            self.ensure_writable_target(&selected, &url, &path)?;
            url
        };
        self.send_checked_mkcol(&url, context, is_cancelled)
    }

    /// A live nested folder gets one fresh write-admission walk. Validate
    /// the exact route, root and caller-bound parent before asking for the
    /// leaf. Only a missing leaf can proceed. Never accept a caller URL as
    /// the authority for a mutation.
    pub fn mkdir_fresh_nested_with_context(
        &self,
        qualified: &CloudSpace,
        expected_root_id: &str,
        relative_path: &str,
        context: RangeReadContext,
        check_parent: &dyn Fn(&RemoteEntry) -> Result<(), CloudError>,
        is_cancelled: impl Fn() -> bool,
    ) -> Result<DirectoryCreateResponse, CloudError> {
        let _guard = RangeContextGuard::enter(context);
        let security = self.security_generation.load(Ordering::Acquire);
        self.ensure_context_current(context)?;
        ensure_not_cancelled(&is_cancelled)?;
        validate_recovery_root_input("/", expected_root_id)?;
        let path = recovery_target_path("/", relative_path)?;
        let (selected, url) = self.transfer_url(&qualified.id, &path)?;
        if qualified.encrypted
            || !qualified.writable
            || !selected.writable
            || selected.dav_url != qualified.dav_url
            || selected.personal != qualified.personal
        {
            return Err(conflict("directory write route changed"));
        }
        self.ensure_security_current(security)?;
        ensure_not_cancelled(&is_cancelled)?;
        let existing = self.recovery_stat_discovered_directory_child_with_context(
            &selected,
            expected_root_id,
            relative_path,
            context,
            &|parent| {
                ensure_not_cancelled(&is_cancelled)?;
                if parent.path.trim_end_matches('/') != logical_parent(&path).trim_end_matches('/')
                    || !parent.directory
                    || parent.encrypted
                    || !parent.writable
                    || parent.id.is_empty()
                    || parent.id.chars().any(char::is_control)
                {
                    return Err(conflict("directory parent changed"));
                }
                check_parent(parent)
            },
        )?;
        if existing.is_some() {
            return Err(conflict("directory destination already exists"));
        }
        self.ensure_security_current(security)?;
        self.send_checked_mkcol(&url, context, is_cancelled)
    }

    fn send_checked_mkcol(
        &self,
        url: &Url,
        context: RangeReadContext,
        is_cancelled: impl Fn() -> bool,
    ) -> Result<DirectoryCreateResponse, CloudError> {
        self.ensure_context_current(context)?;
        let (request, token) =
            self.request(Method::from_bytes(b"MKCOL").expect("static method"), url)?;
        ensure_not_cancelled(&is_cancelled)?;
        let response = match request.send() {
            Ok(response) => response,
            Err(error) => return Ok(DirectoryCreateResponse::Uncertain(network(error))),
        };
        if let Err(error) = ensure_not_cancelled(&is_cancelled) {
            return Ok(DirectoryCreateResponse::Uncertain(error));
        }
        let status = response.status();
        if status == StatusCode::CREATED {
            return Ok(match self.ensure_context_current(context) {
                Ok(()) => DirectoryCreateResponse::Created,
                Err(error) => DirectoryCreateResponse::Uncertain(error),
            });
        }
        if let Err(error) = self.ensure_context_current(context) {
            return Ok(DirectoryCreateResponse::Uncertain(error));
        }
        let error = if status == StatusCode::METHOD_NOT_ALLOWED {
            conflict("directory destination already exists")
        } else {
            checked(response, &[StatusCode::CREATED], &token)
                .err()
                .unwrap_or_else(|| invalid("unexpected directory create response"))
        };
        Ok(
            if matches!(
                status,
                StatusCode::UNAUTHORIZED
                    | StatusCode::FORBIDDEN
                    | StatusCode::NOT_FOUND
                    | StatusCode::CONFLICT
                    | StatusCode::PRECONDITION_FAILED
                    | StatusCode::METHOD_NOT_ALLOWED
                    | StatusCode::PRECONDITION_REQUIRED
            ) {
                DirectoryCreateResponse::Rejected(error)
            } else {
                DirectoryCreateResponse::Uncertain(error)
            },
        )
    }

    /// Stat one recovered edit target beneath an exact configured remote root.
    /// The root resource ID, relative path, and auth generation are all
    /// revalidated for this request; this API does not accept callback URLs.
    pub fn recovery_stat_with_context(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        context: RangeReadContext,
    ) -> Result<RemoteEntry, CloudError> {
        let _guard = RangeContextGuard::enter(context);
        let path = recovery_target_path(remote_root_path, relative_path)?;
        self.validate_recovery_root(space, remote_root_path, expected_root_id)?;
        let entry = CloudBackend::stat(self, space, &path)?;
        validate_recovery_entry(&entry, &path)?;
        self.validate_recovery_root(space, remote_root_path, expected_root_id)?;
        self.ensure_context_current(context)?;
        Ok(entry)
    }

    /// As `recovery_stat_with_context`, reusing only an immediately preceding
    /// fresh Graph-discovered route from this same client/provider check.
    /// Exact root-before, child and root-after DAV observations all remain.
    pub fn recovery_stat_discovered_space_with_context(
        &self,
        space: &CloudSpace,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        context: RangeReadContext,
    ) -> Result<RemoteEntry, CloudError> {
        let _guard = RangeContextGuard::enter(context);
        let security = self.security_generation.load(Ordering::Acquire);
        self.ensure_context_current(context)?;
        self.ensure_security_current(security)?;
        let result = (|| {
            let path = recovery_target_path(remote_root_path, relative_path)?;
            let check_root = || {
                validate_recovery_root_with_stat(remote_root_path, expected_root_id, || {
                    self.stat_discovered_ordinary_with_context(space, remote_root_path, context)
                })
            };
            let entry = if remote_root_path == "/" {
                validate_recovery_root_input(remote_root_path, expected_root_id)?;
                // Root-before is the actual fresh ancestor observation from
                // this lookup; reject its identity before reading descendants.
                self.stat_discovered_ordinary_observed_with_context(
                    space,
                    &path,
                    context,
                    Some(&|_, root| {
                        validate_recovery_root_with_stat(remote_root_path, expected_root_id, || {
                            Ok(root.clone())
                        })
                    }),
                )?
            } else {
                check_root()?;
                self.stat_discovered_ordinary_with_context(space, &path, context)?
            };
            validate_recovery_entry(&entry, &path)?;
            check_root()?;
            Ok(entry)
        })();
        self.ensure_context_current(context)?;
        self.ensure_security_current(security)?;
        result
    }

    /// Check a nested ordinary directory's exact parent and target in one
    /// fresh Space-root DAV walk. Only a missing target yields `None`.
    /// Root-after still follows a successful target observation.
    pub fn recovery_stat_discovered_directory_child_with_context(
        &self,
        space: &CloudSpace,
        expected_root_id: &str,
        relative_path: &str,
        context: RangeReadContext,
        check_parent: &dyn Fn(&RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<Option<RemoteEntry>, CloudError> {
        self.recovery_stat_nested_child_checked(
            space,
            expected_root_id,
            relative_path,
            context,
            &|_| Ok(()),
            check_parent,
        )
    }

    /// Qualify this walk's root before contacting any descendant. The callback
    /// sees encryption markers and must reject them. The ordinary walk also
    /// rejects them independently. No proof leaves this walk.
    pub fn recovery_stat_nested_child_checked(
        &self,
        space: &CloudSpace,
        expected_root_id: &str,
        relative_path: &str,
        context: RangeReadContext,
        check_root: &dyn Fn(&RemoteEntry) -> Result<(), CloudError>,
        check_parent: &dyn Fn(&RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<Option<RemoteEntry>, CloudError> {
        self.recovery_stat_nested_child_with_route_refresh(
            space,
            expected_root_id,
            relative_path,
            context,
            check_root,
            check_parent,
            None,
        )
    }

    /// A provider can requalify the route after the child observation. The
    /// original endpoint remains authoritative. Only an unchanged, canonical
    /// route can use one fresh root-after response for both validations.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_stat_nested_child_with_route_refresh(
        &self,
        space: &CloudSpace,
        expected_root_id: &str,
        relative_path: &str,
        context: RangeReadContext,
        check_root: &dyn Fn(&RemoteEntry) -> Result<(), CloudError>,
        check_parent: &dyn Fn(&RemoteEntry) -> Result<(), CloudError>,
        refresh_route: Option<&dyn Fn() -> Result<CloudSpace, CloudError>>,
    ) -> Result<Option<RemoteEntry>, CloudError> {
        let _guard = RangeContextGuard::enter(context);
        let security = self.security_generation.load(Ordering::Acquire);
        self.ensure_context_current(context)?;
        self.ensure_security_current(security)?;
        let result = (|| {
            validate_recovery_root_input("/", expected_root_id)?;
            let path = recovery_target_path("/", relative_path)?;
            if !path.trim_start_matches('/').contains('/') {
                return Err(invalid("directory child lookup requires a nested parent"));
            }
            let (_, entry) = self.stat_discovered_ordinary_target_observed_with_context(
                space,
                &path,
                context,
                Some(&|_, root| {
                    validate_recovery_root_with_stat("/", expected_root_id, || Ok(root.clone()))
                }),
                Some(check_root),
                Some(check_parent),
            )?;
            if let Some(entry) = &entry {
                validate_recovery_entry(entry, &path)?;
                if let Some(refresh) = refresh_route {
                    self.ensure_context_current(context)?;
                    self.ensure_security_current(security)?;
                    let current = refresh()?;
                    self.ensure_context_current(context)?;
                    self.ensure_security_current(security)?;
                    let original_url = self.discovered_space_root_url(space, context)?;
                    if current.id != space.id
                        || current.personal != space.personal
                        || !current.writable
                        || current.encrypted
                        || current.dav_url != space.dav_url
                        || append_logical_path(&original_url, "/")? != original_url
                    {
                        return Err(conflict("nested child route changed during refresh"));
                    }
                    let root = self.stat_discovered_space_root_with_context(space, context)?;
                    self.ensure_context_current(context)?;
                    self.ensure_security_current(security)?;
                    check_root(&root)?;
                    validate_recovery_root_with_stat("/", expected_root_id, || Ok(root))?;
                } else {
                    validate_recovery_root_with_stat("/", expected_root_id, || {
                        self.stat_discovered_ordinary_with_context(space, "/", context)
                    })?;
                }
            }
            Ok(entry)
        })();
        self.ensure_context_current(context)?;
        self.ensure_security_current(security)?;
        result
    }

    /// Conditionally upload a bounded recovered edit directly from memory.
    /// No plaintext staging file is created. Root and target identity/version
    /// are checked immediately before the PUT and again afterward. The
    /// client's redirect policy is `none`, and `request` rejects cross-origin
    /// URLs before attaching authorization.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_upload_bytes_with_context(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        expected_resource_id: &str,
        expected_etag: &str,
        expected_size: u64,
        content: &[u8],
        context: RangeReadContext,
    ) -> Result<RemoteEntry, CloudError> {
        if content.len() > MAX_RECOVERY_UPLOAD_BYTES
            || expected_resource_id.is_empty()
            || !is_strong_etag(expected_etag)
            || HeaderValue::from_str(expected_etag).is_err()
        {
            return Err(invalid("recovery upload metadata is invalid"));
        }
        let _guard = RangeContextGuard::enter(context);
        let path = recovery_target_path(remote_root_path, relative_path)?;
        self.validate_recovery_root(space, remote_root_path, expected_root_id)?;
        let before = CloudBackend::stat(self, space, &path)?;
        validate_recovery_entry(&before, &path)?;
        if before.id != expected_resource_id
            || before.etag != expected_etag
            || before.size != expected_size
            || !before.writable
        {
            return Err(conflict(
                "recovery target changed before conditional upload",
            ));
        }
        let (selected, url) = self.transfer_url(space, &path)?;
        self.ensure_writable_target(&selected, &url, &path)?;
        let (request, token) = self.request_async(Method::PUT, &url)?;
        let budget = self.transfer_budget.clone();
        let cancellation = budget.cancellation();
        let watchdog_cancellation = cancellation.clone();
        let watchdog_generation = self.context_generation_fence();
        let body_generation = self.context_generation_fence();
        let expected_generation = context.token_generation;
        let total_timeout = transfer_timeout_for_context(
            context,
            &budget,
            TransferDirection::Upload,
            content.len() as u64,
        )?;
        let content_size = content.len() as u64;
        let content = content.to_vec();
        let upload_result = async_body::run_body_operation_cancellable(
            &self.body_runtime,
            self.body_idle_timeout,
            total_timeout,
            || {
                watchdog_cancellation.is_cancelled()
                    || !watchdog_generation.matches(expected_generation)
            },
            move |progress| async move {
                let body = async_body::budgeted_upload_stream(
                    tokio::io::BufReader::new(io::Cursor::new(content)),
                    content_size,
                    budget,
                    move || {
                        cancellation.is_cancelled() || !body_generation.matches(expected_generation)
                    },
                    progress,
                );
                let response = request
                    .header(CONTENT_LENGTH, content_size)
                    .header(CONTENT_TYPE, "application/octet-stream")
                    .header(IF_MATCH, expected_etag)
                    .timeout(total_timeout)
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
        if let Err(error) = upload_result {
            self.ensure_context_current(context)?;
            return Err(error);
        }
        self.validate_recovery_root(space, remote_root_path, expected_root_id)?;
        let after = CloudBackend::stat(self, space, &path)?;
        validate_recovery_entry(&after, &path)?;
        if after.id != expected_resource_id
            || !is_strong_etag(&after.etag)
            || after.size != content_size
        {
            return Err(conflict("recovery upload could not be verified"));
        }
        self.ensure_context_current(context)?;
        Ok(after)
    }

    /// Read back one exact target into a bounded in-memory buffer and verify
    /// the same root/resource/revision before returning it to the caller.
    #[allow(clippy::too_many_arguments)]
    pub fn recovery_read_bytes_with_context(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
        relative_path: &str,
        expected_resource_id: &str,
        expected_etag: &str,
        max_bytes: usize,
        context: RangeReadContext,
    ) -> Result<(RemoteEntry, Zeroizing<Vec<u8>>), CloudError> {
        if max_bytes > MAX_RECOVERY_UPLOAD_BYTES
            || expected_resource_id.is_empty()
            || !is_strong_etag(expected_etag)
            || HeaderValue::from_str(expected_etag).is_err()
        {
            return Err(invalid("recovery read metadata is invalid"));
        }
        let _guard = RangeContextGuard::enter(context);
        let path = recovery_target_path(remote_root_path, relative_path)?;
        self.validate_recovery_root(space, remote_root_path, expected_root_id)?;
        let before = CloudBackend::stat(self, space, &path)?;
        validate_recovery_entry(&before, &path)?;
        if before.id != expected_resource_id || before.etag != expected_etag {
            return Err(conflict("recovery target changed before readback"));
        }
        if before.size > max_bytes as u64 {
            return Err(invalid("recovery readback exceeds its byte limit"));
        }
        let (_, url) = self.transfer_url(space, &path)?;
        let (request, token) = self.request_async(Method::GET, &url)?;
        let budget = self.transfer_budget.clone();
        let total_timeout = transfer_timeout_for_context(
            context,
            &budget,
            TransferDirection::Download,
            before.size,
        )?;
        let cancellation = budget.cancellation();
        let watchdog_cancellation = cancellation.clone();
        let watchdog_generation = self.context_generation_fence();
        let body_generation = self.context_generation_fence();
        let expected_generation = context.token_generation;
        let expected_etag_owned = expected_etag.to_owned();
        let expected_size = before.size;
        let read_result = async_body::run_body_operation_cancellable(
            &self.body_runtime,
            self.body_idle_timeout,
            total_timeout,
            || {
                watchdog_cancellation.is_cancelled()
                    || !watchdog_generation.matches(expected_generation)
            },
            move |progress| async move {
                let response = request
                    .header(IF_MATCH, expected_etag_owned.as_str())
                    .timeout(total_timeout)
                    .send()
                    .await
                    .map_err(network)?;
                let mut response = checked_async(response, &[StatusCode::OK], &token)?;
                let advertised = response
                    .content_length()
                    .ok_or_else(|| invalid("recovery readback omitted Content-Length"))?;
                if advertised != expected_size || advertised > max_bytes as u64 {
                    return Err(conflict("recovery readback size changed"));
                }
                let response_etag = response
                    .headers()
                    .get(ETAG)
                    .and_then(|value| value.to_str().ok())
                    .ok_or_else(|| invalid("recovery readback omitted its entity tag"))?;
                if response_etag != expected_etag_owned {
                    return Err(conflict("recovery readback revision changed"));
                }
                let mut output = async_body::VecAsyncWriter::default();
                let copied = async_body::copy_response_body(
                    &mut response,
                    &mut output,
                    max_bytes as u64,
                    &budget,
                    || !body_generation.matches(expected_generation),
                    &progress,
                )
                .await?;
                if copied != advertised {
                    return Err(invalid("recovery readback body length is inconsistent"));
                }
                Ok(output.into_inner())
            },
        );
        let bytes = match read_result {
            Ok(bytes) => bytes,
            Err(error) => {
                self.ensure_context_current(context)?;
                return Err(error);
            }
        };
        let bytes = bytes;
        if bytes.len() as u64 != before.size {
            return Err(invalid("recovery readback body length is inconsistent"));
        }
        self.validate_recovery_root(space, remote_root_path, expected_root_id)?;
        let after = CloudBackend::stat(self, space, &path)?;
        validate_recovery_entry(&after, &path)?;
        if after.id != expected_resource_id
            || !is_strong_etag(&after.etag)
            || after.size != before.size
        {
            return Err(conflict("recovery target changed during readback"));
        }
        self.ensure_context_current(context)?;
        Ok((after, bytes))
    }

    fn validate_recovery_root(
        &self,
        space: &str,
        remote_root_path: &str,
        expected_root_id: &str,
    ) -> Result<(), CloudError> {
        validate_recovery_root_with_stat(remote_root_path, expected_root_id, || {
            CloudBackend::stat(self, space, remote_root_path)
        })
    }

    fn ensure_context_current(&self, context: RangeReadContext) -> Result<(), CloudError> {
        if context.remaining().is_err()
            || !self.provider_generation_is_current(context.token_generation)
        {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed or expired",
            ));
        }
        Ok(())
    }

    fn ensure_security_current(&self, expected: u64) -> Result<(), CloudError> {
        if self.security_generation.load(Ordering::Acquire) != expected {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider security changed",
            ));
        }
        Ok(())
    }

    fn discovered_space_root_url(
        &self,
        space: &CloudSpace,
        context: RangeReadContext,
    ) -> Result<Url, CloudError> {
        if !self.provider_generation_is_current(context.token_generation)
            || space.id.is_empty()
            || space.id.len() > MAX_DAV_ENTRY
            || space.id.chars().any(char::is_control)
        {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation or Space identity is invalid",
            ));
        }
        let root_url =
            Url::parse(&space.dav_url).map_err(|_| invalid("Graph drive WebDAV URL is invalid"))?;
        validate_server(&root_url)?;
        if !same_origin(&self.server, &root_url)
            || !root_url.username().is_empty()
            || root_url.password().is_some()
            || root_url.query().is_some()
            || root_url.fragment().is_some()
        {
            return Err(invalid(
                "Graph drive WebDAV URL is outside the configured origin",
            ));
        }
        Ok(root_url)
    }

    /// Inspect the root of a Space returned by this client's immediately
    /// preceding `spaces_with_context` call. This metadata-only operation
    /// deliberately returns encryption markers instead of routing through
    /// ordinary plaintext DAV guards, so a trusted provider can exclude an
    /// encrypted Space without ever listing its contents.
    pub fn stat_discovered_space_root_with_context(
        &self,
        space: &CloudSpace,
        context: RangeReadContext,
    ) -> Result<RemoteEntry, CloudError> {
        let _guard = RangeContextGuard::enter(context);
        let root_url = self.discovered_space_root_url(space, context)?;
        let mut found = None;
        self.propfind_with_context(
            &root_url,
            "0",
            "/",
            &mut |entry| {
                if found.is_some() {
                    return Err(invalid("Space root inspection returned multiple entries"));
                }
                if !entry.path.trim_end_matches('/').is_empty() {
                    return Err(invalid("Space root inspection returned a different path"));
                }
                found = Some(entry);
                Ok(())
            },
            Some(context),
        )?;
        let root = found
            .ok_or_else(|| CloudError::new(ErrorKind::NotFound, "Space root was not found"))?;
        if !root.directory || root.id.is_empty() || root.id.chars().any(char::is_control) {
            return Err(invalid("Space root identity is invalid"));
        }
        if !self.provider_generation_is_current(context.token_generation) {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        Ok(root)
    }

    /// Verify the authenticated identity at Graph's fixed same-origin /me route.
    pub fn current_user_id(&self) -> Result<String, CloudError> {
        let url = self
            .server
            .join("graph/v1.0/me")
            .map_err(|_| invalid("Graph identity endpoint is invalid"))?;
        let payload: Value = serde_json::from_slice(&self.graph_get_with_context(&url, None)?)
            .map_err(|_| invalid("Graph identity response is invalid"))?;
        let id = payload
            .get("id")
            .and_then(Value::as_str)
            .filter(|id| {
                !id.trim().is_empty() && id.len() <= 16_384 && !id.chars().any(char::is_control)
            })
            .ok_or_else(|| invalid("Graph identity response has no usable user ID"))?;
        Ok(id.to_owned())
    }

    /// Discover the authenticated account's Spaces under one deadline and
    /// bearer generation. Provider namespace construction uses this to bind
    /// Personal and Spaces routes to a verified account identity.
    pub fn spaces_with_context(
        &self,
        context: RangeReadContext,
    ) -> Result<Vec<CloudSpace>, CloudError> {
        self.spaces_with_context_limited(context, MAX_ENTRIES)
    }

    /// As above, with a caller-selected smaller response cap for bounded
    /// provider namespace construction.
    pub fn spaces_with_context_limited(
        &self,
        context: RangeReadContext,
        max_spaces: usize,
    ) -> Result<Vec<CloudSpace>, CloudError> {
        if max_spaces == 0 || max_spaces > MAX_ENTRIES {
            return Err(invalid("Space discovery limit is invalid"));
        }
        let _guard = RangeContextGuard::enter(context);
        let spaces = self.discover_spaces(Some(context), max_spaces)?;
        if !self.provider_generation_is_current(context.token_generation) {
            return Err(CloudError::new(
                ErrorKind::Unauthorized,
                "authenticated provider generation changed",
            ));
        }
        Ok(spaces)
    }

    fn discover_spaces(
        &self,
        context: Option<RangeReadContext>,
        max_spaces: usize,
    ) -> Result<Vec<CloudSpace>, CloudError> {
        let start = self
            .server
            .join("graph/v1.0/me/drives")
            .map_err(|_| invalid("Graph endpoint is invalid"))?;
        let mut next = Some(start.clone());
        let mut visited = std::collections::HashSet::new();
        let mut ids = std::collections::HashSet::new();
        let mut result = Vec::new();
        while let Some(url) = next.take() {
            if !same_origin(&start, &url)
                || !visited.insert(url.as_str().to_owned())
                || visited.len() > MAX_PAGES
            {
                return Err(invalid("Graph pagination is invalid or exceeds its limit"));
            }
            let payload: Value =
                serde_json::from_slice(&self.graph_get_with_context(&url, context)?)
                    .map_err(|_| invalid("Graph response is invalid JSON"))?;
            let records = payload
                .get("value")
                .and_then(Value::as_array)
                .ok_or_else(|| invalid("Graph response has no drive list"))?;
            for record in records {
                let id = required_string(record, "id")?;
                if !ids.insert(id.clone()) || ids.len() > max_spaces {
                    return Err(invalid(
                        "Graph drive list contains duplicate IDs or exceeds its limit",
                    ));
                }
                let name = required_string(record, "name")?;
                let drive_type = record
                    .get("driveType")
                    .and_then(Value::as_str)
                    .unwrap_or("project");
                let root = record
                    .get("root")
                    .and_then(Value::as_object)
                    .ok_or_else(|| invalid("Graph drive root is missing"))?;
                let dav_url = root
                    .get("webDavUrl")
                    .and_then(Value::as_str)
                    .ok_or_else(|| invalid("Graph drive WebDAV URL is missing"))?;
                let dav_url = Url::parse(dav_url)
                    .map_err(|_| invalid("Graph drive WebDAV URL is invalid"))?;
                validate_server(&dav_url)?;
                if !same_origin(&self.server, &dav_url) {
                    return Err(invalid(
                        "Graph drive WebDAV URL is outside the configured origin",
                    ));
                }
                let permission_value = root
                    .get("permissions")
                    .or_else(|| root.get("@libre.graph.permissions"))
                    .or_else(|| record.get("@libre.graph.permissions"));
                let encrypted = record
                    .get("@libre.graph.contentType")
                    .and_then(Value::as_str)
                    .is_some_and(is_vault_content_type)
                    || root
                        .get("@libre.graph.contentType")
                        .and_then(Value::as_str)
                        .is_some_and(is_vault_content_type)
                    || record
                        .get("@libre.graph.encrypted")
                        .and_then(Value::as_bool)
                        == Some(true)
                    || root.get("@libre.graph.encrypted").and_then(Value::as_bool) == Some(true)
                    || record.get("encrypted").and_then(Value::as_bool) == Some(true)
                    || root.get("encrypted").and_then(Value::as_bool) == Some(true)
                    || root
                        .get("contentType")
                        .and_then(Value::as_str)
                        .is_some_and(is_vault_content_type)
                    || record
                        .get("contentType")
                        .and_then(Value::as_str)
                        .is_some_and(is_vault_content_type)
                    || is_vault_name(&name);
                result.push(CloudSpace {
                    id,
                    name: name.clone(),
                    dav_url: dav_url.to_string(),
                    personal: drive_type == "personal",
                    writable: permission_value
                        .map(graph_permissions_writable)
                        .unwrap_or(true),
                    encrypted,
                });
            }
            if let Some(link) = payload.get("@odata.nextLink").and_then(Value::as_str) {
                let url = url
                    .join(link)
                    .map_err(|_| invalid("Graph pagination link is invalid"))?;
                if !same_origin(&start, &url) {
                    return Err(invalid(
                        "Graph pagination link leaves the configured origin",
                    ));
                }
                next = Some(url);
            }
        }
        if !result.iter().any(|space| space.personal) {
            return Err(invalid("Graph response did not include the personal drive"));
        }
        result.sort_by(|a, b| {
            a.personal
                .cmp(&b.personal)
                .reverse()
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
                .then_with(|| a.id.cmp(&b.id))
        });
        Ok(result)
    }
}

impl OpenCloudClient {
    fn check_transfer_root(
        &self,
        selected: &CloudSpace,
        path: &str,
        expected_root: Option<&str>,
    ) -> Result<(), CloudError> {
        let actual = self.ensure_plain_ancestors_with_context(selected, path, false, None)?;
        if expected_root.is_some_and(|expected| expected != actual) {
            return Err(conflict(
                "Space root changed before transfer; local bytes were preserved",
            ));
        }
        Ok(())
    }
    fn root_write_condition(
        &self,
        selected: &CloudSpace,
        path: &str,
        expected_root: &str,
    ) -> Result<String, CloudError> {
        let root = self.ordinary_ancestor_root_entry_with_context(selected, path, false, None)?;
        if root.id != expected_root {
            return Err(conflict(
                "Space root changed before transfer; local bytes were preserved",
            ));
        }
        self.tagged_root_write_condition(selected, &root)
    }

    #[allow(clippy::too_many_arguments)]
    fn scheduled_create_metadata(
        &self,
        space: &str,
        path: &str,
        expected_root: Option<&str>,
        expected_parent: Option<&str>,
        observe_target: bool,
        is_current: &dyn Fn() -> bool,
        provider: Option<&FreshCreateChecks<'_>>,
        mut before_parent: impl FnMut() -> Result<(), CloudError>,
    ) -> Result<OrdinaryCreateMetadata, CloudError> {
        validate_logical_path(path)?;
        if path == "/" || path.ends_with('/') || is_vault_path(path) {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "ordinary create path is invalid or encrypted",
            ));
        }
        let parts: Vec<_> = path.split('/').filter(|part| !part.is_empty()).collect();
        if parts.len() > MAX_VAULT_GUARD_DEPTH {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "remote path exceeds the vault metadata guard depth limit",
            ));
        }

        let operation = self.operation_context()?;
        let context = operation.context;
        // The original range deadline and generation remain installed throughout.
        // A later file must not hold refresh admission while waiting for an
        // earlier writer that may itself need admission. Drop the range guard
        // before the final permit, as in BoundedOperationContext.
        let mut permit = Some(operation._permit);
        let _range = operation._context;
        let security = self.security_generation.load(Ordering::Acquire);
        let mut enter_turn = || -> Result<(), CloudError> {
            if provider.is_none() {
                return before_parent();
            }
            drop(permit.take());
            before_parent()?;
            permit = Some(self.bounded_operation_admission.enter(context.deadline)?);
            self.ensure_security_current(security)?;
            self.ensure_context_current(context)
        };
        let check_current = || {
            if !is_current() {
                return Err(CloudError::new(
                    ErrorKind::Conflict,
                    "create context changed",
                ));
            }
            self.ensure_context_current(context)
        };
        check_current()?;
        // Both validators see this exact fresh response. Only the SDK
        // selects the DAV endpoint. No caller-supplied route or cached proof.
        let (selected, _) = if let Some(checks) = provider {
            let spaces = self
                .spaces_with_context_limited(context, checks.max_spaces)
                .inspect_err(|error| (checks.reject)(error))?;
            check_current()?;
            (checks.check_spaces)(&spaces, context).inspect_err(|error| (checks.reject)(error))?;
            check_current()?;
            self.resolve_from_discovery(space, path, spaces)?
        } else {
            self.resolve_dav_with_context(space, path, Some(context))?
        };
        check_current()?;
        if selected.encrypted {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "encrypted Spaces are unavailable to ordinary DAV operations",
            ));
        }
        if !selected.writable {
            return Err(CloudError::new(
                ErrorKind::Forbidden,
                "OpenCloud Space is read only",
            ));
        }
        let root_url =
            Url::parse(&selected.dav_url).map_err(|_| invalid("space DAV URL is invalid"))?;
        if !same_origin(&self.server, &root_url)
            || root_url.query().is_some()
            || root_url.fragment().is_some()
        {
            return Err(invalid("Space DAV URL is outside the configured origin"));
        }

        // A direct child needs the write slot before observing the root.
        // For deeper paths only discovery and the Space root may overlap.
        // A preceding sibling PUT can change every directory below the root.
        if parts.len() == 1 {
            enter_turn()?;
            check_current()?;
        }
        let canonical = append_logical_path(&root_url, "/")?;
        let root = if let Some(checks) = provider {
            let inspected = self
                .stat_discovered_space_root_with_context(&selected, context)
                .inspect_err(|error| (checks.reject)(error))?;
            (checks.check_root)(&inspected).inspect_err(|error| (checks.reject)(error))?;
            check_current()?;
            if root_url == canonical {
                inspected
            } else {
                self.stat_at_dav(&canonical, "/")?
            }
        } else {
            self.stat_at_dav(&canonical, "/")?
        };
        check_current()?;
        validate_ordinary_create_directory(&root, "/")?;
        if expected_root.is_some_and(|expected| root.id != expected) {
            return Err(conflict("Space root identity changed"));
        }

        let mut ancestors = Vec::with_capacity(parts.len().saturating_sub(1));
        let mut logical_parent = String::new();
        if parts.len() > 1 {
            enter_turn()?;
        }
        for part in parts.iter().take(parts.len().saturating_sub(1)) {
            check_current()?;
            logical_parent.push('/');
            logical_parent.push_str(part);
            let ancestor = self.stat_at_dav(
                &append_logical_path(&root_url, &logical_parent)?,
                &logical_parent,
            )?;
            check_current()?;
            validate_ordinary_create_directory(&ancestor, &logical_parent)?;
            ancestors.push(ancestor);
        }
        let actual_parent_id = ancestors
            .last()
            .map(|entry| entry.id.as_str())
            .unwrap_or(root.id.as_str());
        if expected_parent.is_some_and(|expected| expected != actual_parent_id) {
            return Err(conflict("create parent identity, revision or role changed"));
        }

        let target = if observe_target {
            check_current()?;
            match self.stat_at_dav(&append_logical_path(&root_url, path)?, path) {
                Ok(entry) => Some(entry),
                Err(error) if error.kind == ErrorKind::NotFound => None,
                Err(error) => return Err(error),
            }
        } else {
            None
        };
        check_current()?;
        Ok(OrdinaryCreateMetadata {
            space: selected,
            root,
            ancestors,
            target,
        })
    }

    fn root_write_condition_after_observation(
        &self,
        selected: &CloudSpace,
        observed_root: &RemoteEntry,
        expected_root: &str,
    ) -> Result<String, CloudError> {
        if observed_root.id != expected_root {
            return Err(conflict(
                "Space root changed before transfer; local bytes were preserved",
            ));
        }
        // The ordered ordinary parent chain was just checked in this same
        // preparation. Refresh only the root for the late tagged condition;
        // never carry this observation across an operation or into postflight.
        let root = self.ordinary_ancestor_root_entry_with_context(selected, "/", false, None)?;
        if root.id != observed_root.id {
            return Err(conflict(
                "Space root changed before transfer; local bytes were preserved",
            ));
        }
        self.tagged_root_write_condition(selected, &root)
    }

    fn tagged_root_write_condition(
        &self,
        selected: &CloudSpace,
        root: &RemoteEntry,
    ) -> Result<String, CloudError> {
        let etag = root.etag.as_bytes();
        if etag.len() < 2
            || etag.len() > 4096
            || etag[0] != b'"'
            || etag[etag.len() - 1] != b'"'
            || etag[1..etag.len() - 1]
                .iter()
                .any(|byte| *byte < 0x21 || *byte > 0x7e || *byte == b'"')
        {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "Space root has no strong revision for conditional creation; local bytes were preserved",
            ));
        }
        let root_url =
            Url::parse(&selected.dav_url).map_err(|_| invalid("space DAV URL is invalid"))?;
        if !same_origin(&self.server, &root_url)
            || root_url.query().is_some()
            || root_url.fragment().is_some()
        {
            return Err(invalid(
                "Space root URL cannot be used for a conditional creation",
            ));
        }
        // Express the root revision as an RFC 4918 tagged If condition. This
        // header alone does not establish atomic root/leaf preconditions; the
        // supported server's create-only contract needs separate qualification.
        Ok(format!("<{}> ([{}])", root_url, root.etag))
    }

    fn mkdir_and_confirm_observation(
        &self,
        space: &str,
        path: &str,
        preflight: &dyn Fn(&CloudSpace, &RemoteEntry) -> Result<(), CloudError>,
        observe_empty: bool,
    ) -> Result<(RemoteEntry, bool), CloudError> {
        let operation = self.operation_context()?;
        let context = operation.context;
        self.ensure_context_current(context)?;
        let (selected, url) = self.resolve_dav_with_context(space, path, Some(context))?;
        self.ensure_context_current(context)?;
        let (_, root) = self.ensure_writable_target_with_root(&selected, &url, path)?;
        preflight(&selected, &root)?;
        self.ensure_context_current(context)?;

        let (request, token) = self.request_with_context(
            Method::from_bytes(b"MKCOL").expect("static method"),
            &url,
            Some(context),
        )?;
        let response = request.send().map_err(network)?;
        checked(response, &[StatusCode::CREATED], &token)?;

        #[cfg(target_os = "linux")]
        {
            // One exact post-create observation supplies the published directory.
            // A complete empty view may additionally grant the short provider hint;
            // it is not authority for a later mutation.
            let (verified, observed_empty) = if observe_empty {
                self.created_directory_view(&url, path, context)?
            } else {
                (self.stat_at_dav(&url, path)?, false)
            };
            validate_ordinary_create_directory(&verified, path)?;
            self.confirm_operation_root(&selected, path, &root.id, context)?;
            Ok((verified, observed_empty))
        }
        #[cfg(not(target_os = "linux"))]
        {
            self.confirm_operation_root(&selected, path, &root.id, context)?;
            let first = self.stat_at_dav(&url, path)?;
            let (verified, observed_empty) = if observe_empty && first.directory && !first.encrypted
            {
                self.created_directory_view(&url, path, context)?
            } else {
                (self.stat_at_dav(&url, path)?, false)
            };
            self.confirm_operation_root(&selected, path, &root.id, context)?;
            if !first.directory
                || !verified.directory
                || first.id.is_empty()
                || first.id != verified.id
                || first.etag != verified.etag
            {
                return Err(invalid("created directory could not be verified"));
            }
            Ok((verified, observed_empty))
        }
    }

    fn created_directory_view(
        &self,
        url: &Url,
        path: &str,
        context: RangeReadContext,
    ) -> Result<(RemoteEntry, bool), CloudError> {
        let listing = self.ordinary_directory_empty_view(url, path, context);
        self.ensure_context_current(context)?;
        match listing {
            Ok(view) => Ok(view),
            // The optional view grants no authority. Use an exact observation
            // without a hint if that read-only view is unavailable;
            // never repeat MKCOL or accept an incomplete empty listing.
            Err(_) => self.stat_at_dav(url, path).map(|entry| (entry, false)),
        }
    }

    fn ordinary_directory_empty_view(
        &self,
        url: &Url,
        path: &str,
        context: RangeReadContext,
    ) -> Result<(RemoteEntry, bool), CloudError> {
        let mut parent = None;
        let mut has_children = false;
        let scope = path.trim_end_matches('/');
        let listing = self
            .propfind_with_context(
                url,
                "1",
                path,
                &mut |entry| {
                    if entry.path.trim_end_matches('/') == scope {
                        if parent.replace(entry).is_some() {
                            return Err(invalid(
                                "ordinary directory view returned multiple self entries",
                            ));
                        }
                    } else if is_direct_child(scope, &entry.path) {
                        has_children = true;
                    } else {
                        return Err(invalid(
                            "ordinary directory view returned an unrelated entry",
                        ));
                    }
                    Ok(())
                },
                Some(context),
            )
            .and_then(|()| {
                parent.ok_or_else(|| invalid("ordinary directory view omitted self metadata"))
            });
        self.ensure_context_current(context)?;
        let entry = listing?;
        let empty = !has_children
            && entry.directory
            && !entry.encrypted
            && !entry.id.is_empty()
            && !entry.id.chars().any(char::is_control);
        Ok((entry, empty))
    }

    fn stat_at_dav(&self, url: &Url, path: &str) -> Result<RemoteEntry, CloudError> {
        let mut found = None;
        self.propfind(url, "0", path, &mut |entry| {
            if found.is_some() {
                return Err(invalid("DAV stat returned multiple entries"));
            }
            found = Some(entry);
            Ok(())
        })?;
        let entry = found
            .ok_or_else(|| CloudError::new(ErrorKind::NotFound, "remote item was not found"))?;
        if entry.path.trim_end_matches('/') != path.trim_end_matches('/') {
            return Err(invalid(
                "DAV stat returned an item other than the requested path",
            ));
        }
        Ok(entry)
    }
    fn download_with_root(
        &self,
        space: &str,
        path: &str,
        expected_etag: Option<&str>,
        destination: &Path,
        expected_root: Option<&str>,
    ) -> Result<RemoteEntry, CloudError> {
        self.download_with_root_cancellation(
            space,
            path,
            expected_etag,
            destination,
            expected_root,
            None,
        )
    }

    fn download_with_root_cancellation(
        &self,
        space: &str,
        path: &str,
        expected_etag: Option<&str>,
        destination: &Path,
        expected_root: Option<&str>,
        operation: Option<&OperationCancellation>,
    ) -> Result<RemoteEntry, CloudError> {
        ensure_operation_active(operation)?;
        let (mut selected, url) = self.transfer_url(space, path)?;
        ensure_operation_active(operation)?;
        if let Some(root) = expected_root {
            selected.dav_url = self
                .validate_identity_addressed_root(&selected, root)?
                .to_string();
        }
        ensure_operation_active(operation)?;
        let before = read_transfer_metadata(operation, "Download initial metadata", || {
            if expected_root.is_some() {
                self.check_transfer_root(&selected, path, expected_root)?;
                self.stat_at_dav(&url, path)
            } else {
                self.stat(space, path)
            }
        })?;
        ensure_operation_active(operation)?;
        if before.encrypted {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "encrypted remote content cannot be downloaded as plaintext",
            ));
        }
        if let Some(expected) = expected_etag {
            if expected != before.etag {
                return Err(conflict("remote item changed before download"));
            }
        }
        let (mut request, token) = self.request_async(Method::GET, &url)?;
        if let Some(etag) = expected_etag {
            request = request.header(IF_MATCH, etag);
        }
        let parent = destination
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        let mut staged = NamedTempFile::new_in(parent).map_err(io_error)?;
        let output = staged.as_file().try_clone().map_err(io_error)?;
        let budget = self.transfer_budget.clone();
        let cancellation = budget.cancellation();
        let watchdog_cancellation = cancellation.clone();
        let body_operation = operation.cloned();
        let expected_size = before.size;
        let total_timeout =
            transfer_timeout_with_budget(&budget, TransferDirection::Download, expected_size);
        let copied = async_body::run_body_operation_cancellable(
            &self.body_runtime,
            self.body_idle_timeout,
            total_timeout,
            || {
                watchdog_cancellation.is_cancelled()
                    || operation.is_some_and(OperationCancellation::is_cancelled)
            },
            move |progress| async move {
                ensure_operation_active(body_operation.as_ref())?;
                let response = request
                    .timeout(total_timeout)
                    .send()
                    .await
                    .map_err(network)?;
                let mut response = checked_async(response, &[StatusCode::OK], &token)?;
                let advertised = response
                    .content_length()
                    .ok_or_else(|| invalid("download response omitted Content-Length"))?;
                if advertised != expected_size {
                    return Err(conflict("download size changed during transfer"));
                }
                let mut output = tokio::fs::File::from_std(output);
                let copied = async_body::copy_response_body(
                    &mut response,
                    &mut output,
                    expected_size,
                    &budget,
                    || {
                        cancellation.is_cancelled()
                            || body_operation
                                .as_ref()
                                .is_some_and(OperationCancellation::is_cancelled)
                    },
                    &progress,
                )
                .await?;
                use tokio::io::AsyncWriteExt;
                output.flush().await.map_err(io_error)?;
                output.sync_all().await.map_err(io_error)?;
                if copied != advertised {
                    return Err(invalid("download size did not match Content-Length"));
                }
                Ok(copied)
            },
        )?;
        ensure_operation_active(operation)?;
        if copied != expected_size {
            return Err(invalid("download size did not match Content-Length"));
        }
        staged.as_file_mut().flush().map_err(io_error)?;
        staged.as_file().sync_all().map_err(io_error)?;

        // Keep the caller's destination intact until the server confirms the
        // same revision is still present after the complete body is staged.
        ensure_operation_active(operation)?;
        let after = read_transfer_metadata(operation, "Download final metadata", || {
            if expected_root.is_some() {
                self.check_transfer_root(&selected, path, expected_root)?;
                self.stat_at_dav(&url, path)
            } else {
                self.stat(space, path)
            }
        })?;
        ensure_operation_active(operation)?;
        if after.etag != before.etag || after.size != copied {
            return Err(conflict("remote item changed during download"));
        }
        staged
            .persist(destination)
            .map_err(|error| io_error(error.error))?;
        Ok(after)
    }

    fn verify_download_with_cancellation(
        &self,
        space: &str,
        path: &str,
        expected: &RemoteEntry,
        expected_sha256: &str,
        expected_root: Option<&str>,
        operation: &OperationCancellation,
    ) -> Result<RemoteEntry, CloudError> {
        let security_generation = self.security_generation.load(Ordering::Acquire);
        if expected.path != path
            || expected.id.is_empty()
            || expected.id.len() > MAX_DAV_ENTRY
            || expected.id.chars().any(char::is_control)
            || expected.directory
            || expected.encrypted
            || !expected.writable
            || !is_strong_etag(&expected.etag)
            || HeaderValue::from_str(&expected.etag).is_err()
            || expected_sha256.len() != 64
            || !expected_sha256
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        {
            return Err(invalid("readback expectation is invalid"));
        }
        let mut digest = [0u8; 32];
        for (index, byte) in digest.iter_mut().enumerate() {
            *byte = u8::from_str_radix(&expected_sha256[index * 2..index * 2 + 2], 16)
                .map_err(|_| invalid("readback digest is invalid"))?;
        }
        let budget = self.transfer_budget.clone();
        let cancellation = budget.cancellation();
        let total_timeout =
            transfer_timeout_with_budget(&budget, TransferDirection::Download, expected.size);
        let inherited_context = ACTIVE_RANGE_CONTEXT.with(Cell::get);
        let body_context = inherited_context.unwrap_or(RangeReadContext {
            deadline: Instant::now() + total_timeout,
            token_generation: self.provider_context_generation(),
        });
        let metadata_active = |context| {
            ensure_operation_active(Some(operation))?;
            self.ensure_security_current(security_generation)?;
            self.ensure_context_current(context)?;
            ensure_not_cancelled(&|| cancellation.is_cancelled() || budget.is_paused())
        };
        // Folder pairs have no caller-supplied root lease. Rediscover their
        // route and bind the observed root for this GET only. Never substitute
        // that observation for a caller's explicit root.
        let pair_root = std::cell::OnceCell::new();
        let observe = |selected: &CloudSpace, url: &Url, context| {
            metadata_active(context)?;
            if let Some(root) = expected_root {
                self.check_transfer_root(selected, path, Some(root))?;
            } else {
                let (fresh, route) = self.transfer_url(space, path)?;
                if route != *url || !fresh.writable || fresh.id != selected.id {
                    return Err(conflict("folder pair route or permissions changed"));
                }
                metadata_active(context)?;
                let root =
                    self.ensure_plain_ancestors_with_context(&fresh, path, false, Some(context))?;
                if pair_root.get_or_init(|| root.clone()) != &root {
                    return Err(conflict("folder pair root changed during readback"));
                }
            }
            metadata_active(context)?;
            let entry = self.stat_at_dav(url, path)?;
            metadata_active(context)?;
            validate_range_identity(&entry, &expected.id, &expected.etag, expected.size)?;
            if entry.path != expected.path || entry.directory || entry.encrypted || !entry.writable
            {
                return Err(conflict("readback identity or role changed"));
            }
            Ok(entry)
        };
        let (selected, url, request, token) = {
            let preparation = self.operation_context()?;
            let context = RangeReadContext {
                deadline: preparation.context.deadline.min(body_context.deadline),
                ..preparation.context
            };
            let _context = RangeContextGuard::enter(context);
            metadata_active(context)?;
            let (mut selected, url) = self.transfer_url(space, path)?;
            metadata_active(context)?;
            if !selected.writable {
                return Err(CloudError::new(
                    ErrorKind::Forbidden,
                    "OpenCloud Space is read only",
                ));
            }
            if let Some(root) = expected_root {
                selected.dav_url = self
                    .validate_identity_addressed_root(&selected, root)?
                    .to_string();
            }
            // Admission remains closed through exact metadata verification and
            // request construction, but never across the content body.
            read_transfer_metadata(Some(operation), "Readback initial metadata", || {
                observe(&selected, &url, context)
            })?;
            metadata_active(context)?;
            let (request, token) =
                self.request_async_with_context(Method::GET, &url, Some(context))?;
            metadata_active(context)?;
            (selected, url, request, token)
        };
        let active = || {
            ensure_operation_active(Some(operation))?;
            self.ensure_security_current(security_generation)?;
            body_context.remaining()?;
            if let Some(context) = inherited_context {
                // An explicit opaque/range lease retains its original strict
                // credential generation. Only ordinary transfer bodies relax
                // benign rotation, never those externally admitted leases.
                self.ensure_context_current(context)?;
            }
            ensure_not_cancelled(&|| cancellation.is_cancelled() || budget.is_paused())
        };
        active()?;
        let timeout = transfer_timeout_for_context(
            body_context,
            &budget,
            TransferDirection::Download,
            expected.size,
        )?;
        let body_budget = budget.clone();
        let body_cancellation = cancellation.clone();
        let body_operation = operation.clone();
        let security = Arc::clone(&self.security_generation);
        let generation = self.context_generation_fence();
        let result = async_body::run_body_operation_cancellable(
            &self.body_runtime,
            self.body_idle_timeout,
            timeout,
            || {
                operation.is_cancelled()
                    || cancellation.is_cancelled()
                    || budget.is_paused()
                    || self.security_generation.load(Ordering::Acquire) != security_generation
                    || inherited_context.is_some_and(|context| {
                        !self.provider_generation_is_current(context.token_generation)
                    })
            },
            move |progress| async move {
                ensure_operation_active(Some(&body_operation))?;
                if security.load(Ordering::Acquire) != security_generation
                    || inherited_context
                        .is_some_and(|context| !generation.matches(context.token_generation))
                {
                    return Err(CloudError::new(
                        ErrorKind::Unauthorized,
                        "authenticated provider security changed",
                    ));
                }
                let response = request
                    .header(IF_MATCH, &expected.etag)
                    .header("Cache-Control", "no-cache")
                    .timeout(timeout)
                    .send()
                    .await
                    .map_err(network)?;
                let mut response = checked_async(response, &[StatusCode::OK], &token)?;
                // A root-bound readback requires an echoed validator. Pair
                // downloads also support servers that omit it on a full GET:
                // If-Match and both exact DAV observations are still required.
                let revision_changed = match response.headers().get(ETAG) {
                    Some(tag) => tag.as_bytes() != expected.etag.as_bytes(),
                    None => expected_root.is_some(),
                };
                if response.content_length() != Some(expected.size)
                    || response.headers().contains_key(CONTENT_RANGE)
                    || revision_changed
                {
                    return Err(conflict("readback length or revision changed"));
                }
                let observed = async_body::hash_response_body(
                    &mut response,
                    expected.size,
                    &body_budget,
                    || {
                        body_operation.is_cancelled()
                            || body_cancellation.is_cancelled()
                            || security.load(Ordering::Acquire) != security_generation
                            || inherited_context.is_some_and(|context| {
                                !generation.matches(context.token_generation)
                            })
                    },
                    &progress,
                )
                .await?;
                if observed != digest {
                    return Err(conflict("readback content did not match"));
                }
                Ok(())
            },
        );
        active()?;
        result?;
        // Reacquire current bearer metadata admission after benign rotation,
        // preserving security identity and this readback's total deadline.
        let postflight = self.operation_context()?;
        let post_context = RangeReadContext {
            deadline: postflight.context.deadline.min(body_context.deadline),
            ..postflight.context
        };
        let _context = RangeContextGuard::enter(post_context);
        let after = read_transfer_metadata(Some(operation), "Readback final metadata", || {
            observe(&selected, &url, post_context)
        })?;
        metadata_active(post_context)?;
        active()?;
        Ok(after)
    }

    fn upload_with_root(
        &self,
        space: &str,
        path: &str,
        source: &Path,
        condition: WriteCondition,
        expected_root: Option<&str>,
    ) -> Result<RemoteEntry, CloudError> {
        self.upload_with_root_cancellation(space, path, source, condition, expected_root, None)
    }

    fn upload_with_root_cancellation(
        &self,
        space: &str,
        path: &str,
        source: &Path,
        condition: WriteCondition,
        expected_root: Option<&str>,
        operation: Option<&OperationCancellation>,
    ) -> Result<RemoteEntry, CloudError> {
        ensure_operation_active(operation)?;
        let (selected, url, root_condition, preparation) = {
            let preparation = self.operation_context()?;
            let context = preparation.context;
            ensure_operation_active(operation)?;
            let (mut selected, url) = self.transfer_url(space, path)?;
            ensure_operation_active(operation)?;
            if let Some(root) = expected_root {
                selected.dav_url = self
                    .validate_identity_addressed_root(&selected, root)?
                    .to_string();
            }
            ensure_operation_active(operation)?;
            let (target, observed_root) = self
                .ensure_writable_target_with_root(&selected, &url, path)
                .map_err(|error| transfer_metadata_boundary(error, "Upload target metadata"))?;
            if let WriteCondition::Match(etag) = &condition {
                if !is_strong_etag(etag) {
                    return Err(invalid("conditional upload requires a strong entity tag"));
                }
                require_directory_mutation_validator(&target, path)?;
            }
            ensure_operation_active(operation)?;
            let root_condition = expected_root
                .map(|root| {
                    self.root_write_condition_after_observation(&selected, &observed_root, root)
                })
                .transpose()?;
            self.ensure_context_current(context)?;
            ensure_operation_active(operation)?;
            (selected, url, root_condition, preparation)
        };
        self.upload_prepared(
            space,
            path,
            source,
            condition,
            expected_root,
            operation,
            selected,
            url,
            root_condition,
            preparation,
            None,
            None,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn upload_prepared(
        &self,
        space: &str,
        path: &str,
        source: &Path,
        condition: WriteCondition,
        expected_root: Option<&str>,
        operation: Option<&OperationCancellation>,
        selected: CloudSpace,
        url: Url,
        root_condition: Option<String>,
        preparation: BoundedOperationContext,
        is_current: Option<&dyn Fn() -> bool>,
        expected_parent: Option<&str>,
        confirming: Option<&dyn Fn()>,
    ) -> Result<RemoteEntry, CloudError> {
        let current = || {
            ensure_operation_active(operation)?;
            if is_current.is_some_and(|check| !check()) {
                return Err(conflict("create context changed"));
            }
            Ok(())
        };
        let preparation_context = preparation.context;
        let inherited_context = preparation._context.0;
        let security_generation = self.security_generation.load(Ordering::Acquire);
        // Keep admission closed until the request is constructed. Only the
        // metadata phase uses this short deadline; the body keeps its budget.
        self.ensure_context_current(preparation_context)?;
        ensure_operation_active(operation)?;
        let file = File::open(source).map_err(io_error)?;
        let size = file.metadata().map_err(io_error)?.len();
        current()?;
        let (mut request, token) =
            self.request_async_with_context(Method::PUT, &url, Some(preparation_context))?;
        if let Some(condition) = root_condition {
            request = request
                .header("If", condition)
                .header("Cache-Control", "no-cache");
        }
        request = request
            .header(CONTENT_LENGTH, size)
            .header(CONTENT_TYPE, "application/octet-stream");
        request = match condition {
            WriteCondition::Absent => request.header(IF_NONE_MATCH, "*"),
            WriteCondition::Match(etag) => request.header(IF_MATCH, etag),
        };
        let budget = self.transfer_budget.clone();
        let cancellation = budget.cancellation();
        let watchdog_cancellation = cancellation.clone();
        let body_operation = operation.cloned();
        let total_timeout = match inherited_context {
            Some(context) => {
                transfer_timeout_for_context(context, &budget, TransferDirection::Upload, size)?
            }
            None => transfer_timeout_with_budget(&budget, TransferDirection::Upload, size),
        };
        let response_token = token.clone();
        let security = Arc::clone(&self.security_generation);
        let generation = self.context_generation_fence();
        self.ensure_context_current(preparation_context)?;
        current()?;
        drop(preparation);
        let (response_etag, response_file_id) = async_body::run_body_operation_cancellable(
            &self.body_runtime,
            self.body_idle_timeout,
            total_timeout,
            || {
                watchdog_cancellation.is_cancelled()
                    || operation.is_some_and(OperationCancellation::is_cancelled)
                    || self.security_generation.load(Ordering::Acquire) != security_generation
                    || inherited_context.is_some_and(|context| {
                        !self.provider_generation_is_current(context.token_generation)
                    })
            },
            move |progress| async move {
                if is_current.is_some_and(|check| !check()) {
                    return Err(conflict("create context changed"));
                }
                ensure_operation_active(body_operation.as_ref())?;
                if security.load(Ordering::Acquire) != security_generation
                    || inherited_context
                        .is_some_and(|context| !generation.matches(context.token_generation))
                {
                    return Err(CloudError::new(
                        ErrorKind::Unauthorized,
                        "authenticated provider generation changed",
                    ));
                }
                let sent_bytes = Arc::new(AtomicU64::new(0));
                let counted_bytes = Arc::clone(&sent_bytes);
                let body = async_body::budgeted_upload_stream(
                    tokio::fs::File::from_std(file),
                    size,
                    budget,
                    move || {
                        cancellation.is_cancelled()
                            || body_operation
                                .as_ref()
                                .is_some_and(OperationCancellation::is_cancelled)
                            || security.load(Ordering::Acquire) != security_generation
                            || inherited_context.is_some_and(|context| {
                                !generation.matches(context.token_generation)
                            })
                    },
                    progress,
                )
                .map(move |chunk| {
                    if let Ok(bytes) = &chunk {
                        counted_bytes.fetch_add(bytes.len() as u64, Ordering::Release);
                    }
                    chunk
                });
                let response = request
                    .timeout(total_timeout)
                    .body(reqwest::Body::wrap_stream(body))
                    .send()
                    .await
                    .map_err(network)?;
                let response = checked_async(
                    response,
                    &[StatusCode::CREATED, StatusCode::NO_CONTENT],
                    &response_token,
                )?;
                // A server may answer before consuming a request body. Such
                // an acknowledgement cannot retire an unsent local snapshot.
                if sent_bytes.load(Ordering::Acquire) != size {
                    return Err(invalid("upload response preceded the complete file body"));
                }
                let etag = response
                    .headers()
                    .get(ETAG)
                    .and_then(|value| value.to_str().ok())
                    .map(str::to_owned);
                let file_id = response
                    .headers()
                    .get("OC-FileID")
                    .and_then(|value| value.to_str().ok())
                    .map(str::to_owned);
                Ok((etag, file_id))
            },
        )?;
        ensure_operation_active(operation)?;
        self.ensure_security_current(security_generation)?;
        if let Some(context) = inherited_context {
            self.ensure_context_current(context)?;
        }
        current()?;
        if let Some(confirming) = confirming {
            confirming();
        }
        // A benign same-account refresh may have rotated the credential during
        // the body. Reobserve postflight with that current credential only if
        // the original security ownership survived; never replay the PUT.
        let postflight = self.operation_context()?;
        let post_context = postflight.context;
        self.ensure_security_current(security_generation)?;
        // PUT is never repeated. Some servers publish a new file before its
        // revision metadata; wait briefly for a verifiable revision instead
        // of turning that observation into an uncertain completed upload.
        let entry = read_transfer_metadata(operation, "Upload final metadata", || {
            self.ensure_context_current(post_context)?;
            self.ensure_security_current(security_generation)?;
            let result = if cfg!(target_os = "linux")
                && let (Some(root), Some(parent)) = (expected_root, expected_parent)
            {
                // This fresh pass checks Space permissions, each ancestor and
                // the acknowledged file together. The engine can complete the
                // claim without walking the same directories a second time.
                let observation = self.ordinary_create_metadata(
                    space,
                    path,
                    Some(root),
                    Some(parent),
                    true,
                    &|| current().is_ok(),
                )?;
                let observed_root_url =
                    self.validate_identity_addressed_root(&observation.space, root)?;
                if append_logical_path(&observed_root_url, path)? != url {
                    return Err(conflict("upload destination route changed"));
                }
                observation.target.ok_or_else(|| {
                    CloudError::new(ErrorKind::NotFound, "uploaded file was not found")
                })
            } else if expected_root.is_some() {
                let (root, parent) = self.ordinary_ancestor_root_and_last_observed_with_context(
                    &selected,
                    path,
                    false,
                    Some(post_context),
                    None,
                    None,
                )?;
                if expected_root.is_some_and(|expected| root.id != expected)
                    || expected_parent.is_some_and(|expected| parent.id != expected)
                {
                    return Err(conflict("upload destination identity changed"));
                }
                self.stat_at_dav(&url, path)
            } else {
                self.stat(space, path)
            };
            self.ensure_context_current(post_context)?;
            self.ensure_security_current(security_generation)?;
            result
        })?;
        self.ensure_context_current(post_context)?;
        self.ensure_security_current(security_generation)?;
        current()?;
        if entry.size != size {
            return Err(invalid("uploaded file failed size verification"));
        }
        if cfg!(target_os = "linux") && expected_parent.is_some() {
            // Bind successful fresh-create completion to the revision actually
            // acknowledged by PUT, never a same-size replacement observed later.
            // An absent/weak response validator retains the claimed local body
            // as uncertain for the existing explicit readback check.
            let response_etag = response_etag
                .filter(|etag| is_strong_etag(etag))
                .ok_or_else(|| {
                    invalid("upload acknowledgement omitted a strong revision; local copy retained")
                })?;
            if response_etag != entry.etag
                || response_file_id.as_ref().is_some_and(|id| id != &entry.id)
            {
                return Err(conflict(
                    "uploaded revision changed before confirmation; local copy retained",
                ));
            }
        }
        Ok(entry)
    }
}

impl CloudBackend for OpenCloudClient {
    fn server_confirms_new_upload(&self) -> bool {
        // Linux fresh-create delivery uses the complete conditional PUT and
        // its root/parent/leaf metadata confirmation. Recovery and Windows
        // retain their independent full-content verification paths.
        cfg!(target_os = "linux")
    }
    fn server_origin(&self) -> Option<String> {
        Some(self.server.origin().ascii_serialization())
    }

    fn read_only_generation(&self) -> Option<u64> {
        Some(self.token_generation())
    }

    fn spaces(&self) -> Result<Vec<CloudSpace>, CloudError> {
        self.discover_spaces(None, MAX_ENTRIES)
    }

    fn space_root_metadata(&self, space: &str) -> Result<(CloudSpace, RemoteEntry), CloudError> {
        // One metadata operation only: never store resolved Graph facts on the
        // client or carry them into another admission/body phase.
        let deadline = Instant::now() + Duration::from_secs(30);
        let context = ACTIVE_RANGE_CONTEXT.with(Cell::get).map_or_else(
            || RangeReadContext {
                deadline,
                token_generation: self.provider_context_generation(),
            },
            |outer| RangeReadContext {
                deadline: outer.deadline.min(deadline),
                token_generation: outer.token_generation,
            },
        );
        let _guard = RangeContextGuard::enter(context);
        self.ensure_context_current(context)?;
        let (selected, _) = self.resolve_dav_with_context(space, "/", Some(context))?;
        // The ordinary ancestry check returns the exact root entry, so do not
        // issue a second PROPFIND for the same root URL.
        let root =
            self.ordinary_ancestor_root_entry_with_context(&selected, "/", false, Some(context))?;
        self.ensure_context_current(context)?;
        Ok((selected, root))
    }

    fn ordinary_stat_snapshot(
        &self,
        space: &str,
        path: &str,
    ) -> Result<OrdinaryStatSnapshot, CloudError> {
        validate_logical_path(path)?;
        let operation = self.operation_context()?;
        let context = operation.context;
        let result = read_metadata_observation(
            None,
            || {
                self.ensure_context_current(context)?;
                let result = (|| {
                    self.ensure_context_current(context)?;
                    let (selected, url) =
                        self.resolve_dav_with_context(space, path, Some(context))?;
                    self.ensure_context_current(context)?;
                    let root_url = Url::parse(&selected.dav_url)
                        .map_err(|_| invalid("space DAV URL is invalid"))?;
                    let root = self.stat_at_dav(&append_logical_path(&root_url, "/")?, "/")?;
                    if selected.id != space {
                        return Err(invalid("ordinary Space root identity is invalid"));
                    }
                    if selected.encrypted || root.encrypted {
                        return Err(CloudError::new(
                            ErrorKind::Unsupported,
                            "encrypted vault folders are unavailable to ordinary DAV operations",
                        ));
                    }
                    if !root.directory {
                        return Err(CloudError::new(
                            ErrorKind::Unsupported,
                            "remote path ancestor is not a directory",
                        ));
                    }
                    if root.path != "/"
                        || root.id.is_empty()
                        || root.id.chars().any(char::is_control)
                    {
                        return Err(invalid("ordinary Space root identity is invalid"));
                    }
                    self.ensure_context_current(context)?;
                    if path == "/" {
                        return Ok(OrdinaryStatSnapshot {
                            space: selected,
                            root: root.clone(),
                            observed_parent: Some(root.clone()),
                            target: Ok(root.clone()),
                        });
                    }
                    let mut observed_parent = None;
                    let mut target = {
                        (|| {
                            let parts: Vec<_> =
                                path.split('/').filter(|part| !part.is_empty()).collect();
                            if parts.len() > MAX_VAULT_GUARD_DEPTH {
                                return Err(CloudError::new(
                                    ErrorKind::Unsupported,
                                    "remote path exceeds the vault metadata guard depth limit",
                                ));
                            }
                            let mut logical_ancestor = String::new();
                            let mut parent = root.clone();
                            for part in parts.iter().take(parts.len().saturating_sub(1)) {
                                logical_ancestor.push('/');
                                logical_ancestor.push_str(part);
                                let ancestor_url =
                                    append_logical_path(&root_url, &logical_ancestor)?;
                                let ancestor = match self
                                    .stat_at_dav(&ancestor_url, &logical_ancestor)
                                {
                                    Err(error) if error.kind == ErrorKind::NotFound => {
                                        return Err(CloudError::new(
                                            ErrorKind::Unsupported,
                                            "could not confirm that the remote parent is ordinary content",
                                        ));
                                    }
                                    result => result?,
                                };
                                if ancestor.path.trim_end_matches('/')
                                    != logical_ancestor.trim_end_matches('/')
                                {
                                    return Err(invalid(
                                        "vault ancestor check returned an item other than the requested path",
                                    ));
                                }
                                if ancestor.encrypted {
                                    return Err(CloudError::new(
                                        ErrorKind::Unsupported,
                                        "encrypted vault folders are unavailable to ordinary DAV operations",
                                    ));
                                }
                                if !ancestor.directory {
                                    return Err(CloudError::new(
                                        ErrorKind::Unsupported,
                                        "remote path ancestor is not a directory",
                                    ));
                                }
                                parent = ancestor;
                            }
                            observed_parent = Some(parent);
                            self.stat_at_dav(&url, path).and_then(|entry| {
                                if entry.path.trim_end_matches('/') != path.trim_end_matches('/') {
                                    Err(invalid(
                                        "DAV stat returned an item other than the requested path",
                                    ))
                                } else {
                                    Ok(entry)
                                }
                            })
                        })()
                    };
                    if let Err(error) = self.ensure_context_current(context) {
                        if error.kind != ErrorKind::Offline {
                            return Err(error);
                        }
                        if !matches!(&target, Err(existing) if existing.kind != ErrorKind::Offline)
                        {
                            target = Err(error);
                        }
                    }
                    Ok(OrdinaryStatSnapshot {
                        space: selected,
                        root,
                        observed_parent,
                        target,
                    })
                })();
                if !self.provider_generation_is_current(context.token_generation) {
                    return Err(CloudError::new(
                        ErrorKind::Unauthorized,
                        "authenticated provider generation changed or expired",
                    ));
                }
                result
            },
            |result| {
                if !self.provider_generation_is_current(context.token_generation) {
                    return Err(CloudError::new(
                        ErrorKind::Unauthorized,
                        "authenticated provider generation changed or expired",
                    ));
                }
                Ok(context.remaining().is_ok()
                    && match result {
                        Err(error) => incomplete_metadata(error),
                        Ok(snapshot) => snapshot.target.as_ref().is_err_and(incomplete_metadata),
                    })
            },
        );
        // Keep fresh-root target errors inside the snapshot: Engine uses this
        // distinction for its scoped pending and offline-cache overlays.
        result
            .map(|mut snapshot| {
                snapshot.target = snapshot
                    .target
                    .map_err(|error| transfer_metadata_boundary(error, "Ordinary point metadata"));
                snapshot
            })
            .map_err(|error| transfer_metadata_boundary(error, "Ordinary point metadata"))
    }

    fn ordinary_create_metadata(
        &self,
        space: &str,
        path: &str,
        expected_root: Option<&str>,
        expected_parent: Option<&str>,
        observe_target: bool,
        is_current: &dyn Fn() -> bool,
    ) -> Result<OrdinaryCreateMetadata, CloudError> {
        self.scheduled_create_metadata(
            space,
            path,
            expected_root,
            expected_parent,
            observe_target,
            is_current,
            None,
            || Ok(()),
        )
    }

    fn directory_snapshot(
        &self,
        space: &str,
        path: &str,
        expected_parent_id: Option<&str>,
    ) -> Result<OrdinaryDirectorySnapshot, CloudError> {
        self.directory_snapshot_with_root_observer(space, path, expected_parent_id, &|_, _| Ok(()))
    }

    fn directory_snapshot_with_root_observer(
        &self,
        space: &str,
        path: &str,
        expected_parent_id: Option<&str>,
        observer: &dyn Fn(&CloudSpace, &RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<OrdinaryDirectorySnapshot, CloudError> {
        validate_logical_path(path)?;
        let operation = self.operation_context()?;
        let context = operation.context;
        let result = read_metadata_observation(
            None,
            || {
                self.ensure_context_current(context)?;
                let result = (|| {
                    self.ensure_context_current(context)?;
                    let (selected, url) =
                        self.resolve_dav_with_context(space, path, Some(context))?;
                    self.ensure_context_current(context)?;
                    if selected.id != space || selected.encrypted {
                        return Err(conflict("ordinary directory identity changed"));
                    }
                    let (root, parent) = self
                        .ordinary_ancestor_root_and_last_observed_with_context(
                            &selected,
                            path,
                            true,
                            Some(context),
                            Some(observer),
                            None,
                        )?;
                    if selected.id != space
                        || selected.encrypted
                        || root.path != "/"
                        || !root.directory
                        || root.encrypted
                        || !parent.directory
                        || parent.encrypted
                        || parent.path.trim_end_matches('/') != path.trim_end_matches('/')
                        || expected_parent_id.is_some_and(|expected| expected != parent.id)
                    {
                        return Err(conflict("ordinary directory identity changed"));
                    }
                    self.ensure_context_current(context)?;

                    let scope = path.trim_end_matches('/');
                    let mut entries = Vec::new();
                    let mut metadata_bytes = 0usize;
                    let mut observed_parent = None;
                    self.propfind_with_context(
                        &url,
                        "1",
                        path,
                        &mut |entry| {
                            if entry.path.trim_end_matches('/') == scope {
                                if observed_parent.is_some() {
                                    return Err(invalid("DAV listing returned multiple parent entries"));
                                }
                                observed_parent = Some(entry);
                            } else {
                                if !is_direct_child(scope, &entry.path) {
                                    return Err(invalid(
                                        "DAV listing returned an item outside the requested directory",
                                    ));
                                }
                                if entries.len() >= MAX_ENTRIES {
                                    return Err(invalid("DAV listing exceeds its entry limit"));
                                }
                                metadata_bytes = metadata_bytes
                                    .saturating_add(entry.id.len())
                                    .saturating_add(entry.etag.len())
                                    .saturating_add(entry.path.len());
                                if metadata_bytes > 32 * 1024 * 1024 {
                                    return Err(invalid("DAV listing metadata exceeds the 32 MiB limit"));
                                }
                                entries.push(entry);
                            }
                            Ok(())
                        },
                        Some(context),
                    )?;
                    self.ensure_context_current(context)?;
                    let listed_parent = observed_parent
                        .ok_or_else(|| invalid("DAV listing omitted the requested directory"))?;
                    if !listed_parent.directory
                        || listed_parent.encrypted
                        || listed_parent.path.trim_end_matches('/') != scope
                        || listed_parent.id != parent.id
                    {
                        return Err(conflict("ordinary directory changed during listing"));
                    }
                    Ok(OrdinaryDirectorySnapshot {
                        space: selected,
                        root,
                        parent,
                        entries,
                    })
                })();
                self.ensure_context_current(context)?;
                result
            },
            |result| Ok(result.as_ref().is_err_and(incomplete_metadata)),
        );
        result.map_err(|error| transfer_metadata_boundary(error, "Ordinary directory metadata"))
    }

    fn list(
        &self,
        space: &str,
        path: &str,
        visit: &mut dyn FnMut(RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<(), CloudError> {
        let (selected, url) = self.transfer_url(space, path)?;
        self.ensure_plain_ancestors(&selected, path, true)?;
        let scope = path.trim_end_matches('/');
        let mut response_entries = Vec::new();
        self.propfind(&url, "1", path, &mut |entry| {
            if response_entries.len() > MAX_ENTRIES {
                return Err(invalid("DAV listing exceeds its entry limit"));
            }
            response_entries.push(entry);
            Ok(())
        })?;
        for entry in &response_entries {
            if entry.path.trim_end_matches('/') == scope && entry.encrypted {
                return Err(CloudError::new(
                    ErrorKind::Unsupported,
                    "encrypted vault folders are unavailable to ordinary DAV operations",
                ));
            }
        }
        let mut emitted = 0;
        for entry in response_entries {
            if entry.path.trim_end_matches('/') == scope {
                continue;
            }
            if !is_direct_child(scope, &entry.path) {
                return Err(invalid(
                    "DAV listing returned an item outside the requested directory",
                ));
            }
            emitted += 1;
            if emitted > MAX_ENTRIES {
                return Err(invalid("DAV listing exceeds its entry limit"));
            }
            visit(entry)?;
        }
        Ok(())
    }

    fn stat(&self, space: &str, path: &str) -> Result<RemoteEntry, CloudError> {
        let (selected, url) = self.transfer_url(space, path)?;
        self.ensure_plain_ancestors(&selected, path, false)?;
        let mut found = None;
        self.propfind(&url, "0", path, &mut |entry| {
            if found.is_some() {
                return Err(invalid("DAV stat returned multiple entries"));
            }
            found = Some(entry);
            Ok(())
        })?;
        let entry = found
            .ok_or_else(|| CloudError::new(ErrorKind::NotFound, "remote item was not found"))?;
        if entry.path.trim_end_matches('/') != path.trim_end_matches('/') {
            return Err(invalid(
                "DAV stat returned an item other than the requested path",
            ));
        }
        Ok(entry)
    }

    fn download(
        &self,
        space: &str,
        path: &str,
        expected_etag: Option<&str>,
        destination: &Path,
    ) -> Result<RemoteEntry, CloudError> {
        self.download_with_root(space, path, expected_etag, destination, None)
    }
    fn upload(
        &self,
        space: &str,
        path: &str,
        source: &Path,
        condition: WriteCondition,
    ) -> Result<RemoteEntry, CloudError> {
        self.upload_with_root(space, path, source, condition, None)
    }
    fn upload_in_root(
        &self,
        space: &str,
        path: &str,
        source: &Path,
        condition: WriteCondition,
        expected_root: &str,
    ) -> Result<RemoteEntry, CloudError> {
        self.upload_with_root(space, path, source, condition, Some(expected_root))
    }
    fn download_in_root(
        &self,
        space: &str,
        path: &str,
        expected_etag: Option<&str>,
        destination: &Path,
        expected_root: &str,
    ) -> Result<RemoteEntry, CloudError> {
        self.download_with_root(space, path, expected_etag, destination, Some(expected_root))
    }

    fn upload_in_root_with_cancellation(
        &self,
        space: &str,
        path: &str,
        source: &Path,
        condition: WriteCondition,
        expected_root: &str,
        cancellation: &OperationCancellation,
    ) -> Result<RemoteEntry, CloudError> {
        self.upload_with_root_cancellation(
            space,
            path,
            source,
            condition,
            Some(expected_root),
            Some(cancellation),
        )
    }
    #[allow(clippy::too_many_arguments)]
    fn upload_new_in_root_with_preflight(
        &self,
        space: &str,
        path: &str,
        source: &Path,
        expected_root: &str,
        expected_parent: &str,
        cancellation: &OperationCancellation,
        is_current: &dyn Fn() -> bool,
        claim: &dyn Fn(&OrdinaryCreateMetadata) -> Result<bool, CloudError>,
        confirming: &dyn Fn(),
    ) -> Result<Option<RemoteEntry>, CloudError> {
        let current = || {
            ensure_operation_active(Some(cancellation))?;
            if !is_current() {
                return Err(conflict("create context changed"));
            }
            Ok(())
        };
        current()?;
        let (selected, url, root_condition, preparation) = {
            let preparation = self.operation_context()?;
            let context = preparation.context;
            // Only the fresh read observation may repeat. The durable local
            // claim and conditional PUT remain strictly outside this loop.
            let (observation, url, root_condition) = read_metadata_observation(
                Some(cancellation),
                || {
                    current()?;
                    self.ensure_context_current(context)?;
                    let observation = self.ordinary_create_metadata(
                        space,
                        path,
                        Some(expected_root),
                        Some(expected_parent),
                        true,
                        &|| !cancellation.is_cancelled() && is_current(),
                    )?;
                    if observation.target.is_some() {
                        return Err(conflict("create target already exists"));
                    }
                    let root_url =
                        self.validate_identity_addressed_root(&observation.space, expected_root)?;
                    let url = append_logical_path(&root_url, path)?;
                    let root_condition = self.root_write_condition_after_observation(
                        &observation.space,
                        &observation.root,
                        expected_root,
                    )?;
                    current()?;
                    self.ensure_context_current(context)?;
                    Ok((observation, url, root_condition))
                },
                |result| {
                    current()?;
                    self.ensure_context_current(context)?;
                    Ok(result.as_ref().is_err_and(incomplete_metadata))
                },
            )
            .map_err(|error| transfer_metadata_boundary(error, "Upload target metadata"))?;
            current()?;
            self.ensure_context_current(context)?;
            if !claim(&observation)? {
                return Ok(None);
            }
            current()?;
            self.ensure_context_current(context)?;
            (observation.space, url, root_condition, preparation)
        };
        current()?;
        self.upload_prepared(
            space,
            path,
            source,
            WriteCondition::Absent,
            Some(expected_root),
            Some(cancellation),
            selected,
            url,
            Some(root_condition),
            preparation,
            Some(is_current),
            Some(expected_parent),
            Some(confirming),
        )
        .map(Some)
    }

    fn download_in_root_with_cancellation(
        &self,
        space: &str,
        path: &str,
        expected_etag: Option<&str>,
        destination: &Path,
        expected_root: &str,
        cancellation: &OperationCancellation,
    ) -> Result<RemoteEntry, CloudError> {
        self.download_with_root_cancellation(
            space,
            path,
            expected_etag,
            destination,
            Some(expected_root),
            Some(cancellation),
        )
    }
    #[cfg(target_os = "linux")]
    fn verify_pair_upload(
        &self,
        space: &str,
        path: &str,
        expected: &RemoteEntry,
        expected_sha256: &str,
    ) -> Result<Option<RemoteEntry>, CloudError> {
        self.verify_download_with_cancellation(
            space,
            path,
            expected,
            expected_sha256,
            None,
            &OperationCancellation::new(),
        )
        .map(Some)
    }

    fn verify_download_in_root_with_cancellation(
        &self,
        space: &str,
        path: &str,
        expected: &RemoteEntry,
        expected_sha256: &str,
        expected_root: &str,
        cancellation: &OperationCancellation,
    ) -> Result<Option<RemoteEntry>, CloudError> {
        self.verify_download_with_cancellation(
            space,
            path,
            expected,
            expected_sha256,
            Some(expected_root),
            cancellation,
        )
        .map(Some)
    }

    fn mkdir(&self, space: &str, path: &str) -> Result<RemoteEntry, CloudError> {
        let (selected, url) = self.transfer_url(space, path)?;
        self.ensure_writable_target(&selected, &url, path)?;
        let (request, token) =
            self.request(Method::from_bytes(b"MKCOL").expect("static method"), &url)?;
        let response = request.send().map_err(network)?;
        checked(response, &[StatusCode::CREATED], &token)?;
        self.stat(space, path)
    }

    fn mkdir_and_confirm(&self, space: &str, path: &str) -> Result<RemoteEntry, CloudError> {
        self.mkdir_and_confirm_with_preflight(space, path, &|_, _| Ok(()))
    }

    fn mkdir_and_confirm_with_preflight(
        &self,
        space: &str,
        path: &str,
        preflight: &dyn Fn(&CloudSpace, &RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<RemoteEntry, CloudError> {
        self.mkdir_and_confirm_observation(space, path, preflight, false)
            .map(|(entry, _)| entry)
    }

    fn mkdir_and_confirm_with_preflight_and_view(
        &self,
        space: &str,
        path: &str,
        preflight: &dyn Fn(&CloudSpace, &RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<(RemoteEntry, bool), CloudError> {
        self.mkdir_and_confirm_observation(space, path, preflight, true)
    }

    fn delete(&self, space: &str, path: &str, expected_etag: &str) -> Result<(), CloudError> {
        // Direct backend callers must not bypass the Engine's root guard.
        // Slash-only aliases resolve to the same Space DAV endpoint.
        if path.is_empty() || path.bytes().all(|byte| byte == b'/') {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "cannot delete a cloud Space root",
            ));
        }
        if !is_strong_etag(expected_etag) {
            return Err(invalid("conditional delete requires a strong entity tag"));
        }
        let (selected, url) = self.transfer_url(space, path)?;
        let target = self.ensure_writable_target(&selected, &url, path)?;
        require_directory_mutation_validator(&target, path)?;
        let (request, token) = self.request(Method::DELETE, &url)?;
        let response = request
            .header(IF_MATCH, expected_etag)
            .send()
            .map_err(network)?;
        checked(response, &[StatusCode::NO_CONTENT, StatusCode::OK], &token)?;
        Ok(())
    }

    fn supports_empty_directory_delete(&self) -> bool {
        true
    }

    fn delete_empty_directory_and_confirm_with_preflight(
        &self,
        space: &str,
        path: &str,
        expected_resource_id: &str,
        preflight: &dyn Fn(&CloudSpace, &RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<(), CloudError> {
        if path.is_empty() || path.bytes().all(|byte| byte == b'/') {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "cannot delete a cloud Space root",
            ));
        }
        if expected_resource_id.is_empty()
            || expected_resource_id.len() > MAX_DAV_ENTRY
            || expected_resource_id.chars().any(char::is_control)
        {
            return Err(invalid(
                "empty-directory deletion requires exact resource identity",
            ));
        }
        let operation = self.operation_context()?;
        let context = operation.context;
        // Metadata re-observation stays wholly before preflight and DELETE.
        // Every attempt repeats the complete fresh proof in this one context.
        // A directory's revision changes with child operations. Rmdir binds
        // its conditional send to this fresh self observation, not an old
        // provider metadata revision; exact resource identity remains pinned.
        let (selected, url, root, fresh_etag) = read_metadata_observation(
            None,
            || {
                self.ensure_context_current(context)?;
                let observed = (|| {
                    let (selected, url) =
                        self.resolve_dav_with_context(space, path, Some(context))?;
                    if selected.id != space {
                        return Err(invalid("ordinary directory Space identity changed"));
                    }
                    if selected.encrypted {
                        return Err(CloudError::new(
                            ErrorKind::Unsupported,
                            "encrypted Spaces are unavailable to ordinary directory deletion",
                        ));
                    }
                    if !selected.writable {
                        return Err(CloudError::new(
                            ErrorKind::Forbidden,
                            "OpenCloud Space is read only",
                        ));
                    }
                    let (root, target) = self.ordinary_ancestor_root_and_last_with_context(
                        &selected,
                        path,
                        true,
                        Some(context),
                    )?;
                    if target.path.trim_end_matches('/') != path.trim_end_matches('/')
                        || target.id != expected_resource_id
                        || !target.directory
                        || target.encrypted
                    {
                        return Err(conflict("ordinary directory identity changed"));
                    }
                    if !target.writable {
                        return Err(CloudError::new(
                            ErrorKind::Forbidden,
                            "remote folder or item is read only",
                        ));
                    }
                    require_directory_mutation_validator(&target, path)?;
                    let (listed, empty) =
                        self.ordinary_directory_empty_view(&url, path, context)?;
                    require_directory_mutation_validator(&listed, path)?;
                    if listed.id != target.id
                        || listed.etag != target.etag
                        || listed.path.trim_end_matches('/') != path.trim_end_matches('/')
                        || !listed.directory
                        || listed.encrypted
                    {
                        return Err(conflict("ordinary directory changed during empty check"));
                    }
                    if !listed.writable {
                        return Err(CloudError::new(
                            ErrorKind::Forbidden,
                            "remote folder or item is read only",
                        ));
                    }
                    if !empty {
                        return Err(conflict("directory is not empty"));
                    }
                    Ok((selected, url, root, target.etag))
                })();
                self.ensure_context_current(context)?;
                observed
            },
            |result| Ok(result.as_ref().is_err_and(incomplete_metadata)),
        )
        .map_err(|error| transfer_metadata_boundary(error, "Empty directory delete metadata"))?;
        preflight(&selected, &root)?;
        self.ensure_context_current(context)?;
        let (request, token) = self.request_with_context(Method::DELETE, &url, Some(context))?;
        let response = request
            .header(IF_MATCH, fresh_etag)
            .send()
            .map_err(network)?;
        checked(response, &[StatusCode::NO_CONTENT, StatusCode::OK], &token)?;
        #[cfg(target_os = "linux")]
        {
            // The successful conditional DELETE is the server's confirmation.
            // Post-delete reads cannot strengthen its pre-send emptiness proof.
            self.ensure_context_current(context)
        }
        #[cfg(not(target_os = "linux"))]
        {
            self.confirm_operation_root(&selected, path, &root.id, context)?;
            match self.stat_at_dav(&url, path) {
                Err(error) if error.kind == ErrorKind::NotFound => {
                    self.ensure_context_current(context)?;
                    Ok(())
                }
                Ok(_) => Err(invalid("deleted item is still present")),
                Err(error) => Err(error),
            }
        }
    }

    fn delete_and_confirm(
        &self,
        space: &str,
        path: &str,
        expected_etag: &str,
    ) -> Result<(), CloudError> {
        self.delete_and_confirm_with_preflight(space, path, expected_etag, &|_, _| Ok(()))
    }

    fn delete_and_confirm_with_preflight(
        &self,
        space: &str,
        path: &str,
        expected_etag: &str,
        preflight: &dyn Fn(&CloudSpace, &RemoteEntry) -> Result<(), CloudError>,
    ) -> Result<(), CloudError> {
        if path.is_empty() || path.bytes().all(|byte| byte == b'/') {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "cannot delete a cloud Space root",
            ));
        }
        if !is_strong_etag(expected_etag) {
            return Err(invalid("conditional delete requires a strong entity tag"));
        }
        let operation = self.operation_context()?;
        let context = operation.context;
        self.ensure_context_current(context)?;
        let (selected, url) = self.resolve_dav_with_context(space, path, Some(context))?;
        self.ensure_context_current(context)?;
        let (target, root) = self.ensure_writable_target_with_root(&selected, &url, path)?;
        require_directory_mutation_validator(&target, path)?;
        preflight(&selected, &root)?;
        self.ensure_context_current(context)?;

        let (request, token) = self.request_with_context(Method::DELETE, &url, Some(context))?;
        let response = request
            .header(IF_MATCH, expected_etag)
            .send()
            .map_err(network)?;
        checked(response, &[StatusCode::NO_CONTENT, StatusCode::OK], &token)?;

        #[cfg(target_os = "linux")]
        {
            // Treat the acknowledged conditional mutation as server-confirmed;
            // a later replacement at the same path is a separate cloud operation.
            self.ensure_context_current(context)
        }
        #[cfg(not(target_os = "linux"))]
        {
            self.confirm_operation_root(&selected, path, &root.id, context)?;
            match self.stat_at_dav(&url, path) {
                Err(error) if error.kind == ErrorKind::NotFound => {
                    self.ensure_context_current(context)?;
                    Ok(())
                }
                Ok(_) => Err(CloudError::new(
                    ErrorKind::InvalidResponse,
                    "deleted item is still present",
                )),
                Err(error) => Err(error),
            }
        }
    }

    fn rename(
        &self,
        space: &str,
        from: &str,
        to: &str,
        expected_etag: &str,
    ) -> Result<RemoteEntry, CloudError> {
        // Direct backend callers must not bypass the Engine's root guard.
        // Check before discovery and before the equal-URL no-op path.
        if [from, to]
            .iter()
            .any(|path| path.is_empty() || path.bytes().all(|byte| byte == b'/'))
        {
            return Err(CloudError::new(
                ErrorKind::Unsupported,
                "cannot rename a cloud Space root or replace it",
            ));
        }
        if !is_strong_etag(expected_etag) {
            return Err(invalid("conditional move requires a strong entity tag"));
        }
        let (selected, source) = self.transfer_url(space, from)?;
        let (_, destination) = self.transfer_url(space, to)?;
        if source == destination {
            return self.stat(space, from);
        }
        let target = self.ensure_writable_target(&selected, &source, from)?;
        require_directory_mutation_validator(&target, from)?;
        self.ensure_writable_target(&selected, &destination, to)?;
        let (request, token) =
            self.request(Method::from_bytes(b"MOVE").expect("static method"), &source)?;
        let response = request
            .header(IF_MATCH, expected_etag)
            .header("Destination", destination.as_str())
            .header("Overwrite", "F")
            .send()
            .map_err(network)?;
        checked(
            response,
            &[StatusCode::CREATED, StatusCode::NO_CONTENT],
            &token,
        )?;
        self.stat(space, to)
    }
}

fn validate_server(url: &Url) -> Result<(), CloudError> {
    let loopback = url.host_str().is_some_and(|host| {
        host.parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback())
    });
    if (url.scheme() != "https" && !(url.scheme() == "http" && loopback))
        || url.host_str().is_none()
        || url.username() != ""
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(invalid(
            "server must be HTTPS; HTTP is allowed only for literal loopback test hosts",
        ));
    }
    Ok(())
}

fn normalized_server(mut url: Url) -> Url {
    if !url.path().ends_with('/') {
        let path = format!("{}/", url.path());
        url.set_path(&path);
    }
    url
}
fn same_origin(a: &Url, b: &Url) -> bool {
    a.scheme() == b.scheme()
        && a.host_str() == b.host_str()
        && a.port_or_known_default() == b.port_or_known_default()
}

fn append_logical_path(root: &Url, path: &str) -> Result<Url, CloudError> {
    validate_logical_path(path)?;
    let mut out = root.clone();
    {
        let mut segments = out
            .path_segments_mut()
            .map_err(|_| invalid("DAV URL cannot contain paths"))?;
        segments.pop_if_empty();
        for part in path.split('/').filter(|part| !part.is_empty()) {
            segments.push(part);
        }
        if path.ends_with('/') || path == "/" {
            segments.push("");
        }
    }

    Ok(out)
}

fn validate_logical_path(path: &str) -> Result<(), CloudError> {
    if !path.starts_with('/')
        || path.contains('\\')
        || path.chars().any(char::is_control)
        || path.split('/').any(|part| matches!(part, "." | ".."))
    {
        return Err(invalid(
            "remote path must be absolute and contain no traversal components",
        ));
    }
    Ok(())
}

fn validate_ordinary_create_directory(entry: &RemoteEntry, path: &str) -> Result<(), CloudError> {
    if entry.path != path {
        return Err(invalid(
            "DAV stat returned an item other than the requested path",
        ));
    }
    if entry.id.is_empty()
        || entry.id.len() > MAX_DAV_ENTRY
        || entry.id.chars().any(char::is_control)
    {
        return Err(invalid("ordinary create ancestor identity is invalid"));
    }
    if entry.encrypted {
        return Err(CloudError::new(
            ErrorKind::Unsupported,
            "encrypted vault folders are unavailable to ordinary DAV operations",
        ));
    }
    if !entry.directory {
        return Err(CloudError::new(
            ErrorKind::Unsupported,
            "remote path ancestor is not a directory",
        ));
    }
    if !entry.writable {
        return Err(CloudError::new(
            ErrorKind::Forbidden,
            "remote folder or item is read only",
        ));
    }
    Ok(())
}

#[derive(Default, Debug)]
struct DavItem {
    href: String,
    href_count: usize,
    response_status: Option<u16>,
    response_status_count: usize,
    response_payload: bool,
    successful_propstats: usize,
    directory: bool,
    size: Option<u64>,
    invalid_size: bool,
    etag: String,
    modified: i64,
    file_id: Option<String>,
    encrypted: bool,
    content_type: Option<String>,
    writable: Option<bool>,
}

fn append_dav_property_text(value: &mut String, fragment: &str) -> Result<(), CloudError> {
    if value
        .len()
        .checked_add(fragment.len())
        .is_none_or(|length| length > MAX_DAV_ENTRY)
    {
        return Err(invalid("DAV property exceeds its size limit"));
    }
    value.push_str(fragment);
    Ok(())
}

fn parse_multistatus(
    bytes: &[u8],
    requested: &Url,
    logical_path: &str,
    visit: &mut dyn FnMut(RemoteEntry) -> Result<(), CloudError>,
) -> Result<(), CloudError> {
    parse_multistatus_with_depth(bytes, requested, logical_path, false, visit)
}

fn parse_multistatus_with_depth(
    bytes: &[u8],
    requested: &Url,
    logical_path: &str,
    depth_zero: bool,
    visit: &mut dyn FnMut(RemoteEntry) -> Result<(), CloudError>,
) -> Result<(), CloudError> {
    let mut reader = NsReader::from_reader(bytes);
    reader.config_mut().trim_text(false);
    let mut buf = Vec::new();
    let mut entries = 0usize;
    let mut item: Option<DavItem> = None;
    let mut prop_values = DavItem::default();
    let mut field = String::new();
    let mut field_text = String::new();
    let mut depth = 0usize;
    let mut in_prop = false;
    let mut propstat_ok = false;
    let mut saw_root = false;
    let mut responses = 0usize;
    let mut missing = false;
    let mut xml_depth = 0usize;
    let mut root_complete = false;
    loop {
        match reader.read_resolved_event_into(&mut buf) {
            Ok((namespace, Event::Start(e))) => {
                xml_depth += 1;
                let name = local_name(e.local_name().as_ref()).to_ascii_lowercase();
                if xml_depth == 1 && name != "multistatus" {
                    return Err(invalid("DAV response has an invalid root element"));
                }
                let namespace_ok = expected_namespace(&name)
                    .is_some_and(|expected| namespace_is(&namespace, expected));
                if name == "multistatus" {
                    if saw_root || xml_depth != 1 || !namespace_is(&namespace, b"DAV:") {
                        return Err(invalid("DAV response has an invalid root element"));
                    }
                    saw_root = true;
                }
                if name == "response" && !namespace_is(&namespace, b"DAV:") {
                    return Err(invalid("DAV response element uses an invalid namespace"));
                }
                depth += 1;
                if name == "response" {
                    if item.is_some() || xml_depth != 2 || !saw_root || root_complete {
                        return Err(invalid("nested DAV response"));
                    }
                    item = Some(DavItem::default());
                    depth = 1;
                }
                if let Some(current) = item.as_mut() {
                    if depth == 2 {
                        if namespace_is(&namespace, b"DAV:") && name == "href" {
                            current.href_count += 1;
                        } else if namespace_is(&namespace, b"DAV:") && name == "status" {
                            current.response_status_count += 1;
                        } else {
                            current.response_payload = true;
                        }
                    }
                }
                if namespace_is(&namespace, b"DAV:") && name == "propstat" {
                    propstat_ok = false;
                    prop_values = DavItem::default();
                }
                if namespace_is(&namespace, b"DAV:") && name == "prop" {
                    in_prop = true;
                }
                if item.is_some() {
                    if depth > 32 {
                        return Err(invalid("DAV entry nesting exceeds its limit"));
                    }
                    field_text.clear();
                    field = if namespace_ok {
                        name.clone()
                    } else {
                        String::new()
                    };
                    if namespace_is(&namespace, b"DAV:") && in_prop && name == "collection" {
                        prop_values.directory = true;
                    }
                    if namespace_is(&namespace, b"http://graph.opencloud.eu/ns")
                        && in_prop
                        && name == "encrypted"
                    {
                        prop_values.encrypted = true;
                    }
                }
            }
            Ok((namespace, Event::Empty(e))) => {
                let name = local_name(e.local_name().as_ref()).to_ascii_lowercase();
                if xml_depth == 0 {
                    return Err(invalid("DAV response has an invalid root element"));
                }
                if name == "response" {
                    if item.is_some()
                        || xml_depth != 1
                        || !saw_root
                        || root_complete
                        || !namespace_is(&namespace, b"DAV:")
                    {
                        return Err(invalid("DAV response structure is invalid"));
                    }
                    return Err(invalid("DAV response omitted an href"));
                }
                if let Some(response) = item.as_mut() {
                    // Empty direct children cannot establish a valid sole
                    // href/status absence response, nor supply file metadata.
                    if depth == 1 {
                        response.response_payload = true;
                    }
                    if namespace_is(&namespace, b"DAV:") && in_prop && name == "collection" {
                        prop_values.directory = true;
                    }
                    if namespace_is(&namespace, b"http://graph.opencloud.eu/ns")
                        && in_prop
                        && name == "encrypted"
                    {
                        prop_values.encrypted = true;
                    }
                }
            }
            Ok((_, Event::Text(e))) => {
                let text = e
                    .decode()
                    .map_err(|_| invalid("DAV response contains invalid text"))?;
                if item.is_none() && !text.trim().is_empty() {
                    return Err(invalid("DAV response contains unexpected text"));
                }
                if item.is_some() && !field.is_empty() {
                    append_dav_property_text(&mut field_text, &text)?;
                }
            }
            Ok((_, Event::CData(e))) => {
                if item.is_none() {
                    return Err(invalid("DAV response contains unexpected text"));
                }
                let text = e
                    .decode()
                    .map_err(|_| invalid("DAV response contains invalid text"))?;
                if item.is_some() && !field.is_empty() {
                    append_dav_property_text(&mut field_text, &text)?;
                }
            }
            Ok((_, Event::GeneralRef(reference))) => {
                if item.is_none() {
                    return Err(invalid("DAV response contains an unexpected reference"));
                }
                let name = reference
                    .decode()
                    .map_err(|_| invalid("DAV response contains an invalid reference"))?;
                let character = match reference
                    .resolve_char_ref()
                    .map_err(|_| invalid("DAV response contains an invalid character reference"))?
                {
                    Some(character) => character,
                    None => match name.as_ref() {
                        "quot" => '"',
                        "apos" => '\'',
                        "amp" => '&',
                        "lt" => '<',
                        "gt" => '>',
                        _ => return Err(invalid("DAV response contains an unknown entity")),
                    },
                };
                if !matches!(character, '\u{9}' | '\u{a}' | '\u{d}' | '\u{20}'..='\u{d7ff}' | '\u{e000}'..='\u{fffd}' | '\u{10000}'..='\u{10ffff}')
                {
                    return Err(invalid("DAV response contains an invalid XML character"));
                }
                if item.is_some() && !field.is_empty() {
                    let mut encoded = [0; 4];
                    append_dav_property_text(&mut field_text, character.encode_utf8(&mut encoded))?;
                }
            }
            Ok((namespace, Event::End(e))) => {
                let name = local_name(e.local_name().as_ref()).to_ascii_lowercase();
                let dav_element = namespace_is(&namespace, b"DAV:");
                if let Some(ref mut current) = item
                    && field == name
                    && expected_namespace(&name)
                        .is_some_and(|expected| namespace_is(&namespace, expected))
                {
                    let value = field_text.trim();
                    match field.as_str() {
                        "href" if current.href.is_empty() => current.href = value.to_owned(),
                        "getcontentlength" if in_prop => {
                            // A property's status follows its value. Defer
                            // rejection until successful propstats establish
                            // whether this is a file or a collection.
                            prop_values.size = value.parse().ok();
                            prop_values.invalid_size |= prop_values.size.is_none();
                        }
                        "getetag" if in_prop => prop_values.etag = value.to_owned(),
                        "getlastmodified" if in_prop => {
                            prop_values.modified = parse_http_date(value).unwrap_or(0)
                        }
                        "fileid" if in_prop => prop_values.file_id = Some(value.to_owned()),
                        "integrity-id" if in_prop && !value.is_empty() => {
                            prop_values.encrypted = true
                        }
                        "permissions" if in_prop => {
                            prop_values.writable = Some(dav_permissions_writable(value))
                        }
                        "encrypted" if in_prop => {
                            prop_values.encrypted = value.eq_ignore_ascii_case("true")
                        }
                        "contenttype" if in_prop => {
                            prop_values.content_type = Some(value.to_owned())
                        }
                        "getcontenttype" if in_prop => {
                            prop_values.content_type = Some(value.to_owned())
                        }
                        "status" if depth == 2 => {
                            let mut status = value.split_whitespace();
                            if !matches!(status.next(), Some("HTTP/1.0" | "HTTP/1.1")) {
                                return Err(invalid("DAV response status is invalid"));
                            }
                            current.response_status = Some(
                                status
                                    .next()
                                    .filter(|code| code.len() == 3)
                                    .and_then(|code| code.parse::<u16>().ok())
                                    .filter(|code| (100..=599).contains(code))
                                    .ok_or_else(|| invalid("DAV response status is invalid"))?,
                            );
                        }
                        "status" if value.split_whitespace().nth(1) == Some("200") => {
                            propstat_ok = true
                        }
                        _ => {}
                    }
                }
                if dav_element && name == "prop" {
                    in_prop = false;
                }
                if dav_element && name == "propstat" && propstat_ok {
                    if let Some(ref mut current) = item {
                        current.successful_propstats += 1;
                        current.directory |= prop_values.directory;
                        current.encrypted |= prop_values.encrypted;
                        current.invalid_size |= prop_values.invalid_size;
                        current.size = prop_values.size.or(current.size);
                        if !prop_values.etag.is_empty() {
                            current.etag = std::mem::take(&mut prop_values.etag);
                        }
                        current.modified = prop_values.modified;
                        current.file_id = prop_values
                            .file_id
                            .take()
                            .or_else(|| current.file_id.take());
                        current.content_type = prop_values
                            .content_type
                            .take()
                            .or_else(|| current.content_type.take());
                        current.writable = prop_values.writable.or(current.writable);
                    }
                }
                if dav_element && name == "response" {
                    let finished = item
                        .take()
                        .ok_or_else(|| invalid("DAV response structure is invalid"))?;
                    if finished.href.is_empty() {
                        return Err(invalid("DAV response omitted an href"));
                    }
                    responses += 1;
                    if responses > MAX_ENTRIES {
                        return Err(invalid("DAV response exceeds the entry limit"));
                    }
                    if finished.response_status_count > 1 {
                        return Err(invalid("DAV response contains conflicting statuses"));
                    }
                    if let Some(status) = finished.response_status
                        && !(200..300).contains(&status)
                    {
                        let (_, path, _) =
                            dav_item_location(&finished.href, requested, logical_path)?;
                        if !depth_zero
                            || status != 404
                            || finished.href_count != 1
                            || finished.response_status_count != 1
                            || finished.response_payload
                            || path.trim_end_matches('/') != logical_path.trim_end_matches('/')
                        {
                            return Err(invalid(
                                "DAV response-level failure has no exact absence proof",
                            ));
                        }
                        missing = true;
                    } else if !finished.href.is_empty() {
                        if finished.successful_propstats == 0 {
                            return Err(invalid("DAV response omitted successful properties"));
                        }
                        visit(to_remote_entry(finished, requested, logical_path)?)?;
                        entries += 1;
                        if entries > MAX_ENTRIES {
                            return Err(invalid("DAV response exceeds the entry limit"));
                        }
                    }
                    depth = 0;
                } else if item.is_some() {
                    depth = depth.saturating_sub(1);
                }
                field.clear();
                field_text.clear();
                if dav_element && name == "multistatus" && xml_depth == 1 {
                    root_complete = true;
                }
                xml_depth = xml_depth.saturating_sub(1);
            }
            Ok((_, Event::DocType(_))) => {
                return Err(invalid("DAV response contains a document type declaration"));
            }
            Ok((_, Event::Eof)) => break,
            Err(_) => return Err(invalid("DAV response is malformed XML")),
            _ => {}
        }
        buf.clear();
    }
    if !saw_root || !root_complete || xml_depth != 0 || item.is_some() {
        return Err(invalid("DAV response ended inside an entry"));
    }
    if missing {
        if responses != 1 || !root_complete || xml_depth != 0 {
            return Err(invalid("DAV absence response contains multiple entries"));
        }
        return Err(CloudError::new(
            ErrorKind::NotFound,
            "remote item was not found",
        ));
    }
    if depth_zero && (responses != 1 || entries != 1 || !root_complete || xml_depth != 0) {
        return Err(invalid("DAV stat omitted a complete single response"));
    }
    Ok(())
}

fn dav_item_location(
    href: &str,
    requested: &Url,
    logical_path: &str,
) -> Result<(Url, String, String), CloudError> {
    let actual = requested
        .join(href)
        .map_err(|_| invalid("DAV response contains an invalid href"))?;
    if !same_origin(requested, &actual) || actual.query().is_some() || actual.fragment().is_some() {
        return Err(invalid("DAV response href leaves the requested origin"));
    }
    let requested_segments: Vec<_> = requested
        .path_segments()
        .into_iter()
        .flatten()
        .filter(|s| !s.is_empty())
        .map(decode_safe_segment)
        .collect::<Result<_, _>>()?;
    let actual_segments: Vec<_> = actual
        .path_segments()
        .into_iter()
        .flatten()
        .filter(|s| !s.is_empty())
        .map(decode_safe_segment)
        .collect::<Result<_, _>>()?;
    if actual_segments.len() < requested_segments.len()
        || !actual_segments
            .iter()
            .zip(&requested_segments)
            .all(|(a, b)| a == b)
    {
        return Err(invalid("DAV response href is outside requested scope"));
    }
    let relative = &actual_segments[requested_segments.len()..];
    if relative.len() > 1 {
        return Err(invalid("DAV depth-one response returned a nested item"));
    }
    let prefix = if logical_path == "/" {
        String::new()
    } else {
        logical_path.trim_end_matches('/').to_owned()
    };
    let path = if relative.is_empty() {
        if prefix.is_empty() {
            "/".to_owned()
        } else {
            prefix
        }
    } else {
        format!("{prefix}/{}", relative[0])
    };
    let name = relative
        .first()
        .cloned()
        .unwrap_or_else(|| "root".to_owned());
    Ok((actual, path, name))
}

fn to_remote_entry(
    item: DavItem,
    requested: &Url,
    logical_path: &str,
) -> Result<RemoteEntry, CloudError> {
    let (actual, path, name) = dav_item_location(&item.href, requested, logical_path)?;
    let etag = item.etag.trim().to_owned();
    // Collections can advertise getetag in a 404 propstat. Their identity and
    // ordinary-ancestry metadata remain useful, but an absent validator grants
    // no conditional mutation authority. Regular-file revisions stay required.
    if etag.is_empty() && !item.directory {
        return Err(invalid("DAV response omitted an entity tag"));
    }
    // Collections have no transferable body size. Unavailable or malformed
    // getcontentlength properties therefore cannot deny their root identity.
    // Files require an explicit valid size from a successful propstat; neither
    // a failed property nor a later unrelated propstat can fabricate zero.
    let size = if item.directory {
        0
    } else if item.invalid_size {
        return Err(invalid("DAV content length is invalid"));
    } else {
        item.size
            .ok_or_else(|| invalid("DAV response omitted a content length"))?
    };
    let encrypted = item.encrypted
        || item
            .content_type
            .as_deref()
            .is_some_and(is_vault_content_type)
        || is_vault_name(&name);
    Ok(RemoteEntry {
        id: item
            .file_id
            .filter(|id| !id.is_empty())
            .unwrap_or_else(|| actual.to_string()),
        path,
        directory: item.directory,
        size,
        etag,
        modified_unix: item.modified,
        writable: item.writable.unwrap_or(true),
        encrypted,
    })
}

fn is_vault_content_type(value: &str) -> bool {
    value.eq_ignore_ascii_case(VAULT_CONTENT_TYPE)
}

fn is_vault_name(name: &str) -> bool {
    name.to_ascii_lowercase().ends_with(".vault")
}

fn is_vault_path(path: &str) -> bool {
    path.split('/').any(is_vault_name)
}

fn graph_permissions_writable(value: &Value) -> bool {
    fn writable_role(value: &str) -> bool {
        let normalized = value.to_ascii_lowercase();
        // Graph writability is a hint; ordinary DAV root/parent permission
        // checks still decide whether an operation can proceed.
        matches!(
            normalized.as_str(),
            "w" | "c" | "write" | "writer" | "owner" | "editor" | "create" | "update" | "manager"
        ) || (value.bytes().all(|flag| {
            matches!(
                flag,
                b'S' | b'R' | b'M' | b'D' | b'N' | b'V' | b'W' | b'C' | b'K' | b'Z' | b'P' | b'X'
            )
        }) && (value.contains('W') || value.contains('C')))
    }
    match value {
        Value::String(value) => writable_role(value),
        Value::Array(values) => values.iter().any(|value| {
            value.as_str().is_some_and(writable_role)
                || value.get("roles").is_some_and(graph_permissions_writable)
        }),
        Value::Object(values) => values
            .get("roles")
            .or_else(|| values.get("permissions"))
            .is_some_and(graph_permissions_writable),
        _ => false,
    }
}

fn dav_permissions_writable(value: &str) -> bool {
    let value = value.trim();
    if value.eq_ignore_ascii_case("read") || value.eq_ignore_ascii_case("readonly") {
        return false;
    }
    let lower = value.to_ascii_lowercase();
    if lower.contains("write") || lower.contains("update") || lower.contains("create") {
        return true;
    }
    value.contains('W') || value.contains('C')
}

fn logical_parent(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rsplit_once('/') {
        Some(("", _)) | None => "/".to_owned(),
        Some((parent, _)) => parent.to_owned(),
    }
}

fn local_name(name: &[u8]) -> &str {
    std::str::from_utf8(name)
        .unwrap_or("")
        .rsplit(':')
        .next()
        .unwrap_or("")
}

fn namespace_is(namespace: &ResolveResult<'_>, expected: &[u8]) -> bool {
    matches!(namespace, ResolveResult::Bound(value) if value.as_ref() == expected)
}

fn expected_namespace(name: &str) -> Option<&'static [u8]> {
    match name {
        "multistatus" | "response" | "href" | "propstat" | "prop" | "status" | "resourcetype"
        | "collection" | "getcontentlength" | "getetag" | "getlastmodified" | "getcontenttype" => {
            Some(b"DAV:")
        }
        "fileid" | "permissions" => Some(b"http://owncloud.org/ns"),
        "encrypted" | "contenttype" => Some(b"http://graph.opencloud.eu/ns"),
        "integrity-id" => Some(b"ocrclone"),
        _ => None,
    }
}

fn decode_safe_segment(segment: &str) -> Result<String, CloudError> {
    let decoded = percent_decode_str(segment)
        .decode_utf8()
        .map_err(|_| invalid("DAV response href contains invalid UTF-8"))?
        .into_owned();
    if decoded.is_empty()
        || decoded == "."
        || decoded == ".."
        || decoded.contains('/')
        || decoded.contains('\\')
        || decoded.chars().any(char::is_control)
    {
        return Err(invalid("DAV response href contains an unsafe name"));
    }
    Ok(decoded)
}
fn is_direct_child(parent: &str, child: &str) -> bool {
    let parent = parent.trim_end_matches('/');
    let tail = child.strip_prefix(parent).unwrap_or("");
    tail.starts_with('/') && !tail[1..].is_empty() && !tail[1..].contains('/')
}
fn required_string(value: &Value, key: &str) -> Result<String, CloudError> {
    value
        .get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| invalid("Graph response omitted a required drive field"))
}
fn read_bounded(reader: &mut impl Read, limit: usize) -> Result<Vec<u8>, CloudError> {
    let mut bytes = Vec::new();
    reader
        .take(limit as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(response_body_error)?;
    if bytes.len() > limit {
        return Err(invalid("server response exceeds its size limit"));
    }
    Ok(bytes)
}

fn checked(
    mut response: Response,
    expected: &[StatusCode],
    bearer_token: &str,
) -> Result<Response, CloudError> {
    if expected.contains(&response.status()) {
        return Ok(response);
    }
    if response.status().is_redirection() {
        return Err(CloudError::new(
            ErrorKind::InvalidResponse,
            format!(
                "OpenCloud {} request returned redirect HTTP {}; redirects are not followed",
                endpoint_kind(response.url()),
                response.status().as_u16()
            ),
        ));
    }
    let status = response.status();
    let endpoint = endpoint_kind(response.url());
    let request_id = response_request_id(&response, Some(bearer_token));
    let error_code = response_error_code(&mut response, Some(bearer_token));
    let kind = match status {
        StatusCode::UNAUTHORIZED => ErrorKind::Unauthorized,
        StatusCode::FORBIDDEN => ErrorKind::Forbidden,
        StatusCode::NOT_FOUND => ErrorKind::NotFound,
        StatusCode::PRECONDITION_FAILED
        | StatusCode::CONFLICT
        | StatusCode::PRECONDITION_REQUIRED => ErrorKind::Conflict,
        StatusCode::BAD_GATEWAY | StatusCode::SERVICE_UNAVAILABLE | StatusCode::GATEWAY_TIMEOUT => {
            ErrorKind::Offline
        }
        _ => ErrorKind::InvalidResponse,
    };
    let mut message = format!(
        "OpenCloud {endpoint} request failed with HTTP {}",
        status.as_u16()
    );
    let mut diagnostics = Vec::new();
    if let Some(code) = error_code {
        diagnostics.push(format!("code={code}"));
    }
    if let Some(request_id) = request_id {
        diagnostics.push(format!("request_id={request_id}"));
    }
    if !diagnostics.is_empty() {
        message.push_str(" (");
        message.push_str(&diagnostics.join(", "));
        message.push(')');
    }
    Err(CloudError::new(kind, message))
}

fn checked_async(
    response: reqwest::Response,
    expected: &[StatusCode],
    bearer_token: &str,
) -> Result<reqwest::Response, CloudError> {
    if expected.contains(&response.status()) {
        return Ok(response);
    }
    if response.status().is_redirection() {
        return Err(CloudError::new(
            ErrorKind::InvalidResponse,
            format!(
                "OpenCloud {} request returned redirect HTTP {}; redirects are not followed",
                endpoint_kind(response.url()),
                response.status().as_u16()
            ),
        ));
    }
    let status = response.status();
    let endpoint = endpoint_kind(response.url());
    let request_id = [
        "request-id",
        "x-request-id",
        "x-correlation-id",
        "oc-request-id",
        "x-ms-request-id",
    ]
    .iter()
    .find_map(|name| response.headers().get(*name)?.to_str().ok())
    .and_then(|value| safe_diagnostic_value(value, 128, Some(bearer_token)));
    let kind = match status {
        StatusCode::UNAUTHORIZED => ErrorKind::Unauthorized,
        StatusCode::FORBIDDEN => ErrorKind::Forbidden,
        StatusCode::NOT_FOUND => ErrorKind::NotFound,
        StatusCode::PRECONDITION_FAILED
        | StatusCode::CONFLICT
        | StatusCode::PRECONDITION_REQUIRED => ErrorKind::Conflict,
        StatusCode::BAD_GATEWAY | StatusCode::SERVICE_UNAVAILABLE | StatusCode::GATEWAY_TIMEOUT => {
            ErrorKind::Offline
        }
        _ => ErrorKind::InvalidResponse,
    };
    let mut message = format!(
        "OpenCloud {endpoint} request failed with HTTP {}",
        status.as_u16()
    );
    if let Some(request_id) = request_id {
        message.push_str(&format!(" request_id={request_id}"));
    }
    Err(CloudError::new(kind, message))
}

fn endpoint_kind(url: &Url) -> &'static str {
    let segments: Vec<_> = url.path().split('/').collect();
    if segments
        .windows(2)
        .any(|pair| pair[0] == "graph" && pair[1] == "v1.0")
    {
        "Graph discovery"
    } else {
        "WebDAV"
    }
}

fn response_request_id(response: &Response, secret: Option<&str>) -> Option<String> {
    [
        "request-id",
        "x-request-id",
        "x-correlation-id",
        "oc-request-id",
        "x-ms-request-id",
    ]
    .iter()
    .find_map(|name| response.headers().get(*name)?.to_str().ok())
    .and_then(|value| safe_diagnostic_value(value, 128, secret))
}

fn response_error_code(response: &mut Response, secret: Option<&str>) -> Option<String> {
    if response
        .content_length()
        .is_some_and(|length| length > MAX_ERROR_BODY as u64)
    {
        return None;
    }
    let mut body = Vec::new();
    (&mut *response)
        .take(MAX_ERROR_BODY as u64 + 1)
        .read_to_end(&mut body)
        .ok()?;
    if body.len() > MAX_ERROR_BODY {
        return None;
    }
    let payload: Value = serde_json::from_slice(&body).ok()?;
    [
        payload.pointer("/error/code"),
        payload.get("code"),
        payload.pointer("/ocs/error/code"),
        payload.pointer("/ocs/meta/code"),
    ]
    .into_iter()
    .flatten()
    .find_map(Value::as_str)
    .and_then(|value| safe_diagnostic_value(value, 64, secret))
}

fn safe_diagnostic_value(value: &str, max_len: usize, secret: Option<&str>) -> Option<String> {
    if value.is_empty()
        || value.len() > max_len
        || !value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"._:-".contains(&byte))
        || secret.is_some_and(|secrets| {
            secrets
                .lines()
                .any(|secret| !secret.is_empty() && value.contains(secret))
        })
    {
        return None;
    }
    Some(value.to_owned())
}

fn network(error: reqwest::Error) -> CloudError {
    let category = if error.is_timeout() {
        "timed out"
    } else if error.is_connect() {
        "connection failed"
    } else if error.is_request() {
        "request failed"
    } else if error.is_body() {
        "body transfer failed"
    } else if error.is_decode() {
        "response decoding failed"
    } else {
        "transport failed"
    };
    CloudError::new(ErrorKind::Offline, format!("OpenCloud server {category}"))
}
fn response_body_error(_: io::Error) -> CloudError {
    CloudError::new(ErrorKind::Offline, "OpenCloud response ended unexpectedly")
}
fn io_error(error: io::Error) -> CloudError {
    CloudError::new(
        ErrorKind::Io,
        format!("local file operation failed: {error}"),
    )
}
fn invalid(message: &str) -> CloudError {
    CloudError::new(ErrorKind::InvalidResponse, message)
}
fn conflict(message: &str) -> CloudError {
    CloudError::new(ErrorKind::Conflict, message)
}

fn parse_http_date(value: &str) -> Option<i64> {
    // HTTP-date parsing without an additional date dependency; invalid metadata is non-fatal.
    let parts: Vec<_> = value.split_whitespace().collect();
    if parts.len() != 6 {
        return None;
    }
    let day: i64 = parts[1].parse().ok()?;
    let month = match parts[2] {
        "Jan" => 1,
        "Feb" => 2,
        "Mar" => 3,
        "Apr" => 4,
        "May" => 5,
        "Jun" => 6,
        "Jul" => 7,
        "Aug" => 8,
        "Sep" => 9,
        "Oct" => 10,
        "Nov" => 11,
        "Dec" => 12,
        _ => return None,
    };
    let year: i64 = parts[3].parse().ok()?;
    let mut time = parts[4].split(':');
    let h: i64 = time.next()?.parse().ok()?;
    let m: i64 = time.next()?.parse().ok()?;
    let s: i64 = time.next()?.parse().ok()?;
    if parts[5] != "GMT" {
        return None;
    }
    let days = days_from_civil(year, month, day)?;
    Some(days * 86_400 + h * 3_600 + m * 60 + s)
}

fn days_from_civil(year: i64, month: i64, day: i64) -> Option<i64> {
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    let y = year - i64::from(month <= 2);
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = month + if month > 2 { -3 } else { 9 };
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    Some(era * 146_097 + doe - 719_468)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::{Read, Write},
        net::TcpListener,
        sync::mpsc,
        thread,
    };

    #[test]
    fn app_token_basic_auth_covers_graph_dav_async_range_and_refuses_redirects() {
        let dav =
            crate::metadata_scope_tests::ROOT.replace("/dav/personal/", "/dav/spaces/synthetic/");
        let (server, worker) = fixture(vec![
            ("200 OK", r#"{"id":"synthetic-user"}"#.into()),
            ("207 Multi-Status", dav),
            ("206 Partial Content", "part".into()),
            (
                "302 Found\r\nLocation: http://127.0.0.1:1/never",
                String::new(),
            ),
        ]);
        let client = OpenCloudClient::new_with_app_token(
            &server,
            "synthetic-user",
            "synthetic-app-token".into(),
            &ProxyConfig::Direct,
        )
        .unwrap();
        let graph = client.server.join("graph/v1.0/me").unwrap();
        assert_eq!(client.current_user_id().unwrap(), "synthetic-user");
        let dav = client.server.join("dav/spaces/synthetic/").unwrap();
        client.propfind(&dav, "0", "/", &mut |_| Ok(())).unwrap();
        let context = RangeReadContext {
            deadline: Instant::now() + Duration::from_secs(2),
            token_generation: client.token_generation(),
        };
        let (request, secret) = client
            .request_async_with_context(Method::GET, &dav, Some(context))
            .unwrap();
        let body = async_body::run_body_operation(
            Duration::from_secs(1),
            Duration::from_secs(2),
            move |_| async move {
                let response = checked_async(
                    request
                        .header(RANGE, "bytes=0-3")
                        .send()
                        .await
                        .map_err(network)?,
                    &[StatusCode::PARTIAL_CONTENT],
                    &secret,
                )?;
                response.bytes().await.map_err(network)
            },
        )
        .unwrap();
        assert_eq!(&*body, b"part");
        assert_eq!(
            client
                .graph_get_with_context(&graph, None)
                .unwrap_err()
                .kind,
            ErrorKind::InvalidResponse
        );
        let foreign = Url::parse("https://different.example/dav/").unwrap();
        assert!(client.request(Method::GET, &foreign).is_err());
        assert!(client.request_async(Method::GET, &foreign).is_err());
        let requests = worker.join().unwrap();
        let expected = format!(
            "authorization: Basic {}",
            STANDARD.encode("synthetic-user:synthetic-app-token")
        );
        assert!(requests.iter().all(|request| request.contains(&expected)));
        assert!(requests[0].starts_with("GET /graph/v1.0/me "));
        assert!(requests[1].starts_with("PROPFIND /dav/"));
        assert!(requests[2].contains("range: bytes=0-3"));
        assert_eq!(requests.len(), 4);
    }

    #[test]
    fn app_token_rejection_is_unauthorized_without_secret_diagnostics_or_refresh() {
        let encoded = STANDARD.encode("synthetic-user:synthetic-token");
        let (server, worker) = fixture(vec![
            (
                "401 Unauthorized",
                r#"{"error":{"code":"synthetic-token"}}"#.into(),
            ),
            (
                "401 Unauthorized",
                format!(r#"{{"error":{{"code":"{encoded}"}}}}"#),
            ),
        ]);
        let client = OpenCloudClient::new_with_app_token(
            &server,
            "synthetic-user",
            "synthetic-token".into(),
            &ProxyConfig::Direct,
        )
        .unwrap();
        for _ in 0..2 {
            let error = client.spaces().unwrap_err();
            assert_eq!(error.kind, ErrorKind::Unauthorized);
            assert!(!error.to_string().contains("synthetic-token"));
            assert!(!error.to_string().contains(&encoded));
        }
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 2);
        assert!(
            requests
                .iter()
                .all(|request| request.starts_with("GET /graph/v1.0/me/drives "))
        );
    }

    #[test]
    fn app_token_validation_rotation_and_redaction_are_method_bound() {
        for (username, token) in [
            ("", "token"),
            ("u:other", "token"),
            ("u\n", "token"),
            ("u", "\n"),
            ("u", "token\r\n"),
        ] {
            assert!(validate_app_token_credentials(username, token).is_err());
        }
        assert!(validate_app_token_credentials(&"u".repeat(513), "token").is_err());
        assert!(validate_app_token_credentials("u", &"t".repeat(65_537)).is_err());
        for server in [
            "http://example.com",
            "https://cloud.example/?secret=x",
            "https://@cloud.example",
            "https://cloud.example\n",
        ] {
            assert!(validate_app_token_server(server).is_err());
        }
        let client = OpenCloudClient::new_with_app_token(
            "https://cloud.example",
            "uuid-identity",
            "synthetic-secret".into(),
            &ProxyConfig::Direct,
        )
        .unwrap();
        assert!(
            client
                .clone()
                .set_bearer_token("replacement".into())
                .is_err()
        );
        assert_eq!(client.token_generation(), 1);
        let (header, redactions) = client.authorization("synthetic-secret").unwrap();
        assert!(header.is_sensitive());
        let encoded = STANDARD.encode("uuid-identity:synthetic-secret");
        assert!(safe_diagnostic_value(&encoded, 128, Some(&redactions)).is_none());
        assert!(safe_diagnostic_value("synthetic-secret", 128, Some(&redactions)).is_none());
        let diagnostic = format!("{client:?}");
        assert!(!diagnostic.contains("synthetic-secret"));
        assert!(!diagnostic.contains(&encoded));
        let bearer = OpenCloudClient::new("https://cloud.example", "bearer-v1".into()).unwrap();
        bearer.set_bearer_token("bearer-v2".into()).unwrap();
        assert_eq!(
            bearer.authorization("bearer-v2").unwrap().0,
            "Bearer bearer-v2"
        );
    }

    #[test]
    fn vault_metadata_deadline_preserves_shorter_outer_context_and_restores_it() {
        let client = OpenCloudClient::new("https://synthetic.invalid", "synthetic".into()).unwrap();
        let outer = RangeReadContext {
            deadline: Instant::now() + Duration::from_secs(2),
            token_generation: client.token_generation(),
        };
        assert!(ACTIVE_RANGE_CONTEXT.with(Cell::get).is_none());
        {
            let _guard = RangeContextGuard::enter(outer);
            client
                .with_vault_metadata_deadline(|| {
                    let current = ACTIVE_RANGE_CONTEXT.with(Cell::get).unwrap();
                    assert_eq!(current.deadline, outer.deadline);
                    assert_eq!(current.token_generation, outer.token_generation);
                    Ok(())
                })
                .unwrap();
            assert_eq!(
                ACTIVE_RANGE_CONTEXT.with(Cell::get).unwrap().deadline,
                outer.deadline
            );
        }
        assert!(ACTIVE_RANGE_CONTEXT.with(Cell::get).is_none());
    }

    #[test]
    fn vault_metadata_deadline_refuses_expired_or_stale_outer_before_operation() {
        let client = OpenCloudClient::new("https://synthetic.invalid", "synthetic".into()).unwrap();
        for context in [
            RangeReadContext {
                deadline: Instant::now() - Duration::from_secs(1),
                token_generation: client.token_generation(),
            },
            RangeReadContext {
                deadline: Instant::now() + Duration::from_secs(2),
                token_generation: client.token_generation() + 1,
            },
        ] {
            {
                let _guard = RangeContextGuard::enter(context);
                let result = client.with_vault_metadata_deadline(|| -> Result<(), CloudError> {
                    panic!("stale admission must not run")
                });
                assert_eq!(result.unwrap_err().kind, ErrorKind::Unauthorized);
                let restored = ACTIVE_RANGE_CONTEXT.with(Cell::get).unwrap();
                assert_eq!(restored.deadline, context.deadline);
                assert_eq!(restored.token_generation, context.token_generation);
            }
            assert!(ACTIVE_RANGE_CONTEXT.with(Cell::get).is_none());
        }
    }

    #[test]
    fn vault_metadata_deadline_refuses_final_rotation_and_restores_context() {
        let client = OpenCloudClient::new("https://synthetic.invalid", "synthetic".into()).unwrap();
        let result = client.with_vault_metadata_deadline(|| {
            client.set_bearer_token("synthetic-rotated".into())?;
            Ok("must not publish")
        });
        assert_eq!(result.unwrap_err().kind, ErrorKind::Unauthorized);
        assert!(ACTIVE_RANGE_CONTEXT.with(Cell::get).is_none());
    }

    #[test]
    fn vault_metadata_deadline_refuses_final_expiry_and_preserves_operation_errors() {
        let client = OpenCloudClient::new("https://synthetic.invalid", "synthetic".into()).unwrap();
        let outer = RangeReadContext {
            deadline: Instant::now() + Duration::from_millis(200),
            token_generation: client.token_generation(),
        };
        {
            let _guard = RangeContextGuard::enter(outer);
            let mut operation_entered = false;
            let result = client.with_vault_metadata_deadline(|| {
                operation_entered = true;
                thread::sleep(
                    outer.deadline.saturating_duration_since(Instant::now())
                        + Duration::from_millis(1),
                );
                Ok("must not publish")
            });
            assert!(
                operation_entered,
                "must exercise post-operation expiry refusal"
            );
            assert_eq!(result.unwrap_err().kind, ErrorKind::Unauthorized);
            assert_eq!(
                ACTIVE_RANGE_CONTEXT.with(Cell::get).unwrap().deadline,
                outer.deadline
            );
        }
        let result: Result<(), CloudError> =
            client.with_vault_metadata_deadline(|| Err(conflict("synthetic operation failed")));
        assert_eq!(result.unwrap_err().kind, ErrorKind::Conflict);
        assert!(ACTIVE_RANGE_CONTEXT.with(Cell::get).is_none());
    }

    #[test]
    fn token_generation_completion_lease_serializes_rotation_and_shared_clients() {
        let client = OpenCloudClient::new("https://cloud.example", "token-v1".into()).unwrap();
        let same_client = client.clone();
        let worker_client = client.clone();
        let (admitted_tx, admitted_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let worker = thread::spawn(move || {
            worker_client
                .with_token_generations(&same_client, 1, 1, || {
                    admitted_tx.send(()).unwrap();
                    release_rx.recv().unwrap();
                })
                .unwrap();
        });
        admitted_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        let rotation_client = client.clone();
        let (rotation_started_tx, rotation_started_rx) = mpsc::channel();
        let (rotated_tx, rotated_rx) = mpsc::channel();
        let rotation = thread::spawn(move || {
            rotation_started_tx.send(()).unwrap();
            rotation_client.set_bearer_token("token-v2".into()).unwrap();
            rotated_tx.send(()).unwrap();
        });
        rotation_started_rx
            .recv_timeout(Duration::from_secs(2))
            .unwrap();
        assert!(
            rotated_rx.recv_timeout(Duration::from_millis(20)).is_err(),
            "token rotation must wait for an admitted completion"
        );
        release_tx.send(()).unwrap();
        worker.join().unwrap();
        rotated_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        rotation.join().unwrap();
        assert_eq!(client.token_generation(), 2);
    }

    #[cfg(feature = "synthetic-test-ca")]
    #[test]
    fn synthetic_ca_origin_is_limited_to_https_ip_loopback() {
        assert_eq!(
            normalize_synthetic_ca_origin("https://127.0.0.1:18443")
                .unwrap()
                .as_str(),
            "https://127.0.0.1:18443"
        );
        assert!(normalize_synthetic_ca_origin("https://localhost:18443").is_err());
        assert!(normalize_synthetic_ca_origin("https://example.com").is_err());
        assert!(normalize_synthetic_ca_origin("http://127.0.0.1:18443").is_err());
        assert!(normalize_synthetic_ca_origin("https://127.0.0.1:18443/path").is_err());
    }

    #[test]
    fn range_etag_requires_a_strong_quoted_entity_tag() {
        assert!(is_strong_etag("\"revision-1\""));
        assert!(!is_strong_etag("W/\"revision-1\""));
        assert!(!is_strong_etag("*"));
        assert!(!is_strong_etag("revision-1"));
        assert!(!is_strong_etag("\"bad\"tag\""));
        assert!(!is_strong_etag("\"line\nfeed\""));
    }

    #[test]
    fn transfer_timeout_scales_and_saturates_safely() {
        assert_eq!(transfer_timeout(0).as_secs(), TRANSFER_TIMEOUT_BASE_SECS);
        assert_eq!(
            transfer_timeout(1).as_secs(),
            TRANSFER_TIMEOUT_BASE_SECS + 1
        );
        assert_eq!(
            transfer_timeout(TRANSFER_MIN_BYTES_PER_SECOND).as_secs(),
            TRANSFER_TIMEOUT_BASE_SECS + 1
        );
        assert_eq!(
            transfer_timeout(TRANSFER_MIN_BYTES_PER_SECOND + 1).as_secs(),
            TRANSFER_TIMEOUT_BASE_SECS + 2
        );
        let bytes_at_cap = (TRANSFER_TIMEOUT_MAX_SECS - TRANSFER_TIMEOUT_BASE_SECS)
            * TRANSFER_MIN_BYTES_PER_SECOND;
        assert_eq!(
            transfer_timeout(bytes_at_cap).as_secs(),
            TRANSFER_TIMEOUT_MAX_SECS
        );
        assert_eq!(
            transfer_timeout(bytes_at_cap + 1).as_secs(),
            TRANSFER_TIMEOUT_MAX_SECS
        );
        assert_eq!(
            transfer_timeout(u64::MAX).as_secs(),
            TRANSFER_TIMEOUT_MAX_SECS
        );
    }

    #[test]
    fn rate_limited_deadline_uses_hard_cap_while_range_context_stays_strict() {
        use std::num::NonZeroU64;

        let budget = TransferBudget::new();
        let unlimited_deadline =
            transfer_timeout_with_budget(&budget, TransferDirection::Upload, 10_000_000);
        assert_eq!(
            unlimited_deadline,
            Duration::from_secs(TRANSFER_TIMEOUT_MAX_SECS),
            "a request that starts unlimited must tolerate a later live cap"
        );
        budget.set_limits(crate::transfer_budget::TransferLimits {
            upload_bytes_per_second: Some(NonZeroU64::new(1).unwrap()),
            download_bytes_per_second: Some(NonZeroU64::new(1).unwrap()),
        });
        let upload_deadline =
            transfer_timeout_with_budget(&budget, TransferDirection::Upload, 10_000_000);
        let download_deadline =
            transfer_timeout_with_budget(&budget, TransferDirection::Download, 10_000_000);
        assert_eq!(
            upload_deadline,
            Duration::from_secs(TRANSFER_TIMEOUT_MAX_SECS)
        );
        assert_eq!(upload_deadline, unlimited_deadline);
        assert_eq!(
            download_deadline,
            Duration::from_secs(TRANSFER_TIMEOUT_MAX_SECS)
        );

        // A running request uses a fixed hard bound instead of a stale
        // estimate; lowering the shared cap cannot make it time out early.
        budget.set_limits(crate::transfer_budget::TransferLimits {
            upload_bytes_per_second: Some(NonZeroU64::new(1).unwrap()),
            download_bytes_per_second: Some(NonZeroU64::new(1).unwrap()),
        });
        assert_eq!(
            transfer_timeout_with_budget(&budget, TransferDirection::Upload, u64::MAX),
            upload_deadline
        );

        let context = RangeReadContext {
            deadline: Instant::now() + Duration::from_millis(30),
            token_generation: 1,
        };
        let callback_deadline =
            transfer_timeout_for_context(context, &budget, TransferDirection::Download, 10_000_000)
                .unwrap();
        assert!(callback_deadline <= Duration::from_millis(30));
        assert!(callback_deadline > Duration::ZERO);
        let expired = RangeReadContext {
            deadline: Instant::now() - Duration::from_millis(1),
            token_generation: 1,
        };
        assert!(
            transfer_timeout_for_context(expired, &budget, TransferDirection::Download, 1,)
                .is_err()
        );
    }

    #[test]
    fn proxy_config_is_bounded_and_never_accepts_url_credentials_or_components() {
        assert!(ProxyConfig::System.validate().is_ok());
        assert!(ProxyConfig::Direct.validate().is_ok());
        for url in [
            "http://proxy.example:8080",
            "https://proxy.example",
            "http://user@proxy.example:8080",
            "http://:pass@proxy.example:8080",
            "http://proxy.example:8080/path",
            "http://proxy.example:8080/?token=x",
            "ftp://proxy.example:21",
            " http://proxy.example:8080",
        ] {
            let proxy = ProxyConfig::Explicit { url: url.into() };
            let result = proxy.validate();
            if matches!(url, "http://proxy.example:8080" | "https://proxy.example") {
                assert!(result.is_ok(), "valid proxy rejected: {url}");
            } else {
                assert!(result.is_err(), "unsafe proxy accepted: {url}");
            }
            if let Err(error) = result {
                assert!(!error.to_string().contains(url));
            }
        }
        assert!(
            ProxyConfig::Explicit {
                url: "x".repeat(2_049)
            }
            .validate()
            .is_err()
        );
    }

    #[test]
    fn explicit_proxy_receives_cloud_tls_connect_and_no_bearer_token() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let proxy_address = listener.local_addr().unwrap();
        let proxy_server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            let mut byte = [0_u8; 1];
            while !request.ends_with(b"\r\n\r\n") {
                stream.read_exact(&mut byte).unwrap();
                request.push(byte[0]);
            }
            stream
                .write_all(
                    b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                )
                .unwrap();
            String::from_utf8(request).unwrap()
        });
        let proxy = ProxyConfig::Explicit {
            url: format!("http://{proxy_address}"),
        };
        let client = OpenCloudClient::new_with_proxy(
            "https://cloud.example",
            "never-forward-this-token".into(),
            &proxy,
        )
        .unwrap();
        assert!(client.spaces().is_err());
        let request = proxy_server.join().unwrap();
        assert!(
            request.starts_with("CONNECT cloud.example:443 "),
            "{request}"
        );
        assert!(!request.contains("never-forward-this-token"));
    }

    #[test]
    fn async_content_body_uses_the_configured_proxy() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let proxy_address = listener.local_addr().unwrap();
        let proxy_server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            let mut byte = [0_u8; 1];
            while !request.ends_with(b"\r\n\r\n") {
                stream.read_exact(&mut byte).unwrap();
                request.push(byte[0]);
                assert!(request.len() < 16 * 1024);
            }
            stream
                .write_all(
                    b"HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nproxied",
                )
                .unwrap();
            String::from_utf8(request).unwrap()
        });
        let proxy = ProxyConfig::Explicit {
            url: format!("http://{proxy_address}"),
        };
        let client = OpenCloudClient::new_with_proxy(
            "http://127.0.0.1:9",
            "synthetic-test-token".into(),
            &proxy,
        )
        .unwrap();
        let url = client.server.join("/objects/item").unwrap();
        let (request, token) = client.request_async(Method::GET, &url).unwrap();
        let budget = client.transfer_budget();
        let body = async_body::run_body_operation(
            Duration::from_secs(1),
            Duration::from_secs(2),
            move |progress| async move {
                let mut response = checked_async(
                    request.send().await.map_err(network)?,
                    &[StatusCode::OK],
                    &token,
                )?;
                let mut output = async_body::VecAsyncWriter::default();
                async_body::copy_response_body(
                    &mut response,
                    &mut output,
                    7,
                    &budget,
                    || false,
                    &progress,
                )
                .await?;
                Ok(output.into_inner())
            },
        )
        .unwrap();
        assert_eq!(&*body, b"proxied");
        let request = proxy_server.join().unwrap();
        assert!(
            request.starts_with("GET http://127.0.0.1:9/objects/item HTTP/1.1"),
            "{request}"
        );
        assert!(
            request
                .to_ascii_lowercase()
                .contains("authorization: bearer synthetic-test-token")
        );
    }

    #[test]
    fn explicit_proxy_carries_graph_discovery_and_dav_listing() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let proxy_address = listener.local_addr().unwrap();
        let worker = thread::spawn(move || {
            let graph = r#"{"value":[{"id":"drive-1","name":"Personal","driveType":"personal","root":{"id":"root","webDavUrl":"http://127.0.0.1:9/dav/personal/"}}]}"#;
            let root = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontentlength>0</d:getcontentlength><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#;
            let empty_listing = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontentlength>0</d:getcontentlength><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#;
            let mut requests = Vec::new();
            for index in 0..4 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut headers = Vec::new();
                let mut byte = [0_u8; 1];
                while !headers.ends_with(b"\r\n\r\n") {
                    stream.read_exact(&mut byte).unwrap();
                    headers.push(byte[0]);
                    assert!(headers.len() < 16 * 1024);
                }
                let header_text = String::from_utf8(headers).unwrap();
                let length = header_text
                    .lines()
                    .find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        name.eq_ignore_ascii_case("content-length")
                            .then(|| value.trim().parse::<usize>().ok())
                            .flatten()
                    })
                    .unwrap_or(0);
                assert!(length < 4096);
                let mut body = vec![0; length];
                if length > 0 {
                    stream.read_exact(&mut body).unwrap();
                }
                requests.push(format!("{header_text}BODY_BYTES={}", body.len()));
                let (status, content_type, response_body) = match index {
                    0 | 1 => ("200 OK", "application/json", graph),
                    2 => ("207 Multi-Status", "application/xml", root),
                    _ => ("207 Multi-Status", "application/xml", empty_listing),
                };
                write!(stream, "HTTP/1.1 {status}\r\nContent-Length: {}\r\nContent-Type: {content_type}\r\nConnection: close\r\n\r\n", response_body.len()).unwrap();
                stream.write_all(response_body.as_bytes()).unwrap();
            }
            requests
        });
        let proxy = ProxyConfig::Explicit {
            url: format!("http://{proxy_address}"),
        };
        let client = OpenCloudClient::new_with_proxy(
            "http://127.0.0.1:9",
            "proxy-fixture-token".into(),
            &proxy,
        )
        .unwrap();
        let spaces = client.spaces().unwrap();
        assert_eq!(spaces.len(), 1);
        let mut entries = Vec::new();
        client
            .list("drive-1", "/", &mut |entry| {
                entries.push(entry);
                Ok(())
            })
            .unwrap();
        assert!(entries.is_empty());

        let requests = worker.join().unwrap();
        assert!(requests[0].starts_with("GET http://127.0.0.1:9/graph/v1.0/me/drives "));
        assert!(requests[1].starts_with("GET http://127.0.0.1:9/graph/v1.0/me/drives "));
        assert!(requests[2].starts_with("PROPFIND http://127.0.0.1:9/dav/personal/ "));
        assert!(requests[3].starts_with("PROPFIND http://127.0.0.1:9/dav/personal/ "));
        assert!(requests.iter().all(|request| {
            request
                .to_ascii_lowercase()
                .contains("authorization: bearer proxy-fixture-token")
        }));
    }

    pub(super) fn fixture(
        responses: Vec<(&'static str, String)>,
    ) -> (String, thread::JoinHandle<Vec<String>>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server_authority = address.to_string();
        let worker = thread::spawn(move || {
            let mut seen = Vec::new();
            for (status, body) in responses {
                let (mut stream, _) = listener.accept().unwrap();
                let mut request = Vec::new();
                let mut chunk = [0u8; 1];
                while !request.ends_with(b"\r\n\r\n") {
                    if stream.read_exact(&mut chunk).is_err() {
                        break;
                    }
                    request.push(chunk[0]);
                }
                let header = String::from_utf8_lossy(&request).to_string();
                let length = header
                    .lines()
                    .find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        name.eq_ignore_ascii_case("content-length")
                            .then(|| value.trim().parse::<usize>().ok())
                            .flatten()
                    })
                    .unwrap_or(0);
                let mut rest = vec![0; length];
                if length > 0 {
                    let _ = stream.read_exact(&mut rest);
                }
                seen.push(format!("{header}\nBODY_BYTES={}", rest.len()));
                if status == "STALL" {
                    if header.starts_with("PUT ") {
                        thread::sleep(Duration::from_millis(250));
                        break;
                    }
                    stream
                        .write_all(
                            b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n",
                        )
                        .unwrap();
                    stream.flush().unwrap();
                    // Keep the body incomplete long enough for the production
                    // client watchdog to cancel its request future.
                    thread::sleep(Duration::from_millis(250));
                    break;
                }
                let body = body.replace("127.0.0.1:PORT", &server_authority);
                let response_body = body.as_bytes();
                write!(stream, "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\nContent-Type: application/xml\r\n\r\n", response_body.len()).unwrap();
                stream.write_all(response_body).unwrap();
            }
            seen
        });
        (format!("http://{address}"), worker)
    }

    #[test]
    fn namespace_probe_bounds_a_connected_server_that_never_responds() {
        use std::sync::mpsc;

        let listener = TcpListener::bind("127.0.0.1:0").expect("bind stalled Graph fixture");
        let server = format!("http://{}", listener.local_addr().unwrap());
        let (accepted_tx, accepted_rx) = mpsc::channel();
        let worker = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("Graph probe request");
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .expect("set fixture read deadline");
            accepted_tx.send(()).expect("signal accepted request");
            let mut request = [0_u8; 1024];
            while stream.read(&mut request).unwrap_or(0) > 0 {}
            // Deliberately send no HTTP response. Reqwest closes the socket at
            // the namespace-probe deadline, allowing this fixture to exit.
        });
        let client = OpenCloudClient::new_for_namespace_probe(&server, "fixture-access".into())
            .expect("bounded namespace-probe client");

        let started = Instant::now();
        let error = client
            .spaces()
            .expect_err("stalled Graph endpoint must not block startup");
        let elapsed = started.elapsed();
        assert_eq!(error.kind, ErrorKind::Offline);
        assert!(accepted_rx.recv_timeout(Duration::from_secs(1)).is_ok());
        assert!(
            elapsed < Duration::from_secs(8),
            "startup namespace probe exceeded its bounded deadline: {elapsed:?}"
        );
        worker
            .join()
            .expect("stalled Graph fixture exits on client timeout");
    }

    pub(super) const GRAPH: &str = r#"{"value":[{"id":"drive-1","name":"Personal","driveType":"personal","root":{"id":"root","webDavUrl":"http://127.0.0.1:PORT/dav/personal/"}}]}"#;

    #[test]
    fn captured_server_origin_uses_existing_tls_policy_and_rejects_raw_url_ambiguity() {
        for origin in ["https://fixture.invalid", "http://127.0.0.1:32123"] {
            assert!(validate_captured_server_origin(origin).is_ok());
        }
        for origin in [
            "",
            " https://fixture.invalid",
            "https://fixture.invalid ",
            "https://fixture.invalid\n",
            "https://fixture.in\tvalid",
            "https://user@fixture.invalid",
            "https://user:secret@fixture.invalid",
            "https://@fixture.invalid",
            "https://fixture.invalid?token=synthetic",
            "https://fixture.invalid#fragment",
            "http://fixture.invalid",
            "http://localhost",
            "ftp://fixture.invalid",
            "https:///",
        ] {
            assert!(
                validate_captured_server_origin(origin).is_err(),
                "malformed or disallowed captured origin accepted"
            );
        }
        assert!(validate_captured_server_origin(&"x".repeat(2_049)).is_err());
    }

    #[test]
    fn client_rejects_non_loopback_http_and_redacts_debug() {
        assert!(OpenCloudClient::new("http://example.com", "secret-token".into()).is_err());
        let client = OpenCloudClient::new("http://127.0.0.1:1234", "secret-token".into()).unwrap();
        assert!(!format!("{client:?}").contains("secret-token"));
    }

    #[test]
    fn paths_reject_traversal_and_parser_rejects_hostile_href() {
        assert!(validate_logical_path("/../../etc").is_err());
        let xml = br#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>http://evil.example/x</d:href><d:propstat><d:prop><d:resourcetype/><d:getetag>\"x\"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#;
        let requested = Url::parse("https://cloud.example/dav/").unwrap();
        assert!(parse_multistatus(xml, &requested, "/", &mut |_| Ok(())).is_err());
    }

    #[test]
    fn redirects_are_not_followed_and_graph_pages_are_origin_bound() {
        let (server, worker) = fixture(vec![("302 Found", String::new())]);
        let client = OpenCloudClient::new(&server, "secret-token".into()).unwrap();
        assert_eq!(
            client.spaces().unwrap_err().kind,
            ErrorKind::InvalidResponse
        );
        let requests = worker.join().unwrap();
        assert!(
            requests[0]
                .to_ascii_lowercase()
                .contains("authorization: bearer secret-token")
        );
        assert!(requests[0].starts_with("GET /graph/v1.0/me/drives"));
    }

    #[test]
    fn list_stream_boundary_returns_only_direct_children_and_marks_vault_directory() {
        let xml = r#"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontentlength>0</d:getcontentlength><d:getetag>"root"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/dav/personal/notes.txt</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>3</d:getcontentlength><d:getetag>"a1"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/dav/personal/.vault/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontentlength>0</d:getcontentlength><d:getetag>"vault"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned()),
            ("207 Multi-Status", xml),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let mut entries = Vec::new();
        client
            .list("drive-1", "/", &mut |entry| {
                entries.push(entry);
                Ok(())
            })
            .unwrap();
        worker.join().unwrap();
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].path, "/notes.txt");
        assert_eq!(entries[0].size, 3);
        assert!(entries[1].encrypted);
        assert_eq!(entries[1].path, "/.vault");
    }

    #[test]
    fn dav_vault_signals_cover_suffix_content_type_and_integrity_id() {
        let xml = r#"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:v="ocrclone"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/dav/personal/Secret.VAULT/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>suffix</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/dav/personal/Mime/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontenttype>Application/Vnd.OpenCloud.Vault</d:getcontenttype><d:getetag>mime</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/dav/personal/Token/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><v:integrity-id>vault-key-token</v:integrity-id><d:getetag>token</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/dav/personal/Ordinary/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontenttype>httpd/unix-directory</d:getcontenttype><v:integrity-id></v:integrity-id><d:getetag>ordinary</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#;
        let requested = Url::parse("https://cloud.example/dav/personal/").unwrap();
        let mut entries = Vec::new();
        parse_multistatus(xml.as_bytes(), &requested, "/", &mut |entry| {
            entries.push(entry);
            Ok(())
        })
        .unwrap();
        assert_eq!(entries.len(), 5);
        assert!(entries[1].encrypted, "case-insensitive .vault suffix");
        assert!(entries[2].encrypted, "DAV getcontenttype");
        assert!(entries[3].encrypted, "non-empty ocrclone integrity-id");
        assert!(!entries[4].encrypted, "empty integrity-id marks no vault");
    }

    #[test]
    fn ordinary_dav_requests_reject_vault_descendants_before_network_access() {
        let (server, worker) = fixture(vec![("200 OK", GRAPH.to_owned())]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let error = client
            .stat("drive-1", "/Ordinary/Secret.VaUlT/child.txt")
            .unwrap_err();
        assert_eq!(error.kind, ErrorKind::Unsupported);
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 1, "only Graph discovery should be sent");
        assert!(requests[0].starts_with("GET /graph/v1.0/me/drives"));
    }

    #[test]
    fn download_rejects_metadata_marked_ancestor_before_get() {
        let root = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let ordinary = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/Workspace/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>workspace</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let marked = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/Workspace/Secret/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontenttype>application/vnd.opencloud.vault</d:getcontenttype><d:getetag>secret</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", root),
            ("207 Multi-Status", ordinary),
            ("207 Multi-Status", marked),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let destination = tempfile::NamedTempFile::new().unwrap();
        let error = client
            .download(
                "drive-1",
                "/Workspace/Secret/child.txt",
                None,
                destination.path(),
            )
            .unwrap_err();
        assert_eq!(error.kind, ErrorKind::Unsupported, "{error}");
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 5, "stop after marked ancestor metadata");
        assert!(
            requests
                .iter()
                .all(|request| !request.starts_with("GET /dav/"))
        );
    }

    #[test]
    fn upload_rejects_integrity_marked_ancestor_before_put() {
        let root = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let ordinary = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/Workspace/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>workspace</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let marked = r#"<d:multistatus xmlns:d="DAV:" xmlns:v="ocrclone"><d:response><d:href>/dav/personal/Workspace/Secret/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><v:integrity-id>vault-key</v:integrity-id><d:getetag>secret</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", root),
            ("207 Multi-Status", ordinary),
            ("207 Multi-Status", marked),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let source = tempfile::NamedTempFile::new().unwrap();
        assert_eq!(
            client
                .upload(
                    "drive-1",
                    "/Workspace/Secret/child.txt",
                    source.path(),
                    WriteCondition::Absent,
                )
                .unwrap_err()
                .kind,
            ErrorKind::Unsupported
        );
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 4, "stop after marked ancestor metadata");
        assert!(requests.iter().all(|request| !request.starts_with("PUT /")));
    }

    #[test]
    fn vault_ancestor_check_rejects_mismatched_depth_zero_href() {
        let wrong_root = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/innocent/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>wrong</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", wrong_root),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        assert_eq!(
            client
                .stat("drive-1", "/Workspace/file.txt")
                .unwrap_err()
                .kind,
            ErrorKind::InvalidResponse
        );
        let requests = worker.join().unwrap();
        assert_eq!(
            requests.len(),
            2,
            "no transfer follows a mismatched ancestor href"
        );
    }

    #[test]
    fn list_rejects_encrypted_scope_from_depth_one_response_before_emitting() {
        let ordinary_root = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let changed_root = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontenttype>application/vnd.opencloud.vault</d:getcontenttype><d:getetag>vault</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/dav/personal/child.txt</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>1</d:getcontentlength><d:getetag>child</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", ordinary_root),
            ("207 Multi-Status", changed_root),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let mut emitted = 0;
        assert_eq!(
            client
                .list("drive-1", "/", &mut |_| {
                    emitted += 1;
                    Ok(())
                })
                .unwrap_err()
                .kind,
            ErrorKind::Unsupported
        );
        worker.join().unwrap();
        assert_eq!(emitted, 0);
    }

    #[test]
    fn graph_vault_space_name_and_root_markers_block_dav_operations() {
        let graph = r#"{"value":[{"id":"drive-1","name":"Personal","driveType":"personal","root":{"id":"root","webDavUrl":"http://127.0.0.1:PORT/dav/personal/"}},{"id":"vault","name":"Encrypted Space","root":{"id":"vault-root","webDavUrl":"http://127.0.0.1:PORT/dav/vault/","@libre.graph.contentType":"APPLICATION/VND.OPENCLOUD.VAULT"}},{"id":"suffix","name":"Archive.VAULT","root":{"id":"suffix-root","webDavUrl":"http://127.0.0.1:PORT/dav/suffix/"}}]}"#.to_owned();
        let (server, worker) = fixture(vec![("200 OK", graph.clone()), ("200 OK", graph)]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        assert!(client.stat("vault", "/file").unwrap_err().kind == ErrorKind::Unsupported);
        assert!(client.stat("suffix", "/file").unwrap_err().kind == ErrorKind::Unsupported);
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 2, "Graph discovery only; no DAV requests");
        assert!(
            requests
                .iter()
                .all(|request| request.starts_with("GET /graph/v1.0/me/drives"))
        );
    }

    #[test]
    fn failed_listing_does_not_report_a_complete_snapshot() {
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned()),
            ("500 Internal Server Error", String::new()),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let mut emitted = 0;
        let result = client.list("drive-1", "/", &mut |_| {
            emitted += 1;
            Ok(())
        });
        assert!(result.is_err());
        assert_eq!(emitted, 0);
        worker.join().unwrap();
    }

    #[test]
    fn direct_delete_rejects_root_aliases_without_network_requests() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let server = format!("http://{}", listener.local_addr().unwrap());
        let client = OpenCloudClient::new(&server, "synthetic-token".into()).unwrap();
        for path in ["", "/", "//", "///"] {
            let error = client.delete("drive-1", path, "root-etag").unwrap_err();
            assert_eq!(error.kind, ErrorKind::Unsupported);
            assert!(error.message.contains("Space root"));
        }
        assert_eq!(
            listener.accept().unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
    }

    #[test]
    fn direct_rename_rejects_root_aliases_without_network_requests() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let server = format!("http://{}", listener.local_addr().unwrap());
        let client = OpenCloudClient::new(&server, "synthetic-token".into()).unwrap();
        for alias in ["", "/", "//", "///"] {
            for (from, to) in [(alias, "/moved"), ("/item.txt", alias), (alias, alias)] {
                let error = client.rename("drive-1", from, to, "unused").unwrap_err();
                assert_eq!(error.kind, ErrorKind::Unsupported);
                assert!(error.message.contains("Space root"));
            }
        }
        assert_eq!(
            listener.accept().unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
    }

    #[test]
    fn direct_rename_keeps_conditional_nonoverwriting_move_for_ordinary_paths() {
        let root = r#"<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>"root"</d:getetag><oc:permissions>RDNVW</oc:permissions></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let source = r#"<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/personal/source.txt</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>4</d:getcontentlength><d:getetag>"old"</d:getetag><oc:fileid>same-file</oc:fileid><oc:permissions>RDNVW</oc:permissions></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let renamed = source.replace("source.txt", "renamed.txt");
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", root.clone()),
            ("207 Multi-Status", source),
            ("207 Multi-Status", root.clone()),
            ("404 Not Found", String::new()),
            ("201 Created", String::new()),
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", root),
            ("207 Multi-Status", renamed),
        ]);
        let client = OpenCloudClient::new(&server, "synthetic-token".into()).unwrap();
        let result = client
            .rename("drive-1", "/source.txt", "/renamed.txt", "\"old\"")
            .unwrap();
        assert_eq!(result.id, "same-file");
        assert_eq!(result.path, "/renamed.txt");
        let requests = worker.join().unwrap();
        let moves: Vec<_> = requests
            .iter()
            .filter(|request| request.starts_with("MOVE "))
            .collect();
        assert_eq!(moves.len(), 1);
        assert!(moves[0].starts_with("MOVE /dav/personal/source.txt "));
        let headers = moves[0].to_ascii_lowercase();
        assert!(headers.contains("if-match: \"old\""));
        assert!(headers.contains("overwrite: f"));
        assert!(headers.contains(&format!("destination: {server}/dav/personal/renamed.txt")));
    }

    #[test]
    fn rate_limited_http_response_is_not_classified_as_transport_offline() {
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("429 Too Many Requests", String::new()),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let error = client
            .list("drive-1", "/", &mut |_| Ok(()))
            .expect_err("rate limiting is a server response, not an offline transport failure");
        assert_eq!(error.kind, ErrorKind::InvalidResponse);
        assert!(error.message.contains("HTTP 429"));
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 2);
    }

    #[test]
    fn http_error_reports_only_safe_graph_code_and_request_id() {
        let body = r#"{"error":{"code":"InternalServerError","message":"request failed for bearer secret-token"}}"#.to_owned();
        let (server, worker) = fixture(vec![(
            "500 Internal Server Error\r\nX-Request-ID: req-7a21",
            body,
        )]);
        let client = OpenCloudClient::new(&server, "secret-token".into()).unwrap();
        let error = client.spaces().unwrap_err();
        worker.join().unwrap();
        assert!(error.message.contains("Graph discovery"));
        assert!(error.message.contains("HTTP 500"));
        assert!(error.message.contains("code=InternalServerError"));
        assert!(error.message.contains("request_id=req-7a21"));
        assert!(!error.message.contains("secret-token"));
        assert!(!error.message.contains("for bearer"));
    }

    #[test]
    fn malformed_or_oversized_error_body_is_not_reflected() {
        let malformed = "not-json secret-token".to_owned();
        let (server, worker) = fixture(vec![("500 Internal Server Error", malformed)]);
        let client = OpenCloudClient::new(&server, "secret-token".into()).unwrap();
        let error = client.spaces().unwrap_err();
        worker.join().unwrap();
        assert!(error.message.contains("Graph discovery"));
        assert!(!error.message.contains("not-json"));
        assert!(!error.message.contains("secret-token"));
        assert!(!error.message.contains("code="));

        let oversized = format!(
            r#"{{"error":{{"code":"ShouldNotBeParsed"}},"padding":"{}"}}"#,
            "x".repeat(MAX_ERROR_BODY)
        );
        let (server, worker) = fixture(vec![("500 Internal Server Error", oversized)]);
        let client = OpenCloudClient::new(&server, "another-secret".into()).unwrap();
        let error = client.spaces().unwrap_err();
        worker.join().unwrap();
        assert!(!error.message.contains("ShouldNotBeParsed"));
        assert!(!error.message.contains("padding"));

        let body = r#"{"error":{"code":"another-secret"}}"#.to_owned();
        let (server, worker) = fixture(vec![(
            "500 Internal Server Error\r\nX-Request-ID: another-secret",
            body,
        )]);
        let client = OpenCloudClient::new(&server, "another-secret".into()).unwrap();
        let error = client.spaces().unwrap_err();
        worker.join().unwrap();
        assert!(!error.message.contains("another-secret"));
        assert!(!error.message.contains("code="));
        assert!(!error.message.contains("request_id="));
    }

    #[test]
    fn conditional_delete_maps_etag_mismatch_to_conflict() {
        let writable_target = r#"<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/personal/stale.txt</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>3</d:getcontentlength><d:getetag>"old"</d:getetag><oc:permissions>RDNVW</oc:permissions></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned()),
            ("207 Multi-Status", writable_target),
            ("412 Precondition Failed", String::new()),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let error = client
            .delete("drive-1", "/stale.txt", "\"old\"")
            .unwrap_err();
        assert_eq!(error.kind, ErrorKind::Conflict);
        assert!(
            error
                .message
                .contains("OpenCloud WebDAV request failed with HTTP 412")
        );
        let requests = worker.join().unwrap();
        assert!(
            requests[3]
                .to_ascii_lowercase()
                .contains("if-match: \"old\"")
        );
    }

    #[test]
    fn download_keeps_existing_destination_when_final_remote_stat_fails() {
        let stat = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/file.txt</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>3</d:getcontentlength><d:getetag>"v1"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned()),
            ("207 Multi-Status", stat),
            ("200 OK", "new".to_owned()),
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned()),
            ("500 Internal Server Error", String::new()),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let destination = dir.path().join("destination.txt");
        std::fs::write(&destination, b"keep").unwrap();
        assert!(
            client
                .download("drive-1", "/file.txt", Some("\"v1\""), &destination)
                .is_err()
        );
        assert_eq!(std::fs::read(&destination).unwrap(), b"keep");
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
        worker.join().unwrap();
    }

    #[test]
    fn stat_rejects_a_dav_response_for_a_different_path() {
        let wrong = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/other.txt</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>1</d:getcontentlength><d:getetag>"v1"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned()),
            ("207 Multi-Status", wrong),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        assert_eq!(
            client.stat("drive-1", "/requested.txt").unwrap_err().kind,
            ErrorKind::InvalidResponse
        );
        worker.join().unwrap();
    }

    #[test]
    fn spaces_report_root_permissions_and_vault_markers() {
        let graph = r#"{"value":[{"id":"drive-1","name":"Personal","driveType":"personal","root":{"id":"root","webDavUrl":"http://127.0.0.1:PORT/dav/personal/","permissions":"R"}},{"id":"vault","name":"Vault","root":{"id":"vault-root","webDavUrl":"http://127.0.0.1:PORT/dav/vault/","@libre.graph.contentType":"application/vnd.opencloud.vault"}}]}"#.to_owned();
        let (server, worker) = fixture(vec![("200 OK", graph)]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let spaces = client.spaces().unwrap();
        worker.join().unwrap();
        let personal = spaces.iter().find(|space| space.id == "drive-1").unwrap();
        let vault = spaces.iter().find(|space| space.id == "vault").unwrap();
        assert!(!personal.writable);
        assert!(vault.encrypted);
    }

    #[test]
    fn upload_rejects_a_dav_stat_marked_read_only() {
        let readonly = r#"<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/personal/upload.bin</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>0</d:getcontentlength><d:getetag>"old"</d:getetag><oc:permissions>R</oc:permissions></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned()),
            ("207 Multi-Status", readonly),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let source = tempfile::NamedTempFile::new().unwrap();
        assert_eq!(
            client
                .upload(
                    "drive-1",
                    "/upload.bin",
                    source.path(),
                    WriteCondition::Match("old".into())
                )
                .unwrap_err()
                .kind,
            ErrorKind::Forbidden
        );
        worker.join().unwrap();
    }

    #[test]
    fn upload_rejects_a_read_only_space_before_webdav_mutation() {
        let graph = r#"{"value":[{"id":"drive-1","name":"Personal","driveType":"personal","root":{"id":"root","webDavUrl":"http://127.0.0.1:PORT/dav/personal/","permissions":"R"}}]}"#.to_owned();
        let (server, worker) = fixture(vec![("200 OK", graph)]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let source = tempfile::NamedTempFile::new().unwrap();
        assert_eq!(
            client
                .upload(
                    "drive-1",
                    "/upload.bin",
                    source.path(),
                    WriteCondition::Absent
                )
                .unwrap_err()
                .kind,
            ErrorKind::Forbidden
        );
        worker.join().unwrap();
    }

    #[test]
    fn scoped_transfer_requires_matching_identity_addressed_space_url() {
        let client = OpenCloudClient::new("http://127.0.0.1:18448/", "token".into()).unwrap();
        let mut selected = CloudSpace {
            id: "storage$space".into(),
            name: "Personal".into(),
            dav_url: "http://127.0.0.1:18448/prefix/dav/spaces/storage%24space/".into(),
            personal: true,
            writable: true,
            encrypted: false,
        };
        client
            .validate_identity_addressed_root(&selected, "storage$space!root")
            .unwrap();
        selected.dav_url.pop();
        assert_eq!(
            client
                .validate_identity_addressed_root(&selected, "storage$space!root")
                .unwrap()
                .as_str(),
            "http://127.0.0.1:18448/prefix/dav/spaces/storage%24space/"
        );
        for url in [
            "http://127.0.0.1:18448/dav/personal/",
            "http://127.0.0.1:18448/dav/spaces/other/",
            "http://127.0.0.1:18448/dav/spaces/storage%24space/child/",
            "http://127.0.0.1:18448/dav/spaces/storage%24space/?alias=personal",
            "http://127.0.0.1:18449/dav/spaces/storage%24space/",
        ] {
            selected.dav_url = url.into();
            assert_eq!(
                client
                    .validate_identity_addressed_root(&selected, "storage$space!root")
                    .unwrap_err()
                    .kind,
                ErrorKind::Unsupported
            );
        }
        selected.dav_url = "http://127.0.0.1:18448/dav/spaces/storage%24space/".into();
        assert_eq!(
            client
                .validate_identity_addressed_root(&selected, "other!root")
                .unwrap_err()
                .kind,
            ErrorKind::Unsupported
        );
    }

    #[test]
    fn root_bound_upload_sends_atomic_root_and_absent_leaf_preconditions() {
        let root = r#"<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/spaces/drive-1/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>"root-v1"</d:getetag><oc:fileid>drive-1!expected-root</oc:fileid><oc:permissions>RDNVW</oc:permissions></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            (
                "200 OK",
                GRAPH.replace("/dav/personal/", "/dav/spaces/drive-1"),
            ),
            ("207 Multi-Status", root.clone()),
            ("404 Not Found", String::new()),
            ("207 Multi-Status", root),
            ("412 Precondition Failed", String::new()),
        ]);
        let source = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(source.path(), b"retained creation").unwrap();
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let error = client
            .upload_in_root(
                "drive-1",
                "/new.txt",
                source.path(),
                WriteCondition::Absent,
                "drive-1!expected-root",
            )
            .unwrap_err();
        assert_eq!(error.kind, ErrorKind::Conflict);
        let requests = worker.join().unwrap();
        let put = requests.last().unwrap().to_ascii_lowercase();
        assert!(put.starts_with("put /dav/spaces/drive-1/new.txt "));
        assert!(
            put.lines()
                .any(|line| line == format!(r#"if: <{server}/dav/spaces/drive-1/> (["root-v1"])"#)),
            "tagged root revision must be checked by the server"
        );
        assert!(put.lines().any(|line| line == "if-none-match: *"));
        assert_eq!(std::fs::read(source.path()).unwrap(), b"retained creation");
    }

    #[test]
    fn root_bound_transfers_reject_replaced_roots_before_sending_body_requests() {
        fn root(id: &str) -> String {
            format!(
                r#"<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/spaces/drive-1/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag><oc:fileid>{id}</oc:fileid><oc:permissions>RDNVW</oc:permissions></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#
            )
        }
        let (server, worker) = fixture(vec![
            (
                "200 OK",
                GRAPH.replace("/dav/personal/", "/dav/spaces/drive-1/"),
            ),
            ("207 Multi-Status", root("drive-1!expected-root")),
            ("404 Not Found", String::new()),
            ("207 Multi-Status", root("drive-1!replacement-root")),
        ]);
        let source = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(source.path(), b"retain local creation").unwrap();
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let error = client
            .upload_in_root(
                "drive-1",
                "/new.txt",
                source.path(),
                WriteCondition::Absent,
                "drive-1!expected-root",
            )
            .unwrap_err();
        assert_eq!(error.kind, ErrorKind::Conflict);
        assert!(
            worker
                .join()
                .unwrap()
                .iter()
                .all(|request| !request.starts_with("PUT "))
        );
        assert_eq!(
            std::fs::read(source.path()).unwrap(),
            b"retain local creation"
        );
        let (server, worker) = fixture(vec![
            (
                "200 OK",
                GRAPH.replace("/dav/personal/", "/dav/spaces/drive-1/"),
            ),
            ("207 Multi-Status", root("drive-1!replacement-root")),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let error = client
            .download_in_root(
                "drive-1",
                "/new.txt",
                Some("v1"),
                source.path(),
                "drive-1!expected-root",
            )
            .unwrap_err();
        assert_eq!(error.kind, ErrorKind::Conflict);
        assert!(
            worker
                .join()
                .unwrap()
                .iter()
                .all(|request| !request.starts_with("GET /dav/"))
        );
        assert_eq!(
            std::fs::read(source.path()).unwrap(),
            b"retain local creation"
        );
    }

    #[test]
    fn upload_streams_file_bytes_and_verifies_remote_size() {
        let xml = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/upload.bin</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>524288</d:getcontentlength><d:getetag>"new"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let writable_root = r#"<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontentlength>0</d:getcontentlength><d:getetag>"root"</d:getetag><oc:permissions>RDNVW</oc:permissions></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", writable_root),
            ("404 Not Found", String::new()),
            ("201 Created", String::new()),
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned()),
            ("207 Multi-Status", xml),
        ]);
        let client = OpenCloudClient::new(&server, "token".into()).unwrap();
        let file = tempfile::NamedTempFile::new().unwrap();
        let payload = vec![0x5a; 512 * 1024];
        std::fs::write(file.path(), &payload).unwrap();
        let entry = client
            .upload(
                "drive-1",
                "/upload.bin",
                file.path(),
                WriteCondition::Absent,
            )
            .unwrap();
        assert_eq!(entry.size, payload.len() as u64);
        let requests = worker.join().unwrap();
        assert!(requests[3].starts_with("PUT /dav/personal/upload.bin"));
        assert!(
            requests[3]
                .to_ascii_lowercase()
                .contains("content-length: 524288")
        );
        assert!(requests[3].contains("BODY_BYTES=524288"));
    }

    #[test]
    fn production_download_with_finite_budget_cancels_a_stalled_body() {
        let root = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let target = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/slow.bin</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>2</d:getcontentlength><d:getetag>"v1"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", root),
            ("207 Multi-Status", target),
            ("STALL", String::new()),
        ]);
        let budget = TransferBudget::new();
        budget.set_limits(transfer_budget::TransferLimits {
            upload_bytes_per_second: None,
            download_bytes_per_second: std::num::NonZeroU64::new(1),
        });
        let client = OpenCloudClient::new_with_proxy_and_transfer_budget(
            &server,
            "token".into(),
            &ProxyConfig::Direct,
            budget,
        )
        .unwrap()
        .with_body_idle_timeout_for_test(Duration::from_millis(80));
        let destination = tempfile::NamedTempFile::new().unwrap();
        let started = Instant::now();
        let error = client
            .download("drive-1", "/slow.bin", Some("\"v1\""), destination.path())
            .unwrap_err();
        assert_eq!(error.kind, ErrorKind::Offline);
        assert!(started.elapsed() < Duration::from_secs(2));
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 5);
        assert!(requests[4].starts_with("GET /dav/personal/slow.bin "));
    }

    #[test]
    fn production_upload_with_finite_budget_paces_then_cancels_a_stalled_response() {
        let writable_root = r#"<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontentlength>0</d:getcontentlength><d:getetag>\"root\"</d:getetag><oc:permissions>RDNVW</oc:permissions></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.to_owned();
        let (server, worker) = fixture(vec![
            ("200 OK", GRAPH.to_owned()),
            ("207 Multi-Status", writable_root),
            ("404 Not Found", String::new()),
            ("STALL", String::new()),
        ]);
        let budget = TransferBudget::new();
        budget.set_limits(transfer_budget::TransferLimits {
            upload_bytes_per_second: std::num::NonZeroU64::new(1),
            download_bytes_per_second: None,
        });
        let client = OpenCloudClient::new_with_proxy_and_transfer_budget(
            &server,
            "token".into(),
            &ProxyConfig::Direct,
            budget,
        )
        .unwrap()
        .with_body_idle_timeout_for_test(Duration::from_millis(80));
        let source = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(source.path(), b"xy").unwrap();
        let started = Instant::now();
        let error = client
            .upload(
                "drive-1",
                "/slow.bin",
                source.path(),
                WriteCondition::Absent,
            )
            .unwrap_err();
        let elapsed = started.elapsed();
        assert_eq!(error.kind, ErrorKind::Offline);
        assert!(
            elapsed >= Duration::from_millis(800),
            "budget was not applied: {elapsed:?}"
        );
        assert!(
            elapsed < Duration::from_secs(2),
            "stalled response was not bounded: {elapsed:?}"
        );
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 4);
        assert!(requests[3].starts_with("PUT /dav/personal/slow.bin "));
        assert!(requests[3].contains("BODY_BYTES=2"));
    }

    #[test]
    fn production_download_observes_cap_added_after_request_start() {
        use std::{num::NonZeroU64, sync::mpsc};

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let authority = address.to_string();
        let (get_seen_tx, get_seen_rx) = mpsc::channel();
        let (release_body_tx, release_body_rx) = mpsc::channel();
        let server = thread::spawn(move || {
            let graph = GRAPH.replace("127.0.0.1:PORT", &authority);
            let root = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#;
            let target = r#"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/personal/live.bin</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>8</d:getcontentlength><d:getetag>"v1"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#;
            let mut index = 0;
            'accept: while index < 8 {
                let (mut stream, _) = listener.accept().unwrap();
                stream
                    .set_read_timeout(Some(Duration::from_secs(1)))
                    .unwrap();
                let mut headers = Vec::new();
                let mut byte = [0u8; 1];
                let mut incomplete = false;
                while !headers.ends_with(b"\r\n\r\n") {
                    if let Err(error) = stream.read_exact(&mut byte) {
                        if matches!(
                            error.kind(),
                            io::ErrorKind::WouldBlock
                                | io::ErrorKind::TimedOut
                                | io::ErrorKind::UnexpectedEof
                        ) {
                            incomplete = true;
                            break;
                        }
                        panic!("fixture request read failed: {error}");
                    }
                    headers.push(byte[0]);
                    assert!(headers.len() < 16 * 1024);
                }
                if incomplete {
                    continue 'accept;
                }
                let request = String::from_utf8(headers).unwrap();
                let request_body_len = request
                    .lines()
                    .find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        name.eq_ignore_ascii_case("content-length")
                            .then(|| value.trim().parse::<usize>().ok())
                            .flatten()
                    })
                    .unwrap_or(0);
                let mut request_body = vec![0; request_body_len];
                stream.read_exact(&mut request_body).unwrap();
                if index == 4 {
                    assert!(request.starts_with("GET /dav/personal/live.bin "));
                    get_seen_tx.send(()).unwrap();
                    release_body_rx
                        .recv_timeout(Duration::from_secs(15))
                        .unwrap();
                    stream
                        .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nabcdefgh")
                        .unwrap();
                    stream.flush().unwrap();
                    index += 1;
                    continue 'accept;
                }
                let body = match index {
                    0 | 1 | 5 => graph.as_str(),
                    2 | 6 => root,
                    3 | 7 => target,
                    _ => unreachable!(),
                };
                let status = if matches!(index, 0 | 1 | 5) {
                    "200 OK"
                } else {
                    "207 Multi-Status"
                };
                write!(
                    stream,
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\nContent-Type: application/xml\r\n\r\n",
                    body.len()
                )
                .unwrap();
                stream.write_all(body.as_bytes()).unwrap();
                index += 1;
            }
        });

        let budget = TransferBudget::new();
        let client = OpenCloudClient::new_with_proxy_and_transfer_budget(
            &format!("http://{address}"),
            "live-cap-token".into(),
            &ProxyConfig::Direct,
            budget.clone(),
        )
        .unwrap()
        .with_body_idle_timeout_for_test(Duration::from_millis(500));
        // Use a new path rather than a still-open NamedTempFile as the
        // destination. On Windows the open handle does not permit replacing
        // the file, which tests filesystem sharing semantics instead of the
        // transfer-budget behavior this test covers.
        let destination_dir = tempfile::tempdir().unwrap();
        let destination = destination_dir.path().join("download.bin");
        let download_client = client.clone();
        let destination_path = destination.clone();
        let download = thread::spawn(move || {
            let started = Instant::now();
            let result =
                download_client.download("drive-1", "/live.bin", Some("\"v1\""), &destination_path);
            (started.elapsed(), result)
        });
        get_seen_rx
            .recv_timeout(Duration::from_secs(10))
            .expect("download request should start with an unlimited budget");
        budget.set_limits(transfer_budget::TransferLimits {
            upload_bytes_per_second: None,
            download_bytes_per_second: NonZeroU64::new(4),
        });
        release_body_tx.send(()).unwrap();
        let (elapsed, result) = download.join().unwrap();
        result.expect("live cap change must not invalidate the running request deadline");
        assert!(
            elapsed >= Duration::from_millis(700),
            "download body did not observe the live cap: {elapsed:?}"
        );
        assert!(
            elapsed < Duration::from_secs(3),
            "download stalled: {elapsed:?}"
        );
        assert_eq!(std::fs::read(&destination).unwrap(), b"abcdefgh");
        server.join().unwrap();
    }

    #[test]
    fn contextual_range_rotation_cancels_stalled_body_without_publishing_bytes() {
        use std::sync::mpsc;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let authority = address.to_string();
        let stop_server = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_server_in_thread = std::sync::Arc::clone(&stop_server);
        let server = thread::spawn(move || {
            let graph = GRAPH.replace("127.0.0.1:PORT", &authority);
            let root = r#"<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/personal/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>root</d:getetag><oc:fileid>root</oc:fileid></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#;
            let target = r#"<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/personal/file.bin</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>2</d:getcontentlength><d:getetag>"v1"</d:getetag><oc:fileid>file-id</oc:fileid></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#;
            let mut seen_get = false;
            'accept: loop {
                let (mut stream, _) = listener.accept().unwrap();
                stream
                    .set_read_timeout(Some(Duration::from_secs(10)))
                    .unwrap();
                let mut headers = Vec::new();
                let mut byte = [0u8; 1];
                while !headers.ends_with(b"\r\n\r\n") {
                    if stream.read_exact(&mut byte).is_err() {
                        if stop_server_in_thread.load(std::sync::atomic::Ordering::Acquire) {
                            return seen_get;
                        }
                        // reqwest may open and abandon a pooled connection
                        // before sending a request. Treat an incomplete
                        // request as a discarded connection, not a fixture
                        // shutdown, so the actual request can be accepted.
                        continue 'accept;
                    }
                    headers.push(byte[0]);
                    assert!(headers.len() < 16 * 1024);
                }
                let request = String::from_utf8(headers).unwrap();
                let request_body_len = request
                    .lines()
                    .find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        name.eq_ignore_ascii_case("content-length")
                            .then(|| value.trim().parse::<usize>().ok())
                            .flatten()
                    })
                    .unwrap_or(0);
                let mut request_body = vec![0; request_body_len];
                stream.read_exact(&mut request_body).unwrap();
                let (status, body) = if request.starts_with("GET /graph/") {
                    ("200 OK", graph.as_str())
                } else if request.starts_with("PROPFIND /dav/personal/file.bin") {
                    ("207 Multi-Status", target)
                } else if request.starts_with("PROPFIND /dav/personal/") {
                    ("207 Multi-Status", root)
                } else if request.starts_with("GET /dav/personal/file.bin") {
                    stream
                        .write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Length: 2\r\nContent-Range: bytes 0-1/2\r\nAccept-Ranges: bytes\r\nETag: \"v1\"\r\nConnection: close\r\n\r\nx")
                        .unwrap();
                    stream.flush().unwrap();
                    seen_get = true;
                    let mut drain = [0u8; 64];
                    while stream.read(&mut drain).unwrap_or(0) > 0 {}
                    return seen_get;
                } else {
                    panic!("unexpected range fixture request: {request}");
                };
                write!(
                    stream,
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\nContent-Type: application/xml\r\n\r\n",
                    body.len()
                )
                .unwrap();
                stream.write_all(body.as_bytes()).unwrap();
            }
        });

        let client = OpenCloudClient::new(
            &format!("http://{address}"),
            "synthetic-token-before-rotation".into(),
        )
        .unwrap()
        .with_body_idle_timeout_for_test(Duration::from_secs(3));
        let context = RangeReadContext {
            deadline: Instant::now() + Duration::from_secs(5),
            token_generation: client.token_generation(),
        };
        let reader_client = client.clone();
        let (finished_tx, finished_rx) = mpsc::channel();
        let (body_started_tx, body_started_rx) = mpsc::channel();
        let reader = thread::spawn(move || {
            let mut output = [0xa5; 2];
            let result = reader_client.read_range_cancellable_with_context_and_body_hook(
                RemoteRangeRequest {
                    space: "drive-1",
                    expected_root_id: "root",
                    path: "/file.bin",
                    expected_id: "file-id",
                    expected_etag: "\"v1\"",
                    expected_size: 2,
                    offset: 0,
                },
                &mut output,
                context,
                || false,
                move || {
                    let _ = body_started_tx.send(());
                },
            );
            finished_tx.send((result, output)).unwrap();
        });

        if body_started_rx
            .recv_timeout(Duration::from_secs(2))
            .is_err()
        {
            let completed = finished_rx.try_recv().ok();
            stop_server.store(true, std::sync::atomic::Ordering::Release);
            let _ = std::net::TcpStream::connect(address);
            let server_result = server.join();
            panic!(
                "client did not consume a response-body chunk (server={server_result:?}): {completed:?}"
            );
        }
        let rotated_at = Instant::now();
        client
            .set_bearer_token("synthetic-token-after-rotation".into())
            .unwrap();
        let (result, output) = finished_rx
            .recv_timeout(Duration::from_millis(500))
            .expect("generation rotation must cancel a stalled response promptly");
        assert_eq!(result.unwrap_err().kind, ErrorKind::Unauthorized);
        assert_eq!(output, [0xa5; 2], "no staged body bytes may be published");
        assert!(rotated_at.elapsed() < Duration::from_millis(500));
        reader.join().unwrap();
        assert!(
            server.join().unwrap(),
            "fixture observed the conditional GET"
        );
    }
}

#[cfg(test)]
mod metadata_scope_tests;
