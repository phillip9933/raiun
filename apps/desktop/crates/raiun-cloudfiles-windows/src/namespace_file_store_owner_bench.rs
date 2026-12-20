//! Explicit local measurement of the serialized owner storage sequence for one
//! ordinary create. Synthetic temporary state only: no account, sync root,
//! installed store or network. It supplies no native or remote authority.
use super::super::sqlite_recovery_directory;
use super::super::sqlite_recovery_namespace::{
    RecoveryNamespace, SQLITE_RECOVERY_HEAD_BYTES, SqliteRecoveryWitness,
};
use super::*;
use crate::namespace_intent::{
    CapturedAuthorization, LocalNamespaceEntry, NamespaceDestinationReport, NamespaceFileContent,
    NamespaceObjectKind, NamespaceParent, StorageClassification,
};
use crate::recovery_state::RecoveryStateRoot;
use crate::{
    ConfiguredRootIdentity, DpapiEditRecordProtector, EditRecordProtector, JournalError,
    LocalFileIdentity, RemoteEditBaseline,
};
use raiun_control_windows::{PinnedDirectory, PrivateDirectory};
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

type Head = [u8; SQLITE_RECOVERY_HEAD_BYTES];
#[derive(Default)]
struct Witness(Mutex<Option<Head>>, AtomicU64);
impl SqliteRecoveryWitness for Witness {
    fn load_existing(&self, _: &[u8; 32]) -> Result<Head, StoreError> {
        self.0.lock().unwrap().ok_or(StoreError::IncompleteEvidence)
    }
    fn compare_exchange_and_readback(
        &self,
        _: &[u8; 32],
        expected: Option<&Head>,
        next: &Head,
    ) -> Result<Head, StoreError> {
        let mut slot = self.0.lock().unwrap();
        if slot.as_ref() != expected {
            return Err(StoreError::IncompleteEvidence);
        }
        *slot = Some(*next);
        self.1.fetch_add(1, Ordering::Relaxed);
        Ok(*next)
    }
}

struct Counting {
    inner: DpapiEditRecordProtector,
    opens: AtomicU64,
    open_us: AtomicU64,
    seals: AtomicU64,
    seal_us: AtomicU64,
}
impl EditRecordProtector for Counting {
    fn seal(&self, aad: &[u8], plain: &[u8]) -> Result<Vec<u8>, JournalError> {
        let start = Instant::now();
        let result = self.inner.seal(aad, plain);
        self.seals.fetch_add(1, Ordering::Relaxed);
        self.seal_us
            .fetch_add(start.elapsed().as_micros() as u64, Ordering::Relaxed);
        result
    }
    fn open(&self, aad: &[u8], sealed: &[u8]) -> Result<Vec<u8>, JournalError> {
        let start = Instant::now();
        let result = self.inner.open(aad, sealed);
        self.opens.fetch_add(1, Ordering::Relaxed);
        self.open_us
            .fetch_add(start.elapsed().as_micros() as u64, Ordering::Relaxed);
        result
    }
}

#[derive(Default)]
struct Cost {
    us: u64,
    opens: u64,
    open_us: u64,
    seals: u64,
    seal_us: u64,
    commits: u64,
}
fn commits() -> u64 {
    let mut notes = Vec::new();
    crate::recovery_checkpoint_timing::append_recovery_checkpoint_timing(&mut notes);
    notes
        .iter()
        .find_map(|note| note.strip_prefix("recovery_cost phase=sqlite_commit calls="))
        .and_then(|rest| rest.split(' ').next())
        .and_then(|calls| calls.parse().ok())
        .unwrap()
}
struct Meter<'a> {
    protector: &'a Counting,
    rows: BTreeMap<&'static str, Cost>,
}
impl Meter<'_> {
    fn run<T>(&mut self, label: &'static str, work: impl FnOnce() -> T) -> T {
        let load = |p: &Counting| {
            [&p.opens, &p.open_us, &p.seals, &p.seal_us].map(|v| v.load(Ordering::Relaxed))
        };
        let before = load(self.protector);
        let commits_before = commits();
        let start = Instant::now();
        // Each measured phase is one owner step in the broker.
        let value = {
            let _step = crate::OwnerStepScope::enter();
            work()
        };
        let us = start.elapsed().as_micros() as u64;
        let after = load(self.protector);
        let row = self.rows.entry(label).or_default();
        row.us += us;
        row.opens += after[0] - before[0];
        row.open_us += after[1] - before[1];
        row.seals += after[2] - before[2];
        row.seal_us += after[3] - before[3];
        row.commits += commits() - commits_before;
        value
    }
    fn report(&mut self, from: usize, to: usize) {
        let count = (to - from) as u64;
        println!("files {from}..{to}, per file:");
        let (mut total, mut commits) = (0, 0);
        for (label, c) in std::mem::take(&mut self.rows) {
            total += c.us;
            commits += c.commits;
            println!(
                "  {label:<22} {:>8.1} ms  open {:>5} ({:>7.1} ms)  seal {:>3} ({:>6.1} ms)  commits {:>4.1}",
                c.us as f64 / count as f64 / 1000.0,
                c.opens / count,
                c.open_us as f64 / count as f64 / 1000.0,
                c.seals / count,
                c.seal_us as f64 / count as f64 / 1000.0,
                c.commits as f64 / count as f64,
            );
        }
        println!(
            "  total                  {:>8.1} ms  commits {:>4.1}",
            total as f64 / count as f64 / 1000.0,
            commits as f64 / count as f64
        );
    }
}

/// Synthetic temporary SQLite store, shared with the grouped-commit tests.
pub(super) struct Fixture {
    counting: Arc<Counting>,
    state: Arc<RecoveryStateRoot>,
    namespace: Arc<RecoveryNamespace>,
    provider: crate::ProviderScope,
    physical: ConfiguredRootIdentity,
    pub(super) root: Arc<dyn Directory>,
    pub(super) base: Arc<SnapshotStore>,
    pub(super) store: Arc<FileCreateStore>,
    pub(super) scope: EditJournalScope,
    policy: StorePolicy,
    witness: Arc<Witness>,
    _temp: tempfile::TempDir,
}
impl Fixture {
    pub(super) fn new(policy: StorePolicy) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let parent = PinnedDirectory::open(temp.path()).unwrap();
        let state_dir =
            Arc::new(PrivateDirectory::create_or_open_under(&parent, OsStr::new("state")).unwrap());
        let state = RecoveryStateRoot::modern(Arc::clone(&state_dir));
        let counting = Arc::new(Counting {
            inner: DpapiEditRecordProtector::from_existing_private_directory(Arc::clone(
                &state_dir,
            ))
            .unwrap(),
            opens: AtomicU64::new(0),
            open_us: AtomicU64::new(0),
            seals: AtomicU64::new(0),
            seal_us: AtomicU64::new(0),
        });
        let protector: Arc<dyn EditRecordProtector> = counting.clone();
        // The active route shares the preserved loose root's native quota lock.
        let loose = windows::root(Arc::clone(&state), V2_STORE_ROOT, true).unwrap();
        loose.create(V2_QUOTA_LOCK).unwrap().0.sync().unwrap();
        drop(loose);
        let name = OsStr::new("sqlite");
        let directory = PrivateDirectory::create_or_open_under(&parent, name).unwrap();
        let same = Arc::new(PrivateDirectory::open_under(&parent, name).unwrap());
        let witness = Arc::new(Witness::default());
        let namespace = RecoveryNamespace::open_new(
            directory,
            same,
            policy,
            Arc::clone(&protector),
            [7; 32],
            witness.clone(),
        )
        .unwrap();
        namespace
            .require_external_admission(state.identity())
            .unwrap();
        let physical = ConfiguredRootIdentity {
            volume_serial: 1,
            file_index: 77,
        };
        let origin = "https://cloud.example.test";
        let client = raiun_opencloud::OpenCloudClient::new(origin, "fixture".into()).unwrap();
        let provider =
            crate::ProviderScope::new(&client, "profile".into(), "account".into(), origin.into())
                .unwrap();
        let scope = EditJournalScope {
            profile_id: "profile".into(),
            server_origin: origin.into(),
            account_subject: "account".into(),
            space_id: "space".into(),
            root_resource_id: "root".into(),
            root_volume_serial: physical.volume_serial,
            root_file_index: physical.file_index,
        };
        let root =
            sqlite_recovery_directory::active_root(Arc::clone(&namespace), Arc::clone(&state))
                .unwrap();
        let base =
            SnapshotStore::from_directory(Arc::clone(&root), scope.clone(), protector, policy)
                .unwrap();
        let store = FileCreateStore::new(Arc::clone(&base)).unwrap();
        Self {
            counting,
            state,
            namespace,
            provider,
            physical,
            root,
            base,
            store,
            scope,
            policy,
            witness,
            _temp: temp,
        }
    }

    /// Close the store and open it again from disk with the same witness,
    /// as a restart does; the namespace starts with no cached history.
    pub(super) fn reopened(self) -> Self {
        let Self {
            counting,
            state,
            namespace,
            provider,
            physical,
            root,
            base,
            store,
            scope,
            policy,
            witness,
            _temp,
        } = self;
        drop((store, base, root));
        namespace.shutdown();
        drop(namespace);
        let parent = PinnedDirectory::open(_temp.path()).unwrap();
        let name = OsStr::new("sqlite");
        let directory = PrivateDirectory::open_under(&parent, name).unwrap();
        let same = Arc::new(PrivateDirectory::open_under(&parent, name).unwrap());
        let protector: Arc<dyn EditRecordProtector> = counting.clone();
        let namespace = RecoveryNamespace::open_existing(
            directory,
            same,
            policy,
            Arc::clone(&protector),
            [7; 32],
            witness.clone(),
        )
        .unwrap();
        namespace
            .require_external_admission(state.identity())
            .unwrap();
        let root =
            sqlite_recovery_directory::active_root(Arc::clone(&namespace), Arc::clone(&state))
                .unwrap();
        let base =
            SnapshotStore::from_directory(Arc::clone(&root), scope.clone(), protector, policy)
                .unwrap();
        let store = FileCreateStore::new(Arc::clone(&base)).unwrap();
        Self {
            counting,
            state,
            namespace,
            provider,
            physical,
            root,
            base,
            store,
            scope,
            policy,
            witness,
            _temp,
        }
    }

    /// Retire up to `max` finished uploads under the global quota.
    pub(super) fn retire(&self, max: usize) -> Result<usize, StoreError> {
        let mut lock = self.root.open_quota_lock()?;
        lock.lock_exclusive()?;
        self.namespace
            .retire_terminal_receipts(self.state.identity(), max)
    }

    pub(super) fn state_identity(&self) -> raiun_control_windows::PinnedFileIdentity {
        self.state.identity()
    }

    /// Anti-rollback checkpoint advances of this store: one per commit.
    pub(super) fn checkpoints(&self) -> u64 {
        self.witness.1.load(Ordering::Relaxed)
    }

    /// Raw recovery rows (finished rows included).
    pub(super) fn raw_entries(&self) -> usize {
        self.namespace.raw_usage_for_test().1
    }

    /// One fresh-create upload through RemoteVerified: the join lease, its
    /// original snapshot key and its destination.
    pub(super) fn upload_to_verified(
        &self,
        n: u64,
        length: usize,
    ) -> (FileCreateLease, StreamedRecordKey, LocalNamespaceEntry) {
        let content: Vec<u8> = (0..length)
            .map(|i| (i.wrapping_mul(37) ^ n as usize) as u8)
            .collect();
        let digest = hex(&Sha256::digest(&content));
        let reservation = self.reserve(n, length);
        let stage = reservation
            .capture(&mut content.as_slice(), &mut || false)
            .unwrap();
        let committed = stage.verify_and_commit(&mut || false).unwrap();
        let destination = self.destination(n);
        let file_content = NamespaceFileContent {
            byte_len: length as u64,
            sha256: digest,
        };
        let published = self.publish(n, committed);
        let mut lease = self.store.acquire_dispatch_fresh(&published).unwrap();
        let key = self
            .base
            .record_key(published.record().snapshot_id())
            .unwrap();
        lease.mark_submitted().unwrap();
        lease
            .append(NamespaceEventKind::RemoteVerified {
                report: NamespaceDestinationReport {
                    destination: destination.clone(),
                    content: Some(file_content),
                    remote: RemoteEditBaseline {
                        resource_id: format!("created-{n}"),
                        etag: "\"created-v1\"".into(),
                        byte_len: length as u64,
                    },
                },
            })
            .unwrap();
        (lease, key, destination)
    }

    /// The separate acknowledgement and LocalCompleted writes for a join
    /// already RemoteVerified, from a new lease on the same record.
    pub(super) fn complete_upload_after_verified(
        &self,
        n: u64,
        key: StreamedRecordKey,
        join: FileCreateKey,
    ) {
        let mut lease = self.store.acquire_dispatch(&join).unwrap();
        let mut snapshot = self.base.acquire_dispatch(&key).unwrap();
        snapshot.acknowledge_unsent().unwrap();
        drop(snapshot);
        let revision = lease
            .directory
            .file_join_revision(&FileJoinReadSet {
                scope_key: &self.base.key,
                join_id: &lease.loaded.record.key.id,
                original_id: lease.loaded.record.snapshot_id(),
                successor_id: None,
            })
            .unwrap()
            .unwrap();
        let original = lease
            .reservation_to_settle(&key, &mut Budget::new(self.base.policy))
            .unwrap();
        lease
            .append_authorized_with_settlement(
                NamespaceEventKind::LocalCompleted {
                    destination: self.destination(n),
                },
                Some(FileJoinSettlement {
                    revision,
                    original,
                    successor: None,
                    acknowledgement: Vec::new(),
                }),
            )
            .unwrap();
    }

    /// One fresh-create upload through every original step to its terminal
    /// local completion (the same sequence the owner benchmark measures).
    pub(super) fn complete_upload(&self, n: u64, length: usize) {
        let (mut lease, key, destination) = self.upload_to_verified(n, length);
        let mut snapshot = self.base.acquire_dispatch(&key).unwrap();
        snapshot.acknowledge_unsent().unwrap();
        drop(snapshot);
        let revision = lease
            .directory
            .file_join_revision(&FileJoinReadSet {
                scope_key: &self.base.key,
                join_id: &lease.loaded.record.key.id,
                original_id: lease.loaded.record.snapshot_id(),
                successor_id: None,
            })
            .unwrap()
            .unwrap();
        let original = lease
            .reservation_to_settle(&key, &mut Budget::new(self.base.policy))
            .unwrap();
        lease
            .append_authorized_with_settlement(
                NamespaceEventKind::LocalCompleted { destination },
                Some(FileJoinSettlement {
                    revision,
                    original,
                    successor: None,
                    acknowledgement: Vec::new(),
                }),
            )
            .unwrap();
    }

    /// DPAPI opens and their accumulated microseconds so far.
    pub(super) fn opens(&self) -> (u64, u64) {
        (
            self.counting.opens.load(Ordering::Relaxed),
            self.counting.open_us.load(Ordering::Relaxed),
        )
    }

    pub(super) fn directory_store(
        &self,
    ) -> Arc<super::super::namespace_store::DirectoryIntentStore> {
        let protector: Arc<dyn EditRecordProtector> = self.counting.clone();
        super::super::namespace_store::DirectoryIntentStore::admitted_over_for_test(
            Arc::clone(&self.base),
            Arc::clone(&self.state),
            protector,
            self.policy,
        )
        .unwrap()
    }

    /// A new folder `n` under the fixture's parent; `parent` overrides the
    /// parent's native identity.
    pub(super) fn directory_intent(&self, n: u64, name: &str, parent: u64) -> NamespaceIntent {
        let mut destination = self.destination(n);
        destination.parent.local_file.file_index = parent;
        destination.name = name.into();
        destination.local_file.file_index = 5000 + n;
        destination.object_kind = NamespaceObjectKind::Directory;
        NamespaceIntent {
            schema_version: 1,
            record_id: "0".repeat(32),
            record_generation: 9 + n,
            operation: NamespaceOperation::CreateDirectory { destination },
        }
    }

    pub(super) fn namespace(&self) -> &Arc<RecoveryNamespace> {
        &self.namespace
    }

    /// The complete authenticated history decode used by recovery health.
    pub(super) fn health(&self) {
        let mut lock = self.root.open_quota_lock_for_inspection().unwrap();
        lock.lock_exclusive().unwrap();
        self.namespace
            .with_history(
                &self.state,
                &self.provider,
                self.physical,
                Some(&self.scope),
                |_| Ok(()),
            )
            .unwrap();
    }

    pub(super) fn reserve(&self, n: u64, length: usize) -> CaptureReservation {
        self.base
            .try_begin_capture(SnapshotBinding {
                record_id: String::new(),
                scope: self.scope.clone(),
                generation: 9 + n,
                local_file: LocalFileIdentity {
                    volume_serial: 1,
                    file_index: 1000 + n,
                },
                relative_path: format!("folder/file-{n:04}.bin"),
                remote: None,
                content_len: length as u64,
            })
            .unwrap()
    }

    pub(super) fn publish(&self, n: u64, committed: CommittedSnapshot) -> PublishedFileJoin {
        let leaf = format!("file-{n:04}.bin");
        let content = NamespaceFileContent {
            byte_len: committed.manifest().binding().content_len,
            sha256: hex(committed.manifest().content_sha256()),
        };
        self.store
            .publish_fresh(
                NamespaceIntent {
                    schema_version: 1,
                    record_id: "0".repeat(32),
                    record_generation: 9 + n,
                    operation: NamespaceOperation::CreateFile {
                        destination: self.destination(n),
                        content,
                    },
                },
                committed,
                CapturedCreatePath::new(
                    vec!["Personal".into(), "folder".into(), leaf.clone()],
                    format!("folder/{leaf}"),
                )
                .unwrap(),
                &mut || false,
            )
            .unwrap()
    }

    fn destination(&self, n: u64) -> LocalNamespaceEntry {
        LocalNamespaceEntry {
            parent: NamespaceParent {
                scope: self.scope.clone(),
                authorization: CapturedAuthorization {
                    agent_generation: 9,
                    token_generation: 4,
                },
                classification: StorageClassification::Ordinary,
                local_file: LocalFileIdentity {
                    volume_serial: 1,
                    file_index: 41,
                },
                local_components: vec!["Personal".into(), "folder".into()],
                remote: RemoteEditBaseline {
                    resource_id: "parent".into(),
                    etag: "\"parent-v1\"".into(),
                    byte_len: 0,
                },
            },
            name: format!("file-{n:04}.bin"),
            local_file: LocalFileIdentity {
                volume_serial: 1,
                file_index: 1000 + n,
            },
            object_kind: NamespaceObjectKind::File,
        }
    }
}

#[test]
#[ignore = "explicit local owner-storage measurement on synthetic temporary state"]
fn measure_serialized_owner_storage_per_create() {
    let files: usize = std::env::var("RAIUN_BENCH_FILES")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(40);
    let length = 1_242_388usize;
    let limits = raiun_core::windows_recovery_policy::WindowsRecoveryPolicy::default();
    let fixture = Fixture::new(StorePolicy {
        max_content_bytes: limits.max_file_bytes,
        max_state_bytes: limits.max_state_bytes,
        max_entries: limits.max_state_entries,
        max_metadata_bytes_per_scan: limits.max_scan_metadata_bytes,
    });
    let Fixture {
        counting,
        state,
        namespace,
        root,
        base,
        store,
        scope,
        policy,
        ..
    } = &fixture;
    let policy = *policy;
    let health = || fixture.health();
    health();
    let mut content = vec![0u8; length];
    let mut meter = Meter {
        protector: counting,
        rows: BTreeMap::new(),
    };
    let mut reported = 0;
    for n in 0..files {
        for (i, byte) in content.iter_mut().enumerate() {
            *byte = (i.wrapping_mul(37) ^ n) as u8;
        }
        let digest = hex(&Sha256::digest(&content));
        meter.run("z external walk x1", || {
            namespace.measure_external_inventory(state).unwrap()
        });
        meter.run("z root verify x1", || root.verify().unwrap());
        let reservation = meter.run("1 reserve", || fixture.reserve(n as u64, length));
        let stage = meter.run("2 body capture", || {
            reservation
                .capture(&mut content.as_slice(), &mut || false)
                .unwrap()
        });
        let committed = meter.run("3 verify and commit", || {
            stage.verify_and_commit(&mut || false).unwrap()
        });
        let destination = fixture.destination(n as u64);
        let file_content = NamespaceFileContent {
            byte_len: length as u64,
            sha256: digest,
        };
        let published = meter.run("4 publish join", || fixture.publish(n as u64, committed));
        let mut lease = meter.run("5 dispatch claim", || {
            store.acquire_dispatch_fresh(&published).unwrap()
        });
        let key = base.record_key(published.record().snapshot_id()).unwrap();
        meter.run("6 submitted", || lease.mark_submitted().unwrap());
        meter.run("7 health refold", &health);
        meter.run("8 remote verified", || {
            lease
                .append(NamespaceEventKind::RemoteVerified {
                    report: NamespaceDestinationReport {
                        destination: destination.clone(),
                        content: Some(file_content.clone()),
                        remote: RemoteEditBaseline {
                            resource_id: format!("created-{n}"),
                            etag: "\"created-v1\"".into(),
                            byte_len: length as u64,
                        },
                    },
                })
                .unwrap()
        });
        meter.run("9 snapshot ack", || {
            let mut snapshot = base.acquire_dispatch(&key).unwrap();
            snapshot.acknowledge_unsent().unwrap();
        });
        meter.run("A local completed", || {
            // Same typed settlement as record_local_completed. Without it the
            // capture obligation stays open and no terminal receipt can form.
            let revision = lease
                .directory
                .file_join_revision(&FileJoinReadSet {
                    scope_key: &base.key,
                    join_id: &lease.loaded.record.key.id,
                    original_id: lease.loaded.record.snapshot_id(),
                    successor_id: None,
                })
                .unwrap()
                .unwrap();
            let original = lease
                .reservation_to_settle(&key, &mut Budget::new(base.policy))
                .unwrap();
            lease
                .append_authorized_with_settlement(
                    NamespaceEventKind::LocalCompleted {
                        destination: destination.clone(),
                    },
                    Some(FileJoinSettlement {
                        revision,
                        original,
                        successor: None,
                        acknowledgement: Vec::new(),
                    }),
                )
                .unwrap()
        });
        drop(lease);
        meter.run("B health refold", &health);
        if (n + 1) % 20 == 0 || n + 1 == files {
            meter.report(reported, n + 1);
            println!("  {}", namespace.diagnostics().join(" "));
            reported = n + 1;
        }
    }
    let mut notes = Vec::new();
    crate::recovery_checkpoint_timing::append_recovery_checkpoint_timing(&mut notes);
    for note in notes.iter().filter(|note| !note.contains(" calls=0 ")) {
        println!("  cost {note}");
    }
}
