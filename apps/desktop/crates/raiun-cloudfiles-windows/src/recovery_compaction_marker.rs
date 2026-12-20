//! Offline compaction (S5b): the write-ahead marker Registry2 holds while a
//! Live store is being rewritten through export -> unchanged migration.
//! Data and DPAPI sealing ONLY. It grants no import, Live, move or delete
//! authority; the registry broker re-authenticates the sealed copy, the
//! exact Live head and the bound native identities on every transition.
//! Inert: nothing calls these while COMPACTION_ENABLED is false.
use crate::EditRecordProtector;
use crate::recovery_journal::JournalContext;
use crate::streamed_store::{StoreError, StorePolicy};
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

/// Process-wide gate for every compaction transition and the pack-absent
/// guard exception. While false the registry/startup behaviour is exactly
/// the pre-compaction behaviour.
pub const COMPACTION_ENABLED: bool = false;

/// Directory names the bound identities live under (never authority alone).
pub const RECOVERY_PACK_DIRECTORY: &str = crate::recovery_admission::PACK_ROOT;
pub const RECOVERY_LOOSE_V2_DIRECTORY: &str = crate::streamed_store::V2_STORE_ROOT;
/// `<state parent>/<RETIRED_PARENT>/<marker.retired_name>/` holds the moved
/// old v3 and old loose v2 directories under their original names.
pub const RECOVERY_RETIRED_PARENT: &str = "Raiun-retired-recovery";

const MARKER_DOMAIN: &[u8] = b"raiun/recovery-compaction/marker/v1\0";
const MAX_NAME: usize = 128;
pub const MAX_SEALED_MARKER_BYTES: usize = 4096;

/// Write-ahead phases. Each `Moving*` phase is recorded BEFORE its move; on
/// restart that move is either not done or done, decided by native identity
/// at both locations. `Exported` precedes every move (abort allowed only
/// there); `ObserveVerified` is the only phase the migration may start from.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecoveryCompactionPhase {
    Exported,
    MovingOldV3,
    MovingOldV2,
    MovingStaged,
    ObserveVerified,
}

impl RecoveryCompactionPhase {
    pub fn next(self) -> Option<Self> {
        match self {
            Self::Exported => Some(Self::MovingOldV3),
            Self::MovingOldV3 => Some(Self::MovingOldV2),
            Self::MovingOldV2 => Some(Self::MovingStaged),
            Self::MovingStaged => Some(Self::ObserveVerified),
            Self::ObserveVerified => None,
        }
    }
    pub fn previous(self) -> Option<Self> {
        match self {
            Self::Exported => None,
            Self::MovingOldV3 => Some(Self::Exported),
            Self::MovingOldV2 => Some(Self::MovingOldV3),
            Self::MovingStaged => Some(Self::MovingOldV2),
            Self::ObserveVerified => Some(Self::MovingStaged),
        }
    }
}

/// Native identity (volume serial, file index) of a bound directory.
pub type RecoveryCompactionIdentity = (u32, u64);

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecoveryCompactionMarker {
    /// The exact 84-byte witnessed Live head being compacted (lets a later
    /// read-only verifier reopen the retired store at exactly this head).
    pub old_head: Vec<u8>,
    pub old_head_digest: [u8; 32],
    pub old_store_id: [u8; 16],
    pub old_source_commitment: [u8; 32],
    /// `ExportedTree::roster()` digest; the real post-move observation and
    /// the migration's planned source must both equal it.
    pub staged_roster: [u8; 32],
    pub carried_rows_digest: [u8; 32],
    pub nonce: [u8; 32],
    pub phase: RecoveryCompactionPhase,
    /// Reverse mode (write-ahead undo). Once set it never clears: forward
    /// and reverse can never interleave; it ends only in the verified abort.
    /// While reverting, `phase` names the move being UNDONE.
    pub reverting: bool,
    pub staged_v2_root: RecoveryCompactionIdentity,
    pub old_v3_dir: RecoveryCompactionIdentity,
    pub old_v2_root: RecoveryCompactionIdentity,
    /// Fixed single-component names (never authority on their own).
    pub staging_name: String,
    pub retired_name: String,
    /// (max_content_bytes, max_state_bytes, max_entries, max_metadata_bytes_per_scan).
    pub policy: [u64; 4],
    /// The explicit request stamp (14 digits) this run executes.
    pub stamp: String,
    /// Location-independent digest of the carried Entry rows (see
    /// `recovery_compaction::content_digest`), with row and class counts
    /// (directories, empty files, files). The new Live store must match.
    pub content_digest: [u8; 32],
    pub content_rows: u64,
    pub content_counts: [u64; 3],
}

/// A request stamp: exactly 14 ASCII digits (yyyymmddHHMMSS).
pub fn valid_stamp(stamp: &str) -> bool {
    stamp.len() == 14 && stamp.bytes().all(|b| b.is_ascii_digit())
}

/// What a Live state keeps after a completed compaction: enough to later
/// relocate the retired directories by identity. Never a delete authority.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecoveryCompactionSummary {
    pub old_head: Vec<u8>,
    pub old_head_digest: [u8; 32],
    pub old_store_id: [u8; 16],
    pub carried_rows_digest: [u8; 32],
    pub old_v3_dir: RecoveryCompactionIdentity,
    pub old_v2_root: RecoveryCompactionIdentity,
    pub stamp: String,
    pub content_digest: [u8; 32],
    pub content_rows: u64,
    pub content_counts: [u64; 3],
}

pub fn policy_tuple(policy: StorePolicy) -> [u64; 4] {
    [
        policy.max_content_bytes,
        policy.max_state_bytes,
        policy.max_entries as u64,
        policy.max_metadata_bytes_per_scan,
    ]
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= MAX_NAME
        && name != "."
        && name != ".."
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

fn valid_identity(identity: RecoveryCompactionIdentity) -> bool {
    identity.1 != 0
}

impl RecoveryCompactionMarker {
    pub fn validate(&self) -> Result<(), StoreError> {
        let identities = [self.staged_v2_root, self.old_v3_dir, self.old_v2_root];
        if self.old_head.len() != 84
            || &self.old_head[..8] != b"RJ3HEAD\0"
            || self.old_head[44..76] != self.old_head_digest
            || self.old_head[20..36] != self.old_store_id
            || self.old_head_digest == [0; 32]
            || self.old_store_id == [0; 16]
            || self.old_source_commitment == [0; 32]
            || self.staged_roster == [0; 32]
            || self.carried_rows_digest == [0; 32]
            || self.nonce == [0; 32]
            || !identities.iter().copied().all(valid_identity)
            || identities[0] == identities[1]
            || identities[0] == identities[2]
            || identities[1] == identities[2]
            || !valid_name(&self.staging_name)
            || !valid_name(&self.retired_name)
            || self.staging_name == self.retired_name
            || self.policy.contains(&0)
            || !valid_stamp(&self.stamp)
            || self.content_digest == [0; 32]
            || self.content_rows == 0
            || self
                .content_counts
                .iter()
                .try_fold(0u64, |sum, count| sum.checked_add(*count))
                != Some(self.content_rows)
        {
            return Err(StoreError::Invalid);
        }
        Ok(())
    }

    /// Identical marker at the next phase (the only FORWARD advance allowed;
    /// never from or into reverse mode).
    pub fn advanced(&self) -> Result<Self, StoreError> {
        self.validate()?;
        if self.reverting {
            return Err(StoreError::Invalid);
        }
        let mut next = self.clone();
        next.phase = self.phase.next().ok_or(StoreError::Invalid)?;
        Ok(next)
    }

    /// The next REVERSE step: forward(p) -> reverting(p) (enter, only once a
    /// move was recorded), then reverting(p) -> reverting(p-1) (the undo of
    /// move p is proven done). Exported+reverting ends only in the abort.
    pub fn reverted(&self) -> Result<Self, StoreError> {
        self.validate()?;
        let mut next = self.clone();
        if !self.reverting {
            if self.phase == RecoveryCompactionPhase::Exported {
                return Err(StoreError::Invalid);
            }
            next.reverting = true;
        } else {
            next.phase = self.phase.previous().ok_or(StoreError::Invalid)?;
        }
        Ok(next)
    }

    /// True when `next` is exactly `self` one forward phase later.
    pub fn is_advance_to(&self, next: &Self) -> bool {
        self.advanced().is_ok_and(|expected| &expected == next)
    }

    /// True when `next` is exactly `self`'s next reverse step.
    pub fn is_revert_to(&self, next: &Self) -> bool {
        self.reverted().is_ok_and(|expected| &expected == next)
    }

    pub fn summary(&self) -> RecoveryCompactionSummary {
        RecoveryCompactionSummary {
            old_head: self.old_head.clone(),
            old_head_digest: self.old_head_digest,
            old_store_id: self.old_store_id,
            carried_rows_digest: self.carried_rows_digest,
            old_v3_dir: self.old_v3_dir,
            old_v2_root: self.old_v2_root,
            stamp: self.stamp.clone(),
            content_digest: self.content_digest,
            content_rows: self.content_rows,
            content_counts: self.content_counts,
        }
    }

    fn aad(context: &JournalContext) -> Vec<u8> {
        let original = context.original_state();
        let mut aad = MARKER_DOMAIN.to_vec();
        aad.extend_from_slice(&context.scope_digest());
        aad.extend_from_slice(&context.owner_context_digest());
        aad.extend_from_slice(&original.volume_serial.to_le_bytes());
        aad.extend_from_slice(&original.file_index.to_le_bytes());
        aad
    }

    /// DPAPI-seal this marker bound to the exact journal context.
    pub fn seal(
        &self,
        protector: &dyn EditRecordProtector,
        context: &JournalContext,
    ) -> Result<Vec<u8>, StoreError> {
        self.validate()?;
        let plain = Zeroizing::new(serde_json::to_vec(self).map_err(|_| StoreError::Invalid)?);
        let sealed = protector
            .seal(&Self::aad(context), &plain)
            .map_err(|_| StoreError::CorruptEvidence)?;
        if sealed.is_empty() || sealed.len() > MAX_SEALED_MARKER_BYTES {
            return Err(StoreError::ScanLimit);
        }
        Ok(sealed)
    }

    /// Open a sealed marker; the caller must compare it to its plaintext copy.
    pub fn open(
        protector: &dyn EditRecordProtector,
        context: &JournalContext,
        sealed: &[u8],
    ) -> Result<Self, StoreError> {
        if sealed.is_empty() || sealed.len() > MAX_SEALED_MARKER_BYTES {
            return Err(StoreError::CorruptEvidence);
        }
        let plain = Zeroizing::new(
            protector
                .open(&Self::aad(context), sealed)
                .map_err(|_| StoreError::CorruptEvidence)?,
        );
        let marker: Self =
            serde_json::from_slice(&plain).map_err(|_| StoreError::CorruptEvidence)?;
        marker.validate().map_err(|_| StoreError::CorruptEvidence)?;
        Ok(marker)
    }
}

/// Marker-derived proof for the ONE single-count compaction import: the
/// staged loose entries are not charged on top of the new pack's entries
/// (bytes always are). Minted only from an authenticated, forward
/// Pending(ObserveVerified) marker whose slot/roster/policy checks passed;
/// admission re-verifies roster and slot identity against the actual plan.
pub(crate) struct CompactionImportExemption {
    roster: [u8; 32],
    slot: RecoveryCompactionIdentity,
}

impl CompactionImportExemption {
    pub(crate) fn from_ready_marker(marker: &RecoveryCompactionMarker) -> Option<Self> {
        (COMPACTION_ENABLED
            && marker.phase == RecoveryCompactionPhase::ObserveVerified
            && !marker.reverting
            && marker.validate().is_ok())
        .then_some(Self {
            roster: marker.staged_roster,
            slot: marker.staged_v2_root,
        })
    }
    /// Post-move observation (write-ahead phase MovingStaged, or the ready
    /// phase): the staged tree is already in the slot by identity.
    pub(crate) fn from_moved_marker(marker: &RecoveryCompactionMarker) -> Option<Self> {
        (COMPACTION_ENABLED
            && matches!(
                marker.phase,
                RecoveryCompactionPhase::MovingStaged | RecoveryCompactionPhase::ObserveVerified
            )
            && !marker.reverting
            && marker.validate().is_ok())
        .then_some(Self {
            roster: marker.staged_roster,
            slot: marker.staged_v2_root,
        })
    }
    /// Pre-begin dry run ONLY, over the export-verified staging tree admitted
    /// as its own root: admission still requires the admitted root's v2
    /// identity to equal `slot`, so this cannot apply to the real state
    /// unless the staged root itself sits in the real slot.
    pub(crate) fn for_staged_export(
        export: &crate::recovery_compaction_export::ExportedTree,
    ) -> Option<Self> {
        COMPACTION_ENABLED.then(|| Self {
            roster: export.roster().digest,
            slot: export.root_identity(),
        })
    }
    pub(crate) fn roster(&self) -> [u8; 32] {
        self.roster
    }
    pub(crate) fn slot(&self) -> RecoveryCompactionIdentity {
        self.slot
    }
}

/// Proof that the ORIGINAL store still opened and fully verified at exactly
/// the Live head the marker was begun from. Minted only inside this crate
/// from a complete typed accounting; required by the abort transition.
pub struct RecoveryCompactionAbortProof {
    context: JournalContext,
    head: [u8; 84],
}

impl RecoveryCompactionAbortProof {
    #[allow(dead_code)] // Minted by the S5 executor (not written yet).
    pub(crate) fn from_verified(
        accounting: &crate::recovery_packed_owner::CompleteTypedAccounting,
    ) -> Result<Self, StoreError> {
        if !accounting.has_import_seal() || accounting.unresolved_tail().is_some() {
            return Err(StoreError::IncompleteEvidence);
        }
        Ok(Self {
            context: accounting.context(),
            head: accounting.head().to_witness_bytes(),
        })
    }
    pub fn context(&self) -> JournalContext {
        self.context
    }
    pub fn head(&self) -> [u8; 84] {
        self.head
    }
}
