//! File-only developer benchmark for the production Whisper recognizer.

use open_scribe_asr::{
    DecodeOptions, Language, MODEL_SAMPLE_RATE_HZ, SpeechRecognizer, WhisperRecognizer,
};
use serde::Serialize;
use std::error::Error;
use std::path::Path;
use std::sync::atomic::AtomicBool;
use std::time::Instant;

#[derive(Serialize)]
struct Sample {
    text: String,
    decode_ms: f64,
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [model, id, sha256, strategy, files @ ..] = args.as_slice() else {
        return Err(
            "expected model path, catalog ID, SHA-256, greedy|beam, and f32le inputs".into(),
        );
    };
    if files.is_empty() {
        return Err("at least one f32le input is required".into());
    }
    let mut options = DecodeOptions::final_pass(Language::English);
    options.greedy = match strategy.as_str() {
        "greedy" => true,
        "beam" => false,
        _ => return Err("unknown decoding strategy".into()),
    };

    // The benchmark driver verifies the catalog artifact before entering the recognizer.
    let start = Instant::now();
    let mut recognizer = WhisperRecognizer::load(Path::new(model), id, sha256)?;
    let startup_ms = start.elapsed().as_secs_f64() * 1_000.0;
    let cancel = AtomicBool::new(false);
    let mut samples = Vec::with_capacity(files.len());
    for file in files {
        let data = std::fs::read(file)?;
        if data.is_empty()
            || data.len() % 4 != 0
            || data.len() > 30 * MODEL_SAMPLE_RATE_HZ as usize * 4
        {
            return Err("expected at most 30 seconds of mono 16 kHz f32le audio".into());
        }
        let audio: Vec<f32> = data
            .chunks_exact(4)
            .map(|sample| f32::from_le_bytes(sample.try_into().unwrap()))
            .collect();
        let start = Instant::now();
        let result = recognizer.transcribe(&audio, &options, &cancel)?;
        samples.push(Sample {
            decode_ms: start.elapsed().as_secs_f64() * 1_000.0,
            text: result
                .segments
                .iter()
                .map(|segment| segment.text.as_str())
                .collect::<Vec<_>>()
                .join(" "),
        });
    }
    println!(
        "{}",
        serde_json::json!({
            "engine_version": recognizer.identity().engine_version,
            "model_sha256": recognizer.identity().model_sha256,
            "options_sha256": options.digest(),
            "startup_ms": startup_ms,
            "samples": samples,
        })
    );
    Ok(())
}
