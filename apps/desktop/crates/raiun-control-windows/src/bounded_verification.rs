//! Transaction-local, bounded parallel verification without an executor queue.
use std::{
    cell::Cell,
    io,
    panic::{AssertUnwindSafe, catch_unwind},
    sync::{
        Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    thread,
};

const MAX_HELPERS: usize = 3;
static HELPERS: AtomicUsize = AtomicUsize::new(0);
thread_local! {
    static VERIFYING: Cell<bool> = const { Cell::new(false) };
}

#[derive(Debug)]
pub enum BatchError<E> {
    Work(E),
    Execution(io::Error),
}

struct HelperPermit;
impl HelperPermit {
    #[allow(
        deprecated,
        reason = "Rust 1.85 supports fetch_update but not try_update"
    )]
    fn acquire() -> Option<Self> {
        HELPERS
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |used| {
                (used < MAX_HELPERS).then_some(used + 1)
            })
            .ok()
            .map(|_| Self)
    }
}
impl Drop for HelperPermit {
    fn drop(&mut self) {
        HELPERS.fetch_sub(1, Ordering::AcqRel);
    }
}

struct Verifying(bool);
impl Verifying {
    fn enter() -> Self {
        Self(VERIFYING.replace(true))
    }
}
impl Drop for Verifying {
    fn drop(&mut self) {
        VERIFYING.set(self.0);
    }
}

/// Run independent read-only items with at most three additional helper threads
/// across this process. The caller also works; recursive calls stay serial.
/// Cancellation stops new items, but already admitted synchronous IO must join.
/// No result is returned unless every item succeeds, in original index order.
pub fn map<T: Send, E: Send>(
    count: usize,
    cancelled: &AtomicBool,
    work: impl Fn(usize) -> Result<T, E> + Sync,
) -> Result<Vec<T>, BatchError<E>> {
    if cancelled.load(Ordering::Acquire) {
        return Err(BatchError::Execution(io::Error::new(
            io::ErrorKind::Interrupted,
            "Verification batch cancelled",
        )));
    }
    let mut slots = Vec::new();
    slots.try_reserve_exact(count).map_err(|error| {
        cancelled.store(true, Ordering::Release);
        BatchError::Execution(io::Error::other(error))
    })?;
    slots.resize_with(count, || None);
    let slots = Mutex::new(slots);
    let error = Mutex::new(None);
    let next = AtomicUsize::new(0);
    let allow_helpers = !VERIFYING.get();
    let _verifying = Verifying::enter();
    let fail = |failure| {
        // No caller work runs under this mutex. A poisoned state still fails
        // closed; cancellation is sticky across all nested verification calls.
        let mut first = error
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if first.is_none() {
            *first = Some(failure);
        }
        cancelled.store(true, Ordering::Release);
    };
    let run = || {
        let _verifying = Verifying::enter();
        while !cancelled.load(Ordering::Acquire) {
            let index = next.fetch_add(1, Ordering::Relaxed);
            if index >= count || cancelled.load(Ordering::Acquire) {
                break;
            }
            match catch_unwind(AssertUnwindSafe(|| work(index))) {
                Ok(Ok(value)) => match slots.lock() {
                    Ok(mut slots) => slots[index] = Some(value),
                    Err(_) => {
                        fail(BatchError::Execution(io::Error::other(
                            "Verification result storage failed",
                        )));
                        break;
                    }
                },
                Ok(Err(error)) => {
                    fail(BatchError::Work(error));
                    break;
                }
                Err(_) => {
                    fail(BatchError::Execution(io::Error::other(
                        "Verification worker panicked",
                    )));
                    break;
                }
            }
        }
    };
    thread::scope(|scope| {
        let mut helpers = Vec::with_capacity(MAX_HELPERS);
        if allow_helpers {
            for _ in 0..MAX_HELPERS.min(count.saturating_sub(1)) {
                let Some(permit) = HelperPermit::acquire() else {
                    break;
                };
                let run = &run;
                match thread::Builder::new().spawn_scoped(scope, move || {
                    let _permit = permit;
                    run();
                }) {
                    Ok(helper) => helpers.push(helper),
                    Err(error) => {
                        fail(BatchError::Execution(error));
                        break;
                    }
                }
            }
        }
        run();
        for helper in helpers {
            if helper.join().is_err() {
                fail(BatchError::Execution(io::Error::other(
                    "Verification helper failed",
                )));
            }
        }
    });
    if let Some(error) = error
        .into_inner()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
    {
        return Err(error);
    }
    if cancelled.load(Ordering::Acquire) {
        return Err(BatchError::Execution(io::Error::new(
            io::ErrorKind::Interrupted,
            "Verification batch cancelled",
        )));
    }
    slots
        .into_inner()
        .map_err(|_| BatchError::Execution(io::Error::other("Verification result storage failed")))?
        .into_iter()
        .map(|value| {
            value.ok_or_else(|| {
                BatchError::Execution(io::Error::other("Verification batch incomplete"))
            })
        })
        .collect()
}
