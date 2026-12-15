import Foundation
import ImageIO
import UniformTypeIdentifiers

struct EmptyFileResult: LocalizedError {
  var errorDescription: String? { "没有匹配的内容，未创建空文件" }
}

// These constraints come only from the user's instruction. No generated code or output
// can relax them.
struct FileRequirements: Sendable {
  typealias Format = PythonScript.Format
  var format: Format?
  var byteLimit: Int?
  var maxEdge: Int?
  var width: Int?
  var height: Int?
  var widthIsMaximum = false
  var heightIsMaximum = false
  var keepDimensions = false
  var whiteBackground = true
  var inputFormat: String?
  var textInput = false
  var shrinkOnly = false
  private(set) var verticalStack = false

  // Only plain long-image requests have a fixed geometry. Leave custom layouts to the script.
  private static let stackWords = try! NSRegularExpression(pattern: [
    "请|帮我|给我|给|一下|麻烦|将|把|这|些|选中|选择|所有|全部|都|的|按|原来|原始|原|顺序|依次",
    "图片|照片|图像|文件|长图|大图|图|大|拼接|拼|合并|合成|组合|一起|成为|为|成|并|输出|导出|保存|另存|格式",
    "从上到下|自上而下|上下|竖向|纵向|垂直|居中|白底|补白|保持|保留|尺寸|不缩放|不拉伸|不裁剪",
    #"[一二三四五六七八九十百两多几张个份\d\s\p{P}]|jpe?g|png|webp"#
  ].joined(separator: "|"))

  private static let formats = try! NSRegularExpression(
    pattern: #"(?i)(?<![a-z])(?:jpe?g|png|webp|txt|md|markdown|csv|json|heic|heif|gif|pdf|tiff?|docx?|xlsx?|pptx?|xlsm|docm|pptm|excel|powerpoint|word|zip|svg|bmp|avif|mp4|mp3)(?![a-z])"#)
  private static let sizes = try! NSRegularExpression(
    pattern: #"(?i)(?<![\d.])(\d+(?:\.\d+)?)\s*(kib|mib|kb|mb|gb|千字节|兆|字节|bytes?|[km])(?![a-z])"#)
  private static let dimensions = try! NSRegularExpression(
    pattern: #"(?i)(\d+)\s*(?:像素|px)?\s*[x×*]\s*(\d+)(?:\s*(?:像素|px))?"#)
  private static let edge = try! NSRegularExpression(
    pattern: #"(?i)(最长边|长边|最大边|宽度?|高度?|long(?:est)?\s*edge|width|height)\s*(?:调整|缩小|限制|设|不超过|最多|最大|至多|小于等于|上限|到|至|在|为|=|:|：|\s){0,12}(\d+)\s*(?:像素|px)?"#)
  private static let sourceWords = #"输入|原始|原图|源图|源文件|原文件|读入|读取|input|source|original|from"#
  private static let outputWords = #"合并成|合并为|拼成|拼接成|合成|整合成|汇总成|输出|另存|导出|写入|保存为|换成|换为|转为|转成|转换为|转换成|转到|转|改为|改成|修改为|修改成|压缩(?:为|到|至|成|成了)|压成|压到|压至|缩小到|缩放到|调整到|提取到|限制在|目标|生成|output|export|save as|convert to|into|\bto\b|→|->"#

  init(_ instruction: String) throws {
    guard instruction.utf8.count <= 6000 else { throw VoiceError("要求过长，请精简文件处理指令") }
    let text = instruction.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
      .replacingOccurrences(of: #"(?<=\d),(?=\d{3}(?:\D|$))"#, with: "", options: .regularExpression)
    let unclear = VoiceError("输出要求有冲突，请写明一种输出格式和一个大小上限")
    var outputs = Set<String>(), sizes = Set<Int>()
    var unspecified = Set<String>()
    func parsePixels(_ raw: String) throws -> Int {
      guard let n = Int(raw), (1...16384).contains(n) else { throw VoiceError("图片边长需在 1 到 16384 像素之间") }
      return n
    }
    func matches(_ raw: String, _ pattern: String) -> Bool {
      raw.range(of: pattern, options: .regularExpression) != nil
    }
    func unitName(_ raw: String) -> String {
      switch raw {
      case "jpeg": "jpg"
      case "markdown": "md"
      case "excel": "xlsx"
      case "word": "docx"
      case "powerpoint", "ppt": "pptx"
      default: raw
      }
    }
    keepDimensions = matches(text, #"(?:保持|保留|维持)(?:图片|图像|原始|原有|原|像素|\s)*(?:尺寸|大小不变|宽高|分辨率)|(?:尺寸|宽高|分辨率)不变|(?:不要|不能|不允许|禁止|不得|不用|无需|别|不)(?:缩放|(?:改变|更改|修改|调整|改动)(?:原有|原始|原)?(?:尺寸|大小|宽高|分辨率)|缩小)|(?:keep|preserve) (?:original )?(?:dimensions|resolution)|no resiz"#)
    textInput = matches(text, #"文本文件|文字文件|名单|按行|utf-?8|每行|text file"#)
    shrinkOnly = matches(text, #"缩小|只缩|不要放大|不放大|do not enlarge|downsize|shrink"#)
    whiteBackground = !matches(text, #"(?:黑|红|蓝|绿|黄|紫|粉|橙|灰|青|棕|彩|指定|自定义)色?(?:底|背景)|背景(?:色)?(?:改为|设为|换成|为)?(?:黑|红|蓝|绿|黄|紫|粉|橙|灰|青|棕)|#[0-9a-f]{6}|(?:black|red|blue|green|yellow|gray|grey|pink|orange|purple) background|透明.{0,10}(?:红|蓝|绿|黑)色"#)
    let documentLayout = matches(text, #"列宽|行高|表格|每行宽|excel|xlsx?|docx?|pptx?|word|powerpoint|txt|csv|文本文件"#)
      && !matches(text, #"图片|图像|像素|px|jpe?g|png|webp"#)
    for clause in text.components(separatedBy: CharacterSet(charactersIn: "，,。；;\n!?！？")) {
      let ns = clause as NSString
      let full = NSRange(location: 0, length: ns.length)
      func role(_ range: NSRange, numeric: Bool = false) -> (input: Bool, explicit: Bool) {
        let before = ns.substring(to: range.location)
        let after = ns.substring(from: NSMaxRange(range))
        let src = before.range(of: Self.sourceWords, options: [.regularExpression, .backwards])
        let dst = before.range(of: Self.outputWords, options: [.regularExpression, .backwards])
        if let dst, src.map({ dst.lowerBound > $0.lowerBound }) ?? true { return (false, true) }
        if !numeric && matches(after, #"^\s*(?:文件|文档|表格|图片|数据)?\s*(?:中|里|内|作为输入|作为源)"#) { return (true, false) }
        if numeric && src == nil {
          if matches(before, #"筛选|匹配|过滤|提取.{0,20}(?:大于|小于|超过)"#) { return (true, false) }
          if matches(before, #"长边|宽度|高度|小于|不超过|限制|以下|最多|至多|压缩|缩到|under|below|max"#)
            || matches(after, #"^\s*(?:以内|以下|再|并|然后)"#) { return (false, true) }
        }
        if src != nil || matches(after, Self.outputWords) || matches(after, #"^\s*(?:图片|照片|文件|图像|格式)?\s*(?:转|压缩|作为输入|作为源|的原图)"#) {
          return (true, false)
        }
        return (false, false)
      }
      for token in Self.formats.matches(in: clause, range: full) {
        let raw = ns.substring(with: token.range)
        // A request to "count each word" is not a Word document request.
        if raw == "word", !matches(clause, #"(?i)\bword\s+(?:doc|file|format)|(?:as|to|in)\s+word\b|[\p{Han}]\s*word|word\s*[\p{Han}]"#) { continue }
        let kind = unitName(raw)
        let side = role(token.range)
        if side.input { inputFormat = kind }
        else if side.explicit { outputs.insert(kind) }
        else { unspecified.insert(kind) }
      }
      for token in Self.sizes.matches(in: clause, range: full) {
        if role(token.range, numeric: true).input { continue }
        let unit = ns.substring(with: token.range(at: 2))
        let scale: Double
        switch unit {
        case "kib": scale = 1024
        case "mib": scale = 1048576
        case "kb", "k", "千字节": scale = 1000
        case "mb", "m", "兆": scale = 1000000
        case "gb": scale = 1000000000
        default: scale = 1
        }
        guard let value = Double(ns.substring(with: token.range(at: 1))), value * scale >= 1, value * scale <= 32_000_000
        else { throw VoiceError("请指定 1 字节到 32 MB 之间的输出大小") }
        sizes.insert(Int((value * scale).rounded()))
      }
      if documentLayout { continue }
      for pair in Self.dimensions.matches(in: clause, range: full) where !role(pair.range, numeric: true).input {
        let w = try parsePixels(ns.substring(with: pair.range(at: 1)))
        let h = try parsePixels(ns.substring(with: pair.range(at: 2)))
        guard (width == nil || width == w) && (height == nil || height == h) else { throw unclear }
        width = w
        height = h
      }
      for token in Self.edge.matches(in: clause, range: full) where !role(token.range, numeric: true).input {
        let n = try parsePixels(ns.substring(with: token.range(at: 2)))
        let field = ns.substring(with: token.range(at: 1))
        let upper = matches(ns.substring(with: token.range), "最多|最大|不超过|至多|上限|小于等于")
          || matches(ns.substring(from: NSMaxRange(token.range)), #"^\s*(?:以内|以下)"#)
        if field.hasPrefix("宽") || field == "width" {
          guard width == nil || width == n else { throw unclear }
          width = n
          widthIsMaximum = upper
        } else if field.hasPrefix("高") || field == "height" {
          guard height == nil || height == n else { throw unclear }
          height = n
          heightIsMaximum = upper
        } else {
          guard maxEdge == nil || maxEdge == n else { throw unclear }
          maxEdge = n
        }
      }
    }
    guard sizes.count <= 1, outputs.count <= 1 else { throw unclear }
    if let width, let height, !widthIsMaximum && !heightIsMaximum, width * height > 64_000_000 {
      throw VoiceError("输出图片不能超过 6400 万像素")
    }
    byteLimit = sizes.first
    if outputs.isEmpty {
      guard unspecified.count <= 1 else { throw unclear }
      outputs = unspecified
    }
    if inputFormat == nil, outputs.count == 1, unspecified.count == 1, outputs != unspecified {
      inputFormat = unspecified.first
    }
    if let kind = outputs.first {
      guard let selected = Format(rawValue: kind) else {
        throw VoiceError("暂不支持导出 \(kind.uppercased())，请改用 XLSX、DOCX、PPTX、PDF、JPG、PNG、WebP、TXT、Markdown、CSV 或 JSON")
      }
      format = selected
    }
    if text.localizedCaseInsensitiveContains("pdf"),
      text.range(of: #"(?i)(?:提取|读取|导出|抽取|extract).{0,20}(?:文字|文本|text)|(?:PDF).{0,12}(?:转|转换成)(?:为|成)?\s*(?:文字|文本|txt)"#, options: .regularExpression) != nil,
      format == nil || format == .pdf || format == .txt {
      inputFormat = "pdf"
      format = .txt
    }
    if let type = format, [.xlsx, .docx, .pptx].contains(type),
      inputFormat == nil, matches(text, #"提取.{0,14}(?:文字|文本)|读取.{0,14}(?:文字|文本)"#),
      !matches(text, #"(?:输出|导出|另存为|转成|转为|生成).{0,6}(?:word|docx|excel|xlsx|ppt|powerpoint)"#) {
      inputFormat = type.rawValue
      format = .txt
    }
    if let inputFormat {
      textInput = ["txt", "csv", "md", "json"].contains(inputFormat)
    }
    if text.contains("长图"), !requiresImage, byteLimit == nil, !textInput,
      format == nil || format?.imageType != nil {
      verticalStack = Self.stackWords.stringByReplacingMatches(in: text,
        range: NSRange(text.startIndex..., in: text), withTemplate: "").isEmpty
    }
  }

  var requiresImage: Bool { keepDimensions || maxEdge != nil || width != nil || height != nil }

  func verifyFormat(_ actual: Format) throws {
    if let format, format != actual { throw VoiceError("生成的格式与要求不符，应导出 \(format.rawValue.uppercased())") }
    if (requiresImage || verticalStack) && actual.imageType == nil { throw VoiceError("请输出 JPG、PNG 或 WebP 图片") }
  }

  func verifyImage(_ output: ImageInfo, input: ImageInfo?) throws {
    if keepDimensions && (input?.width != output.width || input?.height != output.height) {
      throw VoiceError("结果改变了原图尺寸，未保存。请放宽大小限制或允许缩放。")
    }
    if let maxEdge, max(output.width, output.height) > maxEdge { throw VoiceError("结果长边超过 \(maxEdge) 像素，未保存") }
    if shrinkOnly, let input, max(output.width, output.height) > max(input.width, input.height) {
      throw VoiceError("结果放大了原图，未保存")
    }
    if let width, widthIsMaximum ? output.width > width : output.width != width { throw VoiceError("结果宽度不符合 \(width) 像素的要求，未保存") }
    if let height, heightIsMaximum ? output.height > height : output.height != height { throw VoiceError("结果高度不符合 \(height) 像素的要求，未保存") }
  }
}

struct ImageInfo {
  let source: CGImageSource
  let type: String
  let width: Int
  let height: Int
  let alpha: Bool

  init?(_ bytes: Data) throws {
    guard let src = CGImageSourceCreateWithData(bytes as CFData, nil),
      let uti = CGImageSourceGetType(src) as String?, uti != UTType.pdf.identifier else { return nil }
    guard CGImageSourceGetCount(src) == 1 else { throw VoiceError("请使用单张静态图片，暂不处理动图或多页文件") }
    guard CGImageSourceGetStatus(src) == .statusComplete,
      let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
      let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
      (1...16384).contains(w), (1...16384).contains(h), w * h <= 64_000_000
    else { throw VoiceError("图片不完整或尺寸过大，请检查文件并使用 6400 万像素以内的图片") }
    source = src
    type = uti
    let rotated = (5...8).contains(props[kCGImagePropertyOrientation] as? Int ?? 1)
    width = rotated ? h : w
    height = rotated ? w : h
    alpha = props[kCGImagePropertyHasAlpha] as? Bool == true
  }

  func normalizedPNG(flatten: Bool) throws -> Data {
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: max(width, height)]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw VoiceError("无法解码图片，请检查原文件") }
    let pixels = flatten ? try Self.opaqueImage(image) : image
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
    else { throw VoiceError("无法转换图片副本") }
    CGImageDestinationAddImage(dest, pixels, nil)
    guard CGImageDestinationFinalize(dest), out.length <= 100_000_000 else { throw VoiceError("图片转换后过大，请先缩小尺寸") }
    return out as Data
  }

  private static func opaqueImage(_ image: CGImage) throws -> CGImage {
    let width = image.width, height = image.height
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw VoiceError("无法创建图片副本") }
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(bounds)
    context.interpolationQuality = .high
    context.draw(image, in: bounds)
    guard let result = context.makeImage() else { throw VoiceError("无法转换图片") }
    return result
  }
}
