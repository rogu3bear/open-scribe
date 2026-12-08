use super::*;

fn request(host_time: u64, origin: &str) -> RecorderAction {
    RecorderAction::RequestStop {
        host_time,
        origin: origin.to_owned(),
    }
}

#[test]
fn first_stop_request_survives_duplicate_and_precedes_final_seals() {
    let temp = TempDir::new().unwrap();
    let mut store = SessionStore::open(temp.path()).unwrap();
    let (session, sources) = recording_pair(&mut store);
    let detail = store
        .recorder_action(session.clone(), request(500_000_001, "app_terminate"))
        .unwrap();
    assert_eq!(detail.lifecycle, SessionLifecycle::Recording);
    let recorded = detail.events.last().unwrap();
    assert_eq!(recorded.kind, RecorderEventKind::StopRequested);
    assert_eq!(recorded.label, "app_terminate");
    assert_eq!(recorded.session_nanoseconds, 500_000_000);

    let duplicate = store
        .recorder_action(session.clone(), request(600_000_001, "user"))
        .unwrap();
    assert_eq!(duplicate.events, detail.events);
    for source in &sources {
        seal(&mut store, source, 1_000_000_001, 48_000);
    }
    drop(store);

    let mut store = SessionStore::open(temp.path()).unwrap();
    let reopened = store.recorder_detail(&session).unwrap();
    assert_eq!(reopened.lifecycle, SessionLifecycle::ReadyForReview);
    assert_eq!(
        reopened
            .events
            .iter()
            .find(|event| event.kind == RecorderEventKind::StopRequested),
        Some(recorded)
    );
    assert!(matches!(
        store.recorder_action(session.clone(), request(1_000_000_001, "user")),
        Err(StoreError::InvalidState(_))
    ));

    let records = journal_records(&store, &session);
    let kinds: Vec<_> = records
        .iter()
        .map(|record| record.body.event_kind.as_str())
        .collect();
    let stop = kinds
        .iter()
        .position(|kind| *kind == "stop_requested")
        .unwrap();
    let first_seal = kinds
        .iter()
        .position(|kind| *kind == "segment_sealed")
        .unwrap();
    assert!(stop < first_seal, "{kinds:?}");
    assert_eq!(
        kinds
            .iter()
            .filter(|kind| **kind == "stop_requested")
            .count(),
        1
    );
    assert_eq!(records[stop].body.payload["host_time"], 500_000_001_u64);
}

#[test]
fn stop_retry_projects_the_existing_journal_before_finishing_a_pause() {
    let temp = TempDir::new().unwrap();
    let mut store = SessionStore::open(temp.path()).unwrap();
    let (session, _) = paused_pair(&mut store);
    let too_long = "x".repeat(65);
    for origin in [
        "",
        "unknown_reason",
        "App Quit",
        "user\n",
        too_long.as_str(),
    ] {
        assert!(matches!(
            store.recorder_action(session.clone(), request(3_000_000_001, origin)),
            Err(StoreError::InvalidRequest(_))
        ));
    }
    assert!(
        !journal_records(&store, &session)
            .iter()
            .any(|record| record.body.event_kind == "stop_requested")
    );

    store
        .connection
        .execute_batch(
            "CREATE TEMP TRIGGER reject_stop_projection BEFORE INSERT ON session_events
         WHEN NEW.event_kind = 'stop_requested'
         BEGIN SELECT RAISE(ABORT, 'simulated projection failure'); END;",
        )
        .unwrap();
    assert!(
        store
            .recorder_action(session.clone(), request(3_000_000_001, "storage"))
            .is_err()
    );
    let journaled = journal_records(&store, &session).pop().unwrap();
    assert_eq!(journaled.body.event_kind, "stop_requested");
    store
        .connection
        .execute_batch("DROP TRIGGER reject_stop_projection")
        .unwrap();

    let detail = store
        .recorder_action(session.clone(), request(4_000_000_001, "app_terminate"))
        .unwrap();
    let recorded = detail.events.last().unwrap();
    assert_eq!(detail.lifecycle, SessionLifecycle::Paused);
    assert_eq!(recorded.id, journaled.body.event_id);
    assert_eq!(recorded.session_nanoseconds, 1_000_000_000);
    assert_eq!(recorded.label, "storage");
    let saved = store
        .recorder_action(session.clone(), RecorderAction::FinishPaused)
        .unwrap();
    assert_eq!(saved.lifecycle, SessionLifecycle::ReadyForReview);
    let records = journal_records(&store, &session);
    assert_eq!(
        records[records.len() - 2].body.event_id,
        journaled.body.event_id
    );
    assert_eq!(
        records.last().unwrap().body.event_kind,
        "paused_session_finalized"
    );
}
