//! The SQLite recovery head lives outside the recovery database and its directory.

use super::{
    BaseDirectory, DpapiSessionStore, MAX_PROFILE_REGISTRY_BYTES, move_through, protect_bounded,
    unprotect_bounded,
};
use crate::{
    LegacyRecoveryMetadataDirectory, OwnedExclusiveLedgerFile, PinnedDirectory, PinnedFileIdentity,
    PinnedPrivateFileAccess, PrivateDirectory,
};
use sha2::{Digest, Sha256};
use std::{
    ffi::OsStr,
    fs::File,
    io::{self, Read, Write},
    sync::{Arc, Mutex},
};

const LOCK_FILE: &str = "sqlite-recovery-checkpoint.lock";
const HEAD_FILE: &str = "sqlite-recovery-checkpoint.bin";
const STAGE_FILES: [&str; 2] = [
    "sqlite-recovery-checkpoint.tmp",
    "sqlite-recovery-checkpoint-spare.tmp",
];
const DOMAIN: &[u8] = b"raiun/recovery-sqlite/checkpoint/v1\0";
const HEAD_MAGIC: &[u8; 8] = b"RAIUSQL1";
const ACTIVATION_FILE: &str = "sqlite-recovery-selection.bin";
const ACTIVATION_STAGE: &str = "sqlite-recovery-selection.tmp";
const REGISTRY_SWITCH_STAGE: &str = "sqlite-recovery-registry.tmp";
const ACTIVATION_MAX: usize = 256;
const ACTIVATION_SEAL_MAX: usize = 4096;
const ENVELOPE_BYTES: usize = 1024;
const CIPHERTEXT_MAX: usize = ENVELOPE_BYTES - 2;
type Head = [u8; 64];

/// The same existing lock as the broker, retained across source verification
/// and the two durable selection publications.
pub struct DesktopRecoveryBrokerLease {
    storage: DpapiSessionStore,
    lock: crate::OwnedPrivateReader,
}

/// A fixed protected checkpoint under an existing broker profiles directory.
/// The exact native owner lock stays held for the capability's lifetime.
pub struct SqliteRecoveryCheckpoint {
    original: Arc<LegacyRecoveryMetadataDirectory>,
    directory: Arc<PrivateDirectory>,
    context: [u8; 32],
    entropy: [u8; 32],
    owner: Mutex<Owner>,
}

/// The publication slot for one successor: a crash leftover holding exactly
/// that successor, or a free stage name.
enum StageSlot {
    Reusable(&'static str, PinnedFileIdentity),
    Vacant(&'static str),
}

struct Owner {
    lease: OwnedExclusiveLedgerFile,
    bootstrap: bool,
    held: bool,
}

impl DpapiSessionStore {
    /// Offline precheck may only enter an existing broker installation. It
    /// uses the same lifetime lock as Serve and cannot create broker state.
    pub fn lock_existing_broker_for_recovery(&self) -> io::Result<DesktopRecoveryBrokerLease> {
        let recovery = self.desktop_recovery()?;
        recovery.verify_path()?;
        let mut lease = recovery
            .profiles
            .open_owned_immutable_file(OsStr::new("broker.lock"))?;
        lease.try_lock_exclusive()?;
        recovery.verify_path()?;
        lease.verify()?;
        Ok(DesktopRecoveryBrokerLease {
            storage: self.clone(),
            lock: lease,
        })
    }

    /// An untouched slot is the only absent result. A partial publication or
    /// unauthenticatable marker blocks any choice of recovery backend.
    pub fn load_sqlite_recovery_selection(&self) -> io::Result<Option<Vec<u8>>> {
        let profiles = self.profile_registry_directory()?;
        let aad = self.selection_aad(&profiles)?;
        if read_selection_file(&profiles, ACTIVATION_STAGE)?.is_some()
            || read_selection_file(&profiles, REGISTRY_SWITCH_STAGE)?.is_some()
        {
            return Err(invalid(
                "SQLite recovery selection publication is incomplete",
            ));
        }
        let Some(sealed) = read_selection_file(&profiles, ACTIVATION_FILE)? else {
            return Ok(None);
        };
        let plain = self.unprotect_local_edit_record(&aad, &sealed)?;
        if plain.is_empty() || plain.len() > ACTIVATION_MAX {
            return Err(invalid("invalid SQLite recovery selection"));
        }
        profiles.verify_path()?;
        Ok(Some(plain.to_vec()))
    }

    fn selection_aad(&self, profiles: &PrivateDirectory) -> io::Result<Vec<u8>> {
        profiles.verify_path()?;
        let original = PinnedDirectory::open(&self.root)?;
        if let Some(BaseDirectory::DesktopRecovery(recovery)) = &self.base_directory
            && recovery.state.identity() != original.identity()
        {
            return Err(invalid("SQLite recovery state root changed"));
        }
        let mut aad = b"raiun/recovery-sqlite/backend-selection/v1\0".to_vec();
        for identity in [original.identity(), profiles.identity()] {
            aad.extend_from_slice(&identity.volume_serial.to_le_bytes());
            aad.extend_from_slice(&identity.file_index.to_le_bytes());
        }
        original.verify_path()?;
        Ok(aad)
    }

    /// Inspect the fixed checkpoint leaves without creating or repairing any state.
    /// A successful absence probe does not reserve the names for creation.
    pub fn sqlite_recovery_checkpoint_absent(
        &self,
        original: PinnedFileIdentity,
    ) -> io::Result<bool> {
        let (root, directory) = self.sqlite_checkpoint_directories(original)?;
        let absent = all_absent(&directory)?;
        root.verify_path()?;
        directory.verify_path()?;
        Ok(absent)
    }

    /// Claim an absent checkpoint for explicit first publication only.
    pub fn begin_sqlite_recovery_checkpoint(
        &self,
        original: PinnedFileIdentity,
        context: [u8; 32],
    ) -> io::Result<SqliteRecoveryCheckpoint> {
        self.sqlite_recovery_checkpoint(original, context, true)
    }

    /// Open only an existing checkpoint with an authenticated current head.
    pub fn open_sqlite_recovery_checkpoint(
        &self,
        original: PinnedFileIdentity,
        context: [u8; 32],
    ) -> io::Result<SqliteRecoveryCheckpoint> {
        self.sqlite_recovery_checkpoint(original, context, false)
    }

    fn sqlite_checkpoint_directories(
        &self,
        expected: PinnedFileIdentity,
    ) -> io::Result<(Arc<LegacyRecoveryMetadataDirectory>, Arc<PrivateDirectory>)> {
        if self.profile_directory.is_some() {
            return Err(invalid("SQLite checkpoint requires the base storage"));
        }
        if let Some(BaseDirectory::DesktopRecovery(recovery)) = &self.base_directory {
            recovery.verify_path()?;
            if recovery.state.identity() != expected {
                return Err(invalid("SQLite checkpoint state root changed"));
            }
            return Ok((Arc::clone(&recovery.state), Arc::clone(&recovery.profiles)));
        }
        if let Some(base) = &self.base_directory {
            base.verify_path()?;
        }
        let parent = PinnedDirectory::open(
            self.root
                .parent()
                .ok_or_else(|| invalid("missing state parent"))?,
        )?;
        let original = LegacyRecoveryMetadataDirectory::open_under(
            &parent,
            self.root
                .file_name()
                .ok_or_else(|| invalid("missing state name"))?,
        )?;
        let pinned = PinnedDirectory::open(&self.root)?;
        if original.identity() != expected || pinned.identity() != expected {
            return Err(invalid("SQLite checkpoint state root changed"));
        }
        let directory = PrivateDirectory::open_under(&pinned, OsStr::new("profiles"))?;
        original.verify_path()?;
        Ok((Arc::new(original), Arc::new(directory)))
    }

    fn sqlite_recovery_checkpoint(
        &self,
        expected: PinnedFileIdentity,
        context: [u8; 32],
        bootstrap: bool,
    ) -> io::Result<SqliteRecoveryCheckpoint> {
        if context == [0; 32] {
            return Err(invalid("invalid SQLite checkpoint context"));
        }
        let (original, directory) = self.sqlite_checkpoint_directories(expected)?;
        let mut lease = if bootstrap {
            if !all_absent(&directory)? {
                return Err(invalid("SQLite checkpoint leaf already exists"));
            }
            directory.create_owned_exclusive_ledger(OsStr::new(LOCK_FILE), 1)?
        } else {
            directory.open_owned_exclusive_ledger(OsStr::new(LOCK_FILE), 1)?
        };
        if lease.checked_len()? != 0 {
            return Err(invalid("invalid SQLite checkpoint owner file"));
        }
        let mut digest = Sha256::new();
        digest.update(DOMAIN);
        digest.update(context);
        for id in [expected, directory.identity(), lease.identity()] {
            digest.update(id.volume_serial.to_le_bytes());
            digest.update(id.file_index.to_le_bytes());
        }
        let checkpoint = SqliteRecoveryCheckpoint {
            original,
            directory,
            context,
            entropy: digest.finalize().into(),
            owner: Mutex::new(Owner {
                lease,
                bootstrap,
                held: false,
            }),
        };
        if !bootstrap {
            checkpoint.load_existing(&context)?;
        }
        Ok(checkpoint)
    }
}

impl DesktopRecoveryBrokerLease {
    /// Retire the old recovery references in the exact registry after the
    /// stopped maintenance caller proves the physical recovery trees absent.
    /// The independent SQLite slots must still be untouched here.
    pub fn publish_registry_after_recovery_removal(
        &self,
        original: PinnedFileIdentity,
        expected_registry: &[u8],
        next_registry: &[u8],
    ) -> io::Result<()> {
        if expected_registry.is_empty()
            || expected_registry.len() > MAX_PROFILE_REGISTRY_BYTES
            || next_registry.is_empty()
            || next_registry.len() > MAX_PROFILE_REGISTRY_BYTES
            || next_registry == expected_registry
        {
            return Err(invalid("invalid recovery registry reset input"));
        }
        self.lock.verify()?;
        let storage = &self.storage;
        let profiles = storage.profile_registry_directory()?;
        if storage.load_profile_registry()?.as_deref() != Some(expected_registry)
            || storage.load_sqlite_recovery_selection()?.is_some()
            || !storage.sqlite_recovery_checkpoint_absent(original)?
        {
            return Err(invalid("recovery registry reset evidence changed"));
        }
        write_switch_file(&profiles, REGISTRY_SWITCH_STAGE, next_registry)?;
        self.lock.verify()?;
        profiles.verify_path()?;
        if storage.load_profile_registry()?.as_deref() != Some(expected_registry) {
            return Err(invalid("account registry changed during recovery reset"));
        }
        move_through(
            &profiles.path().join(REGISTRY_SWITCH_STAGE),
            &profiles.path().join("registry.json"),
            true,
        )?;
        self.lock.verify()?;
        if storage.load_profile_registry()?.as_deref() != Some(next_registry)
            || storage.load_sqlite_recovery_selection()?.is_some()
            || !storage.sqlite_recovery_checkpoint_absent(original)?
        {
            return Err(invalid("recovery registry reset readback failed"));
        }
        Ok(())
    }

    /// Publish the independent selection first, then update the registry
    /// version. A crash between them is a hold. A started switch is never
    /// discarded or automatically recreated.
    pub fn publish_sqlite_recovery_selection(
        &self,
        selection: &[u8],
        expected_registry: &[u8],
        next_registry: &[u8],
    ) -> io::Result<()> {
        if selection.is_empty()
            || selection.len() > ACTIVATION_MAX
            || expected_registry.is_empty()
            || expected_registry.len() > MAX_PROFILE_REGISTRY_BYTES
            || next_registry.is_empty()
            || next_registry.len() > MAX_PROFILE_REGISTRY_BYTES
            || next_registry == expected_registry
        {
            return Err(invalid("invalid SQLite recovery switch input"));
        }
        self.lock.verify()?;
        let storage = &self.storage;
        let profiles = storage.profile_registry_directory()?;
        if storage.load_sqlite_recovery_selection()?.is_some()
            || storage.load_profile_registry()?.as_deref() != Some(expected_registry)
        {
            return Err(invalid("SQLite recovery switch evidence changed"));
        }
        let aad = storage.selection_aad(&profiles)?;
        let sealed = storage.protect_local_edit_record(&aad, selection)?;
        if sealed.is_empty() || sealed.len() > ACTIVATION_SEAL_MAX {
            return Err(invalid("invalid SQLite recovery selection envelope"));
        }
        write_switch_file(&profiles, ACTIVATION_STAGE, &sealed)?;
        move_through(
            &profiles.path().join(ACTIVATION_STAGE),
            &profiles.path().join(ACTIVATION_FILE),
            false,
        )?;
        if storage.load_sqlite_recovery_selection()?.as_deref() != Some(selection)
            || storage.load_profile_registry()?.as_deref() != Some(expected_registry)
        {
            return Err(invalid("SQLite recovery selection readback failed"));
        }
        write_switch_file(&profiles, REGISTRY_SWITCH_STAGE, next_registry)?;
        self.lock.verify()?;
        profiles.verify_path()?;
        move_through(
            &profiles.path().join(REGISTRY_SWITCH_STAGE),
            &profiles.path().join("registry.json"),
            true,
        )?;
        self.lock.verify()?;
        if storage.load_profile_registry()?.as_deref() != Some(next_registry)
            || storage.load_sqlite_recovery_selection()?.as_deref() != Some(selection)
        {
            return Err(invalid("SQLite recovery registry readback failed"));
        }
        Ok(())
    }
}

fn write_switch_file(directory: &PrivateDirectory, name: &str, value: &[u8]) -> io::Result<()> {
    directory.verify_path()?;
    let (mut file, _) = directory.create_new_file(OsStr::new(name))?;
    file.write_all(value)?;
    file.sync_all()?;
    directory.verify_path()
}

fn read_selection_file(
    directory: &Arc<PrivateDirectory>,
    name: &str,
) -> io::Result<Option<Vec<u8>>> {
    let mut file = match directory.open_owned_immutable_file(OsStr::new(name)) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    // Even an empty or invalid scratch file is switch evidence.
    if name != ACTIVATION_FILE {
        file.verify()?;
        return Ok(Some(Vec::new()));
    }
    let size = file.metadata()?.len();
    if size == 0 || size > ACTIVATION_SEAL_MAX as u64 {
        return Err(invalid("invalid SQLite recovery selection file size"));
    }
    let mut sealed = Vec::new();
    file.by_ref()
        .take(ACTIVATION_SEAL_MAX as u64 + 1)
        .read_to_end(&mut sealed)?;
    file.verify()?;
    if sealed.len() as u64 != size {
        return Err(invalid("SQLite recovery selection file changed"));
    }
    Ok(Some(sealed))
}

impl SqliteRecoveryCheckpoint {
    /// Existing-only read from the fresh, authenticated physical singleton.
    pub fn load_existing(&self, context: &[u8; 32]) -> io::Result<Head> {
        let mut owner = self.lock_owner(context)?;
        if owner.bootstrap {
            return Err(invalid("SQLite checkpoint has not been published"));
        }
        let (head, _) = self
            .read_head(HEAD_FILE)?
            .ok_or_else(|| invalid("SQLite checkpoint head is absent"))?;
        self.verify(&mut owner)?;
        Ok(head)
    }

    /// With both backend selectors absent, distinguish an inert precheck
    /// from an advanced or uncertain witness. This reads the protected native
    /// files and leaves any staged publication untouched.
    pub fn require_preactivation_head(
        &self,
        context: &[u8; 32],
        last_preactivation_generation: u64,
    ) -> io::Result<()> {
        let mut owner = self.lock_owner(context)?;
        if owner.bootstrap {
            return Err(invalid("SQLite checkpoint has not been published"));
        }
        let (head, _) = self
            .read_head(HEAD_FILE)?
            .ok_or_else(|| invalid("SQLite checkpoint head is absent"))?;
        if generation(&head) > last_preactivation_generation {
            return Err(invalid(
                "SQLite recovery advanced without its backend selection",
            ));
        }
        let mut successor_seen = false;
        for stage in STAGE_FILES {
            let Some((staged, _)) = self.read_head(stage)? else {
                continue;
            };
            if staged == head {
                continue;
            }
            if successor_seen
                || generation(&staged) > last_preactivation_generation
                || !valid_successor(Some(&head), &staged)
            {
                return Err(invalid(
                    "SQLite checkpoint stage is inconsistent with precheck",
                ));
            }
            successor_seen = true;
        }
        self.verify(&mut owner)
    }

    /// Publish an exact generation successor and authenticate its physical readback.
    /// Any uncertain write fences this owner. A future open starts from disk.
    pub fn compare_exchange_and_readback(
        &self,
        context: &[u8; 32],
        expected: Option<&Head>,
        next: &Head,
    ) -> io::Result<Head> {
        let mut owner = self.lock_owner(context)?;
        if owner.bootstrap != expected.is_none() || !valid_successor(expected, next) {
            return Err(invalid("invalid SQLite checkpoint transition"));
        }
        let current = self.read_head(HEAD_FILE)?;
        if current.as_ref().map(|(head, _)| head) != expected {
            return Err(invalid("SQLite checkpoint head changed"));
        }

        owner.held = true;
        match self.stage_slot(expected, next)? {
            StageSlot::Reusable(stage, id) => {
                // A crash left this exact successor staged: publish it as before.
                self.reuse_stage(stage, id)?;
                self.verify(&mut owner)?;
                if self.read_head(HEAD_FILE)? != current
                    || self.read_head(stage)? != Some((*next, id))
                {
                    return Err(invalid("SQLite checkpoint changed before publication"));
                }
                move_through(
                    &self.directory.path().join(stage),
                    &self.directory.path().join(HEAD_FILE),
                    expected.is_some(),
                )?;
                self.verify(&mut owner)?;
                if self.read_head(HEAD_FILE)? != Some((*next, id)) {
                    return Err(invalid("SQLite checkpoint publication is uncertain"));
                }
            }
            StageSlot::Vacant(stage) => {
                // One handle that admits no other writer holds the stage from
                // creation through its rename. Its bytes are authenticated as
                // read back through that handle, and the published name is
                // confirmed by identity, so the new file is never reopened for
                // data and a real-time scan of it cannot delay publication.
                let envelope = self.seal_envelope(next)?;
                self.directory.publish_new_file(
                    OsStr::new(stage),
                    OsStr::new(HEAD_FILE),
                    expected.is_some(),
                    &envelope,
                    |bytes, _| {
                        if self.open_envelope(bytes)? != *next {
                            return Err(invalid("SQLite checkpoint stage readback differs"));
                        }
                        self.verify(&mut owner)?;
                        if self.read_head(HEAD_FILE)? != current {
                            return Err(invalid("SQLite checkpoint changed before publication"));
                        }
                        Ok(())
                    },
                )?;
                self.verify(&mut owner)?;
            }
        }
        owner.bootstrap = false;
        owner.held = false;
        Ok(*next)
    }

    fn lock_owner(&self, context: &[u8; 32]) -> io::Result<std::sync::MutexGuard<'_, Owner>> {
        if context != &self.context {
            return Err(invalid("SQLite checkpoint context changed"));
        }
        let mut owner = self
            .owner
            .lock()
            .map_err(|_| invalid("SQLite checkpoint owner is poisoned"))?;
        if owner.held {
            return Err(invalid("SQLite checkpoint publication is uncertain"));
        }
        self.verify(&mut owner)?;
        Ok(owner)
    }

    fn verify(&self, owner: &mut Owner) -> io::Result<()> {
        self.original.verify_path()?;
        self.directory.verify_path()?;
        owner.lease.verify()
    }

    fn stage_slot(&self, current: Option<&Head>, next: &Head) -> io::Result<StageSlot> {
        let mut vacant = None;
        let mut reusable = None;
        for name in STAGE_FILES {
            match self.read_head(name) {
                Ok(None) => {
                    vacant.get_or_insert(name);
                }
                Ok(Some((head, id))) if current.is_some() && head == *next => {
                    if reusable.replace((name, id)).is_some() {
                        return Err(invalid("duplicate SQLite checkpoint stage"));
                    }
                }
                Ok(Some((head, id))) if current == Some(&head) => {
                    self.directory
                        .open_delete_candidate(OsStr::new(name), id)?
                        .delete()?;
                    vacant.get_or_insert(name);
                }
                // Keep any partial scratch when the current head is authenticated.
                // A valid but unexpected scratch may represent contradictory history.
                Err(error) if current.is_some() && error.kind() == io::ErrorKind::InvalidData => (),
                Err(error) => return Err(error),
                Ok(Some(_)) => return Err(invalid("unexpected SQLite checkpoint stage")),
            }
        }
        if let Some((name, id)) = reusable {
            return Ok(StageSlot::Reusable(name, id));
        }
        vacant
            .map(StageSlot::Vacant)
            .ok_or_else(|| invalid("SQLite checkpoint staging slots are occupied"))
    }

    fn reuse_stage(&self, name: &str, id: PinnedFileIdentity) -> io::Result<()> {
        let pin = self
            .directory
            .open_pinned_file(OsStr::new(name), PinnedPrivateFileAccess::ReadWrite)?;
        if pin.identity() != id {
            return Err(invalid("SQLite checkpoint stage changed"));
        }
        File::from(pin.borrowed_handle()?.try_clone_to_owned()?).sync_all()
    }

    fn seal_envelope(&self, next: &Head) -> io::Result<[u8; ENVELOPE_BYTES]> {
        let sealed = protect_bounded(next, &self.entropy, CIPHERTEXT_MAX)?;
        let mut envelope = [0; ENVELOPE_BYTES];
        envelope[..2].copy_from_slice(&(sealed.len() as u16).to_le_bytes());
        envelope[2..2 + sealed.len()].copy_from_slice(&sealed);
        Ok(envelope)
    }

    fn open_envelope(&self, envelope: &[u8]) -> io::Result<Head> {
        if envelope.len() != ENVELOPE_BYTES {
            return Err(invalid("invalid SQLite checkpoint envelope size"));
        }
        let len = usize::from(u16::from_le_bytes([envelope[0], envelope[1]]));
        if len == 0 || len > CIPHERTEXT_MAX || envelope[2 + len..].iter().any(|&byte| byte != 0) {
            return Err(invalid("invalid SQLite checkpoint envelope"));
        }
        let plain = unprotect_bounded(&envelope[2..2 + len], &self.entropy, CIPHERTEXT_MAX, 64)
            .map_err(|_| invalid("SQLite checkpoint authentication failed"))?;
        let head: Head = plain
            .as_slice()
            .try_into()
            .map_err(|_| invalid("invalid SQLite checkpoint head size"))?;
        if !valid_head(&head) {
            return Err(invalid("invalid SQLite checkpoint head"));
        }
        Ok(head)
    }

    fn read_head(&self, name: &str) -> io::Result<Option<(Head, PinnedFileIdentity)>> {
        let mut file = match self.directory.open_owned_immutable_file(OsStr::new(name)) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error),
        };
        if file.metadata()?.len() != ENVELOPE_BYTES as u64 {
            return Err(invalid("invalid SQLite checkpoint envelope size"));
        }
        let mut envelope = [0; ENVELOPE_BYTES];
        file.read_exact(&mut envelope)?;
        file.verify()?;
        Ok(Some((self.open_envelope(&envelope)?, file.identity())))
    }
}

fn all_absent(directory: &Arc<PrivateDirectory>) -> io::Result<bool> {
    for name in [LOCK_FILE, HEAD_FILE].into_iter().chain(STAGE_FILES) {
        match directory.open_owned_immutable_file(OsStr::new(name)) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => (),
            Err(error) => return Err(error),
            Ok(_) => return Ok(false),
        }
    }
    Ok(true)
}

fn generation(head: &Head) -> u64 {
    u64::from_le_bytes(
        head[24..32]
            .try_into()
            .expect("fixed checkpoint generation"),
    )
}

fn valid_head(head: &Head) -> bool {
    &head[..8] == HEAD_MAGIC
        && head[8..24] != [0; 16]
        && generation(head) != 0
        && head[32..] != [0; 32]
}

fn valid_successor(current: Option<&Head>, next: &Head) -> bool {
    valid_head(next)
        && current.map_or_else(
            || generation(next) == 1,
            |head| {
                valid_head(head)
                    && head[8..24] == next[8..24]
                    && generation(head).checked_add(1) == Some(generation(next))
                    && head[32..] != next[32..]
            },
        )
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    fn head(store: &[u8; 16], generation: u64) -> Head {
        let mut head = [0; 64];
        head[..8].copy_from_slice(HEAD_MAGIC);
        head[8..24].copy_from_slice(store);
        head[24..32].copy_from_slice(&generation.to_le_bytes());
        head[32..40].copy_from_slice(&generation.to_le_bytes());
        head[40] = 1;
        head
    }

    /// A unique synthetic folder under the system temp directory, kept on
    /// success and failure like this crate's other native fixtures.
    fn fixture() -> (std::path::PathBuf, DpapiSessionStore, PinnedFileIdentity) {
        let temp = std::env::temp_dir().join(format!(
            "raiun-checkpoint-test-{}-{}",
            std::process::id(),
            super::super::TEMP_SEQUENCE.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        std::fs::create_dir(&temp).unwrap();
        let root = temp.join("state");
        let store = DpapiSessionStore {
            root: root.clone(),
            base_directory: None,
            profile_directory: None,
        };
        store.ensure_private_root().unwrap();
        let pinned = PinnedDirectory::open(&root).unwrap();
        drop(PrivateDirectory::create_or_open_under(&pinned, OsStr::new("profiles")).unwrap());
        (temp, store, pinned.identity())
    }

    #[test]
    fn successors_publish_without_reopening_and_a_crash_left_stage_is_reused() {
        let (_temp, store, original) = fixture();
        let context = [7; 32];
        let id = [3; 16];
        let checkpoint = store
            .begin_sqlite_recovery_checkpoint(original, context)
            .unwrap();
        let mut current = head(&id, 1);
        checkpoint
            .compare_exchange_and_readback(&context, None, &current)
            .unwrap();
        let rounds = 40u64;
        let mut spent = std::time::Duration::ZERO;
        for generation in 2..2 + rounds {
            let next = head(&id, generation);
            // Commits are tens of milliseconds apart in the broker.
            std::thread::sleep(std::time::Duration::from_millis(30));
            let started = Instant::now();
            assert_eq!(
                checkpoint
                    .compare_exchange_and_readback(&context, Some(&current), &next)
                    .unwrap(),
                next
            );
            spent += started.elapsed();
            current = next;
        }
        println!(
            "checkpoint publication per call: {} us",
            spent.as_micros() / u128::from(rounds)
        );
        // A non-successor and a stale expectation are refused without effect.
        assert!(
            checkpoint
                .compare_exchange_and_readback(&context, Some(&current), &head(&id, 99))
                .is_err()
        );
        assert_eq!(checkpoint.load_existing(&context).unwrap(), current);
        // Simulate a crash after staging the next successor: it is reused.
        let next = head(&id, 2 + rounds);
        let envelope = checkpoint.seal_envelope(&next).unwrap();
        let (mut file, staged) = checkpoint
            .directory
            .create_new_file(OsStr::new(STAGE_FILES[0]))
            .unwrap();
        file.write_all(&envelope).unwrap();
        drop(file);
        checkpoint
            .compare_exchange_and_readback(&context, Some(&current), &next)
            .unwrap();
        assert_eq!(
            checkpoint.read_head(HEAD_FILE).unwrap(),
            Some((next, staged))
        );
        assert!(checkpoint.read_head(STAGE_FILES[0]).unwrap().is_none());
        drop(checkpoint);
        let reopened = store
            .open_sqlite_recovery_checkpoint(original, context)
            .unwrap();
        assert_eq!(reopened.load_existing(&context).unwrap(), next);
    }

    #[test]
    fn a_failed_pre_rename_check_leaves_the_published_head_unchanged() {
        let (_temp, store, original) = fixture();
        let context = [9; 32];
        let id = [5; 16];
        let checkpoint = store
            .begin_sqlite_recovery_checkpoint(original, context)
            .unwrap();
        let first = head(&id, 1);
        checkpoint
            .compare_exchange_and_readback(&context, None, &first)
            .unwrap();
        let before = checkpoint.read_head(HEAD_FILE).unwrap();
        let directory = Arc::clone(&checkpoint.directory);
        let refused = directory.publish_new_file(
            OsStr::new(STAGE_FILES[1]),
            OsStr::new(HEAD_FILE),
            true,
            &checkpoint.seal_envelope(&head(&id, 2)).unwrap(),
            |_, _| Err(invalid("refused by the caller")),
        );
        assert!(refused.is_err());
        assert_eq!(checkpoint.read_head(HEAD_FILE).unwrap(), before);
        // Without replace an existing destination is never overwritten.
        let (mut file, _) = directory.create_new_file(OsStr::new("taken.bin")).unwrap();
        file.write_all(b"existing").unwrap();
        drop(file);
        assert!(
            directory
                .publish_new_file(
                    OsStr::new("other.tmp"),
                    OsStr::new("taken.bin"),
                    false,
                    b"replacement",
                    |bytes, _| {
                        assert_eq!(bytes, b"replacement");
                        Ok(())
                    },
                )
                .is_err()
        );
        let mut kept = Vec::new();
        directory
            .open_owned_immutable_file(OsStr::new("taken.bin"))
            .unwrap()
            .read_to_end(&mut kept)
            .unwrap();
        assert_eq!(kept, b"existing");
        let id = directory
            .publish_new_file(
                OsStr::new("third.tmp"),
                OsStr::new("taken.bin"),
                true,
                b"replacement",
                |_, _| Ok(()),
            )
            .unwrap();
        let mut replaced = directory
            .open_owned_immutable_file(OsStr::new("taken.bin"))
            .unwrap();
        assert_eq!(replaced.identity(), id);
        let mut bytes = Vec::new();
        replaced.read_to_end(&mut bytes).unwrap();
        assert_eq!(bytes, b"replacement");
    }
}
