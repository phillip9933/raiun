//! One scope-clamped validation batch. All workers debit the same allowance
//! before data IO; the enclosing budget is settled once, including unwind.
use super::{Budget, StoreError};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};

pub(super) struct SharedAllowance {
    remaining: Mutex<(usize, u64)>,
    cancelled: AtomicBool,
}
impl SharedAllowance {
    pub(super) fn remaining(&self) -> Result<(usize, u64), StoreError> {
        match self.remaining.lock() {
            Ok(value) => Ok(*value),
            Err(_) => {
                self.cancelled.store(true, Ordering::Release);
                Err(StoreError::Io)
            }
        }
    }
    pub(super) fn debit(&self, entries: usize, bytes: u64) -> Result<(), StoreError> {
        if self.cancelled.load(Ordering::Acquire) {
            return Err(StoreError::Io);
        }
        let mut value = self.remaining.lock().map_err(|_| {
            self.cancelled.store(true, Ordering::Release);
            StoreError::Io
        })?;
        if self.cancelled.load(Ordering::Acquire) {
            return Err(StoreError::Io);
        }
        let next_entries = value.0.checked_sub(entries);
        let next_bytes = value.1.checked_sub(bytes);
        match (next_entries, next_bytes) {
            (Some(entries), Some(bytes)) => {
                *value = (entries, bytes);
                Ok(())
            }
            _ => {
                self.cancelled.store(true, Ordering::Release);
                Err(StoreError::ScanLimit)
            }
        }
    }
}

struct Settlement<'a> {
    outer: &'a mut Budget,
    shared: Arc<SharedAllowance>,
}
impl Drop for Settlement<'_> {
    fn drop(&mut self) {
        // No user code runs with this mutex. Even a poisoned lock preserves
        // all completed debits; poisoning can never produce healthy output.
        let remaining = self
            .shared
            .remaining
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        self.outer.entries = remaining.0;
        self.outer.bytes = remaining.1;
    }
}

pub(super) fn map_with_budget<T: Send>(
    outer: &mut Budget,
    count: usize,
    work: impl Fn(usize, &mut Budget) -> Result<T, StoreError> + Sync,
) -> Result<Vec<T>, StoreError> {
    let initial = (outer.entries, outer.bytes);
    let shared = Arc::new(SharedAllowance {
        remaining: Mutex::new(initial),
        cancelled: AtomicBool::new(false),
    });
    let settlement = Settlement {
        outer,
        shared: Arc::clone(&shared),
    };
    let result =
        raiun_control_windows::bounded_verification::map(count, &shared.cancelled, |index| {
            let mut local = Budget {
                entries: initial.0,
                bytes: initial.1,
                shared: Some(Arc::clone(&shared)),
            };
            work(index, &mut local)
        });
    let result = match result {
        Ok(values)
            if !shared.remaining.is_poisoned() && !shared.cancelled.load(Ordering::Acquire) =>
        {
            Ok(values)
        }
        Ok(_) => Err(StoreError::Io),
        Err(raiun_control_windows::bounded_verification::BatchError::Work(error)) => Err(error),
        Err(raiun_control_windows::bounded_verification::BatchError::Execution(_)) => {
            Err(StoreError::Io)
        }
    };
    drop(settlement);
    result
}
