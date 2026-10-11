//! Streaming conversion of a capture source's native PCM into the 16 kHz
//! mono the model consumes. Final transcription reads sealed 48 kHz media
//! through `Decimator`; the live draft tap hands over whatever rate and
//! channel layout the input device runs at, so this resampler accepts any
//! rate and mixes channels to mono. It never touches source media.

use crate::audio::MODEL_SAMPLE_RATE_HZ;

/// Kernel phases per input sample. Output centers are quantized to this
/// grid, so timing error is below 1/512 of an input frame.
const PHASES: usize = 256;
/// Kernel half-width in output-rate samples; the taps scale with the ratio.
const HALF_OUTPUT_SAMPLES: usize = 16;
/// Pass band as a fraction of the output Nyquist frequency.
const CUTOFF_FRACTION: f64 = 0.9;

/// Windowed-sinc resampler from `input_rate_hz` interleaved frames to
/// 16 kHz mono f32. Output sample `j` is centered on input frame
/// `j * input_rate / 16000`; frames before the stream start and after
/// `flush` are silence, so a stream pushed in any chunking produces the
/// same samples as one push of the whole signal.
#[derive(Clone, Debug)]
pub struct Resampler {
    input_rate_hz: u32,
    channels: u16,
    half: usize,
    kernels: Vec<f32>,
    /// Mono input frames not yet fully consumed; `history[0]` is absolute
    /// input frame `history_start`.
    history: Vec<f32>,
    history_start: u64,
    produced: u64,
}

impl Resampler {
    /// `input_rate_hz` and `channels` must be non-zero.
    pub fn new(input_rate_hz: u32, channels: u16) -> Result<Self, &'static str> {
        if input_rate_hz == 0 {
            return Err("input sample rate is zero");
        }
        if channels == 0 {
            return Err("channel count is zero");
        }
        let ratio = f64::from(input_rate_hz) / f64::from(MODEL_SAMPLE_RATE_HZ);
        let half = ((HALF_OUTPUT_SAMPLES as f64 * ratio).ceil() as usize).max(HALF_OUTPUT_SAMPLES);
        let taps = 2 * half + 1;
        // Cut off below the narrower Nyquist frequency, in cycles per input frame.
        let cutoff = CUTOFF_FRACTION * 0.5 / ratio.max(1.0);
        let mut kernels = Vec::with_capacity(PHASES * taps);
        for phase in 0..PHASES {
            let offset = phase as f64 / PHASES as f64;
            let mut raw = Vec::with_capacity(taps);
            for tap in 0..taps {
                // Distance from the output center to input frame `center + tap - half`.
                let n = tap as f64 - half as f64 - offset;
                let sinc = if n == 0.0 {
                    2.0 * cutoff
                } else {
                    (2.0 * std::f64::consts::PI * cutoff * n).sin() / (std::f64::consts::PI * n)
                };
                let window_phase = std::f64::consts::PI * (n / (half as f64 + 1.0));
                let window = if window_phase.abs() >= std::f64::consts::PI {
                    0.0
                } else {
                    0.42 + 0.5 * window_phase.cos() + 0.08 * (2.0 * window_phase).cos()
                };
                raw.push(sinc * window);
            }
            let sum: f64 = raw.iter().sum();
            kernels.extend(raw.iter().map(|value| (value / sum) as f32));
        }
        Ok(Self {
            input_rate_hz,
            channels,
            half,
            kernels,
            history: Vec::new(),
            history_start: 0,
            produced: 0,
        })
    }

    pub fn input_rate_hz(&self) -> u32 {
        self.input_rate_hz
    }

    pub fn channels(&self) -> u16 {
        self.channels
    }

    /// Output samples produced since creation or the last `reset`.
    pub fn produced(&self) -> u64 {
        self.produced
    }

    /// Input frames accepted since creation or the last `reset`.
    pub fn consumed_frames(&self) -> u64 {
        self.history_start + self.history.len() as u64
    }

    /// Forgets all input and timing; the next push starts a new stream.
    pub fn reset(&mut self) {
        self.history.clear();
        self.history_start = 0;
        self.produced = 0;
    }

    /// Accepts interleaved frames and returns every output sample whose
    /// kernel is now fully covered by input. A partial trailing frame is
    /// ignored.
    pub fn push(&mut self, interleaved: &[f32]) -> Vec<f32> {
        let channels = usize::from(self.channels);
        let scale = 1.0 / channels as f32;
        self.history.extend(
            interleaved
                .chunks_exact(channels)
                .map(|frame| frame.iter().sum::<f32>() * scale),
        );
        let available = self.history_start + self.history.len() as u64;
        self.produce(|center, half| center + half < available)
    }

    /// Returns the outputs centered inside the input seen so far, treating
    /// the future as silence, and leaves the stream ready for `reset`.
    pub fn flush(&mut self) -> Vec<f32> {
        let available = self.history_start + self.history.len() as u64;
        self.produce(|center, _| center < available)
    }

    fn produce(&mut self, ready: impl Fn(u64, u64) -> bool) -> Vec<f32> {
        let taps = 2 * self.half + 1;
        let half = self.half as u64;
        let mut output = Vec::new();
        loop {
            let numerator = self.produced * u64::from(self.input_rate_hz);
            let center = numerator / u64::from(MODEL_SAMPLE_RATE_HZ);
            if !ready(center, half) {
                break;
            }
            let remainder = numerator % u64::from(MODEL_SAMPLE_RATE_HZ);
            let phase = ((remainder as u128 * PHASES as u128
                + u128::from(MODEL_SAMPLE_RATE_HZ) / 2)
                / u128::from(MODEL_SAMPLE_RATE_HZ)) as usize;
            let (center, phase) = if phase >= PHASES {
                (center + 1, 0)
            } else {
                (center, phase)
            };
            let kernel = &self.kernels[phase * taps..(phase + 1) * taps];
            let first = center as i64 - half as i64;
            let mut acc = 0.0_f32;
            for (tap, weight) in kernel.iter().enumerate() {
                let frame = first + tap as i64;
                if frame < self.history_start as i64 {
                    continue;
                }
                let index = (frame - self.history_start as i64) as usize;
                if index >= self.history.len() {
                    break;
                }
                acc += weight * self.history[index];
            }
            output.push(acc);
            self.produced += 1;
        }
        // Keep only the frames a future output can still reach.
        let next_center =
            self.produced * u64::from(self.input_rate_hz) / u64::from(MODEL_SAMPLE_RATE_HZ);
        let keep_from = next_center.saturating_sub(half + 1);
        if keep_from > self.history_start {
            let drop = (keep_from - self.history_start) as usize;
            if drop >= self.history.len() {
                self.history_start += self.history.len() as u64;
                self.history.clear();
            } else {
                self.history.drain(..drop);
                self.history_start = keep_from;
            }
        }
        output
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(
        rate: u32,
        frequency: f64,
        frames: usize,
        channels: usize,
        invert_right: bool,
    ) -> Vec<f32> {
        (0..frames)
            .flat_map(|frame| {
                let value = (2.0 * std::f64::consts::PI * frequency * frame as f64
                    / f64::from(rate))
                .sin() as f32
                    * 0.5;
                (0..channels).map(move |channel| {
                    if invert_right && channel == 1 {
                        -value
                    } else {
                        value
                    }
                })
            })
            .collect()
    }

    fn convert_all(rate: u32, channels: u16, interleaved: &[f32]) -> Vec<f32> {
        let mut resampler = Resampler::new(rate, channels).unwrap();
        let mut output = resampler.push(interleaved);
        output.extend(resampler.flush());
        output
    }

    fn rms(samples: &[f32]) -> f32 {
        (samples.iter().map(|value| value * value).sum::<f32>() / samples.len() as f32).sqrt()
    }

    fn peak_index(samples: &[f32]) -> usize {
        samples
            .iter()
            .enumerate()
            .max_by(|a, b| a.1.abs().partial_cmp(&b.1.abs()).unwrap())
            .map(|(index, _)| index)
            .unwrap()
    }

    #[test]
    fn one_second_at_any_rate_yields_sixteen_thousand_mono_samples() {
        for (rate, channels) in [
            (48_000, 1),
            (48_000, 2),
            (44_100, 1),
            (44_100, 2),
            (16_000, 1),
        ] {
            let frames = rate as usize;
            let output = convert_all(
                rate,
                channels,
                &tone(rate, 440.0, frames, channels as usize, false),
            );
            assert_eq!(output.len(), 16_000, "rate={rate} channels={channels}");
            let expected = 0.5 / std::f32::consts::SQRT_2;
            let middle = &output[1_000..15_000];
            assert!(
                (rms(middle) - expected).abs() < 0.02 * expected,
                "rate={rate} channels={channels} rms={}",
                rms(middle)
            );
        }
        // 1.5 s at 44.1 kHz is 66 150 frames: ceil(66150 * 16000 / 44100) = 24 000.
        let output = convert_all(44_100, 1, &tone(44_100, 440.0, 66_150, 1, false));
        assert_eq!(output.len(), 24_000);
    }

    #[test]
    fn impulses_keep_their_time_and_stereo_is_averaged() {
        for (rate, channels) in [(48_000_u32, 2_u16), (44_100, 1), (44_100, 2)] {
            let frames = rate as usize;
            let mut interleaved = vec![0.0_f32; frames * usize::from(channels)];
            let at = frames / 2;
            for channel in 0..usize::from(channels) {
                interleaved[at * usize::from(channels) + channel] = 1.0;
            }
            let output = convert_all(rate, channels, &interleaved);
            assert_eq!(output.len(), 16_000);
            assert_eq!(
                peak_index(&output),
                8_000,
                "rate={rate} channels={channels}"
            );
        }
        let cancelling = convert_all(48_000, 2, &tone(48_000, 440.0, 48_000, 2, true));
        assert!(rms(&cancelling) < 1e-6);
    }

    #[test]
    fn chunked_pushes_match_one_push_and_aliasing_is_attenuated() {
        let input = tone(44_100, 1_000.0, 44_100, 2, false);
        let whole = convert_all(44_100, 2, &input);
        let mut resampler = Resampler::new(44_100, 2).unwrap();
        let mut streamed = Vec::new();
        for chunk in input.chunks(2 * 1_024 + 2 * 7) {
            streamed.extend(resampler.push(chunk));
        }
        streamed.extend(resampler.flush());
        assert_eq!(streamed.len(), whole.len());
        assert!(
            streamed
                .iter()
                .zip(&whole)
                .all(|(a, b)| (a - b).abs() < 1e-6)
        );
        assert_eq!(resampler.produced(), 16_000);

        let aliasing = convert_all(48_000, 1, &tone(48_000, 12_000.0, 48_000, 1, false));
        assert!(rms(&aliasing[1_000..15_000]) < 0.002);

        assert!(Resampler::new(0, 1).is_err());
        assert!(Resampler::new(48_000, 0).is_err());
    }
}
