import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import SQLite3

struct Arrival {
  let source: URL
  let digest: String
  let bytes: Int64
}
enum ArchiveError: Error { case directory, database, unsafe, integrity, space, unavailable }
struct ArchiveConfig: Codable {
  let scope: String
  let device: String
  var name: String
  var destination: URL
  static let fm = FileManager.default
  static let support = fm.homeDirectoryForCurrentUser.appendingPathComponent(
    "Library/Application Support/MyNet Xfer")
  static let configFile = support.appendingPathComponent("album-destination.json")
  var root: URL { Self.support.appendingPathComponent("var/xfer").appendingPathComponent(scope) }
  var inbox: URL { root.appendingPathComponent("photos").appendingPathComponent(device) }
  var folder: URL { destination.appendingPathComponent(name) }
  static func read() throws -> Self {
    let c = try JSONDecoder().decode(Self.self, from: Data(contentsOf: configFile))
    guard c.scope.count == 64, c.scope.allSatisfy({ $0.isHexDigit }),
      c.device.range(of: "^[0-9a-zA-Z_-]{1,80}$", options: .regularExpression) != nil,
      c.destination.isFileURL, safe(c.name)
    else { throw ArchiveError.unsafe }
    return c
  }
  func save() throws { try JSONEncoder().encode(self).write(to: Self.configFile, options: .atomic) }
  static func safe(_ s: String) -> Bool {
    !s.isEmpty && !s.hasPrefix(".") && !s.contains("/") && !s.contains(":") && !s.contains("\0")
  }
  // Only committed resources of the configured, still trusted sender.
  func arrivals() throws -> [Arrival] {
    let path = root.appendingPathComponent("engine/xfer_state.sqlite3").path
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
      throw ArchiveError.database
    }
    sqlite3_busy_timeout(db, 1500)
    let query = """
      SELECT c.saved_rel_path,c.size FROM committed_files c
      JOIN sessions s USING(session_id)
      JOIN backup_trusted_senders b ON b.save_root || '/' || b.device_slug=s.save_dir
      WHERE s.mode='photo_backup' AND s.save_dir=? AND b.sender_node_id=? AND b.enabled=1
      ORDER BY c.rowid DESC
      """
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK,
      sqlite3_bind_text(stmt, 1, inbox.path, -1, copy) == SQLITE_OK,
      sqlite3_bind_text(stmt, 2, device, -1, copy) == SQLITE_OK
    else { throw ArchiveError.database }
    var result = [Arrival]()
    var seen = Set<String>()
    while true {
      let code = sqlite3_step(stmt)
      if code == SQLITE_DONE { return result }
      guard code == SQLITE_ROW, let raw = sqlite3_column_text(stmt, 0) else {
        throw ArchiveError.database
      }
      let parts = String(cString: raw).components(separatedBy: "/")
      guard parts.count == 2, parts[0].count == 64, parts[0].allSatisfy({ $0.isHexDigit }),
        Self.safe(parts[1])
      else { continue }
      let file = inbox.appendingPathComponent(parts[0]).appendingPathComponent(parts[1])
      guard Self.fm.fileExists(atPath: file.path), seen.insert(parts[0]).inserted else { continue }
      result.append(Arrival(source: file, digest: parts[0], bytes: sqlite3_column_int64(stmt, 1)))
    }
  }
}

struct AlbumArchive {
  let fm = FileManager.default
  static func hash(_ file: URL) throws -> String {
    let f = try FileHandle(forReadingFrom: file)
    defer { try? f.close() }
    var h = SHA256()
    while let data = try f.read(upToCount: 1024 * 1024), !data.isEmpty { h.update(data: data) }
    return h.finalize().map { String(format: "%02x", $0) }.joined()
  }
  static func month(_ raw: String) -> String? {
    guard
      let first = raw.range(
        of: "^[12][0-9]{3}[-:](0[1-9]|1[0-2])[-:][0-3][0-9]", options: .regularExpression)
    else { return nil }
    let date = raw[first]
    return String(date.prefix(4)) + "/" + String(date.dropFirst(5).prefix(2))
  }
  static func captured(_ url: URL) -> String? {
    if ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased()) {
      let asset = AVURLAsset(url: url)
      if let raw = asset.creationDate?.stringValue, let m = month(raw) { return m }
      if let d = asset.creationDate?.dateValue {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy/MM"
        return f.string(from: d)
      }
    } else if let src = CGImageSourceCreateWithURL(
      url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
      let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
      let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String
    {
      return month(raw)
    }
    return nil
  }
  func regular(_ url: URL) -> Bool {
    guard url.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path
    else { return false }
    return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
  }
  func ensure(_ dir: URL) throws {
    if !fm.fileExists(atPath: dir.path) {
      guard dir.deletingLastPathComponent().path != dir.path else { throw ArchiveError.directory }
      try ensure(dir.deletingLastPathComponent())
      guard dir.path != "/Volumes" && dir.deletingLastPathComponent().path != "/Volumes" else {
        throw ArchiveError.unavailable
      }
      try fm.createDirectory(
        at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    guard dir.resolvingSymlinksInPath().standardizedFileURL.path == dir.standardizedFileURL.path,
      (try dir.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true
    else { throw ArchiveError.unsafe }
  }
  func archive(_ item: Arrival, to folder: URL, month: String?) throws -> URL {
    guard regular(item.source), ArchiveConfig.safe(item.source.lastPathComponent) else {
      throw ArchiveError.unsafe
    }
    let date = month ?? "日期未知"
    guard
      date == "日期未知" || Self.month(date.replacingOccurrences(of: "/", with: "-") + "-01") == date
    else { throw ArchiveError.unsafe }
    let dir = folder.appendingPathComponent(date)
    try ensure(dir)
    let ext = item.source.pathExtension
    let stem = item.source.deletingPathExtension().lastPathComponent
    for n in 0..<10000 {
      let name =
        n == 0 ? item.source.lastPathComponent : stem + " (\(n+1))" + (ext.isEmpty ? "" : "." + ext)
      let dest = dir.appendingPathComponent(name)
      if fm.fileExists(atPath: dest.path) {
        if regular(dest), try Self.hash(dest) == item.digest { return dest }
        continue
      }
      let tmp = dir.appendingPathComponent(".mynet-" + UUID().uuidString)
      defer { try? fm.removeItem(at: tmp) }
      if clonefile(item.source.path, tmp.path, UInt32(CLONE_NOFOLLOW)) != 0 {
        let free =
          try dir.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
          ?? 0
        guard Int64(free) > item.bytes + 536_870_912 else { throw ArchiveError.space }
        try fm.copyItem(at: item.source, to: tmp)
      }
      guard regular(tmp), try Self.hash(tmp) == item.digest else { throw ArchiveError.integrity }
      guard renamex_np(tmp.path, dest.path, UInt32(RENAME_EXCL)) == 0 else {
        throw ArchiveError.directory
      }
      return dest
    }
    throw ArchiveError.directory
  }
}

struct AlbumEntry: Codable {
  var path: String
  var stamp: Date
}
struct AlbumReport {
  var total = 0, ready = 0, errors = 0
  var bytes: Int64 = 0
}
extension AlbumArchive {
  func sync(_ config: ArchiveConfig) throws -> AlbumReport {
    let dir = config.folder
    guard fm.fileExists(atPath: config.destination.path),
      !dir.path.hasPrefix(ArchiveConfig.support.path + "/")
    else { throw ArchiveError.unavailable }
    try ensure(dir)
    let items = try config.arrivals()
    var report = AlbumReport()
    report.total = items.count
    let token = SHA256.hash(data: Data(dir.path.utf8)).map { String(format: "%02x", $0) }.joined()
    let index = config.root.appendingPathComponent("library-" + token + ".json")
    var entries =
      (try? JSONDecoder().decode([String: AlbumEntry].self, from: Data(contentsOf: index))) ?? [:]
    var changed = false
    for item in items {
      do {
        guard regular(item.source) else { throw ArchiveError.unsafe }
        if let entry = entries[item.digest], !entry.path.contains(".."), !entry.path.hasPrefix("/")
        {
          let output = dir.appendingPathComponent(entry.path)
          if regular(output),
            let attrs = try? output.resourceValues(forKeys: [
              .contentModificationDateKey, .fileSizeKey,
            ]),
            attrs.contentModificationDate == entry.stamp, attrs.fileSize == Int(item.bytes)
          {
            report.ready += 1
            report.bytes += item.bytes
            continue
          }
        }
        let output = try autoreleasepool {
          try archive(item, to: dir, month: Self.captured(item.source))
        }
        let values = try output.resourceValues(forKeys: [.contentModificationDateKey])
        entries[item.digest] = AlbumEntry(
          path: String(output.path.dropFirst(dir.path.count + 1)),
          stamp: values.contentModificationDate ?? .distantPast)
        changed = true
        report.ready += 1
        report.bytes += item.bytes
      } catch { report.errors += 1 }
    }
    if changed { try JSONEncoder().encode(entries).write(to: index, options: .atomic) }
    return report
  }
}
