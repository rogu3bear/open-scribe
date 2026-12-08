import Foundation

/// Mono 16-bit 48 kHz PCM with an open-ended CAF data chunk and deterministic samples.
func recoverableCaf(frames: Int) -> Data {
  var data = Data([0x63, 0x61, 0x66, 0x66, 0x00, 0x01, 0x00, 0x00])
  func append(_ value: some FixedWidthInteger) {
    withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
  }
  data.append(contentsOf: "desc".utf8)
  append(Int64(32).bigEndian)
  append(Double(48_000).bitPattern.bigEndian)
  data.append(contentsOf: "lpcm".utf8)
  for value in [UInt32(2), 2, 1, 1, 16] { append(value.bigEndian) }
  data.append(contentsOf: "data".utf8)
  append(Int64(-1).bigEndian)
  append(UInt32(0).bigEndian)
  for frame in 0..<frames {
    append(Int16(((frame % 997) - 498) * 31).littleEndian)
  }
  return data
}
