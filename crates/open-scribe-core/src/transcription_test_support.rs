use super::{TranscriptionError, TranscriptionOutcome, plan_windows, transcribe_track};
use open_scribe_asr::{
    DecodeOptions, Hypothesis, HypothesisSegment, Language, MODEL_SAMPLE_RATE_HZ,
    RECONCILIATION_VERSION, RecognizerError, RecognizerIdentity, SOURCE_SAMPLE_RATE_HZ,
    SpeechRecognizer,
};
use open_scribe_store::{
    ImportMediaRequest, PackageRestoreRequest, RestoredMarker, RestoredSegment, RestoredTrack,
    SessionOrigin, SessionStore, TranscriptionRunIdentity,
};
use open_scribe_types::SessionId;
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use tempfile::TempDir;

pub(crate) const SECOND: i64 = 1_000_000_000;
pub(crate) const BURSTS_SECONDS: [f64; 3] = [5.0, 25.0, 60.0];
pub(crate) const BURST_LENGTH_SECONDS: f64 = 1.5;

/// Test-only recognizer: reports each sustained tone burst as one segment.
/// It is deterministic evidence plumbing, never a product capability.
pub(crate) struct BurstRecognizer {
    identity: RecognizerIdentity,
    pub(crate) calls: usize,
    fail_on_call: Option<(usize, RecognizerError)>,
}

impl BurstRecognizer {
    pub(crate) fn new(model_sha256: &str) -> Self {
        Self {
            identity: RecognizerIdentity {
                engine: "burst-fixture".into(),
                engine_version: "1".into(),
                model_id: "burst-model".into(),
                model_sha256: model_sha256.into(),
            },
            calls: 0,
            fail_on_call: None,
        }
    }

    pub(crate) fn failing(model_sha256: &str, call: usize, error: RecognizerError) -> Self {
        Self {
            fail_on_call: Some((call, error)),
            ..Self::new(model_sha256)
        }
    }

    pub(crate) fn with_model_id(mut self, model_id: &str) -> Self {
        self.identity.model_id = model_id.to_owned();
        self
    }
}

impl SpeechRecognizer for BurstRecognizer {
    fn identity(&self) -> &RecognizerIdentity {
        &self.identity
    }

    fn transcribe(
        &mut self,
        audio: &[f32],
        _options: &DecodeOptions,
        cancel: &AtomicBool,
    ) -> Result<Hypothesis, RecognizerError> {
        self.calls += 1;
        if let Some((call, error)) = self.fail_on_call
            && call == self.calls
        {
            if error == RecognizerError::Cancelled {
                cancel.store(true, Ordering::Release);
            }
            return Err(error);
        }
        assert!(audio.len() <= 30 * MODEL_SAMPLE_RATE_HZ as usize);
        let frame = MODEL_SAMPLE_RATE_HZ as usize / 10;
        let mut segments = Vec::new();
        let mut open: Option<usize> = None;
        for (index, window) in audio.chunks(frame).enumerate() {
            let rms = (window.iter().map(|value| value * value).sum::<f32>() / window.len() as f32)
                .sqrt();
            match (rms > 0.05, open) {
                (true, None) => open = Some(index),
                (false, Some(start)) => {
                    segments.push(segment(start, index));
                    open = None;
                }
                _ => {}
            }
        }
        if let Some(start) = open {
            segments.push(segment(start, audio.len().div_ceil(frame)));
        }
        Ok(Hypothesis {
            language: "en".into(),
            segments,
        })
    }
}

fn segment(start_frame: usize, end_frame: usize) -> HypothesisSegment {
    HypothesisSegment {
        start_ms: (start_frame * 100) as u32,
        end_ms: (end_frame * 100) as u32,
        text: "burst".into(),
        mean_probability: Some(0.9),
        no_speech_probability: Some(0.0),
    }
}

pub(crate) struct Imported {
    pub(crate) temp: TempDir,
    pub(crate) root: PathBuf,
    pub(crate) store: SessionStore,
    pub(crate) session: SessionId,
    pub(crate) track: String,
    pub(crate) media: PathBuf,
}

pub(crate) fn imported(seconds: u64) -> Imported {
    let temp = TempDir::new().unwrap();
    let source = temp.path().join("bursts.caf");
    write_burst_caf(&source, seconds * u64::from(SOURCE_SAMPLE_RATE_HZ));
    let root = temp.path().join("Open Scribe");
    let mut store = SessionStore::open(&root).unwrap();
    let evidence = store
        .import_recoverable_caf(ImportMediaRequest {
            title: "Bursts".into(),
            source_path: source,
        })
        .unwrap();
    let track = store
        .transcription_tracks(&evidence.session_id)
        .unwrap()
        .remove(0);
    let media = root
        .join("Sessions")
        .join(&evidence.session_id.0)
        .join(&evidence.relative_path);
    Imported {
        temp,
        root,
        store,
        session: evidence.session_id,
        track,
        media,
    }
}

pub(crate) fn write_burst_caf(path: &Path, frames: u64) {
    let mut file = File::create(path).unwrap();
    file.write_all(b"caff\0\x01\0\0desc").unwrap();
    file.write_all(&32_i64.to_be_bytes()).unwrap();
    file.write_all(&48_000_f64.to_bits().to_be_bytes()).unwrap();
    file.write_all(b"lpcm").unwrap();
    for value in [2_u32, 2, 1, 1, 16] {
        file.write_all(&value.to_be_bytes()).unwrap();
    }
    file.write_all(b"data").unwrap();
    file.write_all(&(-1_i64).to_be_bytes()).unwrap();
    file.write_all(&0_u32.to_be_bytes()).unwrap();
    let rate = f64::from(SOURCE_SAMPLE_RATE_HZ);
    let bytes: Vec<u8> = (0..frames)
        .flat_map(|frame| {
            let time = frame as f64 / rate;
            let active = BURSTS_SECONDS
                .iter()
                .any(|start| time >= *start && time < start + BURST_LENGTH_SECONDS);
            let value = if active {
                ((2.0 * std::f64::consts::PI * 1_000.0 * time).sin() * 12_000.0) as i16
            } else {
                0
            };
            value.to_le_bytes()
        })
        .collect();
    file.write_all(&bytes).unwrap();
    file.sync_all().unwrap();
}

pub(crate) fn run(
    imported: &mut Imported,
    recognizer: &mut BurstRecognizer,
) -> Result<TranscriptionOutcome, TranscriptionError> {
    transcribe_track(
        &mut imported.store,
        recognizer,
        &DecodeOptions::final_pass(Language::English),
        &imported.session,
        &imported.track,
        &AtomicBool::new(false),
        &mut |_| {},
    )
}

/// A capture with a gap between two microphone segments, a system-audio
/// track, and a marker, restored into a library as a package would be.
pub(crate) fn captured(temp: &TempDir) -> (SessionStore, SessionId, String) {
    let files = temp.path().join("capture");
    fs::create_dir(&files).unwrap();
    let segment = |name: &str, sequence: u64, start: i64, seconds: u64| {
        let path = files.join(format!("{name}.caf"));
        write_burst_caf(&path, seconds * 48_000);
        let bytes = fs::read(&path).unwrap();
        RestoredSegment {
            source_segment_id: name.into(),
            sequence,
            start_nanoseconds: start,
            sample_count: seconds * 48_000,
            channels: 1,
            media_format: "caf-pcm-s16le".into(),
            byte_length: bytes.len() as u64,
            digest_sha256: Sha256::digest(&bytes)
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect(),
            path,
        }
    };
    let track = |id: &str, kind: &str, segments: Vec<RestoredSegment>| RestoredTrack {
        source_track_id: id.into(),
        source_id: format!("source-{id}"),
        source_kind: kind.into(),
        human_speaker_label: None,
        segments,
        transcript: None,
    };
    let mut store = SessionStore::open(temp.path().join("Open Scribe")).unwrap();
    let session = store
        .restore_portable_session(&PackageRestoreRequest {
            title: "Captured call".into(),
            origin: SessionOrigin::Capture,
            source_session_id: "earlier-mac-session".into(),
            source_created_at_ms: 0,
            package_sha256: "e".repeat(64),
            tracks: vec![
                track(
                    "mic",
                    "microphone",
                    vec![
                        segment("mic-0", 0, 0, 12),
                        segment("mic-1", 1, 15 * SECOND, 12),
                    ],
                ),
                track("sys", "system_audio", vec![segment("sys-0", 0, SECOND, 6)]),
            ],
            markers: vec![RestoredMarker {
                at_nanoseconds: 4 * SECOND,
                label: "Action item".into(),
            }],
        })
        .unwrap()
        .session_id;
    let microphone = store.transcription_tracks(&session).unwrap().remove(0);
    (store, session, microphone)
}

pub(crate) fn complete_fixture_chunks(
    store: &mut SessionStore,
    session: &SessionId,
    track: &str,
) -> String {
    let input = store.transcription_input(session, track).unwrap();
    let identity = TranscriptionRunIdentity {
        session_id: session.clone(),
        track_id: track.to_owned(),
        input_digest: input.input_digest.clone(),
        engine: "burst-fixture".into(),
        engine_version: "1".into(),
        model_id: "burst-model".into(),
        model_sha256: "a".repeat(64),
        options_digest: DecodeOptions::final_pass(Language::English).digest(),
        reconciliation_version: RECONCILIATION_VERSION.to_owned(),
    };
    let plan: Vec<_> = plan_windows(&input)
        .iter()
        .map(|window| window.chunk)
        .collect();
    let handle = store.begin_transcription_run(&identity, &plan).unwrap();
    for chunk in &handle.chunks {
        store
            .complete_transcript_chunk(
                &handle.run_id,
                chunk.sequence,
                "en",
                r#"{"language":"en","segments":[]}"#,
            )
            .unwrap();
    }
    handle.run_id
}
