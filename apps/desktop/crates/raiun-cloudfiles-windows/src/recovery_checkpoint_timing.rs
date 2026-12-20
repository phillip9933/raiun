//! Process-lifetime aggregates for recovery checkpoint and operation costs.
//! Sampling requires no store I/O and records no object identifiers.
use std::{sync::Mutex, time::Instant};

#[derive(Default)]
struct Timing {
    calls: u64,
    failures: u64,
    total_us: u64,
    max_us: u64,
}

impl Timing {
    const fn empty() -> Self {
        Self {
            calls: 0,
            failures: 0,
            total_us: 0,
            max_us: 0,
        }
    }
}

static PACKED: Mutex<Timing> = Mutex::new(Timing::empty());
static SQLITE: Mutex<Timing> = Mutex::new(Timing::empty());
static SQLITE_ROSTER: Mutex<Timing> = Mutex::new(Timing::empty());
static FILEJOIN_LISTING: Mutex<Timing> = Mutex::new(Timing::empty());
static CAPTURE_COMMIT: Mutex<Timing> = Mutex::new(Timing::empty());
static NATIVE_HASH: Mutex<Timing> = Mutex::new(Timing::empty());
static SQLITE_COMMIT: Mutex<Timing> = Mutex::new(Timing::empty());
static IDENTITY_CATALOG_SCAN: Mutex<Timing> = Mutex::new(Timing::empty());

fn measure<T, E>(
    aggregate: &Mutex<Timing>,
    operation: impl FnOnce() -> Result<T, E>,
) -> Result<T, E> {
    let start = Instant::now();
    let result = operation();
    let us = u64::try_from(start.elapsed().as_micros()).unwrap_or(u64::MAX);
    if let Ok(mut timing) = aggregate.lock() {
        timing.calls = timing.calls.saturating_add(1);
        timing.failures = timing.failures.saturating_add(u64::from(result.is_err()));
        timing.total_us = timing.total_us.saturating_add(us);
        timing.max_us = timing.max_us.max(us);
    }
    result
}

pub(crate) fn measure_packed<T, E>(operation: impl FnOnce() -> Result<T, E>) -> Result<T, E> {
    measure(&PACKED, operation)
}

pub(crate) fn measure_sqlite<T, E>(operation: impl FnOnce() -> Result<T, E>) -> Result<T, E> {
    measure(&SQLITE, operation)
}

pub(crate) fn measure_sqlite_roster<T, E>(
    operation: impl FnOnce() -> Result<T, E>,
) -> Result<T, E> {
    measure(&SQLITE_ROSTER, operation)
}

pub(crate) fn measure_filejoin_listing<T, E>(
    operation: impl FnOnce() -> Result<T, E>,
) -> Result<T, E> {
    measure(&FILEJOIN_LISTING, operation)
}

pub(crate) fn measure_capture_commit<T, E>(
    operation: impl FnOnce() -> Result<T, E>,
) -> Result<T, E> {
    measure(&CAPTURE_COMMIT, operation)
}

pub(crate) fn measure_native_hash<T, E>(operation: impl FnOnce() -> Result<T, E>) -> Result<T, E> {
    measure(&NATIVE_HASH, operation)
}

pub(crate) fn measure_sqlite_commit<T, E>(
    operation: impl FnOnce() -> Result<T, E>,
) -> Result<T, E> {
    measure(&SQLITE_COMMIT, operation)
}

/// Diagnostic-only cost centres added to locate broker owner time. Recording
/// does not participate in operation scheduling or affect results.
#[derive(Clone, Copy)]
pub enum OwnerCost {
    DrainCreate,
    Tick,
    TickIntake,
    TickWave,
    TickAdvanceSends,
    TickStep,
    InitialSave,
    IdleRetire,
    BeginFile,
    AdvancePrepared,
    AdvanceSent,
    AdvanceRefreshed,
    AdvanceOther,
    QuotaAttemptOwner,
    QuotaAttemptWorker,
    QuotaAttemptOther,
    QuotaHoldOwner,
    QuotaHoldWorker,
    QuotaHoldOther,
    HistoryReuse,
    HistoryRefold,
    HistoryFullDecode,
    FileJoinFullWalk,
    FileJoinIncremental,
    TickBatch,
    TickCursor,
    CapturePublish,
    CaptureDispatch,
    MarkSubmitted,
    HistoryDuplicateRefold,
    HistorySnapshotDecode,
    HistoryFileDecode,
    HistoryEvaluate,
    /// A new file joined an already started upload wave (count only).
    RollingJoin,
    LeaseVerify,
    ExternalUsage,
    /// An owner step reused its continuous quota hold (count only).
    QuotaReuse,
    /// A busy owner tick began on a performance / efficiency core (count only).
    OwnerOnPerformanceCore,
    OwnerOnEfficiencyCore,
    /// A new directory's duplicate check: answered by the history index (count
    /// only) or by a full decode of the scope's directory records (timed).
    DirectoryPublishIndexed,
    DirectoryPublishScan,
    /// Submitted reused a fresh dispatch's lock-held load (count only).
    SubmittedFreshBase,
    /// Snapshot acknowledgement and LocalCompleted in one write (timed).
    CreateCompletionCombined,
    // Successful fresh creates only. Queue time can overlap other writers.
    CreateGateWait,
    CreateWriteMetadata,
    CreatePut,
    CreatePostflight,
    /// Completed intervals with at least one or two active fresh HTTP PUTs.
    CreateHttpBusy,
    CreateHttpOverlap,
    /// Starts that brought active fresh HTTP PUTs to this level (count only).
    CreateHttpStartAtTwo,
    CreateHttpStartAtThree,
    CreateHttpStartAtLeastFour,
}

const OWNER_COST_COUNT: usize = OwnerCost::CreateHttpStartAtLeastFour as usize + 1;
const OWNER_COSTS: [(&str, OwnerCost); OWNER_COST_COUNT] = [
    ("owner_drain_create", OwnerCost::DrainCreate),
    ("owner_tick", OwnerCost::Tick),
    ("owner_tick_intake", OwnerCost::TickIntake),
    ("owner_tick_wave", OwnerCost::TickWave),
    ("owner_tick_advance_sends", OwnerCost::TickAdvanceSends),
    ("owner_tick_step", OwnerCost::TickStep),
    ("owner_initial_save", OwnerCost::InitialSave),
    ("owner_idle_retire", OwnerCost::IdleRetire),
    ("owner_begin_file", OwnerCost::BeginFile),
    ("owner_advance_prepared", OwnerCost::AdvancePrepared),
    ("owner_advance_sent", OwnerCost::AdvanceSent),
    ("owner_advance_refreshed", OwnerCost::AdvanceRefreshed),
    ("owner_advance_other", OwnerCost::AdvanceOther),
    ("quota_attempt_owner", OwnerCost::QuotaAttemptOwner),
    ("quota_attempt_worker", OwnerCost::QuotaAttemptWorker),
    ("quota_attempt_other", OwnerCost::QuotaAttemptOther),
    ("quota_hold_owner", OwnerCost::QuotaHoldOwner),
    ("quota_hold_worker", OwnerCost::QuotaHoldWorker),
    ("quota_hold_other", OwnerCost::QuotaHoldOther),
    ("history_reuse", OwnerCost::HistoryReuse),
    ("history_refold", OwnerCost::HistoryRefold),
    ("history_full_decode", OwnerCost::HistoryFullDecode),
    ("filejoin_full_walk", OwnerCost::FileJoinFullWalk),
    ("filejoin_incremental", OwnerCost::FileJoinIncremental),
    ("owner_tick_batch", OwnerCost::TickBatch),
    ("owner_tick_cursor", OwnerCost::TickCursor),
    ("owner_capture_publish", OwnerCost::CapturePublish),
    ("owner_capture_dispatch", OwnerCost::CaptureDispatch),
    ("owner_mark_submitted", OwnerCost::MarkSubmitted),
    (
        "history_duplicate_refold",
        OwnerCost::HistoryDuplicateRefold,
    ),
    ("history_snapshot_decode", OwnerCost::HistorySnapshotDecode),
    ("history_file_decode", OwnerCost::HistoryFileDecode),
    ("history_evaluate", OwnerCost::HistoryEvaluate),
    ("rolling_join", OwnerCost::RollingJoin),
    ("lease_verify", OwnerCost::LeaseVerify),
    ("external_usage", OwnerCost::ExternalUsage),
    ("quota_reuse", OwnerCost::QuotaReuse),
    (
        "owner_on_performance_core",
        OwnerCost::OwnerOnPerformanceCore,
    ),
    ("owner_on_efficiency_core", OwnerCost::OwnerOnEfficiencyCore),
    (
        "directory_publish_indexed",
        OwnerCost::DirectoryPublishIndexed,
    ),
    ("directory_publish_scan", OwnerCost::DirectoryPublishScan),
    ("submitted_fresh_base", OwnerCost::SubmittedFreshBase),
    (
        "create_completion_combined",
        OwnerCost::CreateCompletionCombined,
    ),
    ("create_gate_wait", OwnerCost::CreateGateWait),
    ("create_write_metadata", OwnerCost::CreateWriteMetadata),
    ("create_put", OwnerCost::CreatePut),
    ("create_postflight", OwnerCost::CreatePostflight),
    ("create_http_busy", OwnerCost::CreateHttpBusy),
    ("create_http_overlap", OwnerCost::CreateHttpOverlap),
    ("create_http_start_at_two", OwnerCost::CreateHttpStartAtTwo),
    (
        "create_http_start_at_three",
        OwnerCost::CreateHttpStartAtThree,
    ),
    (
        "create_http_start_at_least_four",
        OwnerCost::CreateHttpStartAtLeastFour,
    ),
];

static OWNER_TIMINGS: [Mutex<Timing>; OWNER_COST_COUNT] =
    [const { Mutex::new(Timing::empty()) }; OWNER_COST_COUNT];

struct CreateHttpActivity {
    active: usize,
    busy_since: Option<Instant>,
    overlap_since: Option<Instant>,
}

static CREATE_HTTP_ACTIVITY: Mutex<CreateHttpActivity> = Mutex::new(CreateHttpActivity {
    active: 0,
    busy_since: None,
    overlap_since: None,
});

/// Observe the process-wide active HTTP send interval of a fresh create.
/// The caller pairs each start with a drop, including errors and cancellations.
pub(crate) fn observe_create_http(active: bool) {
    let Ok(mut activity) = CREATE_HTTP_ACTIVITY.lock() else {
        return;
    };
    let now = Instant::now();
    if active {
        activity.active += 1;
        match activity.active {
            1 => activity.busy_since = Some(now),
            2 => {
                activity.overlap_since = Some(now);
                count_owner(OwnerCost::CreateHttpStartAtTwo);
            }
            3 => count_owner(OwnerCost::CreateHttpStartAtThree),
            _ => count_owner(OwnerCost::CreateHttpStartAtLeastFour),
        }
    } else if activity.active > 0 {
        activity.active -= 1;
        let completed = match activity.active {
            0 => (OwnerCost::CreateHttpBusy, activity.busy_since.take()),
            1 => (OwnerCost::CreateHttpOverlap, activity.overlap_since.take()),
            _ => return,
        };
        if let (cost, Some(start)) = completed {
            let us = u64::try_from(now.duration_since(start).as_micros()).unwrap_or(u64::MAX);
            record(cost, us, false);
        }
    }
}

fn record(cost: OwnerCost, us: u64, failed: bool) {
    if let Ok(mut timing) = OWNER_TIMINGS[cost as usize].lock() {
        timing.calls = timing.calls.saturating_add(1);
        timing.failures = timing.failures.saturating_add(u64::from(failed));
        timing.total_us = timing.total_us.saturating_add(us);
        timing.max_us = timing.max_us.max(us);
    }
}

/// Record elapsed stages for a verified fresh create. These per-operation
/// intervals can overlap with other jobs, so their sums are worker time.
pub(crate) fn record_create_send(wait: std::time::Duration, stages: [std::time::Duration; 3]) {
    for (cost, elapsed) in [
        (OwnerCost::CreateGateWait, wait),
        (OwnerCost::CreateWriteMetadata, stages[0]),
        (OwnerCost::CreatePut, stages[1]),
        (OwnerCost::CreatePostflight, stages[2]),
    ] {
        record(
            cost,
            u64::try_from(elapsed.as_micros()).unwrap_or(u64::MAX),
            false,
        );
    }
}

fn elapsed_us(start: Instant) -> u64 {
    u64::try_from(start.elapsed().as_micros()).unwrap_or(u64::MAX)
}

/// Time one owner call site; the value passes through unchanged.
pub fn measure_owner<T>(cost: OwnerCost, operation: impl FnOnce() -> T) -> T {
    let start = Instant::now();
    let value = operation();
    record(cost, elapsed_us(start), false);
    value
}

/// Records the time from creation to drop, including early returns.
pub struct OwnerTimer {
    cost: OwnerCost,
    start: Instant,
}

impl Drop for OwnerTimer {
    fn drop(&mut self) {
        record(self.cost, elapsed_us(self.start), false);
    }
}

pub fn owner_timer(cost: OwnerCost) -> OwnerTimer {
    OwnerTimer {
        cost,
        start: Instant::now(),
    }
}

/// Time one call site whose `Err` counts as a failure; the result is unchanged.
pub fn measure_owner_result<T, E>(
    cost: OwnerCost,
    operation: impl FnOnce() -> Result<T, E>,
) -> Result<T, E> {
    let start = Instant::now();
    let result = operation();
    record(cost, elapsed_us(start), result.is_err());
    result
}

/// Record the time since `start` for one cost centre.
pub fn record_since(cost: OwnerCost, start: Instant, failed: bool) {
    record(cost, elapsed_us(start), failed);
}

/// Test only: calls recorded so far for one cost centre.
#[cfg(test)]
pub(crate) fn owner_cost_calls(cost: OwnerCost) -> u64 {
    OWNER_TIMINGS[cost as usize]
        .lock()
        .map_or(0, |timing| timing.calls)
}

/// Test only: accumulated microseconds so far for one cost centre.
#[cfg(test)]
pub(crate) fn owner_cost_us(cost: OwnerCost) -> u64 {
    OWNER_TIMINGS[cost as usize]
        .lock()
        .map_or(0, |timing| timing.total_us)
}

/// Count an event with no duration.
pub fn count_owner(cost: OwnerCost) {
    record(cost, 0, false);
}

/// Which kind of broker thread is running: the serialized Cloud Files owner,
/// one of the create SDK workers, or anything else. Diagnostic only.
#[derive(Clone, Copy)]
pub(crate) enum ThreadClass {
    Owner,
    Worker,
    Other,
}

pub(crate) fn thread_class() -> ThreadClass {
    match std::thread::current().name() {
        Some("raiun-windows-cloud-files") => ThreadClass::Owner,
        Some(name) if name.starts_with("raiun-create-sdk-") => ThreadClass::Worker,
        _ => ThreadClass::Other,
    }
}

pub(crate) fn record_quota_attempt(class: ThreadClass, start: Instant, failed: bool) {
    let cost = match class {
        ThreadClass::Owner => OwnerCost::QuotaAttemptOwner,
        ThreadClass::Worker => OwnerCost::QuotaAttemptWorker,
        ThreadClass::Other => OwnerCost::QuotaAttemptOther,
    };
    record(cost, elapsed_us(start), failed);
}

pub(crate) fn record_quota_hold(class: ThreadClass, start: Instant) {
    let cost = match class {
        ThreadClass::Owner => OwnerCost::QuotaHoldOwner,
        ThreadClass::Worker => OwnerCost::QuotaHoldWorker,
        ThreadClass::Other => OwnerCost::QuotaHoldOther,
    };
    record(cost, elapsed_us(start), false);
}

pub(crate) fn measure_identity_catalog_scan<T, E>(
    operation: impl FnOnce() -> Result<T, E>,
) -> Result<T, E> {
    measure(&IDENTITY_CATALOG_SCAN, operation)
}

/// Append fixed-size, cumulative observations to the existing status projection.
pub fn append_recovery_checkpoint_timing(notes: &mut Vec<String>) {
    for (backend, aggregate) in [
        ("packed", &PACKED),
        ("sqlite", &SQLITE),
        ("sqlite_roster", &SQLITE_ROSTER),
    ] {
        if let Ok(timing) = aggregate.lock() {
            notes.push(format!(
                "checkpoint backend={backend} calls={} failures={} total_us={} max_us={}",
                timing.calls, timing.failures, timing.total_us, timing.max_us
            ));
        }
    }
    for (phase, aggregate) in [
        ("filejoin_listing", &FILEJOIN_LISTING),
        ("capture_commit", &CAPTURE_COMMIT),
        ("native_hash", &NATIVE_HASH),
        ("sqlite_commit", &SQLITE_COMMIT),
        ("identity_catalog_scan", &IDENTITY_CATALOG_SCAN),
    ] {
        if let Ok(timing) = aggregate.lock() {
            notes.push(format!(
                "recovery_cost phase={phase} calls={} failures={} total_us={} max_us={}",
                timing.calls, timing.failures, timing.total_us, timing.max_us
            ));
        }
    }
    #[cfg(windows)]
    for (phase, calls, bytes, total_us, max_us) in raiun_control_windows::dpapi_costs() {
        notes.push(format!(
            "recovery_cost phase={phase} calls={calls} failures=0 total_us={total_us} max_us={max_us} bytes={bytes}"
        ));
    }
    for (phase, cost) in OWNER_COSTS {
        if let Ok(timing) = OWNER_TIMINGS[cost as usize].lock() {
            notes.push(format!(
                "recovery_cost phase={phase} calls={} failures={} total_us={} max_us={}",
                timing.calls, timing.failures, timing.total_us, timing.max_us
            ));
        }
    }
}

#[cfg(test)]
mod owner_cost_tests {
    use super::*;

    #[test]
    fn owner_cost_names_are_unique_and_indexed_in_order() {
        let mut seen = std::collections::BTreeSet::new();
        for (index, (name, cost)) in OWNER_COSTS.iter().enumerate() {
            assert_eq!(*cost as usize, index);
            assert!(seen.insert(*name));
        }
    }

    #[test]
    fn measuring_returns_the_original_value_and_appears_in_status() {
        assert_eq!(measure_owner(OwnerCost::AdvanceOther, || 7), 7);
        let refused: Result<(), &str> =
            measure_owner_result(OwnerCost::AdvanceOther, || Err("refused"));
        assert_eq!(refused, Err("refused"));
        record_quota_attempt(thread_class(), Instant::now(), true);
        let mut notes = Vec::new();
        append_recovery_checkpoint_timing(&mut notes);
        assert!(
            notes
                .iter()
                .any(|line| line.starts_with("recovery_cost phase=owner_advance_other calls="))
        );
        assert!(
            notes
                .iter()
                .any(|line| line.starts_with("recovery_cost phase=quota_attempt_other calls="))
        );
    }
}
