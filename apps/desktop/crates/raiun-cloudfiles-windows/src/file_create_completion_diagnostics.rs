//! Original-attempt diagnostic facts only. No paths, identities, revisions,
//! credentials or native-completion authority are retained in this annotation.
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};

macro_rules! stages {
    ($($name:ident => $description:literal),+ $(,)?) => {
        #[derive(Clone, Copy)]
        #[repr(u32)]
        pub(crate) enum Stage { $($name),+ }
        impl Stage {
            fn code(self) -> u32 { self as u32 + 1 }
            fn context(code: u32) -> Option<&'static str> {
                $(if code == Self::$name.code() {
                    return Some(concat!("File creation paused: ", $description,
                        ". Recovery files have been kept."));
                })+
                None
            }
        }
    };
}
stages! {
    OriginalContext => "the original completion owner or context could not be verified",
    CaptureAttempt => "the prepared file no longer matched its original capture attempt",
    CaptureStoreBinding => "the recovery store binding could not be verified before capture",
    CaptureSourceProbe => "the local file could not be opened for metadata before capture",
    CaptureContext => "the local capture authorization changed",
    CaptureParent => "the parent directory chain could not be pinned before capture",
    CapturePath => "the source path could not be resolved before capture",
    CaptureProbeShape => "the source metadata probe did not establish a plain file",
    CaptureProtectedOpen => "the source could not be opened with a protected handle",
    CaptureReference => "the protected source handle could not be referenced",
    CaptureShape => "the protected source was not verified as a plain single-link file",
    CaptureRevision => "the protected source revision could not be read",
    CaptureIdentity => "the protected source did not match the original probe or was already in use",
    CaptureRoot => "the original drive identity or registration could not be rechecked before capture",
    CaptureRecheckShape => "the protected source metadata changed before capture",
    CaptureRecheckRevision => "the protected source revision changed or could not be rechecked",
    CaptureRecheckParent => "the parent directory chain could not be reverified before capture",
    CaptureRecheckPath => "the protected source path could not be reverified before capture",
    CaptureWorkerFacts => "the worker and owner disagreed on the file or its ancestor identities",
    CaptureReservation => "the protected snapshot reservation could not be acquired",
    CaptureSnapshot => "the protected snapshot could not be captured or committed",
    CaptureFileJoin => "the protected snapshot could not be joined to its file intent",
    CaptureDispatchKey => "the protected snapshot dispatch key could not be verified",
    Publication => "the verified file identity could not enter local publication",
    SourceReference => "the original protected file handle could not be referenced",
    RootIdentity => "the original drive identity check failed before completion",
    RootRegistration => "the original drive registration check failed before completion",
    SourceSnapshot => "the original file metadata or revision could not be verified before conversion",
    ParentIdentity => "the original file parent identity check failed before conversion",
    SourcePath => "the original file parent identity or path check failed before conversion",
    SourceHashBeforeConvert => "local file bytes could not be verified before conversion",
    SourceSnapshotAfterHash => "the file metadata or revision could not be verified after the pre-conversion hash",
    ConvertAndMarkInSync => "Windows refused the combined verified-file conversion and in-sync update",
    ConvertedUsn => "Windows returned an invalid file revision after conversion",
    PlaceholderIdentity => "the converted placeholder identity could not be verified",
    SourceHashAfterConvert => "local file bytes could not be verified after conversion",
    ConvertedUsnRead => "the converted file revision could not be read",
    ConvertedUsnCompare => "the converted file revision did not match the conversion result",
    ConvertedShape => "the converted file metadata, path or placeholder state did not match",
    ConversionJournal => "the converted file journal revision could not be established",
    ConversionJournalStable => "the converted file could not be verified at its journal revision",
    CompletionClaim => "the original file completion claim was no longer available",
    InSyncShape => "Windows file metadata or in-sync state could not be verified",
    SourceHashAfterSync => "local file bytes could not be verified after the in-sync update",
    InSyncUsnRead => "the in-sync file revision could not be read",
    InSyncUsnCompare => "the in-sync file revision did not match the update result",
    FinalRootIdentity => "the drive identity could not be verified after the in-sync update",
    FinalRootRegistration => "the drive registration could not be verified after the in-sync update",
    FinalCurrent => "the original owner could not be verified after the in-sync update",
    PostPublicationCurrent => "the original recovery context could not be verified after local publication",
    CompletionReport => "the original verified completion report did not match its intent",
    SnapshotLease => "the original protected snapshot could not enter completion recording",
    SnapshotAck => "the original protected snapshot acknowledgement could not be recorded",
    JoinCompletion => "the original file completion record could not be appended",
    CustodyAdmission => "the original upload authorization or job was no longer current during completion",
    CustodyClose => "an unverifiable close prevented completion",
    CustodyVaultLock => "the vault change check was unavailable during completion",
    CustodyVaultPending => "unresolved vault changes prevented completion",
    CustodyRoot => "the original registered drive root could not be verified during completion",
    CustodyCurrent => "the original recovery context could not be verified during completion recording",
}

pub(crate) struct Trace {
    current: AtomicU32,
    // One immutable first-failure fact: stage in the upper word and optional
    // nonzero local HRESULT bits in the lower word. No error strings retained.
    failed: AtomicU64,
}
impl Trace {
    pub(crate) fn new() -> Self {
        Self {
            current: AtomicU32::new(Stage::OriginalContext.code()),
            failed: AtomicU64::new(0),
        }
    }
    pub(crate) fn enter(&self, stage: Stage) {
        self.current.store(stage.code(), Ordering::Release);
    }
    pub(crate) fn fail(&self) {
        self.latch(self.current.load(Ordering::Acquire), None);
    }
    pub(crate) fn fail_at(&self, stage: Stage) {
        self.latch(stage.code(), None);
    }
    pub(crate) fn fail_error(&self, error: &crate::Error) {
        let hresult = match error {
            crate::Error::Native { hresult, .. } if *hresult != 0 => Some(*hresult as u32),
            _ => None,
        };
        self.latch(self.current.load(Ordering::Acquire), hresult);
    }
    fn latch(&self, code: u32, hresult: Option<u32>) {
        let fact = (u64::from(code) << 32) | u64::from(hresult.unwrap_or(0));
        let _ = self
            .failed
            .compare_exchange(0, fact, Ordering::AcqRel, Ordering::Acquire);
    }
    pub(crate) fn failure_context(&self) -> Option<&'static str> {
        Stage::context((self.failed.load(Ordering::Acquire) >> 32) as u32)
    }
    pub(crate) fn failure_hresult(&self) -> Option<u32> {
        let fact = self.failed.load(Ordering::Acquire);
        let code = fact as u32;
        (fact >> 32 != 0 && code != 0).then_some(code)
    }
}
