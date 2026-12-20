//! Grouped commits of one record: all members or none, and one handoff only.
//! Synthetic temporary state; no account, sync root, installed store or network.
use super::owner_bench::Fixture;
use super::*;

const BLOCK: usize = 1024 * 1024;

fn policy(max_entries: usize) -> StorePolicy {
    StorePolicy {
        max_content_bytes: 8 * BLOCK as u64,
        max_state_bytes: 256 * BLOCK as u64,
        max_entries,
        max_metadata_bytes_per_scan: 16 * BLOCK as u64,
    }
}

fn content(length: usize) -> Vec<u8> {
    (0..length)
        .map(|i| (i.wrapping_mul(37) ^ (i >> 9)) as u8)
        .collect()
}

fn commit(fixture: &Fixture, n: u64, bytes: &[u8]) -> CommittedSnapshot {
    fixture
        .reserve(n, bytes.len())
        .capture(&mut &*bytes, &mut || false)
        .unwrap()
        .verify_and_commit(&mut || false)
        .unwrap()
}

fn snapshot_names(fixture: &Fixture) -> Vec<String> {
    let directory = fixture.root.child(&fixture.base.key, false).unwrap();
    let mut names: Vec<_> = directory
        .entries(1000)
        .unwrap()
        .iter()
        .map(|name| name.split_once('.').unwrap().1.to_owned())
        .collect();
    names.sort_unstable();
    names
}

#[test]
fn a_refused_member_leaves_no_part_of_its_group() {
    let fixture = Fixture::new(policy(2000));
    let published = fixture.publish(0, commit(&fixture, 0, &content(100)));
    let _quota = fixture.base.acquire_lock().unwrap();
    let directory = fixture.store.directory(false).unwrap();
    let before = directory.entries(1000).unwrap();
    let existing = format!("{}.dispatch.lock", published.record().key().id);
    let id = "a".repeat(32);
    let (intent, lock) = (format!("{id}.intent"), format!("{id}.dispatch.lock"));
    // The first member is valid and inserted; the second already exists.
    for members in [
        [
            NewMember::Metadata {
                name: &intent,
                sealed: b"sealed",
            },
            NewMember::Lock { name: &existing },
        ],
        // A repeated name is refused before any transaction starts.
        [
            NewMember::Lock { name: &lock },
            NewMember::Lock { name: &lock },
        ],
    ] {
        assert!(
            directory
                .persist_group_atomic(&MemberGroup {
                    body: None,
                    members: &members,
                })
                .is_err()
        );
        assert_eq!(directory.entries(1000).unwrap(), before);
    }
    // The refusal rolled back cleanly and did not hold the store.
    let created = directory
        .persist_group_atomic(&MemberGroup {
            body: None,
            members: &[NewMember::Lock { name: &lock }],
        })
        .unwrap()
        .unwrap();
    assert!(directory.open(&lock).unwrap().identity() == created[0]);
}

#[test]
fn a_refused_manifest_leaves_the_finished_stage_unpublished() {
    let fixture = Fixture::new(policy(2000));
    let bytes = content(100);
    let staged = fixture
        .reserve(0, bytes.len())
        .capture(&mut &*bytes, &mut || false)
        .unwrap();
    let id = staged.reservation.binding.record_id.clone();
    let (stage, body) = (format!("{id}.body.stage"), format!("{id}.body"));
    let manifest = format!("{id}.manifest");
    let result = staged
        .reservation
        .directory
        .persist_group_atomic(&MemberGroup {
            body: Some((&stage, &body, staged.identity)),
            members: &[NewMember::Metadata {
                name: &manifest,
                sealed: b"not this capture's manifest",
            }],
        });
    assert!(result.is_err());
    assert_eq!(snapshot_names(&fixture), ["body.stage", "reserve"]);
    // The same stage can still be published by its real manifest.
    staged.verify_and_commit(&mut || false).unwrap();
    assert_eq!(
        snapshot_names(&fixture),
        ["body", "dispatch.lock", "manifest", "reserve"]
    );
}

#[test]
fn one_publication_can_be_handed_off_only_once() {
    let fixture = Fixture::new(policy(2000));
    let published = fixture.publish(0, commit(&fixture, 0, &content(100)));
    assert!(published.fresh_lock.is_some());
    // An unsubmitted first handoff still uses up the publication.
    drop(fixture.store.acquire_dispatch_fresh(&published).unwrap());
    assert_eq!(
        fixture.store.acquire_dispatch_fresh(&published).err(),
        Some(StoreError::IncompleteEvidence)
    );

    let second = fixture.publish(1, commit(&fixture, 1, &content(200)));
    let mut lease = fixture.store.acquire_dispatch_fresh(&second).unwrap();
    // The existing lock is exclusive while the first owner holds it.
    assert!(
        fixture
            .store
            .acquire_dispatch(second.record().key())
            .is_err()
    );
    lease.mark_submitted().unwrap();
    assert!(lease.mark_submitted().is_err());
    drop(lease);
    assert!(fixture.store.acquire_dispatch_fresh(&second).is_err());
}

#[test]
fn grouped_handoff_needs_no_quota_but_submission_still_does() {
    let fixture = Fixture::new(policy(2000));
    let published = fixture.publish(0, commit(&fixture, 0, &content(100)));
    let mut lease = std::thread::scope(|scope| {
        let (ready, held) = std::sync::mpsc::channel();
        let (release, done) = std::sync::mpsc::channel();
        let base = fixture.base.clone();
        scope.spawn(move || {
            let _quota = base.acquire_lock().unwrap();
            ready.send(()).unwrap();
            let _ = done.recv();
        });
        held.recv().unwrap();
        let mut lease = fixture.store.acquire_dispatch_fresh(&published).unwrap();
        assert!(matches!(lease.mark_submitted(), Err(StoreError::Busy)));
        release.send(()).unwrap();
        lease
    });
    lease.mark_submitted().unwrap();
    assert!(lease.mark_submitted().is_err());
    drop(lease);
    fixture.health();
}

#[test]
fn a_handoff_refuses_a_lock_that_its_publication_did_not_create() {
    let fixture = Fixture::new(policy(2000));
    let mut first = fixture.publish(0, commit(&fixture, 0, &content(100)));
    let second = fixture.publish(1, commit(&fixture, 1, &content(200)));
    first.fresh_lock = second.fresh_lock;
    assert_eq!(
        fixture.store.acquire_dispatch_fresh(&first).err(),
        Some(StoreError::IncompleteEvidence)
    );
}

#[test]
fn block_boundaries_and_explicit_flushes_keep_exact_content() {
    let fixture = Fixture::new(policy(2000));
    for (n, length) in [
        1,
        64 * 1024,
        BLOCK - 4096,
        BLOCK,
        2 * BLOCK + 77,
        5 * BLOCK,
        8 * BLOCK,
    ]
    .into_iter()
    .enumerate()
    {
        let bytes = content(length);
        let committed = commit(&fixture, n as u64, &bytes);
        let mut read = Vec::new();
        fixture
            .base
            .open_verified(&committed.manifest().binding().record_id, &mut || false)
            .unwrap()
            .into_reader(Arc::new(|| false))
            .unwrap()
            .read_to_end(&mut read)
            .unwrap();
        assert!(read == bytes, "length {length}");
    }

    // Raw stage writes: exact whole blocks, and a flush inside a block.
    let _quota = fixture.base.acquire_lock().unwrap();
    for (index, (parts, flush)) in [
        (vec![BLOCK], false),
        (vec![BLOCK, BLOCK], false),
        (vec![10, 20], true),
        (vec![BLOCK, 10, BLOCK], true),
    ]
    .into_iter()
    .enumerate()
    {
        let bytes = content(parts.iter().sum());
        let name = format!("raw{index}.stage");
        let (mut writer, identity) = fixture.root.create(&name).unwrap();
        let mut rest = bytes.as_slice();
        for part in parts {
            writer.write_all(&rest[..part]).unwrap();
            rest = &rest[part..];
            if flush {
                writer.flush().unwrap();
            }
        }
        writer.sync().unwrap();
        writer.sync().unwrap();
        let mut reader = fixture.root.open(&name).unwrap();
        assert!(reader.identity() == identity);
        let mut read = Vec::new();
        reader.read_to_end(&mut read).unwrap();
        assert!(read == bytes, "raw case {index}");
    }
}

#[test]
fn an_unwritten_stage_leaves_only_its_held_reservation() {
    let fixture = Fixture::new(policy(2000));
    let reservation = fixture.reserve(0, 100);
    assert!(
        reservation
            .capture(&mut content(100).as_slice(), &mut || true)
            .is_err()
    );
    assert_eq!(snapshot_names(&fixture), ["reserve"]);
    let found = fixture
        .base
        .discover_recovery_records_bounded(&mut DiscoveryBudget::new(policy(2000)))
        .unwrap();
    assert!(found.complete.is_empty());
    assert_eq!(found.held.len(), 1);
    // The incomplete record does not stop a later, separate capture.
    commit(&fixture, 1, &content(100));
}

#[test]
fn a_full_store_publishes_the_manifest_without_its_early_lock() {
    let bytes = content(100);
    let used = {
        let fixture = Fixture::new(policy(2000));
        let staged = fixture
            .reserve(0, bytes.len())
            .capture(&mut &*bytes, &mut || false)
            .unwrap();
        let used = fixture.base.inventory().unwrap().entries;
        drop(staged);
        used
    };
    for (limit, early_lock) in [(used, false), (used + 1, true)] {
        let fixture = Fixture::new(policy(limit));
        commit(&fixture, 0, &bytes);
        assert_eq!(
            snapshot_names(&fixture).contains(&"dispatch.lock".to_owned()),
            early_lock,
            "limit {limit}"
        );
    }
}

#[test]
fn an_unsent_acknowledgement_publishes_both_events_once() {
    let fixture = Fixture::new(policy(2000));
    let committed = commit(&fixture, 0, &content(100));
    let key = StreamedRecordKey::from_manifest(committed.manifest()).unwrap();
    let mut lease = fixture.base.acquire_dispatch(&key).unwrap();
    lease.acknowledge_unsent().unwrap();
    let acknowledged = StreamedAttemptState::LocallyAcknowledged {
        attempt_id: 0,
        attempts: 0,
    };
    assert_eq!(lease.current_state().unwrap(), acknowledged);
    assert!(lease.acknowledge_unsent().is_err());
    drop(lease);
    // A new lease reads the same durable state and cannot repeat or send it.
    let mut lease = fixture.base.acquire_dispatch(&key).unwrap();
    assert_eq!(lease.current_state().unwrap(), acknowledged);
    assert!(lease.acknowledge_unsent().is_err());
    assert!(lease.begin_attempt().is_err());
    assert_eq!(
        snapshot_names(&fixture)
            .iter()
            .filter(|name| name.starts_with("event."))
            .count(),
        2
    );
}

#[test]
fn a_started_attempt_cannot_be_acknowledged_as_unsent() {
    let fixture = Fixture::new(policy(2000));
    let committed = commit(&fixture, 0, &content(100));
    let key = StreamedRecordKey::from_manifest(committed.manifest()).unwrap();
    let mut lease = fixture.base.acquire_dispatch(&key).unwrap();
    lease.begin_attempt().unwrap();
    assert!(lease.acknowledge_unsent().is_err());
    drop(lease);
    let mut lease = fixture.base.acquire_dispatch(&key).unwrap();
    assert!(lease.acknowledge_unsent().is_err());
    assert_eq!(
        lease.current_state().unwrap(),
        StreamedAttemptState::Uncertain { attempt_id: 1 }
    );
}

#[test]
fn grouped_records_pass_the_complete_history_decode() {
    let fixture = Fixture::new(policy(2000));
    fixture.health();
    let published = fixture.publish(0, commit(&fixture, 0, &content(100)));
    fixture.health();
    let mut lease = fixture.store.acquire_dispatch_fresh(&published).unwrap();
    lease.mark_submitted().unwrap();
    fixture.health();
}

fn record_names(all: &[String], id: &str) -> Vec<String> {
    let prefix = format!("{id}.");
    let mut names: Vec<_> = all
        .iter()
        .filter(|name| name.starts_with(&prefix))
        .cloned()
        .collect();
    names.sort_unstable();
    names
}

#[test]
fn the_incremental_file_join_lookup_matches_the_complete_listing() {
    use crate::recovery_checkpoint_timing::{OwnerCost, owner_cost_calls};
    let fixture = Fixture::new(policy(2000));
    let incremental_before = owner_cost_calls(OwnerCost::FileJoinIncremental);
    let mut ids = Vec::new();
    for n in 0..6 {
        let published = fixture.publish(n, commit(&fixture, n, &content(100 + n as usize)));
        ids.push(published.record().key().id.clone());
        // Some records gain a dispatch event, so later calls see changed buckets.
        if n % 2 == 0 {
            let mut lease = fixture.store.acquire_dispatch_fresh(&published).unwrap();
            lease.mark_submitted().unwrap();
        }
        let directory = fixture.store.directory(false).unwrap();
        for _ in 0..3 {
            let all = directory.file_join_entries(1000).unwrap();
            for id in &ids {
                let listing = directory
                    .scoped_file_join_entries(id, 1000)
                    .unwrap()
                    .unwrap();
                assert_eq!(listing.names, record_names(&all, id));
                assert!(!listing.names.is_empty());
                assert_eq!(listing.visible_entries, all.len());
            }
        }
    }
    assert!(owner_cost_calls(OwnerCost::FileJoinIncremental) > incremental_before);
    fixture.health();
}

#[test]
fn the_incremental_lookup_refuses_a_selected_row_changed_behind_the_roster() {
    let fixture = Fixture::new(policy(2000));
    let first = fixture.publish(0, commit(&fixture, 0, &content(100)));
    let second = fixture.publish(1, commit(&fixture, 1, &content(101)));
    let id = first.record().key().id.clone();
    let directory = fixture.store.directory(false).unwrap();
    // A complete walk establishes the baseline; the next call is incremental.
    for _ in 0..2 {
        assert!(
            directory
                .scoped_file_join_entries(&id, 1000)
                .unwrap()
                .is_some()
        );
    }
    assert!(fixture.namespace().reseal_record_rows_for_test(&id) > 0);
    assert!(directory.scoped_file_join_entries(&id, 1000).is_err());
    // The failed call left no baseline: the next complete walk also refuses
    // the damaged rows, even when another record is requested.
    let other = second.record().key().id.clone();
    assert!(directory.scoped_file_join_entries(&other, 1000).is_err());
}

#[test]
#[ignore = "explicit local FileJoin lookup measurement on synthetic temporary state"]
fn measure_file_join_lookup_cost() {
    let records: u64 = std::env::var("RAIUN_BENCH_RECORDS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(200);
    let fixture = Fixture::new(policy(20_000));
    let mut ids = Vec::new();
    for n in 0..records {
        let published = fixture.publish(n, commit(&fixture, n, &content(4096)));
        ids.push(published.record().key().id.clone());
    }
    let directory = fixture.store.directory(false).unwrap();
    let measure = |label: &str, id: &str| {
        let (opens, open_us) = fixture.opens();
        let started = std::time::Instant::now();
        directory
            .scoped_file_join_entries(id, 20_000)
            .unwrap()
            .unwrap();
        let (after, after_us) = fixture.opens();
        println!(
            "{label}: {:.2} ms, {} DPAPI opens ({:.2} ms)",
            started.elapsed().as_secs_f64() * 1000.0,
            after - opens,
            (after_us - open_us) as f64 / 1000.0
        );
    };
    measure("first (full walk)", &ids[0]);
    measure("same head (incremental)", &ids[1]);
    for n in 0..3 {
        let published = fixture.publish(
            records + n,
            commit(&fixture, records + n, &content(1024 * 1024)),
        );
        measure("after one 1 MiB publish", &ids[2 + n as usize]);
        let mut lease = fixture.store.acquire_dispatch_fresh(&published).unwrap();
        lease.mark_submitted().unwrap();
        measure("after one submitted event", &ids[3 + n as usize]);
    }
}

#[test]
#[ignore = "explicit local history refold measurement on synthetic temporary state"]
fn measure_history_refold_cost() {
    use crate::recovery_checkpoint_timing::{OwnerCost, owner_cost_calls, owner_cost_us};
    let records: u64 = std::env::var("RAIUN_BENCH_RECORDS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(40);
    let body: usize = std::env::var("RAIUN_BENCH_BODY")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(1024 * 1024);
    let seed_body: usize = std::env::var("RAIUN_BENCH_SEED_BODY")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(4096);
    // Production limits, so a store can grow to live size.
    let limits = raiun_core::windows_recovery_policy::WindowsRecoveryPolicy::default();
    let fixture = Fixture::new(StorePolicy {
        max_content_bytes: limits.max_file_bytes,
        max_state_bytes: limits.max_state_bytes,
        max_entries: limits.max_state_entries,
        max_metadata_bytes_per_scan: limits.max_scan_metadata_bytes,
    });
    for n in 0..records {
        let published = fixture.publish(n, commit(&fixture, n, &content(seed_body)));
        let mut lease = fixture.store.acquire_dispatch_fresh(&published).unwrap();
        lease.mark_submitted().unwrap();
    }
    let (opens, open_us) = fixture.opens();
    let started = std::time::Instant::now();
    fixture.health();
    let (after, after_us) = fixture.opens();
    println!(
        "full decode of {records} records: {:.1} ms, {} DPAPI opens ({:.1} ms)",
        started.elapsed().as_secs_f64() * 1000.0,
        after - opens,
        (after_us - open_us) as f64 / 1000.0,
    );
    let measure = |label: &str| {
        let (opens, open_us) = fixture.opens();
        let refolds = owner_cost_calls(OwnerCost::HistoryRefold);
        let parts = [
            OwnerCost::HistoryDuplicateRefold,
            OwnerCost::HistorySnapshotDecode,
            OwnerCost::HistoryFileDecode,
            OwnerCost::HistoryEvaluate,
        ];
        let parts_before: Vec<u64> = parts.iter().map(|cost| owner_cost_us(*cost)).collect();
        let decodes = owner_cost_calls(OwnerCost::HistoryFullDecode);
        let started = std::time::Instant::now();
        fixture.health();
        let (after, after_us) = fixture.opens();
        println!(
            "{label}: {:.2} ms, {} DPAPI opens ({:.2} ms), refolds +{}, full decodes +{}",
            started.elapsed().as_secs_f64() * 1000.0,
            after - opens,
            (after_us - open_us) as f64 / 1000.0,
            owner_cost_calls(OwnerCost::HistoryRefold) - refolds,
            owner_cost_calls(OwnerCost::HistoryFullDecode) - decodes,
        );
        let parts_after: Vec<u64> = parts.iter().map(|cost| owner_cost_us(*cost)).collect();
        println!(
            "    duplicate {:.2} ms, snapshots {:.2} ms, files {:.2} ms, evaluate {:.2} ms",
            (parts_after[0] - parts_before[0]) as f64 / 1000.0,
            (parts_after[1] - parts_before[1]) as f64 / 1000.0,
            (parts_after[2] - parts_before[2]) as f64 / 1000.0,
            (parts_after[3] - parts_before[3]) as f64 / 1000.0,
        );
    };
    measure("unchanged head");
    for n in 0..3 {
        let published = fixture.publish(records + n, commit(&fixture, records + n, &content(body)));
        measure("after one publish");
        let mut lease = fixture.store.acquire_dispatch_fresh(&published).unwrap();
        lease.mark_submitted().unwrap();
        measure("after one submitted event");
    }
}

#[test]
fn folder_publication_uses_the_index_and_keeps_the_duplicate_rule() {
    use super::super::namespace_store::PUBLICATION_SCANS;
    let fixture = Fixture::new(policy(2000));
    // A file record bootstraps the verified history index for this provider.
    let published = fixture.publish(0, commit(&fixture, 0, &content(100)));
    drop(published);
    fixture.health();
    let store = fixture.directory_store();
    let scans = PUBLICATION_SCANS.with(std::cell::Cell::get);
    let mut ids = Vec::new();
    for n in 0..5 {
        let created = store
            .publish_intent(fixture.directory_intent(n, &format!("folder-{n}"), 41))
            .unwrap();
        assert!(created.created);
        ids.push(created.record.intent.record_id.clone());
    }
    // The same folder again: retained under its original record.
    let again = store
        .publish_intent(fixture.directory_intent(2, "folder-2", 41))
        .unwrap();
    assert!(!again.created);
    assert_eq!(again.record.intent.record_id, ids[2]);
    // An unfinished record owns its native folder under a new spelling too.
    let renamed = store
        .publish_intent(fixture.directory_intent(3, "renamed", 41))
        .unwrap();
    assert!(!renamed.created);
    assert_eq!(renamed.record.intent.record_id, ids[3]);
    // A different native folder with a known name is a new record.
    let other = store
        .publish_intent(fixture.directory_intent(9, "folder-1", 41))
        .unwrap();
    assert!(other.created);
    // None of these publications needed the complete decode.
    assert_eq!(PUBLICATION_SCANS.with(std::cell::Cell::get), scans);
    fixture.health();
}

#[test]
fn an_owner_step_verifies_the_lease_once_for_reads_and_again_for_every_write() {
    use super::super::sqlite_recovery_namespace::lease_checks;
    let fixture = Fixture::new(policy(2000));
    let namespace = fixture.namespace();
    // Without a step every access verifies, as before.
    let before = lease_checks();
    for _ in 0..3 {
        namespace.current_head().unwrap();
    }
    assert_eq!(lease_checks().0 - before.0, 3);
    {
        let _step = crate::OwnerStepScope::enter();
        let before = lease_checks();
        for _ in 0..5 {
            namespace.current_head().unwrap();
        }
        assert_eq!(lease_checks().0 - before.0, 1);
        // Each write verifies freshly; reads after it reuse that check.
        let before = lease_checks();
        let published = fixture.publish(0, commit(&fixture, 0, &content(100)));
        namespace.current_head().unwrap();
        let after = lease_checks();
        let writes = after.1 - before.1;
        assert!(writes > 0);
        assert_eq!(after.0 - before.0, writes);
        drop(published);
    }
    // A new step verifies again at its first access.
    let _step = crate::OwnerStepScope::enter();
    let before = lease_checks();
    namespace.current_head().unwrap();
    namespace.current_head().unwrap();
    assert_eq!(lease_checks().0 - before.0, 1);
}

#[test]
fn an_owner_step_keeps_its_quota_hold_between_uses_until_the_step_ends() {
    use crate::recovery_checkpoint_timing::{OwnerCost, owner_cost_calls};
    let fixture = Fixture::new(policy(2000));
    let lock = |root: &Arc<dyn Directory>| {
        let mut quota = root.open_quota_lock()?;
        quota.lock_exclusive()?;
        Ok::<_, StoreError>(quota)
    };
    let other = |root: &Arc<dyn Directory>| {
        let root = Arc::clone(root);
        std::thread::spawn(move || lock(&root).map(drop))
            .join()
            .unwrap()
    };
    // Without a step each use takes and releases its own hold.
    drop(lock(&fixture.root).unwrap());
    other(&fixture.root).unwrap();
    let step = crate::OwnerStepScope::enter();
    let reused = owner_cost_calls(OwnerCost::QuotaReuse);
    for _ in 0..4 {
        drop(lock(&fixture.root).unwrap());
    }
    assert!(owner_cost_calls(OwnerCost::QuotaReuse) - reused >= 3);
    // The hold is kept between uses: a non-owner writer still gets the
    // original immediate Busy, and only until the step ends.
    assert_eq!(other(&fixture.root), Err(StoreError::Busy));
    drop(step);
    other(&fixture.root).unwrap();
}

#[test]
fn finished_uploads_retire_in_batches_and_the_retained_history_still_decodes_after_reopen() {
    let fixture = Fixture::new(policy(2000));
    for n in 0..5 {
        fixture.complete_upload(n, 300_000);
    }
    // An upload published but not yet finished has no terminal receipt.
    let content = vec![7u8; 300_000];
    let stage = fixture
        .reserve(20, content.len())
        .capture(&mut content.as_slice(), &mut || false)
        .unwrap();
    let in_progress = fixture.publish(20, stage.verify_and_commit(&mut || false).unwrap());
    // A complete authenticated decode installs the terminal receipts.
    fixture.health();
    let namespace = fixture.namespace();
    assert_eq!(namespace.terminal_receipts_for_test(), 5);
    let live = namespace.usage().unwrap();
    let (raw_bytes, raw_rows) = namespace.raw_usage_for_test();
    // Without the global quota held on this thread nothing is retired.
    assert!(
        namespace
            .retire_terminal_receipts(fixture.state_identity(), 2)
            .is_err()
    );
    assert_eq!(fixture.retire(2).unwrap(), 2);
    assert_eq!(fixture.retire(2).unwrap(), 2);
    assert_eq!(fixture.retire(2).unwrap(), 1);
    assert_eq!(fixture.retire(2).unwrap(), 0);
    assert_eq!(namespace.terminal_receipts_for_test(), 0);
    let (after_bytes, after_rows) = namespace.raw_usage_for_test();
    // Every retired upload removed its rows and its stored body.
    assert!(
        raw_rows - after_rows >= 5 * 11,
        "{raw_rows} -> {after_rows}"
    );
    assert!(
        raw_bytes - after_bytes >= 5 * 300_000,
        "{raw_bytes} -> {after_bytes}"
    );
    // Live (credited) usage is exactly what it was.
    assert_eq!(namespace.usage().unwrap().1, live.1);
    // The retained history, including the unfinished upload, decodes in
    // full now and after a restart.
    fixture.health();
    drop(in_progress);
    let fixture = fixture.reopened();
    fixture.health();
    assert_eq!(fixture.namespace().terminal_receipts_for_test(), 0);
    assert_eq!(fixture.raw_entries(), after_rows);
    // New uploads still complete, receipt and retire normally.
    fixture.complete_upload(10, 300_000);
    fixture.complete_upload(11, 300_000);
    fixture.health();
    assert_eq!(fixture.namespace().terminal_receipts_for_test(), 2);
    assert_eq!(fixture.retire(32).unwrap(), 2);
    let fixture = fixture.reopened();
    fixture.health();
    assert_eq!(fixture.raw_entries(), after_rows);
}

/// Row names of one record in a directory, with the record id removed.
fn record_rows(directory: &dyn Directory, id: &str) -> Vec<String> {
    let mut rows: Vec<_> = directory
        .entries(1000)
        .unwrap()
        .iter()
        .filter_map(|name| name.split_once('.').filter(|(record, _)| *record == id))
        .map(|(_, suffix)| suffix.to_owned())
        .collect();
    rows.sort_unstable();
    rows
}

fn completion_revision(fixture: &Fixture, lease: &FileCreateLease) -> FileJoinRevision {
    lease
        .directory
        .file_join_revision(&FileJoinReadSet {
            scope_key: &fixture.base.key,
            join_id: &lease.loaded.record.key.id,
            original_id: lease.loaded.record.snapshot_id(),
            successor_id: None,
        })
        .unwrap()
        .unwrap()
}

const ACKNOWLEDGED: StreamedAttemptState = StreamedAttemptState::LocallyAcknowledged {
    attempt_id: 0,
    attempts: 0,
};

#[test]
fn a_combined_completion_stores_the_rows_of_two_writes_in_one_commit() {
    let fixture = Fixture::new(policy(2000));
    // File 1: the separate acknowledgement and LocalCompleted writes.
    let (separate, separate_key, _) = fixture.upload_to_verified(1, 100);
    let snapshots = fixture.root.child(&fixture.base.key, false).unwrap();
    let separate_join = separate.loaded.record.key.clone();
    let separate_directory = Arc::clone(&separate.directory);
    drop(separate);
    let before = fixture.checkpoints();
    fixture.complete_upload_after_verified(1, separate_key.clone(), separate_join.clone());
    assert_eq!(fixture.checkpoints() - before, 2);
    // File 2: one write.
    let (mut lease, key, _) = fixture.upload_to_verified(2, 100);
    let mut snapshot = fixture.base.acquire_dispatch(&key).unwrap();
    let revision = completion_revision(&fixture, &lease);
    let acknowledgement = snapshot.seal_unsent_acknowledgement_for_test().unwrap();
    let before = fixture.checkpoints();
    lease
        .write_combined_completion(revision, &key, acknowledgement, &mut snapshot)
        .unwrap();
    assert_eq!(fixture.checkpoints() - before, 1);
    assert_eq!(snapshot.current_state().unwrap(), ACKNOWLEDGED);
    assert!(lease.progress().recorded_complete);
    let join = lease.loaded.record.key.clone();
    drop((lease, snapshot));
    // The same rows as the separate writes, readable by the existing loaders.
    assert_eq!(
        record_rows(&*snapshots, key.record_id()),
        record_rows(&*snapshots, separate_key.record_id())
    );
    assert_eq!(
        record_rows(&*separate_directory, &join.id),
        record_rows(&*separate_directory, &separate_join.id)
    );
    let snapshot = fixture.base.acquire_dispatch(&key).unwrap();
    assert_eq!(snapshot.current_state().unwrap(), ACKNOWLEDGED);
    let reloaded = fixture.store.acquire_dispatch(&join).unwrap();
    assert!(reloaded.loaded.record.progress.recorded_complete);
    fixture.health();
}

#[test]
fn a_revision_of_other_membership_refuses_the_combined_completion_and_stores_nothing() {
    let fixture = Fixture::new(policy(2000));
    let (other, _, _) = fixture.upload_to_verified(2, 100);
    // The read set of another record stands for one that changed since.
    let stale = completion_revision(&fixture, &other);
    drop(other);
    let (mut lease, key, _) = fixture.upload_to_verified(1, 100);
    let mut snapshot = fixture.base.acquire_dispatch(&key).unwrap();
    assert_ne!(
        stale.membership,
        completion_revision(&fixture, &lease).membership
    );
    let acknowledgement = snapshot.seal_unsent_acknowledgement_for_test().unwrap();
    assert!(
        lease
            .write_combined_completion(stale, &key, acknowledgement, &mut snapshot)
            .is_err()
    );
    // The refused lease stays poisoned; nothing of either record was written.
    assert!(snapshot.seal_unsent_acknowledgement_for_test().is_err());
    let join_key = lease.loaded.record.key.clone();
    drop((lease, snapshot));
    let mut snapshot = fixture.base.acquire_dispatch(&key).unwrap();
    assert_eq!(
        snapshot.current_state().unwrap(),
        StreamedAttemptState::NotAttempted
    );
    let mut lease = fixture.store.acquire_dispatch(&join_key).unwrap();
    let progress = lease.loaded.record.progress;
    assert!(!progress.recorded_complete && progress.remote == NamespacePhase::Verified);
    // The unchanged state completes on a later try with a current revision.
    let revision = completion_revision(&fixture, &lease);
    let acknowledgement = snapshot.seal_unsent_acknowledgement_for_test().unwrap();
    lease
        .write_combined_completion(revision, &key, acknowledgement, &mut snapshot)
        .unwrap();
    assert_eq!(snapshot.current_state().unwrap(), ACKNOWLEDGED);
}

#[test]
fn another_records_acknowledgement_is_refused_with_nothing_stored() {
    let fixture = Fixture::new(policy(2000));
    let (mut lease, key, _) = fixture.upload_to_verified(1, 100);
    let (other_lease, other_key, _) = fixture.upload_to_verified(2, 100);
    drop(other_lease);
    let mut other = fixture.base.acquire_dispatch(&other_key).unwrap();
    let foreign = other.seal_unsent_acknowledgement_for_test().unwrap();
    let mut snapshot = fixture.base.acquire_dispatch(&key).unwrap();
    let revision = completion_revision(&fixture, &lease);
    assert!(
        lease
            .write_combined_completion(revision, &key, foreign, &mut snapshot)
            .is_err()
    );
    drop((lease, snapshot, other));
    for record in [&key, &other_key] {
        let snapshot = fixture.base.acquire_dispatch(record).unwrap();
        assert_eq!(
            snapshot.current_state().unwrap(),
            StreamedAttemptState::NotAttempted
        );
    }
}

#[test]
fn a_fresh_dispatch_submits_from_its_own_load_only_in_its_owner_step() {
    use crate::recovery_checkpoint_timing::{OwnerCost, owner_cost_calls};
    let fixture = Fixture::new(policy(2000));
    let fresh = |n: u64| {
        let published = fixture.publish(n, commit(&fixture, n, &content(100)));
        fixture.store.acquire_dispatch_fresh(&published).unwrap()
    };
    let reloaded = |lease: FileCreateLease| {
        let key = lease.loaded.record.key.clone();
        let progress = lease.loaded.record.progress;
        let commitment = lease.loaded.record.commitment;
        drop(lease);
        let again = fixture.store.acquire_dispatch(&key).unwrap();
        assert_eq!(again.loaded.record.progress, progress);
        assert_eq!(again.loaded.record.commitment, commitment);
        assert_eq!(progress.sequence, 1);
        assert_eq!(progress.remote, NamespacePhase::Submitted);
    };
    // Same owner step: the dispatch load is reused.
    let used = owner_cost_calls(OwnerCost::SubmittedFreshBase);
    {
        let _step = crate::owner_step::OwnerStepScope::enter();
        let mut lease = fresh(1);
        lease.mark_submitted().unwrap();
        assert_eq!(owner_cost_calls(OwnerCost::SubmittedFreshBase), used + 1);
        reloaded(lease);
    }
    // No owner step, or a later step: the record is loaded again.
    let mut lease = fresh(2);
    lease.mark_submitted().unwrap();
    reloaded(lease);
    let lease = {
        let _step = crate::owner_step::OwnerStepScope::enter();
        fresh(3)
    };
    let _later = crate::owner_step::OwnerStepScope::enter();
    let mut lease = lease;
    lease.mark_submitted().unwrap();
    reloaded(lease);
    assert_eq!(owner_cost_calls(OwnerCost::SubmittedFreshBase), used + 1);
}
