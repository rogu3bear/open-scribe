import Darwin
import Foundation
import Security

/// Local IPC for the optional, explicitly paired Chrome relay. A wake
/// notification may open the listener. Only the paired live executable may
/// send recording commands. There is no IP listener.
final class MeetTabListener {
  private struct Pairing: Decodable {
    let appPath: String
    let relayPath: String
    let relayCDHash: String
  }
  private let directory: URL
  private let bundlePath: String
  private var listener: DispatchSourceRead?
  private let accepted: @Sendable (MeetTabConnection) -> Void

  init(root: URL, accepted: @escaping @Sendable (MeetTabConnection) -> Void) {
    directory = root.appendingPathComponent("meet", isDirectory: true)
    bundlePath = Bundle.main.bundleURL.resolvingSymlinksInPath().path
    self.accepted = accepted
  }

  deinit { listener?.cancel() }

  func openIfPaired() {
    guard listener == nil, pairing() != nil else { return }
    let path = directory.appendingPathComponent("s").path
    var parent = stat()
    guard lstat(directory.path, &parent) == 0 else { return }
    let alias = "/.vol/\(UInt32(bitPattern: parent.st_dev))/\(parent.st_ino)"
    let addressPath: String
    if path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) {
      addressPath = path
    } else {
      var short = stat()
      guard stat(alias, &short) == 0, short.st_dev == parent.st_dev,
        short.st_ino == parent.st_ino else { return }
      addressPath = alias + "/s"
    }
    var address = sockaddr_un()
    let bytes = addressPath.utf8CString
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
    // The normal library's instance lock ensures there is exactly one app
    // listener. Remove only a socket owned by this user in the paired folder.
    var old = stat()
    if lstat(path, &old) == 0 {
      guard old.st_mode & S_IFMT == S_IFSOCK, old.st_uid == getuid(), unlink(path) == 0 else { return }
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 2) == 0,
      fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { Darwin.close(fd); return }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    source.setEventHandler { [weak self] in
      let client = accept(fd, nil, nil)
      guard client >= 0 else { return }
      guard let self, let current = self.pairing(), self.trusted(client, current) else {
        Darwin.close(client)
        return
      }
      _ = fcntl(client, F_SETFL, 0)
      _ = fcntl(client, F_SETFD, FD_CLOEXEC)
      self.accepted(MeetTabConnection(fd: client))
    }
    source.setCancelHandler { Darwin.close(fd) }
    listener = source
    source.resume()
  }

  private func pairing() -> Pairing? {
    var folder = stat()
    guard lstat(directory.path, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR,
      folder.st_uid == getuid(), folder.st_mode & 0o077 == 0 else { return nil }
    let fd = Darwin.open(directory.appendingPathComponent("pairing.json").path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
      info.st_mode & 0o077 == 0, (1...8192).contains(info.st_size),
      let data = try? file.read(upToCount: 8193), data.count == info.st_size,
      let value = try? JSONDecoder().decode(Pairing.self, from: data), value.appPath == bundlePath,
      value.relayPath.hasPrefix("/"), value.relayCDHash.utf8.count == 40,
      value.relayCDHash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return nil }
    return value
  }

  private func trusted(_ fd: Int32, _ pairing: Pairing) -> Bool {
    var uid: uid_t = 0
    var gid: gid_t = 0
    var token = audit_token_t()
    var size = socklen_t(MemoryLayout.size(ofValue: token))
    guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
      getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
      size == MemoryLayout.size(ofValue: token) else { return false }
    let audit = withUnsafeBytes(of: token) { Data($0) }
    var guest: SecCode?
    var diskCode: SecStaticCode?
    var requirement: SecRequirement?
    var path: CFURL?
    let attrs = [kSecGuestAttributeAudit as String: audit] as CFDictionary
    return SecCodeCopyGuestWithAttributes(nil, attrs, [], &guest) == errSecSuccess
      && guest.map { code in
        SecRequirementCreateWithString("cdhash H\"\(pairing.relayCDHash)\"" as CFString, [], &requirement) == errSecSuccess
          && SecCodeCheckValidity(code, [], requirement) == errSecSuccess
          && SecCodeCopyStaticCode(code, [], &diskCode) == errSecSuccess
          && diskCode.map { SecCodeCopyPath($0, [], &path) == errSecSuccess } == true
          && (path as URL?)?.resolvingSymlinksInPath().path == pairing.relayPath
      } == true
  }
}
