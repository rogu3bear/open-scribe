//! Coarse local speech-model and transcription calls. Installation and one
//! session's transcription are each a single blocking call the app runs off
//! the main actor; progress is polled from the job object, never pushed per
//! chunk.

use super::*;
use open_scribe_core::{
    LiveDraftKind, LiveDraftSession, RecognizerError, SpeechError, SpeechModelError, SpeechModels,
    StoreError, TranscriptionError, TranscriptionStage,
};
use open_scribe_types::{SessionId, TranscriptSource};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU32, Ordering};

#[derive(Clone, Debug, Eq, PartialEq, uniffi::Record)]
pub struct NativeSpeechModel {
    pub model_id: String,
    pub profile: String,
    pub languages: Vec<String>,
    pub file_name: String,
    pub byte_length: u64,
    pub sha256: String,
    pub download_origin: String,
    pub license: String,
    pub engine: String,
    pub installed: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, uniffi::Enum)]
pub enum NativeTranscriptionStage {
    Waiting,
    Decoding,
    Transcribing,
    Reconciling,
}

#[derive(Clone, Debug, Eq, PartialEq, uniffi::Record)]
pub struct NativeTranscriptionProgress {
    pub stage: NativeTranscriptionStage,
    pub track_index: u32,
    pub track_count: u32,
    pub completed_nanoseconds: i64,
    pub required_nanoseconds: i64,
}

#[derive(Clone, Debug, Eq, PartialEq, uniffi::Record)]
pub struct NativeTranscriptionSummary {
    pub tracks: u32,
    pub segments: u32,
    pub transcribed_chunks: u32,
    pub reused_chunks: u32,
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum NativeSpeechError {
    #[error("No verified speech model is installed.")]
    ModelNotInstalled,
    #[error("The speech model was rejected ({reason}).")]
    ModelRejected { reason: String },
    #[error("The conversation has no recorded audio this build can transcribe.")]
    NoTranscribableAudio,
    #[error("The decoded audio did not match the imported recording.")]
    DecodedAudioRejected,
    #[error("Transcription was cancelled.")]
    Cancelled,
    #[error("Transcription ended ({reason}); recorded audio is unchanged.")]
    TranscriptionFailed { reason: String },
    #[error("The durable storage operation failed.")]
    StorageFailure,
}

/// One transcription's cancellation flag and coarse progress.
#[derive(uniffi::Object)]
pub struct NativeTranscriptionJob {
    cancel: AtomicBool,
    stage: AtomicU32,
    track_index: AtomicU32,
    track_count: AtomicU32,
    completed: AtomicI64,
    required: AtomicI64,
}

#[uniffi::export]
impl NativeTranscriptionJob {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancel: AtomicBool::new(false),
            stage: AtomicU32::new(0),
            track_index: AtomicU32::new(0),
            track_count: AtomicU32::new(0),
            completed: AtomicI64::new(0),
            required: AtomicI64::new(0),
        })
    }

    pub fn cancel(&self) {
        self.cancel.store(true, Ordering::Relaxed);
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancel.load(Ordering::Relaxed)
    }

    pub fn progress(&self) -> NativeTranscriptionProgress {
        NativeTranscriptionProgress {
            stage: match self.stage.load(Ordering::Relaxed) {
                1 => NativeTranscriptionStage::Decoding,
                2 => NativeTranscriptionStage::Transcribing,
                3 => NativeTranscriptionStage::Reconciling,
                _ => NativeTranscriptionStage::Waiting,
            },
            track_index: self.track_index.load(Ordering::Relaxed),
            track_count: self.track_count.load(Ordering::Relaxed),
            completed_nanoseconds: self.completed.load(Ordering::Relaxed),
            required_nanoseconds: self.required.load(Ordering::Relaxed),
        }
    }
}

impl NativeTranscriptionJob {
    fn record(&self, track_index: usize, track_count: usize, update: TranscriptionProgressUpdate) {
        self.track_index
            .store(track_index as u32, Ordering::Relaxed);
        self.track_count
            .store(track_count as u32, Ordering::Relaxed);
        self.stage.store(
            match update.stage {
                TranscriptionStage::Decoding => 1,
                TranscriptionStage::Transcribing => 2,
                TranscriptionStage::Reconciling => 3,
            },
            Ordering::Relaxed,
        );
        self.completed
            .store(update.completed_nanoseconds, Ordering::Relaxed);
        self.required
            .store(update.required_nanoseconds, Ordering::Relaxed);
    }
}

type TranscriptionProgressUpdate = open_scribe_core::TranscriptionProgress;

#[derive(uniffi::Object)]
pub struct NativeSpeechModels {
    models: SpeechModels,
}

#[uniffi::export]
impl NativeSpeechModels {
    #[uniffi::constructor]
    pub fn open(managed_root: String) -> Result<Arc<Self>, NativeStorageError> {
        let models =
            SpeechModels::open(managed_root).map_err(|_| NativeStorageError::InvalidManagedRoot)?;
        Ok(Arc::new(Self { models }))
    }

    pub fn models(&self) -> Vec<NativeSpeechModel> {
        let engine = format!(
            "{} {}",
            open_scribe_core::WHISPER_ENGINE,
            open_scribe_core::WHISPER_ENGINE_VERSION
        );
        self.models
            .statuses()
            .into_iter()
            .map(|status| NativeSpeechModel {
                model_id: status.model_id,
                profile: status.profile,
                languages: status.languages,
                file_name: status.file_name,
                byte_length: status.byte_length,
                sha256: status.sha256,
                download_origin: status.download_origin,
                license: status.license,
                engine: engine.clone(),
                installed: status.installed,
            })
            .collect()
    }

    /// Verifies and installs a user-chosen model file. Blocking: it hashes
    /// the whole file and runs a one-second decode.
    pub fn install_from_file(
        &self,
        model_id: String,
        source_path: String,
    ) -> Result<(), NativeSpeechError> {
        self.models
            .install_from_file(&model_id, Path::new(&source_path))
            .map(|_| ())
            .map_err(map_model_error)
    }

    /// Reverifies and loads the model for a live draft during capture. The
    /// returned session is display-only and holds no store connection.
    pub fn open_live_draft(
        &self,
        model_id: String,
    ) -> Result<Arc<NativeLiveDraftSession>, NativeSpeechError> {
        self.models
            .open_live_draft(&model_id)
            .map(NativeLiveDraftSession::from_session)
            .map_err(map_model_error)
    }

    /// Whether the app must first decode the session's compressed import to a
    /// 48 kHz 16-bit linear CAF companion and pass it to `transcribe_session`.
    pub fn needs_decoded_companion(&self, session_id: String) -> Result<bool, NativeSpeechError> {
        self.models
            .needs_decoded_companion(&SessionId(session_id))
            .map_err(|error| match error {
                StoreError::InvalidState(_) => NativeSpeechError::NoTranscribableAudio,
                _ => NativeSpeechError::StorageFailure,
            })
    }

    /// Reverifies the model, then transcribes every sealed track of one saved
    /// session. Blocking; honors `job.cancel()` between and within chunks.
    /// `decoded_companion_path` is required for a compressed import.
    pub fn transcribe_session(
        &self,
        model_id: String,
        session_id: String,
        decoded_companion_path: Option<String>,
        job: Arc<NativeTranscriptionJob>,
    ) -> Result<NativeTranscriptionSummary, NativeSpeechError> {
        let outcomes = self
            .models
            .transcribe(
                &model_id,
                &SessionId(session_id),
                decoded_companion_path.as_deref().map(Path::new),
                &job.cancel,
                &mut |index, count, update| job.record(index, count, update),
            )
            .map_err(|error| match error {
                SpeechError::Model(error) => map_model_error(error),
                SpeechError::Transcription(error) => {
                    map_transcription_error(error, job.cancel.load(Ordering::Relaxed))
                }
            })?;
        Ok(NativeTranscriptionSummary {
            tracks: outcomes.len() as u32,
            segments: outcomes.iter().map(|outcome| outcome.segment_count).sum(),
            transcribed_chunks: outcomes
                .iter()
                .map(|outcome| outcome.transcribed_chunks)
                .sum(),
            reused_chunks: outcomes.iter().map(|outcome| outcome.reused_chunks).sum(),
        })
    }
}

/// Live draft lines are never final: they come from a bounded provisional
/// pass over tapped audio and are replaced by the final transcript.
#[derive(Clone, Copy, Debug, Eq, PartialEq, uniffi::Enum)]
pub enum NativeLiveDraftKind {
    Speech,
    Gap,
}

#[derive(Clone, Debug, Eq, PartialEq, uniffi::Record)]
pub struct NativeLiveDraftSegment {
    pub source: NativeTranscriptSource,
    pub kind: NativeLiveDraftKind,
    /// Host-clock nanoseconds of the tapped audio.
    pub start_nanoseconds: i64,
    pub end_nanoseconds: i64,
    pub text: String,
}

#[derive(Clone, Debug, Eq, PartialEq, uniffi::Record)]
pub struct NativeLiveDraftSnapshot {
    pub revision: u64,
    pub pending_windows: u32,
    pub segments: Vec<NativeLiveDraftSegment>,
}

/// One capture's display-only live draft (ADR 0009). The app pushes tapped
/// audio at its poll rate, runs `recognize_pending` on a background thread,
/// and renders `snapshot`. Nothing here opens the store or writes a
/// transcription run, chunk, or revision.
#[derive(uniffi::Object)]
pub struct NativeLiveDraftSession {
    session: LiveDraftSession,
}

impl NativeLiveDraftSession {
    pub fn from_session(session: LiveDraftSession) -> Arc<Self> {
        Arc::new(Self { session })
    }
}

#[uniffi::export]
impl NativeLiveDraftSession {
    /// Accepts one source's tapped chunk in its native interleaved f32
    /// format. Bounded work; never waits for a decode.
    pub fn push_audio(
        &self,
        source: NativeTranscriptSource,
        sample_rate_hz: u32,
        channels: u32,
        interleaved: Vec<f32>,
        host_nanoseconds: i64,
        dropped_frames_total: u64,
    ) {
        let Ok(channels) = u16::try_from(channels) else {
            return;
        };
        self.session.push_audio(
            map_native_source(source),
            sample_rate_hz,
            channels,
            &interleaved,
            host_nanoseconds,
            dropped_frames_total,
        );
    }

    /// Closes open windows at the end of capture.
    pub fn finish_input(&self) {
        self.session.finish_input();
    }

    pub fn pending_windows(&self) -> u32 {
        self.session.pending_windows() as u32
    }

    /// Recognizes the earliest queued window; blocking. Returns whether one
    /// ran, so a loop can sleep when nothing is pending.
    pub fn recognize_pending(&self) -> Result<bool, NativeSpeechError> {
        self.session
            .recognize_pending()
            .map_err(|error| match error {
                RecognizerError::Cancelled => NativeSpeechError::Cancelled,
                other => NativeSpeechError::TranscriptionFailed {
                    reason: other.class().to_owned(),
                },
            })
    }

    pub fn snapshot(&self) -> NativeLiveDraftSnapshot {
        let snapshot = self.session.snapshot();
        NativeLiveDraftSnapshot {
            revision: snapshot.revision,
            pending_windows: snapshot.pending_windows,
            segments: snapshot
                .segments
                .into_iter()
                .map(|segment| NativeLiveDraftSegment {
                    source: map_source(segment.source),
                    kind: match segment.kind {
                        LiveDraftKind::Speech => NativeLiveDraftKind::Speech,
                        LiveDraftKind::Gap => NativeLiveDraftKind::Gap,
                    },
                    start_nanoseconds: segment.start_nanoseconds,
                    end_nanoseconds: segment.end_nanoseconds,
                    text: segment.text,
                })
                .collect(),
        }
    }

    pub fn cancel(&self) {
        self.session.cancel();
    }
}

const fn map_source(source: TranscriptSource) -> NativeTranscriptSource {
    match source {
        TranscriptSource::Microphone => NativeTranscriptSource::Microphone,
        TranscriptSource::SystemAudio => NativeTranscriptSource::SystemAudio,
    }
}

const fn map_native_source(source: NativeTranscriptSource) -> TranscriptSource {
    match source {
        NativeTranscriptSource::Microphone => TranscriptSource::Microphone,
        NativeTranscriptSource::SystemAudio => TranscriptSource::SystemAudio,
    }
}

fn map_model_error(error: SpeechModelError) -> NativeSpeechError {
    match error {
        SpeechModelError::NotInstalled | SpeechModelError::UnknownModel => {
            NativeSpeechError::ModelNotInstalled
        }
        other => NativeSpeechError::ModelRejected {
            reason: other.class().to_owned(),
        },
    }
}

fn map_transcription_error(error: TranscriptionError, cancelled: bool) -> NativeSpeechError {
    match error {
        TranscriptionError::RunEnded { .. } if cancelled => NativeSpeechError::Cancelled,
        TranscriptionError::RunEnded { failure, .. } => NativeSpeechError::TranscriptionFailed {
            reason: failure.class().to_owned(),
        },
        TranscriptionError::Store(StoreError::InvalidState(_)) => {
            NativeSpeechError::NoTranscribableAudio
        }
        TranscriptionError::Store(StoreError::InvalidRequest(_)) => {
            NativeSpeechError::DecodedAudioRejected
        }
        TranscriptionError::Store(_) => NativeSpeechError::StorageFailure,
    }
}

#[cfg(test)]
mod live_draft_tests {
    use super::*;
    use open_scribe_core::{
        DecodeOptions, Hypothesis, HypothesisSegment, Language, RecognizerIdentity,
        SpeechRecognizer,
    };

    /// Reports one segment per window whenever the window carries signal;
    /// never a product capability.
    struct FixtureRecognizer(RecognizerIdentity);

    impl SpeechRecognizer for FixtureRecognizer {
        fn identity(&self) -> &RecognizerIdentity {
            &self.0
        }

        fn transcribe(
            &mut self,
            audio: &[f32],
            _options: &DecodeOptions,
            _cancel: &AtomicBool,
        ) -> Result<Hypothesis, RecognizerError> {
            let loud = audio.iter().any(|sample| sample.abs() > 0.1);
            Ok(Hypothesis {
                language: "en".into(),
                segments: if loud {
                    vec![HypothesisSegment {
                        start_ms: 0,
                        end_ms: (audio.len() * 1_000 / 16_000) as u32,
                        text: " fixture ".into(),
                        mean_probability: Some(0.5),
                        no_speech_probability: Some(0.0),
                    }]
                } else {
                    Vec::new()
                },
            })
        }
    }

    fn session() -> Arc<NativeLiveDraftSession> {
        let recognizer = FixtureRecognizer(RecognizerIdentity {
            engine: "fixture".into(),
            engine_version: "1".into(),
            model_id: "fixture".into(),
            model_sha256: "0".into(),
        });
        NativeLiveDraftSession::from_session(LiveDraftSession::new(
            Box::new(recognizer),
            Language::English,
        ))
    }

    /// Three seconds of native-rate audio with a tone over `burst`.
    fn audio(rate: u32, channels: usize, burst: (f64, f64)) -> Vec<f32> {
        (0..rate as usize * 3)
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

    #[test]
    fn native_live_draft_orders_source_tagged_lines_and_marks_dropped_audio() {
        let session = session();
        let second = 1_000_000_000_i64;
        session.push_audio(
            NativeTranscriptSource::SystemAudio,
            48_000,
            1,
            audio(48_000, 1, (0.5, 1.5)),
            20 * second,
            0,
        );
        session.push_audio(
            NativeTranscriptSource::Microphone,
            44_100,
            2,
            audio(44_100, 2, (0.5, 1.5)),
            10 * second,
            0,
        );
        // The microphone tap evicted frames before this chunk.
        session.push_audio(
            NativeTranscriptSource::Microphone,
            44_100,
            2,
            audio(44_100, 2, (0.5, 1.5)),
            15 * second,
            4_410,
        );
        session.finish_input();
        assert_eq!(session.pending_windows(), 3);
        while session.recognize_pending().unwrap() {}
        let snapshot = session.snapshot();
        assert_eq!(snapshot.pending_windows, 0);
        let shape: Vec<_> = snapshot
            .segments
            .iter()
            .map(|segment| (segment.source, segment.kind, segment.start_nanoseconds))
            .collect();
        assert_eq!(
            shape,
            [
                (
                    NativeTranscriptSource::Microphone,
                    NativeLiveDraftKind::Speech,
                    10 * second
                ),
                (
                    NativeTranscriptSource::Microphone,
                    NativeLiveDraftKind::Gap,
                    13 * second
                ),
                (
                    NativeTranscriptSource::Microphone,
                    NativeLiveDraftKind::Speech,
                    15 * second
                ),
                (
                    NativeTranscriptSource::SystemAudio,
                    NativeLiveDraftKind::Speech,
                    20 * second
                ),
            ]
        );
        assert_eq!(snapshot.segments[0].text, "fixture", "text is trimmed");
        assert_eq!(snapshot.segments[1].end_nanoseconds, 15 * second);
        assert!(snapshot.revision >= 4);

        session.cancel();
        assert!(matches!(
            session.recognize_pending(),
            Err(NativeSpeechError::Cancelled)
        ));
    }
}
