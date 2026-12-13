# Run only inside check_m1_operator_snapshot.sh's inert, disposable repository.
require_relative 'm1_evidence'
require 'fileutils'
require 'base64'

record = ARGV.shift
abort 'fixture required' unless File.basename(Dir.pwd).start_with?('open-scribe-operator-test.') &&
  record == File.join(Dir.pwd, 'candidate/candidate.json') && File.read('source.txt') == "committed fixture\n"
root = File.dirname(record)
digest = M1Evidence.sha(record)
bound = M1Evidence.binding(record, digest)
['closed WAL #1?', 'live'].each do |name|
  path = File.join(Dir.pwd, 'evidence', name)
  platform = M1Evidence.json("#{path}/observation.json").fetch('platform')
  original = M1Evidence.inventory(path)
  M1Evidence.observation(path, bound, platform, 'fixture', 'after')
  abort 'verification changed the snapshot' unless original == M1Evidence.inventory(path)
end
dir = "#{root}/m1-attended"
Dir.mkdir(dir)
def write(path, data)
  File.write(path, JSON.generate(data))
end

def reject
  yield
  abort 'invalid evidence accepted'
rescue M1Evidence::Invalid, KeyError
  true
end

command = ['bash', 'script/check_m1_complete.sh', '--candidate', record]
def gate(command, expected, *args)
  output, status = Open3.capture2e(*(command + args))
  marker = expected ? 'M1_COMPLETE_GREEN' : 'M1_COMPLETE_HOLD'
  abort output unless status.exitstatus == (expected ? 0 : 1) && output.lines.map(&:chomp).include?(marker)
  abort 'release admission' if expected && !output.include?('release_admission=false')
end

ARGV.each do |scenario|
  proof = "#{root}/m1-#{scenario}.fixture"
  Dir.mkdir(proof)
  log = "#{proof}/harness.log"
  File.write(log, "M1_INJECTED_#{scenario.upcase.tr('-', '_')}_GREEN\ncandidate_record_sha256=#{digest}\nscenario=#{scenario}\nproof_root=#{proof}\n")
  write("#{root}/m1-injected-#{scenario}.json", schema: 1, candidate_sha256: digest, scenario: scenario,
        result: 'M1_INJECTED_CASE_GREEN', proof_root: proof, log_sha256: M1Evidence.sha(log))
end
proof = "#{root}/m1-two-hour.fixture"
FileUtils.mkdir_p("#{proof}/stimulus")
stimulus = {'schema'=>'open-scribe.drift-stimulus/v1', 'wav_sha256'=>'b'*64, 'pulse_count'=>361,
            'sample_rate_hz'=>48000, 'period_frames'=>960000}
write("#{proof}/stimulus/stimulus.json", stimulus)
write("#{proof}/run.json", result: 'saved', session_id: 'fixture')
File.write("#{proof}/analysis.log", "M1_TWO_HOUR_DRIFT_GREEN\n")
File.write("#{proof}/playback.log", "output_route=fixture\nplayback_started_ms=1\nplayback_stopped_ms=7260001\n")
duration = 7_200_000_000_000
pulses = 361.times.map do |i|
  point = {status: 'detected', session_ns: i*20_000_000_000}
  {index: i, computer: point, microphone: point, offset_ns: 0, drift_ns: 0}
end
summary = {source_failures: 0, pulses_with_a_missing_track: 0, pulses_with_an_ambiguous_track: 0,
           pulses_expected: 361, pulses_detected_in_both: 361, first_offset_ns: 0,
           coverage_ns: duration, max_abs_offset_ns: 0, max_abs_drift_ns: 0}
report = {schema: 'open-scribe.drift-measurement/v1', result: 'M1_TWO_HOUR_DRIFT_GREEN',
          session_id: 'fixture', reasons: [], stimulus: stimulus, stimulus_sha256_expected: stimulus['wav_sha256'],
          method: {required_coverage_ns: duration, limit_ns: 100_000_000}, summary: summary, detections: pulses}
emit = lambda do |doc|
  write("#{proof}/drift-report.json", doc)
  write("#{root}/m1-two-hour.json", schema: 1, result: 'M1_TWO_HOUR_SYNCHRONIZATION_GREEN',
        seconds: 7260, candidate_sha256: digest, proof_root: proof,
        analysis_log_sha256: M1Evidence.sha("#{proof}/analysis.log"),
        playback_log_sha256: M1Evidence.sha("#{proof}/playback.log"),
        report_sha256: M1Evidence.sha("#{proof}/drift-report.json"))
end
[:coverage_ns, :max_abs_drift_ns, :max_abs_offset_ns, :source_failures, :pulses_with_an_ambiguous_track].each do |key|
  emit.call(report.merge(summary: summary.merge(key => key == :coverage_ns ? duration-1 : 100_000_001)))
  reject { M1Evidence.drift(root, digest) }
end
emit.call(report.merge(detections: pulses.drop(1)))
reject { M1Evidence.drift(root, digest) }
emit.call(report)
M1Evidence.drift(root, digest)
gate(command, false)

M1Evidence::LIVE.each do |name, marker|
  File.write("#{dir}/#{name}", File.read('evidence/valid/candidate-binding.log') + marker + "\n")
end
os = M1Evidence.host
File.utime(Time.now-60, Time.now-60, "#{root}/checks.json")
platforms = {'current'=>{'version'=>os[0], 'build'=>os[1]}, 'macos13'=>{'version'=>'13.6', 'build'=>'22Fixture'}}
M1Evidence::ROWS.each do |system, steps|
  steps.each do |step|
    phases = M1Evidence.phases(step)
    phases.each_with_index do |phase, i|
      folder = "#{dir}/#{system}/#{step}/#{phase}"
      FileUtils.mkdir_p(folder)
      FileUtils.cp(record, "#{folder}/candidate.json")
      FileUtils.cp('evidence/valid/candidate-binding.log', folder)
      if system == 'macos13'
        File.open("#{folder}/candidate-binding.log", 'a') do |log|
          %w[executable debug_dylib info_plist].each { |k| log.puts "guest_artifact_sha256=#{bound['artifacts'][k]['sha256']} #{k}" }
        end
      end
      notes = {observer: 'fixture', observation_source: 'native_and_operator', action: step,
               visible_state: phase, recovery_outcome: 'inert', review_session_id: 'fixture'}
      if step == 'real-file-import'
        notes.merge!(source_before_sha256: 'a'*64, source_after_sha256: 'a'*64, managed_sha256: 'a'*64, import_id: 'example')
      end
      write("#{folder}/notes.json", notes)
      obs = bound.merge(schema: 1, result: 'OPERATOR_OBSERVATION', human_acceptance: false,
        evidence_errors: [], library: '/inert', platform: platforms[system],
        observed_at_utc: (Time.now.utc-10+i).iso8601, observation_source: 'native_and_operator',
        step: step, phase: phase, notes_sha256: M1Evidence.sha("#{folder}/notes.json"),
        projection_state: 'not_created', journals: [], media: [])
      if M1Evidence::NATIVE.include?(step)
        File.write("#{folder}/accessibility.txt", 'fixture AXWindow')
        File.binwrite("#{folder}/window.png", Base64.decode64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M/wHwAF/gL+AvzZVwAAAABJRU5ErkJggg=='))
      end
      if step == 'real-file-import' && phase == 'after'
        db = "#{folder}/projection.sqlite3"
        abort unless system('sqlite3', db, "CREATE TABLE segments(id); CREATE TABLE imports(id,session_id,relative_path,source_digest); INSERT INTO imports VALUES('example','fixture','input.caf','#{'a'*64}');")
        obs.delete(:projection_state)
        obs[:projection_sha256] = M1Evidence.sha(db)
        obs[:media] << {path: 'Sessions/fixture/input.caf', sha256: 'a'*64, stable_during_read: true}
        File.write("#{folder}/segments.json", '[]')
      end
      if M1Evidence::PLAYBACK.include?(step) && phase == phases.last
        db = "#{folder}/projection.sqlite3"
        rows = step == 'microphone-only' ? [1] : [1,2]
        sql = 'CREATE TABLE segments(session_id,relative_path,track_id,channels,sample_count,digest,byte_length);'
        sql += 'CREATE TABLE tracks(session_id,id,source_id); CREATE TABLE sources(session_id,id,kind);'
        rows.each do |n|
          sql += "INSERT INTO tracks VALUES('fixture','track#{n}',#{n}); INSERT INTO sources VALUES('fixture',#{n},'#{n == 1 ? 'microphone' : 'system_audio'}');"
          hash = Digest::SHA256.hexdigest(n.to_s)
          sql += "INSERT INTO segments VALUES('fixture','#{n}.caf','track#{n}',#{n},1,'#{hash}',1);"
          obs[:media] << {path: "Sessions/fixture/#{n}.caf", bytes: 1, expected_sha256: hash, sha256: hash,
                          stable_during_read: true, matches_rust_receipt: true}
        end
        abort unless system('sqlite3', db, sql)
        data, status = Open3.capture2('sqlite3','-readonly','-json',db,'SELECT * FROM segments;')
        abort unless status.success?
        File.write("#{folder}/segments.json", data)
        obs.delete(:projection_state)
        obs[:projection_sha256] = M1Evidence.sha(db)
        File.write("#{folder}/journal-0.jsonl", "{}\n")
        obs[:journals] << {path:'Sessions/fixture/recovery.jsonl', saved_as:'journal-0.jsonl', bytes:3,
                           sha256: M1Evidence.sha("#{folder}/journal-0.jsonl")}
      end
      write("#{folder}/observation.json", obs)
    end
  end
end
draft, status = Open3.capture2(*command, '--draft-review')
abort draft unless status.success?
review = JSON.parse(draft)
file = "#{dir}/review.json"
abort unless review['rows'].size == 38 && review['rows'].values.all? { |r| r['decision'] == 'pending' && r['evidence_sha256'] }
review.merge!('reviewed_at_utc'=>Time.now.utc.iso8601(6), 'reviewer'=>'inert control')
write(file, review)
reject { M1Evidence.review(record, digest, M1Evidence.sha(file)) }
review['rows'].each_value { |r| r.merge!('decision'=>'passed', 'setup'=>'inert', 'outcome'=>'fixture') }
write(file, review)
pin = M1Evidence.sha(file)
gate(command, true, '--review-sha256', pin)
gate(command, false, '--review-sha256', '0'*64)
%w[macos13/permission-microphone-deny current/microphone-reconnect].each do |key|
  write(file, review.merge('rows'=>review['rows'].reject { |name,_| name == key }))
  reject { M1Evidence.review(record, digest, M1Evidence.sha(file)) }
end
write(file, review)
%w[current/voiceover-controls/after/window.png current/record-library/recovery/segments.json
   current/microphone-restore/after/notes.json macos13/permission-system-grant/before/observation.json
   current/restore-twice/recovery/journal-0.jsonl forced-recovery.log].each do |path|
  path = "#{dir}/#{path}"
  original = File.binread(path)
  File.binwrite(path, original + ' ')
  reject { M1Evidence.review(record, digest, pin) }
  File.binwrite(path, original)
end
File.write("#{proof}/analysis.log", 'changed')
gate(command, false, '--review-sha256', pin)
puts 'M1_EVIDENCE_TEST_GREEN inert fixtures only, no attended or release proof'
