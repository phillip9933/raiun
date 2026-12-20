//! The single serialized Cloud Files owner thread is the critical path of a
//! copy. On hybrid processors Windows may run it on an efficiency core while
//! upload workers are busy, which doubled every owner operation in measured
//! copies. This asks Windows to keep that one thread at full execution speed
//! and counts, per busy owner tick, which core class it ran on. Scheduling and
//! diagnostics only: no recovery, custody or upload decision depends on it.

use std::sync::OnceLock;

#[repr(C)]
struct ProcessorNumber {
    group: u16,
    number: u8,
    reserved: u8,
}

#[repr(C)]
struct ThreadPowerThrottlingState {
    version: u32,
    control_mask: u32,
    state_mask: u32,
}

#[link(name = "kernel32")]
unsafe extern "system" {
    fn GetCurrentThread() -> isize;
    fn SetThreadInformation(
        thread: isize,
        class: i32,
        information: *const core::ffi::c_void,
        size: u32,
    ) -> i32;
    fn SetThreadPriority(thread: isize, priority: i32) -> i32;
    fn GetCurrentProcessorNumberEx(number: *mut ProcessorNumber);
    fn GetLogicalProcessorInformationEx(
        relationship: i32,
        buffer: *mut u8,
        length: *mut u32,
    ) -> i32;
}

const THREAD_POWER_THROTTLING: i32 = 3;
const THREAD_POWER_THROTTLING_CURRENT_VERSION: u32 = 1;
const THREAD_POWER_THROTTLING_EXECUTION_SPEED: u32 = 1;
const THREAD_PRIORITY_ABOVE_NORMAL: i32 = 1;
const RELATION_PROCESSOR_CORE: i32 = 0;

/// Opts the calling thread out of execution-speed throttling (EcoQoS) and
/// raises it one priority step. Returns whether both requests were accepted.
pub fn favor_owner_thread() -> bool {
    let state = ThreadPowerThrottlingState {
        version: THREAD_POWER_THROTTLING_CURRENT_VERSION,
        control_mask: THREAD_POWER_THROTTLING_EXECUTION_SPEED,
        state_mask: 0,
    };
    // SAFETY: the pseudo-handle names the calling thread; the state is a
    // properly sized, initialized THREAD_POWER_THROTTLING_STATE.
    let throttling = unsafe {
        SetThreadInformation(
            GetCurrentThread(),
            THREAD_POWER_THROTTLING,
            (&raw const state).cast(),
            size_of::<ThreadPowerThrottlingState>() as u32,
        )
    } != 0;
    // SAFETY: the pseudo-handle names the calling thread.
    let priority =
        unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_ABOVE_NORMAL) } != 0;
    throttling && priority
}

/// (group, logical number, efficiency class) per logical processor, and the
/// highest class seen (the performance cores on a hybrid processor).
type ProcessorClasses = (Vec<(u16, u8, u8)>, u8);

fn processor_classes() -> &'static ProcessorClasses {
    static CLASSES: OnceLock<ProcessorClasses> = OnceLock::new();
    CLASSES.get_or_init(|| {
        let mut length = 0u32;
        // SAFETY: a null buffer with zero length only queries the size.
        unsafe {
            GetLogicalProcessorInformationEx(
                RELATION_PROCESSOR_CORE,
                std::ptr::null_mut(),
                &raw mut length,
            )
        };
        if length == 0 || length > 1 << 20 {
            return (Vec::new(), 0);
        }
        let mut buffer = vec![0u8; length as usize];
        // SAFETY: the buffer holds `length` writable bytes.
        let ok = unsafe {
            GetLogicalProcessorInformationEx(
                RELATION_PROCESSOR_CORE,
                buffer.as_mut_ptr(),
                &raw mut length,
            )
        } != 0;
        if !ok {
            return (Vec::new(), 0);
        }
        let mut classes = Vec::new();
        let mut offset = 0usize;
        let read_u16 = |b: &[u8], at: usize| u16::from_le_bytes([b[at], b[at + 1]]);
        let read_u32 = |b: &[u8], at: usize| u32::from_le_bytes(b[at..at + 4].try_into().unwrap());
        // SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX / PROCESSOR_RELATIONSHIP:
        // Relationship@0 Size@4 Flags@8 EfficiencyClass@9 GroupCount@30,
        // GROUP_AFFINITY[] @32, each { Mask: u64 @0, Group: u16 @8 } of 16 bytes.
        while offset + 32 <= length as usize {
            let size = read_u32(&buffer, offset + 4) as usize;
            if size < 32 || offset + size > length as usize {
                break;
            }
            if read_u32(&buffer, offset) == RELATION_PROCESSOR_CORE as u32 {
                let class = buffer[offset + 9];
                let groups = read_u16(&buffer, offset + 30) as usize;
                for g in 0..groups {
                    let at = offset + 32 + g * 16;
                    if at + 16 > offset + size {
                        break;
                    }
                    let mask = u64::from_le_bytes(buffer[at..at + 8].try_into().unwrap());
                    let group = read_u16(&buffer, at + 8);
                    for bit in 0..64u8 {
                        if mask & (1u64 << bit) != 0 {
                            classes.push((group, bit, class));
                        }
                    }
                }
            }
            offset += size;
        }
        let top = classes
            .iter()
            .map(|(_, _, class)| *class)
            .max()
            .unwrap_or(0);
        (classes, top)
    })
}

/// Counts one busy owner tick on the calling thread's current core class.
pub fn sample_owner_core() {
    let mut number = ProcessorNumber {
        group: 0,
        number: 0,
        reserved: 0,
    };
    // SAFETY: writes one PROCESSOR_NUMBER for the calling thread.
    unsafe { GetCurrentProcessorNumberEx(&raw mut number) };
    let (classes, top) = processor_classes();
    let Some((_, _, class)) = classes
        .iter()
        .find(|(group, bit, _)| *group == number.group && *bit == number.number)
    else {
        return;
    };
    crate::recovery_checkpoint_timing::count_owner(if *class == *top {
        crate::recovery_checkpoint_timing::OwnerCost::OwnerOnPerformanceCore
    } else {
        crate::recovery_checkpoint_timing::OwnerCost::OwnerOnEfficiencyCore
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_logical_processor_has_a_class_and_the_calling_core_is_found() {
        let (classes, top) = processor_classes();
        assert!(!classes.is_empty());
        assert!(classes.iter().all(|(_, _, class)| class <= top));
        let threads = std::thread::available_parallelism().map_or(1, usize::from);
        assert_eq!(classes.len(), threads);
        assert!(favor_owner_thread());
        sample_owner_core();
    }
}
