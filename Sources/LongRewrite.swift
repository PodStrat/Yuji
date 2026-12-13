import Foundation

enum WriterGenerationError: LocalizedError, Equatable {
  case promptTooLarge, truncated, incomplete, structureChanged, invalidPosition, invalidPlan

  var errorDescription: String? {
    switch self {
    case .promptTooLarge: "本次改写超出模型单次处理量，未改动原文"
    case .truncated: "改写结果未写完，未改动原文"
    case .incomplete: "生成未正常结束，未提交结果"
    case .structureChanged: "无法确认段落完整，未改动原文"
    case .invalidPosition: "原文里没有这段，请核对段落编号"
    case .invalidPlan: "未能生成有效的段落顺序，未写入草稿"
    }
  }
}

struct WriterTextStream {
  enum End { case finished, length, interrupted }

  private var text = ""
  private var end: End?

  mutating func append(_ chunk: String) { text += chunk }
  mutating func finish(_ reason: End) { end = reason }

  func result() throws -> String {
    switch end {
    case .finished: return text
    case .length: throw WriterGenerationError.truncated
    case .interrupted, nil: throw WriterGenerationError.incomplete
    }
  }
}

struct RewriteResult: Sendable {
  let text: String
  var segmented = false
}

enum LongRewrite {
  // This is a per-call working size, not a document limit. The model's actual
  // token count is checked separately after applying the full chat template.
  private static let workingCharacters = 2400

  static func parts(_ text: String, maxCharacters: Int = workingCharacters) -> [Substring] {
    precondition(maxCharacters > 0)
    var result: [Substring] = []
    var remainder = text[...]
    while !remainder.isEmpty {
      let head = remainder.prefix(maxCharacters)
      if head.endIndex == remainder.endIndex {
        result.append(remainder)
        break
      }
      let boundary = splitPoint(head, lowerBound: max(1, maxCharacters / 2)) ?? head.endIndex
      result.append(remainder[..<boundary])
      remainder = remainder[boundary...]
    }
    return result
  }

  // Prefer paragraphs, then lines, sentence ends, and word boundaries.
  private static func splitPoint(_ text: Substring, lowerBound: Int) -> String.Index? {
    var paragraph: String.Index?, line: String.Index?, sentence: String.Index?, space: String.Index?
    var previousNewline = false
    for (i, index) in text.indices.enumerated() {
      let character = text[index]
      let next = text.index(after: index)
      if i + 1 >= lowerBound {
        if character.isNewline {
          line = next
          if previousNewline { paragraph = next }
        }
        if "。！？.!?；;".contains(character) {
          if "。！？；".contains(character) || next == text.endIndex || text[next].isWhitespace {
            sentence = next
          }
        }
        if character.isWhitespace { space = next }
      }
      previousNewline = character.isNewline
    }
    return paragraph ?? line ?? sentence ?? space
  }

  // A fast path for edits that can preserve the existing paragraph layout.
  // Unknown requests are handled by the general sliding path, never by this list.
  static func canSplit(_ instruction: String) -> Bool {
    let request = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
    let pattern = #"(?ix)^\s*(?:(?:请|帮我|麻烦|请你)\s*)*(?:把\s*(?:这篇(?:文章)?|这段(?:文字|话)?|原文|全文|整篇(?:文章)?|所选文字|选中的文字)\s*)?(?:润色(?:一下)?|(?:帮我)?校对(?:一下)?|(?:修正|纠正|修复|修改)(?:(?:全文|原文|所有(?:的)?)(?:的)?)?(?:错别字|语法(?:错误)?|拼写(?:错误)?|病句)|(?:翻译|译|转|改)(?:成|为|到)(?:英文|中文|简体中文|繁体中文|日语|日文|韩语|韩文|法语|法文|德语|德文|西班牙语)|(?:语气)?(?:改得|写得|调整得)(?:更)?(?:正式|自然|口语化)(?:一点)?|(?:please\s+)?(?:proofread(?:\s+(?:this|the\s+text))?|fix\s+(?:the\s+)?(?:grammar|spelling)|translate\s+(?:(?:this|the\s+text)\s+)?(?:to|into)\s+(?:English|Chinese|Japanese|Korean|French|German|Spanish)))(?:吧)?[。！.!]?\s*$"#
    return request.range(of: pattern, options: .regularExpression) != nil
  }

  enum TaskKind: Equatable {
    case local, rolling, rollingSections, summary, title, reorder
    case deleteParagraph(Int), lastParagraphFirst, replaceLiteral(String, String)
  }

  static func taskKind(_ instruction: String, title: Bool = false) -> TaskKind {
    if title { return .title }
    if canSplit(instruction) { return .local }
    let request = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
    if request.range(of: #"(?i)^(?:(?:请|帮我)\s*)*(?:把|将)?(?:最后一段|末段)(?:移到|移至|放到|放在)(?:开头|最前面|第一段)[。！.!]?$|^(?:please\s+)?move the last paragraph to the (?:top|beginning)[.!]?$"#, options: .regularExpression) != nil {
      return .lastParagraphFirst
    }
    let replace = #"^(?:(?:请|帮我)\s*)*把(?:全文|原文|所有)?(?:中|里|中的|里的|的)?[“「\x22](.+?)[”」\x22](?:替换为|替换成|改成|改为)[“「\x22](.*?)[”」\x22][。！.!]?$"#
    if let match = try? NSRegularExpression(pattern: replace).firstMatch(in: request,
      range: NSRange(request.startIndex..., in: request)), let old = Range(match.range(at: 1), in: request),
      let new = Range(match.range(at: 2), in: request) {
      return .replaceLiteral(String(request[old]), String(request[new]))
    }
    let delete = #"(?i)^(?:(?:请|帮我)\s*)*(?:删除|删掉|删去)(?:第)?([1-9]\d*|[一二三四五六七八九十]{1,3})段[。！.!]?$"#
    if let match = try? NSRegularExpression(pattern: delete).firstMatch(in: request,
      range: NSRange(request.startIndex..., in: request)), let range = Range(match.range(at: 1), in: request),
      let index = paragraphNumber(String(request[range])) {
      return .deleteParagraph(index)
    }
    if request.range(of: #"(?i)逐(?:段|章|节)|每(?:一)?(?:段|章|节)|\b(?:each|per) (?:paragraph|chapter|section)\b"#,
      options: .regularExpression) != nil {
      return .rollingSections
    }
    if request.range(of: #"(?i)^(?:(?:请|帮我)\s*)*(?:把全文|把这篇文章|对全文)?(?:概括|总结|摘要|提炼要点)|^(?:please\s+)?(?:summari[sz]e|extract the key points)"#, options: .regularExpression) != nil {
      return .summary
    }
    if request.range(of: #"(?i)^(?:(?:请|帮我)\s*)*(?:把全文|把整篇文章|将全文|将整篇文章|对全文)?(?:重排|重新排序|重新组织段落|调整段落顺序)|^(?:please\s+)?reorder\b"#, options: .regularExpression) != nil {
      return .reorder
    }
    return .rolling
  }

  private static func paragraphNumber(_ value: String) -> Int? {
    if let number = Int(value) { return number }
    let digits = Array("零一二三四五六七八九")
    if value == "十" { return 10 }
    if value.count == 1, let one = value.first { return digits.firstIndex(of: one) }
    let sides = value.split(separator: "十", omittingEmptySubsequences: false)
    guard sides.count == 2, sides.allSatisfy({ $0.count <= 1 }) else { return nil }
    let tens = sides[0].isEmpty ? 1 : digits.firstIndex(of: sides[0].first!)
    let ones = sides[1].isEmpty ? 0 : digits.firstIndex(of: sides[1].first!)
    guard let tens, let ones else { return nil }
    return tens * 10 + ones
  }

  static func rebuildParagraphs(_ source: String, operation: TaskKind) throws -> String {
    if case .replaceLiteral(let old, let new) = operation {
      return source.replacingOccurrences(of: old, with: new, options: .literal)
    }
    let document = Paragraphs(source)
    switch operation {
    case .deleteParagraph(let index):
      guard document.bodies.indices.contains(index - 1) else { throw WriterGenerationError.invalidPosition }
      return document.joined(order: document.bodies.indices.filter { $0 != index - 1 })
    case .lastParagraphFirst:
      guard let last = document.bodies.indices.last else { return source }
      return document.joined(order: [last] + Array(document.bodies.indices.dropLast()))
    default:
      return source
    }
  }

  struct Paragraphs {
    let bodies: [String]
    let gaps: [String]
    let prefix: String
    let suffix: String

    init(_ source: String) {
      let lines = source.trimmingCharacters(in: .whitespacesAndNewlines)
        .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      // Prefer true paragraphs. If the text has no blank separators, treat
      // individual nonempty lines as paragraphs (common in plain-text editors).
      let hasBlank = lines.dropFirst().dropLast().contains { $0.allSatisfy(\.isWhitespace) }
      let delimiter = hasBlank ? #"\R(?:[\t ]*\R)+"# : #"\R"#
      let matches = (try? NSRegularExpression(pattern: delimiter))?.matches(in: source,
        range: NSRange(source.startIndex..., in: source)) ?? []
      var cursor = source.startIndex
      var pieces: [Range<String.Index>] = []
      for match in matches {
        guard let range = Range(match.range, in: source) else { continue }
        if cursor < range.lowerBound, source[cursor..<range.lowerBound].contains(where: { !$0.isWhitespace }) {
          pieces.append(cursor..<range.lowerBound)
        }
        cursor = range.upperBound
      }
      if cursor < source.endIndex, source[cursor...].contains(where: { !$0.isWhitespace }) {
        pieces.append(cursor..<source.endIndex)
      }
      bodies = pieces.map { String(source[$0]) }
      gaps = zip(pieces, pieces.dropFirst()).map { String(source[$0.upperBound..<$1.lowerBound]) }
      prefix = pieces.first.map { String(source[..<$0.lowerBound]) } ?? source
      suffix = pieces.last.map { String(source[$0.upperBound...]) } ?? ""
    }

    func joined(order: [Int]) -> String {
      guard let first = order.first else { return "" }
      var result = prefix + bodies[first]
      for (index, body) in order.dropFirst().enumerated() {
        result += (gaps.indices.contains(index) ? gaps[index] : "\n\n") + bodies[body]
      }
      return result + suffix
    }
  }

  struct Window {
    let text: String
    let preceding: String
    let following: String
    let offset: Int
    let documentLength: Int
    let firstParagraph: Int
    let number: Int
    let count: Int
  }

  static func slide(
    _ source: String, maxCharacters: Int = 1600, keepStructure: Bool,
    paragraphTasks: Bool = false, progress: (Int, Int) async -> Void = { _, _ in },
    generate: (Window) async throws -> String
  ) async throws -> String {
    let document = Paragraphs(source)
    let roots = paragraphTasks ? paragraphWindows(document, budget: maxCharacters) :
      parts(source, maxCharacters: maxCharacters).map(String.init)
    var result = ""
    var offset = 0
    let length = source.count
    var boundaries: [Int] = []
    var boundary = document.prefix.count
    for (index, body) in document.bodies.enumerated() {
      boundaries.append(boundary)
      boundary += body.count + (document.gaps.indices.contains(index) ? document.gaps[index].count : 0)
    }
    var paragraphIndex = 0
    await progress(0, roots.count)
    for (index, root) in roots.enumerated() {
      while boundaries.indices.contains(paragraphIndex + 1), boundaries[paragraphIndex + 1] <= offset {
        paragraphIndex += 1
      }
      let window = Window(text: root, preceding: String(result.suffix(200)),
        following: index + 1 < roots.count ? String(roots[index + 1].prefix(200)) : "",
        offset: offset, documentLength: length, firstParagraph: paragraphIndex + 1, number: index + 1, count: roots.count)
      result += try await editWindow(window, keepStructure: keepStructure,
        paragraphTasks: paragraphTasks, generate: generate)
      offset += root.count
      await progress(index + 1, roots.count)
    }
    try Task.checkCancellation()
    return result
  }

  private static func paragraphWindows(_ document: Paragraphs, budget: Int) -> [String] {
    guard !document.bodies.isEmpty else { return [document.prefix] }
    var roots: [String] = []
    var current = document.prefix
    for (index, body) in document.bodies.enumerated() {
      let gap = document.gaps.indices.contains(index) ? document.gaps[index] : document.suffix
      if !current.isEmpty, current.count + body.count > budget {
        roots.append(current)
        current = ""
      }
      current += body + gap
    }
    if !current.isEmpty { roots.append(current) }
    return roots
  }

  private static func editWindow(
    _ window: Window, keepStructure: Bool, paragraphTasks: Bool, generate: (Window) async throws -> String
  ) async throws -> String {
    try Task.checkCancellation()
    let text = window.text[...]
    guard let first = text.firstIndex(where: { !$0.isWhitespace }),
      let last = text.lastIndex(where: { !$0.isWhitespace }) else { return window.text }
    let body = text[first...last]
    let lead = String(text[..<first]), tail = String(text[text.index(after: last)...])
    let core = Window(text: String(body), preceding: window.preceding + lead,
      following: tail + window.following, offset: window.offset + lead.count,
      documentLength: window.documentLength, firstParagraph: window.firstParagraph, number: window.number, count: window.count)
    do {
      var edited = try await generate(core)
      if paragraphTasks {
        let original = Paragraphs(core.text)
        if original.bodies.count > 1 {
          let revised = Paragraphs(edited)
          guard original.bodies.count == revised.bodies.count else {
            throw WriterGenerationError.structureChanged
          }
          edited = revised.bodies.enumerated().map { index, text in
            text + (original.gaps.indices.contains(index) ? original.gaps[index] : "")
          }.joined()
        }
      } else if keepStructure, paragraphCount(body) != paragraphCount(edited[...]) {
        throw WriterGenerationError.structureChanged
      }
      try Task.checkCancellation()
      return lead + edited + tail
    } catch let error as WriterGenerationError {
      switch error {
      case .truncated, .promptTooLarge, .structureChanged:
        guard body.count > 1 else { throw error }
        let splits: [String]
        if paragraphTasks, Paragraphs(core.text).bodies.count > 1 {
          splits = paragraphWindows(Paragraphs(core.text), budget: body.count / 2)
        } else {
          if error == .structureChanged && paragraphCount(body) <= 1 { throw error }
          splits = parts(String(body), maxCharacters: body.count / 2).map(String.init)
        }
        var result = "", offset = core.offset
        for (index, part) in splits.enumerated() {
          let next = index + 1 < splits.count ? String(splits[index + 1].prefix(200)) : core.following
          result += try await editWindow(Window(text: part,
            preceding: String((core.preceding + result).suffix(200)), following: next,
            offset: offset, documentLength: core.documentLength, firstParagraph: core.firstParagraph, number: core.number, count: core.count),
            keepStructure: keepStructure, paragraphTasks: paragraphTasks, generate: generate)
          offset += part.count
        }
        return lead + result + tail
      case .incomplete, .invalidPosition, .invalidPlan: throw error
      }
    }
  }

  // Summaries form a bounded-fan-in tree. Every source region is visited,
  // and every reduction step strictly shrinks the number of notes.
  static func outline(
    _ source: String, maxCharacters: Int = 2000,
    progress: (Int, Int) async -> Void = { _, _ in },
    leaf: (String) async throws -> String, merge: ([String]) async throws -> String
  ) async throws -> String {
    let roots = parts(source, maxCharacters: maxCharacters)
    var notes: [String] = []
    await progress(0, roots.count)
    for (index, part) in roots.enumerated() {
      try Task.checkCancellation()
      if part.contains(where: { !$0.isWhitespace }) {
        notes.append(try await note(String(part), generate: leaf))
      }
      await progress(index + 1, roots.count)
    }
    return try await reduce(notes, merge: merge)
  }

  // Fallback notes are only context for later calls, never the user-facing
  // draft. Keep a bounded slice from every child instead of stopping the job
  // when the model cannot produce a compact intermediate note.
  private static func contextSpans(_ notes: [String], perNote: Int) -> String {
    notes.map { note in
      let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
      if text.count <= perNote { return text }
      return String(text.prefix(perNote / 2)) + " … " + String(text.suffix(perNote / 2))
    }.joined(separator: "\n")
  }

  private static func note(_ text: String, generate: (String) async throws -> String) async throws -> String {
    try Task.checkCancellation()
    do { return try await generate(text) }
    catch let error as WriterGenerationError where error == .truncated || error == .promptTooLarge {
      // Don't accept the partial generated summary. Use source excerpts only for
      // context; the main edit still reads every original window.
      return contextSpans([text], perNote: 360)
    }
  }

  private static func reduce(_ notes: [String], merge: ([String]) async throws -> String) async throws -> String {
    var level = notes
    while level.count > 1 {
      var next: [String] = []
      for start in stride(from: 0, to: level.count, by: 4) {
        try Task.checkCancellation()
        let batch = Array(level[start..<min(start + 4, level.count)])
        if batch.count == 1 { next.append(batch[0]); continue }
        do { next.append(try await merge(batch)) }
        catch let error as WriterGenerationError where error == .truncated || error == .promptTooLarge {
          next.append(contextSpans(batch, perNote: 140))
        }
      }
      level = next
    }
    try Task.checkCancellation()
    return level.first ?? ""
  }

  // For one-sentence-per-paragraph jobs, treat model output as candidates
  // rather than assuming line breaks or echoed copies define real sections.
  static func conciseSections(_ draft: String, source: String) throws -> String {
    let originals = Paragraphs(source).bodies
    let candidates = Paragraphs(draft).bodies
    let ids = originals.map(sectionIDs)
    if ids.allSatisfy({ $0.count == 1 }), Set(ids.compactMap(\.first)).count == ids.count {
      let grouped = Dictionary(grouping: candidates, by: sectionIDs)
      let selected = try ids.map { id -> String in
        guard let best = grouped[id]?.min(by: { $0.count < $1.count }) else {
          throw WriterGenerationError.structureChanged
        }
        return best
      }
      return selected.joined(separator: "\n\n")
    }
    if originals.count == 1, let first = candidates.first { return first }
    guard originals.count == candidates.count else { throw WriterGenerationError.structureChanged }
    return candidates.joined(separator: "\n\n")
  }

  private static let sectionID = try! NSRegularExpression(pattern: #"\b[A-Z][A-Z0-9]{0,11}-[0-9]+\b"#)
  private static func sectionIDs(_ text: String) -> [String] {
    sectionID.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
      Range($0.range, in: text).map { String(text[$0]) }
    }
  }

  static func parseSortKeys(_ response: String, count: Int) throws -> [Int] {
    let fields = response.split { $0.isWhitespace || $0 == "," || $0 == "，" }
    let values = fields.compactMap { Int($0) }
    guard fields.count == count, values.count == count, values.allSatisfy({ (0...99).contains($0) })
    else { throw WriterGenerationError.invalidPlan }
    return values
  }

  static func reorder(_ source: String, classify: ([String]) async throws -> [Int]) async throws -> String {
    let document = Paragraphs(source)
    var keys: [Int] = []
    for start in stride(from: 0, to: document.bodies.count, by: 8) {
      try Task.checkCancellation()
      let entries = document.bodies[start..<min(start + 8, document.bodies.count)]
      let excerpts = entries.map { paragraph in
        paragraph.count <= 320 ? paragraph : String(paragraph.prefix(220)) + " … " + String(paragraph.suffix(100))
      }
      keys += try await classifyBatch(excerpts, classify: classify)
    }
    try Task.checkCancellation()
    let order = keys.indices.sorted { keys[$0] == keys[$1] ? $0 < $1 : keys[$0] < keys[$1] }
    return document.joined(order: order)
  }

  private static func classifyBatch(_ texts: [String], classify: ([String]) async throws -> [Int]) async throws -> [Int] {
    try Task.checkCancellation()
    do {
      let keys = try await classify(texts)
      guard keys.count == texts.count && keys.allSatisfy({ (0...99).contains($0) }) else {
        throw WriterGenerationError.invalidPlan
      }
      return keys
    } catch let error as WriterGenerationError where error == .invalidPlan || error == .truncated || error == .promptTooLarge {
      guard texts.count > 1 else { throw error }
      let split = texts.count / 2
      let left = try await classifyBatch(Array(texts[..<split]), classify: classify)
      let right = try await classifyBatch(Array(texts[split...]), classify: classify)
      return left + right
    }
  }

  static func run(
    _ source: String, maxCharacters: Int = workingCharacters,
    progress: (Int, Int) async -> Void = { _, _ in },
    generate: (String) async throws -> String
  ) async throws -> String {
    try await slide(source, maxCharacters: maxCharacters, keepStructure: true, progress: progress) {
      try await generate($0.text)
    }
  }

  private static func paragraphCount(_ text: Substring) -> Int {
    var count = 0
    var continuing = false
    for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      let hasText = line.contains { !$0.isWhitespace }
      if hasText && !continuing { count += 1 }
      continuing = hasText
    }
    return count
  }

}
