# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "tmpdir"
require_relative "retain_candidates"

class RetainCandidatesTest < Minitest::Test
  def setup
    @temporary = Dir.mktmpdir("open-scribe-candidate-retention.")
    @repo = File.realpath(@temporary)
    @candidates = File.join(@repo, "apps/macos/.build/candidates")
    @release = File.join(@repo, "var/release-receipts")
    FileUtils.mkdir_p([@candidates, @release])
  end

  def teardown
    FileUtils.remove_entry_secure(@temporary)
  end

  def candidate(number, name: nil, repository: @repo, build: "xcode.noindex")
    source = "%040x" % number
    root = File.join(@candidates, name || source)
    FileUtils.mkdir_p(root)
    path = File.join(root, "candidate.json")
    executable = File.join(root, build, "Build/Products/Debug/OpenScribeApp.app/Contents/MacOS/OpenScribeApp")
    File.write(path, JSON.generate(schema: 1, sha: source, repository: repository,
                                  artifacts: {executable: {path: executable}}))
    checks = File.join(root, "checks.json")
    File.write(checks, JSON.generate(schema: 1, candidate_sha256: Digest::SHA256.file(path).hexdigest,
                                     result: "CONTRIBUTOR_CHECKS_GREEN"))
    clock = Time.at(100 + number)
    File.utime(clock, clock, checks)
    path
  end

  def prune(current, running: [])
    RetainCandidates.prune(@repo, current, out: StringIO.new, running: running)
  end

  def test_repeated_qualification_keeps_three_candidates_and_an_open_release_candidate
    pinned = candidate(1, name: "m1-closeout")
    File.write(File.join(@release, "first.json"), JSON.generate(status: "open", candidate_record: pinned))
    (2..8).each do |number|
      current = candidate(number)
      prune(current)
      assert_operator Dir.children(@candidates).size, :<=, 4
      assert File.exist?(current)
    end

    assert_equal ["%040x" % 6, "%040x" % 7, "%040x" % 8, "m1-closeout"], Dir.children(@candidates).sort
    File.write(File.join(@release, "first.json"), JSON.generate(status: "released", candidate_record: pinned))
    prune(candidate(9))
    refute File.exist?(pinned)
    assert_equal 3, Dir.children(@candidates).size
  end

  def test_preserves_held_running_and_unrecognized_candidates
    held = candidate(1)
    running = candidate(2)
    orphan = File.join(@candidates, "unrecognized")
    FileUtils.mkdir_p(orphan)
    foreign = candidate(3, repository: "/another/checkout")
    alias_path = File.join(@candidates, "elsewhere")
    File.symlink(File.dirname(foreign), alias_path)
    [4, 5].each { |number| candidate(number) }
    current = candidate(6)
    path = File.join(File.dirname(held), RetainCandidates::LOCK)

    File.open(path, "w") do |lock|
      assert lock.flock(File::LOCK_SH | File::LOCK_NB)
      prune(current, running: [File.dirname(running) + "/xcode/example"])
      [held, running, foreign, orphan, alias_path].each { |item| assert File.exist?(item) }
    end

    prune(current)
    refute File.exist?(held)
    refute File.exist?(running)
    [foreign, orphan, alias_path].each { |item| assert File.exist?(item) }
  end

  def test_older_candidates_with_the_indexed_build_path_are_still_retired
    old = candidate(1, build: "xcode")
    [2, 3].each { |number| candidate(number) }

    prune(candidate(4))
    refute File.exist?(old)
  end

  def test_malformed_release_record_holds_before_any_deletion
    old = candidate(1)
    [2, 3].each { |number| candidate(number) }
    current = candidate(4)
    File.write(File.join(@release, "invalid.json"), "{")

    assert_raises(JSON::ParserError) { prune(current) }
    assert File.exist?(old)
  end

  def test_pruning_never_follows_symlinks_inside_a_candidate
    old = candidate(1)
    target = File.join(@repo, "preserved")
    File.write(target, "keep")
    File.symlink(target, File.join(File.dirname(old), "linked"))
    [2, 3].each { |number| candidate(number) }

    prune(candidate(4))
    refute File.exist?(old)
    assert_equal "keep", File.read(target)
  end

  def test_failed_builds_and_duplicate_names_do_not_take_commit_slots
    oldest = candidate(2)
    second = candidate(3)
    duplicate = candidate(3, name: "retry-of-third-commit")
    current = candidate(4)
    failed_check = candidate(5)
    File.unlink(File.join(File.dirname(failed_check), "checks.json"))
    partial = File.join(@candidates, "%040x-r2" % 6)
    FileUtils.mkdir_p(partial)
    File.write(File.join(partial, "source-checks.log"), "stopped during source checks\n")
    backup = File.join(@candidates, "%040x-backup" % 7)
    mixed = File.join(@candidates, "%040x-r2" % 8)
    [backup, mixed].each do |root|
      FileUtils.mkdir_p(root)
      File.write(File.join(root, "source-checks.log"), "copied log\n")
      File.write(File.join(root, "review-notes.txt"), "keep\n")
    end
    owned = File.join(@candidates, "new-and-interrupted")
    FileUtils.mkdir_p(File.join(owned, "rust"))
    File.write(File.join(owned, RetainCandidates::BUILD_OWNER), "%040x\n" % 9)

    prune(current)
    assert File.exist?(oldest)
    assert File.exist?(current)
    assert_equal 1, [second, duplicate].count { |path| File.exist?(path) }
    refute File.exist?(failed_check)
    refute File.exist?(partial)
    refute File.exist?(owned)
    [backup, mixed].each { |root| assert File.file?(File.join(root, "review-notes.txt")) }
    assert_equal 5, Dir.children(@candidates).size
  end

  def test_new_partial_output_cannot_be_pruned_while_its_producer_holds_the_lock
    fresh = File.join(@candidates, "building")
    FileUtils.mkdir_p(fresh)
    current = candidate(5)
    File.open(File.join(fresh, RetainCandidates::LOCK), "w") do |producer|
      assert producer.flock(File::LOCK_SH | File::LOCK_NB)
      File.write(File.join(fresh, RetainCandidates::BUILD_OWNER), "%040x\n" % 1)
      prune(current)
      assert File.directory?(fresh)
    end

    prune(current)
    refute File.exist?(fresh)
  end
end
