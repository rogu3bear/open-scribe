#!/usr/bin/env ruby
# Verifier regression fixtures only; no app, audio devices, build, or mount.
require 'tmpdir'
require 'fileutils'
require_relative 'verify_m1_injected'

Dir.mktmpdir('open-scribe-m1-verifier.') do |root|
  session = '01900000-0000-7000-8000-000000000001'
  directory = File.join(root, 'Sessions', session)
  FileUtils.mkdir_p(directory)
  database = File.join(root, 'Library.sqlite3')
  journal_path = File.join(directory, 'recovery.jsonl')
  verifier = File.join(__dir__, 'verify_m1_injected.rb')
  recovery = { 'session_id' => session, 'result' => 'INJECTED_RECOVERY_GREEN',
    'lifecycle' => 'interrupted', 'rendered_frames' => 0, 'recovery_projection' => 'none' }
  checkpoint = { 'session_id' => session, 'phase' => 'preparation', 'pid' => 1 }
  prepared = { 'event_id' => 'j1', 'sequence' => 1, 'session_id' => session,
    'event_kind' => 'session_directory_ready', 'relative_path' => '.', 'prior_digest' => nil,
    'payload' => { 'subdirectories' => %w[audio video context exports] } }
  event = { 'event_id' => 'e3', 'sequence' => 2, 'session_id' => session, 'event_kind' => 'session_interrupted', 'payload' => {} }
  journal_bytes = ->(records) { records.map { |record| JSON.generate(record) + "\n" }.join }
  write = ->(name, value) { File.write(File.join(root, name), JSON.generate(value)) }
  write.call('checkpoint.json', checkpoint)
  write.call('recovery.json', recovery)
  write.call('recovery-first.json', recovery)
  write.call('media-before.json', {})
  File.write(journal_path, journal_bytes.call([prepared, event]))
  File.write(File.join(root, 'journal-first.sha256'), Digest::SHA256.file(journal_path).hexdigest)
  command('sqlite3', database, <<~SQL)
    CREATE TABLE sessions(id TEXT, lifecycle TEXT);
    CREATE TABLE session_events(id TEXT, session_id TEXT, event_kind TEXT, payload_json TEXT, sequence INTEGER);
    CREATE TABLE segments(relative_path TEXT, digest TEXT, byte_length INTEGER, sample_count INTEGER, channels INTEGER, lifecycle TEXT);
    INSERT INTO sessions VALUES('#{session}', 'interrupted');
    INSERT INTO session_events VALUES('e1', '#{session}', 'session_create_intent', '{"origin":"capture"}', 1);
    INSERT INTO session_events VALUES('e2', '#{session}', 'session_directory_ready', '{"relative_path":"."}', 2);
    INSERT INTO session_events VALUES('e3', '#{session}', 'session_interrupted', '{}', 3);
  SQL
  run = -> { Open3.capture3('ruby', verifier, 'kill-preparation', root, root) }
  output, error, status = run.call
  demand(status.success? && output.include?('M1_INJECTED_KILL_PREPARATION_GREEN'), "control fixture failed: #{error}")
  # UX 6b: the same run read back as interrupted-unnamed needs the visible
  # "Recording interrupted" projection.
  unnamed_run = -> { Open3.capture3('ruby', verifier, 'interrupted-unnamed', root, root) }
  _, error, status = unnamed_run.call
  demand(!status.success? && error.include?('M1_INJECTED_RED:'), 'accepted interrupted-unnamed without a visible status')
  unnamed = recovery.merge('visible_lifecycle' => 'interrupted', 'visible_status' => 'Recording interrupted')
  write.call('recovery.json', unnamed)
  write.call('recovery-first.json', unnamed)
  output, error, status = unnamed_run.call
  demand(status.success? && output.include?('M1_INJECTED_INTERRUPTED_UNNAMED_GREEN'), "interrupted-unnamed control failed: #{error}")
  [['Recovered and ready', 'ready_for_review'], ['Saved locally', 'interrupted'], ['Recording stopped', 'interrupted']].each do |label, lifecycle|
    shown = unnamed.merge('visible_status' => label, 'visible_lifecycle' => lifecycle)
    write.call('recovery.json', shown)
    write.call('recovery-first.json', shown)
    _, error, status = unnamed_run.call
    demand(!status.success? && error.include?('M1_INJECTED_RED:'), "accepted interrupted-unnamed shown as #{label}")
  end
  write.call('recovery.json', recovery)
  write.call('recovery-first.json', recovery)
  # Mapping-only control: Rust's derived-media protocol has journal-only rows.
  events = query(database, 'SELECT id, sequence, event_kind, payload_json FROM session_events ORDER BY sequence;')
  mix = event.merge('event_id' => 'm1', 'event_kind' => 'mixdown_intent', 'sequence' => 3)
  verify_activity(events, [prepared, event, mix], session, 'ready_for_review')
  cases = [
    ['wrong checkpoint', -> { write.call('checkpoint.json', checkpoint.merge('phase' => 'recording')) },
      -> { write.call('checkpoint.json', checkpoint) }],
    ['foreign session', -> { write.call('recovery.json', recovery.merge('session_id' => 'other')) },
      -> { write.call('recovery.json', recovery) }],
    ['false Recording', -> { command('sqlite3', database, "UPDATE sessions SET lifecycle='recording';") },
      -> { command('sqlite3', database, "UPDATE sessions SET lifecycle='interrupted';") }],
    ['changed recovery', -> { write.call('recovery-first.json', recovery.merge('rendered_frames' => 1)) },
      -> { write.call('recovery-first.json', recovery) }],
    ['missing activity record', -> { File.write(journal_path, journal_bytes.call([prepared, event.merge('event_id' => 'other')])) },
      -> { File.write(journal_path, journal_bytes.call([prepared, event])) }],
    ['missing preparation journal', -> { File.write(journal_path, journal_bytes.call([event])) },
      -> { File.write(journal_path, journal_bytes.call([prepared, event])) }],
    ['unprojected recorder event', -> { File.write(journal_path, journal_bytes.call([prepared, event, mix.merge('event_kind' => 'storage_observed')])) },
      -> { File.write(journal_path, journal_bytes.call([prepared, event])) }],
    ['mixdown without reviewable media', -> { File.write(journal_path, journal_bytes.call([prepared, event, mix])) },
      -> { File.write(journal_path, journal_bytes.call([prepared, event])) }],
    ['app error', -> { File.write(File.join(root, 'proof-error'), 'injected failure') },
      -> { File.unlink(File.join(root, 'proof-error')) }],
    ['journal changed on second recovery', -> { File.write(File.join(root, 'journal-first.sha256'), '0' * 64) },
      -> { File.write(File.join(root, 'journal-first.sha256'), Digest::SHA256.file(journal_path).hexdigest) }],
    ['redirected report', -> { File.rename(File.join(root, 'checkpoint.json'), File.join(root, 'saved.json')); File.symlink('saved.json', File.join(root, 'checkpoint.json')) },
      -> { File.unlink(File.join(root, 'checkpoint.json')); File.rename(File.join(root, 'saved.json'), File.join(root, 'checkpoint.json')) }],
  ]
  cases.each do |name, break_fixture, restore|
    break_fixture.call
    _, error, status = run.call
    demand(!status.success? && error.include?('M1_INJECTED_RED:'), "accepted #{name}")
    restore.call
  end
  # Storage-exhaustion ordering: critical storage_observed must precede the
  # storage stop; the reserve release lives only in the in-memory storage_trace
  # (storage_reserve.rs:59) and is never required in the journal.
  base = [prepared, { 'event_kind' => 'marker_added', 'payload' => {} }]
  critical = { 'event_kind' => 'storage_observed', 'payload' => { 'level' => 'critical', 'reserve_bytes' => 536_870_912 } }
  stop = { 'event_kind' => 'stop_requested', 'payload' => { 'origin' => 'storage' } }
  sealed = { 'event_kind' => 'segment_sealed', 'payload' => {} }
  clean = base + [critical, stop, sealed]
  demand(verify_storage_stop(clean, clean, false) == :clean_stop, 'clean storage stop rejected')
  demand(verify_storage_stop(base + [critical], base + [critical], true) == :failed_write, 'fail-closed media write rejected')
  storage_red = [
    ['stop before critical', base + [stop, critical], false],
    ['missing critical', base + [stop], false],
    ['missing stop', base + [critical], false],
    ['zero reserve', base + [critical.merge('payload' => { 'level' => 'critical', 'reserve_bytes' => 0 }), stop], false],
    ['warning not critical', base + [critical.merge('payload' => { 'level' => 'warning', 'reserve_bytes' => 1 }), stop], false],
    ['failed write with unordered stop', base + [stop, critical], true],
  ]
  storage_red.each do |name, records, failed|
    rejected = begin
      verify_storage_stop(records, records, failed)
      false
    rescue RuntimeError
      true
    end
    demand(rejected, "accepted storage #{name}")
  end
  lost = begin
    verify_storage_stop(clean, clean.first(4), false)
    false
  rescue RuntimeError
    true
  end
  demand(lost, 'accepted durable records lost after reopen')
  # The fill helper must refuse the host before opening a filler file.
  volume = File.join(root, 'volume')
  Dir.mkdir(volume)
  _, error, status = Open3.capture3('ruby', File.join(__dir__, 'm1_fill_volume.rb'), volume, root)
  demand(!status.success? && error.include?('not isolated from the host'), 'fill helper admitted host volume')
  demand(!File.exist?(File.join(volume, 'owned-pressure-fill')), 'fill helper wrote before volume admission')
  puts "M1_HARNESS_CONTRACT_GREEN cases=#{cases.length + 7}"
  puts 'proof=verifier_control_and_rejection_fixtures,host_volume_refused_before_write'
  puts 'excludes=app_build,app_runtime,injected_failure_acceptance,m1_completion'
end
