//! Scheduling only: coordinate live fresh-file conditional PUTs that share
//! a Space/root revision. This provides no credential or mutation authority.
use crate::BackendError;
use std::{
    collections::HashMap,
    sync::{Arc, Condvar, Mutex, Weak},
    time::Duration,
};

// A cohort is open only while its members check fresh metadata. The first
// member to finish seals it. No PUT starts until every admitted member has
// completed its own ancestry, absence, parent and root checks. Later writes
// start their next checks only after all checked 201s and independent
// target observations. The full conditional GETs can still overlap.
const WIDTH: u64 = 4;

struct Target {
    parent: String,
    path: String,
}

impl Target {
    // Only a provably different component separates two targets. Equality,
    // an ancestor, or ambiguous Windows case folding waits for a later cohort.
    fn independent(&self, other: &Self) -> bool {
        let distinct =
            |a: &str, b: &str| a.is_ascii() && b.is_ascii() && !a.eq_ignore_ascii_case(b);
        let different_path = self
            .path
            .split('/')
            .zip(other.path.split('/'))
            .any(|(a, b)| distinct(a, b));
        different_path
            && (self.parent != other.parent
                || distinct(
                    self.path.rsplit('/').next().unwrap_or_default(),
                    other.path.rsplit('/').next().unwrap_or_default(),
                ))
    }
}

#[derive(Default)]
struct State {
    active: u64,
    issued: u64,
    head: u64,
    members: Vec<Target>,
    sealed: bool,
    ready: usize,
    accepted: usize,
    closed: bool,
}

#[derive(Default)]
struct Gate {
    state: Mutex<State>,
    changed: Condvar,
}

#[derive(Default)]
pub(crate) struct Gates {
    // The enclosing backend already binds the original account/origin. Weak
    // entries retain no historical gate; live entries are bounded by original
    // in-flight native create tasks, not by the number of past Spaces.
    entries: Mutex<HashMap<(String, String), Weak<Gate>>>,
}
impl Gates {
    pub(crate) fn prepare(
        &self,
        space: &str,
        root: &str,
        mut check: impl FnMut() -> Result<(), BackendError>,
    ) -> Result<PreparationPermit, BackendError> {
        check()?;
        if space.is_empty() || root.is_empty() {
            return Err(BackendError::Unavailable);
        }
        let gate = {
            let mut entries = self.entries.lock().map_err(|_| BackendError::Unavailable)?;
            entries.retain(|_, gate| gate.strong_count() != 0);
            let key = (space.to_owned(), root.to_owned());
            match entries.get(&key).and_then(Weak::upgrade) {
                Some(gate) => gate,
                None => {
                    let gate = Arc::new(Gate::default());
                    entries.insert(key, Arc::downgrade(&gate));
                    gate
                }
            }
        };
        gate.reserve_preparation(&mut check)?;
        let permit = PreparationPermit { gate: Some(gate) };
        check()?;
        Ok(permit)
    }
}

impl Gate {
    fn reserve_preparation(
        &self,
        check: &mut impl FnMut() -> Result<(), BackendError>,
    ) -> Result<(), BackendError> {
        self.wait_for(check, |state| {
            // A full cohort cannot accept another member even before its
            // first preflight finishes. Start the following route discoveries
            // as soon as that is known. join_checks still fences every mutable
            // parent check until all prior PUTs and target observations pass.
            let draining = if state.sealed || state.members.len() == WIDTH as usize {
                state
                    .members
                    .len()
                    .checked_sub(state.accepted)
                    .ok_or(BackendError::Unavailable)? as u64
            } else {
                0
            };
            if state.active >= WIDTH + draining {
                return Ok(false);
            }
            state.active = state
                .active
                .checked_add(1)
                .ok_or(BackendError::Unavailable)?;
            Ok(true)
        })
    }

    fn queue_write(&self) -> Result<u64, BackendError> {
        let mut state = self.state.lock().map_err(|_| BackendError::Unavailable)?;
        if state.closed {
            return Err(BackendError::Unavailable);
        }
        let ticket = state.issued;
        state.issued = ticket.checked_add(1).ok_or(BackendError::Unavailable)?;
        Ok(ticket)
    }

    fn join_checks(
        &self,
        ticket: u64,
        parent: &str,
        path: &str,
        check: &mut impl FnMut() -> Result<(), BackendError>,
    ) -> Result<(), BackendError> {
        if parent.is_empty() || path.is_empty() || path.ends_with('/') {
            return Err(BackendError::Unavailable);
        }
        let target = Target {
            parent: parent.to_owned(),
            path: path.to_owned(),
        };
        self.wait_for(check, |state| {
            if state.sealed
                || ticket != state.head
                || ticket >= state.issued
                || state.members.len() >= WIDTH as usize
                || !state.members.iter().all(|m| target.independent(m))
            {
                return Ok(false);
            }
            state.head = state.head.checked_add(1).ok_or(BackendError::Unavailable)?;
            state.members.push(Target {
                parent: target.parent.clone(),
                path: target.path.clone(),
            });
            Ok(true)
        })?;
        self.changed.notify_all();
        Ok(())
    }

    fn ready_for_put(
        &self,
        check: &mut impl FnMut() -> Result<(), BackendError>,
    ) -> Result<(), BackendError> {
        check()?;
        {
            let mut state = self.state.lock().map_err(|_| BackendError::Unavailable)?;
            if state.closed || state.ready >= state.members.len() {
                return Err(BackendError::Unavailable);
            }
            state.sealed = true;
            state.ready += 1;
        }
        self.changed.notify_all();
        // No native lock, account admission or metadata lease spans this wait.
        self.wait_for(check, |s| Ok(s.ready == s.members.len()))?;
        check()
    }

    fn wait_for(
        &self,
        check: &mut impl FnMut() -> Result<(), BackendError>,
        mut enter: impl FnMut(&mut State) -> Result<bool, BackendError>,
    ) -> Result<(), BackendError> {
        loop {
            check()?;
            let mut state = self.state.lock().map_err(|_| BackendError::Unavailable)?;
            if state.closed {
                return Err(BackendError::Unavailable);
            }
            if enter(&mut state)? {
                return Ok(());
            }
            drop(
                self.changed
                    .wait_timeout(state, Duration::from_millis(10))
                    .map_err(|_| BackendError::Unavailable)?,
            );
        }
    }

    fn accept_write(&self) {
        if let Ok(mut state) = self.state.lock() {
            if !state.sealed
                || state.ready != state.members.len()
                || state.accepted >= state.ready
                || state.active == 0
            {
                state.closed = true;
            } else {
                state.active -= 1;
                state.accepted += 1;
                if state.accepted == state.ready {
                    state.members.clear();
                    state.sealed = false;
                    state.ready = 0;
                    state.accepted = 0;
                }
            }
        }
        self.changed.notify_all();
    }

    fn close(&self) {
        if let Ok(mut state) = self.state.lock() {
            state.closed = true;
        }
        self.changed.notify_all();
    }
}

pub(crate) struct PreparationPermit {
    gate: Option<Arc<Gate>>,
}

impl PreparationPermit {
    pub(crate) fn begin_write(
        mut self,
        parent: &str,
        path: &str,
        mut check: impl FnMut() -> Result<(), BackendError>,
    ) -> Result<SendPermit, BackendError> {
        let gate = self.gate.as_ref().ok_or(BackendError::Unavailable)?;
        check()?;
        let ticket = gate.queue_write()?;
        gate.join_checks(ticket, parent, path, &mut check)?;
        let permit = SendPermit {
            arrival: Some(Preflight(Arc::clone(gate))),
            gate: self.gate.take(),
        };
        check()?;
        Ok(permit)
    }
}

impl Drop for PreparationPermit {
    fn drop(&mut self) {
        if let Some(gate) = self.gate.take() {
            gate.close();
        }
    }
}

/// Move-only, Sendable scheduling owner. It is not a verified cloud receipt.
pub(crate) struct SendPermit {
    arrival: Option<Preflight>,
    gate: Option<Arc<Gate>>,
}
// Non-cloneable, one-use second half of admission. The send permit is
// captured by the SDK success callback, so any early return closes the gate.
pub(crate) struct Preflight(Arc<Gate>);
impl Preflight {
    pub(crate) fn finish(
        self,
        mut check: impl FnMut() -> Result<(), BackendError>,
    ) -> Result<Box<dyn FnOnce() -> bool + Send>, BackendError> {
        self.0.ready_for_put(&mut check)?;
        // Strict body preparation can wait for bandwidth. A refusal in
        // that gap must fence any request that has not started yet. Once
        // dispatched, its original verification and recovery run to completion.
        Ok(Box::new(move || {
            self.0.state.lock().is_ok_and(|state| {
                !state.closed && state.sealed && state.ready == state.members.len()
            })
        }))
    }
}
impl SendPermit {
    pub(crate) fn preflight(&mut self) -> Result<Preflight, BackendError> {
        self.arrival.take().ok_or(BackendError::Unavailable)
    }

    /// The SDK checked body consumption, CREATED and fresh target metadata.
    /// Postflight hash/readback and native/journal verification are still due.
    pub(crate) fn accepted(mut self) {
        if let Some(gate) = self.gate.take() {
            gate.accept_write();
        }
    }
}
impl Drop for SendPermit {
    fn drop(&mut self) {
        if let Some(gate) = self.gate.take() {
            // Refusal/cancellation/panic before acceptance stops waiting peers.
            // Nothing is retried, and all original captures remain protected.
            gate.close();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ready_siblings_overlap_and_next_cohort_waits_for_both_acceptances() {
        let gates = Gates::default();
        let prepare = || gates.prepare("space", "root", || Ok(())).unwrap();
        let slow = prepare();
        let mut a = prepare().begin_write("parent", "dir/a", || Ok(())).unwrap();
        let mut b = prepare().begin_write("parent", "dir/b", || Ok(())).unwrap();
        let queued = prepare();
        let gate = Arc::clone(queued.gate.as_ref().unwrap());
        let once = || {
            let mut first = true;
            move || {
                if std::mem::take(&mut first) {
                    Ok(())
                } else {
                    Err(BackendError::Unavailable)
                }
            }
        };
        assert!(gate.reserve_preparation(&mut once()).is_err());
        let next = gate.queue_write().unwrap();
        assert!(
            gate.join_checks(next, "parent", "dir/A", &mut once())
                .is_err()
        );
        let start = std::time::Instant::now();
        let check = || {
            if start.elapsed() < Duration::from_secs(3) {
                Ok(())
            } else {
                Err(BackendError::Unavailable)
            }
        };
        std::thread::scope(|scope| {
            let first = scope.spawn(|| a.preflight().unwrap().finish(check));
            assert!(b.preflight().unwrap().finish(check).unwrap()());
            assert!(first.join().unwrap().unwrap()());
        });
        assert!(
            gate.join_checks(next, "parent", "dir/c", &mut once())
                .is_err()
        );
        b.accepted();
        assert!(
            gate.join_checks(next, "parent", "dir/c", &mut once())
                .is_err()
        );
        a.accepted();
        gate.join_checks(next, "parent", "dir/c", &mut once())
            .unwrap();
        let mut queued = queued;
        let mut c = SendPermit {
            arrival: Some(Preflight(Arc::clone(&gate))),
            gate: queued.gate.take(),
        };
        assert!(c.preflight().unwrap().finish(check).unwrap()());
        c.accepted();
        let mut d = slow.begin_write("parent", "dir/d", check).unwrap();
        assert!(d.preflight().unwrap().finish(check).unwrap()());
        d.accepted();
        let state = gate.state.lock().unwrap();
        assert_eq!(state.head, WIDTH);
        assert_eq!(state.active, 0);
        assert!(!state.closed);
    }

    #[test]
    fn failed_preflight_cancels_waiting_peers_before_put() {
        let gates = Gates::default();
        let prepare = || gates.prepare("space", "root", || Ok(())).unwrap();
        let mut a = prepare().begin_write("p", "a", || Ok(())).unwrap();
        let b = prepare().begin_write("p", "b", || Ok(())).unwrap();
        drop(b);
        assert!(a.preflight().unwrap().finish(|| Ok(())).is_err());
    }

    #[test]
    fn refused_put_or_abandoned_prefix_stops_waiting_sends() {
        let gates = Gates::default();
        let prepare = || gates.prepare("space", "root", || Ok(())).unwrap();
        let first = prepare().begin_write("p", "a", || Ok(())).unwrap();
        let next = prepare();
        drop(first);
        assert!(next.begin_write("p", "b", || Ok(())).is_err());

        let mut first = prepare().begin_write("p", "a", || Ok(())).unwrap();
        let next = prepare();
        let waiting = Arc::clone(next.gate.as_ref().unwrap());
        let dispatch = first.preflight().unwrap().finish(|| Ok(())).unwrap();
        drop(next);
        assert!(!dispatch());
        drop(first);
        assert!(gates.prepare("space", "root", || Ok(())).is_err());
        assert!(waiting.state.lock().unwrap().closed);
    }
}
