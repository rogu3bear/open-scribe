# frozen_string_literal: true

require "digest"
require "fileutils"
require "find"
require "json"
require "open3"
require "set"

module RetainCandidates
  LIMIT = 3
  COMMIT = /\A[0-9a-f]{40}\z/
  COMMIT_DIRECTORY = /\A([0-9a-f]{40})(?:-r[0-9]+)?\z/
  LOCK = ".open-scribe-candidate.lock"
  BUILD_OWNER = ".open-scribe-candidate-source"
  BUILD_LOGS = %w[source-checks.log build.log].freeze
  PARTIAL_ENTRIES = [BUILD_OWNER, *BUILD_LOGS, "bindings", "rust", "xcode", "xcode.noindex"].freeze
  CLOSED = %w[closed completed released withdrawn].freeze
  Candidate = Struct.new(:root, :source, :digest, :checked_at)

  def self.read_candidate(root, repository)
    record = File.join(root, "candidate.json")
    unless File.exist?(record) || File.symlink?(record)
      source = partial_source(root)
      return Candidate.new(root, source, nil, nil) if source
      return
    end
    return unless File.file?(record) && !File.symlink?(record)

    bytes = File.read(record)
    document = JSON.parse(bytes)
    return unless document.fetch("schema", nil) == 1 && document["repository"] == repository
    return unless COMMIT.match?(document["sha"].to_s)
    executable = document.dig("artifacts", "executable", "path")
    return unless %w[xcode.noindex xcode].any? do |build|
      executable == File.join(root, build, "Build/Products/Debug/OpenScribeApp.app/Contents/MacOS/OpenScribeApp")
    end

    digest = Digest::SHA256.hexdigest(bytes)
    Candidate.new(root, document["sha"], digest, checked_at(root, digest))
  rescue JSON::ParserError, TypeError, NoMethodError, Errno::ENOENT
    nil
  end

  def self.partial_source(root)
    entries = Dir.children(root) - [LOCK]
    owner = File.join(root, BUILD_OWNER)
    if File.file?(owner) && !File.symlink?(owner) && (entries - PARTIAL_ENTRIES).empty?
      source = File.read(owner).strip
      return source if COMMIT.match?(source)
    end

    # Older interrupted checks left only a single log at a commit-named path.
    if entries.length == 1 && BUILD_LOGS.include?(entries.first)
      log = File.join(root, entries.first)
      return COMMIT_DIRECTORY.match(File.basename(root))&.[](1) if File.file?(log) && !File.symlink?(log)
    end
    nil
  end

  def self.checked_at(root, digest)
    checks = File.join(root, "checks.json")
    return unless File.file?(checks) && !File.symlink?(checks)
    qualification = JSON.parse(File.read(checks))
    return unless qualification["schema"] == 1 && qualification["candidate_sha256"] == digest &&
      qualification["result"] == "CONTRIBUTOR_CHECKS_GREEN"

    File.mtime(checks)
  rescue JSON::ParserError, TypeError, NoMethodError, Errno::ENOENT
    nil
  end

  def self.pin_values(value, pins)
    case value
    when Hash
      value.each do |key, item|
        if item.is_a?(String) && %w[source_sha candidate_sha candidate_sha256 candidate_record candidate_directory].include?(key)
          pins << item
          pins << File.realpath(item) if item.start_with?("/") && File.exist?(item)
        else
          pin_values(item, pins)
        end
      end
    when Array
      value.each { |item| pin_values(item, pins) }
    end
  end

  def self.release_pins(repository, extra)
    pins = Set.new
    default = File.join(repository, "var/release-receipts")
    ledger = File.join(repository, "docs/release/p0-ledger.v1.json")
    paths = [ledger]
    [default, extra].compact.uniq.each do |directory|
      next unless File.directory?(directory)
      raise "release receipt directory is redirected: #{directory}" unless File.realpath(directory) == directory

      paths.concat(Dir.glob(File.join(directory, "**/*.json")))
    end
    paths.uniq.each do |path|
      next unless File.file?(path)
      raise "release record is redirected: #{path}" unless File.realpath(path) == path

      document = JSON.parse(File.read(path))
      raise "release record is not an object: #{path}" unless document.is_a?(Hash)
      next if CLOSED.include?((document["status"] || document["state"]).to_s.downcase)

      path.split(File::SEPARATOR).grep(COMMIT).each { |source| pins << source }
      pin_values(document, pins)
    end
    pins
  end

  def self.pinned?(candidate, pins)
    [candidate.source, candidate.digest, candidate.root, File.basename(candidate.root),
     File.join(candidate.root, "candidate.json")].any? { |value| pins.include?(value) }
  end

  def self.single_volume?(root)
    device = File.lstat(root).dev
    Find.find(root).all? { |path| File.lstat(path).dev == device }
  end

  def self.running_commands
    output, status = Open3.capture2("/bin/ps", "-axww", "-o", "comm=")
    raise "could not inspect running candidates" unless status.success?

    output.lines.map(&:strip)
  end

  def self.prune(repository, current_record, extra = nil, out: $stdout, running: nil)
    parent = File.join(repository, "apps/macos/.build/candidates")
    return unless File.dirname(File.dirname(current_record)) == parent
    raise "candidate directory is redirected: #{parent}" unless File.realpath(parent) == parent && File.stat(parent).uid == Process.uid

    current = read_candidate(File.dirname(current_record), repository)
    raise "current candidate is not qualified" unless current&.checked_at

    pins = release_pins(repository, extra)
    candidates = Dir.children(parent).map do |name|
      root = File.join(parent, name)
      next unless File.directory?(root) && !File.symlink?(root) && File.stat(root).uid == Process.uid

      read_candidate(root, repository)
    end.compact
    checked = candidates.select(&:checked_at)
      .sort_by { |candidate| [candidate.checked_at, candidate.root] }.reverse
    keep = [current, *checked].uniq(&:source).first(LIMIT).map(&:root).to_set
    eligible = candidates.reject { |candidate| keep.include?(candidate.root) || pinned?(candidate, pins) }

    eligible.each do |candidate|
      root = candidate.root

      lock_path = File.join(root, LOCK)
      next if File.symlink?(lock_path)

      File.open(lock_path, File::WRONLY | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
        next unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        next unless read_candidate(root, repository) == candidate && single_volume?(root)
        next if pinned?(candidate, release_pins(repository, extra))
        next if (running || running_commands).any? { |command| command.start_with?("#{root}/") }

        FileUtils.remove_entry_secure(root)
        out.puts "CANDIDATE_RETENTION_REMOVED #{File.basename(root)}"
      end
    rescue Errno::ENOENT, Errno::ELOOP
      # A concurrent retention pass removed the entry or replaced its lock.
      next
    end
    out.puts "CANDIDATE_RETENTION_GREEN"
  end
end

if $PROGRAM_NAME == __FILE__
  abort "usage: retain_candidates.rb REPOSITORY CURRENT_RECORD" unless ARGV.length == 2
  RetainCandidates.prune(*ARGV, ENV["OPEN_SCRIBE_RELEASE_RECEIPTS_DIR"])
end
