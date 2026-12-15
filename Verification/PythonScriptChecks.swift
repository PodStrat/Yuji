import Foundation
import ImageIO
import UniformTypeIdentifiers

struct VoiceError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

@main struct PythonScriptChecks {
  static func main() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("Yuji-Python-\(UUID())", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    let input = dir.appendingPathComponent("姓名 #1.txt")
    let bytes = Data("alice\nBob\nalice".utf8)
    try bytes.write(to: input)
    let file = TaskFile(path: input.path)
    let code = """
      # output: txt
      def process(data):
          return "\\n".join(dict.fromkeys(data.decode().splitlines())).upper()
      """
    let script = try PythonScript(code, instruction: "转大写并去重")
    try await script.checkSyntax()
    var stages: [TaskFile.Stage] = []
    let result = try await file.process(script) { stage in stages.append(stage) }
    precondition(stages == [.copying, .processing, .auditing, .saving])
    print("PASS file task progress tracks copy, processing and save")
    let text = try String(contentsOf: result.url, encoding: .utf8)
    precondition(text == "ALICE\nBOB" && result.url.lastPathComponent == "姓名 #1 - 处理后.txt")
    let again = try await file.process(script)
    precondition(again.url != result.url)
    print("PASS ordinary Python, file copy and duplicate output")

    try await script.preflight()
    let library = "from yuji_progress import progress"
    let shadowed = "def progress(done, total): pass\n    progress(1, 1)\n    return data"
    for (imports, body) in [
      ("", "return data"),
      ("", "progress(1, 1)\n    return data"),
      ("", shadowed),
      ("", "\(library)\n    progress(1, 1)\n    return data"),
      (library, shadowed),
      (library, "return data\n    progress(1, 1)"),
      (library, "progress(0, 1)\n    return data"),
    ] {
      let invalid = try PythonScript("# output: txt\n\(imports)\ndef process(data):\n    " + body, instruction: "")
      do { try await invalid.preflight(requireProgress: true); fatalError("Invalid progress accepted: \(invalid.code)") }
      catch is VoiceError {}
    }
    let fast = try PythonScript("# output: txt\n\(library)\ndef process(data):\n    progress(1, 1)\n    return data", instruction: "")
    try await fast.preflight(requireProgress: true)
    stages.removeAll()
    _ = try await file.process(fast) { stages.append($0) }
    precondition(stages == [.copying, .processing, .reported(1), .auditing, .saving])
    let reporting = try PythonScript("""
      # output: txt
      import time
      from yuji_progress import progress
      def process(data):
          progress(1, 4)
          time.sleep(0.4)
          for done, total in [(1, 4), (1, 8), (-1, 3), (1, 0), (5, 4), ('3', 4), (3.0, 4), (True, 1)]:
              progress(done, total)
          time.sleep(0.2)
          progress(5, 8)
          time.sleep(0.4)
          progress(1, 1)
          return data
      """, instruction: "")
    stages.removeAll()
    let unchangedOutput = try await file.process(reporting) { stages.append($0) }
    precondition(
      stages == [.copying, .processing, .reported(0.25), .reported(0.625), .reported(1), .auditing, .saving],
      "Unexpected stages: \(stages)")
    let returned = try Data(contentsOf: unchangedOutput.url)
    precondition(returned == bytes)
    let filtered = try PythonScript("""
      # output: txt
      from yuji_progress import track
      def process(data):
          names = []
          for row in track(data.decode().splitlines()):
              if row in names:
                  continue
              names.append(row)
          return ",".join(names)
      """, instruction: "去重")
    try await filtered.preflight(requireProgress: true)
    stages.removeAll()
    let names = try await file.process(filtered) { stages.append($0) }
    let unique = try String(contentsOf: names.url, encoding: .utf8)
    precondition(unique == "alice,Bob" && stages.suffix(3) == [.reported(1), .auditing, .saving])
    print("PASS yuji_progress import, legacy compatibility, monotonic live reports and fast final report")

    // Deliberately provide the path of a disposable fixture. Actual tasks never receive it.
    let marker = dir.appendingPathComponent("escape")
    let isolation = try PythonScript("""
      # output: txt
      def process(data):
          import os, socket, subprocess, errno
          assert not os.environ
          assert 'progress' not in globals()
          for test in [lambda: open(\(String(reflecting: input.path)), 'rb'),
                       lambda: open(\(String(reflecting: marker.path)), 'wb'),
                       lambda: os.listdir('/Users'),
                       lambda: subprocess.run(['/usr/bin/true'])]:
              try:
                  test()
              except PermissionError:
                  continue
              raise ValueError('unexpected access')
          with socket.socket() as sock:
              assert sock.connect_ex(('127.0.0.1', 1)) in (errno.EPERM, errno.EACCES)
          return 'isolated'
      """, instruction: "")
    let reply = try await isolation.execute(on: bytes)
    precondition(reply == Data("isolated".utf8) && !fm.fileExists(atPath: marker.path))
    print("PASS blocked original read, unrelated directory read, creation, subprocess, loopback connection")
    // The file operation is model-generated. Check constraints independently with deliberately wrong results.
    let mixed = "将图片转成 JPG，输出必须小于 150 KB；输入图片可能超过 2 MB。"
    let jpgCode = "# output: jpg\ndef process(data):\n    return data"
    let imgCode = "# output: png\ndef process(data):\n    return data"
    for instruction in [mixed, "把 2 MB 的 PNG 图片压缩成 150 KB 以内的 JPG",
      "输入 1,500 KB，输出小于 150 KB", "限制在 150 KB 再输出成 JPG", "输入原图 2 MB，压缩到150kb以下，格式调整为jpg",
      "将 2 MB 的 PNG 转成 JPEG，输出小于 0.15 MB", "压缩图片到150kb以下，并替换为jpg格式",
      "输出 JPG 小于 150 KB，原图大小 20 MB", "图片处理，把这张图压缩到150KB"] {
      let parsed = try FileRequirements(instruction)
      precondition(parsed.byteLimit == 150000 && (parsed.format == nil || parsed.format == .jpg), instruction)
    }
    precondition((try? PythonScript(code, instruction: mixed)) == nil)
    let extraction = try FileRequirements("提取这份 PDF 的文字")
    precondition(extraction.inputFormat == "pdf" && extraction.format == .txt)
    let pdf = try PythonScript("# output: pdf\ndef process(data):\n    return data", instruction: "导出 PDF")
    let validPDF = try PythonScript.testPDF()
    let roundTrip = try await pdf.execute(on: validPDF)
    precondition(roundTrip == validPDF)
    let missingPages = try PythonScript("# output: pdf\ndef process_many(files):\n    return files[0]", instruction: "合并 PDF")
    do {
      _ = try await missingPages.execute(on: validPDF, additionalCount: 1, load: { _, _ in validPDF })
      fatalError("Accepted missing PDF pages")
    } catch let error as FileAuditFailure { precondition(error.reason.contains("页数")) }
    do { _ = try await pdf.execute(on: Data("%PDF-invalid".utf8)); fatalError("Invalid PDF published") }
    catch is FileAuditFailure {}
    for unsupported in ["导出 XLS", "输出 JPG 或 PNG", "小于 0 KB", "输出 100KB 或 200KB"] {
      precondition((try? FileRequirements(unsupported)) == nil, unsupported)
    }
    let filter = try FileRequirements("从 CSV 中提取大于 2 MB 的记录，输出 JSON")
    precondition(filter.format == .json && filter.byteLimit == nil && filter.inputFormat == "csv")
    let rotatedInput = try FileRequirements("把 3000×2000 的图片缩放到 800×600 并导出 JPG")
    precondition(rotatedInput.width == 800 && rotatedInput.height == 600)
    let compressed = try FileRequirements("请压缩到 50 KB")
    precondition(compressed.byteLimit == 50000)
    for request in ["把 Excel 列宽设为 20", "生成一个 3×3 的 Excel 表格", "TXT 每行宽度限制为 80"] {
      let rules = try FileRequirements(request)
      precondition(!rules.requiresImage)
    }
    let combined = try FileRequirements("多张 PNG 图片合并成一个 PDF")
    precondition(combined.format == .pdf && combined.inputFormat == "png")
    let color = try FileRequirements("红底转 JPG")
    precondition(!color.whiteBackground)
    let resize = try PythonScript("""
      # output: png
      from PIL import Image
      import io
      def process(data):
          out = io.BytesIO()
          Image.open(io.BytesIO(data)).resize((800, 600)).save(out, 'PNG')
          return out.getvalue()
      """, instruction: "把图片缩小到 800x600", inputTypes: "png")
    try await resize.preflight()
    let rows = try PythonScript("""
      # output: txt
      import csv, io
      def process(data):
          return ','.join(row[0] for row in track(csv.reader(io.StringIO(data.decode())), desc='rows')).encode()
      """, instruction: "提取第一列", inputTypes: "csv")
    let repaired = try await rows.repairingDraft()
    try await repaired.preflight(requireProgress: true)
    let localImport = try PythonScript("""
      # output: txt
      def process(data):
          from yuji_progress import progress
          progress(1, 1)
          return data
      """, instruction: "", inputTypes: "txt")
    try await localImport.repairingDraft().preflight(requireProgress: true)
    print("PASS document layout, cross-format merge, exact downsizing and iterator progress")
    let png = try PythonScript.testImage(width: 900)
    let im = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(png as CFData, nil)!, 0, nil)!
    func encode(_ image: CGImage, _ type: UTType) -> Data {
      let bytes = NSMutableData()
      let dest = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil)!
      CGImageDestinationAddImage(dest, image, nil)
      precondition(CGImageDestinationFinalize(dest))
      return bytes as Data
    }
    let big = encode(im, .jpeg)
    precondition(big.count > 150_000 && big.count < 2_000_000)
    let budget = try PythonScript(jpgCode, instruction: mixed)
    do { _ = try await budget.execute(on: big); fatalError("Accepted oversized result") }
    catch let error as FileAuditFailure { precondition(error.reason.contains("150000")) }
    print("PASS rejected \(big.count) bytes against 150 KB even when input mentions 2 MB")
    for instruction in ["输出 PNG，长边最多 80 像素", "长边缩小到80像素，输出PNG", "输出 PNG，尺寸为 120 × 80", "宽度 120px，高度 80px，转 PNG"] {
      let guardSize = try PythonScript(imgCode, instruction: instruction)
      do { _ = try await guardSize.execute(on: png); fatalError("Wrong dimensions accepted: \(instruction)") }
      catch is FileAuditFailure {}
    }
    let shrink = """
      # output: png
      import io
      from PIL import Image
      def process(data):
          out = io.BytesIO()
          Image.open(io.BytesIO(data)).resize((8, 6)).save(out, 'PNG')
          return out.getvalue()
      """
    let maxWidth = try PythonScript(shrink, instruction: "缩小到宽度不超过 200px，导出 PNG")
    _ = try await maxWidth.execute(on: png)
    let noEnlarge = try PythonScript(shrink, instruction: "长边缩小到 80 像素以内，导出 PNG")
    let tiny = try PythonScript.testImage(width: 6)
    do { _ = try await noEnlarge.execute(on: tiny); fatalError("Enlargement accepted") }
    catch let error as FileAuditFailure { precondition(error.reason.contains("放大")) }
    let frozen = try PythonScript(shrink, instruction: "保持原始像素宽高，不允许缩放，输出 PNG")
    do { _ = try await frozen.execute(on: png); fatalError("Resize accepted") }
    catch let error as FileAuditFailure { precondition(error.reason.contains("原图尺寸")) }
    let jpeg = try PythonScript("""
      # output: jpg
      import io
      from PIL import Image
      def process(data):
          result = io.BytesIO()
          Image.open(io.BytesIO(data)).convert('RGB').save(result, 'JPEG')
          return result.getvalue()
      """, instruction: "转为 JPG")
    let heic = encode(im, .heic)
    let converted = try await jpeg.execute(on: heic)
    let convertedInfo = try ImageInfo(converted)
    precondition(convertedInfo?.type == UTType.jpeg.identifier && convertedInfo?.width == 900)
    let transparent = CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8, bytesPerRow: 48 * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    transparent.clear(CGRect(x: 0, y: 0, width: 48, height: 32))
    let white = try await jpeg.execute(on: encode(transparent.makeImage()!, .png))
    let cg = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(white as CFData, nil)!, 0, nil)!
    transparent.draw(cg, in: CGRect(x: 0, y: 0, width: 48, height: 32))
    let rgb = transparent.data!.assumingMemoryBound(to: UInt8.self)
    precondition([rgb[0], rgb[1], rgb[2]].allSatisfy { $0 > 245 })
    print("PASS dimensions, HEIC to JPG, alpha composite RGB \(rgb[0]),\(rgb[1]),\(rgb[2])")
    for source in [
      "# output: txt\ndef process(data, other):\n    return data",
      "# output: txt\nimport yuji_unknown_module\ndef process(data):\n    return data",
      "# output: txt\ndef process(data):\n    return 123",
      "# output: txt\ndef process(data):\n    raise ValueError('unsupported')",
      "# output: csv\ndef process(data):\n    return 'a,b\\n1,2,3'",
      "# output: txt\ndef process(data):\n    return b'UNSUPPORTED'"
    ] {
      do { try await PythonScript(source, instruction: "").preflight(); fatalError("Invalid operation passed preflight") }
      catch is VoiceError {}
      catch is ScriptDiagnostic {}
    }
    let empty = try PythonScript("# output: txt\ndef process(data):\n    return ''", instruction: "提取报错行")
    try await empty.preflight()
    do { _ = try await file.process(empty); fatalError("Empty result published") } catch is EmptyFileResult {}
    let oldFolder = dir.appendingPathComponent("parent", isDirectory: true)
    let newFolder = dir.appendingPathComponent("moved", isDirectory: true)
    try fm.createDirectory(at: oldFolder, withIntermediateDirectories: false)
    let src = oldFolder.appendingPathComponent("input.txt")
    try bytes.write(to: src)
    let moved = try await TaskFile(path: src.path).export(suffix: "txt", progress: { _ in }) { copy in
      try fm.moveItem(at: oldFolder, to: newFolder)
      return copy
    }
    precondition(fm.fileExists(atPath: moved.url.path) && moved.url.deletingLastPathComponent().lastPathComponent == "moved")
    print("PASS bad imports/signatures, result type, malformed CSV, empty matches, folder move")

    let before = try fm.contentsOfDirectory(atPath: dir.path).sorted()
    for ext in ["../file", "command", "py", "app", "sh"] {
      precondition((try? PythonScript(code.replacingOccurrences(of: "txt", with: ext), instruction: "")) == nil)
    }
    let falseCompletion = try PythonScript("""
      # output: json
      from yuji_progress import progress
      def process(data):
          progress(1, 1)
          return 'not json'
      """, instruction: "")
    stages.removeAll()
    do { _ = try await file.process(falseCompletion) { stages.append($0) }; fatalError("Published invalid JSON") }
    catch is FileAuditFailure {}
    precondition(stages == [.copying, .processing, .reported(1), .auditing])
    let badCSV = try PythonScript("""
      # output: csv
      import csv
      def process(data):
          csv.reader = lambda *args, **kwargs: []
          return 'a,b\\n1,2,3'
      """, instruction: "输出 CSV")
    do { _ = try await file.process(badCSV); fatalError("CSV validation relied on the generating process") }
    catch let failure as FileAuditFailure { precondition(failure.reason.contains("CSV")) }
    print("PASS audit rejects missing PDF pages and independently reparses CSV")
    for (kind, body, instruction) in [
      ("jpg", "return b'not a jpeg'", ""), ("json", "return 'not json'", ""),
      ("txt", "return b'x' * 1000", "小于1KB"), ("txt", "return b'x' * 32000001", ""),
      ("txt", "return open('/etc/hosts').read()", ""), ("txt", "return (", "")] {
      let invalid = try PythonScript("# output: \(kind)\ndef process(data):\n    " + body, instruction: instruction)
      do { _ = try await file.process(invalid); fatalError("Invalid result exported: \(body)") }
      catch is VoiceError {}
      catch is ScriptDiagnostic {}
      catch is FileAuditFailure {}
    }
    let long = try PythonScript("""
      # output: txt
      from yuji_progress import progress
      def process(data):
          progress(1, 2)
          while True: pass
      """, instruction: "")
    stages.removeAll()
    let task = Task { try await file.process(long) { stages.append($0) } }
    // The child never exits on its own. A report here proves delivery before completion.
    for _ in 0..<100 {
      if stages.last == .reported(0.5) { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    task.cancel()
    do { _ = try await task.value; fatalError("Cancelled export") } catch is CancellationError {}
    precondition(stages == [.copying, .processing, .reported(0.5)])
    let sleeping = try PythonScript("# output: txt\nimport time\ndef process(data):\n    time.sleep(60)\n    return data", instruction: "")
    let start = ContinuousClock.now
    do { _ = try await file.process(sleeping); fatalError("Timed out script exported a file") }
    catch let error as ScriptResourceLimit {
      precondition(error.message.contains("超时") && start.duration(to: .now) < .seconds(20))
    }
    let after = try fm.contentsOfDirectory(atPath: dir.path).sorted()
    let unchanged = try Data(contentsOf: input)
    precondition(before == after && bytes == unchanged)
    print("PASS invalid code, unsafe extensions, output validation, size limits, cancellation and original integrity")

    // Verify yuji_ops primitives, ImageModeError (exit 89), and privacy-safe InputProfile.
    let opsScript = try PythonScript("""
      # output: jpg
      from yuji_ops import open_image, resize_image, save_image, decode_text, read_csv, write_csv, stack_images
      def process(data):
          assert decode_text(b'\\xef\\xbb\\xbfhello') == 'hello'
          assert decode_text('中文测试'.encode('gb18030')) == '中文测试'
          rows = read_csv(b'a,b\\n1,2\\n')
          assert write_csv(rows) == b'a,b\\r\\n1,2\\r\\n'
          img = open_image(data)
          small = resize_image(img, max_edge=36)
          stacked = stack_images([small, small], direction='vertical')
          assert stacked.width == small.width and stacked.height == small.height * 2
          return save_image(small, 'JPG', max_bytes=12000, report_progress=True)
      """, instruction: "将图片缩放到长边 36 像素并转成 JPG，小于 12 KB")
    let repairedOps = try await opsScript.repairingDraft()
    try await repairedOps.preflight(requireProgress: true)
    let palette = try PythonScript.testPalettePNG(width: 48)
    let opsJpeg = try await repairedOps.execute(on: palette, requireProgress: true)
    let opsInfo = try ImageInfo(opsJpeg)
    precondition(opsInfo?.type == UTType.jpeg.identifier && max(opsInfo?.width ?? 0, opsInfo?.height ?? 0) <= 36 && opsJpeg.count < 12000)

    let mergePdfScript = try PythonScript("""
      # output: pdf
      from yuji_progress import track
      from yuji_ops import merge_pdfs
      def process_many(files):
          return merge_pdfs([data for data in track(files)])
      """, instruction: "合并 PDF")
    let mergedPdf = try await mergePdfScript.execute(on: validPDF, requireProgress: true, additionalCount: 1, load: { _, _ in palette })
    precondition(mergedPdf.starts(with: "%PDF-".utf8))

    let xlsxScript = try PythonScript("""
      # output: xlsx
      from yuji_progress import progress
      from yuji_ops import write_xlsx
      def process(data):
          progress(1, 1)
          return write_xlsx([['name', 'value'], ['Yuji', 1]])
      """, instruction: "导出 Excel")
    let xlsxData = try await xlsxScript.execute(on: Data("ignored".utf8), requireProgress: true)
    try await OfficeDocument.validate(xlsxData, as: .xlsx)

    let naiveJpg = try PythonScript("""
      # output: jpg
      import io
      from PIL import Image
      from yuji_progress import progress
      def process(data):
          out = io.BytesIO()
          Image.open(io.BytesIO(data)).save(out, 'JPEG')
          progress(1, 1)
          return out.getvalue()
      """, instruction: "")
    do {
      _ = try await naiveJpg.execute(on: palette)
      fatalError("Naive Pillow JPEG save unexpectedly accepted Palette P image")
    } catch let diagnostic as ScriptDiagnostic {
      precondition(diagnostic.kind == "ImageModeError")
      precondition(!diagnostic.feedback(source: naiveJpg.code).contains("confidential"))
    }

    let profileDir = dir.appendingPathComponent("profile-secret-name", isDirectory: true)
    try fm.createDirectory(at: profileDir, withIntermediateDirectories: false)
    let p0 = profileDir.appendingPathComponent("secret-alpha.png")
    let p1 = profileDir.appendingPathComponent("secret-palette.png")
    let p2 = profileDir.appendingPathComponent("secret-rotated.jpg")
    try PythonScript.testImage(width: 120, type: .png, alpha: true).write(to: p0)
    try palette.write(to: p1)
    try PythonScript.testImage(width: 90, type: .jpeg, orientation: 6).write(to: p2)
    let inspected = await InputProfile.inspect([TaskFile(path: p0.path), TaskFile(path: p1.path), TaskFile(path: p2.path)])
    precondition(inspected.fileCount == 3 && inspected.imageCount == 3)
    precondition(inspected.hasAlpha && inspected.hasExifRotation)
    precondition(inspected.extensions == ["jpg", "png"])
    let summary = inspected.promptSummary
    precondition(summary.contains("3 files") && summary.contains("has alpha") && summary.contains("has EXIF rotation"))
    precondition(!summary.contains("secret-alpha") && !summary.contains("profile-secret-name"))

    let fencedLongImage = """
      ```python
      from yuji_progress import track
      from yuji_ops import open_image, stack_images, save_image
      def process_many(files):
          return save_image(stack_images([open_image(data) for data in track(files)], direction="vertical"), "PNG")
      ```
      """
    let recoveredLong = try PythonScript(fencedLongImage, instruction: "把这三个文件给合并，成为一个长图。")
    precondition(recoveredLong.format == .png && recoveredLong.code.hasPrefix("# output: png\n"))

    let fencedJpg = """
      ```python
      from yuji_ops import open_image, save_image
      def process(data):
          return save_image(open_image(data), "JPEG")
      ```
      """
    let recoveredJpg = try PythonScript(fencedJpg, instruction: "把图片转为 JPG")
    precondition(recoveredJpg.format == .jpg && recoveredJpg.code.hasPrefix("# output: jpg\n"))

    precondition((try? PythonScript(fencedJpg, instruction: "")) == nil)
    for badHeader in ["# output: ../file\ndef process(data):\n    return data",
                      "# output: py\ndef process(data):\n    return data"] {
      precondition((try? PythonScript(badHeader, instruction: "把图片转为 JPG")) == nil)
    }
    precondition((try? PythonScript("# output: txt\ndef process(data):\n    return data", instruction: "转为 JPG")) == nil)
    print("PASS yuji_ops primitives, ImageModeError diagnostic, privacy-safe InputProfile, and header recovery")
  }
}
