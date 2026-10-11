//! Bounded provisional transcript during capture (ADR 0009, "Bounded
//! provisional transcript"). The platform tap hands over copies of audio the
//! media writer has already accepted; this module resamples each source to
//! 16 kHz mono, cuts windows of at most six seconds of new audio plus a
//! two-second carried overlap, keeps at most two windows per source, and
//! runs the verified recognizer on them. Text the carried overlap repeats
//! from the previous window is removed before it reaches the draft.
//!
//! Everything here is display-only `Draft` state in process memory. It holds
//! no store connection, writes no transcription run, chunk, or revision, and
//! is discarded when the final pass replaces it. A slow recognizer drops the
//! oldest queued window and marks a gap; it never blocks the caller.

use open_scribe_asr::{
    DecodeOptions, Language, MODEL_SAMPLE_RATE_HZ, RecognizerError, Resampler, SpeechRecognizer,
};
use open_scribe_types::TranscriptSource;
use std::collections::VecDeque;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

/// Part of every live decode's options digest; never shared with final runs.
pub const LIVE_DRAFT_PLANNER_VERSION: &str = "live-draft-v1";
/// Longest window handed to the recognizer, before overlap.
pub const LIVE_DRAFT_WINDOW_SECONDS: u64 = 6;
/// Audio carried from a forced cut into the next window.
pub const LIVE_DRAFT_OVERLAP_SECONDS: u64 = 2;
/// Windows waiting per source before the oldest is discarded as a gap.
pub const LIVE_DRAFT_MAX_QUEUED_WINDOWS: usize = 2;
/// Draft lines kept; older lines fall off the trailing range.
pub const LIVE_DRAFT_MAX_SEGMENTS: usize = 400;

const NANOSECONDS_PER_SECOND: i64 = 1_000_000_000;
const SAMPLE_NANOSECONDS: i64 = NANOSECONDS_PER_SECOND / MODEL_SAMPLE_RATE_HZ as i64;
const WINDOW_SAMPLES: usize = LIVE_DRAFT_WINDOW_SECONDS as usize * MODEL_SAMPLE_RATE_HZ as usize;
const OVERLAP_SAMPLES: usize = LIVE_DRAFT_OVERLAP_SECONDS as usize * MODEL_SAMPLE_RATE_HZ as usize;
/// A window closes early once it is this long and ends in silence.
const MIN_CUT_SAMPLES: usize = 2 * MODEL_SAMPLE_RATE_HZ as usize;
/// Shorter audio is not worth a decode and is dropped at a discontinuity.
const MIN_WINDOW_SAMPLES: usize = MODEL_SAMPLE_RATE_HZ as usize;
const SILENCE_TAIL_SAMPLES: usize = 600 * MODEL_SAMPLE_RATE_HZ as usize / 1_000;
const SILENCE_RMS: f32 = 0.01;
/// Pushed audio whose host time lands further than this from where the
/// stream left off starts a new window.
const CONTINUITY_TOLERANCE_NANOSECONDS: i64 = 100_000_000;
/// Slack on recognizer word timing when deciding which words of a segment
/// that straddles the carried overlap could lie inside it.
const OVERLAP_TIMING_TOLERANCE_NANOSECONDS: i64 = NANOSECONDS_PER_SECOND;
pub const DROPPED_AUDIO_TEXT: &str = "[audio dropped]";
pub const FELL_BEHIND_TEXT: &str = "[live transcription fell behind]";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum LiveDraftKind {
    /// Recognizer text for a window; never final.
    Speech,
    /// Audio the draft did not hear: tap drops or a discarded window.
    Gap,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LiveDraftSegment {
    pub source: TranscriptSource,
    pub kind: LiveDraftKind,
    /// Host-clock nanoseconds, as the tap stamped the audio.
    pub start_nanoseconds: i64,
    pub end_nanoseconds: i64,
    pub text: String,
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct LiveDraftSnapshot {
    /// Increments on every change, so a poller can skip unchanged reads.
    pub revision: u64,
    pub pending_windows: u32,
    pub segments: Vec<LiveDraftSegment>,
}

struct Window {
    source: TranscriptSource,
    start_nanoseconds: i64,
    audio: Vec<f32>,
    /// Leading samples repeated from the previous window.
    overlap_samples: usize,
}

impl Window {
    fn end_nanoseconds(&self) -> i64 {
        self.start_nanoseconds + self.audio.len() as i64 * SAMPLE_NANOSECONDS
    }
}

struct SourceIngest {
    source: TranscriptSource,
    resampler: Option<Resampler>,
    /// Host time of output sample 0 of the current resampler stream.
    stream_origin_nanoseconds: i64,
    /// Host time just past the last accepted input frame.
    input_end_nanoseconds: i64,
    pending: Vec<f32>,
    pending_start_nanoseconds: i64,
    pending_overlap: usize,
    dropped_frames_seen: u64,
    queued: VecDeque<Window>,
}

impl SourceIngest {
    fn new(source: TranscriptSource) -> Self {
        Self {
            source,
            resampler: None,
            stream_origin_nanoseconds: 0,
            input_end_nanoseconds: 0,
            pending: Vec::new(),
            pending_start_nanoseconds: 0,
            pending_overlap: 0,
            dropped_frames_seen: 0,
            queued: VecDeque::new(),
        }
    }

    fn stream_sample_nanoseconds(&self, index: u64) -> i64 {
        self.stream_origin_nanoseconds + index as i64 * SAMPLE_NANOSECONDS
    }

    /// Ends the current stream: resampler output already centered on heard
    /// audio joins the pending window, which closes.
    fn break_stream(&mut self, gaps: &mut Vec<LiveDraftSegment>) {
        if let Some(tail) = self.resampler.as_mut().map(Resampler::flush) {
            self.append_outputs(tail, gaps);
        }
        if let Some(resampler) = self.resampler.as_mut() {
            resampler.reset();
        }
        self.close_pending(gaps);
    }

    fn append_outputs(&mut self, outputs: Vec<f32>, gaps: &mut Vec<LiveDraftSegment>) {
        let Some(produced) = self.resampler.as_ref().map(Resampler::produced) else {
            return;
        };
        let first_index = produced - outputs.len() as u64;
        for (offset, sample) in outputs.into_iter().enumerate() {
            if self.pending.is_empty() {
                self.pending_start_nanoseconds =
                    self.stream_sample_nanoseconds(first_index + offset as u64);
            }
            self.pending.push(sample);
            if self.pending.len() >= WINDOW_SAMPLES + self.pending_overlap {
                self.cut_pending(true, gaps);
            } else if self.pending.len() >= MIN_CUT_SAMPLES + self.pending_overlap
                && tail_is_silent(&self.pending)
            {
                self.cut_pending(false, gaps);
            }
        }
    }

    /// Queues the pending audio as a window. A forced cut carries its last
    /// two seconds into the next window; a silence cut starts clean.
    fn cut_pending(&mut self, forced: bool, gaps: &mut Vec<LiveDraftSegment>) {
        let audio = std::mem::take(&mut self.pending);
        let start = self.pending_start_nanoseconds;
        let overlap = self.pending_overlap;
        self.pending_overlap = 0;
        if forced && audio.len() > OVERLAP_SAMPLES {
            let carry = audio[audio.len() - OVERLAP_SAMPLES..].to_vec();
            self.pending_start_nanoseconds =
                start + (audio.len() - OVERLAP_SAMPLES) as i64 * SAMPLE_NANOSECONDS;
            self.pending = carry;
            self.pending_overlap = OVERLAP_SAMPLES;
        }
        self.enqueue(
            Window {
                source: self.source,
                start_nanoseconds: start,
                audio,
                overlap_samples: overlap,
            },
            gaps,
        );
    }

    fn close_pending(&mut self, gaps: &mut Vec<LiveDraftSegment>) {
        let heard = self.pending.len().saturating_sub(self.pending_overlap);
        if heard >= MIN_WINDOW_SAMPLES {
            self.cut_pending(false, gaps);
        }
        self.pending.clear();
        self.pending_overlap = 0;
    }

    fn enqueue(&mut self, window: Window, gaps: &mut Vec<LiveDraftSegment>) {
        if window.audio.len() <= window.overlap_samples || !has_signal(&window.audio) {
            return;
        }
        while self.queued.len() >= LIVE_DRAFT_MAX_QUEUED_WINDOWS {
            if let Some(oldest) = self.queued.pop_front() {
                gaps.push(LiveDraftSegment {
                    source: oldest.source,
                    kind: LiveDraftKind::Gap,
                    start_nanoseconds: oldest.start_nanoseconds
                        + oldest.overlap_samples as i64 * SAMPLE_NANOSECONDS,
                    end_nanoseconds: oldest.end_nanoseconds(),
                    text: FELL_BEHIND_TEXT.to_owned(),
                });
            }
        }
        self.queued.push_back(window);
    }
}

fn tail_is_silent(samples: &[f32]) -> bool {
    let tail = &samples[samples.len().saturating_sub(SILENCE_TAIL_SAMPLES)..];
    rms(tail) < SILENCE_RMS
}

fn has_signal(samples: &[f32]) -> bool {
    samples
        .chunks(SILENCE_TAIL_SAMPLES)
        .any(|block| rms(block) >= SILENCE_RMS)
}

fn rms(samples: &[f32]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    (samples.iter().map(|value| value * value).sum::<f32>() / samples.len() as f32).sqrt()
}

/// Lower-cased alphanumeric words, so recognizer casing and punctuation do
/// not defeat a match.
fn normalized_words(text: &str) -> Vec<String> {
    text.split_whitespace()
        .map(|token| {
            token
                .chars()
                .filter(|character| character.is_alphanumeric())
                .flat_map(char::to_lowercase)
                .collect::<String>()
        })
        .filter(|word| !word.is_empty())
        .collect()
}

/// Removes the words at the head of a segment that straddles the carried
/// overlap which the previous window already reported. `previous` holds the
/// normalized words that window emitted over the overlap. The removed run is
/// the longest prefix that agrees with a suffix of `previous` in most
/// positions and whose words, by proportional timing, could end inside the
/// overlap. Returns the remaining text and its estimated start, or `None`
/// when the whole segment repeats.
fn remove_repeated_prefix(
    text: &str,
    start: i64,
    end: i64,
    overlap_end: i64,
    previous: &[String],
) -> Option<(String, i64)> {
    let tokens: Vec<&str> = text.split_whitespace().collect();
    let words: Vec<(usize, String)> = tokens
        .iter()
        .enumerate()
        .filter_map(|(index, token)| normalized_words(token).pop().map(|word| (index, word)))
        .collect();
    let duration = (end - start).max(1);
    let word_count = words.len();
    if word_count == 0 || previous.is_empty() {
        return Some((text.to_owned(), start));
    }
    let inside_overlap = overlap_end + OVERLAP_TIMING_TOLERANCE_NANOSECONDS - start;
    let timing_bound = (word_count as i128 * i128::from(inside_overlap) / i128::from(duration))
        .clamp(0, word_count as i128) as usize;
    let longest = timing_bound.min(previous.len());
    let repeated = (1..=longest).rev().find(|&length| {
        let agreeing = previous[previous.len() - length..]
            .iter()
            .zip(&words[..length])
            .filter(|(before, (_, word))| before == &word)
            .count();
        agreeing * 2 > length
    });
    match repeated {
        None => Some((text.to_owned(), start)),
        Some(length) if length >= word_count => None,
        Some(length) => {
            let first_kept = words[length].0;
            let remaining = tokens[first_kept..].join(" ");
            let shift = (i128::from(duration) * length as i128 / word_count as i128) as i64;
            Some((remaining, start + shift))
        }
    }
}

struct Ingest {
    sources: [SourceIngest; 2],
    /// Gap markers produced while ingesting, drained into the draft.
    gaps: Vec<LiveDraftSegment>,
}

impl Ingest {
    fn source(&mut self, source: TranscriptSource) -> &mut SourceIngest {
        match source {
            TranscriptSource::Microphone => &mut self.sources[0],
            TranscriptSource::SystemAudio => &mut self.sources[1],
        }
    }

    fn pending_windows(&self) -> usize {
        self.sources.iter().map(|source| source.queued.len()).sum()
    }

    /// The earliest queued window across sources.
    fn take_next(&mut self) -> Option<Window> {
        let index = self
            .sources
            .iter()
            .enumerate()
            .filter_map(|(index, source)| {
                source
                    .queued
                    .front()
                    .map(|window| (index, window.start_nanoseconds))
            })
            .min_by_key(|(_, start)| *start)
            .map(|(index, _)| index)?;
        self.sources[index].queued.pop_front()
    }
}

#[derive(Default)]
struct Draft {
    revision: u64,
    segments: Vec<LiveDraftSegment>,
}

impl Draft {
    /// Normalized words of one source's speech lines overlapping a host-time
    /// range, in draft order.
    fn words_heard(&self, source: TranscriptSource, from: i64, until: i64) -> Vec<String> {
        self.segments
            .iter()
            .filter(|segment| {
                segment.source == source
                    && segment.kind == LiveDraftKind::Speech
                    && segment.start_nanoseconds < until
                    && segment.end_nanoseconds > from
            })
            .flat_map(|segment| normalized_words(&segment.text))
            .collect()
    }

    fn insert(&mut self, segment: LiveDraftSegment) {
        let position = self.segments.partition_point(|existing| {
            (existing.start_nanoseconds, existing.source)
                <= (segment.start_nanoseconds, segment.source)
        });
        self.segments.insert(position, segment);
        if self.segments.len() > LIVE_DRAFT_MAX_SEGMENTS {
            let excess = self.segments.len() - LIVE_DRAFT_MAX_SEGMENTS;
            self.segments.drain(..excess);
        }
        self.revision += 1;
    }
}

/// One capture's live draft: per-source ingest, a bounded window queue, the
/// verified recognizer, and the ordered draft lines.
pub struct LiveDraftSession {
    ingest: Mutex<Ingest>,
    recognizer: Mutex<Box<dyn SpeechRecognizer + Send>>,
    options: DecodeOptions,
    draft: Mutex<Draft>,
    cancel: AtomicBool,
}

impl LiveDraftSession {
    pub fn new(recognizer: Box<dyn SpeechRecognizer + Send>, language: Language) -> Self {
        Self {
            ingest: Mutex::new(Ingest {
                sources: [
                    SourceIngest::new(TranscriptSource::Microphone),
                    SourceIngest::new(TranscriptSource::SystemAudio),
                ],
                gaps: Vec::new(),
            }),
            recognizer: Mutex::new(recognizer),
            options: DecodeOptions {
                language,
                planner: LIVE_DRAFT_PLANNER_VERSION,
                greedy: true,
                no_context: true,
            },
            draft: Mutex::new(Draft::default()),
            cancel: AtomicBool::new(false),
        }
    }

    /// Accepts one source's tapped audio in its native interleaved format.
    /// `host_nanoseconds` stamps the first frame; `dropped_frames_total` is
    /// the tap's running counter, and any increase marks a gap. Bounded
    /// work, never waits for the recognizer.
    pub fn push_audio(
        &self,
        source: TranscriptSource,
        sample_rate_hz: u32,
        channels: u16,
        interleaved: &[f32],
        host_nanoseconds: i64,
        dropped_frames_total: u64,
    ) {
        if self.cancel.load(Ordering::Relaxed) {
            return;
        }
        let mut ingest = self
            .ingest
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let mut gaps = std::mem::take(&mut ingest.gaps);
        let stream = ingest.source(source);
        let frames = interleaved.len() / usize::from(channels.max(1));
        if frames == 0 || sample_rate_hz == 0 || channels == 0 {
            ingest.gaps = gaps;
            return;
        }
        let duration = frames as i64 * NANOSECONDS_PER_SECOND / i64::from(sample_rate_hz);

        let format_changed = stream.resampler.as_ref().is_some_and(|resampler| {
            resampler.input_rate_hz() != sample_rate_hz || resampler.channels() != channels
        });
        let dropped = dropped_frames_total > stream.dropped_frames_seen;
        let discontinuous = stream.resampler.is_some()
            && (host_nanoseconds - stream.input_end_nanoseconds).abs()
                > CONTINUITY_TOLERANCE_NANOSECONDS;
        if dropped || discontinuous || format_changed {
            let heard_until = stream.input_end_nanoseconds;
            stream.break_stream(&mut gaps);
            if dropped {
                let start = if stream.resampler.is_some() {
                    heard_until.min(host_nanoseconds)
                } else {
                    host_nanoseconds
                };
                gaps.push(LiveDraftSegment {
                    source,
                    kind: LiveDraftKind::Gap,
                    start_nanoseconds: start,
                    end_nanoseconds: host_nanoseconds,
                    text: DROPPED_AUDIO_TEXT.to_owned(),
                });
            }
            if format_changed {
                stream.resampler = None;
            }
        }
        stream.dropped_frames_seen = dropped_frames_total;
        if stream.resampler.is_none() {
            match Resampler::new(sample_rate_hz, channels) {
                Ok(resampler) => stream.resampler = Some(resampler),
                Err(_) => {
                    ingest.gaps = gaps;
                    return;
                }
            }
        }
        let resampler = stream.resampler.as_mut().expect("resampler installed");
        if resampler.consumed_frames() == 0 {
            stream.stream_origin_nanoseconds = host_nanoseconds;
        }
        let outputs = resampler.push(interleaved);
        stream.input_end_nanoseconds = host_nanoseconds + duration;
        stream.append_outputs(outputs, &mut gaps);
        ingest.gaps = gaps;
    }

    /// Closes every open window at the end of capture so the remaining
    /// audio can still be recognized.
    pub fn finish_input(&self) {
        let mut ingest = self
            .ingest
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let mut gaps = std::mem::take(&mut ingest.gaps);
        for stream in ingest.sources.iter_mut() {
            stream.break_stream(&mut gaps);
        }
        ingest.gaps = gaps;
    }

    pub fn pending_windows(&self) -> usize {
        self.ingest
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .pending_windows()
    }

    /// Recognizes the earliest queued window, if any, and folds the result
    /// and any gap markers into the draft. Returns whether a window ran.
    /// Blocking for the decode; call from a dedicated background thread.
    pub fn recognize_pending(&self) -> Result<bool, RecognizerError> {
        if self.cancel.load(Ordering::Relaxed) {
            return Err(RecognizerError::Cancelled);
        }
        let (window, gaps) = {
            let mut ingest = self
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            let gaps = std::mem::take(&mut ingest.gaps);
            (ingest.take_next(), gaps)
        };
        if !gaps.is_empty() {
            let mut draft = self
                .draft
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            for gap in gaps {
                draft.insert(gap);
            }
        }
        let Some(window) = window else {
            return Ok(false);
        };
        let hypothesis = {
            let mut recognizer = self
                .recognizer
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            recognizer.transcribe(&window.audio, &self.options, &self.cancel)?
        };
        let overlap_end =
            window.start_nanoseconds + window.overlap_samples as i64 * SAMPLE_NANOSECONDS;
        let window_end = window.end_nanoseconds();
        let mut draft = self
            .draft
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let previous_words = if window.overlap_samples > 0 {
            draft.words_heard(window.source, window.start_nanoseconds, overlap_end)
        } else {
            Vec::new()
        };
        for segment in hypothesis.segments {
            let text = segment.text.trim();
            if text.is_empty() || segment.end_ms < segment.start_ms {
                continue;
            }
            let mut start = window.start_nanoseconds + i64::from(segment.start_ms) * 1_000_000;
            let end =
                (window.start_nanoseconds + i64::from(segment.end_ms) * 1_000_000).min(window_end);
            // Text that ends inside the carried overlap was already reported.
            if end <= overlap_end {
                continue;
            }
            let mut text = text.to_owned();
            if start < overlap_end {
                // The segment straddles the cut: drop the words the previous
                // window already reported from the same audio.
                match remove_repeated_prefix(&text, start, end, overlap_end, &previous_words) {
                    Some((remaining, remaining_start)) => {
                        text = remaining;
                        start = remaining_start;
                    }
                    None => continue,
                }
            }
            draft.insert(LiveDraftSegment {
                source: window.source,
                kind: LiveDraftKind::Speech,
                start_nanoseconds: start,
                end_nanoseconds: end.max(start),
                text,
            });
        }
        Ok(true)
    }

    pub fn snapshot(&self) -> LiveDraftSnapshot {
        let pending_windows = self.pending_windows() as u32;
        let draft = self
            .draft
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        LiveDraftSnapshot {
            revision: draft.revision,
            pending_windows,
            segments: draft.segments.clone(),
        }
    }

    /// Stops accepting audio and aborts any decode in progress.
    pub fn cancel(&self) {
        self.cancel.store(true, Ordering::Relaxed);
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancel.load(Ordering::Relaxed)
    }
}

#[cfg(test)]
#[path = "live_draft_tests.rs"]
mod tests;
