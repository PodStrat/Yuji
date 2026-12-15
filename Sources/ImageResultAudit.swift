import Foundation
import ImageIO

/// Compare a single transformed image with its original, independently of the generated script.
/// Cropping, compositing and other edits can intentionally replace the entire picture.
enum ImageResultAudit {
  struct VerticalStack {
    private var width = 0
    private var height = 0
    private var bands: [(width: Int, height: Int, sample: [UInt8])] = []

    mutating func append(_ image: ImageInfo?) throws {
      guard let image else { throw VoiceError("合成长图需要选择静态图片") }
      width = max(width, image.width)
      height += image.height
      guard height <= 16384, width * height <= 64_000_000 else {
        throw ScriptResourceLimit("长图超出图片尺寸上限，请先缩小图片或分组合并")
      }
      let sample = try ImageResultAudit.thumbnail(image, side: 12, background: 1)
      bands.append((image.width, image.height, sample))
    }

    func verify(_ image: CGImage) throws -> [String] {
      guard image.width == width, image.height == height else {
        throw FileAuditFailure("长图尺寸不符，画布宽度应取所有图片的最大宽度，高度应为所有图片高度之和", dimension: "长图拼接")
      }
      var y = 0
      for band in bands {
        try Task.checkCancellation()
        let x = (width - band.width) / 2
        let bounds = CGRect(x: x, y: y, width: band.width, height: band.height)
        guard let part = image.cropping(to: bounds) else { throw FileAuditFailure("长图缺少部分画面", dimension: "长图拼接") }
        let after = try ImageResultAudit.pixels(part, side: 12, background: 1)
        let error = zip(after, band.sample).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        guard error <= 40 * after.count else {
          throw FileAuditFailure("长图内容或顺序不符，请按输入顺序从上到下居中拼接，保留每张图片的原尺寸", dimension: "长图拼接")
        }
        if x >= 8 {
          let margin = CGRect(x: 0, y: y, width: x - 3, height: band.height)
          guard let padding = image.cropping(to: margin),
            try ImageResultAudit.pixels(padding, side: 4, background: 1).allSatisfy({ $0 > 215 })
          else { throw FileAuditFailure("窄图被拉伸或未居中，请保留原尺寸并在两侧补白", dimension: "长图拼接") }
        }
        y += band.height
      }
      return ["长图尺寸", "分段画面和顺序"]
    }
  }

  static func verify(instruction: String, requirements: FileRequirements, input: ImageInfo?,
    inputBytes: Int, output: ImageInfo, outputBytes: Int
  ) throws -> [String] {
    guard let input else { return [] }
    let text = instruction.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    func matches(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
    let compress = matches(#"压缩|压到|压至|减小体积|缩小体积|\bcompress(?:ion)?\b"#)
    let proportional = matches(#"等比|比例|宽高比|长宽比|纵横比|不变形|aspect ratio|proportional"#)
    let resize = matches(#"缩小(?!体积)|(?<!不)放大|缩放|resize|downsize|shrink"#)
    guard compress || proportional || resize || requirements.requiresImage || requirements.format?.imageType != nil,
      simpleRequest(text) else { return [] }

    var checks: [String] = []
    // A size ceiling can already be satisfied. Conversion and explicit resize can grow a file.
    if compress, requirements.byteLimit == nil, requirements.width == nil, requirements.height == nil,
      requirements.maxEdge == nil, !resize, !matches(#"质量|品质|quality"#),
      requirements.format == nil || input.type == output.type {
      guard outputBytes < inputBytes else {
        throw FileAuditFailure("图片压缩后体积没有减小，请生成比原图更小的文件", dimension: "体积减小")
      }
      checks.append("体积减小")
    }
    let fixedSize = requirements.width != nil && requirements.height != nil
      && !requirements.widthIsMaximum && !requirements.heightIsMaximum
    if proportional || !fixedSize {
      // Allow pixel rounding, including repeated downscaling in a size-limited compression loop.
      let difference = abs(input.width * output.height - input.height * output.width)
      guard difference <= max(input.width, input.height) * 3 else {
        throw FileAuditFailure("图片宽高比发生变化，请按原图比例缩放", dimension: "宽高比")
      }
      checks.append("宽高比")
    }

    try Task.checkCancellation()
    let side = min(16, max(2, min(output.width, output.height) / 2))
    // Use neutral gray for two alpha images so both white and black marks stay visible.
    let keepAlpha = input.alpha && output.alpha && !matches("白底|黑底|背景")
    let background: CGFloat = keepAlpha ? 0.5 : (requirements.whiteBackground ? 1 : 0)
    let before = try thumbnail(input, side: side, background: background)
    try Task.checkCancellation()
    let after = try thumbnail(output, side: side, background: background)
    // Loose thresholds on an 8-bit grid catch gross substitutions, not small edits or quality loss.
    if contrast(before) > 32 && contrast(after) < 4 {
      throw FileAuditFailure("结果图片接近纯色，原图细节丢失", dimension: "画面保真")
    }
    let error = zip(before, after).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
    guard error <= 40 * before.count else {
      throw FileAuditFailure("结果图片与原图差异过大，请保留原图画面和方向", dimension: "画面保真")
    }
    checks.append("缩略图比对")
    return checks
  }

  // Only make preservation assumptions for familiar conversion and compression requests.
  // Unknown instructions still receive the ordinary output format/size/decoding checks.
  private static let terms = try! NSRegularExpression(pattern: [
      "请|帮我|给我|帮|麻烦|用|使用|把|将|这几|这|些|所有|全部|全都|选中|每|各|多|张|个|批量|逐个|分别|都|统一|再|并|后|且|的|为|到|成|至|一下|让|它们|它|们",
      "[一二三四五六七八九十百两几]",
      "原始|原图|原|图片|照片|图像|图|文件|文档|处理|输入|输出|转换|转|换成|换为|换|修改|改一下|改|生成|保存|导出|另存|格式|调整|设",
      "压缩|压|放大|缩放|缩小|减小|等比例?|比例|保持|保留|不变形|不变|不放大|大小|体积|尺寸|分辨率|宽高比|长宽比|纵横比|最长边|长边|宽度?|高度?|质量|品质|像素",
      "不超过|超过|小于|低于|以内|以下|最多|最大|限制|在|必须|可能|字节|千字节|兆|透明|白底|黑底|白色背景|黑色背景",
      "please|all|these|this|the|selected|files?|photos?|images?|pictures?|and|to|as|into|from|output|export|save|convert|change|turn|make|each|every|batch|format|size",
      "compress(?:ion)?|resize|downsize|shrink|quality|keep|preserve|aspect|ratio|proportional(?:ly)?|original|dimensions|resolution|width|height|pixels?|long(?:est)?|edge|under|max(?:imum)?|below",
      "png|jpe?g|webp|heic|heif|avif|bmp|tiff?|[km]i?b?|px|x|×",
      #"[\s\d\p{P}+=<>]"#
    ].joined(separator: "|"))

  private static func simpleRequest(_ text: String) -> Bool {
    terms.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "").isEmpty
  }

  private static func thumbnail(_ info: ImageInfo, side: Int, background: CGFloat) throws -> [UInt8] {
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 96]
    guard let image = CGImageSourceCreateThumbnailAtIndex(info.source, 0, options as CFDictionary)
    else { throw FileAuditFailure("无法生成缩略图核对原图", dimension: "画面保真") }
    return try pixels(image, side: side, background: background)
  }

  private static func pixels(_ image: CGImage, side: Int, background: CGFloat) throws -> [UInt8] {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
        bytesPerRow: side * 4, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
      let pixels = context.data?.assumingMemoryBound(to: UInt8.self)
    else { throw FileAuditFailure("无法生成缩略图核对原图", dimension: "画面保真") }
    let rect = CGRect(x: 0, y: 0, width: side, height: side)
    context.setFillColor(gray: background, alpha: 1)
    context.fill(rect)
    context.interpolationQuality = .high
    context.draw(image, in: rect)
    return withExtendedLifetime(context) {
      (0..<(side * side * 3)).map { pixels[$0 + $0 / 3] }
    }
  }

  private static func contrast(_ pixels: [UInt8]) -> Int {
    var largest = 0
    for channel in 0..<3 {
      var low = 255, high = 0
      for index in stride(from: channel, to: pixels.count, by: 3) {
        low = min(low, Int(pixels[index]))
        high = max(high, Int(pixels[index]))
      }
      largest = max(largest, high - low)
    }
    return largest
  }
}
