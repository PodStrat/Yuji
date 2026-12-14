import AppKit
import Foundation
import ImageIO

@main struct PerfBenchmarks {
  private static func nowMs() -> Double {
    ProcessInfo.processInfo.systemUptime * 1000.0
  }

  private static func percentiles(_ values: [Double]) -> [String: Any] {
    let sorted = values.sorted()
    guard !sorted.isEmpty else {
      return ["n": 0, "min": 0.0, "p50": 0.0, "p95": 0.0, "p99": 0.0, "max": 0.0]
    }
    func at(_ p: Double) -> Double {
      let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
      return (sorted[idx] * 1000).rounded() / 1000
    }
    return [
      "n": sorted.count,
      "min": (sorted.first! * 1000).rounded() / 1000,
      "p50": at(0.50),
      "p95": at(0.95),
      "p99": at(0.99),
      "max": (sorted.last! * 1000).rounded() / 1000,
    ]
  }

  private static func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFFFFFF
    for b in bytes {
      crc ^= UInt32(b)
      for _ in 0..<8 {
        let mask = UInt32(bitPattern: -Int32(crc & 1))
        crc = (crc >> 1) ^ (0xEDB88320 & mask)
      }
    }
    return ~crc
  }

  private static func makePNG(width: Int, height: Int) -> Data {
    let bytesPerPixel = 4
    var pixels = [UInt8](repeating: 0, count: width * height * bytesPerPixel)
    var state: UInt32 = 0x13579BDF
    for i in stride(from: 0, to: pixels.count, by: 4) {
      state = state &* 1664525 &+ 1013904223
      pixels[i] = UInt8((state >> 24) & 0xFF)
      pixels[i + 1] = UInt8((state >> 16) & 0xFF)
      pixels[i + 2] = UInt8((state >> 8) & 0xFF)
      pixels[i + 3] = 255
    }
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: width,
      pixelsHigh: height,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: width * 4,
      bitsPerPixel: 32)!
    memcpy(rep.bitmapData, pixels, pixels.count)
    return rep.representation(using: .png, properties: [:])!
  }

  // Insert a valid PNG tEXt chunk before IEND so each copy is a valid ~12.6 MB PNG with a unique SHA-256.
  private static func pngVariant(_ base: Data, tag: String) -> Data {
    let iendSize = 12
    precondition(base.count > iendSize)
    let prefix = base.prefix(base.count - iendSize)
    let iend = base.suffix(iendSize)
    let payloadBytes = Array(("Comment\0" + tag).utf8)
    var lengthBE = UInt32(payloadBytes.count).bigEndian
    var chunkBody = Array("tEXt".utf8)
    chunkBody.append(contentsOf: payloadBytes)
    var crcBE = crc32(chunkBody).bigEndian

    var out = Data(capacity: base.count + 12 + payloadBytes.count)
    out.append(prefix)
    withUnsafeBytes(of: &lengthBE) { out.append(contentsOf: $0) }
    out.append(contentsOf: chunkBody)
    withUnsafeBytes(of: &crcBE) { out.append(contentsOf: $0) }
    out.append(iend)
    return out
  }

  @MainActor static func main() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("yuji-perf-clipboard-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let suiteName = "local.yuji.perf.clipboard." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    let dbURL = tempDir.appendingPathComponent("Clipboard.sqlite")
    let manager = ClipboardManager(databaseURL: dbURL, board: board, defaults: defaults)
    manager.setHistoryLimit(50)
    manager.captureSystemClipboard = true

    // Warm up SQLite / ImageIO once before timing
    board.clearContents()
    board.setString("warmup", forType: .string)
    _ = manager.pollAsync(frontmostOverride: ("com.apple.TextEdit", "TextEdit"))
    await manager.store.waitForIdle()

    // 1. Plain text (N = 50)
    var textMainMs: [Double] = []
    var textTotalMs: [Double] = []
    for i in 0..<50 {
      board.clearContents()
      board.setString("普通文本性能基准测试字符串 #\(i) — Apple Silicon MLX", forType: .string)
      let t0 = nowMs()
      let ok = manager.pollAsync(frontmostOverride: ("com.apple.TextEdit", "TextEdit"))
      let t1 = nowMs()
      await manager.store.waitForIdle()
      let t2 = nowMs()
      precondition(ok, "Plain text pollAsync failed at \(i)")
      textMainMs.append(t1 - t0)
      textTotalMs.append(t2 - t0)
    }

    // Generate ~12.6 MB high-entropy PNG fixture
    let basePNG = makePNG(width: 2200, height: 1650)
    let baseMB = Double(basePNG.count) / (1024.0 * 1024.0)
    precondition(basePNG.count >= 12_000_000 && basePNG.count <= 13_500_000,
      "Unexpected PNG fixture size: \(basePNG.count) bytes")

    // 2. 12.6 MB PNG first captures (N = 15)
    let firstThumbBefore = ClipboardManager.debugThumbnailBuildCount
    var imgFirstMainMs: [Double] = []
    var imgFirstTotalMs: [Double] = []
    for i in 0..<15 {
      let variant = pngVariant(basePNG, tag: "first-\(i)")
      let item = NSPasteboardItem()
      item.setData(variant, forType: .png)
      board.clearContents()
      board.writeObjects([item])

      let t0 = nowMs()
      let ok = manager.pollAsync(frontmostOverride: ("com.apple.Preview", "Preview"))
      let t1 = nowMs()
      await manager.store.waitForIdle()
      let t2 = nowMs()
      let entry = manager.store.entries.first
      precondition(ok && entry?.contentKind == .image && entry?.thumbnailBlob != nil,
        "First PNG async capture failed at \(i)")
      imgFirstMainMs.append(t1 - t0)
      imgFirstTotalMs.append(t2 - t0)
    }
    let firstThumbCount = ClipboardManager.debugThumbnailBuildCount - firstThumbBefore

    // 3. 12.6 MB PNG duplicate captures (N = 20)
    let seedPNG = pngVariant(basePNG, tag: "dup-seed")
    let seedItem = NSPasteboardItem()
    seedItem.setData(seedPNG, forType: .png)
    board.clearContents()
    board.writeObjects([seedItem])
    _ = manager.pollAsync(frontmostOverride: ("com.apple.Preview", "Preview"))
    await manager.store.waitForIdle()
    let seeded = manager.store.entries.first
    precondition(seeded?.thumbnailBlob != nil, "Seed duplicate PNG missing thumbnail")

    let dupThumbBefore = ClipboardManager.debugThumbnailBuildCount
    var imgDupMainMs: [Double] = []
    var imgDupTotalMs: [Double] = []
    for _ in 0..<20 {
      let item = NSPasteboardItem()
      item.setData(seedPNG, forType: .png)
      board.clearContents()
      board.writeObjects([item])

      let t0 = nowMs()
      let ok = manager.pollAsync(frontmostOverride: ("com.apple.Preview", "Preview"))
      let t1 = nowMs()
      await manager.store.waitForIdle()
      let t2 = nowMs()
      precondition(ok && manager.store.entries.first?.id == seeded?.id, "Duplicate PNG did not deduplicate")
      imgDupMainMs.append(t1 - t0)
      imgDupTotalMs.append(t2 - t0)
    }
    let dupThumbCount = ClipboardManager.debugThumbnailBuildCount - dupThumbBefore
    precondition(dupThumbCount == 0, "Expected 0 thumbnail builds on duplicate PNG, got \(dupThumbCount)")

    // 4. Polling boundary verification: two copies before a single poll retain only the second
    board.clearContents()
    board.setString("boundary-first-overwritten", forType: .string)
    board.clearContents()
    board.setString("boundary-second-retained", forType: .string)
    _ = manager.pollAsync(frontmostOverride: ("com.apple.TextEdit", "TextEdit"))
    await manager.store.waitForIdle()
    let boundaryEntry = manager.store.entries.first
    let boundaryOnlyLatest = boundaryEntry?.plainText == "boundary-second-retained"
      && !manager.store.entries.contains { $0.plainText == "boundary-first-overwritten" }
    precondition(boundaryOnlyLatest, "Polling boundary check failed")

    let report: [String: Any] = [
      "mode": "async_dedup_first",
      "png_fixture_bytes": basePNG.count,
      "png_fixture_mb": (baseMB * 100).rounded() / 100,
      "plain_text": [
        "main_thread_ms": percentiles(textMainMs),
        "total_ms": percentiles(textTotalMs),
      ],
      "image_12_6mb_first": [
        "main_thread_ms": percentiles(imgFirstMainMs),
        "total_ms": percentiles(imgFirstTotalMs),
        "thumbnail_builds": firstThumbCount,
      ],
      "image_12_6mb_duplicate": [
        "main_thread_ms": percentiles(imgDupMainMs),
        "total_ms": percentiles(imgDupTotalMs),
        "thumbnail_builds": dupThumbCount,
      ],
      "polling_boundary": [
        "only_latest_retained": boundaryOnlyLatest,
      ],
    ]

    let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    if CommandLine.arguments.count >= 2 {
      try json.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
    } else {
      FileHandle.standardOutput.write(json + Data([10]))
    }
  }
}
