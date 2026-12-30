import CoreGraphics
import Foundation
import ImageIO

@main struct AlbumTests {
  static func main() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
      UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let photo = dir.appendingPathComponent("IMG_0002.JPG")
    let context = CGContext(
      data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let out = CGImageDestinationCreateWithURL(photo as CFURL, "public.jpeg" as CFString, 1, nil)!
    let meta = [
      kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2023:04:17 09:30:10"]
    ]
    CGImageDestinationAddImage(out, context.makeImage()!, meta as CFDictionary)
    precondition(CGImageDestinationFinalize(out))
    precondition(AlbumArchive.captured(photo) == "2023/04")
    let src = dir.appendingPathComponent("IMG_0001.HEIC")
    let dest = dir.appendingPathComponent("Library")
    let engine = AlbumArchive()
    func put(_ byte: UInt8) throws -> URL {
      try Data([byte]).write(to: src)
      return try engine.archive(
        Arrival(source: src, digest: AlbumArchive.hash(src), bytes: 1), to: dest, month: "2025/11")
    }
    let first = try put(1)
    let again = try put(1)
    let second = try put(2)
    precondition(
      first == again && first != second && second.lastPathComponent == "IMG_0001 (2).HEIC")
    let saved = try Data(contentsOf: first)
    precondition(saved == Data([1]))
    precondition(
      AlbumArchive.month("2024:08:31 20:58:00") == "2024/08"
        && AlbumArchive.month("2025-19-08") == nil)
    let link = dir.appendingPathComponent("redirect")
    try fm.createSymbolicLink(at: link, withDestinationURL: dest)
    do {
      try engine.ensure(link)
      fatalError()
    } catch ArchiveError.unsafe {}
    do {
      _ = try engine.archive(Arrival(source: src, digest: "wrong", bytes: 1), to: dest, month: nil)
      fatalError()
    } catch ArchiveError.integrity {}
    print("archive date, duplicate, collision, copy isolation, symlink and integrity passed")
  }
}
