import Foundation

/// Recompute only unambiguous, whole-text operations. An empty list leaves the report at
/// the format checks, including when the input needs a different encoding or a larger budget.
enum TextResultAudit {
  static func verify(instruction: String, format: PythonScript.Format, inputs: [Data.SubSequence],
    output: String
  ) throws -> [String] {
    guard format == .txt || format == .md, let first = inputs.first else { return [] }
    try Task.checkCancellation()
    let request = instruction.folding(options: [.widthInsensitive, .caseInsensitive], locale: nil)
    if inputs.count > 1 { return try verifyMerge(request, inputs, output) }

    let upper = #"大写|\bupper[ -]?case\b"#
    let lower = #"小写|\blower[ -]?case\b"#
    let casing = #"转(?:换)?(?:成|为)?|改(?:成|为)|变(?:成|为)|英文字母|英文|字母|所有|全部|都|保留其[他它]字符|其[他它]字符(?:保持)?不变|\b(?:convert|turn|make|into|to|letters?|english|all)\b"#
    let isUpper = matches(request, upper)
    if isUpper != matches(request, lower), simple(request, [isUpper ? upper : lower, casing]) {
      guard first.count <= 32_000_000, let original = decoded(first) else { return [] }
      let expected: String
      if matches(request, #"英文|\benglish\b"#) {
        let letters: ClosedRange<UInt8> = isUpper ? 97...122 : 65...90
        let bytes = original.utf8.map { letters.contains($0) ? $0 ^ 32 : $0 }
        expected = String(decoding: bytes, as: UTF8.self)
      } else {
        expected = isUpper ? original.uppercased() : original.lowercased()
      }
      let target = isUpper ? "大写" : "小写"
      guard expected.utf8.elementsEqual(normalized(output).utf8) else {
        throw FileAuditFailure("结果与原文转为\(target)后的内容不符", dimension: "文本内容")
      }
      return ["全文转\(target)"]
    }
    return try verifyLines(request, first, output)
  }

  private static func verifyLines(_ request: String, _ input: Data, _ output: String) throws -> [String] {
    let distinct = #"去重(?:复的?行)?|(?:移除|删除|去掉|去除|过滤)重复的?行|\b(?:deduplicate|dedup|remove duplicate lines)\b"#
    let blank = #"(?:移除|删除|去掉|去除|过滤|去)(?:首尾空格和)?空白?行|\bremove (?:blank|empty) lines\b"#
    let trim = #"(?:移除|删除|去掉|去除|过滤|去)首尾空格|\btrim (?:each )?line[s]?\b"#
    let insensitive = #"忽略大小写|不区分大小写|\b(?:case[- ]insensitive(?:ly)?|ignoring case)\b"#
    let lines = #"(?:按|逐)行(?:处理)?|每行一项|保留第一次出现的(?:顺序|拼写(?:和原顺序)?)|保留(?:原来的|原有|原)?顺序|\blines\b"#
    let dedup = matches(request, distinct)
    let removeBlank = matches(request, blank)
    let strip = matches(request, trim)
    let ignoreCase = matches(request, insensitive)
    guard dedup || removeBlank, dedup || !ignoreCase,
      simple(request, [distinct, blank, trim, insensitive, lines]),
      input.count <= 8_000_000, let text = decoded(input) else { return [] }

    // Bound the set even for millions of tiny rows. A final newline terminates the
    // last row, whereas an empty line in the middle is real input.
    if dedup && !matches(request, #"行|\blines\b"#) && !text.contains("\n") { return [] }
    var rows = text.split(separator: "\n", maxSplits: 100_001, omittingEmptySubsequences: false)
    if rows.last?.isEmpty == true { rows.removeLast() }
    guard rows.count <= 100_000 else { return [] }
    var seen = Set<String>()
    var expected: [String] = []
    for (index, row) in rows.enumerated() {
      if index % 1024 == 0 { try Task.checkCancellation() }
      let line = strip ? row.trimmingCharacters(in: .whitespaces) : String(row)
      if removeBlank && line.allSatisfy(\.isWhitespace) { continue }
      if dedup {
        let key = ignoreCase ? line.folding(options: .caseInsensitive, locale: nil) : line
        if !seen.insert(key).inserted { continue }
      }
      expected.append(line)
    }
    let actual = normalized(output)
    let joined = expected.joined(separator: "\n")
    // Lists may use commas when the instruction does not specify lines.
    let commaList = dedup && !removeBlank && !matches(request, #"行|\blines\b"#) && !text.contains(",")
    guard actual == joined || actual == joined + "\n" || (commaList && actual == expected.joined(separator: ",")) else {
      throw FileAuditFailure(dedup ? "去重结果与原文逐行核对不符" : "去空行后仍有空行或其他内容被改动", dimension: "文本内容")
    }
    var checks: [String] = []
    if dedup { checks.append(ignoreCase ? "忽略大小写去重" : "按行去重") }
    if removeBlank { checks.append("去空行") }
    if strip { checks.append("去首尾空格") }
    return checks
  }

  private static func verifyMerge(_ request: String, _ inputs: [Data], _ output: String) throws -> [String] {
    let merge = #"合并|拼接|拼成|合成|合为|拼在一起|\b(?:combine|merge|join|concatenate)\b"#
    let order = #"按(?:原|原来|原有|文件|选中|选择)?的?顺序|依次|成|为|到|一起|\bin (?:the )?(?:original )?order\b"#
    let newline = #"(?:每份|文件)?之间换行|(?:每份|文件)?(?:之间)?用(?:一个|1个)?换行符?分隔|\bseparated by (?:one |a )?newline\b"#
    let noEnd = #"末尾不加换行符?|\bno trailing newline\b"#
    guard matches(request, merge), simple(request, [merge, order, newline, noEnd]) else { return [] }

    let singleBreak = matches(request, newline)
    let noTrailingBreak = matches(request, noEnd)
    let separators = (singleBreak ? ["\n"] : ["", "\n", "\n\n", "|", " ", ",", "\n---\n"]).map { Data($0.utf8) }
    let result = Data(normalized(output).utf8)
    let failure = FileAuditFailure("合并结果未按顺序保留每份原文或分隔方式不符", dimension: "文本内容")
    var offsets: Set<Int> = [0]
    for (index, input) in inputs.enumerated() {
      try Task.checkCancellation()
      guard input.count <= 32_000_000, let source = decoded(input), !source.isEmpty else { return [] }
      let part = Data(source.utf8)
      var trimmed = part
      while trimmed.last == 10 { trimmed.removeLast() }
      let gaps = index == 0 ? [Data()] : separators
      var next = Set<Int>()
      for offset in offsets {
        for gap in gaps where result.dropFirst(offset).starts(with: gap) {
          let start = offset + gap.count
          let tail = result.dropFirst(start)
          if !singleBreak && tail.starts(with: part) { next.insert(start + part.count) }
          if (singleBreak || trimmed.count < part.count) && tail.starts(with: trimmed) {
            next.insert(start + trimmed.count)
          }
        }
      }
      guard !next.isEmpty else { throw failure }
      offsets = next
    }
    guard !(noTrailingBreak && result.last == 10),
      offsets.contains(result.count) || (!noTrailingBreak && result.last == 10 && offsets.contains(result.count - 1))
    else { throw failure }
    return ["合并内容和顺序"]
  }

  private static func decoded(_ data: Data) -> String? {
    guard !data.contains(0), !data.starts(with: "%PDF-".utf8),
          let value = String(data: data, encoding: .utf8) else { return nil }
    return normalized(value.hasPrefix("\u{FEFF}") ? String(value.dropFirst()) : value)
  }

  private static func normalized(_ text: String) -> String {
    guard text.utf8.contains(13) else { return text }
    return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
  }

  private static func matches(_ text: String, _ pattern: String) -> Bool {
    text.range(of: pattern, options: .regularExpression) != nil
  }

  // Require every word to be accounted for. Negations, column selectors, filters,
  // translations and other qualifiers must never be mistaken for a plain transform.
  private static func simple(_ request: String, _ patterns: [String]) -> Bool {
    let context = #"请|帮我|麻烦|一下|把|将|对|这[些份个]?|选中|选择|的|中|里面?|内容|[多几一][份个]|两|每一?[份个]|逐个|逐份|分别|各自|文件|文本|文字|名单|并且|并|然后|再|输出|导出|保存为|格式|(?<![a-z])(?:utf-?8|txt|md|markdown|please|the|these|selected|text|files?|each|and|as|save|export|output|one|a|single)(?![a-z])"#
    var rest = request
    for pattern in patterns + [context, #"[\s,，。.!！、;；:]+"#] {
      rest = rest.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
    }
    return rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
}
