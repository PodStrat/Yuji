import Foundation
import ImageIO
import UniformTypeIdentifiers
import CoreText

struct PythonScript: Sendable {
  enum Format: String, Sendable {
    case jpg, png, webp, txt, md, csv, json, pdf, xlsx, docx, pptx

    var imageType: UTType? {
      switch self {
      case .jpg: .jpeg
      case .png: .png
      case .webp: .webP
      default: nil
      }
    }
  }

  let code: String
  let format: Format
  let requirements: FileRequirements
  let combinesFiles: Bool
  private let instruction: String
  private let checkOrderedText: Bool
  private let checkPDFPages: Bool

  private let inputTypes: String

  init(_ source: String, instruction: String, inputTypes: String = "") throws {
    self.inputTypes = inputTypes
    var lines = source.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    if lines.count > 2,
      ["```python", "```py", "```"].contains(lines.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""),
      lines.last?.trimmingCharacters(in: .whitespaces) == "```" {
      lines.removeFirst()
      lines.removeLast()
      while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
      while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
    }
    var constraints = try FileRequirements(instruction)
    if !inputTypes.isEmpty {
      constraints.inputFormat = inputTypes.contains(",") ? nil : inputTypes
      constraints.textInput = inputTypes.components(separatedBy: ", ").allSatisfy {
        ["txt", "md", "json", "csv"].contains($0)
      }
    }
    let header = "# output:"
    let single = lines.contains { $0.hasPrefix("def process(") }
    let many = lines.contains { $0.hasPrefix("def process_many(") }
    guard source.utf8.count <= 24_000, !source.contains("\0"), single != many else {
      throw VoiceError("未能生成功能，请说明需要的输出格式")
    }
    let first = lines.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    let format: Format
    if first.hasPrefix(header) {
      let raw = String(first.dropFirst(header.count)).trimmingCharacters(in: .whitespaces)
      guard let parsed = Format(rawValue: raw) else {
        throw VoiceError("未能生成功能，请说明需要的输出格式")
      }
      format = parsed
    } else if let inferred = constraints.format ?? (constraints.verticalStack ? .png : nil) {
      format = inferred
      lines.insert("# output: \(inferred.rawValue)", at: 0)
    } else {
      throw VoiceError("首行必须写明输出格式注释，例如 # output: jpg（不要使用 Markdown 代码块）。未能生成功能，请说明需要的输出格式")
    }
    combinesFiles = many
    checkPDFPages = many && format == .pdf
      && instruction.range(of: #"(?i)提取|筛选|删除|移除|跳过|仅|只保留|拼成一页|extract|skip|remove|only"#,
                           options: .regularExpression) == nil
    checkOrderedText = many && (format == .txt || format == .md)
      && instruction.range(of: #"(?i)按(?:原|文件)?顺序|依次|in order"#, options: .regularExpression) != nil
      && instruction.range(of: #"(?i)筛选|提取|过滤|翻译|摘要|总结|extract|filter|translate|summari"#, options: .regularExpression) == nil
    self.format = format
    self.instruction = instruction
    code = lines.joined(separator: "\n")
    requirements = constraints
    try requirements.verifyFormat(format)
  }

  func preflight(requireProgress: Bool = false) async throws {
    try await checkSyntax(requireProgress: requireProgress)
    if combinesFiles && requirements.verticalStack {
      // Different widths, heights and colors expose first-image-only, stretch and ordering bugs.
      let samples = try [Self.testImage(width: 48, color: 0xff0000ff),
                         Self.testImage(width: 96, color: 0xff00ff00),
                         Self.testImage(width: 72, color: 0xffff0000)]
      _ = try await run(on: samples[0], sample: true, requireProgress: requireProgress,
                        additionalCount: 2, load: { index, _ in samples[index + 1] })
      return
    }
    if inputTypes.contains(", ") {
      var samples: [Data] = []
      for type in inputTypes.components(separatedBy: ", ") {
        var source = requirements
        source.inputFormat = type
        if let sample = try await OfficeDocument.fixture(for: source, code: code) {
          samples.append(sample)
        } else {
          switch type {
          case "pdf": samples.append(try Self.testPDF())
          case "json": samples.append(Data(#"[{"name":"Alice","value":12}]"#.utf8))
          case "txt", "md", "csv": samples.append(Data("name,value\nAlice,12\n".utf8))
          case "jpg", "jpeg": samples.append(try Self.testImage(width: 48, type: .jpeg))
          case "heic", "heif": samples.append(try Self.testImage(width: 48, type: .heic))
          case "png": samples.append(try Self.testImage(width: 48, type: .png, alpha: true))
          default: samples.append(try Self.testImage(width: 48))
          }
        }
      }
      if combinesFiles {
        _ = try await run(on: samples[0], sample: true, requireProgress: requireProgress,
          additionalCount: samples.count - 1, load: { index, _ in samples[index + 1] })
      } else {
        for sample in samples { try await test(sample, requireProgress: requireProgress) }
        if format == .jpg && inputTypes.components(separatedBy: ", ").contains("png") {
          try await test(Self.testPalettePNG(width: 48), requireProgress: requireProgress)
        }
      }
      return
    }
    if let sample = try await OfficeDocument.fixture(for: requirements, code: code) {
      try await test(sample, requireProgress: requireProgress)
      return
    }
    if requirements.inputFormat == "pdf" || (requirements.inputFormat == nil && code.contains("pypdf") && !code.contains("Image.open")) {
      try await test(Self.testPDF(), requireProgress: requireProgress)
    } else if code.contains("import qrcode") || code.contains("from qrcode") {
      try await test(Data("https://example.com".utf8), requireProgress: requireProgress)
    } else if !requirements.textInput && (format.imageType != nil || format == .pdf ||
      ["png", "jpg", "jpeg", "webp", "heic", "heif", "avif", "bmp", "tif", "tiff", "gif"].contains(requirements.inputFormat ?? "")) {
      // An explicit fixed size may legitimately be impossible on a large noisy input.
      let dimensions = requirements.keepDimensions || requirements.width != nil || requirements.height != nil
      var size = 48
      if requirements.shrinkOnly {
        let exactWidth = requirements.widthIsMaximum ? 0 : requirements.width ?? 0
        let exactHeight = requirements.heightIsMaximum ? 0 : requirements.height ?? 0
        size = max(size, exactWidth, (exactHeight * 3 + 1) / 2)
        // Avoid allocating oversized synthetic images. The real copy is still audited.
        if size > 4096 { return }
      }
      for width in dimensions || requirements.byteLimit == nil ? [size] : [48, 1800] {
        try await test(Self.testImage(width: width), requireProgress: requireProgress)
      }
      if !combinesFiles && format.imageType != nil && size <= 64 {
        try await test(Self.testImage(width: size, type: .png, alpha: true), requireProgress: requireProgress)
        if format == .jpg || requirements.inputFormat == "png" || requirements.inputFormat == nil {
          try await test(Self.testPalettePNG(width: size), requireProgress: requireProgress)
        }
        if requirements.width == nil && requirements.height == nil {
          try await test(Self.testImage(width: size, type: .jpeg, orientation: 6), requireProgress: requireProgress)
        }
      }
    } else if requirements.inputFormat == nil || requirements.textInput {
      let fixture: String
      switch requirements.inputFormat {
      case "json": fixture = #"[{"name":"Alice","value":12}]"#
      case "csv": fixture = "name,value\nAlice,12\n"
      default: fixture = "Alpha\n张三\nalpha\n\n张三\n"
      }
      do { try await test(Data(fixture.utf8), requireProgress: requireProgress) }
      catch is EmptyFileResult { /* A filter can correctly match no lines. */ }
      catch let diagnostic as ScriptDiagnostic where ["KeyError", "IndexError"].contains(diagnostic.kind)
        && ["csv", "json"].contains(requirements.inputFormat ?? "") {
        // A synthetic row can lack the user's actual columns.
      }
    }
  }

  static func testPDF() throws -> Data {
    let data = NSMutableData()
    var page = CGRect(x: 0, y: 0, width: 320, height: 240)
    guard let consumer = CGDataConsumer(data: data),
      let context = CGContext(consumer: consumer, mediaBox: &page, nil) else {
      throw VoiceError("无法准备 PDF 测试文档")
    }
    for _ in 0..<2 {
      context.beginPDFPage(nil)
      context.textPosition = CGPoint(x: 20, y: 80)
      let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
      let sample = NSAttributedString(string: "Yuji PDF sample",
        attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
      CTLineDraw(CTLineCreateWithAttributedString(sample), context)
      context.endPDFPage()
    }
    context.closePDF()
    return data as Data
  }

  private static func pdfPages(_ bytes: Data) throws -> Int {
    guard bytes.starts(with: "%PDF-".utf8), let provider = CGDataProvider(data: bytes as CFData),
      let document = CGPDFDocument(provider), document.isUnlocked, document.numberOfPages > 0,
      document.page(at: 1) != nil else { throw VoiceError("PDF 无法读取或已加密，未保存文件") }
    return document.numberOfPages
  }

  private func test(_ sample: Data, requireProgress: Bool) async throws {
    if checkOrderedText, String(data: sample, encoding: .utf8) != nil, !sample.starts(with: "%PDF-".utf8),
      requirements.inputFormat == nil || requirements.inputFormat == "txt" || requirements.inputFormat == "md" {
      let output = try await run(on: Data("YujiAlpha71".utf8), sample: true, requireProgress: requireProgress,
        additionalCount: 1, load: { _, _ in Data("YujiBeta92".utf8) }).data
      let text = String(decoding: output, as: UTF8.self).lowercased()
      guard let first = text.range(of: "yujialpha71"), let second = text.range(of: "yujibeta92"),
        first.upperBound <= second.lowerBound else {
        throw VoiceError("试运行没有按顺序保留两份文本，请处理所有输入文件")
      }
      return
    }
    _ = try await run(on: sample, sample: true, requireProgress: requireProgress, additionalCount: combinesFiles ? 1 : 0,
                          load: { _, _ in sample })
  }

  // Test both branches of size-sensitive generated code without exposing any personal image.
  static func testImage(width: Int, color: UInt32? = nil, type: UTType = .png, alpha: Bool = false,
    orientation: Int = 1
  ) throws -> Data {
    let height = max(2, width * 2 / 3)
    let data = NSMutableData()
    let bitmapInfo = alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: bitmapInfo),
      let pixels = context.data?.bindMemory(to: UInt32.self, capacity: width * height),
      let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
    else { throw VoiceError("无法准备脚本测试图片") }
    if alpha {
      context.clear(CGRect(x: 0, y: 0, width: width, height: height))
    }
    let marginX = alpha ? max(1, width / 8) : 0
    let marginY = alpha ? max(1, height / 8) : 0
    var seed: UInt32 = 42
    for y in marginY..<(height - marginY) {
      for x in marginX..<(width - marginX) {
        seed = seed &* 1664525 &+ 1013904223
        pixels[y * width + x] = color ?? (seed | 0xff000000)
      }
    }
    guard let image = context.makeImage() else { throw VoiceError("无法创建脚本测试图片") }
    let props: CFDictionary? = orientation == 1 ? nil : [kCGImagePropertyOrientation: orientation] as CFDictionary
    CGImageDestinationAddImage(output, image, props)
    guard CGImageDestinationFinalize(output) else { throw VoiceError("无法编码脚本测试图片") }
    return data as Data
  }

  // Deterministic indexed-color (Pillow mode "P") PNG for catching palette JPEG save bugs offline.
  static func testPalettePNG(width: Int = 48) throws -> Data {
    let height = max(2, width * 2 / 3)
    func crc32(_ bytes: Data) -> UInt32 {
      var crc: UInt32 = 0xffff_ffff
      for byte in bytes {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
          let mask = (crc & 1) != 0 ? UInt32(0xedb8_8320) : 0
          crc = (crc >> 1) ^ mask
        }
      }
      return crc ^ 0xffff_ffff
    }
    func appendBE(_ target: inout Data, _ value: UInt32) {
      var big = value.bigEndian
      withUnsafeBytes(of: &big) { target.append(contentsOf: $0) }
    }
    func chunk(_ kind: String, _ payload: Data) -> Data {
      var out = Data()
      appendBE(&out, UInt32(payload.count))
      let body = Data(kind.utf8) + payload
      out.append(body)
      appendBE(&out, crc32(body))
      return out
    }
    var ihdr = Data()
    appendBE(&ihdr, UInt32(width))
    appendBE(&ihdr, UInt32(height))
    ihdr.append(contentsOf: [8, 3, 0, 0, 0]) // 8-bit indexed color, zlib, standard filter, non-interlaced
    let plte = Data([0, 0, 0, 255, 255, 255, 220, 40, 40])
    var raw = Data(capacity: height * (width + 1))
    for y in 0..<height {
      raw.append(0)
      for x in 0..<width {
        raw.append(UInt8(((x / 4) + (y / 4)) % 3))
      }
    }
    var zlib = Data([0x78, 0x01])
    var offset = 0
    while offset < raw.count {
      let len = min(65_535, raw.count - offset)
      let isFinal: UInt8 = (offset + len == raw.count) ? 1 : 0
      zlib.append(isFinal)
      let u16 = UInt16(len)
      let nlen = ~u16
      zlib.append(UInt8(u16 & 0xff))
      zlib.append(UInt8((u16 >> 8) & 0xff))
      zlib.append(UInt8(nlen & 0xff))
      zlib.append(UInt8((nlen >> 8) & 0xff))
      zlib.append(raw[offset..<(offset + len)])
      offset += len
    }
    var s1: UInt32 = 1, s2: UInt32 = 0
    for byte in raw {
      s1 = (s1 + UInt32(byte)) % 65_521
      s2 = (s2 + s1) % 65_521
    }
    appendBE(&zlib, (s2 << 16) | s1)
    var png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
    png.append(chunk("IHDR", ihdr))
    png.append(chunk("PLTE", plte))
    png.append(chunk("IDAT", zlib))
    png.append(chunk("IEND", Data()))
    return png
  }

  func checkSyntax(requireProgress: Bool = false) async throws {
    _ = try await PythonSandbox.run(code, input: nil, requireProgress: requireProgress, many: combinesFiles)
  }

  func repairingDraft() async throws -> PythonScript {
    let fixed = try await PythonSandbox.repair(code)
    return fixed == code ? self : try PythonScript(fixed, instruction: instruction, inputTypes: inputTypes)
  }

  func execute(on copy: Data, requireProgress: Bool = false, additionalCount: Int = 0,
    load: (Int, Int) throws -> Data = { _, _ in throw VoiceError("缺少合并文件") },
    progress: TaskFile.Progress = { _ in }
  ) async throws -> Data {
    try await run(on: copy, requireProgress: requireProgress, additionalCount: additionalCount,
                  load: load, progress: progress).data
  }

  func run(on copy: Data, sample: Bool = false, requireProgress: Bool = false, additionalCount: Int = 0,
    load: (Int, Int) throws -> Data, progress: TaskFile.Progress = { _ in }
  ) async throws -> AuditedFile {
    let source = try ImageInfo(copy)
    func normalized(_ bytes: Data, _ image: ImageInfo?) throws -> Data {
      if requirements.textInput && image != nil { throw VoiceError("这次操作需要文字文件，请重新选择") }
      let flatten = image?.alpha == true && format == .jpg && requirements.whiteBackground
      var normalizedTypes: Set<String> = [UTType.heic.identifier, UTType.heif.identifier]
      if let avif = UTType("public.avif")?.identifier { normalizedTypes.insert(avif) }
      if let image, flatten || normalizedTypes.contains(image.type) {
        return try image.normalizedPNG(flatten: flatten)
      }
      return bytes
    }
    var payload = Data()
    var textRanges: [Range<Int>] = []
    var expectedPages: Int? = 0
    var stack = combinesFiles && requirements.verticalStack ? ImageResultAudit.VerticalStack() : nil
    if combinesFiles {
      guard additionalCount > 0 else { throw VoiceError("合并操作需要选择至少两个文件") }
      // Pass only length-prefixed bytes. Never send Finder paths or allow the script to open files.
      let limit = 100_000_000
      for index in 0...additionalCount {
        try Task.checkCancellation()
        let bytes = index == 0 ? copy : try load(index - 1, limit - payload.count)
        let image = try index == 0 ? source : ImageInfo(bytes)
        try stack?.append(image)
        if checkPDFPages, let count = expectedPages {
          if image != nil { expectedPages = count + 1 }
          else if bytes.starts(with: "%PDF-".utf8) { expectedPages = count + (try Self.pdfPages(bytes)) }
          else { expectedPages = nil }
        }
        let part = try normalized(bytes, image)
        guard part.count <= limit - payload.count - 4 else { throw VoiceError("合并的文件合计不能超过 100 MB") }
        var size = UInt32(part.count).bigEndian
        withUnsafeBytes(of: &size) { payload.append(contentsOf: $0) }
        if !sample && (format == .txt || format == .md) {
          textRanges.append(payload.endIndex..<(payload.endIndex + part.count))
        }
        payload.append(part)
      }
    } else {
      payload = try normalized(copy, source)
    }
    try Task.checkCancellation()
    let data = try await PythonSandbox.run(code, input: payload, csv: sample && format == .csv,
      requireProgress: requireProgress, many: combinesFiles, progress: progress)
    try Task.checkCancellation()
    if !sample { await progress(.auditing) }
    try Task.checkCancellation()
    do {
      return try await audit(data, copy: copy, source: source, sample: sample, expectedPages: expectedPages, stack: stack,
                            textInputs: combinesFiles ? textRanges.map { payload[$0] } : [copy])
    } catch let failure as FileAuditFailure where sample {
      throw VoiceError("试运行未通过，" + failure.reason)
    } catch let error as VoiceError where !sample {
      // Count invalid results separately from unreadable inputs and runtime errors in a batch.
      throw FileAuditFailure(error.message)
    }
  }

  private func audit(_ data: Data, copy: Data, source: ImageInfo?, sample: Bool,
    expectedPages: Int?, stack: ImageResultAudit.VerticalStack?, textInputs: [Data.SubSequence]
  ) async throws -> AuditedFile {
    var checks: [String] = []
    if data.isEmpty {
      if [.txt, .md, .csv].contains(format) { throw EmptyFileResult() }
      throw VoiceError("没有生成内容，未保存文件")
    }
    if let limit = requirements.byteLimit {
      guard data.count < limit else { throw VoiceError("结果为 \(data.count) 字节，未低于 \(limit) 字节，未保存") }
      checks.append("文件大小上限")
    }
    if OfficeDocument.isOffice(format) {
      checks += try await OfficeDocument.validate(data, as: format, instruction: instruction,
                                                  input: sample || combinesFiles ? nil : copy)
    } else if format == .pdf {
      let pages = try Self.pdfPages(data)
      if checkPDFPages, let expectedPages {
        guard pages == expectedPages else { throw FileAuditFailure("合并后的 PDF 页数不符，未保存文件", dimension: "合并页数") }
        checks.append("合并前后总页数")
      }
    } else if let type = format.imageType {
      checks += try FileResultAudit.image(data, type: type, instruction: sample || combinesFiles ? nil : instruction,
                                          requirements: requirements, source: source, inputBytes: copy.count, stack: stack)
    } else {
      checks += try await FileResultAudit.text(data, format: format, instruction: sample ? nil : instruction,
                                               inputs: textInputs)
    }
    try Task.checkCancellation()
    return AuditedFile(data: data, checks: checks)
  }
}

/// The child supplies only a status and a bounded line number. All prose comes from the host.
struct ScriptDiagnostic: LocalizedError {
  let kind: String
  let line: Int?
  let hint: String

  var errorDescription: String? {
    let location = line.map { "第\($0)行 " } ?? ""
    return "\(location)\(kind)，\(hint)"
  }

  func feedback(source: String) -> String {
    let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
    guard let line, (1...lines.count).contains(line) else { return localizedDescription }
    // This is the model's own source, never a traceback or a value from the input.
    let statement = lines[line - 1]
    var remedy = hint
    if kind == "TypeError" && (statement.contains("track(") || statement.contains("progress(")) {
      remedy = "Use track(items) or progress(done, total) with positional arguments only. Remove all extra options."
    } else if kind == "KeyError" && statement.localizedCaseInsensitiveContains(".save(")
      && statement.localizedCaseInsensitiveContains("jpg") {
      remedy = "Pillow requires format='JPEG' (not 'JPG'), or use yuji_ops.save_image(img, 'JPEG')."
    } else if kind == "AttributeError" && statement.contains("ANTIALIAS") {
      remedy = "Image.ANTIALIAS was removed in Pillow 10+. Use Image.Resampling.LANCZOS."
    }
    return "\(kind) at line \(line): \(statement.prefix(320))\n\(remedy)"
  }
}

struct ScriptResourceLimit: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

enum PythonSandbox {
  private static let launcher = "/usr/bin/sandbox-exec"
  private static let runtime = Bundle.main.bundleURL
    .appendingPathComponent("Contents/Helpers/YujiPython.app/Contents", isDirectory: true)
    .resolvingSymlinksInPath()
  private static let interpreter = runtime.appendingPathComponent("MacOS/YujiPython").path
  private static let resources = runtime.appendingPathComponent("Resources", isDirectory: true).path
  private static let outputLimit = 32_000_000
  // The response begins with one replaceable UInt32, then the existing length + bytes frame.
  // Positional reads and writes never move the result cursor or build an unbounded event queue.
  private static let progressSize = MemoryLayout<UInt32>.size
  static var available: Bool {
    FileManager.default.isExecutableFile(atPath: launcher)
      && FileManager.default.isExecutableFile(atPath: interpreter)
      && FileManager.default.isReadableFile(atPath: resources + "/lib/python313.zip")
  }

  // Fixed profile, no interpolation of instructions, model code, or Finder paths. The child
  // receives two anonymous descriptors and cannot create a file or fork another process.
  private static let profile = """
    (version 1)
    (deny default)
    (import "dyld-support.sb")
    (allow process-exec (literal (param "PY")))
    (allow file-read* file-map-executable (subpath (param "ROOT"))
      (subpath "/usr/lib") (subpath "/System/Library"))
    (allow file-read-metadata (literal "/dev/null") (literal "/dev/urandom"))
    (allow file-read-data (literal "/dev/urandom"))
    """

  private static let bootstrap = """
    import os, sys
    root = os.path.dirname(os.path.dirname(sys.executable))
    home = os.environ.pop("PYTHONHOME")
    if home != root + "/Resources" or sys.prefix != home:
        sys.exit(70)
    native = root + "/Frameworks"
    sys.path[:] = [home + "/lib/python313.zip", home + "/lib/office", native]
    import ast, contextlib, resource, PIL
    from yuji_repair import fail, repair
    PIL.__path__.append(native)
    for key, value in [(resource.RLIMIT_CORE, 0), (resource.RLIMIT_CPU, 10),
                       (resource.RLIMIT_FSIZE, \(outputLimit + 4 + progressSize)), (resource.RLIMIT_NOFILE, 32)]:
        resource.setrlimit(key, (value, value))
    try:
        os.stat('/etc/hosts')
    except PermissionError:
        pass
    else:
        sys.exit(70)
    stream = sys.stdin.buffer
    for _ in range(int(stream.readline())):
        from yuji_packages import mount
        name, length = stream.readline().decode("ascii").split()
        mount(name, stream.read(int(length)))
    size = int(stream.readline())
    source = stream.read(size).decode('utf-8')
    try:
        tree = ast.parse(source)
        if sys.argv[1] == 'repair':
            # No file bytes, imports from the draft, or generated statements in this pass.
            repaired = repair(source, tree).encode('utf-8')
            if len(repaired) > 24000:
                sys.exit(71)
            sys.stdout.buffer.write(repaired)
            sys.exit(0)
        if sys.argv[1] == 'imports':
            # This pass receives no user file bytes and executes no generated code.
            roots = set()
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    roots.update(alias.name.split('.')[0] for alias in node.names)
                elif isinstance(node, ast.ImportFrom) and not node.level and node.module:
                    roots.add(node.module.split('.')[0])
            sys.stdout.buffer.write(' '.join(sorted(roots)).encode())
            sys.exit(0)
        entry = sys.argv[3]
        functions = [node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name in ('process','process_many')]
        if len(functions) != 1 or functions[0].name != entry or len(functions[0].args.args) != 1 or functions[0].args.kwonlyargs:
            sys.exit(71)
        compiled = compile(tree, '<task>', 'exec')
    except SyntaxError as error:
        fail(82, error)
    except (ValueError, RecursionError):
        sys.exit(71)
    import importlib.util
    from PIL import Image
    Image.MAX_IMAGE_PIXELS = 64000000
    try:
        if sys.argv[1] == 'check':
            if sys.argv[2] == 'required':
                imported = {alias.name for node in tree.body
                            if isinstance(node, ast.ImportFrom) and node.module == 'yuji_progress' and not node.level
                            for alias in node.names if not alias.asname}
                called = {node.func.id for node in ast.walk(tree)
                          if isinstance(node, ast.Call) and isinstance(node.func, ast.Name)}
                if not (imported & called & {'progress', 'track'}):
                    sys.exit(81)
            for node in ast.walk(tree):
                modules = []
                if isinstance(node, ast.Import):
                    modules = [item.name for item in node.names]
                elif isinstance(node, ast.ImportFrom) and node.module:
                    modules = [node.module]
                for name in modules:
                    try:
                        if importlib.util.find_spec(name) is None:
                            fail(73, line=node.lineno)
                    except (ImportError, AttributeError, ValueError):
                        fail(73, line=node.lineno)
            sys.stdout.buffer.write(b'OK')
            sys.exit(0)
        if entry == 'process_many':
            payload = []
            while header := stream.read(4):
                length = int.from_bytes(header, 'big')
                if len(header) != 4 or length > 100000000:
                    sys.exit(71)
                chunk = stream.read(length)
                if len(chunk) != length:
                    sys.exit(71)
                payload.append(chunk)
        else:
            payload = stream.read()
        namespace = {'__name__': 'yuji_task'}
        with contextlib.redirect_stdout(sys.stderr):
            exec(compiled, namespace)
            result = namespace[entry](payload)
        if type(result) is str:
            result = result.encode('utf-8')
    except ImportError as error:
        fail(73, error)
    except UnicodeError as error:
        fail(74, error)
    except (Image.UnidentifiedImageError, Image.DecompressionBombError):
        sys.exit(75)
    except PermissionError:
        sys.exit(76)
    except OSError as error:
        msg = str(error).lower()
        if 'cannot write mode' in msg or 'cannot save' in msg:
            fail(89, error)
        if 'truncated' in msg or 'broken data' in msg or 'cannot identify' in msg:
            sys.exit(75)
        fail(90, error)
    except (KeyError, IndexError) as error:
        fail(77 if isinstance(error, KeyError) else 87, error)
    except ValueError as error:
        msg = str(error).lower()
        if 'closed file' in msg:
            fail(91, error)
        if 'unpack' in msg:
            fail(92, error)
        fail(80, error)
    except MemoryError:
        sys.exit(78)
    except TypeError as error:
        msg = str(error).lower()
        if 'keyword argument' in msg:
            fail(93, error)
        if 'bytes-like' in msg:
            fail(96, error)
        if any(k in msg for k in ('must be str', 'expected str', 'return strings', 'str, not bytes', 'bytes, not str')):
            fail(94, error)
        if 'not subscriptable' in msg or 'not iterable' in msg:
            fail(95, error)
        fail(83, error)
    except NameError as error:
        fail(84, error)
    except AttributeError as error:
        fail(85, error)
    except ZeroDivisionError as error:
        fail(86, error)
    except Exception as error:
        fail(88, error)
    if type(result) is not bytes or len(result) > \(outputLimit):
        sys.exit(72)
    if sys.argv[1] == 'csv' and result:
        import csv, io
        try:
            reader = csv.reader(io.StringIO(result.decode('utf-8-sig'), newline=''), strict=True)
            width = None
            for row in reader:
                if not row: continue
                if width is None: width = len(row)
                if len(row) != width: sys.exit(79)
        except (csv.Error, UnicodeError):
            sys.exit(79)
    sys.stdout.buffer.write(len(result).to_bytes(4, 'big') + result)
    """

  private static func anonymousFile() throws -> FileHandle {
    guard let file = tmpfile() else { throw VoiceError("无法准备文件副本") }
    defer { fclose(file) }
    let fd = fcntl(fileno(file), F_DUPFD_CLOEXEC, 3)
    guard fd >= 0 else { throw VoiceError("无法准备文件副本") }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  static func repair(_ code: String) async throws -> String {
    let data = try await invoke(code, input: nil, repairDraft: true)
    guard !data.isEmpty, data.count <= 24_000, let source = String(data: data, encoding: .utf8)
    else { throw VoiceError("未取得可验证的脚本") }
    return source
  }

  static func run(_ code: String, input: Data?, csv: Bool = false, requireProgress: Bool = false, many: Bool = false,
    manager: ScriptPackageManager? = nil,
    progress: TaskFile.Progress = { _ in }
  ) async throws -> Data {
    var wheels: [ScriptPackage: Data] = [:]
    let candidates = ScriptPackage.allCases.filter { code.contains($0.rawValue) }
    if !candidates.isEmpty {
      let owner: ScriptPackageManager
      if let manager { owner = manager } else { owner = await ScriptPackageManager.shared }
      var imports: Set<String>?
      for package in candidates {
        if await owner.status(package) == .bundled { continue }
        if let verified = await owner.verifiedData(package) {
          wheels[package] = verified
          continue
        }
        if imports == nil {
          let names = try await invoke(code, input: nil, inspectImports: true)
          imports = Set(String(decoding: names, as: UTF8.self).split(separator: " ").map(String.init))
        }
        if imports?.contains(package.rawValue) == true {
          wheels[package] = try await owner.require(package)
        }
      }
    }
    return try await invoke(code, input: input, csv: csv, requireProgress: requireProgress,
                            many: many, wheels: wheels, progress: progress)
  }

  // Test the pinned wheel inside the same restricted interpreter before making it available.
  static func probe(_ package: ScriptPackage, wheel: Data) async throws {
    let checks: String = switch package {
    case .pypdf:
      """
      from pypdf import PdfReader, PdfWriter
      writer = PdfWriter()
      writer.add_blank_page(width=72, height=72)
      writer.write(buf)
      assert len(PdfReader(buf).pages) == 1
      """
    case .qrcode:
      """
      import qrcode
      qrcode.make("Yuji").save(buf, format="PNG")
      assert buf.getvalue().startswith(b'\\x89PNG')
      """
    case .charsetNormalizer:
      """
      from charset_normalizer import from_bytes
      assert str(from_bytes(b'Yuji').best()) == 'Yuji'
      """
    }
    let source = "import io\nbuf = io.BytesIO()\n" + checks + "\ndef process(data): return b'OK'"
    let result = try await invoke(source, input: Data(), wheels: [package: wheel])
    guard result == Data("OK".utf8) else { throw ScriptPackageIssue("扩展试运行失败，未安装。") }
  }

  private static func invoke(_ code: String, input: Data?, csv: Bool = false, requireProgress: Bool = false,
    many: Bool = false, inspectImports: Bool = false, repairDraft: Bool = false, wheels: [ScriptPackage: Data] = [:],
    progress: TaskFile.Progress = { _ in }
  ) async throws -> Data {
    try Task.checkCancellation()
    guard FileManager.default.isExecutableFile(atPath: launcher) else {
      throw VoiceError("系统沙盒不可用，已停止运行")
    }
    guard available else {
      throw VoiceError("内置文件处理组件不完整，请重新安装语记")
    }
    let request = try anonymousFile()
    let response = try anonymousFile()
    defer { try? request.close(); try? response.close() }
    try response.write(contentsOf: Data(count: progressSize))
    try request.write(contentsOf: Data("\(wheels.count)\n".utf8))
    for (package, data) in wheels {
      try request.write(contentsOf: Data("\(package.rawValue) \(data.count)\n".utf8))
      try request.write(contentsOf: data)
    }
    try request.write(contentsOf: Data("\(code.utf8.count)\n\(code)".utf8))
    if let input { try request.write(contentsOf: input) }
    try request.seek(toOffset: 0)

    let child = Process()
    child.executableURL = URL(fileURLWithPath: launcher)
    let mode = repairDraft ? "repair" : inspectImports ? "imports" : input == nil ? "check" : (csv ? "csv" : "run")
    child.arguments = ["-D", "ROOT=" + runtime.path, "-D", "PY=" + interpreter, "-p", profile,
      interpreter, "-BsSP", "-c", bootstrap, mode,
      requireProgress ? "required" : "optional", many ? "process_many" : "process"]
    // Set only the sealed helper's library root. Disable site, user packages, cwd and bytecode writes.
    child.environment = ["PYTHONHOME": resources]
    child.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
    child.standardInput = request
    child.standardOutput = response
    child.standardError = FileHandle.nullDevice
    try child.run()
    defer {
      // Foundation observes termination asynchronously. Waiting on its run loop from a
      // cooperative worker can hang after the child has already exited on cancellation.
      if child.isRunning {
        kill(child.processIdentifier, SIGKILL)
      }
    }
    let deadline = ContinuousClock.now + .seconds(15)
    var lastProgress: UInt32 = 0
    func readProgress() async {
      var raw: UInt32 = 0
      guard input != nil, pread(response.fileDescriptor, &raw, progressSize, 0) == progressSize else { return }
      let value = UInt32(bigEndian: raw)
      guard value > lastProgress, value <= 1000 else { return }
      lastProgress = value
      await progress(.reported(Double(value) / 1000))
    }
    while child.isRunning {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw ScriptResourceLimit("处理超时，已停止") }
      var usage = proc_taskinfo()
      let count = Int32(MemoryLayout<proc_taskinfo>.size)
      if proc_pidinfo(child.processIdentifier, PROC_PIDTASKINFO, 0, &usage, count) == count,
        usage.pti_resident_size > 768_000_000 {
        throw ScriptResourceLimit("处理时内存占用过高，已停止")
      }
      await readProgress()
      try await Task.sleep(for: .milliseconds(25))
    }
    try Task.checkCancellation()
    guard child.terminationReason == .exit, child.terminationStatus == 0 else {
      if child.terminationReason == .uncaughtSignal {
        switch child.terminationStatus {
        case SIGXCPU, SIGKILL: throw ScriptResourceLimit("处理超时，请缩小文件或简化要求")
        case SIGXFSZ: throw VoiceError("结果超过 32 MB，未保存文件")
        default: throw VoiceError("处理异常中断，原文件未更改")
        }
      }
      func diagnostic(_ kind: String, _ hint: String) -> ScriptDiagnostic {
        var raw: UInt32 = 0
        let count = pread(response.fileDescriptor, &raw, 4, off_t(progressSize))
        let number = Int(UInt32(bigEndian: raw))
        let valid = count == 4 && number > 0 && number <= 24_000
          && number <= code.split(separator: "\n", omittingEmptySubsequences: false).count
        return ScriptDiagnostic(kind: kind, line: valid ? number : nil, hint: hint)
      }
      switch child.terminationStatus {
      case 70: throw VoiceError("沙盒检查失败，已停止运行")
      case 71: throw VoiceError("脚本需要唯一入口 \(many ? "def process_many(files):" : "def process(data):")")
      case 72: throw VoiceError("请将输出文件控制在 32 MB 以内")
      case 73: throw diagnostic("ImportError", "检查模块名及导入方式，只使用可用的组件")
      case 74: throw diagnostic("UnicodeError", "检查文字编码，二进制文件不能直接按 UTF-8 解码")
      case 75: throw VoiceError("无法识别图片，请检查格式、尺寸或文件是否损坏")
      case 76: throw VoiceError("操作超出了文件副本的范围，已停止")
      case 77, 87:
        throw diagnostic(child.terminationStatus == 77 ? "KeyError" : "IndexError",
          "检查表头、键名和索引范围，不要假定某行或字段存在")
      case 78: throw ScriptResourceLimit("处理时内存不足，请缩小文件")
      case 79: throw VoiceError("生成的 CSV 引号或列数有误，未保存")
      case 80: throw diagnostic("ValueError", "检查输入格式、数值范围和参数取值")
      case 81: throw VoiceError("脚本需要 from yuji_progress import progress 并调用 progress(done, total)")
      case 82: throw diagnostic("SyntaxError", "检查语法、缩进、引号和括号是否配对")
      case 83: throw diagnostic("TypeError", "检查参数名、数量和类型，区分 bytes、str 和文件流")
      case 84: throw diagnostic("NameError", "先导入需要的模块，检查变量是否已经定义")
      case 85: throw diagnostic("AttributeError", "检查对象类型及该类型支持的方法")
      case 86: throw diagnostic("ZeroDivisionError", "处理分母为零的情况")
      case 88: throw diagnostic("Exception", "检查此处操作和输入类型")
      case 89:
        throw diagnostic("ImageModeError", "目标图片格式不支持当前色彩或透明通道模式（如 RGBA/LA/P/CMYK）。建议用 yuji_ops.save_image(img, 'JPEG')，或先铺底并调用 .convert('RGB')")
      case 90:
        throw diagnostic("OSError", "图片编码或内存流读写失败，请检查输出格式名（如 'JPEG' 而非 'JPG'）、色彩模式以及 BytesIO 位置")
      case 91:
        throw diagnostic("ValueError", "内存流（BytesIO/StringIO）已关闭。请在 with 块内部调用 .getvalue()，或不使用 with 直接创建流")
      case 92:
        throw diagnostic("ValueError", "解包数量与每行字段数不匹配，请先检查 len(row) 再取值")
      case 93:
        throw diagnostic("TypeError", "传入了不支持的关键字参数（例如 csv.reader 不接受 newline，newline 应传给 io.StringIO；track/progress 不接受额外选项）")
      case 94:
        throw diagnostic("TypeError", "bytes 与 str 类型混用：处理文本或 CSV 前先调用 decode_text(data) 或 data.decode('utf-8-sig')，返回前再 .encode('utf-8')")
      case 95:
        throw diagnostic("TypeError", "对象不可迭代或不可下标访问（可能为 None 或生成器），请先检查类型或转为 list")
      case 96:
        throw diagnostic("TypeError", "期望 bytes 对象，但传入了其他类型（如 list、str 或 Image）。请确认传入的是单个文件的 bytes，而非 files 列表或 Image 对象")
      default: throw VoiceError("文件处理失败，请检查输入格式或重新生成功能")
      }
    }
    await readProgress()
    try response.seek(toOffset: UInt64(progressSize))
    let result = try response.read(upToCount: outputLimit + 5) ?? Data()
    if inspectImports || repairDraft { return result }
    if input == nil {
      guard result == Data("OK".utf8) else { throw VoiceError("功能验证未通过") }
      return result
    }
    let length = result.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    guard result.count >= 4, length <= outputLimit, length == result.count - 4 else {
      throw VoiceError("未收到完整的处理结果，未保存文件")
    }
    if requireProgress && length > 0 && lastProgress == 0 {
      throw VoiceError("试运行没有收到进度，请在处理数据后、返回结果前调用 progress(done, total)")
    }
    return Data(result.dropFirst(4))
  }
}

extension TaskFile {
  func process(_ script: PythonScript, progress: Progress = { _ in }) async throws -> Result {
    try await export(suffix: script.format.rawValue, progress: progress) {
      try await script.execute(on: $0, progress: progress)
    }
  }
}
