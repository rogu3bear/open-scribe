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
  # The fill helper must refuse the host before opening a filler file.
  volume = File.join(root, 'volume')
  Dir.mkdir(volume)
  _, error, status = Open3.capture3('ruby', File.join(__dir__, 'm1_fill_volume.rb'), volume, root)
  demand(!status.success? && error.include?('not isolated from the host'), 'fill helper admitted host volume')
  demand(!File.exist?(File.join(volume, 'owned-pressure-fill')), 'fill helper wrote before volume admission')
  # DiskImages can report aliases such as /var/folders even when the app
  # supplies /private/var/folders.
  require_relative 'm1_fill_volume'
  path_alias = File.join(root, 'fixture-alias')
  File.symlink(root, path_alias)
  image = File.join(root, 'pressure.sparseimage')
  File.write(image, '')
  attachment = {
    'owner-uid' => Process.euid, 'image-path' => File.join(path_alias, File.basename(image)),
    'system-entities' => [{'mount-point' => File.join(path_alias, File.basename(volume))}]
  }
  demand(fixture_attachment?([attachment], image, volume), 'rejected equivalent DiskImages aliases')
  demand(!fixture_attachment?([attachment.merge('owner-uid' => Process.euid + 1)], image, volume),
         'admitted foreign DiskImages owner')
  demand(!fixture_attachment?([attachment.merge('image-path' => File.basename(image))], image, volume),
         'admitted relative disk image path')
  demand(!fixture_attachment?([attachment.merge('system-entities' => [{'mount-point' => root}])], image, volume),
         'admitted unrelated mount')
  # The inert child observes the real launch arguments and directory at startup.
  launch_root = File.join(root, 'launch-root')
  Dir.mkdir(launch_root)
  child = File.join(root, 'fixture-app')
  File.write(child, <<~'BASH')
    #!/usr/bin/env bash
    set -eu
    root="$M1_FIXTURE_ROOT"
    if [[ "$#" == 6 && "$1" == --m1-injected-proof-root && "$2" == "$root" &&
          "$3" == --m1-proof-media-root && "$4" == "$root/media" &&
          "$5" == --m1-injected-case && "$6" == storage-warning &&
          -d "$4" && ! -L "$4" && -O "$4" ]]; then
        echo owned-media-root-at-launch >"$root/proof-error"
    else
        echo invalid-launch >"$root/proof-error"
    fi
  BASH
  File.chmod(0700, child)
  probe = <<~'BASH'
    set -euo pipefail
    source "$1/m1_injected_case.sh"
    candidate_assert() { :; }
    run_case storage-warning "$3" "$2"
  BASH
  _, error, status = Open3.capture3({ 'M1_FIXTURE_ROOT' => launch_root }, 'bash', '-c', probe,
                                     'launch-setup-probe', __dir__, child, launch_root)
  observed = File.join(launch_root, 'proof-error')
  demand(status.exitstatus == 1 && error.include?('M1_INJECTED_RED:') &&
         File.file?(observed) && File.read(observed).strip == 'owned-media-root-at-launch',
         "proof launch root setup failed: #{error}")
  # Exercise the real EXIT trap and pressure-file removal after a failure.
  # The app and mount commands below have no host effects.
  cleanup_probe = <<~'BASH'
    set -euo pipefail
    source "$1/m1_injected_case.sh"
    probe_root="$2"
    candidate_assert() { :; }
    fixture_app() { :; }
    hdiutil() {
      case "$1" in
        create|attach) return 0 ;;
        detach)
          [[ "$2" == "$probe_root/volume" && ! -e "$2/owned-pressure-fill" ]] || return 1
          echo detached >>"$probe_root/cleanup.log" ;;
        *) return 1 ;;
      esac
    }
    ruby() {
      [[ "$1" == */m1_fill_volume.rb && "$2" == "$probe_root/volume" && "$3" == "$probe_root" ]] || return 1
      mkdir "$2/owned-pressure-fill"
      : >"$2/owned-pressure-fill/reserve"
      : >"$2/owned-pressure-fill/tail"
    }
    touch() {
      [[ "$1" == "$probe_root/injection-go" ]] || return 1
      echo "$app_pid" >"$probe_root/expected-pid"
      return 37
    }
    kill() {
      [[ "$2" == "$(cat "$probe_root/expected-pid")" ]] || return 1
      if [[ "$1" == -KILL ]]; then echo stopped >>"$probe_root/cleanup.log"; fi
    }
    wait() { [[ "$1" == "$(cat "$probe_root/expected-pid")" ]]; }
    (run_case storage-exhaustion "$probe_root" fixture_app) 2>&1 | cat
  BASH
  ['/bin/bash', 'bash'].each_with_index do |bash, index|
    probe_root = File.join(root, "pressure-cleanup-#{index}")
    Dir.mkdir(probe_root)
    File.write(File.join(probe_root, 'injection-ready.json'), '{}')
    output, error, status = Open3.capture3(bash, '-c', cleanup_probe, 'pressure-cleanup', __dir__, probe_root)
    log = File.join(probe_root, 'cleanup.log')
    demand(status.exitstatus == 37 && File.file?(log) && File.readlines(log, chomp: true) == %w[stopped detached],
           "#{bash} lost the failure status or skipped pressure cleanup: #{output}#{error}")
  end
  puts "M1_HARNESS_CONTRACT_GREEN cases=#{cases.length + 9}"
  puts 'proof=verifier_control_and_rejection_fixtures,owned_launch_media_root,host_volume_refused_before_write,owned_disk_image_aliases,failed_pressure_case_cleanup'
  puts 'excludes=app_build,app_runtime,injected_failure_acceptance,m1_completion'
end
