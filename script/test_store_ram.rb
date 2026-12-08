#!/usr/bin/env ruby
# Test fixtures use a disposable APFS disk. Build caches and test receipts
# keep their ordinary paths.
require "json"
require "open3"
require "pathname"
require "securerandom"
require "tmpdir"

HDIUTIL = "/usr/bin/hdiutil".freeze
DISKUTIL = "/usr/sbin/diskutil".freeze

def status_code(status)
  status.signaled? ? 128 + status.termsig : status.exitstatus
end

def custom_cargo_runner?
  return true if ENV.keys.any? { |key| key.match?(/\ACARGO_TARGET_.+_RUNNER\z/) }

  cargo_home = Pathname.new(ENV.fetch("CARGO_HOME") { File.join(Dir.home, ".cargo") })
  directories = [cargo_home] + Pathname.pwd.ascend.map { |path| path.join(".cargo") }
  directories.uniq.any? do |directory|
    %w[config config.toml].any? do |name|
      # Stable Cargo cannot report its merged config. Preserve custom
      # settings and configs that may load others or escape a key.
      File.binread(directory.join(name)).match?(/runner|include|\\[uU]/)
    rescue Errno::ENOENT
      false
    rescue SystemCallError
      true
    end
  end
end

def cargo_runner_config
  return if custom_cargo_runner?

  version, result = Open3.capture2("rustc", "-vV")
  host = version[/^host: ([a-z0-9-]+-apple-darwin)$/, 1]
  return unless result.success? && host

  "target.#{host}.runner = #{JSON.generate([File.realpath(__FILE__), "--cargo-runner"])}"
end

def store_test_binary
  executables = []
  command = %w[cargo test --locked -p open-scribe-store --lib --no-run --message-format=json-render-diagnostics]
  Open3.popen2(*command) do |input, output, child|
    input.close
    output.each_line do |line|
      begin
        message = JSON.parse(line)
      rescue JSON::ParserError
        $stderr.write(line)
        next
      end
      case message["reason"]
      when "compiler-message"
        $stderr.write(message.fetch("message").fetch("rendered") || "")
      when "compiler-artifact"
        if message.dig("target", "name") == "open_scribe_store" &&
           message.dig("profile", "test") && message["executable"]
          executables << message.fetch("executable")
        end
      end
    end
    result = status_code(child.value)
    exit result unless result.zero?
  end
  path = executables.uniq.first
  unless executables.uniq.size == 1 && path.start_with?("/") && File.file?(path) && File.executable?(path)
    raise "Cargo did not report exactly one executable store test suite"
  end
  path
end

def plist(*command)
  output, execution = Open3.capture2(*command)
  raise "#{File.basename(command.first)} did not produce disk metadata" unless execution.success?

  json, conversion = Open3.capture2("/usr/bin/plutil", "-convert", "json", "-o", "-", "-",
    stdin_data: output)
  raise "Could not read disk metadata" unless conversion.success?

  JSON.parse(json)
end

def owned_attachment?(device, image)
  plist(HDIUTIL, "info", "-plist").fetch("images").any? do |entry|
    entry["image-path"] == image && entry["owner-uid"] == Process.euid &&
      entry.fetch("system-entities").any? { |entity| entity["dev-entry"] == device }
  end
end

def detach(device, image)
  return false unless owned_attachment?(device, image)

  system(HDIUTIL, "detach", device)
rescue StandardError
  false
end

def with_ram_disk(size_mib)
  label = "OpenScribeStoreTests-#{SecureRandom.hex(6)}"
  mount = "/Volumes/#{label}"
  raise "RAM disk mount point already exists" if File.exist?(mount) || File.symlink?(mount)

  image = "ram://#{size_mib * 2048}"
  device = nil
  result = nil
  begin
    entities = plist(HDIUTIL, "attach", "-nomount", "-plist", image).fetch("system-entities")
    node = entities.first&.fetch("dev-entry")
    unless entities.size == 1 && node&.match?(%r{\A/dev/disk[0-9]+\z}) && File.blockdev?(node)
      raise "RAM attachment did not return one whole disk. No device was formatted."
    end
    device = node
    info = plist(DISKUTIL, "info", "-plist", device)
    unless info["DeviceNode"] == device && info["VirtualOrPhysical"] == "Virtual" &&
           info["WholeDisk"] == true && info["WritableMedia"] == true &&
           info["TotalSize"] == size_mib * 1024 * 1024 && owned_attachment?(device, image)
      raise "The attached device did not match the requested RAM disk. No device was formatted."
    end
    raise "Could not format the RAM disk" unless system(DISKUTIL, "eraseVolume", "APFS", label, device)

    volume = plist(DISKUTIL, "info", "-plist", mount)
    stores = volume.fetch("APFSPhysicalStores").map { |store| store["APFSPhysicalStore"] }
    unless volume["MountPoint"] == mount && volume["VolumeName"] == label &&
           volume["FilesystemType"] == "apfs" && stores == [File.basename(device)] &&
           File.realpath(mount) == mount
      raise "The APFS mount did not match the newly attached RAM disk"
    end

    result = Dir.mktmpdir("store-tests.", mount) { |test_root| yield test_root }
  ensure
    if device && !detach(device, image)
      warn "Could not detach the verified RAM attachment at #{device}. Inspect it before cleanup."
      result = 1 if result == 0
    end
  end
  result
end

def ram_size
  size = Integer(ENV.fetch("OPEN_SCRIBE_STORE_RAM_MIB", "2048"), 10)
  raise "The RAM disk needs at least 128 MiB" if size < 128

  size
end

def run_tests_in_ram(executable, arguments)
  with_ram_disk(ram_size) do |test_root|
    puts "STORE_RAM_TEST_ROOT #{test_root}"
    system({"TMPDIR" => test_root}, executable, *arguments)
    $? ? status_code($?) : 127
  end
end

if ARGV == ["--help"] || ARGV == ["-h"]
  puts "Usage: ruby script/test_store_ram.rb [-- LIBTEST_ARGUMENTS ...]"
  puts "       ruby script/test_store_ram.rb --smoke"
  puts "       ruby script/test_store_ram.rb --xctest XCODEBUILD_ARGUMENTS ..."
  puts "OPEN_SCRIBE_STORE_RAM_MIB sets the test disk size (default 2048 MiB)."
  exit 0
end

begin
  raise "This runner needs macOS" unless RUBY_PLATFORM.include?("darwin")

  if ARGV == ["--cargo-config"]
    config = cargo_runner_config
    puts config if config
    exit 0
  end

  cargo_dispatch = ARGV.first == "--cargo-runner"
  if cargo_dispatch
    ARGV.shift
    executable = ARGV.shift
    raise "Cargo runner did not send a test executable" unless executable

    # Cargo runs unit and integration tests from their package directory.
    store = File.expand_path("../crates/open-scribe-store", __dir__)
    exec(executable, *ARGV) unless File.realpath(Dir.pwd) == File.realpath(store)
  end

  Signal.trap("INT") { exit 130 }
  Signal.trap("TERM") { exit 143 }
  exit run_tests_in_ram(executable, ARGV) if cargo_dispatch

  if ARGV.first == "--xctest"
    ARGV.shift
    exit with_ram_disk(ram_size) { |root|
      puts "XCTEST_RAM_FIXTURES #{root}"
      system("/bin/bash", File.join(__dir__, "native_test_environment.sh"), root, *ARGV)
      status_code($?)
    }
  end

  smoke = ARGV == ["--smoke"]
  ARGV.shift if ARGV.first == "--"
  Dir.chdir(File.expand_path("..", __dir__))
  exit run_tests_in_ram(store_test_binary, ARGV) unless smoke

  exit with_ram_disk(128) { |test_root|
    probe = File.join(test_root, "round-trip")
    File.write(probe, "open-scribe-ram")
    raise "RAM disk readback did not match" unless File.read(probe) == "open-scribe-ram"

    puts "STORE_RAM_SMOKE_GREEN"
    0
  }
rescue StandardError => error
  warn "STORE_RAM_TEST_RED: #{error.message}"
  exit 1
end
