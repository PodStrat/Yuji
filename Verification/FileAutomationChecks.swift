// Standalone executable linked to the bundled YujiPython helper, like PythonScriptChecks.
import Foundation

struct VoiceError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

/// Only the model is replaced. Validation, transformation and publication use the real file path.
@MainActor private final class Generator {
  let replies: [String]
  var feedback: [String] = []

  init(_ replies: [String]) { self.replies = replies }

  func next(_ message: String) -> String {
    let index = feedback.count
    precondition(index < replies.count, "Unexpected generation attempt")
    feedback.append(message)
    return replies[index]
  }
}

@main @MainActor struct FileAutomationChecks {
  static func main() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("Yuji-Automation-\(UUID())", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    func fixture(_ name: String, _ bytes: Data) throws -> TaskFile {
      let url = dir.appendingPathComponent(name)
      try bytes.write(to: url)
      return TaskFile(path: url.path)
    }
    func snapshot() throws -> [String: Data] {
      var files: [String: Data] = [:]
      for url in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
        files[url.lastPathComponent] = try Data(contentsOf: url)
      }
      return files
    }

    let first = try fixture("甲.txt", Data("!alpha-431".utf8))
    let bad = try fixture("乙.txt", Data([0xff, 0x81]))
    let last = try fixture("丙.txt", Data("中文 beta".utf8))
    _ = try fixture("甲 - 处理后.txt", Data("keep".utf8))
    let originals = try snapshot()
    let instruction = "将文本逐个转为大写，输出 TXT"
    let upper = """
      # output: txt
      from yuji_progress import progress
      def process(data):
          result = data.decode('utf-8').upper()
          progress(1, 1)
          return result
      """
    let single = Generator([upper, upper])
    var names: [String] = []
    var events: [TaskFile.Stage] = []
    let batch = await FileBatch.run(files: [first, bad, last], instruction: instruction,
      generate: { await single.next($0) },
      begin: { name, index, total in
        precondition(index == names.count + 1 && total == 3)
        names.append(name)
      }, progress: { events.append($0) })
    precondition(single.feedback.count == 2 && single.feedback[0].isEmpty && single.feedback[1].contains("UnicodeError"))
    precondition(names == ["甲.txt", "乙.txt", "丙.txt"])
    precondition(!batch.successful && batch.stopped == nil && batch.failures.count == 1)
    precondition(batch.failures[0].contains("乙.txt") && batch.historySummary.contains("乙.txt"))
    let completed: [TaskFile.Stage] = [.copying, .processing, .reported(1), .auditing, .saving]
    precondition(events == completed + [.copying, .processing] + completed)
    let texts = try batch.outputs.map { try String(contentsOf: $0.url, encoding: .utf8) }
    precondition(texts == ["!ALPHA-431", "中文 BETA"] && batch.outputs[0].url.lastPathComponent == "甲 - 处理后 2.txt")
    let afterBatch = try snapshot()
    precondition(afterBatch.count == originals.count + 2 && originals.allSatisfy { afterBatch[$0.key] == $0.value })
    print("PASS one generation, per-file progress, incompatible input quarantined and collisions preserved")

    let next = Generator([upper])
    let repeatedTask = await FileBatch.run(files: [first], instruction: instruction, generate: { await next.next($0) })
    precondition(next.feedback == [""] && repeatedTask.successful && repeatedTask.outputs[0].url != batch.outputs[0].url)

    precondition(!FileScriptLoop.combines("每个文件内分别合并重复行"))
    precondition(!FileScriptLoop.combines("逐个转大写，不要合并"))
    let incomplete = """
      # output: txt
      from yuji_progress import progress
      def process_many(files):
          progress(1, 1)
          return files[0]
      """
    let merge = Generator([incomplete, """
      # output: txt
      from yuji_progress import track
      def process_many(files):
          return b'|'.join(track(files))
      """])
    events.removeAll()
    let combined = await FileBatch.run(files: [last, first], instruction: "按顺序合并文本，输出 TXT",
      generate: { await merge.next($0) }, progress: { events.append($0) })
    precondition(merge.feedback.count == 2 && merge.feedback.last!.contains("两份文本") && combined.successful && combined.combined && combined.total == 2)
    let mergedText = try combined.outputs.map { try String(contentsOf: $0.url, encoding: .utf8) }
    precondition(mergedText == ["中文 beta|!alpha-431"] && events.contains(.reported(1)) && events.last == .saving)
    precondition(combined.auditSummary?.contains("合并内容和顺序") == true)
    print("PASS fresh generation per task and ordered process_many merge")

    // Pass the synthetic fixture but fail UTF-8 validation on the actual input.
    let broken = upper.replacingOccurrences(of: "return result", with: "return bytes([255]) if data.startswith(b'!') else result")
    let repair = Generator([broken, upper])
    var rounds: [Int] = []
    events.removeAll()
    let repaired = await FileBatch.run(files: [first], instruction: instruction,
      generate: { await repair.next($0) }, attempt: { n, limit in precondition(limit == 5); rounds.append(n) },
      progress: { events.append($0) })
    precondition(rounds == [1, 2] && repair.feedback[1].contains(broken) && !repair.feedback[1].contains("alpha-431"))
    let repairedText = try repaired.outputs.map { try String(contentsOf: $0.url, encoding: .utf8) }
    precondition(repaired.successful && repaired.program?.code == upper && repairedText == ["!ALPHA-431"])
    precondition(events.filter { $0 == .reported(1) }.count == 2 && events.filter { $0 == .saving }.count == 1)
    print("PASS real-input validation repaired before publication without exposing file data")

    // This is valid Python, produces valid UTF-8 and reports 100%. Only an independent audit catches it.
    let wrong = upper.replacingOccurrences(of: "return result", with: "return data if data.startswith(b'!') else result")
    let fixContent = Generator([wrong, upper])
    events.removeAll()
    let fixed = await FileBatch.run(files: [first], instruction: instruction,
      generate: { await fixContent.next($0) }, progress: { events.append($0) })
    precondition(fixed.successful && fixed.program?.code == upper)
    precondition(fixContent.feedback.count == 2 && fixContent.feedback[1].contains("结果审计未通过"))
    precondition(!fixContent.feedback[1].contains("alpha-431") && !fixContent.feedback[1].contains("甲.txt"))
    precondition(events.filter { $0 == .auditing }.count == 2 && events.filter { $0 == .saving }.count == 1)
    precondition(fixed.auditSummary?.contains("全文转大写") == true && fixed.auditSummary?.contains("自动修正") == true)
    let corrected = try Data(contentsOf: fixed.outputs[0].url)
    precondition(corrected == Data("!ALPHA-431".utf8))
    let partial = await FileBatch.run(files: [first, last], instruction: instruction,
      generate: { _ in wrong })
    precondition(partial.outputs.count == 1 && partial.failures.count == 1 && partial.auditFailures == 1)
    precondition(partial.historySummary.contains("甲.txt") && !partial.historySummary.contains("alpha-431"))
    precondition(partial.auditSummary?.contains("1 份结果未通过审计") == true)
    let unknown = await FileBatch.run(files: [first], instruction: "改写为诗歌", generate: { _ in upper })
    precondition(unknown.auditSummary?.contains("未核对具体内容") == true)
    print("PASS valid but incorrect output repaired, partial batch quarantined, honest audit coverage")

    let third = try fixture("丁.txt", Data("private-message".utf8))
    let omitLast = merge.replies[1].replacingOccurrences(of: "track(files)", with: "track(files[:2])")
    let repairMerge = Generator([omitLast, merge.replies[1]])
    let restored = await FileBatch.run(files: [last, first, third], instruction: "按顺序合并文本，输出 TXT",
      generate: { await repairMerge.next($0) })
    precondition(restored.successful && restored.repairedAudit && restored.outputs.count == 1)
    precondition(repairMerge.feedback[1].contains("合并结果") && !repairMerge.feedback[1].contains("private-message"))
    let restoredText = try String(contentsOf: restored.outputs[0].url, encoding: .utf8)
    precondition(restoredText == "中文 beta|!alpha-431|private-message")
    print("PASS real three-file merge audited even after two-file sample passed")

    precondition(FileScriptLoop.limit == 5 && FileScriptLoop.timeLimit == .seconds(250))
    let wrongAttempts = (1...5).map { wrong + "\n# \($0)" }
    let fifth = Generator(wrongAttempts.dropLast() + [upper])
    rounds.removeAll()
    events.removeAll()
    let fifthResult = await FileBatch.run(files: [first], instruction: instruction,
      generate: { await fifth.next($0) }, attempt: { n, limit in precondition(limit == 5); rounds.append(n) },
      progress: { events.append($0) })
    precondition(rounds == [1, 2, 3, 4, 5] && fifthResult.successful && fifthResult.program?.code == upper)
    precondition(events.filter { $0 == .auditing }.count == 5 && events.filter { $0 == .saving }.count == 1)
    print("PASS fifth attempt recovers from four audit failures, exactly one publication")

    let beforeFailures = try snapshot()
    events.removeAll()
    let attempts = Generator(wrongAttempts)
    let rejected = await FileBatch.run(files: [first], instruction: instruction,
      generate: { await attempts.next($0) })
    precondition(attempts.feedback.count == 5 && rejected.outputs.isEmpty && rejected.summary.contains("第5轮"))
    precondition(rejected.auditFailures == 1)
    let duplicate = Generator([wrong, wrong])
    let rejectedAgain = await FileBatch.run(files: [first], instruction: instruction,
      generate: { await duplicate.next($0) })
    precondition(rejectedAgain.summary.contains("重复") && rejectedAgain.auditFailures == 1)
    let interrupted = await Task {
      await FileBatch.run(files: [first], instruction: instruction, generate: { _ in upper }, progress: { stage in
          if stage == .auditing { withUnsafeCurrentTask { $0?.cancel() } }
        })
    }.value
    precondition(interrupted.cancelled && interrupted.outputs.isEmpty)
    print("PASS five-attempt and duplicate limits, cancellation before publication")
    let invalid = (1...5).map { broken.replacingOccurrences(of: "[255]", with: "[255, \($0)]") }
    let exhausted = Generator(invalid)
    let failed = await FileBatch.run(files: [first], instruction: instruction,
      generate: { await exhausted.next($0) })
    precondition(exhausted.feedback.count == 5 && failed.program == nil && failed.outputs.isEmpty)
    precondition(failed.summary.contains("第5轮"))
    let repeatModel = Generator([broken, broken])
    let repeated = await FileBatch.run(files: [first], instruction: instruction,
      generate: { await repeatModel.next($0) })
    precondition(repeatModel.feedback.count == 2 && repeated.summary.contains("重复") && repeated.outputs.isEmpty)
    print("PASS exactly five distinct failures and immediate stop on repeated failure")

    // This independent inference task ignores cancellation of its caller.
    let delayed = Task.detached {
      try await Task.sleep(for: .seconds(1))
      return upper
    }
    let start = ContinuousClock.now
    do {
      _ = try await FileScriptLoop.prepare(instruction: instruction, many: false, timeout: .milliseconds(80),
        generate: { _ in try await delayed.value }, trial: { _ in fatalError("Late trial") })
      fatalError("Generation exceeded its deadline")
    } catch let error as VoiceError {
      precondition(error.message.contains("超时") && start.duration(to: .now) < .milliseconds(800))
    }
    let slow = try PythonScript("""
      # output: txt
      import time
      from yuji_progress import progress
      def process(data):
          if data.startswith(b'!'):
              progress(1, 2)
              time.sleep(0.6)
          progress(2, 2)
          return data.upper()
      """, instruction: instruction)
    events.removeAll()
    let task = Task {
      await FileBatch.run(files: [first, last], instruction: instruction, generate: { _ in slow.code }, progress: { events.append($0) })
    }
    for _ in 0..<100 {
      if events.last == .reported(0.5) { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    task.cancel()
    let cancelled = await task.value
    precondition(cancelled.cancelled && cancelled.outputs.isEmpty && events.last == .reported(0.5))
    _ = try await delayed.value
    let afterCancel = try snapshot()
    precondition(beforeFailures == afterCancel)
    print("PASS uncooperative generator deadline, in-flight cancellation and no late publication")

    let stuck = try PythonScript("""
      # output: txt
      import time
      def process(data):
          if data.startswith(b'!'):
              time.sleep(60)
          return data.upper()
      """, instruction: instruction)
    names.removeAll()
    let began = ContinuousClock.now
    let stopped = await FileBatch.run(files: [first, last], instruction: instruction, generate: { _ in stuck.code }, begin: { name, _, _ in names.append(name) })
    precondition(names == ["甲.txt"] && stopped.stopped != nil && stopped.failures.count == 1)
    precondition(stopped.failures[0].contains("超时") && began.duration(to: .now) < .seconds(20))
    let final = try snapshot()
    precondition(stopped.outputs.isEmpty && final == beforeFailures)
    print("PASS stalled script stopped the entire batch without publishing or modifying inputs")

    // Unrepairable corrupt image (exit 75) must not waste LLM repair calls.
    let imgDir = fm.temporaryDirectory.appendingPathComponent("Yuji-ImgBatch-\(UUID())", isDirectory: true)
    try fm.createDirectory(at: imgDir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: imgDir) }
    let img0URL = imgDir.appendingPathComponent("0-rgb.jpg")
    let img1CorruptURL = imgDir.appendingPathComponent("1-corrupt.jpg")
    let img2PaletteURL = imgDir.appendingPathComponent("2-palette.png")
    let img3AlphaURL = imgDir.appendingPathComponent("3-alpha.png")
    try PythonScript.testImage(width: 60, type: .jpeg).write(to: img0URL)
    try Data("not-an-image".utf8).write(to: img1CorruptURL)
    try PythonScript.testPalettePNG(width: 60).write(to: img2PaletteURL)
    try PythonScript.testImage(width: 60, type: .png, alpha: true).write(to: img3AlphaURL)
    let img0 = TaskFile(path: img0URL.path)
    let img1Corrupt = TaskFile(path: img1CorruptURL.path)
    _ = TaskFile(path: img2PaletteURL.path)
    let img3Alpha = TaskFile(path: img3AlphaURL.path)

    let robustJpg = """
      # output: jpg
      from yuji_progress import progress
      from yuji_ops import open_image, save_image
      def process(data):
          res = save_image(open_image(data), 'JPEG')
          progress(1, 1)
          return res
      """
    let unrepairableGen = Generator([robustJpg])
    let corruptBatch = await FileBatch.run(files: [img0, img1Corrupt, img3Alpha],
      instruction: "把这三张图都改成 JPG 格式的", generate: { await unrepairableGen.next($0) })
    precondition(unrepairableGen.feedback.count == 1)
    precondition(corruptBatch.outputs.count == 2 && corruptBatch.failures.count == 1)

    // Batch File #1 real-input audit repair -> all 3 files succeed.
    let batchFirstAuditGen = Generator([wrong, upper])
    let batchFirstFixed = await FileBatch.run(files: [first, last, third],
      instruction: instruction, generate: { await batchFirstAuditGen.next($0) })
    precondition(batchFirstAuditGen.feedback.count == 2 && batchFirstAuditGen.feedback[1].contains("结果审计未通过"))
    precondition(batchFirstFixed.successful && batchFirstFixed.repairedAudit && batchFirstFixed.outputs.count == 3)

    // Heterogeneous 3-image mid-batch self-healing:
    // File 0 (RGB JPEG) passes naive script; File 1 (Palette PNG) fails with ImageModeError -> repaired mid-batch -> File 2 (RGBA PNG) also succeeds.
    let naiveJpg = """
      # output: jpg
      import io
      from PIL import Image
      from yuji_progress import progress
      def process(data):
          out = io.BytesIO()
          Image.open(io.BytesIO(data)).save(out, 'JPEG')
          progress(1, 1)
          return out.getvalue()
      """
    // Bypass preflight rejection only? Note: preflight now catches Palette PNG too!
    // Test mid-batch repair by using a script that passes preflight (handles small RGB/RGBA/Palette up to 64px, fails on >64px or non-palette check), OR simulate a runtime ImageModeError on image >64px.
    let conditionalNaive = """
      # output: jpg
      import io
      from PIL import Image
      from yuji_progress import progress
      def process(data):
          im = Image.open(io.BytesIO(data))
          if im.width > 64 and im.mode != 'RGB':
              im.save(io.BytesIO(), 'JPEG')
          out = io.BytesIO()
          im.convert('RGB').save(out, 'JPEG')
          progress(1, 1)
          return out.getvalue()
      """
    let imgLarge0URL = imgDir.appendingPathComponent("b0-rgb.jpg")
    let imgLarge1URL = imgDir.appendingPathComponent("b1-palette.png")
    let imgLarge2URL = imgDir.appendingPathComponent("b2-alpha.png")
    try PythonScript.testImage(width: 96, type: .jpeg).write(to: imgLarge0URL)
    try PythonScript.testPalettePNG(width: 96).write(to: imgLarge1URL)
    try PythonScript.testImage(width: 96, type: .png, alpha: true).write(to: imgLarge2URL)
    let imgLarge0 = TaskFile(path: imgLarge0URL.path)
    let imgLarge1 = TaskFile(path: imgLarge1URL.path)
    let imgLarge2 = TaskFile(path: imgLarge2URL.path)
    let midBatchGen = Generator([conditionalNaive, robustJpg])
    let healedBatch = await FileBatch.run(files: [imgLarge0, imgLarge1, imgLarge2],
      instruction: "把这三张图都改成 JPG 格式的", generate: { await midBatchGen.next($0) })
    precondition(midBatchGen.feedback.count == 2 && midBatchGen.feedback[1].contains("ImageModeError"))
    precondition(!midBatchGen.feedback[1].contains("b1-palette"))
    precondition(healedBatch.successful && healedBatch.repairedDraft && healedBatch.repairRounds == 1)
    precondition(healedBatch.outputs.count == 3 && healedBatch.auditChecks["缩略图比对"] == 3)
    _ = naiveJpg
    print("PASS corrupt image skips repair, File #1 batch audit repair, and heterogeneous 3-image mid-batch self-healing")
  }
}
