//! Human-confirmed people and turn attribution over immutable transcript
//! revisions. Source topology still labels unassigned turns. Merge and split
//! reassign selected turns and keep every earlier assignment. Nothing here
//! infers a person's identity, clusters voices, or changes recorded audio.

use super::conversation_titles::{TITLE_COLUMNS, TITLE_JOIN};
use super::transcript_review::{
    MAX_SEARCH_RESULTS, SearchRow, checked_speaker_label, require_reviewable_session,
};
use super::{SessionStore, StoreError, TrackSourceKind, wall_time_milliseconds};
use open_scribe_types::SessionId;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use std::collections::{BTreeMap, BTreeSet};
use uuid::Uuid;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct NamedTranscriptSpeaker {
    pub id: String,
    pub label: String,
    /// Selected Final turns currently attributed to this person, not the
    /// count of historical assignments or source tracks.
    pub selected_turns: u32,
}

/// Latest human identity and display name for one immutable revision turn.
pub(super) struct TurnSpeaker {
    pub id: String,
    pub label: String,
}

/// One selected turn a person can merge or split. The revision and sequence
/// identify that exact passage.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct NamedSpeakerTurn {
    pub revision_id: String,
    pub sequence: u32,
}

/// One stored assignment of a selected turn. A null speaker is the source name.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct NamedSpeakerTurnRevision {
    pub label: String,
    pub origin: super::SpeakerLabelOrigin,
    pub speaker_id: Option<String>,
    pub created_at_ms: i64,
}

/// The source-derived name plus every stored assignment for one selected turn,
/// oldest first. A turn nobody has named has an empty `revisions` list.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct NamedSpeakerTurnHistory {
    pub revision_id: String,
    pub sequence: u32,
    pub track_id: String,
    pub source_default_label: String,
    pub revisions: Vec<NamedSpeakerTurnRevision>,
}

type TurnSpeakers = BTreeMap<(String, u32), TurnSpeaker>;

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum TranscriptSpeakerAssignment {
    Existing(String),
    New(String),
    Source,
}

pub(super) fn apply_schema(tx: &Transaction<'_>) -> Result<(), StoreError> {
    tx.execute_batch(
        "CREATE TABLE IF NOT EXISTS transcript_named_speakers (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            created_at_ms INTEGER NOT NULL,
            UNIQUE(id, session_id)
        );
        CREATE TABLE IF NOT EXISTS transcript_speaker_names (
            id TEXT PRIMARY KEY,
            speaker_id TEXT NOT NULL REFERENCES transcript_named_speakers(id) ON DELETE CASCADE,
            label TEXT NOT NULL,
            search_label TEXT NOT NULL,
            created_at_ms INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS transcript_speaker_names_by_person
            ON transcript_speaker_names(speaker_id);
        CREATE TABLE IF NOT EXISTS transcript_turn_speakers (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            revision_id TEXT NOT NULL,
            sequence INTEGER NOT NULL,
            speaker_id TEXT,
            created_at_ms INTEGER NOT NULL,
            FOREIGN KEY(revision_id, sequence)
                REFERENCES transcript_segments(revision_id, sequence) ON DELETE CASCADE,
            FOREIGN KEY(speaker_id, session_id)
                REFERENCES transcript_named_speakers(id, session_id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS transcript_turn_speakers_by_segment
            ON transcript_turn_speakers(session_id, revision_id, sequence);
        CREATE TRIGGER IF NOT EXISTS transcript_named_speakers_append_only
            BEFORE UPDATE ON transcript_named_speakers
            BEGIN SELECT RAISE(ABORT, 'speaker identities are immutable'); END;
        CREATE TRIGGER IF NOT EXISTS transcript_speaker_names_append_only
            BEFORE UPDATE ON transcript_speaker_names
            BEGIN SELECT RAISE(ABORT, 'speaker names are append-only'); END;
        CREATE TRIGGER IF NOT EXISTS transcript_turn_speakers_append_only
            BEFORE UPDATE ON transcript_turn_speakers
            BEGIN SELECT RAISE(ABORT, 'turn assignments are append-only'); END;
        CREATE TRIGGER IF NOT EXISTS turn_speaker_selection_epoch
            AFTER INSERT ON transcript_turn_speakers BEGIN
            INSERT INTO transcript_selection_epochs(session_id, track_id, epoch)
            SELECT NEW.session_id, track_id, 1 FROM transcript_revisions
            WHERE id = NEW.revision_id
            ON CONFLICT(session_id, track_id) DO UPDATE SET epoch = epoch + 1;
        END;
        CREATE TRIGGER IF NOT EXISTS named_speaker_selection_epoch
            AFTER INSERT ON transcript_speaker_names BEGIN
            INSERT INTO transcript_selection_epochs(session_id, track_id, epoch)
            SELECT DISTINCT turns.session_id, revisions.track_id, 1
            FROM transcript_turn_speakers AS turns
            JOIN transcript_revisions AS revisions ON revisions.id = turns.revision_id
            WHERE turns.speaker_id = NEW.speaker_id
            ON CONFLICT(session_id, track_id) DO UPDATE SET epoch = epoch + 1;
        END;",
    )?;
    Ok(())
}

pub(super) const ASSIGNMENT_NAME_MIGRATION: i64 = 22;

pub(super) fn apply_assignment_name_schema(tx: &Transaction<'_>) -> Result<(), StoreError> {
    tx.execute_batch(
        "CREATE TABLE IF NOT EXISTS transcript_turn_speaker_names (
            assignment_id TEXT PRIMARY KEY NOT NULL REFERENCES transcript_turn_speakers(id) ON DELETE CASCADE,
            name_id TEXT NOT NULL REFERENCES transcript_speaker_names(id) ON DELETE CASCADE
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS turn_speaker_names_by_name
            ON transcript_turn_speaker_names(name_id);
        CREATE TRIGGER IF NOT EXISTS bind_turn_speaker_name
            AFTER INSERT ON transcript_turn_speakers WHEN NEW.speaker_id IS NOT NULL BEGIN
            INSERT INTO transcript_turn_speaker_names(assignment_id, name_id)
            VALUES (NEW.id, (SELECT id FROM transcript_speaker_names
                             WHERE speaker_id = NEW.speaker_id ORDER BY rowid DESC LIMIT 1));
        END;
        CREATE TRIGGER IF NOT EXISTS transcript_turn_speaker_names_append_only
            BEFORE UPDATE ON transcript_turn_speaker_names
            BEGIN SELECT RAISE(ABORT, 'assignment name revisions are immutable'); END;",
    )?;
    let already_applied: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version = ?1)",
        [ASSIGNMENT_NAME_MIGRATION],
        |row| row.get(0),
    )?;
    if !already_applied {
        // Older libraries recorded millisecond timestamps only. Freeze the name their
        // history previously displayed, including their tie-break for equal timestamps.
        tx.execute(
            "INSERT INTO transcript_turn_speaker_names(assignment_id, name_id)
             SELECT turns.id, names.id FROM transcript_turn_speakers AS turns
             JOIN transcript_speaker_names AS names ON names.rowid = (
                SELECT candidate.rowid FROM transcript_speaker_names AS candidate
                WHERE candidate.speaker_id = turns.speaker_id
                  AND candidate.created_at_ms <= turns.created_at_ms
                ORDER BY candidate.created_at_ms DESC, candidate.rowid DESC LIMIT 1)
             WHERE turns.speaker_id IS NOT NULL
             ON CONFLICT(assignment_id) DO NOTHING",
            [],
        )?;
    }
    Ok(())
}

fn append_speaker_name(tx: &Transaction<'_>, id: &str, label: &str) -> Result<(), StoreError> {
    tx.execute(
        "INSERT INTO transcript_speaker_names(id, speaker_id, label, search_label, created_at_ms)
         VALUES(?1, ?2, ?3, ?4, ?5)",
        params![
            Uuid::now_v7().to_string(),
            id,
            label,
            label.to_lowercase(),
            wall_time_milliseconds()
        ],
    )?;
    Ok(())
}

fn create_speaker(
    tx: &Transaction<'_>,
    session: &SessionId,
    label: &str,
) -> Result<String, StoreError> {
    let id = Uuid::now_v7().to_string();
    tx.execute(
        "INSERT INTO transcript_named_speakers(id, session_id, created_at_ms) VALUES(?1, ?2, ?3)",
        params![id, session.0, wall_time_milliseconds()],
    )?;
    append_speaker_name(tx, &id, label)?;
    Ok(id)
}

fn append_turn_assignment(
    tx: &Transaction<'_>,
    session: &SessionId,
    revision_id: &str,
    sequence: u32,
    speaker_id: Option<&str>,
) -> Result<(), StoreError> {
    tx.execute(
        "INSERT INTO transcript_turn_speakers(id, session_id, revision_id, sequence, speaker_id, created_at_ms)
         VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
        params![Uuid::now_v7().to_string(), session.0, revision_id, sequence, speaker_id, wall_time_milliseconds()],
    )?;
    Ok(())
}

fn latest_turn(session: &str, revision: &str, sequence: &str) -> String {
    format!(
        "(SELECT latest.rowid FROM transcript_turn_speakers AS latest
          WHERE latest.session_id = {session} AND latest.revision_id = {revision}
            AND latest.sequence = {sequence}
          ORDER BY latest.rowid DESC LIMIT 1)"
    )
}

fn latest_name(speaker: &str) -> String {
    format!(
        "(SELECT latest_name.rowid FROM transcript_speaker_names AS latest_name
          WHERE latest_name.speaker_id = {speaker}
          ORDER BY latest_name.rowid DESC LIMIT 1)"
    )
}

/// Each passage's latest person and that person's latest name.
pub(super) fn turn_speakers(
    connection: &Connection,
    session_id: &str,
) -> Result<TurnSpeakers, StoreError> {
    let mut statement = connection.prepare_cached(&format!(
        "SELECT turns.revision_id, turns.sequence, turns.speaker_id, names.label
         FROM transcript_turn_speakers AS turns
         JOIN transcript_speaker_names AS names ON names.rowid = {name}
         WHERE turns.session_id = ?1 AND turns.speaker_id IS NOT NULL
           AND turns.rowid = {turn}",
        name = latest_name("turns.speaker_id"),
        turn = latest_turn("turns.session_id", "turns.revision_id", "turns.sequence"),
    ))?;
    statement
        .query_map([session_id], |row| {
            Ok((
                (row.get(0)?, row.get(1)?),
                TurnSpeaker {
                    id: row.get(2)?,
                    label: row.get(3)?,
                },
            ))
        })?
        .collect::<Result<_, _>>()
        .map_err(StoreError::from)
}

impl SessionStore {
    /// Finds selected Final turns by a confirmed person's name. This is a
    /// literal Unicode-lowercased prefix, not FTS syntax or inferred identity.
    /// The text index remains an index of effective transcript text only.
    pub fn search_transcripts_by_speaker(
        &self,
        name: &str,
        session: Option<&SessionId>,
        limit: u32,
    ) -> Result<Vec<super::TranscriptSearchHit>, StoreError> {
        let name = name.trim();
        if name.is_empty() {
            return Ok(Vec::new());
        }
        let name = checked_speaker_label(name)?.to_lowercase();
        let pattern = format!(
            "{}%",
            name.replace('\\', "\\\\")
                .replace('%', "\\%")
                .replace('_', "\\_")
        );
        let effective = super::transcript_review::EFFECTIVE_TEXT;
        let mut statement = self.connection.prepare(&format!(
            "SELECT sessions.id, segments.revision_id, revisions.track_id,
                    segments.sequence, segments.start_ns, segments.end_ns, {effective},
                    {TITLE_COLUMNS}
             FROM transcript_selections AS selections
             JOIN sessions ON sessions.id = selections.session_id
             {TITLE_JOIN}
             JOIN transcript_revisions AS revisions ON revisions.id = selections.revision_id
             JOIN transcript_segments AS segments ON segments.revision_id = revisions.id
             JOIN transcript_turn_speakers AS turns ON turns.rowid = {turn}
             JOIN transcript_speaker_names AS names ON names.rowid = {name}
             WHERE names.search_label LIKE ?1 ESCAPE '\\'
               AND sessions.lifecycle <> 'deleted'
               AND (?2 IS NULL OR sessions.id = ?2)
               AND NOT EXISTS(SELECT 1 FROM session_deletion_intents WHERE session_id = sessions.id)
             ORDER BY sessions.created_at_ms DESC, sessions.id, segments.start_ns, segments.sequence
             LIMIT ?3",
            turn = latest_turn("sessions.id", "segments.revision_id", "segments.sequence"),
            name = latest_name("turns.speaker_id"),
        ))?;
        let rows = statement
            .query_map(
                params![
                    pattern,
                    session.map(|id| &id.0),
                    limit.clamp(1, MAX_SEARCH_RESULTS)
                ],
                SearchRow::read,
            )?
            .collect::<Result<Vec<_>, _>>()?;
        rows.into_iter().map(SearchRow::resolve).collect()
    }

    /// Assigns one *currently selected* turn. The exact revision/sequence
    /// guards a stale sheet and prevents copying identity by ordinal after
    /// reprocessing. A new person and their first assignment commit together.
    pub fn assign_transcript_speaker(
        &mut self,
        session: &SessionId,
        revision_id: &str,
        sequence: u32,
        assignment: &TranscriptSpeakerAssignment,
    ) -> Result<Option<String>, StoreError> {
        let _writer = self.write_guard()?;
        let tx = self.connection.transaction()?;
        require_reviewable_session(&tx, &session.0)?;
        let selected: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM transcript_selections AS selections
             JOIN transcript_segments AS segments ON segments.revision_id = selections.revision_id
             WHERE selections.session_id = ?1 AND segments.revision_id = ?2
               AND segments.sequence = ?3)",
            params![session.0, revision_id, sequence],
            |row| row.get(0),
        )?;
        if !selected {
            return Err(StoreError::InvalidRequest(
                "the selected transcript turn changed",
            ));
        }
        let speaker_id = match assignment {
            TranscriptSpeakerAssignment::Source => None,
            TranscriptSpeakerAssignment::Existing(id) => {
                let owned: bool = tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM transcript_named_speakers
                     WHERE id = ?1 AND session_id = ?2)",
                    params![id, session.0],
                    |row| row.get(0),
                )?;
                if !owned {
                    return Err(StoreError::InvalidRequest(
                        "the speaker belongs to another conversation",
                    ));
                }
                Some(id.clone())
            }
            TranscriptSpeakerAssignment::New(label) => {
                let label = checked_speaker_label(label)?;
                Some(create_speaker(&tx, session, label)?)
            }
        };
        let current: Option<String> = tx
            .query_row(
                "SELECT speaker_id FROM transcript_turn_speakers
                 WHERE session_id = ?1 AND revision_id = ?2 AND sequence = ?3
                 ORDER BY rowid DESC LIMIT 1",
                params![session.0, revision_id, sequence],
                |row| row.get(0),
            )
            .optional()?
            .flatten();
        if current != speaker_id {
            append_turn_assignment(&tx, session, revision_id, sequence, speaker_id.as_deref())?;
        }
        tx.commit()?;
        Ok(speaker_id)
    }

    /// Rename the confirmed identity; every assigned turn follows the
    /// latest append, including after restart. Equal labels are allowed:
    /// two people with the same name remain distinct identities.
    pub fn rename_transcript_speaker(
        &mut self,
        session: &SessionId,
        speaker_id: &str,
        label: &str,
    ) -> Result<(), StoreError> {
        let _writer = self.write_guard()?;
        let label = checked_speaker_label(label)?;
        let tx = self.connection.transaction()?;
        require_reviewable_session(&tx, &session.0)?;
        let current: Option<String> = tx
            .query_row(
                "SELECT names.label FROM transcript_named_speakers AS speakers
             JOIN transcript_speaker_names AS names ON names.speaker_id = speakers.id
             WHERE speakers.id = ?1 AND speakers.session_id = ?2
             ORDER BY names.rowid DESC LIMIT 1",
                params![speaker_id, session.0],
                |row| row.get(0),
            )
            .optional()?;
        let current = current.ok_or(StoreError::InvalidRequest(
            "speaker not found in this conversation",
        ))?;
        if current != label {
            append_speaker_name(&tx, speaker_id, label)?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn named_transcript_speakers(
        &self,
        session: &SessionId,
    ) -> Result<Vec<NamedTranscriptSpeaker>, StoreError> {
        let assignments = turn_speakers(&self.connection, &session.0)?;
        let mut statement = self.connection.prepare(&format!(
            "SELECT speakers.id, names.label FROM transcript_named_speakers AS speakers
             JOIN transcript_speaker_names AS names ON names.rowid = {name}
             WHERE speakers.session_id = ?1 ORDER BY names.label COLLATE NOCASE, speakers.id",
            name = latest_name("speakers.id"),
        ))?;
        let people = statement
            .query_map([&session.0], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        let selected: std::collections::BTreeSet<String> = self
            .connection
            .prepare("SELECT revision_id FROM transcript_selections WHERE session_id = ?1")?
            .query_map([&session.0], |row| row.get(0))?
            .collect::<Result<_, _>>()?;
        Ok(people
            .into_iter()
            .map(|(id, label)| {
                let selected_turns = assignments
                    .iter()
                    .filter(|((revision, _), speaker)| {
                        selected.contains(revision) && speaker.id == id
                    })
                    .count() as u32;
                NamedTranscriptSpeaker {
                    id,
                    label,
                    selected_turns,
                }
            })
            .collect())
    }

    /// Moves every currently selected turn of `absorb_id` onto `keep_id`.
    /// Both people remain. Repeated merges insert nothing and return zero.
    /// Audio, verbatim text, source-track labels, and clustering are untouched.
    pub fn merge_named_speakers(
        &mut self,
        session: &SessionId,
        keep_id: &str,
        absorb_id: &str,
    ) -> Result<u32, StoreError> {
        if keep_id == absorb_id {
            return Err(StoreError::InvalidRequest(
                "a speaker cannot merge into themself",
            ));
        }
        let _writer = self.write_guard()?;
        let tx = self.connection.transaction()?;
        require_reviewable_session(&tx, &session.0)?;
        for id in [keep_id, absorb_id] {
            let owned: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM transcript_named_speakers
                 WHERE id = ?1 AND session_id = ?2)",
                params![id, session.0],
                |row| row.get(0),
            )?;
            if !owned {
                return Err(StoreError::InvalidRequest(
                    "speaker not found in this conversation",
                ));
            }
        }
        let turns = {
            let mut statement = tx.prepare(&format!(
                "SELECT segments.revision_id, segments.sequence
                 FROM transcript_selections AS selections
                 JOIN transcript_revisions AS revisions ON revisions.id = selections.revision_id
                 JOIN transcript_segments AS segments
                   ON segments.revision_id = selections.revision_id
                 JOIN transcript_turn_speakers AS turns ON turns.rowid = {turn}
                 WHERE selections.session_id = ?1
                   AND revisions.finality = 'final'
                   AND turns.speaker_id = ?2
                 ORDER BY segments.revision_id, segments.sequence",
                turn = latest_turn(
                    "selections.session_id",
                    "segments.revision_id",
                    "segments.sequence"
                ),
            ))?;
            statement
                .query_map(params![session.0, absorb_id], |row| {
                    Ok((row.get::<_, String>(0)?, row.get::<_, u32>(1)?))
                })?
                .collect::<Result<Vec<_>, _>>()?
        };
        for (revision_id, sequence) in &turns {
            append_turn_assignment(&tx, session, revision_id, *sequence, Some(keep_id))?;
        }
        tx.commit()?;
        u32::try_from(turns.len()).map_err(|_| StoreError::InvalidRequest("too many passages"))
    }

    /// Gives a strict subset of one person's selected turns to a new person.
    /// At least one selected turn stays. Prior assignment rows stay in place.
    pub fn split_named_speaker(
        &mut self,
        session: &SessionId,
        speaker_id: &str,
        turns: &[NamedSpeakerTurn],
        label: &str,
    ) -> Result<String, StoreError> {
        if turns.is_empty() {
            return Err(StoreError::InvalidRequest(
                "a split needs at least one passage",
            ));
        }
        let label = checked_speaker_label(label)?;
        let mut seen = BTreeSet::new();
        for turn in turns {
            if !seen.insert((turn.revision_id.clone(), turn.sequence)) {
                return Err(StoreError::InvalidRequest(
                    "a split lists the same passage twice",
                ));
            }
        }
        let _writer = self.write_guard()?;
        let tx = self.connection.transaction()?;
        require_reviewable_session(&tx, &session.0)?;
        let owned: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM transcript_named_speakers
             WHERE id = ?1 AND session_id = ?2)",
            params![speaker_id, session.0],
            |row| row.get(0),
        )?;
        if !owned {
            return Err(StoreError::InvalidRequest(
                "speaker not found in this conversation",
            ));
        }
        for turn in turns {
            let belongs: bool = tx.query_row(
                &format!(
                    "SELECT EXISTS(
                        SELECT 1
                        FROM transcript_selections AS selections
                        JOIN transcript_revisions AS revisions
                          ON revisions.id = selections.revision_id
                        JOIN transcript_segments AS segments
                          ON segments.revision_id = selections.revision_id
                         AND segments.revision_id = ?2
                         AND segments.sequence = ?3
                        JOIN transcript_turn_speakers AS turns ON turns.rowid = {turn}
                        WHERE selections.session_id = ?1
                          AND revisions.finality = 'final'
                          AND turns.speaker_id = ?4)",
                    turn = latest_turn(
                        "selections.session_id",
                        "segments.revision_id",
                        "segments.sequence"
                    ),
                ),
                params![session.0, turn.revision_id, turn.sequence, speaker_id],
                |row| row.get(0),
            )?;
            if !belongs {
                return Err(StoreError::InvalidRequest(
                    "the passage is not a selected turn of this person",
                ));
            }
        }
        let selected_turns: i64 = tx.query_row(
            &format!(
                "SELECT COUNT(*)
                 FROM transcript_selections AS selections
                 JOIN transcript_revisions AS revisions ON revisions.id = selections.revision_id
                 JOIN transcript_segments AS segments
                   ON segments.revision_id = selections.revision_id
                 JOIN transcript_turn_speakers AS turns ON turns.rowid = {turn}
                 WHERE selections.session_id = ?1
                   AND revisions.finality = 'final'
                   AND turns.speaker_id = ?2",
                turn = latest_turn(
                    "selections.session_id",
                    "segments.revision_id",
                    "segments.sequence"
                ),
            ),
            params![session.0, speaker_id],
            |row| row.get(0),
        )?;
        if i64::try_from(turns.len()).unwrap_or(i64::MAX) >= selected_turns {
            return Err(StoreError::InvalidRequest(
                "a split must leave one passage with this person",
            ));
        }
        let id = create_speaker(&tx, session, label)?;
        for turn in turns {
            append_turn_assignment(&tx, session, &turn.revision_id, turn.sequence, Some(&id))?;
        }
        tx.commit()?;
        Ok(id)
    }

    /// Selected final passages, oldest assignment first. `source_default_label`
    /// comes from the source kind even when nobody has named the passage.
    /// A stored null speaker is one revision of that source name. A name is
    /// the one in effect at the assignment, so a later rename does not
    /// rewrite the line. A passage with no stored assignment has an empty
    /// `revisions` list.
    pub fn named_speaker_turn_history(
        &self,
        session: &SessionId,
    ) -> Result<Vec<NamedSpeakerTurnHistory>, StoreError> {
        let mut statement = self.connection.prepare(
            "SELECT segments.revision_id, segments.sequence, revisions.track_id, sources.kind,
                    turns.speaker_id, turns.created_at_ms, names.label
             FROM transcript_selections AS selections
             JOIN transcript_revisions AS revisions ON revisions.id = selections.revision_id
             JOIN transcript_segments AS segments
               ON segments.revision_id = selections.revision_id
             JOIN tracks ON tracks.id = revisions.track_id
             JOIN sources ON sources.id = tracks.source_id
             LEFT JOIN transcript_turn_speakers AS turns
               ON turns.session_id = selections.session_id
              AND turns.revision_id = segments.revision_id
              AND turns.sequence = segments.sequence
             LEFT JOIN transcript_turn_speaker_names AS bound ON bound.assignment_id = turns.id
             LEFT JOIN transcript_speaker_names AS names
               ON names.id = bound.name_id AND names.speaker_id = turns.speaker_id
             WHERE selections.session_id = ?1 AND revisions.finality = 'final'
             ORDER BY segments.start_ns, revisions.track_id, segments.sequence,
                      turns.rowid",
        )?;
        let rows = statement
            .query_map([&session.0], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, u32>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, TrackSourceKind>(3)?,
                    row.get::<_, Option<String>>(4)?,
                    row.get::<_, Option<i64>>(5)?,
                    row.get::<_, Option<String>>(6)?,
                ))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        let mut histories: Vec<NamedSpeakerTurnHistory> = Vec::new();
        for (revision_id, sequence, track_id, source_kind, speaker_id, created_at_ms, label) in rows
        {
            let same_turn = histories.last().is_some_and(|history| {
                history.revision_id == revision_id && history.sequence == sequence
            });
            if !same_turn {
                histories.push(NamedSpeakerTurnHistory {
                    revision_id,
                    sequence,
                    track_id,
                    source_default_label: source_kind.default_speaker_label().to_owned(),
                    revisions: Vec::new(),
                });
            }
            let Some(created_at_ms) = created_at_ms else {
                continue;
            };
            let Some(history) = histories.last_mut() else {
                continue;
            };
            let revision = match speaker_id {
                Some(speaker_id) => NamedSpeakerTurnRevision {
                    label: label.ok_or(StoreError::IntegrityMismatch(
                        "named speaker assignment has no name at that time",
                    ))?,
                    origin: super::SpeakerLabelOrigin::Human,
                    speaker_id: Some(speaker_id),
                    created_at_ms,
                },
                None => NamedSpeakerTurnRevision {
                    label: history.source_default_label.clone(),
                    origin: super::SpeakerLabelOrigin::SourceDefault,
                    speaker_id: None,
                    created_at_ms,
                },
            };
            history.revisions.push(revision);
        }
        Ok(histories)
    }
}

#[cfg(test)]
#[path = "transcript_speakers_tests.rs"]
mod tests;
