import Darwin
import Foundation

enum RelayEndpoint {
  static func privateDirectory(_ url: URL) throws -> stat {
    var info = stat()
    guard lstat(url.path, &info) == 0,
      info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700
    else { throw RelayError.configuration }
    return info
  }

  static func privateFile(_ url: URL) throws -> Data {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw RelayError.configuration }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = stat()
    guard fstat(descriptor, &info) == 0,
      info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
      (1...16_384).contains(info.st_size), let data = try handle.read(upToCount: 16_385),
      data.count == info.st_size
    else { throw RelayError.configuration }
    return data
  }

  static func socketAddress(directory: URL) throws -> sockaddr_un {
    let info = try privateDirectory(directory)
    var path = directory.appendingPathComponent("s").path
    var address = sockaddr_un()
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    if path.utf8.count >= capacity {
      let alias = "/.vol/\(UInt32(bitPattern: info.st_dev))/\(info.st_ino)"
      var aliasInfo = stat()
      guard stat(alias, &aliasInfo) == 0, aliasInfo.st_mode & S_IFMT == S_IFDIR,
        aliasInfo.st_dev == info.st_dev, aliasInfo.st_ino == info.st_ino
      else { throw RelayError.socketPath }
      path = alias + "/s"
    }
    let pathBytes = Array(path.utf8) + [0]
    guard pathBytes.count <= capacity else { throw RelayError.socketPath }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(2 + pathBytes.count)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }
    return address
  }

  /// A missing/refused endpoint may denote cold startup. Other failures are final.
  static func connect(directory: URL) throws -> Int32? {
    var address = try socketAddress(directory: directory)
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw RelayError.io }
    guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1 else {
      close(descriptor)
      throw RelayError.io
    }
    let size = socklen_t(address.sun_len)
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, size) }
    }
    if result == 0 { return descriptor }
    let failure = errno
    close(descriptor)
    guard failure == ENOENT || failure == ECONNREFUSED else { throw RelayError.io }
    return nil
  }
}
