#!/usr/bin/env ruby
# Pair the Chrome extension with one exact local Open Scribe build.
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require_relative "meet_extension_pairing_removal"

HOST_NAME = "app.open_scribe.meet".freeze
EXTENSION_ORIGIN = "chrome-extension://eabjncomhakkpmogfijpfgapagngpnae/".freeze
ORDINARY_BUNDLE = "app.open-scribe.dev".freeze
VERIFICATION_BUNDLE = "app.open-scribe.dev.verification".freeze
INSTALLED_APP = "/Applications/Open Scribe.app".freeze

def run(*arguments)
  stdout, stderr, status = Open3.capture3(*arguments)
  raise "#{File.basename(arguments.first)} failed: #{stderr.strip}" unless status.success?

  [stdout, stderr]
end

def cdhash(path)
  _, details = run("/usr/bin/codesign", "-d", "--verbose=4", path)
  digest = details[/^CDHash=([0-9a-f]{40})$/, 1]
  raise "Could not read the exact code identity at #{path}" unless digest

  digest
end

def app_identity(path)
  raise "Choose an absolute .app path" unless path.start_with?("/") && path.end_with?(".app")

  path = File.realpath(path)
  info_path = File.join(path, "Contents", "Info.plist")
  info, = run("/usr/bin/plutil", "-convert", "json", "-o", "-", info_path)
  properties = JSON.parse(info)
  raise "Choose a build with Meet recording support" unless properties["OpenScribeMeetProtocol"] == 1
  bundle = properties.fetch("CFBundleIdentifier")
  raise "Choose an Open Scribe app bundle" unless [ORDINARY_BUNDLE, VERIFICATION_BUNDLE].include?(bundle)

  run("/usr/bin/codesign", "--verify", "--strict", path)
  [path, bundle, cdhash(path)]
end

def production_library(app, bundle)
  entitlements, = run("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app)
  sandboxed = false
  unless entitlements.empty?
    json, status = Open3.capture2("/usr/bin/plutil", "-convert", "json", "-o", "-", "-", stdin_data: entitlements)
    raise "Could not read the selected app's signed entitlements" unless status.success?
    sandboxed = JSON.parse(json).fetch("com.apple.security.app-sandbox", false)
  end
  user_library = File.join(Dir.home, "Library")
  user_library = File.join(user_library, "Containers", bundle, "Data", "Library") if sandboxed
  info, = run("/usr/bin/plutil", "-convert", "json", "-o", "-", File.join(app, "Contents", "Info.plist"))
  development = JSON.parse(info)["OpenScribeDebugStorageRouting"] == "YES" && app != INSTALLED_APP
  name = development ? "Open Scribe Development" : "Open Scribe"
  library = File.join(user_library, "Application Support", name)
  raise "Open the selected build normally once to establish its Library before pairing" unless File.directory?(library)

  canonical = File.realpath(library)
  if development && canonical != File.join(File.realpath(File.dirname(library)), name)
    raise "The development Library must not be redirected"
  end
  canonical
end

def private_directory(path, created_directories)
  Dir.mkdir(path, 0o700)
  created_directories << path
  path
rescue Errno::EEXIST
  stat = File.lstat(path)
  raise "Expected a private directory at #{path}" unless stat.directory? && stat.uid == Process.euid && stat.mode & 0o777 == 0o700

  path
end

def create_file(path, contents, mode, created_files)
  File.open(path, File::WRONLY | File::CREAT | File::EXCL, mode) do |file|
    identity = file.stat
    created_files << [path, identity.dev, identity.ino]
    file.binmode
    file.write(contents)
    file.fsync
  end
end

def install_file(path, contents, mode, created_files)
  Dir.mktmpdir(".pair-", File.dirname(path)) do |directory|
    prepared = File.join(directory, "file")
    create_file(prepared, contents, mode, created_files)
    # A hard link publishes a complete file atomically without replacing a prior file.
    stat = File.stat(prepared)
    File.link(prepared, path)
    created_files << [path, stat.dev, stat.ino]
  end
end

def ensure_socket_path(directory)
  return if File.join(directory, "s").bytesize < 104

  info = File.stat(directory)
  alias_path = "/.vol/#{info.dev}/#{info.ino}"
  alias_info = File.stat(alias_path)
  raise "This Library has no usable UNIX socket path" unless alias_info.directory? && alias_info.dev == info.dev && alias_info.ino == info.ino
end

def pairing_locations(app, bundle, staging_root)
  if !staging_root && bundle != ORDINARY_BUNDLE
    raise "Choose an ordinary build for pairing with the normal Chrome profile"
  end
  if staging_root
    raise "Choose an absolute, existing disposable stage directory" unless staging_root.start_with?("/") && File.directory?(staging_root)

    stage = File.realpath(staging_root)
    return [File.join(stage, "relay"), File.join(stage, "NativeMessagingHosts"), File.join(stage, "library")]
  end
  library = production_library(app, bundle)
  support = File.realpath(File.join(Dir.home, "Library", "Application Support"))
  chrome = File.realpath(File.join(support, "Google", "Chrome"))
  [File.join(support, "Open Scribe Meet Relay"), File.join(chrome, "NativeMessagingHosts"), library]
end

def chrome_manifest_contents(relay)
  {"name" => HOST_NAME, "description" => "Open Scribe Meet relay", "path" => relay, "type" => "stdio", "allowed_origins" => [EXTENSION_ORIGIN]}
end

def pair(requested_app, staging_root = nil)
  app, bundle, app_digest = app_identity(requested_app)
  relay_directory, manifest_directory, library = pairing_locations(app, bundle, staging_root)
  dirs = []
  files = []
  private_directory(library, dirs) if staging_root
  if staging_root || !File.exist?(manifest_directory)
    private_directory(manifest_directory, dirs)
  else
    info = File.lstat(manifest_directory)
    raise "Chrome NativeMessagingHosts is not a user-owned directory" unless info.directory? && info.uid == Process.euid
  end
  private_directory(relay_directory, dirs)
  meet_directory = private_directory(File.join(library, "meet"), dirs)
  ensure_socket_path(meet_directory)
  relay = File.join(relay_directory, "open-scribe-meet-relay")
  configuration = File.join(relay_directory, "configuration.json")
  pairing = File.join(meet_directory, "pairing.json")
  manifest = File.join(manifest_directory, "#{HOST_NAME}.json")
  [relay, configuration, pairing, manifest].each do |path|
    raise "Already exists. Review previous pairing before changing #{path}" if File.exist?(path) || File.symlink?(path)
  end

  Dir.mktmpdir(".setup-", relay_directory) do |temporary_directory|
    compiled = File.join(temporary_directory, "compiled-relay")
    source_dir = File.expand_path("../apps/meet-host", __dir__)
    sources = Dir.glob(File.join(source_dir, "*.swift")).sort
    run("/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "6", "-parse-as-library",
      "-module-cache-path", File.join(temporary_directory, "cache"), *sources, "-o", compiled)
    run("/usr/bin/codesign", "--force", "--sign", "-", "--identifier", HOST_NAME, compiled)
    relay_digest = cdhash(compiled)
    relay_configuration = {appPath: app, appBundleID: bundle, appCDHash: app_digest, libraryRoot: library}
    receipt = {appPath: app, relayPath: relay, relayCDHash: relay_digest}
    chrome_manifest = chrome_manifest_contents(relay)
    install_file(relay, File.binread(compiled), 0o700, files)
    install_file(configuration, JSON.generate(relay_configuration), 0o600, files)
    install_file(pairing, JSON.generate(receipt), 0o600, files)
    # Chrome can discover the relay only after the configuration and receipt are ready.
    install_file(manifest, JSON.pretty_generate(chrome_manifest) + "\n", 0o600, files)
  end
  puts "App: #{app} (#{app_digest})"
  puts "Pairing: #{pairing}"
  puts "Chrome manifest: #{manifest}"
rescue StandardError
  (files || []).reverse_each do |path, device, inode|
    begin
      actual = File.lstat(path)
      File.unlink(path) if actual.dev == device && actual.ino == inode
    rescue Errno::ENOENT
      next
    end
  end
  (dirs || []).reverse_each do |path|
    Dir.rmdir(path)
  rescue Errno::ENOENT, Errno::ENOTEMPTY
    next
  end
  raise
end

begin
  File.umask(0o077)
  if ARGV.length == 2 && %w[--install --remove].include?(ARGV.first)
    ARGV.first == "--install" ? pair(ARGV[1]) : remove_meet_pairing(ARGV[1])
  elsif ARGV.length == 3 && %w[--stage --remove-stage].include?(ARGV.first)
    ARGV.first == "--stage" ? pair(ARGV[2], ARGV[1]) : remove_meet_pairing(ARGV[2], ARGV[1])
  else
    warn "Usage: ruby #{File.basename($PROGRAM_NAME)} --install|--remove /absolute/OpenScribe.app"
    warn "       ruby #{File.basename($PROGRAM_NAME)} --stage|--remove-stage /absolute/disposable-stage /absolute/OpenScribe.app"
    exit 64
  end
rescue StandardError => error
  warn "Meet setup stopped: #{error.message}"
  exit 1
end
