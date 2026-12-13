import Foundation

@main struct LongRewriteChecks {
  enum Failure: Error { case check(String) }

  static func check(_ pass: Bool, _ name: String) throws {
    if !pass { throw Failure.check(name) }
  }

  static func main() async throws {
    var stream = WriterTextStream()
    stream.append("Beginning only")
    do {
      _ = try stream.result()
      throw Failure.check("Missing completion must not return a draft")
    } catch WriterGenerationError.incomplete {}
    stream.finish(.length)
    do {
      _ = try stream.result()
      throw Failure.check("Length stop must discard partial text")
    } catch WriterGenerationError.truncated {}
    stream.finish(.interrupted)
    do {
      _ = try stream.result()
      throw Failure.check("Interrupted stop must not return text")
    } catch WriterGenerationError.incomplete {}
    stream.append(" and the ending")
    stream.finish(.finished)
    try check(try stream.result() == "Beginning only and the ending", "Natural stop")

    let fixture = "  第一段😊。\n\n" + (0..<1_200).map {
      "Paragraph \($0): 👩🏽‍💻 Lab \($0), revision 2026.12.\r\n"
    }.joined() + "\n\t最后一段 e\u{301}。\n"
    let input = LongRewrite.parts(fixture)
    try check(input.count > 10 && input.joined() == fixture, "No aggregate length ceiling or lost boundaries")
    try check(LongRewrite.parts("标题\n\n正文第一句。", maxCharacters: 6).first == "标题\n\n", "Paragraph boundary")
    try check(LongRewrite.parts("👩🏽‍💻🇨🇳é", maxCharacters: 1).count == 3, "Grapheme boundary")
    var forcedSplits = 0
    var progress: [Int] = []
    let result = try await LongRewrite.run(fixture, progress: { completed, total in
      progress.append(completed)
    }) { text in
      if text.count > 400 { forcedSplits += 1; throw WriterGenerationError.truncated }
      if text.count > 200 { forcedSplits += 1; throw WriterGenerationError.promptTooLarge }
      return text
    }
    try check(result == fixture, "Targeted retry preserves all bytes, whitespace, order and final segment")
    try check(forcedSplits > 0 && progress == Array(0...input.count), "Progress counts completed top-level segments")
    let multi = "First paragraph.\n\nSecond paragraph."
    let preserved = try await LongRewrite.run(multi) { text in
      text == multi ? "First paragraph." : text
    }
    try check(preserved == multi, "Natural stop with a dropped paragraph must retry, not publish")
    var calls = 0
    do {
      _ = try await LongRewrite.run("abc def ghi", maxCharacters: 4) { part in
        calls += 1
        if calls == 2 { throw WriterGenerationError.incomplete }
        return part
      }
      throw Failure.check("Must reject the entire transaction after a failed middle section")
    } catch WriterGenerationError.incomplete {}
    try check(calls == 2, "No retries for an incomplete stream")
    do {
      _ = try await LongRewrite.run("👩🏽‍💻") { _ in throw WriterGenerationError.truncated }
      throw Failure.check("A single cluster may not retry forever")
    } catch WriterGenerationError.truncated {}

    let task = Task {
      try await LongRewrite.run(fixture) { _ in
        withUnsafeCurrentTask { $0?.cancel() }
        return "Do not deliver this"
      }
    }
    do {
      _ = try await task.value
      throw Failure.check("Cancelled job returned publishable output")
    } catch is CancellationError {}

    for safe in ["请帮我润色一下", "把整篇文章翻译成英文", "修正全文的语法错误",
      "please translate this to English", "Fix the spelling", "改得更正式一点"] {
      try check(LongRewrite.canSplit(safe), safe)
    }
    for unsafe in ["润色后删第二段", "删除第二段", "整篇重排", "翻译成英文，再总结", "不要润色", "总结成一句话"] {
      try check(!LongRewrite.canSplit(unsafe), unsafe)
    }
    let bigger = (1...500).map { "Paragraph \($0) topic and unique marker V-\($0)." }.joined(separator: "\r\n\r\n")
    let moved = try LongRewrite.rebuildParagraphs(bigger, operation: LongRewrite.taskKind("把最后一段移到开头"))
    let originalBodies = LongRewrite.Paragraphs(bigger).bodies
    try check(LongRewrite.Paragraphs(moved).bodies == [originalBodies[499]] + Array(originalBodies.dropLast()),
      "Global move must preserve all 500 paragraphs exactly once")
    let deleted = try LongRewrite.rebuildParagraphs(bigger, operation: LongRewrite.taskKind("删掉第十二段"))
    try check(LongRewrite.Paragraphs(deleted).bodies == originalBodies.enumerated().filter { $0.offset != 11 }.map(\.element),
      "Delete the actual global paragraph, not paragraph 12 in each window")
    let literal = LongRewrite.taskKind("把全文里的“V-”替换为“Q-”")
    try check(literal == .replaceLiteral("V-", "Q-"), "Recognize a literal replacement")
    try check(try LongRewrite.rebuildParagraphs(bigger, operation: literal) == bigger.replacingOccurrences(of: "V-", with: "Q-"),
      "Literal replacement covers the entire document")
    try check(LongRewrite.taskKind("总结全文") == .summary && LongRewrite.taskKind("总结每段") == .rollingSections
      && LongRewrite.taskKind("按自己的方式把过渡写得专业一点") == .rolling,
      "Unlisted or per-section edits must proceed rather than stop")

    for request in [
      "总结全文，但原文不要动，把摘要附在最后",
      "总结全文但原文不要动把摘要附在最后",
      "在文末补充一段摘要",
      "保留原文，附上摘要",
      "总结全文不用改原文最后加个摘要",
      "Summarize the document and append it",
      "Keep the original unchanged. Add a one-sentence summary at the end.",
    ] {
      try check(LongRewrite.taskKind(request) == .appendSummary, request)
    }
    for request in ["总结全文", "总结全文，不要追加摘要", "总结全文，不要在末尾追加摘要",
      "每段后面追加摘要", "把摘要放在开头", "写个摘要替换原文",
      "Summarize this. Do not add a summary at the end."] {
      try check(LongRewrite.taskKind(request) != .appendSummary, request)
    }

    try check(LongRewrite.summaryRequest("总结全文，但原文不要动，把摘要附在最后") == "总结全文"
      && LongRewrite.summaryRequest("总结全文但原文不要动把摘要附在最后") == "总结全文"
      && LongRewrite.summaryRequest("保留原文，附上摘要") == "保留原文，附上摘要"
      && LongRewrite.summaryRequest("总结全文，但原文不要动，把摘要附在最后，摘要用英文").hasSuffix("摘要用英文"),
      "Keep content instructions separate from delivery, including unpunctuated speech")

    let shortSource = "  原文 e\u{301} 👩🏽‍💻\r\n\t结尾  "
    let suffix = "核验摘要，保留结尾"
    let note = "摘要首尾保留"
    for (source, expectedSegmented) in [(shortSource, false), (fixture, true)] {
      var invocations: [Bool] = []
      var visited = ""
      let appended = try await LongRewrite.appendSummary(to: source) { segmented in
        invocations.append(segmented)
        if segmented {
          _ = try await LongRewrite.outline(source) { part in
            visited += part
            return note
          } merge: { _ in note }
        }
        return "\n \(suffix) \n"
      }
      try check(invocations == [expectedSegmented] && appended.segmented == expectedSegmented,
        "Short draft uses one pass, long draft uses one whole-document outline")
      try check(!expectedSegmented || Array(visited.utf8) == Array(source.utf8),
        "Long append visits the whole original including the last section")
      try check(appended.text.utf8.starts(with: source.utf8) && appended.requiresVerifiedTarget,
        "Original bytes and target check must survive appending")
      try check(appended.text.components(separatedBy: suffix).count == 2 && appended.text.hasSuffix(suffix),
        "One summary at the very end")
    }
    var retryModes: [Bool] = []
    let recovered = try await LongRewrite.appendSummary(to: "head\r\n\r\n") { segmented in
      retryModes.append(segmented)
      if !segmented { throw WriterGenerationError.truncated }
      return "tail"
    }
    try check(retryModes == [false, true] && recovered.text == "head\r\n\r\ntail",
      "Retry only via outline and respect existing newlines")
    let wrapped = try await LongRewrite.appendSummary(to: shortSource) { _ in
      #"{"summary":"真正的摘要","摘要":"不要重复的版本","original":"模型多返回的原文"}"#
    }
    try check(wrapped.text == shortSource + "\r\n\r\n真正的摘要", "Unwrap the summary once without leaking JSON")
    let withPreface = try await LongRewrite.appendSummary(to: shortSource) { _ in
      "复述的正文\n\n摘要：真正的摘要"
    }
    try check(withPreface.text == shortSource + "\r\n\r\n真正的摘要", "Do not append a prefaced second draft")
    let duplicateTail = try await LongRewrite.appendSummary(to: shortSource) { _ in
      "真正的摘要\n\n（摘要：重复的内容。）"
    }
    try check(duplicateTail.text == shortSource + "\r\n\r\n真正的摘要", "Remove a duplicate parenthetical summary")
    for invalid in ["\n ", shortSource + "\r\n" + suffix, shortSource, #"{"original":"not a summary"}"#] {
      do {
        _ = try await LongRewrite.appendSummary(to: shortSource) { _ in invalid }
        throw Failure.check("Blank or echoed summary cannot produce a paste")
      } catch WriterGenerationError.incomplete {}
    }
    do {
      _ = try await LongRewrite.appendSummary(to: fixture) { _ in throw WriterGenerationError.truncated }
      throw Failure.check("Truncated final summary cannot produce a paste")
    } catch WriterGenerationError.truncated {}

    let rolling = "alpha one.\n\nbeta two.\n\ngamma three."
    var windows: [LongRewrite.Window] = []
    let changed = try await LongRewrite.slide(rolling, maxCharacters: 12, keepStructure: false) {
      windows.append($0)
      return $0.text.uppercased()
    }
    try check(changed == rolling.uppercased(), "Only editable cores are emitted; neighbors never duplicate")
    try check(windows.count == 3 && windows[1].preceding.contains("ALPHA") && windows[1].following.contains("gamma")
      && windows.map(\.firstParagraph) == [1, 2, 3], "Both neighbors plus global paragraph coordinates")
    var seen = ""
    var fanIn: [Int] = []
    _ = try await LongRewrite.outline(bigger, maxCharacters: 100) { part in
      seen += part
      return String(part.prefix(18))
    } merge: { batch in
      fanIn.append(batch.count)
      return String(batch.joined(separator: " ").prefix(24))
    }
    try check(seen == bigger && fanIn.count > 1 && fanIn.allSatisfy { (2...4).contains($0) },
      "Summary visits all source, with bounded tree fan-in")

    let paragraphs = "Alpha fact\n\nBeta fact\n\nGamma fact"
    let singleNewline = try await LongRewrite.slide(paragraphs, keepStructure: false, paragraphTasks: true) { _ in
      "Alpha.\nBeta.\nGamma."
    }
    try check(singleNewline == "Alpha.\n\nBeta.\n\nGamma.", "Normalize model separators without rejecting complete output")
    let noLostParagraphs = try await LongRewrite.slide(paragraphs, keepStructure: false, paragraphTasks: true) { window in
      window.text.contains("\n\n") ? "Missing other paragraphs" : window.text.uppercased()
    }
    try check(noLostParagraphs == paragraphs.uppercased(), "Malformed batch retries complete individual paragraphs")
    let concise = try LongRewrite.conciseSections(
      "Item YJ-2 is brief.\n\nItem YJ-1 has a longer duplicate.\n\nItem YJ-1 is brief.",
      source: "Item YJ-1 original.\n\nItem YJ-2 original.")
    try check(concise == "Item YJ-1 is brief.\n\nItem YJ-2 is brief.", "Deduplicate selective summaries by original section ID")
    var fallbackLeaves = 0
    let fallback = try await LongRewrite.outline(rolling, maxCharacters: 12) { _ in
      fallbackLeaves += 1
      throw WriterGenerationError.truncated
    } merge: { _ in
      throw WriterGenerationError.truncated
    }
    try check(fallbackLeaves == 3 && fallback.contains("alpha") && fallback.contains("gamma"),
      "An over-budget intermediate note must not abort the whole job")
    let reordered = try await LongRewrite.reorder("Conclusion\n\nBody one\n\nOpening\n\nBody two") { excerpts in
      if excerpts.count > 2 { throw WriterGenerationError.invalidPlan }
      return excerpts.map { $0 == "Opening" ? 0 : ($0 == "Conclusion" ? 99 : 50) }
    }
    try check(reordered == "Opening\n\nBody one\n\nBody two\n\nConclusion",
      "Retry invalid sort batch; stable sort preserves paragraph text and tie order")
    print("Long rewrite checks passed")
  }
}
