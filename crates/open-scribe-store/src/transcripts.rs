//! Derived transcript storage (ADR 0009).
//!
//! Verbatim machine output is interpretation, never media authority. A final
//! run reads sealed media. A live draft window is admitted while recording is
//! still open and does not read that media. Every chunk commits on its own. A
//! complete chunk, a finished run, and a revision's segments are immutable. A
//! Draft revision stays Draft: final text is a new revision, and the only
//! revision update is marking an overlapping Draft row `superseded`. Retry and
//! replacement create new runs, and a session track's selected revision
//! changes only when a final replacement has completed. Draft rows are not
//! selected and are not indexed.
//! Session deletion retains a tombstone and explicitly purges derived data,
//! including the search projection, which has no foreign keys.

use super::transcript_review::reindex_session_search;
use super::{
    SessionLifecycle, SessionStore, StoreError, TranscriptFinality, TranscriptionFailureClass,
    TranscriptionRunState, lowercase_hex, wall_time_milliseconds,
};
use open_scribe_types::SessionId;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use sha2::{Digest, Sha256};
use uuid::Uuid;

/// Class A run ids (complete chunks → finalize) and Class B (run_id, session_id) orphans.
type RunningTranscriptionOrphanClasses = (Vec<String>, Vec<(String, String)>);

enum RevisionCommit<'a> {
    Draft,
    Final(super::TranscriptSelectionPolicy),
    Admitted {
        token: &'a str,
        input_digest: &'a str,
    },
}

pub const TRANSCRIPT_SCHEMA_VERSION: i64 = 1;
/// ADR 0009's longest provisional window. A longer span is a final chunk, not a live draft.
pub const LIVE_DRAFT_WINDOW_MAX_NS: i64 = 12_000_000_000;

pub(super) fn apply_transcript_schema(transaction: &Transaction<'_>) -> Result<(), StoreError> {
    transaction.execute_batch(
        "CREATE TABLE IF NOT EXISTS transcription_runs (
            id TEXT PRIMARY KEY,
            schema_version INTEGER NOT NULL,
            session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            track_id TEXT NOT NULL,
            identity TEXT NOT NULL,
            input_digest TEXT NOT NULL,
            engine TEXT NOT NULL,
            engine_version TEXT NOT NULL,
            model_id TEXT NOT NULL,
            model_sha256 TEXT NOT NULL,
            options_digest TEXT NOT NULL,
            reconciliation_version TEXT NOT NULL,
            state TEXT NOT NULL CHECK (state IN ('running', 'complete', 'failed', 'cancelled')),
            failure_class TEXT,
            created_at_ms INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS transcription_runs_by_track
            ON transcription_runs(session_id, track_id, state);
        CREATE TABLE IF NOT EXISTS transcript_chunks (
            run_id TEXT NOT NULL REFERENCES transcription_runs(id) ON DELETE CASCADE,
            sequence INTEGER NOT NULL,
            identity TEXT NOT NULL,
            span_index INTEGER NOT NULL,
            start_ns INTEGER NOT NULL,
            end_ns INTEGER NOT NULL,
            state TEXT NOT NULL CHECK (state IN ('pending', 'running', 'complete', 'failed')),
            language TEXT,
            hypothesis_json TEXT,
            reused_from_run TEXT,
            failure_class TEXT,
            updated_at_ms INTEGER NOT NULL,
            PRIMARY KEY (run_id, sequence),
            CHECK (end_ns > start_ns),
            CHECK ((state = 'complete') = (hypothesis_json IS NOT NULL))
        );
        CREATE INDEX IF NOT EXISTS transcript_chunks_by_identity
            ON transcript_chunks(identity, state);
        CREATE TABLE IF NOT EXISTS transcript_revisions (
            id TEXT PRIMARY KEY,
            schema_version INTEGER NOT NULL,
            session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            track_id TEXT NOT NULL,
            run_id TEXT NOT NULL UNIQUE REFERENCES transcription_runs(id) ON DELETE CASCADE,
            kind TEXT NOT NULL CHECK (kind = 'verbatim'),
            finality TEXT NOT NULL CHECK (finality IN ('draft', 'final', 'superseded')),
            reconciliation_version TEXT NOT NULL,
            rejections_json TEXT NOT NULL,
            discontinuities_json TEXT NOT NULL,
            created_at_ms INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS transcript_segments (
            revision_id TEXT NOT NULL REFERENCES transcript_revisions(id) ON DELETE CASCADE,
            sequence INTEGER NOT NULL,
            start_ns INTEGER NOT NULL,
            end_ns INTEGER NOT NULL,
            text TEXT NOT NULL,
            mean_probability REAL,
            no_speech_probability REAL,
            chunk_identity TEXT NOT NULL,
            PRIMARY KEY (revision_id, sequence),
            CHECK (end_ns >= start_ns)
        );
        CREATE TABLE IF NOT EXISTS transcript_selections (
            session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            track_id TEXT NOT NULL,
            revision_id TEXT NOT NULL REFERENCES transcript_revisions(id) ON DELETE CASCADE,
            selected_at_ms INTEGER NOT NULL,
            PRIMARY KEY (session_id, track_id)
        );
        CREATE TRIGGER IF NOT EXISTS transcript_revisions_immutable
            BEFORE UPDATE ON transcript_revisions
            WHEN NOT (
                OLD.finality = 'draft' AND NEW.finality = 'superseded'
                AND OLD.id = NEW.id
                AND OLD.schema_version = NEW.schema_version
                AND OLD.session_id = NEW.session_id
                AND OLD.track_id = NEW.track_id
                AND OLD.run_id = NEW.run_id
                AND OLD.kind = NEW.kind
                AND OLD.reconciliation_version = NEW.reconciliation_version
                AND OLD.rejections_json = NEW.rejections_json
                AND OLD.discontinuities_json = NEW.discontinuities_json
                AND OLD.created_at_ms = NEW.created_at_ms
            )
            BEGIN SELECT RAISE(ABORT, 'transcript revisions are immutable'); END;
        CREATE TRIGGER IF NOT EXISTS transcript_segments_immutable
            BEFORE UPDATE ON transcript_segments
            BEGIN SELECT RAISE(ABORT, 'transcript segments are immutable'); END;
        CREATE TRIGGER IF NOT EXISTS transcript_chunks_complete_immutable
            BEFORE UPDATE ON transcript_chunks WHEN OLD.state = 'complete'
            BEGIN SELECT RAISE(ABORT, 'complete transcript chunks are immutable'); END;
        CREATE TRIGGER IF NOT EXISTS transcription_runs_finished_immutable
            BEFORE UPDATE ON transcription_runs WHEN OLD.state <> 'running'
            BEGIN SELECT RAISE(ABORT, 'finished transcription runs are immutable'); END;",
    )?;
    Ok(())
}

/// Rebuilds a revision table whose check still admits only `final`.
///
/// `CREATE TABLE IF NOT EXISTS` does not change an existing check. Foreign
/// keys stay off only for this rename, then the caller turns them back on
/// before any later statement. The following schema apply recreates the
/// immutability trigger, which this drop removes with the old table.
pub(super) fn migrate_legacy_revision_finality(
    connection: &mut Connection,
) -> Result<(), StoreError> {
    let sql: Option<String> = connection
        .query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'transcript_revisions'",
            [],
            |row| row.get(0),
        )
        .optional()?;
    let Some(sql) = sql else {
        return Ok(());
    };
    if sql.contains("'draft'") {
        return Ok(());
    }
    connection.pragma_update(None, "foreign_keys", false)?;
    let rebuilt = (|| -> Result<(), StoreError> {
        let transaction = connection.transaction()?;
        let triggers = suspend_triggers_that_reference_revisions(&transaction)?;
        transaction.execute_batch(
            "CREATE TABLE transcript_revisions__next (
                id TEXT PRIMARY KEY,
                schema_version INTEGER NOT NULL,
                session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
                track_id TEXT NOT NULL,
                run_id TEXT NOT NULL UNIQUE REFERENCES transcription_runs(id) ON DELETE CASCADE,
                kind TEXT NOT NULL CHECK (kind = 'verbatim'),
                finality TEXT NOT NULL CHECK (finality IN ('draft', 'final', 'superseded')),
                reconciliation_version TEXT NOT NULL,
                rejections_json TEXT NOT NULL,
                discontinuities_json TEXT NOT NULL,
                created_at_ms INTEGER NOT NULL
            );
            INSERT INTO transcript_revisions__next
                SELECT id, schema_version, session_id, track_id, run_id, kind, finality,
                       reconciliation_version, rejections_json, discontinuities_json, created_at_ms
                FROM transcript_revisions;
            DROP TABLE transcript_revisions;
            ALTER TABLE transcript_revisions__next RENAME TO transcript_revisions;",
        )?;
        restore_trigger_sql(&transaction, &triggers)?;
        transaction.commit()?;
        Ok(())
    })();
    connection.pragma_update(None, "foreign_keys", true)?;
    rebuilt
}

/// Other tables' triggers name `transcript_revisions`. SQLite rejects dropping
/// that table until those triggers are removed, then they can be created again.
fn suspend_triggers_that_reference_revisions(
    transaction: &Transaction<'_>,
) -> Result<Vec<String>, StoreError> {
    let mut statement = transaction.prepare(
        "SELECT name, sql FROM sqlite_master
         WHERE type = 'trigger' AND tbl_name <> 'transcript_revisions'
           AND instr(sql, 'transcript_revisions') > 0
         ORDER BY name",
    )?;
    let found = statement
        .query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    drop(statement);
    let mut sql = Vec::with_capacity(found.len());
    for (name, create) in found {
        if !name
            .chars()
            .all(|character| character.is_ascii_alphanumeric() || character == '_')
        {
            return Err(StoreError::IntegrityMismatch(
                "unexpected transcript revision trigger",
            ));
        }
        transaction.execute_batch(&format!("DROP TRIGGER IF EXISTS \"{name}\";"))?;
        sql.push(create);
    }
    Ok(sql)
}

fn restore_trigger_sql(
    transaction: &Transaction<'_>,
    statements: &[String],
) -> Result<(), StoreError> {
    for statement in statements {
        transaction.execute_batch(statement)?;
    }
    Ok(())
}

/// One bounded provisional window admitted while a recording is still open.
///
/// `model_sha256` is the installed model's digest supplied by the caller.
/// This path does not download or load a model, and `input_digest` is the
/// fixed marker `live-unsealed` so the window cannot be reused as a sealed checkpoint.
#[derive(Clone, Debug, PartialEq)]
pub struct LiveDraftWindow {
    pub session_id: SessionId,
    pub track_id: String,
    pub start_nanoseconds: i64,
    pub end_nanoseconds: i64,
    pub text: String,
    pub mean_probability: Option<f64>,
    pub no_speech_probability: Option<f64>,
    pub engine: String,
    pub engine_version: String,
    pub model_id: String,
    pub model_sha256: String,
    pub options_digest: String,
    pub reconciliation_version: String,
}

fn unit_probability(value: Option<f64>) -> Result<(), StoreError> {
    if let Some(value) = value
        && (!value.is_finite() || !(0.0..=1.0).contains(&value))
    {
        return Err(StoreError::InvalidRequest(
            "transcript probability is outside 0..=1",
        ));
    }
    Ok(())
}

/// Everything that determines a run's output. Chunk identities derive from
/// it, so a changed model, media, or option can never reuse a checkpoint.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct TranscriptionRunIdentity {
    pub session_id: SessionId,
    pub track_id: String,
    pub input_digest: String,
    pub engine: String,
    pub engine_version: String,
    pub model_id: String,
    pub model_sha256: String,
    pub options_digest: String,
    pub reconciliation_version: String,
}

impl TranscriptionRunIdentity {
    pub(super) fn digest(&self) -> String {
        digest_fields(
            b"open-scribe.transcription-run/v1",
            &[
                &self.session_id.0,
                &self.track_id,
                &self.input_digest,
                &self.engine,
                &self.engine_version,
                &self.model_id,
                &self.model_sha256,
                &self.options_digest,
                &self.reconciliation_version,
            ],
        )
    }

    /// Changing the reconciliation version preserves chunk identity.
    pub fn chunk_identity(&self, span_index: u32, start: i64, end: i64) -> String {
        digest_fields(
            b"open-scribe.transcript-chunk/v1",
            &[
                &self.session_id.0,
                &self.track_id,
                &self.input_digest,
                &self.engine,
                &self.engine_version,
                &self.model_sha256,
                &self.options_digest,
                &span_index.to_string(),
                &start.to_string(),
                &end.to_string(),
            ],
        )
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PlannedTranscriptChunk {
    pub span_index: u32,
    pub start_nanoseconds: i64,
    pub end_nanoseconds: i64,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TranscriptChunkState {
    Pending,
    Running,
    Complete,
    Failed,
}

impl TranscriptChunkState {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Running => "running",
            Self::Complete => "complete",
            Self::Failed => "failed",
        }
    }

    fn parse(value: &str) -> Result<Self, StoreError> {
        match value {
            "pending" => Ok(Self::Pending),
            "running" => Ok(Self::Running),
            "complete" => Ok(Self::Complete),
            "failed" => Ok(Self::Failed),
            _ => Err(StoreError::IntegrityMismatch(
                "unknown transcript chunk state",
            )),
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct TranscriptChunk {
    pub sequence: u32,
    pub identity: String,
    pub span_index: u32,
    pub start_nanoseconds: i64,
    pub end_nanoseconds: i64,
    pub state: TranscriptChunkState,
    pub language: Option<String>,
    pub hypothesis_json: Option<String>,
    pub reused_from_run: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct TranscriptionRunHandle {
    pub run_id: String,
    pub resumed: bool,
    pub chunks: Vec<TranscriptChunk>,
}

/// Content-free reason a run stopped without a revision.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TranscriptionFailure {
    Cancelled,
    CapturePreempted,
    ModelUnavailable,
    EngineError,
    ResourceExhausted,
    InvalidResult,
    InputUnavailable,
    /// Derived transcript storage failed; never relabel it as bad recognition.
    StorageError,
    /// Launch recovery found a progress-stalled incomplete run with no live worker.
    Orphaned,
    /// The run was begun under a reconciliation version this build does not
    /// commit; its retained chunks are reconciled by a successor run instead.
    StaleReconciliation,
}

impl TranscriptionFailure {
    #[must_use]
    pub const fn class(self) -> TranscriptionFailureClass {
        match self {
            Self::Cancelled => TranscriptionFailureClass::Cancelled,
            Self::CapturePreempted => TranscriptionFailureClass::CapturePreempted,
            Self::ModelUnavailable => TranscriptionFailureClass::ModelUnavailable,
            Self::EngineError => TranscriptionFailureClass::EngineError,
            Self::ResourceExhausted => TranscriptionFailureClass::ResourceExhausted,
            Self::InvalidResult => TranscriptionFailureClass::InvalidResult,
            Self::InputUnavailable => TranscriptionFailureClass::InputUnavailable,
            Self::StorageError => TranscriptionFailureClass::StorageError,
            Self::Orphaned => TranscriptionFailureClass::Orphaned,
            Self::StaleReconciliation => TranscriptionFailureClass::StaleReconciliation,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct RevisionSegmentInput {
    pub start_nanoseconds: i64,
    pub end_nanoseconds: i64,
    pub text: String,
    pub mean_probability: Option<f32>,
    pub no_speech_probability: Option<f32>,
    pub chunk_identity: String,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct TranscriptionRunSummary {
    pub run_id: String,
    pub track_id: String,
    pub state: TranscriptionRunState,
    pub failure_class: Option<TranscriptionFailureClass>,
    pub model_id: String,
    pub engine_version: String,
    pub completed_chunks: u32,
    pub total_chunks: u32,
    pub created_at_ms: i64,
}

impl TranscriptionRunSummary {
    /// Whether a successor may reconcile this run's chunks for `purpose`:
    /// every chunk complete and a state the one retained-run rule admits.
    #[must_use]
    pub fn retains_chunks(&self, purpose: super::RetainedRunUse) -> bool {
        self.total_chunks > 0
            && self.completed_chunks == self.total_chunks
            && self.state.retains_chunks(self.failure_class, purpose)
    }
}

/// One stored run's identity and chunk plan, read back so a later build can
/// reconcile the chunks it retained without running the recognizer again.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct StoredTranscriptionRun {
    pub run_id: String,
    pub identity: TranscriptionRunIdentity,
    pub plan: Vec<PlannedTranscriptChunk>,
    pub state: TranscriptionRunState,
    pub failure_class: Option<TranscriptionFailureClass>,
    pub complete_chunks: u32,
    pub total_chunks: u32,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct TranscriptRevisionSummary {
    pub revision_id: String,
    pub run_id: String,
    pub track_id: String,
    pub model_id: String,
    pub engine: String,
    pub engine_version: String,
    /// The reconciliation version that ordered this revision's segments.
    pub reconciliation_version: String,
    pub selected: bool,
    pub segment_count: u32,
    pub created_at_ms: i64,
    /// Selection is only for `Final`.
    pub finality: TranscriptFinality,
}

/// One evidence span of a readable revision.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct TranscriptProvenanceRange {
    pub start_nanoseconds: i64,
    pub end_nanoseconds: i64,
}

/// Stored facts for a transcript the reader can see. A superseded draft is
/// omitted with the text it no longer shows. Nothing here says another run of
/// the same model must produce the same words.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct TranscriptProvenance {
    pub revision_id: String,
    pub track_id: String,
    pub engine: String,
    pub engine_version: String,
    pub model_id: String,
    pub model_sha256: String,
    pub input_digest: String,
    pub run_state: TranscriptionRunState,
    pub finality: TranscriptFinality,
    pub ranges: Vec<TranscriptProvenanceRange>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TranscriptSegmentView {
    pub revision_id: String,
    pub track_id: String,
    pub sequence: u32,
    pub start_nanoseconds: i64,
    pub end_nanoseconds: i64,
    pub text: String,
}

impl SessionStore {
    /// Resumes an interrupted run with the same identity, or starts a new run
    /// that reuses complete chunks whose full identity already exists.
    pub fn begin_transcription_run(
        &mut self,
        identity: &TranscriptionRunIdentity,
        plan: &[PlannedTranscriptChunk],
    ) -> Result<TranscriptionRunHandle, StoreError> {
        self.begin_transcription_run_with_policy(
            identity,
            plan,
            &super::TranscriptionRunPolicy::default(),
        )
    }

    pub fn begin_transcription_run_with_policy(
        &mut self,
        identity: &TranscriptionRunIdentity,
        plan: &[PlannedTranscriptChunk],
        policy: &super::TranscriptionRunPolicy,
    ) -> Result<TranscriptionRunHandle, StoreError> {
        // Full source validation can read long media. Do it before acquiring
        // durable write admission; recheck lifecycle immediately afterward.
        let current = self.transcription_input(&identity.session_id, &identity.track_id)?;
        if current.input_digest != identity.input_digest {
            return Err(StoreError::IntegrityMismatch(
                "transcription input differs from the sealed track",
            ));
        }
        if plan.is_empty()
            || plan
                .iter()
                .any(|chunk| chunk.end_nanoseconds <= chunk.start_nanoseconds)
            || plan.windows(2).any(|pair| {
                (pair[1].span_index, pair[1].start_nanoseconds)
                    <= (pair[0].span_index, pair[0].start_nanoseconds)
            })
        {
            return Err(StoreError::InvalidRequest(
                "transcript chunk plan is invalid",
            ));
        }
        let identities: Vec<String> = plan
            .iter()
            .map(|chunk| {
                identity.chunk_identity(
                    chunk.span_index,
                    chunk.start_nanoseconds,
                    chunk.end_nanoseconds,
                )
            })
            .collect();
        let run_identity = identity.digest();
        let now = wall_time_milliseconds();
        let _writer = self.write_guard()?;
        super::session_deletion::require_available(&self.connection, &identity.session_id.0)?;
        if self.session_lifecycle(&identity.session_id.0)? != SessionLifecycle::ReadyForReview {
            return Err(StoreError::InvalidState(
                "session changed during transcript validation",
            ));
        }
        if self.capture_active()? {
            return Err(StoreError::InvalidState("capture has priority"));
        }
        let transaction = self.connection.transaction()?;
        let interrupted: Option<String> = transaction
            .query_row(
                "SELECT id FROM transcription_runs
                 WHERE session_id = ?1 AND track_id = ?2 AND identity = ?3 AND state = 'running' AND operation_key IS ?4",
                params![identity.session_id.0, identity.track_id, run_identity, policy.operation_key],
                |row| row.get(0),
            )
            .optional()?;
        let (run_id, resumed) = if let Some(run_id) = interrupted {
            let stored: Vec<String> = transaction
                .prepare(
                    "SELECT identity FROM transcript_chunks WHERE run_id = ?1 ORDER BY sequence",
                )?
                .query_map([&run_id], |row| row.get(0))?
                .collect::<Result<_, _>>()?;
            if stored != identities {
                return Err(StoreError::IntegrityMismatch(
                    "interrupted transcription run has a different chunk plan",
                ));
            }
            transaction.execute(
                "UPDATE transcript_chunks SET state = 'pending', updated_at_ms = ?2
                 WHERE run_id = ?1 AND state = 'running'",
                params![run_id, now],
            )?;
            (run_id, true)
        } else {
            transaction.execute(
                "UPDATE transcription_runs
                 SET state = 'cancelled', failure_class = 'superseded', updated_at_ms = ?3
                 WHERE session_id = ?1 AND track_id = ?2 AND state = 'running'",
                params![identity.session_id.0, identity.track_id, now],
            )?;
            let run_id = Uuid::now_v7().to_string();
            insert_run(
                &transaction,
                &run_id,
                identity,
                TranscriptionRunState::Running,
                policy.operation_key.as_deref(),
                now,
            )?;
            for (sequence, (chunk, chunk_identity)) in plan.iter().zip(&identities).enumerate() {
                let reusable: Option<(String, String, String)> = transaction
                    .query_row(
                        "SELECT transcript_chunks.run_id, transcript_chunks.language,
                                transcript_chunks.hypothesis_json
                         FROM transcript_chunks
                         JOIN transcription_runs ON transcription_runs.id = transcript_chunks.run_id
                         WHERE transcript_chunks.identity = ?1 AND transcript_chunks.state = 'complete'
                           AND transcription_runs.session_id = ?2
                         ORDER BY transcription_runs.created_at_ms LIMIT 1",
                        params![chunk_identity, identity.session_id.0],
                        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
                    )
                    .optional()?;
                let (state, language, hypothesis, reused_from) = match &reusable {
                    Some((source, language, hypothesis)) => (
                        TranscriptChunkState::Complete,
                        Some(language.as_str()),
                        Some(hypothesis.as_str()),
                        Some(source.as_str()),
                    ),
                    None => (TranscriptChunkState::Pending, None, None, None),
                };
                insert_chunk(
                    &transaction,
                    &ChunkRow {
                        run_id: &run_id,
                        sequence: sequence as i64,
                        identity: chunk_identity,
                        span_index: chunk.span_index,
                        start_nanoseconds: chunk.start_nanoseconds,
                        end_nanoseconds: chunk.end_nanoseconds,
                        state,
                        language,
                        hypothesis_json: hypothesis,
                        reused_from_run: reused_from,
                    },
                    now,
                )?;
            }
            (run_id, false)
        };
        if let Some(expected) = &policy.selection {
            super::transcription_operation::apply_selection_guard(&transaction, &run_id, expected)?;
        }
        let chunks = load_chunks(&transaction, &run_id)?;
        transaction.commit()?;
        Ok(TranscriptionRunHandle {
            run_id,
            resumed,
            chunks,
        })
    }

    pub fn mark_transcript_chunk_running(
        &mut self,
        run_id: &str,
        sequence: u32,
    ) -> Result<(), StoreError> {
        let _writer = self.write_guard()?;
        self.update_open_chunk(
            run_id,
            sequence,
            "UPDATE transcript_chunks SET state = 'running', updated_at_ms = ?3
             WHERE run_id = ?1 AND sequence = ?2 AND state = 'pending'",
            None,
        )
    }

    /// Commits one chunk's verbatim hypothesis before the next chunk starts.
    pub fn complete_transcript_chunk(
        &mut self,
        run_id: &str,
        sequence: u32,
        language: &str,
        hypothesis_json: &str,
    ) -> Result<(), StoreError> {
        let _writer = self.write_guard()?;
        serde_json::from_str::<serde_json::Value>(hypothesis_json)?;
        self.update_open_chunk(
            run_id,
            sequence,
            "UPDATE transcript_chunks
             SET state = 'complete', language = ?4, hypothesis_json = ?5, updated_at_ms = ?3
             WHERE run_id = ?1 AND sequence = ?2 AND state IN ('pending', 'running')",
            Some((language, hypothesis_json)),
        )
    }

    fn update_open_chunk(
        &mut self,
        run_id: &str,
        sequence: u32,
        statement: &str,
        result: Option<(&str, &str)>,
    ) -> Result<(), StoreError> {
        let transaction = self.connection.transaction()?;
        require_running(&transaction, run_id)?;
        let now = wall_time_milliseconds();
        let changed = match result {
            Some((language, hypothesis)) => transaction.execute(
                statement,
                params![run_id, sequence, now, language, hypothesis],
            )?,
            None => transaction.execute(statement, params![run_id, sequence, now])?,
        };
        if changed != 1 {
            return Err(StoreError::InvalidState("transcript chunk is not open"));
        }
        // Chunk progress advances the run clock so launch recovery can tell a
        // live checkpoint from a never-updated orphan fingerprint.
        transaction.execute(
            "UPDATE transcription_runs SET updated_at_ms = ?2 WHERE id = ?1 AND state = 'running'",
            params![run_id, now],
        )?;
        transaction.commit()?;
        Ok(())
    }

    /// Ends a run without a revision. Complete chunks and any selected
    /// revision remain untouched.
    pub fn fail_transcription_run(
        &mut self,
        run_id: &str,
        failed_sequence: Option<u32>,
        failure: TranscriptionFailure,
    ) -> Result<(), StoreError> {
        let _writer = self.write_guard()?;
        let transaction = self.connection.transaction()?;
        require_running(&transaction, run_id)?;
        let now = wall_time_milliseconds();
        if let Some(sequence) = failed_sequence {
            transaction.execute(
                "UPDATE transcript_chunks SET state = 'failed', failure_class = ?3, updated_at_ms = ?4
                 WHERE run_id = ?1 AND sequence = ?2 AND state IN ('pending', 'running')",
                params![run_id, sequence, failure.class(), now],
            )?;
        }
        transaction.execute(
            "UPDATE transcript_chunks SET state = 'pending', updated_at_ms = ?2
             WHERE run_id = ?1 AND state = 'running'",
            params![run_id, now],
        )?;
        let state = if matches!(
            failure,
            TranscriptionFailure::Cancelled | TranscriptionFailure::CapturePreempted
        ) {
            TranscriptionRunState::Cancelled
        } else {
            TranscriptionRunState::Failed
        };
        transaction.execute(
            "UPDATE transcription_runs SET state = ?2, failure_class = ?3, updated_at_ms = ?4
             WHERE id = ?1",
            params![run_id, state, failure.class(), now],
        )?;
        transaction.commit()?;
        Ok(())
    }

    /// Creates immutable output and publishes only if the selection/edit epoch
    /// captured at run admission still matches. A stale completion is retained
    /// unselected; it never overrides newer human work.
    pub fn commit_transcript_revision(
        &mut self,
        run_id: &str,
        segments: &[RevisionSegmentInput],
        rejections_json: &str,
        discontinuities_json: &str,
    ) -> Result<String, StoreError> {
        let _writer = self.write_guard()?;
        self.commit_transcript_revision_with_policy(
            run_id,
            segments,
            rejections_json,
            discontinuities_json,
            super::TranscriptSelectionPolicy::IfUnchanged,
        )
    }

    pub fn commit_transcript_revision_with_policy(
        &mut self,
        run_id: &str,
        segments: &[RevisionSegmentInput],
        rejections_json: &str,
        discontinuities_json: &str,
        selection: super::TranscriptSelectionPolicy,
    ) -> Result<String, StoreError> {
        self.commit_revision(
            run_id,
            segments,
            rejections_json,
            discontinuities_json,
            RevisionCommit::Final(selection),
        )
    }

    /// Commit a result only while the exact execution that produced it is
    /// still admitted. The run must have been created with the admission as
    /// its operation key and with the selection captured at admission.
    pub fn commit_admitted_transcript_revision(
        &mut self,
        run_id: &str,
        admission: &str,
        input_digest: &str,
        segments: &[RevisionSegmentInput],
    ) -> Result<String, StoreError> {
        self.commit_revision(
            run_id,
            segments,
            "{}",
            "[]",
            RevisionCommit::Admitted {
                token: admission,
                input_digest,
            },
        )
    }

    /// Stores one provisional window while the session is still recording.
    ///
    /// The write does not read or hash media, does not select the revision,
    /// and does not add it to the search index. A final transcription run
    /// stays refused for the whole time capture is active. An overlapping
    /// older draft is marked `superseded`; its text is left in place.
    pub fn commit_live_draft_window(
        &mut self,
        window: &LiveDraftWindow,
    ) -> Result<String, StoreError> {
        let text = window.text.trim();
        if text.is_empty() {
            return Err(StoreError::InvalidRequest("live draft text is empty"));
        }
        if window.start_nanoseconds < 0
            || window
                .end_nanoseconds
                .checked_sub(window.start_nanoseconds)
                .is_none_or(|duration| duration == 0 || duration > LIVE_DRAFT_WINDOW_MAX_NS)
        {
            return Err(StoreError::InvalidRequest(
                "live draft window must be within 12 seconds",
            ));
        }
        for (value, reason) in [
            (window.track_id.as_str(), "live draft track is empty"),
            (window.engine.as_str(), "live draft engine is empty"),
            (
                window.engine_version.as_str(),
                "live draft engine version is empty",
            ),
            (window.model_id.as_str(), "live draft model is empty"),
            (
                window.reconciliation_version.as_str(),
                "live draft reconciliation version is empty",
            ),
            (
                window.options_digest.as_str(),
                "live draft options digest is empty",
            ),
        ] {
            if value.trim().is_empty() {
                return Err(StoreError::InvalidRequest(reason));
            }
        }
        if window.model_sha256.len() != 64
            || !window
                .model_sha256
                .bytes()
                .all(|byte| byte.is_ascii_hexdigit())
        {
            return Err(StoreError::InvalidRequest(
                "live draft model digest is not 64 hex characters",
            ));
        }
        unit_probability(window.mean_probability)?;
        unit_probability(window.no_speech_probability)?;

        let _writer = self.write_guard()?;
        super::session_deletion::require_available(&self.connection, &window.session_id.0)?;
        if self.session_lifecycle(&window.session_id.0)? != SessionLifecycle::Recording {
            return Err(StoreError::InvalidState(
                "live draft requires an open recording",
            ));
        }
        let track_capturing: bool = self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM segments
             WHERE session_id = ?1 AND track_id = ?2 AND lifecycle = 'capturing')",
            params![window.session_id.0, window.track_id],
            |row| row.get(0),
        )?;
        if !track_capturing {
            return Err(StoreError::InvalidRequest(
                "track is not capturing for this recording",
            ));
        }

        let identity = TranscriptionRunIdentity {
            session_id: window.session_id.clone(),
            track_id: window.track_id.clone(),
            input_digest: "live-unsealed".into(),
            engine: window.engine.clone(),
            engine_version: window.engine_version.clone(),
            model_id: window.model_id.clone(),
            model_sha256: window.model_sha256.clone(),
            options_digest: window.options_digest.clone(),
            reconciliation_version: window.reconciliation_version.clone(),
        };
        let chunk_identity =
            identity.chunk_identity(0, window.start_nanoseconds, window.end_nanoseconds);
        let hypothesis = serde_json::json!({
            "language": "und",
            "segments": [{
                "start_ns": window.start_nanoseconds,
                "end_ns": window.end_nanoseconds,
                "text": text,
            }]
        })
        .to_string();
        let now = wall_time_milliseconds();
        let run_id = Uuid::now_v7().to_string();
        let revision_id = Uuid::now_v7().to_string();
        let transaction = self.connection.transaction()?;
        insert_run(
            &transaction,
            &run_id,
            &identity,
            TranscriptionRunState::Complete,
            None,
            now,
        )?;
        insert_chunk(
            &transaction,
            &ChunkRow {
                run_id: &run_id,
                sequence: 0,
                identity: &chunk_identity,
                span_index: 0,
                start_nanoseconds: window.start_nanoseconds,
                end_nanoseconds: window.end_nanoseconds,
                state: TranscriptChunkState::Complete,
                language: Some("und"),
                hypothesis_json: Some(&hypothesis),
                reused_from_run: None,
            },
            now,
        )?;
        insert_revision(
            &transaction,
            &RevisionRow {
                revision_id: &revision_id,
                session_id: &window.session_id.0,
                track_id: &window.track_id,
                run_id: &run_id,
                finality: TranscriptFinality::Draft,
                reconciliation_version: &identity.reconciliation_version,
                rejections_json: "{}",
                discontinuities_json: "[]",
            },
            &[SegmentRow {
                start_nanoseconds: window.start_nanoseconds,
                end_nanoseconds: window.end_nanoseconds,
                text,
                mean_probability: window.mean_probability,
                no_speech_probability: window.no_speech_probability,
                chunk_identity: &chunk_identity,
            }],
            now,
        )?;
        supersede_overlapping_drafts(
            &transaction,
            &window.session_id.0,
            &window.track_id,
            &revision_id,
        )?;
        transaction.commit()?;
        Ok(revision_id)
    }

    /// Stores provisional text for one finished window. The row stays `draft`,
    /// is not selected, and is not added to the search index. A later final
    /// revision for an overlapping range supersedes it without changing this text.
    pub fn commit_draft_transcript_revision(
        &mut self,
        run_id: &str,
        segments: &[RevisionSegmentInput],
        rejections_json: &str,
        discontinuities_json: &str,
    ) -> Result<String, StoreError> {
        self.commit_revision(
            run_id,
            segments,
            rejections_json,
            discontinuities_json,
            RevisionCommit::Draft,
        )
    }

    fn commit_revision(
        &mut self,
        run_id: &str,
        segments: &[RevisionSegmentInput],
        rejections_json: &str,
        discontinuities_json: &str,
        mode: RevisionCommit<'_>,
    ) -> Result<String, StoreError> {
        let _writer = self.write_guard()?;
        serde_json::from_str::<serde_json::Value>(rejections_json)?;
        serde_json::from_str::<serde_json::Value>(discontinuities_json)?;
        let draft = matches!(mode, RevisionCommit::Draft);
        let selection = match mode {
            RevisionCommit::Draft => super::TranscriptSelectionPolicy::KeepCurrent,
            RevisionCommit::Final(selection) => selection,
            RevisionCommit::Admitted { .. } => {
                if self.capture_active()? {
                    return Err(StoreError::InvalidState("capture has priority"));
                }
                super::TranscriptSelectionPolicy::IfUnchanged
            }
        };
        let transaction = self.connection.transaction()?;
        let (session_id, track_id, reconciliation_version) = require_running(&transaction, run_id)?;
        if let RevisionCommit::Admitted {
            token,
            input_digest,
        } = mode
        {
            let bound: bool = transaction.query_row(
                "SELECT EXISTS(SELECT 1 FROM transcription_runs run
                 JOIN transcription_intent intent ON intent.session_id = run.session_id
                 WHERE run.id = ?1 AND run.operation_key = ?2 AND run.input_digest = ?3
                   AND intent.admission = ?2 AND intent.runner_started = 1
                   AND intent.last_outcome IS NOT 'cancelled' AND intent.declined_auto = 0
                   AND intent.request_generation = intent.admitted_generation)",
                params![run_id, token, input_digest],
                |row| row.get(0),
            )?;
            if !bound {
                return Err(StoreError::InvalidState(
                    "transcription admission is no longer active",
                ));
            }
            let selections: String = transaction.query_row(
                "SELECT admitted_selection_json FROM transcription_intent WHERE session_id = ?1 AND admission = ?2",
                params![session_id, token], |row| row.get(0),
            )?;
            let selections: Vec<super::TrackSelectionExpectation> =
                serde_json::from_str(&selections)?;
            let expected = selections
                .iter()
                .find(|entry| entry.track_id == track_id)
                .ok_or(StoreError::InvalidState(
                    "admission has no selection expectation",
                ))?;
            let guard: (Option<String>, i64) = transaction.query_row(
                "SELECT expected_revision, expected_epoch FROM transcription_selection_guards WHERE run_id = ?1",
                [run_id], |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            if guard
                != (
                    expected.selection.revision_id.clone(),
                    expected.selection.epoch,
                )
            {
                return Err(StoreError::InvalidState(
                    "run selection guard differs from admission",
                ));
            }
        }
        let chunks = load_chunks(&transaction, run_id)?;
        if chunks
            .iter()
            .any(|chunk| chunk.state != TranscriptChunkState::Complete)
        {
            return Err(StoreError::InvalidState(
                "transcription run has incomplete chunks",
            ));
        }
        for pair in segments.windows(2) {
            if pair[1].start_nanoseconds < pair[0].start_nanoseconds {
                return Err(StoreError::InvalidRequest(
                    "revision segments are out of order",
                ));
            }
        }
        for segment in segments {
            let Some(chunk) = chunks
                .iter()
                .find(|chunk| chunk.identity == segment.chunk_identity)
            else {
                return Err(StoreError::InvalidRequest(
                    "revision segment cites a foreign chunk",
                ));
            };
            if segment.end_nanoseconds < segment.start_nanoseconds
                || segment.start_nanoseconds < chunk.start_nanoseconds
                || segment.end_nanoseconds > chunk.end_nanoseconds
                || segment.text.trim().is_empty()
            {
                return Err(StoreError::InvalidRequest(
                    "revision segment is outside its chunk",
                ));
            }
        }
        let now = wall_time_milliseconds();
        let revision_id = Uuid::now_v7().to_string();
        let finality = if draft {
            TranscriptFinality::Draft
        } else {
            TranscriptFinality::Final
        };
        let rows: Vec<SegmentRow<'_>> = segments
            .iter()
            .map(|segment| SegmentRow {
                start_nanoseconds: segment.start_nanoseconds,
                end_nanoseconds: segment.end_nanoseconds,
                text: &segment.text,
                mean_probability: segment.mean_probability.map(f64::from),
                no_speech_probability: segment.no_speech_probability.map(f64::from),
                chunk_identity: &segment.chunk_identity,
            })
            .collect();
        insert_revision(
            &transaction,
            &RevisionRow {
                revision_id: &revision_id,
                session_id: &session_id,
                track_id: &track_id,
                run_id,
                finality,
                reconciliation_version: &reconciliation_version,
                rejections_json,
                discontinuities_json,
            },
            &rows,
            now,
        )?;
        if !draft {
            supersede_overlapping_drafts(&transaction, &session_id, &track_id, &revision_id)?;
        }
        transaction.execute(
            "UPDATE transcription_runs SET state = 'complete', updated_at_ms = ?2 WHERE id = ?1",
            params![run_id, now],
        )?;
        if !draft
            && selection == super::TranscriptSelectionPolicy::IfUnchanged
            && !transaction.query_row("SELECT EXISTS(SELECT 1 FROM transcription_intent WHERE session_id = ?1 AND declined_auto = 1)", [&session_id], |r| r.get::<_,bool>(0))?
            && super::transcript_selection::expectation_matches(
                &transaction,
                run_id,
                &session_id,
                &track_id,
            )?
        {
            select_revision(&transaction, &session_id, &track_id, &revision_id, now)?;
        }
        transaction.commit()?;
        Ok(revision_id)
    }

    pub fn select_transcript_revision(
        &mut self,
        session: &SessionId,
        track_id: &str,
        revision_id: &str,
    ) -> Result<(), StoreError> {
        let _writer = self.write_guard()?;
        super::session_deletion::require_available(&self.connection, &session.0)?;
        let transaction = self.connection.transaction()?;
        let finality: Option<TranscriptFinality> = transaction
            .query_row(
                "SELECT finality FROM transcript_revisions
                 WHERE id = ?1 AND session_id = ?2 AND track_id = ?3",
                params![revision_id, session.0, track_id],
                |row| row.get(0),
            )
            .optional()?;
        match finality {
            Some(TranscriptFinality::Final) => {}
            Some(_) => {
                return Err(StoreError::InvalidRequest(
                    "only a final revision can be selected",
                ));
            }
            None => {
                return Err(StoreError::InvalidRequest(
                    "revision does not belong to this track",
                ));
            }
        }
        select_revision(
            &transaction,
            &session.0,
            track_id,
            revision_id,
            wall_time_milliseconds(),
        )?;
        transaction.commit()?;
        Ok(())
    }

    /// Returns chunks in sequence order.
    pub fn transcript_chunks_for_run(
        &self,
        run_id: &str,
    ) -> Result<Vec<TranscriptChunk>, StoreError> {
        load_chunks(&self.connection, run_id)
    }

    /// Session and track that own a transcription run.
    pub fn transcription_run_binding(
        &self,
        run_id: &str,
    ) -> Result<(SessionId, String), StoreError> {
        self.connection
            .query_row(
                "SELECT session_id, track_id FROM transcription_runs WHERE id = ?1",
                [run_id],
                |row| Ok((SessionId(row.get(0)?), row.get(1)?)),
            )
            .optional()?
            .ok_or(StoreError::InvalidState("transcription run does not exist"))
    }

    /// The identity one run was begun with and the chunk plan it stored.
    pub fn transcription_run_record(
        &self,
        run_id: &str,
    ) -> Result<StoredTranscriptionRun, StoreError> {
        type RunRow = (
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            TranscriptionRunState,
            Option<TranscriptionFailureClass>,
        );
        let row: RunRow = self
            .connection
            .query_row(
                "SELECT session_id, track_id, input_digest, engine, engine_version, model_id,
                        model_sha256, options_digest, reconciliation_version, state, failure_class
                 FROM transcription_runs WHERE id = ?1",
                [run_id],
                |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                        row.get(5)?,
                        row.get(6)?,
                        row.get(7)?,
                        row.get(8)?,
                        row.get(9)?,
                        row.get(10)?,
                    ))
                },
            )
            .optional()?
            .ok_or(StoreError::InvalidState("transcription run does not exist"))?;
        let (
            session_id,
            track_id,
            input_digest,
            engine,
            engine_version,
            model_id,
            model_sha256,
            options_digest,
            reconciliation_version,
            state,
            failure_class,
        ) = row;
        let chunks = load_chunks(&self.connection, run_id)?;
        let plan = chunks
            .iter()
            .map(|chunk| PlannedTranscriptChunk {
                span_index: chunk.span_index,
                start_nanoseconds: chunk.start_nanoseconds,
                end_nanoseconds: chunk.end_nanoseconds,
            })
            .collect();
        let complete_chunks = chunks
            .iter()
            .filter(|chunk| chunk.state == TranscriptChunkState::Complete)
            .count() as u32;
        Ok(StoredTranscriptionRun {
            run_id: run_id.to_owned(),
            identity: TranscriptionRunIdentity {
                session_id: SessionId(session_id),
                track_id,
                input_digest,
                engine,
                engine_version,
                model_id,
                model_sha256,
                options_digest,
                reconciliation_version,
            },
            plan,
            state,
            failure_class,
            complete_chunks,
            total_chunks: chunks.len() as u32,
        })
    }

    /// Runs on saved tracks whose chunks are all complete but whose
    /// reconciliation version is not `current_version`, where the track has
    /// no selected revision and no run under `current_version` for the same
    /// input, engine, model, and options exists yet. One run per track, the
    /// newest; tracks are ordered by session creation. A run that still
    /// reports `running` is included: launch recovery may have been
    /// interrupted before it could finish such an orphan.
    pub fn retained_transcript_candidates(
        &self,
        current_version: &str,
    ) -> Result<Vec<String>, StoreError> {
        let mut statement = self.connection.prepare(
            "SELECT runs.id, runs.session_id, runs.track_id, runs.state, runs.failure_class
             FROM transcription_runs AS runs
             JOIN sessions ON sessions.id = runs.session_id
             WHERE sessions.lifecycle = 'ready_for_review'
               AND NOT EXISTS(SELECT 1 FROM session_deletion_intents WHERE session_id = runs.session_id)
               AND runs.reconciliation_version <> ?1
               AND NOT EXISTS(SELECT 1 FROM transcription_intent WHERE session_id = runs.session_id AND declined_auto = 1)
               AND EXISTS (SELECT 1 FROM transcript_chunks AS chunks
                           WHERE chunks.run_id = runs.id)
               AND NOT EXISTS (SELECT 1 FROM transcript_chunks AS chunks
                               WHERE chunks.run_id = runs.id AND chunks.state <> 'complete')
               AND NOT EXISTS (SELECT 1 FROM transcript_selections AS selections
                               WHERE selections.session_id = runs.session_id
                                 AND selections.track_id = runs.track_id)
               AND NOT EXISTS (SELECT 1 FROM transcription_runs AS successors
                               WHERE successors.session_id = runs.session_id
                                 AND successors.track_id = runs.track_id
                                 AND successors.input_digest = runs.input_digest
                                 AND successors.engine = runs.engine
                                 AND successors.engine_version = runs.engine_version
                                 AND successors.model_sha256 = runs.model_sha256
                                 AND successors.options_digest = runs.options_digest
                                 AND successors.reconciliation_version = ?1)
             ORDER BY sessions.created_at_ms, runs.session_id, runs.track_id,
                      runs.created_at_ms DESC, runs.id DESC",
        )?;
        let rows = statement
            .query_map([current_version], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, TranscriptionRunState>(3)?,
                    row.get::<_, Option<TranscriptionFailureClass>>(4)?,
                ))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        let mut candidates = Vec::new();
        let mut seen: Vec<(String, String)> = Vec::new();
        for (run_id, session_id, track_id, state, failure_class) in rows {
            if !state.retains_chunks(failure_class, super::RetainedRunUse::LaunchReconcile) {
                continue;
            }
            let track = (session_id, track_id);
            if seen.contains(&track) {
                continue;
            }
            seen.push(track);
            candidates.push(run_id);
        }
        Ok(candidates)
    }

    /// Running transcription runs at launch: Class A (all chunks complete) need
    /// core finalize; Class B (incomplete) are failed as orphaned.
    pub(crate) fn classify_running_transcription_orphans(
        &self,
    ) -> Result<RunningTranscriptionOrphanClasses, StoreError> {
        let mut statement = self.connection.prepare(
            "SELECT id, session_id,
                    (SELECT COUNT(*) FROM transcript_chunks WHERE run_id = transcription_runs.id),
                    (SELECT COUNT(*) FROM transcript_chunks
                     WHERE run_id = transcription_runs.id AND state = 'complete')
             FROM transcription_runs
             WHERE state = 'running'
             ORDER BY created_at_ms, id",
        )?;
        let rows = statement
            .query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, i64>(2)?,
                    row.get::<_, i64>(3)?,
                ))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        let mut class_a = Vec::new();
        let mut class_b = Vec::new();
        for (run_id, session_id, total, complete) in rows {
            if total > 0 && complete == total {
                class_a.push(run_id);
            } else {
                class_b.push((run_id, session_id));
            }
        }
        Ok((class_a, class_b))
    }

    pub fn transcription_runs(
        &self,
        session: &SessionId,
    ) -> Result<Vec<TranscriptionRunSummary>, StoreError> {
        let mut statement = self.connection.prepare(
            "SELECT runs.id, runs.track_id, runs.state, runs.failure_class, runs.model_id,
                    runs.engine_version, runs.created_at_ms,
                    (SELECT COUNT(*) FROM transcript_chunks WHERE run_id = runs.id AND state = 'complete'),
                    (SELECT COUNT(*) FROM transcript_chunks WHERE run_id = runs.id)
             FROM transcription_runs AS runs WHERE runs.session_id = ?1
             ORDER BY runs.created_at_ms, runs.id",
        )?;
        let runs = statement
            .query_map([&session.0], |row| {
                Ok(TranscriptionRunSummary {
                    run_id: row.get(0)?,
                    track_id: row.get(1)?,
                    state: row.get(2)?,
                    failure_class: row.get(3)?,
                    model_id: row.get(4)?,
                    engine_version: row.get(5)?,
                    created_at_ms: row.get(6)?,
                    completed_chunks: row.get(7)?,
                    total_chunks: row.get(8)?,
                })
            })?
            .collect::<Result<_, _>>()?;
        Ok(runs)
    }

    pub fn transcript_revisions(
        &self,
        session: &SessionId,
    ) -> Result<Vec<TranscriptRevisionSummary>, StoreError> {
        let mut statement = self.connection.prepare(
            "SELECT revisions.id, revisions.run_id, revisions.track_id, runs.model_id, runs.engine,
                    runs.engine_version, revisions.created_at_ms,
                    EXISTS(SELECT 1 FROM transcript_selections
                           WHERE transcript_selections.revision_id = revisions.id),
                    (SELECT COUNT(*) FROM transcript_segments WHERE revision_id = revisions.id),
                    revisions.reconciliation_version, revisions.finality
             FROM transcript_revisions AS revisions
             JOIN transcription_runs AS runs ON runs.id = revisions.run_id
             WHERE revisions.session_id = ?1
             ORDER BY revisions.created_at_ms, revisions.id",
        )?;
        let revisions = statement
            .query_map([&session.0], |row| {
                Ok(TranscriptRevisionSummary {
                    revision_id: row.get(0)?,
                    run_id: row.get(1)?,
                    track_id: row.get(2)?,
                    model_id: row.get(3)?,
                    engine: row.get(4)?,
                    engine_version: row.get(5)?,
                    created_at_ms: row.get(6)?,
                    selected: row.get(7)?,
                    segment_count: row.get(8)?,
                    reconciliation_version: row.get(9)?,
                    finality: row.get(10)?,
                })
            })?
            .collect::<Result<_, _>>()?;
        Ok(revisions)
    }

    /// Provenance follows the same segment order as the reader.
    pub fn transcript_provenance(
        &self,
        session: &SessionId,
    ) -> Result<Vec<TranscriptProvenance>, StoreError> {
        let readable = super::conversation_document::document_rows(
            &self.connection,
            &session.0,
            super::DocumentScope::Readable,
        )?;
        let mut statement = self.connection.prepare(
            "SELECT revisions.track_id, revisions.finality, runs.engine, runs.engine_version,
                    runs.model_id, runs.model_sha256, runs.input_digest, runs.state
             FROM transcript_revisions AS revisions
             JOIN transcription_runs AS runs ON runs.id = revisions.run_id
             WHERE revisions.session_id = ?1 AND revisions.id = ?2",
        )?;
        let mut provenance: Vec<TranscriptProvenance> = Vec::new();
        for segment in readable {
            if let Some(existing) = provenance
                .iter_mut()
                .find(|item| item.revision_id == segment.revision_id)
            {
                existing.ranges.push(TranscriptProvenanceRange {
                    start_nanoseconds: segment.start_nanoseconds,
                    end_nanoseconds: segment.end_nanoseconds,
                });
                continue;
            }
            let (
                track_id,
                finality,
                engine,
                engine_version,
                model_id,
                model_sha256,
                input_digest,
                run_state,
            ) = statement.query_row(params![session.0, segment.revision_id], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, TranscriptFinality>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                    row.get::<_, String>(4)?,
                    row.get::<_, String>(5)?,
                    row.get::<_, String>(6)?,
                    row.get::<_, TranscriptionRunState>(7)?,
                ))
            })?;
            provenance.push(TranscriptProvenance {
                revision_id: segment.revision_id,
                track_id,
                engine,
                engine_version,
                model_id,
                model_sha256,
                input_digest,
                run_state,
                finality,
                ranges: vec![TranscriptProvenanceRange {
                    start_nanoseconds: segment.start_nanoseconds,
                    end_nanoseconds: segment.end_nanoseconds,
                }],
            });
        }
        Ok(provenance)
    }

    /// Selected Final text across tracks, ordered on the session timeline.
    pub fn selected_transcript(
        &self,
        session: &SessionId,
    ) -> Result<Vec<TranscriptSegmentView>, StoreError> {
        self.segment_views(
            "SELECT segments.revision_id, revisions.track_id, segments.sequence, segments.start_ns,
                    segments.end_ns, segments.text
             FROM transcript_selections AS selections
             JOIN transcript_revisions AS revisions ON revisions.id = selections.revision_id
             JOIN transcript_segments AS segments ON segments.revision_id = revisions.id
             WHERE selections.session_id = ?1
             ORDER BY segments.start_ns, revisions.track_id, segments.sequence",
            &session.0,
        )
    }

    pub fn transcript_revision_segments(
        &self,
        revision_id: &str,
    ) -> Result<Vec<TranscriptSegmentView>, StoreError> {
        self.segment_views(
            "SELECT segments.revision_id, revisions.track_id, segments.sequence, segments.start_ns,
                    segments.end_ns, segments.text
             FROM transcript_revisions AS revisions
             JOIN transcript_segments AS segments ON segments.revision_id = revisions.id
             WHERE revisions.id = ?1 ORDER BY segments.sequence",
            revision_id,
        )
    }

    fn segment_views(
        &self,
        sql: &str,
        key: &str,
    ) -> Result<Vec<TranscriptSegmentView>, StoreError> {
        let mut statement = self.connection.prepare(sql)?;
        let segments = statement
            .query_map([key], |row| {
                Ok(TranscriptSegmentView {
                    revision_id: row.get(0)?,
                    track_id: row.get(1)?,
                    sequence: row.get(2)?,
                    start_nanoseconds: row.get(3)?,
                    end_nanoseconds: row.get(4)?,
                    text: row.get(5)?,
                })
            })?
            .collect::<Result<_, _>>()?;
        Ok(segments)
    }
}

fn require_running(
    transaction: &Transaction<'_>,
    run_id: &str,
) -> Result<(String, String, String), StoreError> {
    transaction
        .query_row(
            "SELECT session_id, track_id, reconciliation_version FROM transcription_runs
             WHERE id = ?1 AND state = 'running'
               AND NOT EXISTS(SELECT 1 FROM session_deletion_intents
                              WHERE session_id = transcription_runs.session_id)",
            [run_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()?
        .ok_or(StoreError::InvalidState("transcription run is not running"))
}

fn supersede_overlapping_drafts(
    transaction: &Transaction<'_>,
    session_id: &str,
    track_id: &str,
    final_revision_id: &str,
) -> Result<(), StoreError> {
    transaction.execute(
        "UPDATE transcript_revisions SET finality = 'superseded'
         WHERE session_id = ?1 AND track_id = ?2 AND finality = 'draft'
           AND id <> ?3
           AND EXISTS (
             SELECT 1 FROM transcript_segments AS draft_segments
             JOIN transcript_segments AS final_segments
               ON final_segments.revision_id = ?3
              AND draft_segments.start_ns < final_segments.end_ns
              AND final_segments.start_ns < draft_segments.end_ns
             WHERE draft_segments.revision_id = transcript_revisions.id
           )",
        params![session_id, track_id, final_revision_id],
    )?;
    Ok(())
}

/// Selects one track's revision and rebuilds the session's search rows in
/// the same transaction; every selection change goes through here.
pub(super) fn select_revision(
    transaction: &Transaction<'_>,
    session_id: &str,
    track_id: &str,
    revision_id: &str,
    now: i64,
) -> Result<(), StoreError> {
    transaction.execute(
        "INSERT INTO transcript_selections(session_id, track_id, revision_id, selected_at_ms)
         VALUES(?1, ?2, ?3, ?4)
         ON CONFLICT(session_id, track_id)
         DO UPDATE SET revision_id = excluded.revision_id, selected_at_ms = excluded.selected_at_ms",
        params![session_id, track_id, revision_id, now],
    )?;
    reindex_session_search(transaction, session_id)
}

/// Inserts one `transcription_runs` row; the queue, live drafts and package
/// restore all create runs here.
pub(super) fn insert_run(
    transaction: &Transaction<'_>,
    run_id: &str,
    identity: &TranscriptionRunIdentity,
    state: TranscriptionRunState,
    operation_key: Option<&str>,
    now: i64,
) -> Result<(), StoreError> {
    transaction.execute(
        "INSERT INTO transcription_runs(
            id, schema_version, session_id, track_id, identity, input_digest, engine,
            engine_version, model_id, model_sha256, options_digest, reconciliation_version,
            state, created_at_ms, updated_at_ms, operation_key)
         VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?14, ?15)",
        params![
            run_id,
            TRANSCRIPT_SCHEMA_VERSION,
            identity.session_id.0,
            identity.track_id,
            identity.digest(),
            identity.input_digest,
            identity.engine,
            identity.engine_version,
            identity.model_id,
            identity.model_sha256,
            identity.options_digest,
            identity.reconciliation_version,
            state,
            now,
            operation_key
        ],
    )?;
    Ok(())
}

pub(super) struct ChunkRow<'a> {
    pub run_id: &'a str,
    pub sequence: i64,
    pub identity: &'a str,
    pub span_index: u32,
    pub start_nanoseconds: i64,
    pub end_nanoseconds: i64,
    pub state: TranscriptChunkState,
    pub language: Option<&'a str>,
    pub hypothesis_json: Option<&'a str>,
    pub reused_from_run: Option<&'a str>,
}

pub(super) fn insert_chunk(
    transaction: &Transaction<'_>,
    chunk: &ChunkRow<'_>,
    now: i64,
) -> Result<(), StoreError> {
    transaction.execute(
        "INSERT INTO transcript_chunks(
            run_id, sequence, identity, span_index, start_ns, end_ns, state,
            language, hypothesis_json, reused_from_run, updated_at_ms)
         VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
        params![
            chunk.run_id,
            chunk.sequence,
            chunk.identity,
            chunk.span_index,
            chunk.start_nanoseconds,
            chunk.end_nanoseconds,
            chunk.state.as_str(),
            chunk.language,
            chunk.hypothesis_json,
            chunk.reused_from_run,
            now
        ],
    )?;
    Ok(())
}

pub(super) struct RevisionRow<'a> {
    pub revision_id: &'a str,
    pub session_id: &'a str,
    pub track_id: &'a str,
    pub run_id: &'a str,
    pub finality: TranscriptFinality,
    pub reconciliation_version: &'a str,
    pub rejections_json: &'a str,
    pub discontinuities_json: &'a str,
}

pub(super) struct SegmentRow<'a> {
    pub start_nanoseconds: i64,
    pub end_nanoseconds: i64,
    pub text: &'a str,
    pub mean_probability: Option<f64>,
    pub no_speech_probability: Option<f64>,
    pub chunk_identity: &'a str,
}

/// Inserts one immutable verbatim revision and its segments, numbered from
/// zero in the order given.
pub(super) fn insert_revision(
    transaction: &Transaction<'_>,
    revision: &RevisionRow<'_>,
    segments: &[SegmentRow<'_>],
    now: i64,
) -> Result<(), StoreError> {
    transaction.execute(
        "INSERT INTO transcript_revisions(
            id, schema_version, session_id, track_id, run_id, kind, finality,
            reconciliation_version, rejections_json, discontinuities_json, created_at_ms)
         VALUES(?1, ?2, ?3, ?4, ?5, 'verbatim', ?6, ?7, ?8, ?9, ?10)",
        params![
            revision.revision_id,
            TRANSCRIPT_SCHEMA_VERSION,
            revision.session_id,
            revision.track_id,
            revision.run_id,
            revision.finality,
            revision.reconciliation_version,
            revision.rejections_json,
            revision.discontinuities_json,
            now
        ],
    )?;
    for (sequence, segment) in segments.iter().enumerate() {
        transaction.execute(
            "INSERT INTO transcript_segments(
                revision_id, sequence, start_ns, end_ns, text, mean_probability,
                no_speech_probability, chunk_identity)
             VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                revision.revision_id,
                sequence as i64,
                segment.start_nanoseconds,
                segment.end_nanoseconds,
                segment.text,
                segment.mean_probability,
                segment.no_speech_probability,
                segment.chunk_identity
            ],
        )?;
    }
    Ok(())
}

fn load_chunks(
    connection: &rusqlite::Connection,
    run_id: &str,
) -> Result<Vec<TranscriptChunk>, StoreError> {
    let mut statement = connection.prepare(
        "SELECT sequence, identity, span_index, start_ns, end_ns, state, language,
                hypothesis_json, reused_from_run
         FROM transcript_chunks WHERE run_id = ?1 ORDER BY sequence",
    )?;
    let rows = statement
        .query_map([run_id], |row| {
            Ok((
                row.get::<_, u32>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, u32>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, i64>(4)?,
                row.get::<_, String>(5)?,
                row.get::<_, Option<String>>(6)?,
                row.get::<_, Option<String>>(7)?,
                row.get::<_, Option<String>>(8)?,
            ))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    rows.into_iter()
        .map(
            |(sequence, identity, span_index, start, end, state, language, hypothesis, reused)| {
                Ok(TranscriptChunk {
                    sequence,
                    identity,
                    span_index,
                    start_nanoseconds: start,
                    end_nanoseconds: end,
                    state: TranscriptChunkState::parse(&state)?,
                    language,
                    hypothesis_json: hypothesis,
                    reused_from_run: reused,
                })
            },
        )
        .collect()
}

fn digest_fields(domain: &[u8], fields: &[&str]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(domain);
    for field in fields {
        hasher.update(b"\n");
        hasher.update((field.len() as u64).to_be_bytes());
        hasher.update(field.as_bytes());
    }
    lowercase_hex(&hasher.finalize())
}

#[cfg(test)]
#[path = "transcripts_test_support.rs"]
pub(crate) mod test_support;
#[cfg(test)]
#[path = "transcripts_tests.rs"]
mod tests;
