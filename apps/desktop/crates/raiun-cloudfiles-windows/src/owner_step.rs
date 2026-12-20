//! One owner-thread step, so fail-closed owner checks can run once per step.

use std::{
    cell::Cell,
    marker::PhantomData,
    sync::atomic::{AtomicU64, Ordering},
};

static NEXT_STEP: AtomicU64 = AtomicU64::new(1);

thread_local! {
    static CURRENT_STEP: Cell<u64> = const { Cell::new(0) };
}

/// While this lives on a thread, the SQLite recovery owner verifies its lease
/// at the first store access in the step and before every write transaction,
/// not on every access. With no scope, every access verifies as before. A
/// failed verification never marks a step; each scope gets a fresh step.
pub struct OwnerStepScope {
    previous: u64,
    _thread_bound: PhantomData<*const ()>,
}

impl OwnerStepScope {
    pub fn enter() -> Self {
        let step = NEXT_STEP.fetch_add(1, Ordering::Relaxed);
        Self {
            previous: CURRENT_STEP.with(|current| current.replace(step)),
            _thread_bound: PhantomData,
        }
    }
}

impl Drop for OwnerStepScope {
    fn drop(&mut self) {
        // A quota hold kept for this step ends with it.
        crate::streamed_store::release_parked_quota();
        CURRENT_STEP.with(|current| current.set(self.previous));
    }
}

/// Releases a recovery quota hold the current owner step kept between uses.
/// Call before the owner waits idle inside a step.
pub fn release_step_quota() {
    crate::streamed_store::release_parked_quota();
}

/// The step active on this thread, or 0 when there is none.
pub(crate) fn current_step() -> u64 {
    CURRENT_STEP.with(Cell::get)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scopes_are_unique_nested_and_restored() {
        assert_eq!(current_step(), 0);
        let outer = OwnerStepScope::enter();
        let first = current_step();
        assert_ne!(first, 0);
        {
            let _inner = OwnerStepScope::enter();
            assert_ne!(current_step(), first);
            assert_ne!(current_step(), 0);
        }
        assert_eq!(current_step(), first);
        drop(outer);
        assert_eq!(current_step(), 0);
        let again = OwnerStepScope::enter();
        assert_ne!(current_step(), first);
        drop(again);
        std::thread::spawn(|| assert_eq!(current_step(), 0))
            .join()
            .unwrap();
    }
}
