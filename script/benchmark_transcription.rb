# frozen_string_literal: true

require 'digest'
require 'json'
require 'open3'
require 'optparse'

# All cases are synthesized locally. No capture, downloads, or library writes.
CASES = [
  ['clean', 'Samantha', 165, 'Open Scribe keeps the recording safe before it writes a transcript.', nil],
  ['technical', 'Samantha', 170, 'The Core Audio route changed after the Bluetooth headset joined Google Meet.', nil],
  ['names', 'Daniel', 165, 'Ravi Patel will send the revised budget to Miriam Cohen before Thursday.', nil],
  ['quick', 'Karen', 210, 'Please move the review to four, keep the current owner, and share the new link.', nil],
  ['call_band', 'Samantha', 165, 'Can you hear me after I switched back to the built in microphone?',
   'highpass=f=300,lowpass=f=3400,acompressor=threshold=0.1:ratio=4'],
  ['quiet', 'Daniel', 155, 'The second speaker agreed to check the draft and reply tomorrow.',
   'volume=0.12'],
  ['silence', nil, nil, '', nil]
].freeze

def run(*command, **options)
  stdout, stderr, status = Open3.capture3(*command, **options)
  abort "#{command.first} failed (#{status.exitstatus}): #{stderr.strip}" unless status.success?
  stdout
end

def words(text)
  text.downcase.tr('’', "'").delete("'").scan(/[[:alnum:]]+/)
end

def score(reference, hypothesis)
  expected = words(reference)
  spoken = words(hypothesis)
  previous = (0..spoken.length).to_a
  expected.each_with_index do |word, row|
    current = [row + 1]
    spoken.each_with_index do |heard, column|
      current << [previous[column + 1] + 1, current[column] + 1,
                  previous[column] + (word == heard ? 0 : 1)].min
    end
    previous = current
  end
  { reference_words: expected.length, word_errors: previous.last }
end

def synthesize(output)
  CASES.map do |id, voice, speed, text, filter|
    wav = File.join(output, "#{id}.wav")
    raw = File.join(output, "#{id}.f32")
    ffmpeg = %w[ffmpeg -hide_banner -loglevel error -nostdin]
    if voice
      aiff = File.join(output, "#{id}.aiff")
      run('/usr/bin/say', '-v', voice, '-r', speed.to_s, '-o', aiff, text)
      source = ['-i', aiff]
      source += ['-af', filter] if filter
    else
      source = %w[-f lavfi -i anullsrc=r=16000:cl=mono -t 4]
    end
    run(*ffmpeg, *source, '-ar', '16000', '-ac', '1', '-c:a', 'pcm_f32le', wav)
    run(*ffmpeg, '-i', wav, '-f', 'f32le', '-c:a', 'pcm_f32le', raw)
    {
      id: id, reference: text, voice: voice, words_per_minute: speed,
      filter: filter, audio_seconds: File.size(raw) / 64_000.0,
      audio_sha256: Digest::SHA256.file(raw).hexdigest, wav: wav, raw: raw
    }
  end
end

def measured(configuration, result, corpus)
  samples = result.delete('samples')
  status = result.delete('status')
  return result.merge(configuration: configuration, status: status) if status && status != 'measured'

  abort "Incomplete results for #{configuration}" unless samples.length == corpus.length
  cases = corpus.zip(samples).map do |input, output|
    input.reject { |key, _| %i[wav raw].include?(key) }
         .merge(output)
         .merge(score(input[:reference], output.fetch('text')))
  end
  speech, silence = cases.partition { |sample| sample[:reference_words].positive? }
  result.merge(
    status: 'measured', configuration: configuration, cases: cases,
    word_error_rate: speech.sum { |sample| sample[:word_errors] }.fdiv(speech.sum { |sample| sample[:reference_words] }),
    silence_words: silence.sum { |sample| sample[:word_errors] },
    real_time_factor: speech.sum { |sample| sample.fetch('decode_ms') } / (1_000 * speech.sum { |sample| sample[:audio_seconds] })
  )
end

options = { model_id: 'whisper-small.en-q5_1', locale: 'en-US', repeats: 3 }
parser = OptionParser.new do |cli|
  cli.banner = 'Usage: ruby script/benchmark_transcription.rb --output NEW_DIR --model FILE [options]'
  cli.on('--output DIR', 'New directory for synthetic audio and report.json') { |value| options[:output] = value }
  cli.on('--model FILE', 'Local Whisper weights for the selected catalog entry') { |value| options[:model] = value }
  cli.on('--model-id ID', 'Whisper catalog entry (default whisper-small.en-q5_1)') { |value| options[:model_id] = value }
  cli.on('--locale TAG', 'Apple Speech locale (default en-US, English corpus)') { |value| options[:locale] = value }
  cli.on('--repeats NUM', Integer, 'Repeat each configuration (default 3)') { |value| options[:repeats] = value }
end
parser.parse!
abort parser.to_s unless ARGV.empty? && options[:model] && options[:output] && options[:repeats].positive?

root = File.expand_path('..', __dir__)
model = File.expand_path(options.fetch(:model))
catalog = JSON.parse(File.read(File.join(root, 'docs/models/manifest.v1.json')))
record = catalog.fetch('models').find { |entry| entry['id'] == options[:model_id] }
abort 'Unknown Whisper catalog ID' unless record
unless File.file?(model) && !File.symlink?(model) && File.size(model) == record.fetch('byte_length') &&
       Digest::SHA256.file(model).hexdigest == record.fetch('sha256')
  abort 'Whisper model does not match the checked model catalog'
end

output = File.expand_path(options.fetch(:output))
Dir.mkdir(output)
target = File.expand_path(ENV.fetch('CARGO_TARGET_DIR', 'target'), root)
whisper = File.join(target, 'debug/examples/transcription_benchmark')
apple = File.join(output, 'benchmark_apple_speech')
run('cargo', 'build', '--locked', '--offline', '--package', 'open-scribe-asr',
    '--example', 'transcription_benchmark', '--target-dir', target, chdir: root)
run('xcrun', 'swiftc', '-O', '-parse-as-library',
    File.join(__dir__, 'benchmark_apple_speech.swift'), '-o', apple)

corpus = synthesize(output)
runs = []
options[:repeats].times do |repeat|
  %w[greedy beam].each do |strategy|
    result = JSON.parse(run(whisper, model, record.fetch('id'), record.fetch('sha256'),
                            strategy, *corpus.map { |sample| sample[:raw] }))
    runs << measured("whisper_#{strategy}", result, corpus).merge(repeat: repeat + 1)
  end
  %w[progressive final].each do |mode|
    configuration = "apple_#{mode}"
    next if runs.any? { |run_result| run_result[:configuration] == configuration && run_result[:status] != 'measured' }

    result = JSON.parse(run(apple, mode, options.fetch(:locale), *corpus.map { |sample| sample[:wav] }))
    runs << measured(configuration, result, corpus).merge(repeat: repeat + 1)
  end
end
metadata = {
  schema: 'open-scribe.transcription-benchmark/v1', os: run('/usr/bin/sw_vers', '-productVersion').strip,
  os_build: run('/usr/bin/sw_vers', '-buildVersion').strip,
  hardware: run('/usr/sbin/sysctl', '-n', 'hw.model').strip,
  git_head: run('git', 'rev-parse', 'HEAD', chdir: root).strip,
  benchmark_source_sha256: [
    __FILE__, File.join(__dir__, 'benchmark_apple_speech.swift'),
    File.join(root, 'crates/open-scribe-asr/examples/transcription_benchmark.rs')
  ].to_h { |path| [File.basename(path), Digest::SHA256.file(path).hexdigest] },
  whisper_model: record.fetch('id'), apple_locale: options.fetch(:locale), runs: runs
}
report = File.join(output, 'report.json')
File.write(report, JSON.pretty_generate(metadata) + "\n")
runs.each do |result|
  label = "#{result[:configuration]} ##{result[:repeat]}"
  if result[:status] == 'measured'
    puts format('%s  WER %.1f%%  RTF %.3f  silence words %d', label,
                result[:word_error_rate] * 100, result[:real_time_factor], result[:silence_words])
  else
    puts "#{label}  #{result.fetch(:status)}"
  end
end
puts report
