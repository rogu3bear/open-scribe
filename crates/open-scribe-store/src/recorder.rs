//! Journal-owned recorder controls. All time positions use the capture clock;
//! platform adapters supply observations, never durable lifecycle decisions.
use super::storage_reserve::{RESERVE_BYTES, WARNING_BYTES, preflight_bytes};
use super::*;

#[derive(Clone, Debug)]
pub enum RecorderAction {
    BeginPause,
    CompletePause {
        host_time: u64,
    },
    PrepareResume,
    AnchorResume {
        host_time: u64,
    },
    FinishPaused,
    Marker {
        host_time: u64,
        label: String,
    },
    SelectAudio {
        kind: Option<MediaSourceKind>,
        identity: String,
        display_name: String,
    },
    ObserveStorage {
        available_bytes: u64,
    },
    /// System sleep or wake while a session is open (PRD 11.6). Journaled so
    /// the activity log shows why capture paused; it never resumes capture.
    ObserveSystemPower {
        host_time: u64,
        asleep: bool,
    },
    /// Explicit request to record the microphone again in this session.
    /// Resume alone does not send it. The failed microphone stays sealed.
    RestoreMicrophone,
    /// Drops an explicit restore that never captured a sample.
    /// Captured microphone audio stays sealed and failed.
    CancelMicrophoneRestore,
    /// The microphone stopped before it saved any audio. Another source keeps
    /// recording. This does not restore the microphone.
    RetireUnstartedMicrophone,
    /// Records the first request to end the capture, before the final seals.
    RequestStop {
        host_time: u64,
        origin: String,
    },
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct RecorderEvent {
    pub id: String,
    pub kind: RecorderEventKind,
    pub session_nanoseconds: i64,
    pub label: String,
}

#[derive(Clone, Debug)]
pub struct RecorderDetail {
    pub lifecycle: SessionLifecycle,
    pub captured_nanoseconds: i64,
    pub storage_level: StorageLevel,
    pub events: Vec<RecorderEvent>,
}

impl SessionStore {
    pub fn recorder_action(
        &mut self,
        session: SessionId,
        action: RecorderAction,
    ) -> Result<RecorderDetail, StoreError> {
        let _writer = self.write_guard()?;
        // Below the capture reserve the volume may already be at ENOSPC. Free
        // emergency blocks and journal critical storage before a full detail
        // read can spend those blocks on WAL/SHM recovery.
        if let RecorderAction::ObserveStorage { available_bytes } = &action
            && *available_bytes < RESERVE_BYTES
        {
            return self.observe_critical_storage(session, *available_bytes);
        }
        let state = self.recorder_detail(&session)?;
        let phase = state.lifecycle;
        let (kind, payload) = match action {
            RecorderAction::BeginPause => {
                if phase != SessionLifecycle::Recording {
                    return Err(StoreError::InvalidState("pause requires Recording"));
                }
                (RecorderEventKind::PauseRequested, json!({}))
            }
            RecorderAction::CompletePause { host_time } => {
                if phase != SessionLifecycle::Finalizing || self.has_active_segments(&session.0)? {
                    return Err(StoreError::InvalidState(
                        "pause awaits drained, sealed sources",
                    ));
                }
                self.map_capture_time(&session.0, host_time)?;
                let last_sample: i64 = self.connection.query_row(
                    "SELECT COALESCE(MAX(json_extract(payload_json, '$.final_sample_host_time')), 0)
                     FROM session_events WHERE session_id = ?1 AND event_kind = 'segment_sealed'",
                    [&session.0], |row| row.get(0),
                )?;
                if i128::from(host_time) < i128::from(last_sample) {
                    return Err(StoreError::InvalidRequest("pause precedes drained media"));
                }
                (
                    RecorderEventKind::CapturePaused,
                    json!({"host_time": host_time, "session_nanoseconds": state.captured_nanoseconds}),
                )
            }
            RecorderAction::PrepareResume => {
                if phase != SessionLifecycle::Paused {
                    return Err(StoreError::InvalidState("resume requires Paused"));
                }
                self.require_storage_headroom(&session.0)?;
                (
                    RecorderEventKind::ResumeRequested,
                    json!({"session_nanoseconds": state.captured_nanoseconds}),
                )
            }
            RecorderAction::AnchorResume { host_time } => {
                if phase != SessionLifecycle::Preparing
                    || self
                        .latest_capture_boundary(&session.0)?
                        .as_ref()
                        .map(|(kind, _)| *kind)
                        != Some(RecorderEventKind::ResumeRequested)
                {
                    return Err(StoreError::InvalidState("resume was not requested"));
                }
                let pause = self
                    .latest_recorder_payload(&session.0, RecorderEventKind::CapturePaused)?
                    .ok_or(StoreError::InvalidState("pause boundary is missing"))?;
                if host_time <= payload_u64(&pause, "host_time")? {
                    return Err(StoreError::InvalidRequest(
                        "resume host clock precedes pause",
                    ));
                }
                self.map_capture_time(&session.0, host_time)?;
                (
                    RecorderEventKind::CaptureResumed,
                    json!({"host_time": host_time, "session_nanoseconds": payload_i64(&pause, "session_nanoseconds")?}),
                )
            }
            RecorderAction::FinishPaused => {
                if phase != SessionLifecycle::Paused || self.has_active_segments(&session.0)? {
                    return Err(StoreError::InvalidState(
                        "paused finalization requires sealed sources",
                    ));
                }
                (
                    RecorderEventKind::PausedSessionFinalized,
                    json!({"session_nanoseconds": state.captured_nanoseconds}),
                )
            }
            RecorderAction::RestoreMicrophone => {
                if !matches!(
                    phase,
                    SessionLifecycle::Recording | SessionLifecycle::Paused
                ) {
                    return Err(StoreError::InvalidState(
                        "microphone restore requires an open recording",
                    ));
                }
                // A retry replaces an attempt that never captured. Audio that
                // already landed stays on its source.
                self.gap_unstarted_microphone_segments(&session.0)?;
                if !self.microphone_is_retired_for_restore(&session.0)? {
                    return Err(StoreError::InvalidState(
                        "microphone restore requires a retired microphone",
                    ));
                }
                if !self.another_source_continues(&session.0)? {
                    return Err(StoreError::InvalidState(
                        "microphone restore requires another source in this recording",
                    ));
                }
                (
                    RecorderEventKind::MicrophoneRestoreRequested,
                    json!({"label": "Reconnect microphone", "session_nanoseconds": state.captured_nanoseconds}),
                )
            }
            RecorderAction::CancelMicrophoneRestore => {
                if !matches!(
                    phase,
                    SessionLifecycle::Recording
                        | SessionLifecycle::Paused
                        | SessionLifecycle::Preparing
                ) {
                    return Err(StoreError::InvalidState(
                        "microphone restore cancellation requires an open recording",
                    ));
                }
                if self.microphone_is_capturing(&session.0)? {
                    return Err(StoreError::InvalidState(
                        "microphone restore already captured audio",
                    ));
                }
                let gapped = self.gap_unstarted_microphone_segments(&session.0)?;
                let lifecycle = self.microphone_required_lifecycle(&session.0)?;
                if gapped == 0
                    && !matches!(
                        lifecycle,
                        SourceLifecycle::Required
                            | SourceLifecycle::Opening
                            | SourceLifecycle::Open
                    )
                {
                    return Ok(state);
                }
                (
                    RecorderEventKind::MicrophoneRestoreCancelled,
                    json!({"label": "Microphone reconnect cancelled", "session_nanoseconds": state.captured_nanoseconds}),
                )
            }
            RecorderAction::RetireUnstartedMicrophone => {
                if !matches!(
                    phase,
                    SessionLifecycle::Preparing | SessionLifecycle::Recording
                ) {
                    return Err(StoreError::InvalidState(
                        "an unstarted microphone can be retired only while capture is open",
                    ));
                }
                let other_capturing: bool = self.connection.query_row(
                    "SELECT EXISTS(SELECT 1 FROM required_sources
                     WHERE session_id = ?1 AND kind != 'microphone' AND lifecycle = 'capturing')",
                    [&session.0],
                    |row| row.get(0),
                )?;
                if !other_capturing {
                    return Err(StoreError::InvalidState(
                        "retiring an unstarted microphone requires another capturing source",
                    ));
                }
                let gapped = self.gap_unstarted_microphone_segments(&session.0)?;
                if gapped == 0 {
                    return Err(StoreError::InvalidState(
                        "microphone already has captured audio",
                    ));
                }
                (
                    RecorderEventKind::MicrophoneRetiredUnstarted,
                    json!({"label": "Microphone stopped", "session_nanoseconds": state.captured_nanoseconds}),
                )
            }
            RecorderAction::Marker { host_time, label } => {
                if !matches!(
                    phase,
                    SessionLifecycle::Recording | SessionLifecycle::Paused
                ) || label.len() > 512
                    || label.contains('\0')
                {
                    return Err(StoreError::InvalidRequest(
                        "marker requires capture or pause and a bounded label",
                    ));
                }
                let position = if phase == SessionLifecycle::Paused {
                    state.captured_nanoseconds
                } else {
                    self.map_capture_time(&session.0, host_time)?
                };
                (
                    RecorderEventKind::MarkerAdded,
                    json!({"marker_id": Uuid::now_v7().to_string(), "label": label, "host_time": host_time, "session_nanoseconds": position.max(0)}),
                )
            }
            RecorderAction::SelectAudio {
                kind,
                identity,
                display_name,
            } => {
                if !matches!(
                    phase,
                    SessionLifecycle::Preparing | SessionLifecycle::Paused
                ) || self.has_active_segments(&session.0)?
                {
                    return Err(StoreError::InvalidState(
                        "source changes require an idle boundary",
                    ));
                }
                if identity.is_empty()
                    || identity.len() > 512
                    || display_name.is_empty()
                    || display_name.len() > 512
                    || kind == Some(MediaSourceKind::Microphone)
                {
                    return Err(StoreError::InvalidRequest("invalid selected audio scope"));
                }
                // The next span must hold a source that can still capture; a
                // retired microphone alone would resume nothing.
                let microphone_available: bool = self.connection.query_row(
                    "SELECT EXISTS(SELECT 1 FROM required_sources
                     WHERE session_id = ?1 AND kind = 'microphone' AND lifecycle != 'failed')",
                    [&session.0],
                    |row| row.get(0),
                )?;
                if kind.is_none() && !microphone_available {
                    return Err(StoreError::InvalidState(
                        "the selected scope has no source that can capture",
                    ));
                }
                // A scope change is never identity-continuous: every planned
                // non-microphone source ends and the selected kind, if any, is
                // added for the next span (ADR 0005, source and failure behavior).
                let ended: Vec<String> = {
                    let mut query = self.connection.prepare(
                        "SELECT kind FROM required_sources
                         WHERE session_id = ?1 AND kind != 'microphone' ORDER BY kind",
                    )?;
                    query
                        .query_map([&session.0], |row| row.get::<_, String>(0))?
                        .collect::<Result<_, _>>()?
                };
                let added: Vec<&str> = kind.map(MediaSourceKind::as_str).into_iter().collect();
                (
                    RecorderEventKind::SourceScopeSelected,
                    json!({"audio_kind": kind.map(MediaSourceKind::as_str), "identity": identity, "label": display_name, "session_nanoseconds": state.captured_nanoseconds, "ended": ended, "added": added}),
                )
            }
            RecorderAction::ObserveStorage { available_bytes } => {
                let preflight_bytes = preflight_bytes(self.required_source_kinds(&session.0)?);
                let critical = available_bytes < RESERVE_BYTES
                    || (matches!(
                        phase,
                        SessionLifecycle::Preparing | SessionLifecycle::Paused
                    ) && available_bytes < preflight_bytes);
                let level = if critical {
                    // Preflight-critical (preparing/paused) can still have
                    // available_bytes >= RESERVE_BYTES; free emergency blocks
                    // before the journal replacement needs to allocate.
                    self.release_storage_reserve()?;
                    StorageLevel::Critical
                } else if available_bytes < WARNING_BYTES {
                    StorageLevel::Warning
                } else {
                    StorageLevel::Normal
                };
                if self.latest_storage_level(&session.0)? == level {
                    return Ok(state);
                }
                (
                    RecorderEventKind::StorageObserved,
                    json!({"level": level.as_str(), "available_bytes": available_bytes, "reserve_bytes": RESERVE_BYTES, "warning_bytes": WARNING_BYTES, "preflight_bytes": preflight_bytes, "session_nanoseconds": state.captured_nanoseconds}),
                )
            }
            RecorderAction::ObserveSystemPower { host_time, asleep } => {
                if !phase.is_open_capture() {
                    return Err(StoreError::InvalidState(
                        "power changes are journaled only for an open session",
                    ));
                }
                // The log entry must not depend on the clock: an unmappable
                // host time falls back to the last sealed position.
                let position = if phase == SessionLifecycle::Recording {
                    self.map_capture_time(&session.0, host_time)
                        .unwrap_or(state.captured_nanoseconds)
                } else {
                    state.captured_nanoseconds
                };
                (
                    if asleep {
                        RecorderEventKind::SystemSleepObserved
                    } else {
                        RecorderEventKind::SystemWakeObserved
                    },
                    json!({"host_time": host_time, "session_nanoseconds": position.max(0)}),
                )
            }
            RecorderAction::RequestStop { host_time, origin } => {
                if !matches!(
                    phase,
                    SessionLifecycle::Preparing
                        | SessionLifecycle::Recording
                        | SessionLifecycle::Paused
                ) {
                    return Err(StoreError::InvalidState(
                        "a stop is requested only for an open session",
                    ));
                }
                if !matches!(
                    origin.as_str(),
                    "user"
                        | "app_terminate"
                        | "storage"
                        | "source_stopped"
                        | "system_sleep"
                        | "proof"
                ) {
                    return Err(StoreError::InvalidRequest("unsupported stop origin"));
                }
                let kind = RecorderEventKind::StopRequested;
                if state.events.iter().any(|event| event.kind == kind) {
                    return Ok(state);
                }
                let position = if phase == SessionLifecycle::Recording {
                    self.map_capture_time(&session.0, host_time)
                        .unwrap_or(state.captured_nanoseconds)
                } else {
                    state.captured_nanoseconds
                };
                (
                    kind,
                    json!({"origin": origin, "host_time": host_time, "session_nanoseconds": position.max(0)}),
                )
            }
        };
        let record = if kind == RecorderEventKind::StopRequested {
            self.append_session_journal_once(&session.0, kind.as_str(), payload)?
        } else {
            self.append_session_journal(&session.0, kind.as_str(), None, payload)?
        };
        self.project_recorder_event(&session.0, &record, true)?;
        self.recorder_detail(&session)
    }

    /// Journals a critical `storage_observed` while the volume is still full.
    /// Releases the emergency reserve, performs only the queries required for
    /// the payload, then appends to the activity journal before a full detail
    /// projection can spend the freed blocks.
    fn observe_critical_storage(
        &mut self,
        session: SessionId,
        available_bytes: u64,
    ) -> Result<RecorderDetail, StoreError> {
        self.release_storage_reserve()?;
        let preflight_bytes = preflight_bytes(self.required_source_kinds(&session.0)?);
        if self.latest_storage_level(&session.0)? == StorageLevel::Critical {
            return self.recorder_detail(&session);
        }
        let captured_nanoseconds: i64 = self.connection.query_row(
            "SELECT COALESCE(MAX(mapped_start_ns + sample_count * 1000000000 / ?2), 0)
             FROM segments WHERE session_id = ?1 AND lifecycle = 'sealed'",
            params![session.0, MEDIA_SAMPLE_RATE_HZ],
            |row| row.get(0),
        )?;
        let payload = json!({
            "level": StorageLevel::Critical.as_str(),
            "available_bytes": available_bytes,
            "reserve_bytes": RESERVE_BYTES,
            "warning_bytes": WARNING_BYTES,
            "preflight_bytes": preflight_bytes,
            "session_nanoseconds": captured_nanoseconds,
        });
        let record = self.append_session_journal(
            &session.0,
            RecorderEventKind::StorageObserved.as_str(),
            None,
            payload,
        )?;
        self.project_recorder_event(&session.0, &record, true)?;
        self.recorder_detail(&session)
    }

    pub fn recorder_detail(&self, session: &SessionId) -> Result<RecorderDetail, StoreError> {
        let lifecycle = SessionLifecycle::parse(&self.connection.query_row::<String, _, _>(
            "SELECT lifecycle FROM sessions WHERE id = ?1",
            [&session.0],
            |r| r.get(0),
        )?)?;
        let captured_nanoseconds: i64 = self.connection.query_row(
            "SELECT COALESCE(MAX(mapped_start_ns + sample_count * 1000000000 / ?2), 0) FROM segments WHERE session_id = ?1 AND lifecycle = 'sealed'", params![session.0, MEDIA_SAMPLE_RATE_HZ], |r| r.get(0))?;
        let mut statement = self.connection.prepare(concat!(
            "SELECT id, event_kind, session_nanoseconds, payload_json FROM session_events
             WHERE session_id = ?1 AND event_kind IN ",
            recorder_detail_kinds_sql!(),
            " ORDER BY sequence"
        ))?;
        let events = statement
            .query_map([&session.0], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, String>(3)?,
                ))
            })?
            .map(|r| {
                let (id, kind, session_nanoseconds, payload) = r?;
                let kind = RecorderEventKind::parse(&kind)?;
                let payload: Value = serde_json::from_str(&payload)?;
                if kind == RecorderEventKind::SourceFailed {
                    return self.source_failure_event(&session.0, id, &payload);
                }
                let label = payload
                    .get("label")
                    .or_else(|| payload.get("level"))
                    .or_else(|| payload.get("origin"))
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                Ok(RecorderEvent {
                    id,
                    kind,
                    session_nanoseconds,
                    label,
                })
            })
            .collect::<Result<_, StoreError>>()?;
        let storage_level = self.latest_storage_level(&session.0)?;
        Ok(RecorderDetail {
            lifecycle,
            captured_nanoseconds,
            storage_level,
            events,
        })
    }

    /// A failure journals no capture position; the failed source stopped
    /// contributing at its last sealed sample.
    fn source_failure_event(
        &self,
        session: &str,
        id: String,
        payload: &Value,
    ) -> Result<RecorderEvent, StoreError> {
        let source_id = payload_string(payload, "source_id")?;
        let (display_name, session_nanoseconds): (Option<String>, i64) = self.connection.query_row(
            "SELECT sources.display_name,
                    COALESCE(MAX(segments.mapped_start_ns + segments.sample_count * 1000000000 / ?3), 0)
             FROM sources
             LEFT JOIN tracks ON tracks.source_id = sources.id
             LEFT JOIN segments ON segments.track_id = tracks.id AND segments.lifecycle = 'sealed'
             WHERE sources.session_id = ?1 AND sources.id = ?2",
            params![session, source_id, MEDIA_SAMPLE_RATE_HZ],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        let label = match display_name {
            Some(name) => name,
            None => payload_string(payload, "source_kind")?.to_owned(),
        };
        Ok(RecorderEvent {
            id,
            kind: RecorderEventKind::SourceFailed,
            session_nanoseconds,
            label,
        })
    }

    pub(super) fn latest_recorder_payload(
        &self,
        session: &str,
        kind: RecorderEventKind,
    ) -> Result<Option<Value>, StoreError> {
        let mut query = self.connection.prepare("SELECT payload_json FROM session_events WHERE session_id = ?1 AND event_kind = ?2 ORDER BY sequence DESC LIMIT 1")?;
        let mut rows = query.query(params![session, kind.as_str()])?;
        rows.next()?
            .map(|r| -> Result<_, StoreError> {
                Ok(serde_json::from_str(&r.get::<_, String>(0)?)?)
            })
            .transpose()
    }

    /// The level of the latest `storage_observed`; `Unchecked` before any.
    pub(super) fn latest_storage_level(&self, session: &str) -> Result<StorageLevel, StoreError> {
        self.latest_recorder_payload(session, RecorderEventKind::StorageObserved)?
            .as_ref()
            .and_then(|payload| payload.get("level"))
            .and_then(Value::as_str)
            .map_or(Ok(StorageLevel::Unchecked), StorageLevel::parse)
    }

    pub(super) fn has_active_segments(&self, session: &str) -> Result<bool, StoreError> {
        Ok(self.connection.query_row(
            concat!(
                "SELECT EXISTS(SELECT 1 FROM segments WHERE session_id = ?1 AND lifecycle IN ",
                active_media_sql!(),
                ")"
            ),
            [session],
            |r| r.get(0),
        )?)
    }

    fn latest_capture_boundary(
        &self,
        session: &str,
    ) -> Result<Option<(RecorderEventKind, Value)>, StoreError> {
        let mut query = self.connection.prepare(
            "SELECT event_kind, payload_json FROM session_events WHERE session_id = ?1
             AND event_kind IN ('capture_paused', 'resume_requested', 'capture_resumed')
             ORDER BY sequence DESC LIMIT 1",
        )?;
        let mut rows = query.query([session])?;
        rows.next()?
            .map(|row| -> Result<_, StoreError> {
                Ok((
                    RecorderEventKind::parse(&row.get::<_, String>(0)?)?,
                    serde_json::from_str(&row.get::<_, String>(1)?)?,
                ))
            })
            .transpose()
    }

    /// Old callbacks and unanchored capture cannot populate a resumed segment.
    /// Historical segments still map through their original capture interval.
    pub(super) fn require_resumed_sample(
        &self,
        session: &str,
        host: u64,
    ) -> Result<(), StoreError> {
        if let Some((kind, payload)) = self.latest_capture_boundary(session)?
            && (kind != RecorderEventKind::CaptureResumed
                || host < payload_u64(&payload, "host_time")?)
        {
            return Err(StoreError::InvalidState(
                "sample precedes the resume boundary",
            ));
        }
        Ok(())
    }

    /// Live restore may open a new microphone while the session stays Recording.
    /// The failed microphone row stays failed. Another source must still be capturing.
    pub(super) fn microphone_restore_is_open(&self, session: &str) -> Result<bool, StoreError> {
        Ok(self.connection.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM required_sources
                WHERE session_id = ?1 AND kind = 'microphone' AND lifecycle = 'required'
             ) AND EXISTS(
                SELECT 1 FROM required_sources
                WHERE session_id = ?1 AND kind != 'microphone' AND lifecycle = 'capturing'
             )",
            [session],
            |row| row.get(0),
        )?)
    }

    fn microphone_required_lifecycle(&self, session: &str) -> Result<SourceLifecycle, StoreError> {
        let lifecycle: String = self
            .connection
            .query_row(
                "SELECT lifecycle FROM required_sources
                 WHERE session_id = ?1 AND kind = 'microphone'",
                [session],
                |row| row.get(0),
            )
            .map_err(missing_row("microphone is not part of this recording"))?;
        SourceLifecycle::parse(&lifecycle)
    }

    fn microphone_is_capturing(&self, session: &str) -> Result<bool, StoreError> {
        Ok(self.connection.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM sources
                WHERE session_id = ?1 AND kind = 'microphone' AND lifecycle = 'capturing')",
            [session],
            |row| row.get(0),
        )?)
    }

    fn another_source_continues(&self, session: &str) -> Result<bool, StoreError> {
        Ok(self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM required_sources
             WHERE session_id = ?1 AND kind != 'microphone' AND lifecycle != 'failed')",
            [session],
            |row| row.get(0),
        )?)
    }

    /// Failed, or a restore that was requested and has not opened a live source.
    fn microphone_is_retired_for_restore(&self, session: &str) -> Result<bool, StoreError> {
        Ok(self.connection.query_row(
            concat!(
                "SELECT EXISTS(SELECT 1 FROM required_sources
             WHERE session_id = ?1 AND kind = 'microphone'
               AND lifecycle IN ('failed', 'required'))
             AND NOT EXISTS(SELECT 1 FROM sources
             WHERE session_id = ?1 AND kind = 'microphone'
               AND lifecycle IN ",
                active_media_sql!(),
                ")"
            ),
            [session],
            |row| row.get(0),
        )?)
    }

    /// This recovery step leaves an already-capturing microphone alone.
    fn gap_unstarted_microphone_segments(&mut self, session: &str) -> Result<usize, StoreError> {
        if self.microphone_is_capturing(session)? {
            return Ok(0);
        }
        let segments: Vec<(String, String, String, String)> = {
            let mut query = self.connection.prepare(
                "SELECT segments.id, segments.track_id, segments.relative_path, sources.id
                 FROM segments
                 JOIN tracks ON tracks.id = segments.track_id
                 JOIN sources ON sources.id = tracks.source_id
                 WHERE segments.session_id = ?1
                   AND sources.kind = 'microphone'
                   AND sources.lifecycle IN ('opening', 'open')
                   AND segments.lifecycle IN ('opening', 'open')
                   AND segments.original_start IS NULL",
            )?;
            let rows = query.query_map([session], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                ))
            })?;
            rows.collect::<Result<Vec<_>, _>>()?
        };
        for (segment, track, path, source) in &segments {
            let payload = json!({
                "segment_id": segment,
                "track_id": track,
                "relative_path": path,
                "reason": "microphone_restore_unstarted",
                "media_preserved": true,
            });
            let record =
                self.append_session_journal(session, "segment_capture_gap", Some(path), payload)?;
            let now = wall_time_milliseconds();
            let tx = self.connection.transaction()?;
            let changed = tx.execute(
                "UPDATE segments SET lifecycle = 'gap', recovery_state = 'gap'
                 WHERE id = ?1 AND session_id = ?2
                   AND lifecycle IN ('opening', 'open') AND original_start IS NULL",
                params![segment, session],
            )?;
            if changed != 1 {
                return Err(StoreError::InvalidState(
                    "unstarted microphone segment changed before it could be retired",
                ));
            }
            tx.execute(
                "UPDATE tracks SET lifecycle = 'failed'
                 WHERE id = ?1 AND session_id = ?2 AND lifecycle IN ('opening', 'open')",
                params![track, session],
            )?;
            tx.execute(
                "UPDATE sources SET lifecycle = 'failed'
                 WHERE id = ?1 AND session_id = ?2 AND lifecycle IN ('opening', 'open')",
                params![source, session],
            )?;
            tx.execute(
                concat!(
                    "UPDATE sessions SET health = 'degraded',
                     media_files_open = EXISTS(
                         SELECT 1 FROM segments
                         WHERE session_id = ?1
                           AND lifecycle IN ",
                    active_media_sql!(),
                    "),
                     updated_at_ms = ?2
                 WHERE id = ?1"
                ),
                params![session, now],
            )?;
            insert_journaled_event(&tx, &record, "segment_capture_gap")?;
            tx.commit()?;
        }
        if !segments.is_empty() {
            self.connection.execute(
                concat!(
                    "UPDATE required_sources SET lifecycle = 'failed'
                 WHERE session_id = ?1 AND kind = 'microphone'
                   AND lifecycle IN ('required', 'opening', 'open')
                   AND NOT EXISTS(
                     SELECT 1 FROM sources
                     WHERE session_id = ?1 AND kind = 'microphone'
                       AND lifecycle IN ",
                    active_media_sql!(),
                    ")"
                ),
                [session],
            )?;
        }
        Ok(segments.len())
    }

    pub(super) fn require_storage_headroom(&self, session: &str) -> Result<(), StoreError> {
        if self.latest_storage_level(session)? == StorageLevel::Critical {
            return Err(StoreError::InvalidState(
                "storage reserve prohibits opening media",
            ));
        }
        Ok(())
    }

    pub(super) fn map_resumed_time(
        &self,
        session: &str,
        clock: CaptureClock,
        host: u64,
    ) -> Result<i64, StoreError> {
        let mut query = self.connection.prepare("SELECT payload_json FROM session_events WHERE session_id = ?1 AND event_kind = 'capture_resumed' ORDER BY sequence DESC")?;
        for row in query.query_map([session], |r| r.get::<_, String>(0))? {
            let p: Value = serde_json::from_str(&row?)?;
            let resume = payload_u64(&p, "host_time")?;
            if host >= resume {
                return payload_i64(&p, "session_nanoseconds")?
                    .checked_add(
                        clock
                            .map(host)?
                            .checked_sub(clock.map(resume)?)
                            .ok_or(StoreError::IntegrityMismatch("resume duration overflow"))?,
                    )
                    .ok_or(StoreError::IntegrityMismatch("resume timeline overflow"));
            }
        }
        clock.map(host)
    }

    pub(super) fn reconcile_recorder_events(
        &mut self,
        session: &str,
        records: &[JournalRecord],
    ) -> Result<(), StoreError> {
        let _writer = self.write_guard()?;
        for record in records {
            let Ok(kind) = RecorderEventKind::parse(&record.body.event_kind) else {
                continue;
            };
            if !kind.is_recorder_journaled() {
                continue;
            }
            // Replay projects the event without moving the lifecycle: the row
            // already holds whatever later actions produced. The one exception
            // is a finished pause, which nothing can follow, so its lifecycle
            // effect is replayed exactly as the live action applied it.
            let apply_lifecycle = kind == RecorderEventKind::PausedSessionFinalized;
            self.project_recorder_event(session, record, apply_lifecycle)?;
        }
        Ok(())
    }

    fn project_recorder_event(
        &mut self,
        session: &str,
        record: &JournalRecord,
        apply_lifecycle: bool,
    ) -> Result<(), StoreError> {
        let present: bool = self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM session_events WHERE id = ?1)",
            [&record.body.event_id],
            |r| r.get(0),
        )?;
        if present {
            return Ok(());
        }
        let kind = RecorderEventKind::parse(&record.body.event_kind)?;
        let p = &record.body.payload;
        let tx = self.connection.transaction()?;
        if apply_lifecycle && let Some(phase) = kind.lifecycle_effect() {
            tx.execute(
                "UPDATE sessions SET lifecycle = ?2, updated_at_ms = ?3 WHERE id = ?1",
                params![session, phase.as_str(), record.body.wall_time_milliseconds],
            )?;
        }
        if kind == RecorderEventKind::MarkerAdded {
            tx.execute("INSERT OR IGNORE INTO markers(id, schema_version, session_id, session_nanoseconds, label) VALUES(?1, ?2, ?3, ?4, ?5)", params![payload_string(p, "marker_id")?, SCHEMA_VERSION, session, payload_i64(p, "session_nanoseconds")?, payload_string(p, "label")?])?;
        }
        if kind == RecorderEventKind::MicrophoneRestoreRequested {
            // The sealed failure stays. The next microphone authorization is a
            // new source, and only an explicit restore makes that kind required.
            // `required` is accepted so a retry of an attempt that never opened
            // media does not get stuck.
            tx.execute(
                "UPDATE required_sources SET lifecycle = 'required'
                 WHERE session_id = ?1 AND kind = 'microphone'
                   AND lifecycle IN ('failed', 'required')",
                [session],
            )?;
        }
        if matches!(
            kind,
            RecorderEventKind::MicrophoneRestoreCancelled
                | RecorderEventKind::MicrophoneRetiredUnstarted
        ) {
            tx.execute(
                "UPDATE required_sources SET lifecycle = 'failed'
                 WHERE session_id = ?1 AND kind = 'microphone'
                   AND lifecycle IN ('required', 'opening', 'open', 'failed')",
                [session],
            )?;
        }
        if kind == RecorderEventKind::SourceScopeSelected {
            // A failed source is already retired; its failure evidence stays projected.
            tx.execute("UPDATE sources SET lifecycle = 'ended' WHERE session_id = ?1 AND kind != 'microphone' AND lifecycle != 'failed'", [session])?;
            tx.execute(
                "DELETE FROM required_sources WHERE session_id = ?1 AND kind != 'microphone'",
                [session],
            )?;
            if let Some(audio_kind) = p.get("audio_kind").and_then(Value::as_str) {
                parse_source_kind(audio_kind)?;
                tx.execute("INSERT INTO required_sources(session_id, schema_version, kind, lifecycle) VALUES(?1, ?2, ?3, 'required')", params![session, SCHEMA_VERSION, audio_kind])?;
            }
        }
        if kind == RecorderEventKind::StorageObserved
            && p.get("level").and_then(Value::as_str) != Some(StorageLevel::Normal.as_str())
        {
            tx.execute(
                "UPDATE sessions SET health = 'degraded' WHERE id = ?1",
                [session],
            )?;
        }
        insert_journaled_event(&tx, record, kind.as_str())?;
        tx.commit()?;
        Ok(())
    }
}
