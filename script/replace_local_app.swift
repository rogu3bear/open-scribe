import Darwin
import Foundation

// Both paths are on the destination volume. An existing installation remains
// a complete bundle at one of the two names throughout replacement and rollback.
let arguments = CommandLine.arguments
guard arguments.count == 4, ["swap", "place"].contains(arguments[1]) else { exit(64) }
let flags = arguments[1] == "swap" ? RENAME_SWAP : RENAME_EXCL
guard renamex_np(arguments[2], arguments[3], UInt32(flags)) == 0 else {
  perror("Could not replace the local Open Scribe bundle")
  exit(1)
}
