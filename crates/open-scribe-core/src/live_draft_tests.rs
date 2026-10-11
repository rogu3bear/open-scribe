use super::*;
use crate::transcription::tests::{BurstRecognizer, imported};
use open_scribe_asr::{Hypothesis, HypothesisSegment, RecognizerIdentity};
use open_scribe_store::SessionStore;

const SECOND: i64 = NANOSECONDS_PER_SECOND;

/// Interleaved native-rate audio: silence except a 440 Hz burst over
/// `burst` seconds, so the burst fixture recognizer reports one segment.
fn fixture_audio(rate: u32, channels: usize, seconds: f64, burst: (f64, f64)) -> Vec<f32> {
    let frames = (seconds * f64::from(rate)) as usize;
    (0..frames)
        .flat_map(|frame| {
            let time = frame as f64 / f64::from(rate);
            let value = if time >= burst.0 && time < burst.1 {
                (2.0 * std::f64::consts::PI * 440.0 * time).sin() as f32 * 0.5
            } else {
                0.0
            };
            std::iter::repeat_n(value, channels)
        })
        .collect()
}

/// Pushes `audio` as consecutive tap chunks with continuous host times.
fn push_chunks(
    session: &LiveDraftSession,
    source: TranscriptSource,
    rate: u32,
    channels: usize,
    audio: &[f32],
    origin: i64,
    dropped: u64,
) {
    // Ten-millisecond chunks divide every supported rate exactly.
    let chunk_frames = rate as usize / 100;
    for (index, chunk) in audio.chunks(chunk_frames * channels).enumerate() {
        let host = origin + (index * chunk_frames) as i64 * SECOND / i64::from(rate);
        session.push_audio(source, rate, channels as u16, chunk, host, dropped);
    }
}

fn drain(session: &LiveDraftSession) -> LiveDraftSnapshot {
    while session.recognize_pending().unwrap() {}
    session.snapshot()
}

fn fixture_session() -> LiveDraftSession {
    LiveDraftSession::new(Box::new(BurstRecognizer::new("live")), Language::English)
}

/// Test-only recognizer that answers each window with a scripted hypothesis,
/// so a test can state exactly what two windows said across a forced cut.
struct ScriptedRecognizer {
    identity: RecognizerIdentity,
    windows: VecDeque<Vec<(f64, f64, &'static str)>>,
}

impl ScriptedRecognizer {
    fn new(windows: Vec<Vec<(f64, f64, &'static str)>>) -> Self {
        Self {
            identity: RecognizerIdentity {
                engine: "scripted-fixture".into(),
                engine_version: "1".into(),
                model_id: "scripted-model".into(),
                model_sha256: "live".into(),
            },
            windows: windows.into_iter().collect(),
        }
    }
}

impl SpeechRecognizer for ScriptedRecognizer {
    fn identity(&self) -> &RecognizerIdentity {
        &self.identity
    }

    fn transcribe(
        &mut self,
        _audio: &[f32],
        _options: &DecodeOptions,
        _cancel: &AtomicBool,
    ) -> Result<Hypothesis, RecognizerError> {
        let segments = self
            .windows
            .pop_front()
            .expect("a scripted hypothesis for every window")
            .into_iter()
            .map(|(start, end, text)| HypothesisSegment {
                start_ms: (start * 1_000.0) as u32,
                end_ms: (end * 1_000.0) as u32,
                text: text.into(),
                mean_probability: Some(0.9),
                no_speech_probability: Some(0.0),
            })
            .collect();
        Ok(Hypothesis {
            language: "en".into(),
            segments,
        })
    }
}

/// Ten seconds of sustained signal: a forced cut at six seconds, then the
/// rest closes at end of input as a window that starts two seconds earlier.
fn two_windows_across_a_forced_cut(
    windows: Vec<Vec<(f64, f64, &'static str)>>,
) -> Vec<LiveDraftSegment> {
    let session = LiveDraftSession::new(
        Box::new(ScriptedRecognizer::new(windows)),
        Language::English,
    );
    let audio = fixture_audio(48_000, 1, 10.0, (0.0, 10.0));
    push_chunks(
        &session,
        TranscriptSource::Microphone,
        48_000,
        1,
        &audio,
        0,
        0,
    );
    assert_eq!(
        session.pending_windows(),
        1,
        "the first window cut at six seconds"
    );
    session.finish_input();
    assert_eq!(session.pending_windows(), 2);
    drain(&session).segments
}

fn speech(segments: &[LiveDraftSegment]) -> Vec<(i64, i64, &str)> {
    segments
        .iter()
        .filter(|segment| segment.kind == LiveDraftKind::Speech)
        .map(|segment| {
            (
                segment.start_nanoseconds,
                segment.end_nanoseconds,
                segment.text.as_str(),
            )
        })
        .collect()
}

#[test]
fn a_segment_straddling_the_forced_cut_loses_the_words_the_previous_window_reported() {
    // The second window hears the carried 4-6 s again and renders it with one
    // word changed and different punctuation; only the new words remain.
    let segments = two_windows_across_a_forced_cut(vec![
        vec![
            (0.0, 2.5, "We are checking that"),
            (2.5, 6.0, "the live draft labels \"My voice is you.\""),
        ],
        vec![
            (
                0.0,
                5.8,
                "draft labels my voice as you, keeps the timing honest, and never sends audio",
            ),
            (5.8, 6.0, "anywhere."),
        ],
    ]);
    // Six of fourteen words were repeated; the remainder starts where the
    // segment's proportional timing places its seventh word.
    let remaining_start = 4 * SECOND + 58 * SECOND / 10 * 6 / 14;
    assert_eq!(
        speech(&segments),
        [
            (0, 5 * SECOND / 2, "We are checking that"),
            (
                5 * SECOND / 2,
                6 * SECOND,
                "the live draft labels \"My voice is you.\""
            ),
            (
                remaining_start,
                98 * SECOND / 10,
                "keeps the timing honest, and never sends audio"
            ),
            (98 * SECOND / 10, 10 * SECOND, "anywhere."),
        ]
    );
}

#[test]
fn a_segment_straddling_the_forced_cut_with_new_words_is_kept_whole() {
    let segments = two_windows_across_a_forced_cut(vec![
        vec![(0.0, 6.0, "The microphone side begins first.")],
        vec![(0.0, 5.0, "Open Scribe records the meeting locally.")],
    ]);
    assert_eq!(
        speech(&segments),
        [
            (0, 6 * SECOND, "The microphone side begins first."),
            (
                4 * SECOND,
                9 * SECOND,
                "Open Scribe records the meeting locally."
            ),
        ]
    );
}

#[test]
fn a_segment_that_only_repeats_the_previous_window_is_dropped() {
    let segments = two_windows_across_a_forced_cut(vec![
        vec![(0.0, 6.0, "the live draft labels my voice as you")],
        vec![
            (0.0, 2.5, "Labels my voice as you."),
            (2.5, 6.0, "keeps the timing honest"),
        ],
    ]);
    assert_eq!(
        speech(&segments),
        [
            (0, 6 * SECOND, "the live draft labels my voice as you"),
            (13 * SECOND / 2, 10 * SECOND, "keeps the timing honest"),
        ]
    );
}

#[test]
fn fixture_frames_become_source_tagged_draft_segments_in_time_order() {
    let session = fixture_session();
    // Microphone at the device's 44.1 kHz stereo, system audio at 48 kHz mono.
    let microphone = fixture_audio(44_100, 2, 4.0, (1.0, 2.5));
    let system = fixture_audio(48_000, 1, 4.0, (1.0, 2.5));
    let microphone_origin = 10 * SECOND;
    let system_origin = microphone_origin + SECOND / 2;
    // Interleave the two sources' chunks the way a poller would see them.
    let microphone_chunks: Vec<&[f32]> = microphone.chunks(2 * 441).collect();
    let system_chunks: Vec<&[f32]> = system.chunks(480).collect();
    for index in 0..microphone_chunks.len().max(system_chunks.len()) {
        let host_offset = index as i64 * SECOND / 100;
        if let Some(chunk) = microphone_chunks.get(index) {
            let host = microphone_origin + host_offset;
            session.push_audio(TranscriptSource::Microphone, 44_100, 2, chunk, host, 0);
        }
        if let Some(chunk) = system_chunks.get(index) {
            let host = system_origin + host_offset;
            session.push_audio(TranscriptSource::SystemAudio, 48_000, 1, chunk, host, 0);
        }
    }
    assert_eq!(session.snapshot().segments, []);
    assert_eq!(
        session.pending_windows(),
        2,
        "silence after each burst closed a window"
    );

    let snapshot = drain(&session);
    assert_eq!(snapshot.pending_windows, 0);
    assert_eq!(
        snapshot.segments,
        [
            LiveDraftSegment {
                source: TranscriptSource::Microphone,
                kind: LiveDraftKind::Speech,
                start_nanoseconds: microphone_origin + SECOND,
                end_nanoseconds: microphone_origin + 5 * SECOND / 2,
                text: "burst".into(),
            },
            LiveDraftSegment {
                source: TranscriptSource::SystemAudio,
                kind: LiveDraftKind::Speech,
                start_nanoseconds: system_origin + SECOND,
                end_nanoseconds: system_origin + 5 * SECOND / 2,
                text: "burst".into(),
            },
        ]
    );
    assert!(snapshot.revision > 0);
    assert!(
        !session.recognize_pending().unwrap(),
        "nothing left to recognize"
    );
}

#[test]
fn a_rise_in_the_dropped_frame_counter_marks_a_gap_between_heard_audio() {
    let session = fixture_session();
    let origin = 20 * SECOND;
    let before = fixture_audio(48_000, 1, 3.0, (0.5, 2.0));
    push_chunks(
        &session,
        TranscriptSource::Microphone,
        48_000,
        1,
        &before,
        origin,
        0,
    );
    // The tap evicted half a second; the next chunk arrives later and the
    // counter has risen.
    let resume = origin + 3 * SECOND + SECOND / 2;
    let after = fixture_audio(48_000, 1, 3.0, (0.5, 2.0));
    push_chunks(
        &session,
        TranscriptSource::Microphone,
        48_000,
        1,
        &after,
        resume,
        24_000,
    );
    session.finish_input();

    let snapshot = drain(&session);
    let kinds: Vec<_> = snapshot
        .segments
        .iter()
        .map(|segment| {
            (
                segment.kind,
                segment.start_nanoseconds,
                segment.end_nanoseconds,
            )
        })
        .collect();
    assert_eq!(
        kinds,
        [
            (
                LiveDraftKind::Speech,
                origin + SECOND / 2,
                origin + 2 * SECOND
            ),
            (LiveDraftKind::Gap, origin + 3 * SECOND, resume),
            (
                LiveDraftKind::Speech,
                resume + SECOND / 2,
                resume + 2 * SECOND
            ),
        ]
    );
    let gap = &snapshot.segments[1];
    assert_eq!(gap.text, DROPPED_AUDIO_TEXT);
    assert_eq!(gap.source, TranscriptSource::Microphone);
}

#[test]
fn a_slow_consumer_keeps_two_windows_per_source_and_marks_the_discarded_one() {
    let session = fixture_session();
    let origin = 30 * SECOND;
    // Twenty seconds of sustained signal forces three windows (0-6 s,
    // 4-12 s, 10-18 s with two seconds carried) before anyone recognizes;
    // the queue keeps the newest two and marks the oldest as a gap.
    let audio = fixture_audio(48_000, 1, 20.0, (0.0, 20.0));
    push_chunks(
        &session,
        TranscriptSource::Microphone,
        48_000,
        1,
        &audio,
        origin,
        0,
    );
    assert_eq!(session.pending_windows(), LIVE_DRAFT_MAX_QUEUED_WINDOWS);
    // Pushing never waited on the recognizer: it ran no decode at all.
    assert_eq!(session.snapshot().segments, []);

    let snapshot = drain(&session);
    let first = &snapshot.segments[0];
    assert_eq!(first.kind, LiveDraftKind::Gap);
    assert_eq!(first.text, FELL_BEHIND_TEXT);
    assert_eq!(first.start_nanoseconds, origin);
    assert_eq!(first.end_nanoseconds, origin + 6 * SECOND);
    // The fixture reports each window's sustained tone as one word; a single
    // word spanning eight seconds cannot lie inside the two-second overlap,
    // so both windows keep their line.
    assert_eq!(
        speech(&snapshot.segments),
        [
            (origin + 4 * SECOND, origin + 12 * SECOND, "burst"),
            (origin + 10 * SECOND, origin + 18 * SECOND, "burst"),
        ],
        "{:?}",
        snapshot.segments
    );
    assert_eq!(snapshot.pending_windows, 0);
}

#[test]
fn the_live_path_touches_no_transcription_run_or_revision() {
    let imported = imported(4);
    let runs_before = imported
        .store
        .transcription_runs(&imported.session)
        .unwrap();
    let revisions_before = imported
        .store
        .transcript_revisions(&imported.session)
        .unwrap();
    assert!(runs_before.is_empty() && revisions_before.is_empty());

    let session = fixture_session();
    let audio = fixture_audio(48_000, 1, 4.0, (1.0, 2.5));
    push_chunks(
        &session,
        TranscriptSource::Microphone,
        48_000,
        1,
        &audio,
        SECOND,
        0,
    );
    session.finish_input();
    let snapshot = drain(&session);
    assert_eq!(snapshot.segments.len(), 1);

    let reopened = SessionStore::open(&imported.root).unwrap();
    assert!(
        reopened
            .transcription_runs(&imported.session)
            .unwrap()
            .is_empty()
    );
    assert!(
        reopened
            .transcript_revisions(&imported.session)
            .unwrap()
            .is_empty()
    );
    assert!(
        reopened
            .transcript_document(&imported.session)
            .unwrap()
            .is_empty()
    );
    assert!(
        imported
            .store
            .transcription_runs(&imported.session)
            .unwrap()
            .is_empty()
    );

    // Architectural witness: the module cannot reach the store at all.
    let source = include_str!("live_draft.rs");
    assert!(!source.contains("open_scribe_store"));
    assert!(!source.contains("commit_transcript_revision"));
    assert!(!source.contains("begin_transcription_run"));
}

#[test]
fn cancellation_stops_both_input_and_recognition() {
    let session = fixture_session();
    let audio = fixture_audio(48_000, 1, 4.0, (1.0, 2.5));
    push_chunks(
        &session,
        TranscriptSource::SystemAudio,
        48_000,
        1,
        &audio,
        SECOND,
        0,
    );
    assert_eq!(session.pending_windows(), 1);
    session.cancel();
    assert!(session.is_cancelled());
    push_chunks(
        &session,
        TranscriptSource::SystemAudio,
        48_000,
        1,
        &audio,
        9 * SECOND,
        0,
    );
    assert_eq!(
        session.pending_windows(),
        1,
        "audio after cancel is ignored"
    );
    assert_eq!(session.recognize_pending(), Err(RecognizerError::Cancelled));
    assert_eq!(session.snapshot().segments, []);
}
