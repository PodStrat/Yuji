import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Privacy-safe structural summary of selected input files.
/// Never includes filenames, paths, or file contents.
struct InputProfile: Sendable, Equatable {
  static let supportedExtensions: Set<String> = [
    "pdf", "docx", "xlsx", "xls", "pptx",
    "png", "jpeg", "jpg", "webp", "heic", "heif", "avif", "bmp", "tif", "tiff", "gif",
    "csv", "txt", "md", "json",
  ]

  let fileCount: Int
  let extensions: [String]
  let imageCount: Int
  let imageFormats: [String]
  let minWidth: Int?
  let maxWidth: Int?
  let minHeight: Int?
  let maxHeight: Int?
  let hasAlpha: Bool
  let colorModels: [String]
  let hasHighBitDepth: Bool
  let hasExifRotation: Bool
  let hasMultiFrameImage: Bool
  let pdfCount: Int
  let pdfTotalPages: Int
  let minBytes: Int64?
  let maxBytes: Int64?

  var inputTypes: String { extensions.joined(separator: ", ") }

  var promptSummary: String {
    guard fileCount > 0 else { return "" }
    let noun = fileCount == 1 ? "file" : "files"
    let extText = extensions.isEmpty ? "" : " (\(extensions.joined(separator: ", ")))"
    var parts = ["Input profile: \(fileCount) \(noun)\(extText)."]

    if imageCount > 0 {
      var details: [String] = []
      if !imageFormats.isEmpty {
        details.append("formats: \(imageFormats.joined(separator: ", "))")
      }
      if let minW = minWidth, let maxW = maxWidth, let minH = minHeight, let maxH = maxHeight {
        if minW == maxW && minH == maxH {
          details.append("dimensions: \(minW)x\(minH)")
        } else {
          details.append("dimensions: \(minW)x\(minH)..\(maxW)x\(maxH)")
        }
      }
      if !colorModels.isEmpty {
        details.append("color models: \(colorModels.joined(separator: ", "))")
      }
      if hasAlpha { details.append("has alpha/transparency") }
      if hasHighBitDepth { details.append("has >8-bit depth") }
      if hasExifRotation { details.append("has EXIF rotation") }
      if hasMultiFrameImage { details.append("has multi-frame image") }
      if let minB = minBytes, let maxB = maxBytes {
        details.append(minB == maxB ? "size: \(Self.formatBytes(minB))" : "size: \(Self.formatBytes(minB))..\(Self.formatBytes(maxB))")
      }
      parts.append("Images: \(imageCount)" + (details.isEmpty ? "." : " (\(details.joined(separator: "; ")))."))
    } else if pdfCount > 0 {
      var details: [String] = ["pages: \(pdfTotalPages)"]
      if let minB = minBytes, let maxB = maxBytes {
        details.append(minB == maxB ? "size: \(Self.formatBytes(minB))" : "size: \(Self.formatBytes(minB))..\(Self.formatBytes(maxB))")
      }
      parts.append("PDFs: \(pdfCount) (\(details.joined(separator: "; "))).")
    } else if let minB = minBytes, let maxB = maxBytes {
      parts.append(minB == maxB ? "Size: \(Self.formatBytes(minB))." : "Size: \(Self.formatBytes(minB))..\(Self.formatBytes(maxB)).")
    }

    parts.append("Never assume file paths.")
    return parts.joined(separator: " ")
  }

  @concurrent static func inspect(_ files: [TaskFile]) async -> InputProfile {
    var exts = Set<String>()
    var formats = Set<String>()
    var models = Set<String>()
    var imageCount = 0
    var minW: Int?
    var maxW: Int?
    var minH: Int?
    var maxH: Int?
    var hasAlpha = false
    var hasHighBitDepth = false
    var hasExifRotation = false
    var hasMultiFrameImage = false
    var pdfCount = 0
    var pdfTotalPages = 0
    var minBytes: Int64?
    var maxBytes: Int64?

    for file in files.prefix(24) {
      if Task.isCancelled { break }
      let ext = file.url.pathExtension.lowercased()
      if Self.supportedExtensions.contains(ext) {
        exts.insert(ext)
      }
      var st = stat()
      guard lstat(file.url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
      let size = Int64(st.st_size)
      minBytes = minBytes.map { min($0, size) } ?? size
      maxBytes = maxBytes.map { max($0, size) } ?? size

      let url = file.url as CFURL
      let options = [kCGImageSourceShouldCache: false] as CFDictionary
      if let source = CGImageSourceCreateWithURL(url, options),
         let uti = CGImageSourceGetType(source) as String? {
        if uti == UTType.pdf.identifier {
          pdfCount += 1
          if let pdf = CGPDFDocument(url) {
            pdfTotalPages += pdf.numberOfPages
          }
          continue
        }
        imageCount += 1
        if let short = Self.shortFormatName(for: uti) {
          formats.insert(short)
        }
        if CGImageSourceGetCount(source) > 1 {
          hasMultiFrameImage = true
        }
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
          let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
          if (2...8).contains(orientation) { hasExifRotation = true }
          let rotated = (5...8).contains(orientation)
          if let rawW = props[kCGImagePropertyPixelWidth] as? Int,
             let rawH = props[kCGImagePropertyPixelHeight] as? Int {
            let w = rotated ? rawH : rawW
            let h = rotated ? rawW : rawH
            minW = minW.map { min($0, w) } ?? w
            maxW = maxW.map { max($0, w) } ?? w
            minH = minH.map { min($0, h) } ?? h
            maxH = maxH.map { max($0, h) } ?? h
          }
          if props[kCGImagePropertyHasAlpha] as? Bool == true {
            hasAlpha = true
          }
          if let depth = props[kCGImagePropertyDepth] as? Int, depth > 8 {
            hasHighBitDepth = true
          }
          if let model = props[kCGImagePropertyColorModel] as? String, !model.isEmpty {
            models.insert(model)
          }
        }
      } else if ext == "pdf", let pdf = CGPDFDocument(url) {
        pdfCount += 1
        pdfTotalPages += pdf.numberOfPages
      }
    }

    return InputProfile(
      fileCount: files.count,
      extensions: exts.sorted(),
      imageCount: imageCount,
      imageFormats: formats.sorted(),
      minWidth: minW,
      maxWidth: maxW,
      minHeight: minH,
      maxHeight: maxH,
      hasAlpha: hasAlpha,
      colorModels: models.sorted(),
      hasHighBitDepth: hasHighBitDepth,
      hasExifRotation: hasExifRotation,
      hasMultiFrameImage: hasMultiFrameImage,
      pdfCount: pdfCount,
      pdfTotalPages: pdfTotalPages,
      minBytes: minBytes,
      maxBytes: maxBytes
    )
  }

  private static func shortFormatName(for uti: String) -> String? {
    if uti == UTType.png.identifier { return "png" }
    if uti == UTType.jpeg.identifier { return "jpeg" }
    if uti == UTType.webP.identifier { return "webp" }
    if uti == UTType.heic.identifier { return "heic" }
    if uti == UTType.heif.identifier { return "heif" }
    if let avif = UTType("public.avif")?.identifier, uti == avif { return "avif" }
    if uti == UTType.gif.identifier { return "gif" }
    if uti == UTType.tiff.identifier { return "tiff" }
    if uti == UTType.bmp.identifier { return "bmp" }
    return UTType(uti)?.preferredFilenameExtension?.lowercased()
  }

  private static func formatBytes(_ bytes: Int64) -> String {
    if bytes < 1000 { return "\(bytes) B" }
    if bytes < 1_000_000 {
      return "\(Int((Double(bytes) / 1000.0).rounded())) KB"
    }
    return String(format: "%.1f MB", Double(bytes) / 1_000_000.0)
  }
}
