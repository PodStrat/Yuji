import Foundation
import ImageIO
import UniformTypeIdentifiers

struct VoiceError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

@main struct ImageResultAuditChecks {
  static func main() throws {
    func picture(_ width: Int, _ height: Int, type: UTType = .png, orientation: Int = 1,
      dark: Bool = false, blank: Bool = false, transparent: Bool = false
    ) throws -> (info: ImageInfo, size: Int) {
      let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      let bounds = CGRect(x: 0, y: 0, width: width, height: height)
      if !transparent {
        context.setFillColor(gray: dark ? 0 : 1, alpha: 1)
        context.fill(bounds)
      }
      if !blank {
        context.setFillColor(gray: dark ? 1 : 0, alpha: 1)
        context.fill(bounds.insetBy(dx: bounds.width / 8, dy: bounds.height / 8))
      }
      let bytes = NSMutableData()
      let dest = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil)!
      CGImageDestinationAddImage(dest, context.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
      precondition(CGImageDestinationFinalize(dest))
      return (try ImageInfo(bytes as Data)!, bytes.length)
    }

    let original = try picture(120, 80)
    let smaller = try picture(60, 40)
    let blank = try picture(120, 80, blank: true)
    let inverted = try picture(120, 80, dark: true)
    let distorted = try picture(60, 60)
    let jpeg = try picture(120, 80, type: .jpeg)
    let rotated = try picture(80, 120, type: .jpeg, orientation: 6)
    let transparent = try picture(120, 80, transparent: true)
    precondition(rotated.info.width == 120 && rotated.info.height == 80)
    precondition(original.size < jpeg.size)
    func check(_ command: String, from source: (info: ImageInfo, size: Int), to result: (info: ImageInfo, size: Int),
      failure: String? = nil, expect: String? = "缩略图比对"
    ) throws {
      do {
        let checks = try ImageResultAudit.verify(instruction: command, requirements: FileRequirements(command),
          input: source.info, inputBytes: source.size, output: result.info, outputBytes: result.size)
        precondition(failure == nil, "Accepted bad result: \(command)")
        precondition(expect.map(checks.contains) ?? checks.isEmpty, "Wrong coverage: \(command), \(checks)")
      } catch let error as FileAuditFailure {
        precondition(failure.map(error.localizedDescription.contains) == true, "\(command): \(error.localizedDescription)")
      }
    }
    try check("压缩图片", from: original, to: smaller, expect: "体积减小")
    try check("请帮我压缩这张照片", from: original, to: original, failure: "体积")
    try check("compress images", from: smaller, to: original, failure: "体积")
    try check("压缩图片到 150KB 以下", from: original, to: original)
    try check("把这些照片都压缩到 150 KB 以下，输出 JPG", from: original, to: jpeg)
    try check("将图片压缩后转为 JPG", from: original, to: jpeg)
    try check("转为 JPG", from: transparent, to: jpeg)
    try check("把三张图都改成 JPG 格式的", from: transparent, to: jpeg)
    try check("把三张图都改成 JPG 格式的", from: original, to: blank, failure: "纯色")
    try check("把这五张照片全部修改成 JPEG 格式", from: original, to: jpeg)
    try check("把两张图片压缩到 200KB 以下", from: original, to: inverted, failure: "差异过大")
    try check("透明转为白底，输出 PNG", from: transparent, to: original)
    try check("转为 PNG", from: rotated, to: original)
    try check("等比缩放，宽度 60 像素", from: original, to: smaller, expect: "宽高比")
    try check("等比缩放，宽度 60 像素", from: original, to: distorted, failure: "宽高比")
    try check("将图片缩放到 60 × 60", from: original, to: distorted)
    try check("将图片压缩到 150 KB 以下，格式转为 JPG。", from: original, to: try picture(120, 80, type: .jpeg, blank: true), failure: "纯色")
    try check("压缩到 150KB 以下", from: original, to: inverted, failure: "差异过大")
    try check("转成 PNG", from: original, to: blank, failure: "纯色")
    try check("裁剪成正方形再压缩图片", from: original, to: distorted, expect: nil)
    try check("反转颜色并输出 PNG", from: original, to: inverted, expect: nil)
    let skipped = try ImageResultAudit.verify(instruction: "生成二维码", requirements: FileRequirements("生成二维码"),
      input: nil, inputBytes: 100, output: original.info, outputBytes: original.size)
    precondition(skipped.isEmpty)
    print("PASS image result audit: compression, substitutions, aspect ratio, orientation, transparency and intentional edits")
  }
}
