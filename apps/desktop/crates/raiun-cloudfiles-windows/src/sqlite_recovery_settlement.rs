//! SQLite publication for checked FileJoin verification and terminal evidence.

use super::{
    CachedStatements, Descriptor, ENTRY_COLUMNS, Entry, EntryKind, FileJoinListing,
    RecoveryNamespace, StoreError, Token, body, check_metadata_length, check_usage, db_error,
    fresh_bytes, io_error, load_metadata, quota::CAPTURE_HELD_ENTRIES, record_id,
    require_data_version, roster, valid_record_id,
};
use crate::recovery_checkpoint_timing::{measure_filejoin_listing, measure_sqlite_roster};
use crate::recovery_state::RecoveryStateRoot;
use crate::streamed_store::{
    FileJoinReadSet, FileJoinRevision, Identity, MAX_STREAMED_HISTORY, META_LIMIT,
    namespace_file_store, valid_key,
};
use namespace_file_store::{PreparedRemoteVerified, RemoteVerifiedParent, RemoteVerifiedRead};
use rusqlite::{Connection, Transaction, TransactionBehavior, params};
use sha2::{Digest, Sha256};

type SettlementTokens = (Vec<Token>, Option<Token>);

// Each selected record has at most 128 events. The wider bound includes
// reserved stage names and retained tombstones as well as its fixed files.
const MAX_RECORD_MEMBERS: usize = 2 * MAX_STREAMED_HISTORY + 8;

impl RecoveryNamespace {
    pub(in crate::streamed_store) fn persist_remote_verified_group(
        &self,
        parent: &Token,
        binding: &(Token, String, Token),
        source: &RecoveryStateRoot,
        requests: &[PreparedRemoteVerified<'_>],
        external_usage: (u64, usize),
    ) -> Result<(), StoreError> {
        if !(1..=4).contains(&requests.len()) {
            return Err(StoreError::Invalid);
        }
        let mut state = self.lock_owner()?;
        let external = state
            .external
            .as_ref()
            .ok_or(StoreError::IncompleteEvidence)?;
        if external.source != source.identity()
            || external.holder != Some(std::thread::current().id())
            || external.usage != Some(external_usage)
        {
            return Err(StoreError::IncompleteEvidence);
        }
        let mut event_tokens = Vec::with_capacity(requests.len());
        for request in requests {
            let (name, sealed) = request.event();
            let (id, suffix) = namespace_file_store::record_name(name)?;
            if id != request.read_set().join_id
                || suffix != "event.00000000000000000002"
                || sealed.is_empty()
                || sealed.len() > META_LIMIT
            {
                return Err(StoreError::Invalid);
            }
            let Identity::Sqlite {
                store_id,
                object_id,
            } = request.dispatch_lock_identity()
            else {
                return Err(StoreError::IncompleteEvidence);
            };
            if store_id != self.store_id || !state.locked.contains(&object_id) {
                return Err(StoreError::IncompleteEvidence);
            }
            event_tokens.push(self.name_token(parent, name));
        }
        let group = RemoteVerifiedGroup {
            namespace: self,
            parent,
            binding,
            source,
            requests,
        };
        let mut memo = state
            .file_join_listing
            .take()
            .filter(|memo| memo.parent == *parent)
            .or_else(|| FileJoinListing::new(*parent, self.policy.max_entries))
            .ok_or(StoreError::ScanLimit)?;
        // The write transaction reads this same owner head.
        memo.observe(&mut state);
        let head = state.head;
        let mut root_failed = false;
        let write = self.transact_locked(
            &mut state,
            Some(roster::Touched::Keys(&event_tokens)),
            |conn| {
                self.verify_root_at(conn, &head)
                    .inspect_err(|_| root_failed = true)?;
                let before = group.validate_live(conn, &mut memo, false)?;
                let mut inserted = Vec::with_capacity(requests.len());
                for request in requests {
                    let (name, sealed) = request.event();
                    // Each legacy reserve checks two available entries before
                    // publishing its single event. Preserve that headroom at
                    // each insertion, including external recovery inventory.
                    check_usage(
                        conn,
                        request.policy(),
                        external_usage
                            .0
                            .checked_add(sealed.len() as u64)
                            .ok_or(StoreError::Quota)?,
                        external_usage
                            .1
                            .checked_add(2)
                            .ok_or(StoreError::ScanLimit)?,
                    )?;
                    // This callback checks provider admission only and must
                    // not reenter the recovery owner held by this transaction.
                    request.check_live_admission()?;
                    inserted.push(self.insert_metadata_in_connection(conn, parent, name, sealed)?);
                }
                source.verify_path().map_err(io_error)?;
                Ok((before, inserted))
            },
        );
        if root_failed {
            state.held = true;
        }
        let (before, inserted) = write?;

        let committed = (|| {
            Self::verify_owner(&mut state)?;
            // The snapshot below is checked against this same committed head.
            memo.observe(&mut state);
            let conn = state.db.borrow_recovery_connection();
            let snapshot = Transaction::new_unchecked(conn, TransactionBehavior::Deferred)
                .map_err(db_error)?;
            self.verify_root_at(&snapshot, &state.head)?;
            let after = group.validate_live(&snapshot, &mut memo, true)?;
            if before != after {
                return Err(StoreError::CorruptEvidence);
            }
            for (request, inserted) in requests.iter().zip(inserted) {
                let event =
                    self.join_entry(&snapshot, parent, request.event().0, EntryKind::Metadata)?;
                if event.object != inserted.object || event.token != inserted.token {
                    return Err(StoreError::CorruptEvidence);
                }
            }
            snapshot.commit().map_err(db_error)?;
            Self::verify_owner(&mut state)?;
            source.verify_path().map_err(io_error)
        })();
        if committed.is_err() {
            state.held = true;
            return Err(StoreError::PublicationUncertain);
        }
        state.file_join_listing = Some(memo);
        Ok(())
    }

    pub(in crate::streamed_store) fn file_join_revision(
        &self,
        parent: &Token,
        selection: &FileJoinReadSet<'_>,
    ) -> Result<FileJoinRevision, StoreError> {
        let state = self.lock_owner()?;
        let conn = state.db.borrow_recovery_connection();
        let snapshot =
            Transaction::new_unchecked(conn, TransactionBehavior::Deferred).map_err(db_error)?;
        self.check_current(&snapshot, &state.head)?;
        let membership =
            measure_sqlite_roster(|| self.file_join_membership(&snapshot, parent, selection))?;
        snapshot.commit().map_err(db_error)?;
        require_data_version(conn, state.data_version)?;
        Ok(FileJoinRevision {
            store_id: self.store_id,
            membership,
        })
    }

    pub(in crate::streamed_store) fn persist_file_join_terminal(
        &self,
        parent: &Token,
        terminal: &namespace_file_store::SealedFileJoinSettlement<'_>,
    ) -> Result<(), StoreError> {
        let revision = terminal.revision();
        let (event_name, sealed) = terminal.event();
        if revision.store_id != self.store_id || sealed.is_empty() || sealed.len() > META_LIMIT {
            return Err(StoreError::Invalid);
        }
        let selection = terminal.read_set();
        let (join_id, suffix) = namespace_file_store::record_name(event_name)?;
        if join_id != selection.join_id || !suffix.starts_with("event.") {
            return Err(StoreError::Invalid);
        }
        let scope_key = selection.scope_key;
        let snapshot_parent = self.name_token(&self.root, scope_key);
        let reservations = terminal
            .reservations()
            .map(|reservation| {
                let Identity::Sqlite {
                    store_id,
                    object_id,
                } = reservation.object
                else {
                    return Err(StoreError::IncompleteEvidence);
                };
                if store_id != self.store_id {
                    return Err(StoreError::IncompleteEvidence);
                }
                let name = format!("{}.reserve", reservation.record_id);
                let token = self.name_token(&snapshot_parent, &name);
                Ok((reservation, name, token, object_id))
            })
            .collect::<Result<Vec<_>, StoreError>>()?;
        let mut touched = vec![self.name_token(parent, event_name)];
        touched.extend(reservations.iter().map(|(_, _, token, _)| *token));
        // The original snapshot's acknowledgement, when it is stored together
        // with this terminal: its own event names, nothing else.
        let acknowledgement = terminal.acknowledgement();
        if acknowledgement.len() > 2 {
            return Err(StoreError::Invalid);
        }
        for (name, sealed) in acknowledgement {
            super::validate_metadata_member(name, sealed)?;
            let (record, suffix) = namespace_file_store::record_name(name)?;
            if record != selection.original_id || !suffix.starts_with("event.") {
                return Err(StoreError::Invalid);
            }
            let token = self.name_token(&snapshot_parent, name);
            if touched.contains(&token) {
                return Err(StoreError::Invalid);
            }
            touched.push(token);
        }

        let mut state = self.lock_owner()?;
        self.transact_locked(&mut state, Some(roster::Touched::Keys(&touched)), |conn| {
            // Check the selected read set under the same write transaction as
            // publication. A completed authority change to another record no
            // longer makes this native proof stale.
            let current_membership =
                measure_sqlite_roster(|| self.file_join_membership(conn, parent, &selection))?;
            if current_membership != revision.membership {
                return Err(StoreError::IncompleteEvidence);
            }
            for (reservation, name, token, object) in &reservations {
                let entry = self
                    .lookup_row(conn, &snapshot_parent, name)?
                    .ok_or(StoreError::IncompleteEvidence)?;
                if entry.kind != EntryKind::Metadata
                    || entry.token != *token
                    || entry.object != *object
                    || entry.digest != reservation.digest
                {
                    return Err(StoreError::IncompleteEvidence);
                }
                let changed = conn
                    .cached_execute(
                        "DELETE FROM recovery_obligations WHERE token = ?1 AND object_id = ?2
                         AND bytes = ?3 AND entries = ?4 AND content_len = ?5
                         AND stage_token = ?6 AND final_token = ?7 AND manifest_token = ?8
                         AND manifest_stage_token = ?9",
                        params![
                            token.as_slice(),
                            object.as_slice(),
                            reservation.bytes,
                            CAPTURE_HELD_ENTRIES,
                            reservation.content_len,
                            self.name_token(
                                &snapshot_parent,
                                &format!("{}.body.stage", reservation.record_id)
                            )
                            .as_slice(),
                            self.name_token(
                                &snapshot_parent,
                                &format!("{}.body", reservation.record_id)
                            )
                            .as_slice(),
                            self.name_token(
                                &snapshot_parent,
                                &format!("{}.manifest", reservation.record_id)
                            )
                            .as_slice(),
                            self.name_token(
                                &snapshot_parent,
                                &format!("{}.manifest.stage", reservation.record_id)
                            )
                            .as_slice()
                        ],
                    )
                    .map_err(db_error)?;
                if changed != 1 {
                    return Err(StoreError::IncompleteEvidence);
                }
            }
            // Membership was checked above against the revision read before
            // these events existed; they are the same rows a separate
            // acknowledgement write stores.
            for (name, sealed) in acknowledgement {
                self.insert_metadata_in_connection(conn, &snapshot_parent, name, sealed)?;
            }
            let descriptor = Descriptor {
                name: event_name.to_owned(),
                object: fresh_bytes()?,
                kind: EntryKind::Metadata,
                len: sealed.len() as u64,
                digest: Sha256::digest(sealed).into(),
            };
            let (charged_bytes, charged_entries) = super::quota::admission_usage(conn)?;
            let (external_bytes, external_entries) = terminal.external_usage();
            if charged_bytes
                .checked_add(external_bytes)
                .and_then(|total| total.checked_add(descriptor.len))
                .is_none_or(|total| total > self.policy.max_state_bytes)
            {
                return Err(StoreError::Quota);
            }
            if charged_entries
                .checked_add(external_entries)
                // A separate acknowledgement write also kept one spare entry.
                .and_then(|total| total.checked_add(1 + usize::from(!acknowledgement.is_empty())))
                .is_none_or(|total| total > super::quota::physical_entry_limit(self.policy))
            {
                return Err(StoreError::ScanLimit);
            }
            self.insert(conn, parent, descriptor, Some(sealed))?;
            Ok(())
        })
    }

    fn file_join_membership(
        &self,
        conn: &Connection,
        parent: &Token,
        selection: &FileJoinReadSet<'_>,
    ) -> Result<Token, StoreError> {
        let FileJoinReadSet {
            scope_key,
            join_id,
            original_id,
            successor_id,
        } = *selection;
        if !valid_key(scope_key)
            || !valid_record_id(join_id)
            || !valid_record_id(original_id)
            || successor_id.is_some_and(|id| id == original_id || !valid_record_id(id))
        {
            return Err(StoreError::Invalid);
        }
        let join_root = self.join_entry(
            conn,
            &self.root,
            namespace_file_store::ROOT,
            EntryKind::Directory,
        )?;
        let join_scope =
            self.join_entry(conn, &join_root.token, scope_key, EntryKind::Directory)?;
        if join_scope.token != *parent {
            return Err(StoreError::IncompleteEvidence);
        }
        let catalog = format!("{scope_key}.scope");
        let join_catalog =
            self.join_entry(conn, &join_root.token, &catalog, EntryKind::Metadata)?;
        let snapshot_scope = self.join_entry(conn, &self.root, scope_key, EntryKind::Directory)?;
        let snapshot_catalog = self.join_entry(conn, &self.root, &catalog, EntryKind::Metadata)?;
        let mut digest = Sha256::new();
        digest.update(b"raiun/recovery-sqlite/file-join-membership/v1\0");
        digest.update(self.store_id);
        digest.update(self.root);
        for entry in [
            join_root,
            join_scope,
            join_catalog,
            snapshot_scope,
            snapshot_catalog,
        ] {
            hash_entry(&mut digest, &entry);
        }
        let snapshot_parent = self.name_token(&self.root, scope_key);
        digest.update(self.join_members(conn, parent, join_id, false)?);
        digest.update(self.join_members(conn, &snapshot_parent, original_id, true)?);
        if let Some(id) = successor_id {
            digest.update(self.join_members(conn, &snapshot_parent, id, true)?);
        }
        Ok(digest.finalize().into())
    }

    fn join_entry(
        &self,
        conn: &Connection,
        parent: &Token,
        name: &str,
        kind: EntryKind,
    ) -> Result<Entry, StoreError> {
        self.lookup_row(conn, parent, name)?
            .filter(|entry| entry.kind == kind)
            .ok_or(StoreError::IncompleteEvidence)
    }

    /// The decoded FileJoin supplies terminal eligibility. This read supplies
    /// exact physical membership and the current authority-row commitments.
    /// Only the ordinary completed pair is covered; other shapes stay charged.
    pub(super) fn terminal_receipt_membership(
        &self,
        conn: &Connection,
        scope_key: &str,
        join_id: &str,
        original_id: &str,
    ) -> Result<Option<super::quota::TerminalMembership>, StoreError> {
        if !valid_key(scope_key) || !valid_record_id(join_id) || !valid_record_id(original_id) {
            return Err(StoreError::Invalid);
        }
        let join_root = self.join_entry(
            conn,
            &self.root,
            namespace_file_store::ROOT,
            EntryKind::Directory,
        )?;
        let join_scope =
            self.join_entry(conn, &join_root.token, scope_key, EntryKind::Directory)?;
        let snapshot_scope = self.join_entry(conn, &self.root, scope_key, EntryKind::Directory)?;
        let catalog = format!("{scope_key}.scope");
        let anchors = [
            self.join_entry(conn, &join_root.token, &catalog, EntryKind::Metadata)?,
            self.join_entry(conn, &self.root, &catalog, EntryKind::Metadata)?,
            join_root,
            join_scope,
            snapshot_scope,
        ];
        let join_parent = anchors[3].token;
        let snapshot_parent = anchors[4].token;
        let join_record = self.record_token(&join_parent, join_id);
        let snapshot_record = self.record_token(&snapshot_parent, original_id);
        for anchor in &anchors {
            if anchor.kind == EntryKind::Metadata {
                load_metadata(conn, anchor)?;
            }
        }
        let join_required = [
            ("intent", EntryKind::Metadata),
            ("dispatch.lock", EntryKind::Lock),
            ("event.00000000000000000001", EntryKind::Metadata),
            ("event.00000000000000000002", EntryKind::Metadata),
            ("event.00000000000000000003", EntryKind::Metadata),
        ];
        let snapshot_required = [
            ("reserve", EntryKind::Metadata),
            ("manifest", EntryKind::Metadata),
            ("body", EntryKind::Body),
            ("dispatch.lock", EntryKind::Lock),
            ("event.00000000000000000001", EntryKind::Metadata),
            ("event.00000000000000000002", EntryKind::Metadata),
        ];
        let Some((mut members, _)) = self.terminal_receipt_rows(
            conn,
            join_parent,
            join_id,
            join_record,
            &join_required,
            false,
        )?
        else {
            return Ok(None);
        };
        let Some((original, Some(body_object))) = self.terminal_receipt_rows(
            conn,
            snapshot_parent,
            original_id,
            snapshot_record,
            &snapshot_required,
            true,
        )?
        else {
            return Ok(None);
        };
        members.extend(original);
        Ok(Some(super::quota::TerminalMembership {
            members,
            anchors: anchors
                .into_iter()
                .map(|entry| entry.token)
                .chain(std::iter::once(body_object))
                .collect(),
            families: [
                (join_parent, join_record),
                (snapshot_parent, snapshot_record),
            ],
        }))
    }

    #[allow(clippy::too_many_arguments)]
    fn terminal_receipt_rows(
        &self,
        conn: &Connection,
        parent: Token,
        id: &str,
        record: Token,
        required: &[(&str, EntryKind)],
        snapshot: bool,
    ) -> Result<Option<SettlementTokens>, StoreError> {
        let mut statement = conn
            .prepare_cached(&format!(
                "SELECT {ENTRY_COLUMNS} FROM recovery_entries INDEXED BY recovery_entries_children
             WHERE parent = ?1 AND record_token = ?2 ORDER BY token LIMIT ?3"
            ))
            .map_err(db_error)?;
        let mut rows = statement
            .query(params![
                parent.as_slice(),
                record.as_slice(),
                required.len() + 2
            ])
            .map_err(db_error)?;
        let mut members = Vec::new();
        let mut matched = 0u16;
        let (mut body_object, mut stage_object) = (None, None);
        while let Some(row) = rows.next().map_err(db_error)? {
            let (entry, name, actual_parent) = self.decode_row(row)?;
            let (actual_id, suffix) = name.split_once('.').ok_or(StoreError::CorruptEvidence)?;
            if actual_parent != parent || actual_id != id {
                return Err(StoreError::CorruptEvidence);
            }
            if let Some(index) = required
                .iter()
                .position(|(name, kind)| *name == suffix && *kind == entry.kind)
            {
                let bit = 1 << index;
                if matched & bit != 0 {
                    return Err(StoreError::CorruptEvidence);
                }
                matched |= bit;
                match entry.kind {
                    EntryKind::Metadata => {
                        load_metadata(conn, &entry)?;
                    }
                    EntryKind::Body => {
                        body::verify_finished(conn, &entry.object, entry.len, &entry.digest)?;
                        body_object = Some(entry.object);
                    }
                    EntryKind::Lock if entry.len == 0 => {}
                    _ => return Err(StoreError::CorruptEvidence),
                }
            } else if snapshot
                && suffix == "body.stage"
                && entry.kind == EntryKind::Tombstone
                && entry.len == 0
                && entry.digest == [0; 32]
                && stage_object.is_none()
            {
                stage_object = Some(entry.object);
            } else {
                return Ok(None);
            }
            if snapshot && suffix == "reserve" {
                let held: bool = conn
                    .cached_row(
                        "SELECT EXISTS(SELECT 1 FROM recovery_obligations WHERE token = ?1)",
                        [entry.token.as_slice()],
                        |row| row.get(0),
                    )
                    .map_err(db_error)?;
                if held {
                    return Ok(None);
                }
            }
            members.push(entry.token);
        }
        if matched != (1 << required.len()) - 1
            || stage_object.is_some_and(|object| body_object != Some(object))
        {
            return Ok(None);
        }
        Ok(Some((members, body_object)))
    }

    fn join_members(
        &self,
        conn: &Connection,
        parent: &Token,
        id: &str,
        snapshot: bool,
    ) -> Result<Token, StoreError> {
        // The index is checked against the primary tree on namespace open.
        // The owner excludes other writers, detects external SQLite writes,
        // and permits no ABA for these rows: entries are create-only or move
        // one way through staging, and a settled obligation is never recreated.
        let key = self.record_token(parent, id);
        let mut statement = conn
            .prepare_cached(&format!(
                "SELECT {ENTRY_COLUMNS} FROM recovery_entries INDEXED BY recovery_entries_children
             WHERE parent = ?1 AND record_token = ?2 ORDER BY token LIMIT ?3"
            ))
            .map_err(db_error)?;
        let limit = MAX_RECORD_MEMBERS.min(self.policy.max_entries);
        let mut rows = statement
            .query(params![parent.as_slice(), key.as_slice(), limit + 1])
            .map_err(db_error)?;
        let mut digest = Sha256::new();
        digest.update(key);
        let (mut count, mut saw_body, mut saw_reservation) = (0usize, false, false);
        while let Some(row) = rows.next().map_err(db_error)? {
            count += 1;
            if count > limit {
                return Err(StoreError::ScanLimit);
            }
            let (entry, name, actual_parent) = self.decode_row(row)?;
            if actual_parent != *parent || record_id(&name) != Some(id) {
                return Err(StoreError::CorruptEvidence);
            }
            hash_entry(&mut digest, &entry);
            // decode_row checked this digest against the exact sealed descriptor.
            digest.update(
                row.get_ref(7)
                    .map_err(db_error)?
                    .as_blob()
                    .map_err(|_| StoreError::CorruptEvidence)?,
            );
            if snapshot {
                match name.split_once('.').map(|(_, suffix)| suffix) {
                    Some("body") if entry.kind == EntryKind::Body => {
                        body::verify_finished(conn, &entry.object, entry.len, &entry.digest)?;
                        saw_body = true;
                    }
                    Some("reserve") if entry.kind == EntryKind::Metadata => {
                        hash_obligation(conn, &entry, &mut digest)?;
                        saw_reservation = true;
                    }
                    _ => (),
                }
            }
        }
        if snapshot && !(saw_body && saw_reservation) {
            return Err(StoreError::IncompleteEvidence);
        }
        // Counting the complete range, including tombstones, binds absence
        // of extra events and stages in addition to every row that exists.
        digest.update((count as u64).to_le_bytes());
        Ok(digest.finalize().into())
    }
}

struct RemoteVerifiedGroup<'a, 'proof> {
    namespace: &'a RecoveryNamespace,
    parent: &'a Token,
    binding: &'a (Token, String, Token),
    source: &'a RecoveryStateRoot,
    requests: &'a [PreparedRemoteVerified<'proof>],
}

impl RemoteVerifiedGroup<'_, '_> {
    fn validate_live(
        &self,
        conn: &Connection,
        memo: &mut FileJoinListing,
        committed: bool,
    ) -> Result<Vec<(Token, u64, Token)>, StoreError> {
        self.source.verify_path().map_err(io_error)?;
        let namespace = self.namespace;
        let join_root = namespace.join_entry(
            conn,
            &namespace.root,
            namespace_file_store::ROOT,
            EntryKind::Directory,
        )?;
        let (expected_parent, expected_name, expected_object) = self.binding;
        if join_root.token != *expected_parent {
            return Err(StoreError::IncompleteEvidence);
        }
        let join_scope =
            namespace.join_entry(conn, &join_root.token, expected_name, EntryKind::Directory)?;
        if join_scope.token != *self.parent || join_scope.object != *expected_object {
            return Err(StoreError::IncompleteEvidence);
        }
        let snapshot_scope =
            namespace.join_entry(conn, &namespace.root, expected_name, EntryKind::Directory)?;
        let mut selectors = Vec::with_capacity(self.requests.len());
        for request in self.requests {
            let selection = request.read_set();
            if selection.scope_key != expected_name
                || selection.successor_id.is_some()
                || !valid_record_id(selection.original_id)
            {
                return Err(StoreError::IncompleteEvidence);
            }
            selectors.push((selection.join_id, request.limit()));
        }
        let listings = measure_filejoin_listing(|| {
            namespace.scoped_file_join_entries_in_connection(conn, self.parent, &selectors, memo)
        })?;
        let mut bodies = Vec::with_capacity(self.requests.len());
        for (request, listing) in self.requests.iter().zip(&listings) {
            let selection = request.read_set();
            let dispatch = namespace.join_entry(
                conn,
                self.parent,
                &format!("{}.dispatch.lock", selection.join_id),
                EntryKind::Lock,
            )?;
            if dispatch.len != 0
                || request.dispatch_lock_identity()
                    != (Identity::Sqlite {
                        store_id: namespace.store_id,
                        object_id: dispatch.object,
                    })
            {
                return Err(StoreError::IncompleteEvidence);
            }
            let mut view = RemoteVerifiedView {
                namespace,
                conn,
                join_root: join_root.token,
                join_scope: *self.parent,
                snapshot_scope: snapshot_scope.token,
                original_id: selection.original_id,
                body: None,
            };
            request.validate_live(&mut view, listing, committed)?;
            bodies.push(view.body.ok_or(StoreError::IncompleteEvidence)?);
        }
        self.source.verify_path().map_err(io_error)?;
        Ok(bodies)
    }
}

struct RemoteVerifiedView<'a> {
    namespace: &'a RecoveryNamespace,
    conn: &'a Connection,
    join_root: Token,
    join_scope: Token,
    snapshot_scope: Token,
    original_id: &'a str,
    body: Option<(Token, u64, Token)>,
}

impl RemoteVerifiedRead for RemoteVerifiedView<'_> {
    fn read_metadata(
        &mut self,
        parent: RemoteVerifiedParent,
        name: &str,
        metadata_limit: u64,
        debit: &mut dyn FnMut(u64) -> Result<(), StoreError>,
    ) -> Result<Vec<u8>, StoreError> {
        let parent = match parent {
            RemoteVerifiedParent::JoinRoot => &self.join_root,
            RemoteVerifiedParent::JoinScope => &self.join_scope,
            RemoteVerifiedParent::SnapshotRoot => &self.namespace.root,
            RemoteVerifiedParent::SnapshotScope => &self.snapshot_scope,
        };
        let entry = self
            .namespace
            .join_entry(self.conn, parent, name, EntryKind::Metadata)?;
        check_metadata_length(&entry, metadata_limit)?;
        debit(entry.len)?;
        load_metadata(self.conn, &entry)
    }

    fn verify_body(&mut self, expected_len: u64) -> Result<(), StoreError> {
        let entry = self.namespace.join_entry(
            self.conn,
            &self.snapshot_scope,
            &format!("{}.body", self.original_id),
            EntryKind::Body,
        )?;
        if entry.len != expected_len {
            return Err(StoreError::IncompleteEvidence);
        }
        body::verify_finished(self.conn, &entry.object, entry.len, &entry.digest)?;
        self.body = Some((entry.object, entry.len, entry.digest));
        Ok(())
    }
}

fn hash_entry(digest: &mut Sha256, entry: &Entry) {
    digest.update(entry.token);
    digest.update(entry.object);
    digest.update([entry.kind as u8]);
    digest.update(entry.len.to_le_bytes());
    digest.update(entry.digest);
}

fn hash_obligation(
    conn: &Connection,
    entry: &Entry,
    digest: &mut Sha256,
) -> Result<(), StoreError> {
    let (bytes, entries, content_len, stage, body, manifest, manifest_stage): (u64, u64, u64, Token, Token, Token, Token) = conn
        .cached_row(
            "SELECT bytes, entries, content_len, stage_token, final_token, manifest_token, manifest_stage_token FROM recovery_obligations
         WHERE token = ?1 AND object_id = ?2",
            params![entry.token.as_slice(), entry.object.as_slice()],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?, row.get(5)?, row.get(6)?)),
        )
        .map_err(db_error)?;
    digest.update(bytes.to_le_bytes());
    digest.update(entries.to_le_bytes());
    digest.update(content_len.to_le_bytes());
    digest.update(stage);
    digest.update(body);
    digest.update(manifest);
    digest.update(manifest_stage);
    Ok(())
}
