#!/usr/bin/env ruby
# Only the task-created mounted disk image may be filled, never the host volume.
require 'json'
require 'open3'

BLOCK_BYTES = 4096
TAIL_BYTES = 1024 * 1024
MAX_TAIL_BYTES = 2 * TAIL_BYTES
IMAGE_BYTES = 96 * 1024 * 1024
F_PREALLOCATE = 42
F_ALLOCATEALL = 4
F_ALLOCATEPERSIST = 8
F_PEOFPOSMODE = 3

def same_absolute_path?(path, expected)
  path.is_a?(String) && path.start_with?('/') && File.identical?(path, expected)
end

def fixture_attachment?(images, image_path, mount_path)
  images.any? do |entry|
    entry['owner-uid'] == Process.euid &&
      same_absolute_path?(entry['image-path'], image_path) &&
      entry.fetch('system-entities').any? do |entity|
        same_absolute_path?(entity['mount-point'], mount_path)
      end
  end
end

def owned_volume(volume, proof_root)
  raise 'volume is not isolated from the host' if File.stat(volume).dev == File.stat(proof_root).dev

  root = File.realpath(proof_root)
  mount_path = File.join(root, 'volume')
  raise 'unexpected volume path' if File.symlink?(volume) || File.realpath(volume) != mount_path

  image_path = File.join(root, 'pressure.sparseimage')
  image = File.lstat(image_path)
  raise 'expected the fixture-owned sparse image' unless image.file? && image.nlink == 1 && image.uid == Process.euid

  attached, inquiry = Open3.capture2('/usr/bin/hdiutil', 'info', '-plist')
  info, decoded = Open3.capture2('/usr/bin/plutil', '-convert', 'json', '-o', '-', '-', stdin_data: attached)
  unless inquiry.success? && decoded.success? &&
         fixture_attachment?(JSON.parse(info).fetch('images'), image_path, mount_path)
    raise 'mounted volume does not belong to the fixture sparse image'
  end

  mount_path
end

def available_bytes(volume)
  output, status = Open3.capture2('/bin/df', '-kP', volume)
  raise 'could not read fixture volume capacity' unless status.success?

  fields = output.lines.last.split
  capacity = Integer(fields.fetch(1)) * 1024
  raise 'volume exceeds the 96 MiB fixture limit' unless capacity <= IMAGE_BYTES

  Integer(fields.fetch(3)) * 1024
end

def reserve_once(file, length)
  # Darwin fstore_t: unsigned flags, signed mode, and three off_t fields.
  # Keep blocks allocated after close without extending logical EOF.
  request = [F_ALLOCATEALL | F_ALLOCATEPERSIST, F_PEOFPOSMODE, 0, length, 0].pack('Iiqqq')
  file.fcntl(F_PREALLOCATE, request)
  reserved = request.unpack('Iiqqq').last
  raise 'incomplete APFS fixture reservation' unless reserved == length
rescue Errno::EINVAL, Errno::ENOSYS, Errno::ENOTSUP
  raise 'persistent F_PREALLOCATE is unavailable on this APFS fixture'
end

def reserve_blocks(file, available)
  # APFS holds metadata outside the reported free total. Leave room for
  # the separate tail file and step down when a request cannot fit.
  remaining = [(available - TAIL_BYTES) / BLOCK_BYTES * BLOCK_BYTES, 0].max
  length = remaining
  reserved = 0
  while length >= BLOCK_BYTES
    begin
      reserve_once(file, length)
    rescue Errno::ENOSPC
      length = length / 2 / BLOCK_BYTES * BLOCK_BYTES
      next
    end
    reserved += length
    remaining -= length
    length = [length, remaining].min
  end

  file.fsync
  reserved
end

def write_to_enospc(file, block)
  written = 0
  while written < MAX_TAIL_BYTES
    written += file.syswrite(block)
  end
  raise 'volume did not exhaust within the 2 MiB tail cap'
rescue Errno::ENOSPC
  written
end

def same_file?(observed, prior)
  observed.dev == prior.dev && observed.ino == prior.ino
end

def check_refusal_after_close(tail_path, prior, block)
  File.open(tail_path, File::WRONLY | File::APPEND | File::NOFOLLOW) do |file|
    raise 'pressure tail changed before verification' unless same_file?(file.stat, prior)

    begin
      file.syswrite(block)
    rescue Errno::ENOSPC
      return
    end
  end
  raise 'APFS accepted another 4 KiB write after closing the filler files'
end

def fill_owned_directory(directory, available)
  created = {}
  complete = false
  Dir.mkdir(directory, 0700)
  begin
    reservation = File.join(directory, 'reserve')
    tail_path = File.join(directory, 'tail')
    flags = File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW
    block = Random.new(1).bytes(BLOCK_BYTES)
    reserved = written = 0
    File.open(tail_path, flags, 0600) do |tail|
      created[tail_path] = tail.stat
      File.open(reservation, flags, 0600) do |file|
        created[reservation] = file.stat
        reserved = reserve_blocks(file, available)
      end
      readback = File.lstat(reservation)
      unless same_file?(readback, created.fetch(reservation)) && reserved.positive? &&
             readback.size.zero? && readback.blocks * 512 >= reserved
        raise 'APFS did not retain the private reservation after close'
      end
      written = write_to_enospc(tail, block)
      tail.fsync
    end
    check_refusal_after_close(tail_path, created.fetch(tail_path), block)
    puts "ENOSPC_OBSERVED bytes_written=#{written} smallest_refused_bytes=#{BLOCK_BYTES} preallocated_bytes=#{reserved} persistent_after_close=true"
    complete = true
  ensure
    unless complete
      created.each do |path, prior|
        observed = File.lstat(path)
        File.unlink(path) if same_file?(observed, prior)
      rescue Errno::ENOENT
        next
      end
      Dir.rmdir(directory) if Dir.empty?(directory)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    volume, proof_root = ARGV
    raise 'usage: m1_fill_volume.rb VOLUME PROOF_ROOT' unless ARGV.length == 2

    volume = owned_volume(volume, proof_root)
    fill_owned_directory(File.join(volume, 'owned-pressure-fill'), available_bytes(volume))
  rescue StandardError => error
    warn "M1_VOLUME_RED: #{error.message}"
    exit 1
  end
end
