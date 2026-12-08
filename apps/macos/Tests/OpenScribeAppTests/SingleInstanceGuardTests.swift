import Foundation
import XCTest

@testable import OpenScribeApp

final class SingleInstanceGuardTests: XCTestCase {
  func testOnlyOneGuardOwnsTheLockUntilItReleases() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let lockFile = root.appendingPathComponent("open-scribe-instance.lock")

    let first = try SingleInstanceGuard(lockFileURL: lockFile)
    XCTAssertThrowsError(try SingleInstanceGuard(lockFileURL: lockFile)) { error in
      let occupied = error as? SingleInstanceGuardError
      XCTAssertEqual(occupied, .alreadyRunning)
      XCTAssertEqual(occupied?.shouldActivateExistingInstance, true)
    }
    XCTAssertThrowsError(try SingleInstanceGuard(lockFileURL: root)) { error in
      XCTAssertEqual((error as? SingleInstanceGuardError)?.shouldActivateExistingInstance, false)
    }

    first.release()
    XCTAssertNoThrow(try SingleInstanceGuard(lockFileURL: lockFile))
  }
}
