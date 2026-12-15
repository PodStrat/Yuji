// Exercise the production interpreter with synthetic data. Only the model replies are scripted.
import Foundation

struct VoiceError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

@main @MainActor struct ScriptRepairChecks {
  static func main() async throws {
    let request = "把这三个文件给合并，成为一个长图。"
    for text in [request, "帮我把这三个文件合并成一个大的图片，把一个长图。", "把这些图片合成长图", "按顺序拼接成长图"] {
      let rules = try FileRequirements(text)
      precondition(rules.verticalStack && FileScriptLoop.combines(text), text)
    }
    for text in ["先裁剪再合成长图", "横向拼接长图", "把长图缩小", "长图加水印", "不要合并成长图", "合并成 PDF"] {
      let rules = try FileRequirements(text)
      precondition(!rules.verticalStack, text)
    }
    let bad = """
      # output: png
      from yuji_progress import track
      from PIL import Image
      def process_many(files):
          images = []
          for data in track(files, description="Merging images"):
              try:
                  images.append(ImageOps.exif_transpose(Image.open(io.BytesIO(data))).convert('RGB'))
              except Exception:
                  return b'UNSUPPORTED'
          width = max(im.width for im in images)
          result = Image.new('RGB', (width, sum(im.height for im in images)), 'white')
          y = 0
          for im in images:
              result.paste(im, ((width - im.width) // 2, y))
              y += im.height
          out = io.BytesIO()
          result.save(out, 'PNG')
          return out.getvalue()
      """
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("YujiRepair-\(UUID())")
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    let files = try [120, 240, 180].enumerated().map { index, width -> TaskFile in
      let url = dir.appendingPathComponent("image-\(index).png")
      let colors: [UInt32] = [0xff0000ff, 0xff00ff00, 0xffff0000]
      try PythonScript.testImage(width: width, color: colors[index]).write(to: url)
      return TaskFile(path: url.path)
    }
    var attempts = [Int]()
    let stack = await FileBatch.run(files: files, instruction: request, generate: { _ in bad },
                                    attempt: { n, _ in attempts.append(n) })
    guard let script = stack.program?.code, let url = stack.outputs.first?.url,
      let image = try ImageInfo(Data(contentsOf: url)) else { fatalError(stack.historySummary) }
    precondition(stack.successful && attempts == [1] && stack.repairedDraft && stack.outputs.count == 1)
    precondition(!script.contains("description=") && script.contains("import ImageOps") && script.contains("import io"))
    precondition(image.width == 240 && image.height == 360 && stack.auditChecks["分段画面和顺序"] == 1)
    print("PASS corrected progress call and missing imports without a second model call")

    for wrong in [
      bad.replacingOccurrences(of: "width = max(im.width for im in images)", with: "width = images[0].width"),
      bad.replacingOccurrences(of: "for im in images:", with: "for im in reversed(images):"),
      bad.replacingOccurrences(of: "result.paste(im, ((width - im.width) // 2, y))",
                               with: "result.paste(im.resize((width, im.height)), (0, y))"),
    ] {
      let fixed = try await FileScriptLoop.prepare(instruction: request, many: true, generate: { feedback in
        if feedback.isEmpty { return wrong }
        precondition(feedback.contains("长图") || feedback.contains("窄图"))
        return bad
      })
      precondition(fixed.script.code == script && fixed.repairedDraft)
    }
    print("PASS cropped, out-of-order and stretched image stacks fail preflight and are corrected")

    let good = """
      # output: txt
      from yuji_progress import progress
      def process(data):
          progress(1, 1)
          return data.upper()
      """
    let input = Data("confidential-753".utf8)
    for (broken, kind) in [
      ("return unknown_function(data)", "NameError"),
      ("return data + 1", "TypeError"),
      ("return data.unknown_attribute", "AttributeError"),
      ("return data +", "SyntaxError"),
      ("return 1 // 0", "ZeroDivisionError"),
      ("raise ValueError(data.decode()) if data.startswith(b'conf') else ValueError('test')", "ValueError"),
      ("return data.upper() if not data.startswith(b'conf') else int(data)", "ValueError"),
    ] {
      let source = good.replacingOccurrences(of: "return data.upper()", with: broken)
      let fixed = try await FileScriptLoop.prepare(instruction: "转大写", many: false, generate: { feedback in
        if feedback.isEmpty { return source }
        precondition(feedback.contains("\(kind) at line 5") && feedback.contains(broken), feedback)
        precondition(!feedback.contains("confidential-753") && !feedback.contains("Traceback"))
        return good
      }, trial: { code in
        try await code.run(on: input, load: { _, _ in fatalError() })
      })
      precondition(fixed.script.code == good && fixed.output?.data == Data("CONFIDENTIAL-753".utf8))
    }
    print("PASS runtime and syntax line diagnostics, successful real-input repair, no exception values exposed")

    let single = """
      # output: txt
      def process(data):
          return data.decode('utf-8').upper().encode('utf-8')
      """
    let completed = try await FileScriptLoop.prepare(instruction: "转大写", many: false,
      generate: { _ in single })
    precondition(completed.script.code.contains("from yuji_progress import progress") &&
      completed.script.code.contains("progress(1, 1)"))
    var events: [TaskFile.Stage] = []
    let value = try await completed.script.execute(on: input, requireProgress: true, progress: { events.append($0) })
    precondition(value == Data("CONFIDENTIAL-753".utf8) && events == [.reported(1), .auditing])
    let missing = good.replacingOccurrences(of: "from yuji_progress import progress\n", with: "")
    let imported = try await FileScriptLoop.prepare(instruction: "转大写", many: false,
      generate: { _ in missing })
    precondition(imported.script.code.contains("from yuji_progress import progress"))
    let nested = """
      # output: txt
      from yuji_progress import progress, track
      def process(data):
          def convert(value):
              return value.upper()
          try:
              if not data: return b''
              return convert(data)
          except Exception:
              return 'UNSUPPORTED'
      """
    let covered = try await FileScriptLoop.prepare(instruction: "转大写", many: false,
      generate: { _ in nested })
    precondition(covered.script.code.contains("raise") && covered.script.code.contains("return value.upper()"))
    let nestedOutput = try await covered.script.execute(on: input, requireProgress: true)
    precondition(nestedOutput == value)
    print("PASS missing progress import and completion after a one-step transform")

    let untouched = """
      # output: txt
      from yuji_progress import track
      def process(data):
          def track(items, description): return items
          return b''.join(track([data], description='local'))
      """
    let original = try await PythonSandbox.repair(untouched)
    precondition(original == untouched)
    let dynamic = good.replacingOccurrences(of: "progress(1, 1)", with: "progress(1, 1, label=compute())")
    let after = try await PythonSandbox.repair(dynamic)
    precondition(dynamic == after)
    let unsafe = good.replacingOccurrences(of: "return data.upper()", with: "return unexpected_module.run(data)")
    let unchanged = try await PythonSandbox.repair(unsafe)
    precondition(unsafe == unchanged)
    print("PASS shadowed helpers, computed options and unknown modules are not auto-edited")

    let jpgAndAntialias = """
      # output: jpg
      import io
      from PIL import Image
      def process(data):
          img = open_image(data)
          resize_image(img, max_edge=24)
          buf = io.BytesIO()
          img.resize((24, 16), Image.ANTIALIAS).convert('RGB').save(buf, format='jpg')
          return buf.getvalue()
      """
    let autoOps = try await PythonScript(jpgAndAntialias, instruction: "转为 JPG").repairingDraft()
    precondition(autoOps.code.contains("from yuji_ops import") && autoOps.code.contains("open_image") && autoOps.code.contains("resize_image"))
    precondition(autoOps.code.contains("img = resize_image(img, max_edge=24)"))
    precondition(autoOps.code.contains("Image.Resampling.LANCZOS") && !autoOps.code.contains("ANTIALIAS"))
    precondition(autoOps.code.contains("'JPEG'") && !autoOps.code.contains("'jpg'"))
    precondition(autoOps.code.contains("from yuji_progress import progress"))
    try await autoOps.preflight(requireProgress: true)

    let shadowedImage = """
      # output: txt
      from yuji_progress import progress
      def process(data):
          class Image:
              ANTIALIAS = 1
          progress(1, 1)
          return str(Image.ANTIALIAS).encode()
      """
    let repairedShadowed = try await PythonSandbox.repair(shadowedImage)
    precondition(repairedShadowed == shadowedImage)

    let round1 = good.replacingOccurrences(of: "return data.upper()", with: "return unknown_one(data)")
    let round2 = good.replacingOccurrences(of: "return data.upper()", with: "return 1 // 0")
    @MainActor final class FeedbackLog {
      var entries: [String] = []
      func append(_ value: String) -> Int {
        entries.append(value)
        return entries.count
      }
    }
    let log = FeedbackLog()
    let ledgerRecovered = try await FileScriptLoop.prepare(instruction: "转大写", many: false, generate: { feedback in
      let count = await log.append(feedback)
      switch count {
      case 1: return round1
      case 2: return round2
      default: return good
      }
    }, trial: { code in
      try await code.run(on: input, load: { _, _ in fatalError() })
    })
    let seenFeedback = log.entries
    precondition(ledgerRecovered.script.code == good && seenFeedback.count == 3)
    precondition(seenFeedback[2].contains("Round 1") && seenFeedback[2].contains("NameError"))
    precondition(seenFeedback[2].contains("Round 2") && seenFeedback[2].contains("ZeroDivisionError"))
    precondition(!seenFeedback[2].contains("confidential-753"))
    print("PASS JPG/ANTIALIAS/yuji_ops AST repair, shadowed safety, and multi-round failure ledger")
  }
}
