use super::*;
use std::os::unix::fs::MetadataExt;

#[test]
fn enospc_append_preserves_complete_canonical_journal_without_replay() {
    for failure in [
        JournalReplacementFailurePoint::PartialWriteThenSlackWriteNoSpace,
        JournalReplacementFailurePoint::AfterRenameNoSpace,
    ] {
        let temp = TempDir::new().unwrap();
        let mut store = open_store(&temp);
        let receipt = store.prepare_session(request()).unwrap();
        let path = store
            .session_directory(&receipt.session_id.0)
            .unwrap()
            .join(JOURNAL_NAME);
        let before = fs::read(&path).unwrap();
        let JournalValidation::Valid(original) =
            validate_journal(&path, &receipt.session_id.0).unwrap()
        else {
            panic!("fixture journal must be valid");
        };
        let error = store
            .append_session_journal_inner(
                &receipt.session_id.0,
                "storage_observed",
                None,
                json!({"level": "critical"}),
                Some(failure),
            )
            .unwrap_err();
        assert!(matches!(error, StoreError::Io(error) if error.raw_os_error() == Some(28)));
        let JournalValidation::Valid(records) =
            validate_journal(&path, &receipt.session_id.0).unwrap()
        else {
            panic!("ENOSPC exposed an invalid canonical journal");
        };
        let committed = failure == JournalReplacementFailurePoint::AfterRenameNoSpace;
        assert_eq!(records.len(), original.len() + usize::from(committed));
        assert_eq!(
            records
                .iter()
                .filter(|r| r.body.event_kind == "storage_observed")
                .count(),
            usize::from(committed)
        );
        if !committed {
            assert_eq!(fs::read(&path).unwrap(), before);
        }
        drop(store);
        let reopened = open_store(&temp);
        assert!(matches!(
            validate_journal(&path, &receipt.session_id.0).unwrap(),
            JournalValidation::Valid(restarted) if restarted.len() == records.len()
        ));
        drop(reopened);
    }
}

fn reserve_path(temp: &TempDir) -> PathBuf {
    temp.path()
        .join("Open Scribe")
        .join(".capture-journal-reserve-v1")
}

fn valid_records(path: &Path, session_id: &str) -> Vec<JournalRecord> {
    match validate_journal(path, session_id).unwrap() {
        JournalValidation::Valid(records) => records,
        _ => panic!("journal must stay valid"),
    }
}

fn no_replacement_residue(session_directory: &Path) -> bool {
    fs::read_dir(session_directory).unwrap().all(|entry| {
        let name = entry.unwrap().file_name();
        let name = name.to_string_lossy();
        name == journal_slack::NAME || !name.starts_with(".open-scribe-journal-")
    })
}

#[test]
fn persistent_enospc_past_retry_commits_record_through_slack_before_reserve_release() {
    let temp = TempDir::new().unwrap();
    let mut store = open_store(&temp);
    let receipt = store.prepare_session(request()).unwrap();
    let session_id = receipt.session_id.0.clone();
    let session_directory = store.session_directory(&session_id).unwrap();
    let path = session_directory.join(JOURNAL_NAME);
    let slack = session_directory.join(journal_slack::NAME);
    assert_eq!(fs::metadata(&slack).unwrap().len(), journal_slack::BYTES);
    assert!(reserve_path(&temp).exists());
    let original = valid_records(&path, &session_id);

    let record = store
        .append_session_journal_inner(
            &session_id,
            "storage_observed",
            None,
            json!({"level": "critical"}),
            Some(JournalReplacementFailurePoint::PersistentCreateNoSpace),
        )
        .expect("slack must commit the record while nothing can be created");
    assert!(
        reserve_path(&temp).exists(),
        "appending must not spend the emergency reserve"
    );
    let committed = valid_records(&path, &session_id);
    assert_eq!(committed.len(), original.len() + 1);
    assert_eq!(committed.last().unwrap(), &record);
    let bytes = fs::read(&path).unwrap();
    assert_eq!(bytes.len() as u64, journal_slack::BYTES, "fill is retained");
    assert!(!slack.exists(), "the slack became the journal");
    assert!(no_replacement_residue(&session_directory));

    // The slack is spent: a second full-volume append fails closed.
    let error = store
        .append_session_journal_inner(
            &session_id,
            "storage_observed",
            None,
            json!({"level": "critical"}),
            Some(JournalReplacementFailurePoint::PersistentCreateNoSpace),
        )
        .unwrap_err();
    assert!(matches!(error, StoreError::Io(error) if error.raw_os_error() == Some(28)));
    assert_eq!(fs::read(&path).unwrap(), bytes);

    // The next ordinary replacement copies records only.
    let marker = store
        .append_session_journal(&session_id, "marker_added", None, json!({}))
        .unwrap();
    let trimmed = fs::read(&path).unwrap();
    assert!(trimmed.len() < bytes.len());
    let mut records_only = trimmed.clone();
    journal_slack::trim_fill(&mut records_only);
    assert!(!records_only.windows(2).any(|pair| pair == b"\n\n"));
    assert_eq!(
        trimmed.len() - records_only.len(),
        JOURNAL_SLOT_FILL_BYTES,
        "the replacement keeps exactly one allocated in-place slot"
    );
    assert_eq!(valid_records(&path, &session_id).last().unwrap(), &marker);
    drop(store);
    let _reopened = open_store(&temp);
    assert_eq!(valid_records(&path, &session_id).len(), original.len() + 2);
}

#[test]
fn cut_slack_write_leaves_canonical_journal_complete_and_slack_spent() {
    let temp = TempDir::new().unwrap();
    let mut store = open_store(&temp);
    let receipt = store.prepare_session(request()).unwrap();
    let session_id = receipt.session_id.0.clone();
    let session_directory = store.session_directory(&session_id).unwrap();
    let path = session_directory.join(JOURNAL_NAME);
    let before = fs::read(&path).unwrap();
    let original = valid_records(&path, &session_id);

    let error = store
        .append_session_journal_inner(
            &session_id,
            "storage_observed",
            None,
            json!({"level": "critical"}),
            Some(JournalReplacementFailurePoint::PersistentCreateThenSlackWriteNoSpace),
        )
        .unwrap_err();
    assert!(matches!(error, StoreError::Io(error) if error.raw_os_error() == Some(28)));
    assert_eq!(fs::read(&path).unwrap(), before);
    assert_eq!(valid_records(&path, &session_id), original);
    let slack = session_directory.join(journal_slack::NAME);
    assert_eq!(fs::metadata(&slack).unwrap().len(), journal_slack::BYTES);

    // Stale bytes in a spent slack are never renamed over the journal.
    let error = store
        .append_session_journal_inner(
            &session_id,
            "storage_observed",
            None,
            json!({"level": "critical"}),
            Some(JournalReplacementFailurePoint::PersistentCreateNoSpace),
        )
        .unwrap_err();
    assert!(matches!(
        error,
        StoreError::IntegrityMismatch("journal slack was already spent")
    ));
    assert_eq!(fs::read(&path).unwrap(), before);

    store
        .append_session_journal(&session_id, "marker_added", None, json!({}))
        .unwrap();
    drop(store);
    let _reopened = open_store(&temp);
    assert_eq!(valid_records(&path, &session_id).len(), original.len() + 1);
    assert!(
        slack.exists(),
        "an open session keeps its spent slack for diagnosis"
    );
}

#[test]
fn critical_storage_at_persistent_enospc_is_journaled_then_reserve_released() {
    let temp = TempDir::new().unwrap();
    let mut store = open_store(&temp);
    let session = store.prepare_session(request()).unwrap().session_id;
    let session_directory = store.session_directory(&session.0).unwrap();
    let path = session_directory.join(JOURNAL_NAME);
    store.injected_journal_failure.set(Some(
        JournalReplacementFailurePoint::PersistentCreateNoSpace,
    ));
    let detail = store
        .recorder_action(
            session.clone(),
            RecorderAction::ObserveStorage { available_bytes: 0 },
        )
        .expect("critical exhaustion must be journaled while full");
    assert_eq!(detail.storage_level, "critical");
    assert!(detail.events.iter().any(|e| e.kind == "storage_observed"));
    assert!(
        !reserve_path(&temp).exists(),
        "reserve freed after the commit"
    );
    assert!(
        session_directory.join(journal_slack::NAME).exists(),
        "the in-place slot committed the record; the slack stays unspent"
    );
    let records = valid_records(&path, &session.0);
    assert_eq!(records.last().unwrap().body.event_kind, "storage_observed");
    assert_ne!(
        store.recorder_detail(&session).unwrap().lifecycle,
        "recording"
    );

    // When even the in-place slot cannot take the record, the append fails closed,
    // the journal stays complete, and sealing still gets the reserve blocks.
    let other = store.prepare_session(request()).unwrap().session_id;
    let other_path = store
        .session_directory(&other.0)
        .unwrap()
        .join(JOURNAL_NAME);
    let before = fs::read(&other_path).unwrap();
    assert!(reserve_path(&temp).exists());
    store.injected_journal_failure.set(Some(
        JournalReplacementFailurePoint::InPlaceSlotWriteNoSpace,
    ));
    let error = store
        .recorder_action(
            other.clone(),
            RecorderAction::ObserveStorage { available_bytes: 0 },
        )
        .unwrap_err();
    assert!(matches!(error, StoreError::Io(error) if error.raw_os_error() == Some(28)));
    assert!(!reserve_path(&temp).exists());
    assert_eq!(fs::read(&other_path).unwrap(), before);
    assert!(
        valid_records(&other_path, &other.0)
            .iter()
            .all(|r| r.body.event_kind != "storage_observed")
    );
    assert_ne!(
        store.recorder_detail(&other).unwrap().lifecycle,
        "recording"
    );
}

#[test]
fn open_discards_slack_only_for_sessions_that_cannot_journal_capture() {
    let temp = TempDir::new().unwrap();
    let mut store = open_store(&temp);
    let open_session = store.prepare_session(request()).unwrap().session_id;
    let finished = store.prepare_session(request()).unwrap().session_id;
    let open_slack = store
        .session_directory(&open_session.0)
        .unwrap()
        .join(journal_slack::NAME);
    let finished_slack = store
        .session_directory(&finished.0)
        .unwrap()
        .join(journal_slack::NAME);
    store
        .connection
        .execute(
            "UPDATE sessions SET lifecycle = 'ready_for_review' WHERE id = ?1",
            [&finished.0],
        )
        .unwrap();
    let unknown = store.sessions_root.join(Uuid::now_v7().to_string());
    fs::create_dir(&unknown).unwrap();
    fs::write(unknown.join(journal_slack::NAME), b"unknown owner").unwrap();
    drop(store);
    let _reopened = open_store(&temp);
    assert_eq!(
        fs::metadata(&open_slack).unwrap().len(),
        journal_slack::BYTES
    );
    assert!(!finished_slack.exists());
    assert_eq!(
        fs::read(unknown.join(journal_slack::NAME)).unwrap(),
        b"unknown owner"
    );
}

/// APFS at ENOSPC can still hand out an empty replacement inode and only
/// refuse its data blocks (the proof volume's smallest refused write is one
/// 4 KiB block). That cut write must fall back to the slack exactly like a
/// refused create, so the critical record is durable before the reserve goes.
#[test]
fn enospc_on_replacement_write_commits_through_slack() {
    let temp = TempDir::new().unwrap();
    let mut store = open_store(&temp);
    let receipt = store.prepare_session(request()).unwrap();
    let session_id = receipt.session_id.0.clone();
    let session_directory = store.session_directory(&session_id).unwrap();
    let path = session_directory.join(JOURNAL_NAME);
    let slack = session_directory.join(journal_slack::NAME);
    let original = valid_records(&path, &session_id);

    let record = store
        .append_session_journal_inner(
            &session_id,
            "storage_observed",
            None,
            json!({"level": "critical"}),
            Some(JournalReplacementFailurePoint::PartialWriteNoSpace),
        )
        .expect("slack must commit the record after a cut replacement write");
    let committed = valid_records(&path, &session_id);
    assert_eq!(committed.len(), original.len() + 1);
    assert_eq!(committed.last().unwrap(), &record);
    assert!(!slack.exists(), "the slack became the journal");
    assert!(no_replacement_residue(&session_directory));
    assert!(
        reserve_path(&temp).exists(),
        "appending must not spend the emergency reserve"
    );
}

#[test]
fn critical_storage_after_cut_replacement_write_is_durable_before_reserve_release() {
    let temp = TempDir::new().unwrap();
    let mut store = open_store(&temp);
    let session = store.prepare_session(request()).unwrap().session_id;
    let session_directory = store.session_directory(&session.0).unwrap();
    let path = session_directory.join(JOURNAL_NAME);
    assert!(reserve_path(&temp).exists());
    store
        .injected_journal_failure
        .set(Some(JournalReplacementFailurePoint::PartialWriteNoSpace));
    let detail = store
        .recorder_action(
            session.clone(),
            RecorderAction::ObserveStorage { available_bytes: 0 },
        )
        .expect("critical exhaustion must be journaled while full");
    assert_eq!(detail.storage_level, "critical");
    assert!(!reserve_path(&temp).exists(), "reserve freed after commit");
    let records = valid_records(&path, &session.0);
    let last = records.last().unwrap();
    assert_eq!(last.body.event_kind, "storage_observed");
    assert_eq!(last.body.payload["level"], "critical");

    // A later stop is journaled after the critical record, never instead of it.
    store
        .recorder_action(
            session.clone(),
            RecorderAction::RequestStop {
                host_time: 0,
                origin: "storage".to_owned(),
            },
        )
        .unwrap();
    let kinds: Vec<_> = valid_records(&path, &session.0)
        .into_iter()
        .map(|r| (r.body.event_kind, r.body.payload["level"].clone()))
        .collect();
    let critical = kinds
        .iter()
        .position(|(k, l)| k == "storage_observed" && l == "critical")
        .unwrap();
    let stop = kinds
        .iter()
        .position(|(k, _)| k == "stop_requested")
        .unwrap();
    assert!(critical < stop);
}

#[test]
fn critical_storage_commits_in_place_when_no_new_block_can_be_written() {
    // Same entry point the app's checkStorage reaches through the uniffi
    // recorder_action passthrough (uniffi recorder.rs -> core -> store).
    let temp = TempDir::new().unwrap();
    let mut store = open_store(&temp);
    let session = store.prepare_session(request()).unwrap().session_id;
    let session_directory = store.session_directory(&session.0).unwrap();
    let path = session_directory.join(JOURNAL_NAME);
    let allocated = fs::metadata(&path).unwrap().len();
    let inode = fs::metadata(&path).unwrap().ino();
    assert!(reserve_path(&temp).exists());
    store.storage_trace.borrow_mut().clear();
    store
        .injected_journal_failure
        .set(Some(JournalReplacementFailurePoint::NewBlocksNoSpace));
    let detail = store
        .recorder_action(
            session.clone(),
            RecorderAction::ObserveStorage { available_bytes: 0 },
        )
        .expect("the allocated slot takes the critical record at ENOSPC");
    assert_eq!(detail.storage_level, "critical");
    assert_eq!(
        *store.storage_trace.borrow(),
        vec!["critical_storage_journaled", "reserve_released"],
        "the record is durable before the reserve is released"
    );
    let after = fs::metadata(&path).unwrap();
    assert_eq!(after.len(), allocated, "no byte past the allocated journal");
    assert_eq!(after.ino(), inode, "written in place, never renamed");
    assert!(no_replacement_residue(&session_directory));
    assert!(!reserve_path(&temp).exists());

    store
        .recorder_action(
            session.clone(),
            RecorderAction::RequestStop {
                host_time: 0,
                origin: "storage".to_owned(),
            },
        )
        .unwrap();
    let kinds: Vec<_> = valid_records(&path, &session.0)
        .into_iter()
        .map(|r| (r.body.event_kind, r.body.payload["level"].clone()))
        .collect();
    let critical = kinds
        .iter()
        .position(|(k, l)| k == "storage_observed" && l == "critical")
        .expect("critical storage_observed is in the canonical journal");
    let stop = kinds
        .iter()
        .position(|(k, _)| k == "stop_requested")
        .unwrap();
    assert!(critical < stop);

    // Recovery reads the same canonical journal, slot fill included.
    drop(store);
    let reopened = open_store(&temp);
    assert!(
        valid_records(&path, &session.0)
            .iter()
            .any(|r| r.body.event_kind == "storage_observed"
                && r.body.payload["level"] == "critical")
    );
    drop(reopened);
}

#[test]
fn failed_in_place_slot_write_fails_closed_without_releasing_reserve_first() {
    let temp = TempDir::new().unwrap();
    let mut store = open_store(&temp);
    let session = store.prepare_session(request()).unwrap().session_id;
    let path = store
        .session_directory(&session.0)
        .unwrap()
        .join(JOURNAL_NAME);
    let before = fs::read(&path).unwrap();
    store.storage_trace.borrow_mut().clear();
    store.injected_journal_failure.set(Some(
        JournalReplacementFailurePoint::InPlaceSlotWriteNoSpace,
    ));
    let error = store
        .recorder_action(
            session.clone(),
            RecorderAction::ObserveStorage { available_bytes: 0 },
        )
        .unwrap_err();
    assert!(matches!(error, StoreError::Io(error) if error.raw_os_error() == Some(28)));
    // The error is returned (the app shows a failed status); the reserve is
    // freed only after the definitive failure, for sealing, never before it.
    assert_eq!(*store.storage_trace.borrow(), vec!["reserve_released"]);
    assert_eq!(fs::read(&path).unwrap(), before);
}

#[test]
fn malformed_record_before_the_tail_is_still_rejected() {
    let temp = TempDir::new().unwrap();
    let mut store = open_store(&temp);
    let session = store.prepare_session(request()).unwrap().session_id;
    store
        .append_session_journal(&session.0, "marker_added", None, json!({}))
        .unwrap();
    let path = store
        .session_directory(&session.0)
        .unwrap()
        .join(JOURNAL_NAME);
    let bytes = fs::read(&path).unwrap();
    let first_newline = bytes.iter().position(|byte| *byte == b'\n').unwrap();
    let mut broken = bytes[..first_newline / 2].to_vec();
    broken.extend_from_slice(&bytes[first_newline..]);
    fs::write(&path, broken).unwrap();
    assert!(matches!(
        validate_journal(&path, &session.0).unwrap(),
        JournalValidation::Malformed
    ));
}
