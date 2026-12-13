# Local development evidence only. The reviewer supplies an independently
# retained digest. Release authority stays with the release evidence policy.
require 'digest'
require 'json'
require 'open3'
require 'time'

module M1Evidence
  PERMISSIONS = %w[
    permission-microphone-deny permission-microphone-grant
    permission-system-deny permission-system-grant
    microphone-revoke microphone-restore system-revoke system-restore
  ].freeze
  CURRENT = (PERMISSIONS + %w[
    microphone-disconnect microphone-reconnect airpods-route headphone-route
    sample-rate-change display-disconnect display-reconnect real-sleep-wake
    application-scope record-library interrupted-library real-file-import
    keyboard-controls voiceover-controls accessibility-settings channel-layout
    meet-audibility microphone-only restore-paused restore-replacement restore-twice
  ]).freeze
  ROWS = {'current' => CURRENT, 'macos13' => PERMISSIONS + %w[macos13-picker-capture]}.freeze
  RECOVERY = %w[microphone-reconnect microphone-restore system-restore display-reconnect
                real-sleep-wake interrupted-library restore-paused restore-replacement
                restore-twice record-library meet-audibility macos13-picker-capture].freeze
  NATIVE = %w[keyboard-controls voiceover-controls accessibility-settings application-scope
              restore-replacement macos13-picker-capture].freeze
  PLAYBACK = %w[record-library interrupted-library meet-audibility channel-layout
                microphone-reconnect restore-paused restore-replacement restore-twice
                microphone-only macos13-picker-capture].freeze
  LIVE = {'dual-source.log' => 'M1_DUAL_SOURCE_RUNTIME_GREEN',
          'forced-recovery.log' => 'M1_FORCED_TERMINATION_RECOVERY_GATE_GREEN'}.freeze
  SHA = /\A[0-9a-f]{64}\z/
  class Invalid < StandardError; end

  # Ruby's default JSON parser silently takes the last duplicate key.
  class UniqueMap < Hash
    def []=(key, value)
      raise Invalid, "duplicate field #{key}" if key?(key)
      super
    end
  end

  module_function

  def check(condition, reason)
    raise Invalid, reason unless condition
  end

  def text(value)
    value.is_a?(String) && !value.strip.empty? && !%w[pending unknown skipped unavailable].include?(value.strip.downcase)
  end

  def regular(path)
    check(File.file?(path) && File.realpath(path) == path && File.size?(path), "missing, empty or redirected #{path}")
    path
  end

  def sha(path)
    Digest::SHA256.file(regular(path)).hexdigest
  end

  def json(path)
    value = JSON.parse(File.binread(regular(path)), object_class: UniqueMap)
    check(value.is_a?(Hash), "not an object #{path}")
    value
  end

  def binding(record, digest)
    check(sha(record) == digest, 'candidate changed')
    candidate = json(record)
    {'candidate_sha256' => digest, 'commit' => candidate.fetch('sha'), 'tree' => candidate.fetch('tree'),
     'artifacts' => candidate.fetch('artifacts')}
  end

  def phases(step)
    RECOVERY.include?(step) ? %w[before after recovery] : %w[before after]
  end

  # Commit to the entire evidence directory, including the operator's UI
  # captures and any additional device or playback measurements.
  def inventory(dir)
    check(File.directory?(dir) && File.realpath(dir) == dir, "missing or redirected #{dir}")
    Dir.children(dir).sort.map { |name| [name, sha(File.join(dir, name))] }.to_h
  end

  def observation(dir, bound, platform, step, phase)
    files = inventory(dir)
    obs = json("#{dir}/observation.json")
    notes = json("#{dir}/notes.json")
    check(%w[schema result human_acceptance step phase evidence_errors].all? { |key| obs.key?(key) } &&
          obs.values_at('schema','result','human_acceptance','step','phase','evidence_errors') ==
          [1,'OPERATOR_OBSERVATION',false,step,phase,[]], 'wrong phase, receipt type or evidence errors')
    check(bound.all? { |k, v| obs[k] == v } && files['candidate.json'] == bound['candidate_sha256'] &&
          obs['notes_sha256'] == files['notes.json'], 'observation binding differs')
    check(obs['platform'] == platform && text(obs['library']) && obs['library'].start_with?('/'), 'platform or library differs')
    log = File.readlines(regular("#{dir}/candidate-binding.log"), chomp: true)
    check(log.include?("candidate_record_sha256=#{bound['candidate_sha256']}"), 'binding log differs')
    if platform.fetch('version').start_with?('13.')
      %w[executable debug_dylib info_plist].each do |key|
        check(log.include?("guest_artifact_sha256=#{bound['artifacts'].fetch(key).fetch('sha256')} #{key}"), 'guest app differs')
      end
    end
    check(%w[observer action visible_state recovery_outcome].all? { |k| text(notes[k]) }, 'incomplete observation')
    check(%w[operator native_and_operator].include?(obs['observation_source']) &&
          obs['observation_source'] == notes['observation_source'], 'unknown observation source')
    if NATIVE.include?(step)
      check(obs['observation_source'] == 'native_and_operator' && files['accessibility.txt'] &&
            files['window.png'] && File.binread("#{dir}/window.png", 8) == "\x89PNG\r\n\x1a\n".b,
            'native inspection and window evidence required')
    end
    journals = obs.fetch('journals')
    media = obs.fetch('media')
    check(journals.is_a?(Array) && media.is_a?(Array), 'malformed inventory')
    journals.each_with_index do |entry, n|
      name = "journal-#{n}.jsonl"
      check(entry['saved_as'] == name && files.fetch(name) == entry['sha256'] &&
            File.size("#{dir}/#{name}") == entry['bytes'], 'journal differs')
    end
    if obs.key?('projection_sha256')
      check(files.fetch('projection.sqlite3') == obs['projection_sha256'], 'database differs')
      segments = JSON.parse(File.read(regular("#{dir}/segments.json")))
      raw, status = Open3.capture2('sqlite3', '-readonly', '-json', "#{dir}/projection.sqlite3", 'SELECT * FROM segments;')
      check(status.success? && segments.is_a?(Array) && segments == JSON.parse(raw.strip.empty? ? '[]' : raw),
            'segment projection differs')
      segments.each do |segment|
        next unless segment['digest']
        path = "Sessions/#{segment.fetch('session_id')}/#{segment.fetch('relative_path')}"
        check(media.any? { |m| m['path'] == path && m['sha256'] == segment['digest'] &&
              m['expected_sha256'] == m['sha256'] && m['bytes'] == segment['byte_length'] &&
              m['stable_during_read'] == true && m['matches_rust_receipt'] == true }, 'sealed segment missing or changed')
      end
    else
      check(obs['projection_state'] == 'not_created' && media.empty? && journals.empty?, 'unbound media')
    end
    check(media.all? { |m| SHA.match?(m['sha256'].to_s) && (!m['expected_sha256'] ||
          (m['expected_sha256'] == m['sha256'] && m['matches_rust_receipt'] == true &&
           m['stable_during_read'] == true)) }, 'media mismatch')
    [obs, files]
  end

  def row(dir, bound, platform, step, reviewed_at, qualified_at)
    previous = nil
    hashes = {}
    sealed = {}
    phases(step).each do |phase|
      obs, files = observation("#{dir}/#{phase}", bound, platform, step, phase)
      time = Time.iso8601(obs.fetch('observed_at_utc'))
      check(time.utc? && time >= qualified_at && time <= reviewed_at && (!previous || (previous[0] < time && previous[1] == obs['library'])),
            'observation time or library changed')
      previous = [time, obs['library']]
      current = obs['media'].select { |m| m['expected_sha256'] }.map { |m| [m['path'], m['sha256']] }.to_h
      check(sealed.all? { |path, digest| current[path] == digest }, 'previously sealed media changed')
      sealed = current
      if step == 'real-file-import' && phase == 'after'
        notes = json("#{dir}/after/notes.json")
        hashes_for_import = %w[source_before_sha256 source_after_sha256 managed_sha256].map { |k| notes.fetch(k) }
        check(hashes_for_import.uniq.length == 1 && SHA.match?(hashes_for_import.first), 'import hashes differ')
        db = regular("#{dir}/after/projection.sqlite3")
        raw, status = Open3.capture2('sqlite3', '-readonly', '-json', db, 'SELECT * FROM imports;')
        check(status.success? && JSON.parse(raw).any? { |r| r['id'] == notes.fetch('import_id') &&
          r['source_digest'] == hashes_for_import.first && obs['media'].any? { |m|
            m['path'] == "Sessions/#{r['session_id']}/#{r['relative_path']}" && m['sha256'] == r['source_digest'] && m['stable_during_read'] == true } }, 'import missing')
      end
      if PLAYBACK.include?(step) && phase == phases(step).last
        check(obs['projection_sha256'] && !obs['journals'].empty? && !sealed.empty?, 'no sealed playback evidence')
        segments = JSON.parse(File.read("#{dir}/#{phase}/segments.json"))
        grouped = segments.select { |s| s['digest'] && s['sample_count'].to_i > 0 }.group_by { |s| s['session_id'] }
        session = json("#{dir}/#{phase}/notes.json").fetch('review_session_id')
        query = 'SELECT t.session_id,t.id,s.kind FROM tracks t JOIN sources s ON t.source_id=s.id AND t.session_id=s.session_id;'
        raw, status = Open3.capture2('sqlite3', '-readonly', '-json', "#{dir}/#{phase}/projection.sqlite3", query)
        check(status.success? && !raw.empty?, 'source identities missing')
        sources = JSON.parse(raw).select { |r| r['session_id'] == session }.map { |r| [r['id'],r['kind']] }.to_h
        check(grouped.any? do |id, tracks|
          next false unless id == session
          kinds = tracks.map { |t| sources.fetch(t.fetch('track_id')) }.uniq
          count = tracks.map { |t| t.fetch('track_id') }.uniq.length
          layout = tracks.map { |t| t.fetch('channels') }.uniq.sort
          id == session && obs['journals'].any? { |j| j['path'] == "Sessions/#{id}/recovery.jsonl" } &&
            kinds.include?('microphone') &&
            (step == 'microphone-only' ? count == 1 : (kinds & %w[system_audio application_audio]).any?) &&
            (step != 'channel-layout' || layout == [1,2])
        end, 'missing session, tracks or channel layout')
      end
      hashes[phase] = files
    end
    Digest::SHA256.hexdigest(JSON.generate(hashes))
  end

  def host
    %w[productVersion buildVersion].map { |key|
      value, status = Open3.capture2('/usr/bin/sw_vers', "-#{key}")
      check(status.success?, 'host version unavailable')
      value.strip
    }
  end

  def live_logs(dir, bound)
    LIVE.map do |name, marker|
      path = "#{dir}/#{name}"
      lines = File.readlines(regular(path), chomp: true)
      expected = [marker, "commit=#{bound['commit']}", "tree=#{bound['tree']}",
                  "candidate_record_sha256=#{bound['candidate_sha256']}"]
      bound['artifacts'].each { |key, artifact| expected << "artifact_sha256=#{artifact.fetch('sha256')} #{key}" }
      check((expected - lines).empty? && lines.grep(/_RED\b|_HOLD\b/).empty?, "unqualified #{name}")
      [name, sha(path)]
    end.to_h
  end

  def review(record, digest, pin)
    bound = binding(record, digest)
    root = File.dirname(record)
    dir = "#{root}/m1-attended"
    draft = pin == 'draft'
    file = "#{dir}/review.json"
    if draft
      version, build = host
      document = {'schema' => 1, 'candidate_sha256' => digest, 'reviewer' => '', 'reviewed_at_utc' => '',
                  'platforms' => {'current' => {'version' => version, 'build' => build},
                                  'macos13' => {'version' => '', 'build' => ''}}, 'rows' => {}}
      reviewed = Time.now
    else
      check(SHA.match?(pin) && sha(file) == pin, 'review digest missing or changed')
      document = json(file)
      check(document['schema'] == 1 && document['candidate_sha256'] == digest &&
            text(document['reviewer']), 'missing reviewer or wrong candidate')
      reviewed = Time.iso8601(document.fetch('reviewed_at_utc'))
      check(reviewed.utc? && reviewed <= Time.now && reviewed >= File.mtime("#{root}/checks.json"), 'invalid review time')
      os = document.fetch('platforms')
      check(os.fetch('current').values_at('version','build') == host, 'current host changed')
      guest = os.fetch('macos13')
      check(guest['version'].to_s.match?(/\A13\.\d+(\.\d+)?\z/) && text(guest['build']) &&
            guest['build'] != os['current']['build'], 'macOS 13 missing')
    end
    rows = document.fetch('rows')
    required = ROWS.flat_map { |system, steps| steps.map { |step| "#{system}/#{step}" } }
    check(draft || rows.keys.sort == required.sort, 'missing or unexpected attended rows')
    errors = []
    required.each do |key|
      system, step = key.split('/')
      begin
        platform = document.fetch('platforms').fetch(system)
        if draft && system == 'macos13' && platform['version'].empty?
          first = json("#{dir}/#{key}/before/observation.json")
          platform.replace(first.fetch('platform'))
        end
        fingerprint = row("#{dir}/#{key}", bound, platform, step, reviewed, File.mtime("#{root}/checks.json"))
        unless draft
          result = rows.fetch(key)
          check(result['evidence_sha256'] == fingerprint && result['decision'] == 'passed' &&
                text(result['outcome']) && text(result['setup']), 'missing acceptance or evidence changed')
        end
      rescue StandardError => e
        errors << "#{key} (#{e.message})"
        fingerprint = nil
      end
      rows[key] = {'decision' => 'pending', 'setup' => '', 'outcome' => '', 'evidence_sha256' => fingerprint} if draft
    end
    begin
      inputs = live_logs(dir, bound)
      %w[m1-injected-live-pause-resume.json m1-two-hour.json checks.json].each { |name| inputs[name] = sha("#{root}/#{name}") }
      check(draft || document['inputs'] == inputs, 'live checks changed')
      document['inputs'] = inputs if draft
    rescue StandardError => e
      errors << "live checks (#{e.message})"
    end
    if draft
      puts JSON.pretty_generate(document)
      warn "Pending evidence: #{errors.length}" unless errors.empty?
    else
      check(errors.empty?, errors.join('; '))
      check(sha(file) == pin, 'review changed during verification')
      puts "attended_rows=#{required.length}"
      puts "review_sha256=#{pin}"
    end
  end

  def drift(root, digest)
    receipt = json("#{root}/m1-two-hour.json")
    dir = receipt.fetch('proof_root')
    check(receipt.values_at('schema','result','candidate_sha256') ==
          [1,'M1_TWO_HOUR_SYNCHRONIZATION_GREEN',digest] &&
          receipt['seconds'].is_a?(Integer) && (7200..10770).cover?(receipt['seconds']) &&
          File.dirname(dir) == root && File.basename(dir).match?(/\Am1-two-hour\.[A-Za-z0-9]+\z/),
          'invalid two-hour receipt')
    {'report' => 'drift-report.json', 'analysis_log' => 'analysis.log', 'playback_log' => 'playback.log'}.each do |key, name|
      check(sha("#{dir}/#{name}") == receipt["#{key}_sha256"], "changed #{name}")
    end
    report = json("#{dir}/drift-report.json")
    run = json("#{dir}/run.json")
    analysis = File.readlines("#{dir}/analysis.log", chomp: true)
    check(run['result'] == 'saved' && text(run['session_id']) && run['session_id'] == report['session_id'] &&
          report['schema'] == 'open-scribe.drift-measurement/v1' && report['reasons'] == [] &&
          report['result'] == 'M1_TWO_HOUR_DRIFT_GREEN' && analysis.first == report['result'], 'run or detector failed')
    stimulus = json("#{dir}/stimulus/stimulus.json")
    playback = File.readlines("#{dir}/playback.log", chomp: true)
    values = %w[output_route playback_started_ms playback_stopped_ms].map do |key|
      matches = playback.grep(/^#{key}=/)
      check(matches.length == 1, 'missing or ambiguous playback log')
      matches.first.split('=', 2).last
    end
    check(text(values[0]) && Integer(values[2]) - Integer(values[1]) >= 7_200_000, 'playback route or duration')
    check(stimulus['sample_rate_hz'] == 48_000 && stimulus['period_frames'].is_a?(Integer) &&
          (1..1_440_000).cover?(stimulus['period_frames']), 'invalid stimulus cadence')
    check(stimulus == report['stimulus'] && stimulus['schema'] == 'open-scribe.drift-stimulus/v1' &&
          stimulus['wav_sha256'] == report['stimulus_sha256_expected'] && SHA.match?(stimulus.fetch('wav_sha256')),
          'stimulus differs')
    summary = report.fetch('summary')
    method = report.fetch('method')
    limit = 100_000_000
    required = method.fetch('required_coverage_ns')
    count = stimulus.fetch('pulse_count')
    check(required.is_a?(Integer) && required >= 7_200_000_000_000 && method['limit_ns'] == limit &&
          summary.values_at('source_failures','pulses_with_a_missing_track','pulses_with_an_ambiguous_track') == [0,0,0] &&
          count.is_a?(Integer) && count >= 241 && summary.values_at('pulses_expected','pulses_detected_in_both') == [count,count],
          'coverage, pulse or source failure')
    pulses = report.fetch('detections')
    check(pulses.is_a?(Array) && pulses.size == count, 'missing detections')
    times = []
    offsets = pulses.each_with_index.map do |pulse, index|
      mic, mac = %w[microphone computer].map do |side|
        point = pulse.fetch(side)
        check(point['status'] == 'detected' && point['session_ns'].is_a?(Integer), 'unmatched pulse')
        point.fetch('session_ns')
      end
      check(pulse['index'] == index && (times.empty? || mac > times.last) && pulse['offset_ns'] == mic - mac &&
            pulse['drift_ns'] == mic - mac - summary.fetch('first_offset_ns'), 'inconsistent detection')
      times << mac
      mic - mac
    end
    coverage = times.last - times.first
    offset = offsets.map(&:abs).max
    delta = offsets.map { |n| (n - offsets.first).abs }.max
    check(coverage >= required && offset <= limit && delta <= limit &&
          summary.values_at('coverage_ns','first_offset_ns','max_abs_offset_ns','max_abs_drift_ns') ==
          [coverage, offsets.first, offset, delta], 'drift, offset or coverage out of bounds')
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    command, record, digest, pin = ARGV
    if command == 'drift'
      M1Evidence.drift(File.dirname(record), digest)
    elsif command == 'review'
      M1Evidence.review(record, digest, pin)
    else
      abort 'Use script/check.sh --m1-complete'
    end
  rescue StandardError => e
    warn "M1 evidence incomplete: #{e.message}"
    exit 1
  end
end
