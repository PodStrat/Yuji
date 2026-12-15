import Foundation

enum SpeechTextPolicy {
  static func hanCount(_ text: String) -> Int {
    text.unicodeScalars.reduce(0) { count, scalar in
      let value = scalar.value
      return count + ((0x3400...0x9FFF).contains(value) || (0x20000...0x323AF).contains(value)
        || (0xF900...0xFAFF).contains(value) ? 1 : 0)
    }
  }

  // Alternate decoding is cleanup for predominantly English results, not a
  // fallback for Chinese transcripts that simply lack any English.
  static func retryEnglishAfterAmbiguousHeader(_ text: String) -> Bool {
    hanCount(text) == 0 && (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || text.range(of: #"[A-Za-z]{2}"#, options: .regularExpression) != nil)
  }

  static func acceptEnglishRetry(_ retry: String, original: String) -> Bool {
    hanCount(retry) == 0 && retry.range(of: #"[A-Za-z]{2}"#, options: .regularExpression) != nil
      && hanCount(original) == 0
  }

  static func finishDictation(_ draft: String, source: String, language: String) -> String {
    // A Chinese ASR result that Writer turns entirely into English is not a
    // valid cleanup. Prefer the recorded words over an unintended translation.
    let hasChinese = hanCount(source) > 0
    let entirelyLatin = hanCount(draft) == 0 && draft.range(of: #"[A-Za-z]{2}"#, options: .regularExpression) != nil
    let newHanLanguage = language == "en" && !hasChinese && hanCount(draft) >= 2
      && source.range(of: #"[A-Za-z]{2}"#, options: .regularExpression) != nil
    let candidate = (hasChinese && entirelyLatin) || newHanLanguage ? source : draft
    let clean = restoreExclusiveCornerQuotes(
      normalizeLayout(candidate).trimmingCharacters(in: .whitespacesAndNewlines),
      source: source)
    let raw = source.trimmingCharacters(in: .whitespacesAndNewlines)
    // Preserve punctuation that actually belongs to a URL (e.g. a final ?).
    // A model-appended period after an unchanged URL is still sentence punctuation.
    let link = #"(?i)(?:https?://|www\.)[^\s<>「」“”"']+$"#
    if let rawLink = raw.range(of: link, options: .regularExpression),
      let outputLink = clean.range(of: link, options: .regularExpression) {
      let originalURL = raw[rawLink]
      let proposedURL = clean[outputLink]
      let wrappers = "。．.!！？?…"
      // If the only difference is a suffix that looks like punctuation,
      // preserve the exact ASR URL. This also restores a dropped empty query.
      let sameAddress = proposedURL.hasPrefix(originalURL)
        && proposedURL.dropFirst(originalURL.count).allSatisfy { wrappers.contains($0) }
        || originalURL.hasPrefix(proposedURL)
        && originalURL.dropFirst(proposedURL.count).allSatisfy { wrappers.contains($0) }
      if sameAddress { return String(clean[..<outputLink.lowerBound]) + String(originalURL) }
    }
    if clean.range(of: link, options: .regularExpression) != nil { return clean }
    // Delimiters (e.g. a closing quote) are not sentence punctuation. This
    // leaves decimal points, embedded punctuation and quoted words untouched.
    let endings = "。．.!！？?…"
    guard let last = clean.lastIndex(where: { !endings.contains($0) && !$0.isWhitespace }) else { return "" }
    return String(clean[...last])
  }

  private static func normalizeLayout(_ text: String) -> String {
    text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: #"[ \t]+(?=\n)"#, with: "", options: .regularExpression)
      .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
  }

  private static func restoreExclusiveCornerQuotes(_ text: String, source: String) -> String {
    func restore(
      open: Character, close: Character, fromOpen: Character, fromClose: Character, in value: String
    ) -> String {
      guard source.contains(open), source.contains(close),
        !source.contains(fromOpen), !source.contains(fromClose),
        !value.contains(open), !value.contains(close)
      else { return value }
      let openCount = value.filter { $0 == fromOpen }.count
      let closeCount = value.filter { $0 == fromClose }.count
      guard openCount > 0, openCount == closeCount else { return value }
      return value
        .replacingOccurrences(of: String(fromOpen), with: String(open))
        .replacingOccurrences(of: String(fromClose), with: String(close))
    }
    let primary = restore(open: "「", close: "」", fromOpen: "“", fromClose: "”", in: text)
    return restore(open: "『", close: "』", fromOpen: "‘", fromClose: "’", in: primary)
  }

  static func removingRewriteLabel(_ text: String) -> String {
    // Strip only an explicit standalone wrapper label. “Here's a simpler
    // way: …” and “以下是…” can both be the actual prose.
    let label = #"(?i)\A\s*(?:(?:here(?:'s|’s| is)\s+)?(?:the\s+)?(?:revised text|revised version|translation)|以下是(?:改写|润色|翻译)(?:后的)?(?:文本|内容|版本)|(?:翻译|改写|润色)结果)\s*[:：][\t ]*(?:\r?\n)+\s*"#
    return text.replacingOccurrences(of: label, with: "", options: .regularExpression)
  }
}

enum FileVoiceIntent {
  enum Route: Equatable { case blocked, operation, classify }

  private static let fileAction = #"(?i)(?:转成|转换[为成]|转为|改成|改为|修改[成为]|换成|换为|另存为|保存为|输出(?:为)?|导出(?:为)?|压缩(?:图片|照片|到|至)?|压成|合并|拼接|去重|提取|排序|\b(?:convert|export|save as|compress|resize|merge|combine|deduplicate|extract|sort)\b)"#
  private static let languageAction = #"(?i)翻译|翻成|译成|改写|润色|\b(?:translate|rewrite|paraphrase)\b"#
  // These clauses describe what must stay unchanged, not the main action.
  private static let restriction = #"(?i)(?:不要|不用|无需|不必|别|禁止|不得|不)(?:再)?(?:合并|拼接|(?:改动|更改|修改|调整|改变)(?:图片|照片|图像|原有|原始|原)?(?:的)?(?:大小|尺寸|宽高|分辨率|文件名|名称)|缩放|放大|缩小|(?:翻译|改写|润色)(?:原始|原有|原)?(?:的)?(?:文件名|名称|标题|内容))|\b(?:do not|don't|no)\s+(?:merge|combine|resize|(?:translate|rewrite|rename)(?:\s+(?:the\s+)?(?:file ?names?|titles?|contents?))?)\b"#
  private static let cancel = #"(?i)^(?:(?:请|麻烦|先|暂时)\s*)*(?:取消(?:这次|当前|此次)?(?:的)?(?:操作|处理|任务)?|停止(?:处理|操作|任务)?|算了|先不处理了|不做了|cancel(?:\s+(?:the|this|current|operation|task))*|never\s*mind)(?:$|[，,。；;！!？?\s])|取消(?:这次|当前|此次)?(?:操作|任务)|停止处理"#
  private static let blockedLead = #"(?i)^(?:(?:请|麻烦|先|暂时)\s*)*(?:不要|不用|别|无需|不必|我打算|我计划|他说|她说|如果|do not\b|don't\b|what if\b)"#

  static func route(_ request: String) -> Route {
    let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.contains(where: { $0.isLetter || $0.isNumber }),
      text.range(of: cancel, options: .regularExpression) == nil,
      text.range(of: #"这几个字|这个词|^(?:比如|例如|假设|如果|我打算|我计划|我说的是|他说|她说)|^[“「"][\s\S]*[”」"]\p{P}*$"#,
        options: .regularExpression) == nil
    else { return .blocked }
    let action = text.replacingOccurrences(of: restriction, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard action.contains(where: { $0.isLetter || $0.isNumber }),
      action.range(of: blockedLead, options: .regularExpression) == nil,
      action.range(of: languageAction, options: .regularExpression) == nil,
      action.range(of: #"(?i)删除(?:原|源|这些|所有)?(?:文件|照片|图片|原件)|(?:覆盖|替换)(?:原文件|原件)|\b(?:delete|overwrite)\s+(?:the\s+)?(?:original|source)\b"#,
        options: .regularExpression) == nil else { return .blocked }

    // Leave unfamiliar or underspecified actions to the small classifier.
    let strong = #"(?i)(?:转成|转换[为成]|转为|改成|改为|修改[成为]|换成|换为|压成|另存为?|保存[成为]|输出(?:为)?|导出(?:为)?|convert(?:\s+(?:it|them|these|the files))?\s+(?:to|into)|save\s+as)[^，。；;]{0,24}(?:png|jpe?g|webp|pdf|txt|csv|json|docx?|xlsx?|pptx?|heic|avif|bmp|gif|tiff?)\b|(?:压缩|压到|压至|compress)[^，。；;]{0,35}\d+(?:\.\d+)?\s*(?:[kmg]i?b|千字节|兆)\b|(?:缩小|缩放|调整|限制)[^，。；;]{0,20}\d+\s*(?:像素|px)\b|(?:合并|拼接|拼成|合成)[^。；;]{0,16}(?:长图|pdf|txt|csv|json|docx?|xlsx?|pptx?|png|jpe?g|webp)"#
    if action.range(of: strong, options: .regularExpression) != nil { return .operation }
    if text != action && action.range(of: fileAction, options: .regularExpression) == nil {
      return .blocked
    }
    return .classify
  }
}
