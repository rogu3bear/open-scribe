use super::*;

#[test]
fn enospc_append_preserves_complete_canonical_journal_without_replay() {
    for failure in [
        JournalReplacementFailurePoint::PartialWriteNoSpace,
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

#[test]
fn single_and_batched_journal_appends_preserve_the_same_event_times_as_their_projections() {
    let temp = TempDir::new().unwrap();
    let mut store = open_store(&temp);
    let session = store.prepare_session(request()).unwrap().session_id;
    let single = store
        .append_session_journal(
            &session.0,
            "first_sample_captured",
            None,
            json!({"first_sample_session_nanoseconds": 37}),
        )
        .unwrap();
    let batch = store
        .append_session_journal_batch(
            &session.0,
            vec![
                (
                    "first_sample_captured",
                    None,
                    json!({"first_sample_session_nanoseconds": 71}),
                ),
                (
                    "marker_added",
                    None,
                    json!({"session_nanoseconds": 83, "first_sample_session_nanoseconds": 91}),
                ),
            ],
        )
        .unwrap();

    let journal = store
        .session_directory(&session.0)
        .unwrap()
        .join(JOURNAL_NAME);
    let JournalValidation::Valid(records) = validate_journal(&journal, &session.0).unwrap() else {
        panic!("mixed appends must retain a valid journal chain");
    };
    for (record, expected) in [(&single, 37), (&batch[0], 71), (&batch[1], 83)] {
        let durable = records
            .iter()
            .find(|entry| entry.body.event_id == record.body.event_id)
            .unwrap();
        insert_journaled_event(&store.connection, durable, &durable.body.event_kind).unwrap();
        let projected: i64 = store
            .connection
            .query_row(
                "SELECT session_nanoseconds FROM session_events WHERE id = ?1",
                [&durable.body.event_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(
            (durable.body.session_nanoseconds, projected),
            (expected, expected)
        );
    }
}
