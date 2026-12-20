//! In-process queue in front of the shared native recovery quota lock.
//!
//! After granting a worker, one owner turn can precede the remaining FIFO
//! workers so the owner can dispatch results. Prepare stays nonblocking.
//! A parked native lock can be reused only
//! while no writer is queued. The turn never grants storage authority.

use super::{Identity, StoreError};
use std::{
    sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, PoisonError},
    thread::ThreadId,
    time::{Duration, Instant},
};

/// Longest wait for an in-process holder. Observed holds during a copy are
/// below 0.2 s; startup history decoding holds longer, and a wait that runs
/// out fails closed with `Busy` as before.
pub(super) const QUOTA_TURN_WAIT: Duration = Duration::from_secs(10);
/// Longest retry of the native lock after the turn is granted, covering a
/// handle still closing and holders outside this queue.
pub(super) const NATIVE_RETRY_WAIT: Duration = Duration::from_millis(250);
const NATIVE_RETRY_PAUSE: Duration = Duration::from_millis(2);

#[derive(Default)]
struct GateState {
    holder: Option<ThreadId>,
    writers: std::collections::VecDeque<ThreadId>,
    // Granted by a worker turn only, spent at enqueue even on timeout.
    owner_slot: bool,
}

#[derive(Default)]
pub(super) struct QuotaGate {
    state: Mutex<GateState>,
    turn: Condvar,
}

/// Held for as long as the native lock it ordered; releases on drop.
pub(super) struct QuotaTurn {
    gate: Arc<QuotaGate>,
}

type GateRegistry = Vec<(Identity, Arc<QuotaGate>)>;

fn registry() -> MutexGuard<'static, GateRegistry> {
    static GATES: OnceLock<Mutex<GateRegistry>> = OnceLock::new();
    GATES
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
}

/// One gate per native lock file, shared by every handle to it.
pub(super) fn gate_for(identity: Identity) -> Arc<QuotaGate> {
    let mut gates = registry();
    if let Some((_, gate)) = gates.iter().find(|(id, _)| *id == identity) {
        return Arc::clone(gate);
    }
    let gate = Arc::new(QuotaGate::default());
    gates.push((identity, Arc::clone(&gate)));
    gate
}

// A failed nonblocking attempt may leave a wakeup hint for its own
// preparation worker. No turn, native handle or admission is retained.
thread_local! {
    static BUSY_GATE: std::cell::Cell<Option<Arc<QuotaGate>>> = const { std::cell::Cell::new(None) };
}

pub(crate) fn clear_quota_wakeup() {
    BUSY_GATE.with(|slot| slot.set(None));
}

/// False means the very gate that refused this speculative query still
/// has a holder or a queued writer. A true result only schedules a new
/// query, which must acquire its own quota lock and verify all evidence.
pub(crate) fn wait_for_quota_wakeup(limit: Duration) -> bool {
    let Some(gate) = BUSY_GATE.with(|slot| slot.take()) else {
        // A sharing violation or a different store has no in-process signal.
        std::thread::sleep(limit);
        return true;
    };
    // Recheck under the same mutex as release to cover a release between
    // the failed attempt and this wait. Never queue ahead of an owner.
    let (state, _) = gate
        .turn
        .wait_timeout_while(gate.state(), limit, |state| {
            state.holder.is_some() || !state.writers.is_empty()
        })
        .unwrap_or_else(PoisonError::into_inner);
    let available = state.holder.is_none() && state.writers.is_empty();
    drop(state);
    if !available {
        BUSY_GATE.with(|slot| slot.set(Some(gate)));
    }
    available
}

// Remove the queue entry on timeout, cancellation or unwind. The state
// lock is declared after this guard and is always dropped before it.
struct WaitingWriter<'a> {
    gate: &'a QuotaGate,
    id: ThreadId,
    queued: bool,
}

impl Drop for WaitingWriter<'_> {
    fn drop(&mut self) {
        if self.queued {
            self.gate.state().writers.retain(|id| *id != self.id);
            self.gate.turn.notify_all();
        }
    }
}

impl QuotaGate {
    fn state(&self) -> MutexGuard<'_, GateState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// A timed-out waiter never occupies a queue slot. Speculative work
    /// cannot pass queued durable writers.
    pub(super) fn enter(
        self: &Arc<Self>,
        priority: bool,
        wait: Duration,
    ) -> Result<QuotaTurn, StoreError> {
        self.enter_until(priority, Instant::now() + wait, wait.is_zero(), None)
    }

    /// A cancellation check must not send a waiting completion to the
    /// back of the queue every 25 ms. Keep its position until the original
    /// deadline or cancellation, and never run callbacks under the mutex.
    pub(super) fn enter_completion(
        self: &Arc<Self>,
        job: &crate::StreamedRecoveryJob,
    ) -> Result<QuotaTurn, StoreError> {
        let deadline = job.deadline().min(Instant::now() + QUOTA_TURN_WAIT);
        self.enter_until(true, deadline, false, Some(job))
    }

    fn enter_until(
        self: &Arc<Self>,
        priority: bool,
        deadline: Instant,
        immediate: bool,
        job: Option<&crate::StreamedRecoveryJob>,
    ) -> Result<QuotaTurn, StoreError> {
        let me = std::thread::current().id();
        let mut writer = WaitingWriter {
            gate: self,
            id: me,
            queued: false,
        };
        if job.is_some_and(crate::StreamedRecoveryJob::is_stopped) {
            return Err(StoreError::IncompleteEvidence);
        }
        let mut state = self.state();
        if state.holder == Some(me) {
            return Err(StoreError::Busy);
        }
        if priority {
            // A snapshot holds quota through capture, encryption and commit.
            // Don't make the one dispatch thread wait for the whole batch.
            // Worker order is unchanged and a second owner cannot pass the
            // same worker until another worker actually takes a turn.
            if job.is_none() && std::mem::take(&mut state.owner_slot) {
                state.writers.push_front(me);
            } else {
                state.writers.push_back(me);
            }
            writer.queued = true;
        }
        loop {
            if job.is_some() && Instant::now() >= deadline {
                return Err(StoreError::Busy);
            }
            let next = match state.writers.front() {
                Some(first) => priority && *first == me,
                None => !priority,
            };
            if state.holder.is_none() && next {
                break;
            }
            let now = Instant::now();
            if now >= deadline {
                if !priority && immediate {
                    BUSY_GATE.with(|slot| slot.set(Some(Arc::clone(self))));
                }
                return Err(StoreError::Busy);
            }
            let mut wait = deadline - now;
            if job.is_some() {
                wait = wait.min(Duration::from_millis(25));
            }
            state = self
                .turn
                .wait_timeout(state, wait)
                .unwrap_or_else(PoisonError::into_inner)
                .0;
            if let Some(job) = job {
                drop(state);
                if job.is_stopped() {
                    return Err(StoreError::IncompleteEvidence);
                }
                state = self.state();
            }
        }
        if priority {
            state.writers.pop_front();
            writer.queued = false;
        }
        state.owner_slot = job.is_some();
        state.holder = Some(me);
        Ok(QuotaTurn {
            gate: Arc::clone(self),
        })
    }
}

impl QuotaTurn {
    pub(super) fn writer_waiting(&self) -> bool {
        !self.gate.state().writers.is_empty()
    }
}

impl Drop for QuotaTurn {
    fn drop(&mut self) {
        self.gate.state().holder = None;
        self.gate.turn.notify_all();
    }
}

/// Retries `lock` while it reports `Busy`, up to `wait`. Any other error, or
/// `Busy` after the wait, is returned unchanged.
pub(super) fn retry_busy(
    wait: Duration,
    mut lock: impl FnMut() -> Result<(), StoreError>,
) -> Result<(), StoreError> {
    let deadline = Instant::now() + wait;
    loop {
        match lock() {
            Err(StoreError::Busy) if Instant::now() < deadline => {
                std::thread::sleep(NATIVE_RETRY_PAUSE)
            }
            result => return result,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{atomic::AtomicUsize, atomic::Ordering, mpsc};

    fn gate() -> Arc<QuotaGate> {
        Arc::new(QuotaGate::default())
    }

    #[test]
    fn a_poll_timeout_does_not_restart_health_while_the_same_gate_is_busy() {
        let gate = gate();
        let held = gate.enter(false, Duration::ZERO).unwrap();
        std::thread::scope(|scope| {
            scope
                .spawn(|| {
                    assert!(matches!(
                        gate.enter(false, Duration::ZERO),
                        Err(StoreError::Busy)
                    ));
                    assert!(!wait_for_quota_wakeup(Duration::ZERO));
                    assert!(!wait_for_quota_wakeup(Duration::ZERO));
                    drop(held);
                    assert!(wait_for_quota_wakeup(Duration::ZERO));
                    assert!(gate.enter(false, Duration::ZERO).is_ok());
                })
                .join()
                .unwrap();
        });
    }

    #[test]
    fn completion_keeps_its_turn_across_checks_and_cancellation_removes_it() {
        let gate = gate();
        let held = gate.enter(false, Duration::ZERO).unwrap();
        let job = crate::StreamedRecoveryJob::for_test_timeout(Duration::from_secs(5));
        let (tx, rx) = mpsc::channel();
        let first = {
            let gate = gate.clone();
            let job = job.clone().with_revocation_check(Arc::new(move || {
                let _ = tx.send(());
                false
            }));
            std::thread::spawn(move || gate.enter_completion(&job))
        };
        rx.recv_timeout(Duration::from_secs(2)).unwrap();
        rx.recv_timeout(Duration::from_secs(2)).unwrap();
        let second = {
            let gate = gate.clone();
            std::thread::spawn(move || gate.enter(true, Duration::from_secs(5)))
        };
        let end = Instant::now() + Duration::from_secs(2);
        while gate.state().writers.len() != 2 {
            assert!(Instant::now() < end);
            std::thread::yield_now();
        }
        rx.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(gate.state().writers.front(), Some(&first.thread().id()));
        job.cancel();
        assert!(matches!(
            first.join().unwrap(),
            Err(StoreError::IncompleteEvidence)
        ));
        assert_eq!(gate.state().writers.front(), Some(&second.thread().id()));
        drop(held);
        drop(second.join().unwrap().unwrap());
        assert!(gate.enter(false, Duration::ZERO).is_ok());
    }

    #[test]
    fn one_owner_can_pass_a_worker_batch_without_starving_it() {
        let gate = gate();
        let job = crate::StreamedRecoveryJob::for_test_timeout(Duration::from_secs(5));
        let first = gate.enter_completion(&job).unwrap();
        let (tx, rx) = mpsc::channel();
        std::thread::scope(|scope| {
            for (index, name) in ["worker", "owner", "another owner"].into_iter().enumerate() {
                let tx = tx.clone();
                let gate_ref = &gate;
                let job = job.clone();
                scope.spawn(move || {
                    let _turn = if name == "worker" {
                        gate_ref.enter_completion(&job).unwrap()
                    } else {
                        gate_ref.enter(true, Duration::from_secs(5)).unwrap()
                    };
                    tx.send(name).unwrap();
                });
                let end = Instant::now() + Duration::from_secs(2);
                while gate.state().writers.len() != index + 1 {
                    assert!(Instant::now() < end);
                    std::thread::yield_now();
                }
            }
            drop(first);
        });
        drop(tx);
        assert_eq!(
            rx.iter().collect::<Vec<_>>(),
            ["owner", "worker", "another owner"]
        );
    }

    #[test]
    fn a_second_thread_waits_for_the_holder_instead_of_getting_busy() {
        use std::sync::atomic::AtomicBool;
        let gate = gate();
        let held = gate.enter(false, Duration::ZERO).unwrap();
        let released = Arc::new(AtomicBool::new(false));
        let (tx, rx) = mpsc::channel();
        let waiter = {
            let (gate, released) = (Arc::clone(&gate), Arc::clone(&released));
            std::thread::spawn(move || {
                let turn = gate.enter(true, Duration::from_secs(5));
                let after_release = released.load(Ordering::SeqCst);
                tx.send(()).unwrap();
                (turn.is_ok(), after_release)
            })
        };
        assert!(rx.recv_timeout(Duration::from_millis(100)).is_err());
        released.store(true, Ordering::SeqCst);
        drop(held);
        let (granted, after_release) = waiter.join().unwrap();
        assert!(granted);
        assert!(after_release);
    }

    #[test]
    fn the_same_thread_and_an_expired_wait_still_get_busy() {
        let gate = gate();
        let held = gate.enter(false, Duration::ZERO).unwrap();
        assert!(matches!(
            gate.enter(true, Duration::from_secs(5)),
            Err(StoreError::Busy)
        ));
        let other = {
            let gate = Arc::clone(&gate);
            std::thread::spawn(move || gate.enter(true, Duration::from_millis(50)).is_err())
        };
        assert!(other.join().unwrap());
        drop(held);
        assert!(gate.enter(false, Duration::ZERO).is_ok());
    }

    #[test]
    fn a_waiting_priority_thread_goes_before_waiting_others() {
        let gate = gate();
        let held = gate.enter(false, Duration::ZERO).unwrap();
        let order = Arc::new(Mutex::new(Vec::new()));
        let normal = {
            let (gate, order) = (Arc::clone(&gate), Arc::clone(&order));
            std::thread::spawn(move || {
                let _turn = gate.enter(false, Duration::from_secs(5)).unwrap();
                order.lock().unwrap().push("normal");
            })
        };
        std::thread::sleep(Duration::from_millis(30));
        let priority = {
            let (gate, order) = (Arc::clone(&gate), Arc::clone(&order));
            std::thread::spawn(move || {
                let _turn = gate.enter(true, Duration::from_secs(5)).unwrap();
                order.lock().unwrap().push("priority");
                std::thread::sleep(Duration::from_millis(20));
            })
        };
        std::thread::sleep(Duration::from_millis(30));
        drop(held);
        normal.join().unwrap();
        priority.join().unwrap();
        assert_eq!(*order.lock().unwrap(), ["priority", "normal"]);
    }

    #[test]
    fn only_one_thread_holds_the_turn_at_a_time() {
        let gate = gate();
        let inside = Arc::new(AtomicUsize::new(0));
        let threads: Vec<_> = (0..6)
            .map(|index| {
                let (gate, inside) = (Arc::clone(&gate), Arc::clone(&inside));
                std::thread::spawn(move || {
                    for _ in 0..50 {
                        let _turn = gate.enter(index == 0, Duration::from_secs(10)).unwrap();
                        assert_eq!(inside.fetch_add(1, Ordering::SeqCst), 0);
                        std::thread::yield_now();
                        inside.fetch_sub(1, Ordering::SeqCst);
                    }
                })
            })
            .collect();
        for thread in threads {
            thread.join().unwrap();
        }
    }

    #[test]
    fn retry_busy_stops_on_success_other_errors_or_the_deadline() {
        let mut calls = 0;
        assert!(
            retry_busy(Duration::from_secs(1), || {
                calls += 1;
                if calls < 3 {
                    Err(StoreError::Busy)
                } else {
                    Ok(())
                }
            })
            .is_ok()
        );
        assert_eq!(calls, 3);
        assert!(matches!(
            retry_busy(Duration::from_secs(1), || Err(StoreError::Invalid)),
            Err(StoreError::Invalid)
        ));
        assert!(matches!(
            retry_busy(Duration::from_millis(10), || Err(StoreError::Busy)),
            Err(StoreError::Busy)
        ));
    }
}
