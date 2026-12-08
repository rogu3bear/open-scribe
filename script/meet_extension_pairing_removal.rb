def meet_owned_directory(path, private_only: true)
  info = File.lstat(path)
  return if info.directory? && info.uid == Process.euid && (!private_only || info.mode & 0o777 == 0o700)

  raise "Unexpected Meet directory at #{path}"
rescue Errno::ENOENT
  nil
end

def meet_owned_file(path, mode)
  info = File.lstat(path)
  return info if info.file? && info.uid == Process.euid && info.mode & 0o777 == mode

  raise "Unexpected Meet file at #{path}"
rescue Errno::ENOENT
  nil
end

def meet_file_identity(info)
  [info.dev, info.ino, info.uid, info.mode, info.size, info.mtime, info.ctime]
end

def meet_json_file(path, snapshot)
  File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
    stat = file.stat
    raise "Meet file changed at #{path}" unless meet_file_identity(stat) == meet_file_identity(snapshot) && (1..16_384).cover?(stat.size)

    JSON.parse(file.read(16_385))
  end
end

def meet_lsof(*arguments)
  output, error, status = Open3.capture3("/usr/sbin/lsof", "-w", "-nP", *arguments)
  # lsof exits 1 when any requested executable is absent, even if another matched.
  return output.lines.map(&:chomp) if status.success? || (status.exitstatus == 1 && error.empty?)

  raise "Could not check for an active Open Scribe listener or relay"
end

def meet_idle_pairing(library, app, relay, socket)
  check = meet_lsof("-a", "-p", Process.pid.to_s, "-Fp")
  raise "Could not inspect processes. Run removal from a normal macOS Terminal." unless check.include?("p#{Process.pid}")

  app_plist = File.join(app, "Contents", "Info.plist")
  properties, = run("/usr/bin/plutil", "-convert", "json", "-o", "-", app_plist)
  executable = JSON.parse(properties).fetch("CFBundleExecutable")
  raise "Unexpected Open Scribe executable name" unless File.basename(executable) == executable

  executable_paths = [File.join(app, "Contents", "MacOS", executable), relay].select { |path| File.file?(path) }
  running = meet_lsof("-a", "-u", Process.euid.to_s, "-d", "txt", "-Fp", "--", *executable_paths)
  raise "Close the paired Open Scribe app and its Chrome Meet recording before removal" unless running.empty?

  begin
    socket_stat = File.lstat(socket)
    raise "Unexpected file in place of the Meet socket" unless socket_stat.socket? && socket_stat.uid == Process.euid

    folder = File.stat(File.dirname(socket))
    alias_socket = "/.vol/#{folder.dev}/#{folder.ino}/s"
    listening = meet_lsof("-a", "-u", Process.euid.to_s, "-U", "-Fn")
    if listening.include?("n#{socket}") || listening.include?("n#{alias_socket}")
      raise "Close the active Open Scribe Meet listener before removal"
    end
  rescue Errno::ENOENT
    # A paired build may never have opened its listener.
  end

  lock_path = File.join(library, "open-scribe-instance.lock")
  lock = meet_owned_file(lock_path, 0o600)
  return yield unless lock

  File.open(lock_path, File::RDWR | File::NOFOLLOW | File::NONBLOCK) do |file|
    unless meet_file_identity(file.stat) == meet_file_identity(lock) && file.flock(File::LOCK_EX | File::LOCK_NB)
      raise "Close Open Scribe before removing the Meet pairing"
    end
    yield
  end
end

def remove_meet_pairing(requested_app, staging_root = nil)
  app, bundle, app_digest = app_identity(requested_app)
  relay_directory, manifest_directory, library = pairing_locations(app, bundle, staging_root)
  meet = File.join(library, "meet")
  meet_owned_directory(library) if staging_root
  meet_owned_directory(relay_directory)
  meet_owned_directory(manifest_directory, private_only: !!staging_root)
  meet_owned_directory(meet)

  manifest = File.join(manifest_directory, "#{HOST_NAME}.json")
  relay = File.join(relay_directory, "open-scribe-meet-relay")
  pairing = File.join(meet, "pairing.json")
  config = File.join(relay_directory, "configuration.json")
  # Disable new Chrome launches first. Keep config until last so a partial removal can resume.
  files = {manifest => 0o600, relay => 0o700, pairing => 0o600, config => 0o600}
  snapshots = files.to_h { |path, mode| [path, meet_owned_file(path, mode)] }
  unless snapshots.values.any?
    puts "MEET_PAIRING_ALREADY_ABSENT"
    return
  end
  unless snapshots.values.drop_while(&:nil?).none?(&:nil?)
    raise "Pairing files do not match an intact or partially removed Meet setup"
  end

  expected_config = {"appPath" => app, "appBundleID" => bundle, "appCDHash" => app_digest, "libraryRoot" => library}
  raise "The recorded pairing points to a different app or Library" unless meet_json_file(config, snapshots.fetch(config)) == expected_config

  if snapshots[manifest] && meet_json_file(manifest, snapshots[manifest]) != chrome_manifest_contents(relay)
    raise "The existing Chrome manifest is not this Meet pairing"
  end
  if snapshots[pairing]
    receipt = meet_json_file(pairing, snapshots[pairing])
    valid = receipt.is_a?(Hash) && receipt.keys.sort == %w[appPath relayCDHash relayPath] &&
      receipt["appPath"] == app && receipt["relayPath"] == relay && receipt["relayCDHash"].is_a?(String) &&
      receipt["relayCDHash"].match?(/\A[0-9a-f]{40}\z/)
    raise "The existing pairing receipt names a different relay" unless valid

    if snapshots[relay]
      run("/usr/bin/codesign", "--verify", "--strict", relay)
      raise "The existing relay is not the one recorded in the pairing" unless cdhash(relay) == receipt["relayCDHash"]
    end
  end

  meet_idle_pairing(library, app, relay, File.join(meet, "s")) do
    snapshots.each do |path, original|
      next unless original

      current = meet_owned_file(path, files.fetch(path))
      raise "Meet file changed during removal at #{path}" unless current && meet_file_identity(current) == meet_file_identity(original)

      File.unlink(path)
    end
  end
  puts "MEET_PAIRING_REMOVED"
end
