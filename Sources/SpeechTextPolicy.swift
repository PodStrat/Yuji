import Foundation

enum SpeechTextPolicy {
  static func hanCount(_ text: String) -> Int {
    text.unicodeScalars.reduce(0) { count, scalar in
      let value = scalar.value
      return count + ((0x3400...0x9FFF).contains(value) || (0x20000...0x323AF).contains(value)
        || (0xF900...0xFAFF).contains(value) ? 1 : 0)
    }
  }

  static func hasSpokenContent(_ text: String) -> Bool {
    text.contains { $0.isLetter || $0.isNumber }
  }

  // Detect transcripts that are largely or wholly copied from the ASR context
  // term list (e.g. "药丸、只、Worktree、语记。" or a single hallucinated term)
  // so the decoder can re-verify them without context biasing.
  static func isDictionaryEchoCandidate(_ text: String, terms: [String]) -> Bool {
    guard !terms.isEmpty, hasSpokenContent(text) else { return false }
    let chars = spokenChars(of: text)
    guard !chars.isEmpty else { return false }

    struct NormalizedTerm {
      let key: String
      let scalars: [Unicode.Scalar]
      let startsASCII: Bool
      let endsASCII: Bool
    }
    var seenKeys = Set<String>()
    var normalizedTerms: [NormalizedTerm] = []
    for rawTerm in terms {
      let scalars = spokenChars(of: rawTerm).map(\.scalar)
      guard !scalars.isEmpty else { continue }
      let key = String(String.UnicodeScalarView(scalars))
      guard seenKeys.insert(key).inserted else { continue }
      normalizedTerms.append(NormalizedTerm(
        key: key,
        scalars: scalars,
        startsASCII: scalars.first?.isASCII == true,
        endsASCII: scalars.last?.isASCII == true))
    }
    guard !normalizedTerms.isEmpty else { return false }
    normalizedTerms.sort { $0.scalars.count > $1.scalars.count }

    var matched = [Bool](repeating: false, count: chars.count)
    var distinctMatched = Set<String>()
    var i = 0
    while i < chars.count {
      var advanced = false
      for term in normalizedTerms {
        let len = term.scalars.count
        guard i + len <= chars.count else { continue }
        if term.startsASCII && !chars[i].startsWord { continue }
        if term.endsASCII && !chars[i + len - 1].endsWord { continue }
        var eq = true
        for k in 0..<len where chars[i + k].scalar != term.scalars[k] {
          eq = false
          break
        }
        if eq {
          for k in 0..<len { matched[i + k] = true }
          distinctMatched.insert(term.key)
          i += len
          advanced = true
          break
        }
      }
      if !advanced { i += 1 }
    }
    guard !distinctMatched.isEmpty else { return false }

    // Count spoken units (1 per non-ASCII character, 1 per contiguous ASCII word)
    // so long English terms in a normal Chinese sentence do not skew coverage.
    var totalUnits = 0
    var matchedUnits = 0
    var fillerUnits = 0
    var idx = 0
    while idx < chars.count {
      if chars[idx].isASCII {
        var end = idx + 1
        while end < chars.count && chars[end].isASCII && !chars[end].startsWord { end += 1 }
        let unitMatched = (idx..<end).allSatisfy { matched[$0] }
        let word = String(String.UnicodeScalarView(chars[idx..<end].map(\.scalar)))
        totalUnits += 1
        if unitMatched {
          matchedUnits += 1
        } else if ["uh", "um", "er", "ah", "hm", "hmm"].contains(word) {
          fillerUnits += 1
        }
        idx = end
      } else {
        totalUnits += 1
        if matched[idx] {
          matchedUnits += 1
        } else if "嗯啊呃哦唉嘛呢吧啦呀".unicodeScalars.contains(chars[idx].scalar) {
          fillerUnits += 1
        }
        idx += 1
      }
    }

    let substantiveUnits = max(1, totalUnits - fillerUnits)
    if matchedUnits * 4 >= substantiveUnits * 3 { return true }
    if distinctMatched.count >= 2 && matchedUnits * 2 >= substantiveUnits { return true }
    return false
  }

  static func unbiasedCorroborates(_ biased: String, unbiased: String) -> Bool {
    guard hasSpokenContent(biased), hasSpokenContent(unbiased) else { return false }
    let a = latinReading(biased)
    let b = latinReading(unbiased)
    guard !a.isEmpty, !b.isEmpty else { return false }
    if a == b { return true }

    let minLen = min(a.count, b.count)
    let maxLen = max(a.count, b.count)
    guard minLen * 2 >= maxLen else { return false }

    let dist = editDistance(Array(a), Array(b))
    if maxLen >= 4 {
      if dist * 2 <= maxLen { return true }
    } else if dist <= 1 {
      return true
    }

    let pa = phoneticSkeleton(a)
    let pb = phoneticSkeleton(b)
    guard pa.count >= 2, pb.count >= 2, pa.first == pb.first else { return false }
    let pDist = editDistance(Array(pa), Array(pb))
    let pMax = max(pa.count, pb.count)
    return pDist * 3 <= pMax
  }

  static func hintedTerms(from hints: String) -> [String] {
    var terms: [String] = []
    for rawLine in hints.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.hasPrefix("Preferred spelling: ") {
        let term = String(line.dropFirst("Preferred spelling: ".count))
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty { terms.append(term) }
      } else if line.hasPrefix("In this context the user previously corrected "),
        let range = line.range(of: " to ", options: .backwards)
      {
        let term = String(line[range.upperBound...])
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty { terms.append(term) }
      }
    }
    return terms
  }

  private struct SpokenChar {
    let scalar: Unicode.Scalar
    let isASCII: Bool
    let startsWord: Bool
    var endsWord: Bool
  }

  private static func spokenChars(of text: String) -> [SpokenChar] {
    let folded = text.folding(
      options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
      locale: Locale(identifier: "en_US_POSIX"))
    var result: [SpokenChar] = []
    var sawSeparator = true
    for scalar in folded.unicodeScalars {
      if CharacterSet.alphanumerics.contains(scalar) {
        let isASCII = scalar.isASCII
        let scriptChanged = result.last.map { $0.isASCII != isASCII } ?? false
        if scriptChanged, !result.isEmpty {
          result[result.count - 1].endsWord = true
        }
        result.append(SpokenChar(
          scalar: scalar,
          isASCII: isASCII,
          startsWord: sawSeparator || scriptChanged,
          endsWord: false))
        sawSeparator = false
      } else {
        if !result.isEmpty { result[result.count - 1].endsWord = true }
        sawSeparator = true
      }
    }
    if !result.isEmpty { result[result.count - 1].endsWord = true }
    return result
  }

  private static func latinReading(_ text: String) -> String {
    let latin = text.applyingTransform(.toLatin, reverse: false)?.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: Locale(identifier: "en_US_POSIX")
    ) ?? text.lowercased()
    return String(latin.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) })
  }

  private static func phoneticSkeleton(_ latin: String) -> String {
    let letters = latin.filter { $0.isASCII && $0.isLetter }
    guard let first = letters.first else { return latin }
    func group(_ c: Character) -> Character? {
      for (i, set) in ["bfpv", "cgjkqsxz", "dt", "l", "mn", "r"].enumerated() where set.contains(c) {
        return Character(String(i + 1))
      }
      return nil
    }
    let head: Character = (first == "c" || first == "q") ? "k" : first
    var key = String(head)
    var prev = group(first)
    for c in letters.dropFirst() {
      let value = group(c)
      if let value, value != prev { key.append(value) }
      prev = value
    }
    return key
  }

  private static func editDistance<T: Equatable>(_ lhs: [T], _ rhs: [T]) -> Int {
    if lhs.isEmpty { return rhs.count }
    if rhs.isEmpty { return lhs.count }
    var prev = Array(0...rhs.count)
    var curr = [Int](repeating: 0, count: rhs.count + 1)
    for (i, a) in lhs.enumerated() {
      curr[0] = i + 1
      for (j, b) in rhs.enumerated() {
        let cost = a == b ? 0 : 1
        curr[j + 1] = min(prev[j + 1] + 1, curr[j] + 1, prev[j] + cost)
      }
      swap(&prev, &curr)
    }
    return prev[rhs.count]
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
