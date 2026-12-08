#!/usr/bin/env ruby
# Only the task-created mounted disk image may be filled, never the host volume.
require 'open3'

BLOCK_BYTES = 4096
TAIL_BYTES = 1024 * 1024
MAX_TAIL_BYTES = 2 * TAIL_BYTES
IMAGE_BYTES = 96 * 1024 * 1024
F_PREALLOCATE = 42
F_ALLOCATEALL = 4
F_PEOFPOSMODE = 3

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
  # F_PREALLOCATE puts blocks on disk without writes from this process.
  request = [F_ALLOCATEALL, F_PEOFPOSMODE, 0, length, 0].pack('Iiqqq')
  file.fcntl(F_PREALLOCATE, request)
  reserved = request.unpack('Iiqqq').last
  raise 'incomplete APFS fixture reservation' unless reserved == length
end

def reserve_blocks(file, available)
  # APFS reserves metadata out of the reported free total. Retain a tail
  # for ftruncate and step down when an all-or-nothing request cannot fit.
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

  file.truncate(reserved)
  file.seek(0, IO::SEEK_END)
  reserved
end

def write_to_enospc(file)
  written = 0
  block = Random.new(1).bytes(BLOCK_BYTES)
  while written < MAX_TAIL_BYTES
    written += file.syswrite(block)
  end
  raise 'volume did not exhaust within the 2 MiB tail cap'
rescue Errno::ENOSPC
  written
end

begin
  volume, proof_root = ARGV
  raise 'usage: m1_fill_volume.rb VOLUME PROOF_ROOT' unless ARGV.length == 2
  raise 'volume is not isolated from the host' if File.stat(volume).dev == File.stat(proof_root).dev

  root = File.realpath(proof_root)
  raise 'unexpected volume path' if File.symlink?(volume) || File.realpath(volume) != File.join(root, 'volume')

  image = File.lstat(File.join(root, 'pressure.sparseimage'))
  raise 'expected the fixture-owned sparse image' unless image.file? && image.nlink == 1

  available = available_bytes(volume)
  filler = File.join(volume, 'owned-pressure-fill')
  File.open(filler, File::WRONLY | File::CREAT | File::EXCL, 0600) do |file|
    reserved = reserve_blocks(file, available)
    written = write_to_enospc(file)
    puts "ENOSPC_OBSERVED bytes_written=#{written} smallest_refused_bytes=#{BLOCK_BYTES} preallocated_bytes=#{reserved}"
  end
rescue StandardError => error
  warn "M1_VOLUME_RED: #{error.message}"
  exit 1
end
