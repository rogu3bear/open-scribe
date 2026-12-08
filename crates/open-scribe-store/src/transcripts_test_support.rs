use super::*;
use crate::{CAF_HEADER, ImportMediaRequest, SESSIONS_DIRECTORY};
use std::fs::File;
use std::io::Write;
use std::path::{Path, PathBuf};
use tempfile::TempDir;

pub(crate) const SECOND: i64 = 1_000_000_000;

pub(crate) fn write_caf(path: &Path, frames: u64, sample: impl Fn(u64) -> i16) {
    let mut file = File::create(path).unwrap();
    file.write_all(CAF_HEADER).unwrap();
    file.write_all(b"desc").unwrap();
    file.write_all(&32_i64.to_be_bytes()).unwrap();
    file.write_all(&48_000_f64.to_bits().to_be_bytes()).unwrap();
    file.write_all(b"lpcm").unwrap();
    for value in [2_u32, 2, 1, 1, 16] {
        file.write_all(&value.to_be_bytes()).unwrap();
    }
    file.write_all(b"data").unwrap();
    file.write_all(&(-1_i64).to_be_bytes()).unwrap();
    file.write_all(&0_u32.to_be_bytes()).unwrap();
    let bytes: Vec<u8> = (0..frames)
        .flat_map(|frame| sample(frame).to_le_bytes())
        .collect();
    file.write_all(&bytes).unwrap();
    file.sync_all().unwrap();
}

pub(crate) fn sample(frame: u64) -> i16 {
    ((frame % 997) as i16 - 498) * 31
}

pub(crate) struct Fixture {
    _temp: TempDir,
    pub(crate) root: PathBuf,
    pub(crate) store: SessionStore,
    pub(crate) session: SessionId,
    pub(crate) track: String,
    pub(crate) media: PathBuf,
}

pub(crate) fn imported_fixture(frames: u64) -> Fixture {
    let temp = TempDir::new().unwrap();
    let source = temp.path().join("source.caf");
    write_caf(&source, frames, sample);
    let root = temp.path().join("Open Scribe");
    let mut store = SessionStore::open(&root).unwrap();
    let evidence = store
        .import_recoverable_caf(ImportMediaRequest {
            title: "Transcript fixture".into(),
            source_path: source,
        })
        .unwrap();
    let track = store
        .transcription_tracks(&evidence.session_id)
        .unwrap()
        .remove(0);
    let media = root
        .join(SESSIONS_DIRECTORY)
        .join(&evidence.session_id.0)
        .join(&evidence.relative_path);
    Fixture {
        _temp: temp,
        root,
        store,
        session: evidence.session_id,
        track,
        media,
    }
}

pub(crate) fn identity(fixture: &Fixture, options_digest: &str) -> TranscriptionRunIdentity {
    let input = fixture
        .store
        .transcription_input(&fixture.session, &fixture.track)
        .unwrap();
    TranscriptionRunIdentity {
        session_id: fixture.session.clone(),
        track_id: fixture.track.clone(),
        input_digest: input.input_digest,
        engine: "fixture-engine".into(),
        engine_version: "1".into(),
        model_id: "fixture-model".into(),
        model_sha256: "a".repeat(64),
        options_digest: options_digest.into(),
        reconciliation_version: "overlap-midpoint-v1".into(),
    }
}

pub(crate) fn plan() -> Vec<PlannedTranscriptChunk> {
    vec![
        PlannedTranscriptChunk {
            span_index: 0,
            start_nanoseconds: 0,
            end_nanoseconds: 2 * SECOND,
        },
        PlannedTranscriptChunk {
            span_index: 0,
            start_nanoseconds: SECOND,
            end_nanoseconds: 3 * SECOND,
        },
    ]
}

pub(crate) fn hypothesis(text: &str) -> String {
    serde_json::json!({"language": "en", "segments": [{"start_ms": 100, "end_ms": 900, "text": text}]})
        .to_string()
}

pub(super) fn segment(chunk: &TranscriptChunk, offset: i64, text: &str) -> RevisionSegmentInput {
    RevisionSegmentInput {
        start_nanoseconds: chunk.start_nanoseconds + offset,
        end_nanoseconds: chunk.start_nanoseconds + offset + SECOND / 2,
        text: text.into(),
        mean_probability: Some(0.8),
        no_speech_probability: None,
        chunk_identity: chunk.identity.clone(),
    }
}

pub(crate) fn complete_all(
    fixture: &mut Fixture,
    handle: &TranscriptionRunHandle,
    words: [&str; 2],
) -> String {
    for (chunk, word) in handle.chunks.iter().zip(words) {
        if chunk.state != TranscriptChunkState::Complete {
            fixture
                .store
                .complete_transcript_chunk(&handle.run_id, chunk.sequence, "en", &hypothesis(word))
                .unwrap();
        }
    }
    let segments = [
        segment(&handle.chunks[0], SECOND / 10, words[0]),
        segment(&handle.chunks[1], SECOND, words[1]),
    ];
    fixture
        .store
        .commit_transcript_revision(&handle.run_id, &segments, "{}", "[]")
        .unwrap()
}

pub(crate) fn transcribed_fixture(options: &str, words: [&str; 2]) -> (Fixture, String) {
    let mut fixture = imported_fixture(144_000);
    let run = fixture
        .store
        .begin_transcription_run(&identity(&fixture, options), &plan())
        .unwrap();
    let revision = complete_all(&mut fixture, &run, words);
    (fixture, revision)
}
