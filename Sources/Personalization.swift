import Foundation
import NaturalLanguage
import SQLite3
import SwiftUI

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct Term: Identifiable {
  var id: Int64
  var word: String
  var heard: String
  var app: String
  var cues: Set<String>
  var count: Int
  var manual: Bool
}
struct RecordedFileTask: Codable, Equatable {
  let instruction: String
  let script: String?
  let isPython: Bool
  let summary: String
  let audit: String?
}

struct RecognitionEntry: Identifiable {
  let id: Int64
  let date: Date
  let app: String
  let mode: String
  let skill: String?
  let raw: String
  let draft: String?
  let corrected: String?
  let fileTask: RecordedFileTask?

  var latest: String {
    if let fileTask { return raw.isEmpty ? skill ?? fileTask.instruction : raw }
    return corrected ?? draft ?? raw
  }
}

struct Vocabulary {
  var terms: [Term]
  var styles: [String]
  var profileTerms: [String] = []
  var profileMemory: String = ""
  var profileDomains: String = ""
  private func ranked(_ candidates: [Term], app: String, text: String, tokens: Set<String>) -> [Term] {
    let folded = text.lowercased()
    let weighted = candidates.map { t -> (term: Term, weight: Int) in
      let relevant =
        ((!t.heard.isEmpty && folded.contains(t.heard.lowercased()))
          || folded.contains(t.word.lowercased()))
      let weight =
        (t.manual ? 8 : 0) + (t.app == app ? 8 : 0) + min(10, t.count)
        + 12 * min(4, t.cues.intersection(tokens).count) + (relevant ? 40 : 0)
      return (t, weight)
    }
    return weighted.sorted { a, b in
      a.weight == b.weight ? a.term.id > b.term.id : a.weight > b.weight
    }.map(\.term)
  }
  func recognitionTerms(app: String, context: String) -> [String] {
    var result: [String] = []
    var seenWords = Set<String>()
    func appendWord(_ word: String) {
      let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
      let key = trimmed.lowercased()
      guard !key.isEmpty, seenWords.insert(key).inserted else { return }
      result.append(trimmed)
    }
    if !terms.isEmpty {
      let tokens = Lexicon.words(context)
      // Reserve a few slots for newly learned names even in a blank editor or another app.
      let recent = terms.lazy.filter { !$0.heard.isEmpty }.prefix(4)
      let candidates = terms.filter { term in
        term.manual || !term.cues.isDisjoint(with: tokens) || (term.app == app && term.count >= 2)
      }
      let relevant = ranked(candidates, app: app, text: context, tokens: tokens)
      var seenIDs = Set<Int64>()
      for term in (Array(recent) + relevant) where seenIDs.insert(term.id).inserted {
        appendWord(term.word)
        if result.count >= 48 { return result }
      }
    }
    for term in profileTerms.prefix(20) {
      appendWord(term)
      if result.count >= 48 { break }
    }
    return result
  }
  func hints(
    app: String, text: String, includeManual: Bool = false, includeStyleMemory: Bool = true
  ) -> String {
    var lines: [String] = []
    var seenWords = Set<String>()
    if !terms.isEmpty {
      let context = Lexicon.words(text)
      let relevant = terms.filter { t in
        // Offer manual spellings even when ASR missed the word. Learned substitutions
        // still need matching context. Rank actual mentions ahead of suggestions.
        (includeManual && t.manual)
          || text.localizedCaseInsensitiveContains(t.word)
          || (!t.heard.isEmpty && text.localizedCaseInsensitiveContains(t.heard)
            && (!t.cues.isDisjoint(with: context)
              || t.heard.caseInsensitiveCompare(t.word) == .orderedSame))
      }
      let candidates = ranked(relevant, app: app, text: text, tokens: context).prefix(12)
      for t in candidates {
        seenWords.insert(t.word.lowercased())
        lines.append(
          t.heard.isEmpty || (includeManual && t.manual)
            ? "Preferred spelling: " + t.word
            : "In this context the user previously corrected " + t.heard + " to " + t.word)
      }
    }
    if !profileTerms.isEmpty {
      for matched in Self.matchingProfileTerms(profileTerms, in: text, excluding: seenWords).prefix(6) {
        seenWords.insert(matched.word.lowercased())
        if let heard = matched.heard {
          if includeStyleMemory {
            lines.append("同音术语参考：若语境符合，可将「\(heard)」写作「\(matched.word)」")
          } else {
            lines.append("If context fits, \(heard) refers to \(matched.word)")
          }
        } else {
          lines.append("Preferred spelling: " + matched.word)
        }
      }
    }
    lines += styles
    if includeStyleMemory {
      let memory = profileMemory.trimmingCharacters(in: .whitespacesAndNewlines)
      if !memory.isEmpty {
        lines.append("语言偏好：" + memory)
      }
    } else {
      let domains = profileDomains.trimmingCharacters(in: .whitespacesAndNewlines)
      if !domains.isEmpty {
        lines.append("Domain terminology context (only disambiguate matching domain terms; keep natural everyday phrasing otherwise): " + domains)
      }
    }
    return lines.joined(separator: "\n")
  }

  private static let spokenLetterReadings: [Character: Set<String>] = [
    "a": ["ai", "ei", "a"],
    "b": ["bi"],
    "c": ["xi", "sai", "si"],
    "d": ["di"],
    "e": ["yi"],
    "f": ["ai", "fu", "efu", "aifu"],
    "g": ["ji"],
    "h": ["ei", "ai", "qi", "chi"],
    "i": ["ai"],
    "j": ["jie", "zhei"],
    "k": ["kei", "kai"],
    "l": ["ai", "le", "ao", "er"],
    "m": ["ai", "mu", "en"],
    "n": ["en"],
    "o": ["ou", "o"],
    "p": ["pi"],
    "q": ["qiu"],
    "r": ["a", "er"],
    "s": ["si", "ai", "aisi"],
    "t": ["ti"],
    "u": ["you"],
    "v": ["wei"],
    "w": ["da"],
    "x": ["ai", "ke", "si"],
    "y": ["wai"],
    "z": ["zei", "zi"],
  ]

  private struct ProfileTermMatch {
    let word: String
    let heard: String?
  }

  private static let maxHanWindowTextLength = 1200

  private static func matchingProfileTerms(
    _ terms: [String], in text: String, excluding: Set<String>
  ) -> [ProfileTermMatch] {
    let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedText.isEmpty else { return [] }

    // Precompute clean ASCII technical words (preserving leading '@', never swallowing trailing '.' or '-') and bounded Han windows once per utterance.
    let asciiWords: [(raw: String, lower: String, sound: String)] =
      BilingualText.matches(#"(?<![A-Za-z0-9_])@?[A-Za-z][A-Za-z0-9_+#]*(?:[.-][A-Za-z0-9_+#]+)*"#, trimmedText).compactMap { match in
        let raw = (trimmedText as NSString).substring(with: match.range)
        let stripped = raw.hasPrefix("@") ? String(raw.dropFirst()) : raw
        guard (2...34).contains(stripped.count) else { return nil }
        let lower = stripped.lowercased()
        return (raw, lower, Lexicon.phonetic(lower))
      }

    var hanWindowsByLength: [Int: [(chunk: String, latin: String, sound: String, syllables: [String])]] = [:]
    if trimmedText.count <= Self.maxHanWindowTextLength {
      let hanRuns = BilingualText.matches(#"[\p{Han}]{2,}"#, trimmedText).map {
        Array((trimmedText as NSString).substring(with: $0.range))
      }
      var charPinyinCache: [Character: String] = [:]
      func charPinyin(_ c: Character) -> String {
        if let cached = charPinyinCache[c] { return cached }
        let key = Lexicon.latinKey(String(c))
        charPinyinCache[c] = key
        return key
      }
      for length in 2...6 {
        var windows: [(chunk: String, latin: String, sound: String, syllables: [String])] = []
        var seen = Set<String>()
        for run in hanRuns where run.count >= length {
          for start in 0...(run.count - length) {
            let slice = run[start..<(start + length)]
            let chunk = String(slice)
            guard seen.insert(chunk).inserted else { continue }
            let syllables = slice.map(charPinyin)
            let latin = syllables.joined()
            guard !latin.isEmpty else { continue }
            windows.append((chunk, latin, Lexicon.phoneticFromLatin(latin), syllables))
          }
        }
        if !windows.isEmpty { hanWindowsByLength[length] = windows }
      }
    }

    var matched: [ProfileTermMatch] = []
    var seen = excluding
    func emit(_ word: String, heard: String? = nil) {
      let key = word.lowercased()
      guard seen.insert(key).inserted else { return }
      matched.append(ProfileTermMatch(word: word, heard: heard))
    }

    func isHanScalar(_ scalar: UnicodeScalar) -> Bool {
      (0x3400...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
    }
    func hasHan(_ s: String) -> Bool {
      s.unicodeScalars.contains(where: isHanScalar)
    }
    func isPureHan(_ s: String) -> Bool {
      !s.isEmpty && s.unicodeScalars.allSatisfy(isHanScalar)
    }
    func isEligibleSubToken(_ sub: String) -> Bool {
      let stripped = sub.hasPrefix("@") ? String(sub.dropFirst()) : sub
      if stripped.count >= 3 { return true }
      guard stripped.count == 2 else { return false }
      return stripped.allSatisfy { $0.isASCII && $0.isUppercase }
        || stripped.contains { $0.isNumber || "+#".contains($0) }
    }
    func extractASCIISubTokens(from text: String) -> [String] {
      BilingualText.matches(#"(?<![A-Za-z0-9_])@?[A-Za-z][A-Za-z0-9_+#]*(?:[.-][A-Za-z0-9_+#]+)*"#, text).compactMap { match in
        let token = (text as NSString).substring(with: match.range)
        return isEligibleSubToken(token) ? token : nil
      }
    }

    func asciiBoundaryPattern(for term: String, forbidLeadingAt: Bool = false) -> String {
      let escaped = NSRegularExpression.escapedPattern(for: term)
      let firstIsWord = term.first.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } ?? false
      let lastIsWord = term.last.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } ?? false
      let prefix: String
      if firstIsWord {
        prefix = forbidLeadingAt ? "(?<![A-Za-z0-9_@])" : "(?<![A-Za-z0-9_])"
      } else if term.hasPrefix("@") {
        prefix = "(?<![A-Za-z0-9_])"
      } else {
        prefix = ""
      }
      let suffix = lastIsWord ? "(?![A-Za-z0-9_])" : ""
      return prefix + escaped + suffix
    }

    func asciiWholeMatches(_ term: String, forbidLeadingAt: Bool = false) -> [String] {
      let pattern = "(?i)" + asciiBoundaryPattern(for: term, forbidLeadingAt: forbidLeadingAt)
      return BilingualText.matches(pattern, trimmedText).map {
        (trimmedText as NSString).substring(with: $0.range)
      }
    }

    func isHanHomophone(_ heard: String, target: String) -> Bool {
      guard heard != target else { return false }
      let chars = Array(target)
      guard (2...6).contains(chars.count) else { return false }
      let heardLatin = Lexicon.latinKey(heard)
      let targetLatin = Lexicon.latinKey(target)
      guard !heardLatin.isEmpty, !targetLatin.isEmpty else { return false }
      let maxDist = chars.count >= 3 ? 1 : 0
      return heardLatin == targetLatin
        || (maxDist > 0 && abs(heardLatin.count - targetLatin.count) <= maxDist
          && BilingualText.distance(heardLatin, targetLatin) <= maxDist)
    }

    func matchMixedAdjacentHan(_ term: String) -> String? {
      guard trimmedText.count <= Self.maxHanWindowTextLength else { return nil }
      let nsTerm = term as NSString
      let nsText = trimmedText as NSString
      if let parts = BilingualText.matches(#"^(@?[A-Za-z0-9][A-Za-z0-9_+#./-]*)\s*([\p{Han}]{2,6})$"#, term).first {
        let asciiPart = nsTerm.substring(with: parts.range(at: 1))
        let hanPart = nsTerm.substring(with: parts.range(at: 2))
        let hanLen = Array(hanPart).count
        let pattern = "(?i)" + asciiBoundaryPattern(for: asciiPart) + #"\s*([\p{Han}]{\#(hanLen)})"#
        for match in BilingualText.matches(pattern, trimmedText) {
          let hanFound = nsText.substring(with: match.range(at: 1))
          if isHanHomophone(hanFound, target: hanPart) {
            return nsText.substring(with: match.range)
          }
        }
      }
      if let parts = BilingualText.matches(#"^([\p{Han}]{2,6})\s*(@?[A-Za-z0-9][A-Za-z0-9_+#./-]*)$"#, term).first {
        let hanPart = nsTerm.substring(with: parts.range(at: 1))
        let asciiPart = nsTerm.substring(with: parts.range(at: 2))
        let hanLen = Array(hanPart).count
        let pattern = #"(?i)([\p{Han}]{\#(hanLen)})\s*"# + asciiBoundaryPattern(for: asciiPart)
        for match in BilingualText.matches(pattern, trimmedText) {
          let hanFound = nsText.substring(with: match.range(at: 1))
          if isHanHomophone(hanFound, target: hanPart) {
            return nsText.substring(with: match.range)
          }
        }
      }
      return nil
    }

    func matchMixedWholeCasing(_ term: String) -> Bool {
      let compactClean = term.filter { !$0.isWhitespace }
      let segments = term.split(whereSeparator: \.isWhitespace).map { String($0) }
      guard !segments.isEmpty else { return false }
      let escapedBody = segments.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: #"\s*"#)
      let firstIsWord = term.first.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } ?? false
      let lastIsWord = term.last.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } ?? false
      let prefix = firstIsWord || term.hasPrefix("@") ? "(?<![A-Za-z0-9_])" : ""
      let suffix = lastIsWord ? "(?![A-Za-z0-9_])" : ""
      let pattern = "(?i)" + prefix + escapedBody + suffix
      let nsText = trimmedText as NSString
      for match in BilingualText.matches(pattern, trimmedText) {
        let found = nsText.substring(with: match.range)
        if found.filter({ !$0.isWhitespace }) != compactClean {
          return true
        }
      }
      return false
    }

    func matchHanTerm(_ term: String) -> String? {
      let chars = Array(term)
      guard (2...6).contains(chars.count), let windows = hanWindowsByLength[chars.count] else { return nil }
      let targetLatin = Lexicon.latinKey(term)
      guard !targetLatin.isEmpty else { return nil }
      let maxDist = chars.count >= 3 ? 1 : 0
      return windows.first { window in
        window.chunk != term
          && (window.latin == targetLatin
            || (maxDist > 0 && abs(window.latin.count - targetLatin.count) <= maxDist
              && BilingualText.distance(window.latin, targetLatin) <= maxDist))
      }?.chunk
    }

    func matchSpokenAcronym(_ acronym: String) -> String? {
      let letters = Array(acronym.lowercased())
      guard (3...5).contains(letters.count),
        let windows = hanWindowsByLength[letters.count]
      else { return nil }
      return windows.first { window in
        guard window.syllables.count == letters.count else { return false }
        for (syllable, letter) in zip(window.syllables, letters) {
          guard let allowed = spokenLetterReadings[letter], allowed.contains(syllable) else {
            return false
          }
        }
        return true
      }?.chunk
    }

    func matchASCIIToken(_ token: String) -> (matched: Bool, heard: String?) {
      let stripped = token.hasPrefix("@") ? String(token.dropFirst()) : token
      let lower = stripped.lowercased()
      guard lower.count >= 2 else { return (false, nil) }

      let exactMatches = asciiWholeMatches(token)
      if exactMatches.contains(where: { $0 != token }) {
        return (true, nil)
      }
      let hasVerbatimToken = !exactMatches.isEmpty

      if stripped != token, let bare = asciiWholeMatches(stripped, forbidLeadingAt: true).first {
        return (true, bare)
      }

      let targetSound = Lexicon.phonetic(lower)
      let minFuzzyLength = hasVerbatimToken ? 6 : 4
      if let word = asciiWords.first(where: { word in
        if !token.hasPrefix("@"), word.raw.hasPrefix("@") { return false }
        if word.raw == token { return false }
        return word.lower == lower
          || (lower.count >= minFuzzyLength && word.sound == targetSound
            && BilingualText.distance(word.lower, lower) <= 2)
      }) {
        return (true, word.lower == lower ? nil : word.raw)
      }
      if hasVerbatimToken { return (false, nil) }

      // Match spoken Chinese transliterations of English technical terms (e.g. "爱皮爱" -> "API", "西皮优" -> "CPU", "破的" -> "Pod").
      let isAcronym = stripped.allSatisfy { $0.isUppercase && $0.isASCII } && (3...5).contains(stripped.count)
      if isAcronym {
        if let heard = matchSpokenAcronym(stripped) { return (true, heard) }
        return (false, nil)
      }
      guard lower.count >= 3, targetSound.count >= 2 else { return (false, nil) }
      let maxDist = lower.count <= 3 ? 1 : 2
      let candidateLengths = Array(2...min(5, lower.count + 1))
      for length in candidateLengths {
        guard let windows = hanWindowsByLength[length] else { continue }
        for window in windows where window.sound == targetSound {
          if BilingualText.distance(window.latin, lower) <= maxDist {
            return (true, window.chunk)
          }
        }
      }
      return (false, nil)
    }

    for term in terms {
      let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty else { continue }
      if isPureHan(clean) {
        // Skip Han terms already spelled verbatim in the transcript; surface only homophone candidates.
        if !trimmedText.contains(clean), let heard = matchHanTerm(clean) {
          emit(clean, heard: heard)
        }
      } else if hasHan(clean) {
        // Mixed Han + ASCII terms (e.g. "gRPC 接口", "PCI 支架", "Go 语言", "冠脉 CT"):
        // 1. Catch adjacent Han homophones anchored by the term's ASCII part.
        if let heard = matchMixedAdjacentHan(clean) {
          emit(clean, heard: heard)
          continue
        }
        // 2. Check eligible English technical sub-tokens.
        var matchedSub = false
        for sub in extractASCIISubTokens(from: clean) {
          let subMatch = matchASCIIToken(sub)
          if subMatch.matched {
            emit(sub, heard: subMatch.heard)
            matchedSub = true
          }
        }
        // 3. Fallback for mixed terms with short/digit-led/slash ASCII parts (e.g. "Go 语言", "3D 建模", "A/B 测试").
        if !matchedSub, matchMixedWholeCasing(clean) {
          emit(clean)
        }
      } else {
        let m = matchASCIIToken(clean)
        if m.matched {
          emit(clean, heard: m.heard)
          continue
        }
        // Also check individual technical sub-tokens in compound terms like "REST API" or "async/await".
        let parts = clean.split { $0.isWhitespace || $0 == "/" }
        if parts.count > 1 {
          for part in parts {
            let sub = String(part)
            guard isEligibleSubToken(sub) else { continue }
            let subMatch = matchASCIIToken(sub)
            if subMatch.matched { emit(sub, heard: subMatch.heard) }
          }
        }
      }
    }
    return matched
  }
}
final class Lexicon: ObservableObject {
  static let storageURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Yuji", isDirectory: true).appendingPathComponent("Vocabulary.sqlite")
  @Published private(set) var terms: [Term] = []
  @Published private(set) var historyRevision = 0
  @Published var storageError: String?
  var onCorrection: ((Int64, String) -> Void)?
  private var db: OpaquePointer?
  private var stylesByApp: [String: [String]] = [:]
  init(at custom: URL? = nil) {
    do {
      let url = custom ?? Self.storageURL
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw VoiceError("无法打开本地词典。") }
      sqlite3_busy_timeout(db, 1000)
      try? execute("PRAGMA journal_mode = WAL")
      try execute(
        "CREATE TABLE IF NOT EXISTS terms(id INTEGER PRIMARY KEY, word TEXT UNIQUE COLLATE NOCASE, heard TEXT NOT NULL DEFAULT '', app TEXT NOT NULL DEFAULT '', cues TEXT NOT NULL DEFAULT '', evidence INTEGER DEFAULT 1, manual INTEGER DEFAULT 0)"
      )
      var hasLearnedAt = false
      try query("PRAGMA table_info(terms)") { row in
        if String(cString: sqlite3_column_text(row, 1)) == "learnedAt" { hasLearnedAt = true }
      }
      if !hasLearnedAt {
        try execute("ALTER TABLE terms ADD COLUMN learnedAt REAL NOT NULL DEFAULT 0")
      }
      try execute(
        "CREATE TABLE IF NOT EXISTS style(app TEXT, kind TEXT, hits INTEGER, PRIMARY KEY(app,kind))"
      )
      try execute(
        """
        CREATE TABLE IF NOT EXISTS recognition(
          id INTEGER PRIMARY KEY AUTOINCREMENT, created REAL NOT NULL, app TEXT NOT NULL,
          mode TEXT NOT NULL, raw TEXT NOT NULL, draft TEXT, corrected TEXT, skill TEXT, fileTask TEXT)
        """)
      var columns = Set<String>()
      try query("PRAGMA table_info(recognition)") { row in
        columns.insert(String(cString: sqlite3_column_text(row, 1)))
      }
      if !columns.contains("skill") { try execute("ALTER TABLE recognition ADD COLUMN skill TEXT") }
      if !columns.contains("fileTask") { try execute("ALTER TABLE recognition ADD COLUMN fileTask TEXT") }
      reload()
    } catch { storageError = error.localizedDescription }
  }
  deinit { sqlite3_close(db) }
  private func query(
    _ sql: String, _ values: [String] = [], _ row: ((OpaquePointer) -> Void)? = nil
  ) throws {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      throw VoiceError("无法读取本地词典。")
    }
    defer { sqlite3_finalize(stmt) }
    for (i, v) in values.enumerated() { sqlite3_bind_text(stmt, Int32(i + 1), v, -1, transient) }
    while true {
      switch sqlite3_step(stmt) {
      case SQLITE_ROW: row?(stmt)
      case SQLITE_DONE: return
      default: throw VoiceError(String(cString: sqlite3_errmsg(db)))
      }
    }
  }
  private func execute(_ sql: String, _ values: [String] = []) throws {
    try query(sql, values)
    if storageError != nil { storageError = nil }
  }
  func record(raw: String, mode: VoiceMode, app: String) -> Int64? {
    do {
      try execute(
        "INSERT INTO recognition(created,app,mode,raw) VALUES(?,?,?,?)",
        [String(Date().timeIntervalSince1970), app, mode.rawValue, raw])
      let id = sqlite3_last_insert_rowid(db)
      historyRevision += 1
      return id
    } catch {
      storageError = error.localizedDescription
      return nil
    }
  }
  // Older rows may include a script. New tasks keep only the request and result details.
  func recordFileTask(request: String, summary: String, audit: String? = nil) {
    do {
      let task = RecordedFileTask(instruction: request, script: nil, isPython: true,
        summary: summary, audit: audit)
      let json = String(decoding: try JSONEncoder().encode(task), as: UTF8.self)
      try execute(
        """
        INSERT INTO recognition(created,app,mode,raw,fileTask)
        VALUES(?, 'com.apple.finder', 'file', ?, ?)
        """, [String(Date().timeIntervalSince1970), request, json])
      historyRevision += 1
    } catch { storageError = error.localizedDescription }
  }

  func saveDraft(_ text: String, id: Int64) {
    do {
      try execute("UPDATE recognition SET draft=? WHERE id=? AND mode <> 'file'", [text, String(id)])
      historyRevision += 1
    } catch { storageError = error.localizedDescription }
  }
  func history(before: Int64 = Int64.max) -> [RecognitionEntry] {
    var rows: [RecognitionEntry] = []
    do {
      try query(
        "SELECT id,created,app,mode,raw,draft,corrected,skill,fileTask FROM recognition WHERE id<? ORDER BY id DESC LIMIT 51",
        [String(before)]
      ) { s in
        func value(_ i: Int32) -> String? { sqlite3_column_text(s, i).map { String(cString: $0) } }
        let task = value(8).flatMap { try? JSONDecoder().decode(RecordedFileTask.self, from: Data($0.utf8)) }
        rows.append(
          RecognitionEntry(
            id: sqlite3_column_int64(s, 0),
            date: Date(timeIntervalSince1970: sqlite3_column_double(s, 1)), app: value(2)!,
            mode: value(3)!, skill: value(7),
            raw: value(4)!, draft: value(5), corrected: value(6), fileTask: task))
      }
    } catch { storageError = error.localizedDescription }
    return rows
  }
  func correct(
    id: Int64, original: String, corrected: String, app: String, learn: Bool,
    preferredName: String? = nil
  ) {
    do {
      try execute(
        "UPDATE recognition SET corrected=NULLIF(?,COALESCE(draft,raw)) WHERE id=? AND mode <> 'file' AND COALESCE(corrected,draft,raw)=?",
        [corrected, String(id), original])
      guard sqlite3_changes(db) == 1 else { return }
      onCorrection?(id, corrected)
      if let preferredName { add([preferredName]) }
      if learn { observe(original: original, corrected: corrected, app: app) }
      historyRevision += 1
    } catch { storageError = error.localizedDescription }
  }
  func deleteRecord(_ id: Int64) {
    do {
      try execute("DELETE FROM recognition WHERE id=?", [String(id)])
      historyRevision += 1
    } catch { storageError = error.localizedDescription }
  }
  private func reload() {
    var list: [Term] = []
    try? query(
      "SELECT id,word,heard,app,cues,evidence,manual FROM terms ORDER BY learnedAt DESC,id DESC"
    ) { s in
      func value(_ i: Int32) -> String { String(cString: sqlite3_column_text(s, i)) }
      list.append(
        Term(
          id: sqlite3_column_int64(s, 0), word: value(1), heard: value(2), app: value(3),
          cues: Set(value(4).components(separatedBy: "|").filter { !$0.isEmpty }),
          count: Int(sqlite3_column_int(s, 5)), manual: sqlite3_column_int(s, 6) != 0))
    }
    terms = list
    reloadStyles()
  }
  private func reloadStyles() {
    var map: [String: [String]] = [:]
    try? query("SELECT app, kind FROM style WHERE hits>=3") { s in
      guard let appPtr = sqlite3_column_text(s, 0),
        let kindPtr = sqlite3_column_text(s, 1)
      else { return }
      map[String(cString: appPtr), default: []].append(String(cString: kindPtr))
    }
    stylesByApp = map
  }
  func snapshot(
    app: String,
    profileTerms: [String] = [],
    profileMemory: String = "",
    profileDomains: String = ""
  ) -> Vocabulary {
    Vocabulary(
      terms: terms,
      styles: stylesByApp[app] ?? [],
      profileTerms: profileTerms,
      profileMemory: profileMemory,
      profileDomains: profileDomains)
  }
  func add(_ words: [String]) {
    do {
      try execute("BEGIN")
      for value in words {
        let w = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty, w.count <= 96 else { continue }
        try execute(
          "INSERT INTO terms(word,manual) VALUES(?,1) ON CONFLICT(word) DO UPDATE SET word=excluded.word,manual=1",
          [w])
      }
      try execute("COMMIT")
      reload()
    } catch {
      try? execute("ROLLBACK")
      storageError = error.localizedDescription
    }
  }
  func rename(_ id: Int64, _ word: String) {
    let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !w.isEmpty, w.count <= 96 else { return }
    do {
      try execute("UPDATE terms SET word=?,manual=1 WHERE id=?", [w, String(id)])
      reload()
    } catch { storageError = error.localizedDescription }
  }
  func delete(_ id: Int64) {
    try? execute("DELETE FROM terms WHERE id=?", [String(id)])
    reload()
  }
  func forgetStyle() {
    try? execute("DELETE FROM style")
    stylesByApp = [:]
  }
  static func words(_ text: String) -> Set<String> {
    let tokenizer = NLTokenizer(unit: .word)
    tokenizer.string = text
    var out = Set<String>()
    tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { r, _ in
      let word = text[r].lowercased()
      if word.count > 1
        && ![
          "the", "and", "this", "that", "please", "about", "with", "from", "have", "今天", "这个", "一下",
          "一个",
        ].contains(word)
      {
        out.insert(word)
      }
      return true
    }
    return out
  }
  static func difference(_ a: String, _ b: String) -> (String, String) {
    let x = Array(a)
    let y = Array(b)
    var left = 0
    var tail = 0
    while left < min(x.count, y.count) && x[left] == y[left] { left += 1 }
    while tail < min(x.count, y.count) - left && x[x.count - 1 - tail] == y[y.count - 1 - tail] {
      tail += 1
    }
    // Include the rest of an English identifier when only a letter or its case changed.
    func latin(_ c: Character) -> Bool {
      c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-")
    }
    if (left < x.count && latin(x[left])) || (left < y.count && latin(y[left])) {
      while left > 0 && latin(x[left - 1]) { left -= 1 }
      while tail > 0 && latin(x[x.count - tail]) { tail -= 1 }
    }
    return (String(x[left..<x.count - tail]), String(y[left..<y.count - tail]))
  }
  static func latinKey(_ value: String) -> String {
    let latin =
      value.applyingTransform(.toLatin, reverse: false)?.folding(
        options: [.caseInsensitive, .diacriticInsensitive],
        locale: Locale(identifier: "en_US_POSIX")
      ).lowercased() ?? value.lowercased()
    return String(latin.filter { $0.isASCII && $0.isLetter })
  }

  static func phoneticFromLatin(_ letters: String) -> String {
    guard let first = letters.first else { return "" }
    func group(_ c: Character) -> Character? {
      for (i, set) in ["bfpv", "cgjkqsxz", "dt", "l", "mn", "r"].enumerated() where set.contains(c)
      { return Character(String(i + 1)) }
      return nil
    }
    var key = String(first)
    var prev = group(first)
    for c in letters.dropFirst() {
      let value = group(c)
      if let value, value != prev { key.append(value) }
      prev = value
    }
    return key
  }

  // A lexical confusion is evidence only when its sound or spelling is close.
  // This keeps content edits (e.g. 明天 → 后天) out of the personal dictionary.
  static func phonetic(_ value: String) -> String {
    let letters = latinKey(value)
    guard !letters.isEmpty else { return value.lowercased() }
    return phoneticFromLatin(letters)
  }
  func observe(original: String, corrected: String, app: String) {
    guard original != corrected, !corrected.isEmpty, max(original.count, corrected.count) < 12000
    else { return }

    let style: String?
    if !original.contains("\n") && corrected.contains("\n") {
      style = "Prefer clear paragraph or list breaks for enumerations."
    } else if !original.contains("%") && corrected.contains("%") && original.contains("百分之") {
      style = "Prefer digits and the % sign for percentages."
    } else if corrected.hasPrefix("您好") && !original.hasPrefix("您好") {
      style = "Use a courteous, formal tone."
    } else if original.count > 35 && corrected.count * 4 < original.count * 3
      && corrected.count * 2 > original.count
    {
      style = "Prefer concise wording while preserving every fact."
    } else {
      style = nil
    }
    if let style {
      try? execute(
        "INSERT INTO style VALUES(?,?,1) ON CONFLICT(app,kind) DO UPDATE SET hits=hits+1",
        [app, style])
      reloadStyles()
    }
    // Separate independent spelling changes when the sentence still lines up word for word.
    let pattern = #"[A-Za-z0-9_+-]+|[\p{Han}]+|\s+|."#
    let oldTokens = BilingualText.matches(pattern, original)
    let newTokens = BilingualText.matches(pattern, corrected)
    if oldTokens.count == newTokens.count {
      let edits = zip(oldTokens, newTokens).compactMap { a, b -> (String, String)? in
        let lhs = (original as NSString).substring(with: a.range)
        let rhs = (corrected as NSString).substring(with: b.range)
        return lhs == rhs ? nil : (lhs, rhs)
      }
      if edits.count > 1 {
        for (from, to) in edits { learnSpelling(from, to, original: original, app: app) }
        return
      }
    }
    let (from, to) = Self.difference(original, corrected)
    learnSpelling(from, to, original: original, app: app)
  }
  private func learnSpelling(_ from: String, _ to: String, original: String, app: String) {
    let source = from.trimmingCharacters(in: .whitespacesAndNewlines)
    let target = to.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !source.isEmpty, !target.isEmpty, source.count <= 32, target.count <= 32,
      [source, target].allSatisfy({ value in
        value.allSatisfy { $0.isLetter || $0.isNumber || " .+#_/-".contains($0) }
      }),
      !source.allSatisfy({ $0.isNumber }), !target.allSatisfy({ $0.isNumber }),
      !["不", "没", "不要", "是", "不是", "yes", "no"].contains(target.lowercased())
    else { return }
    let lhs = source.lowercased()
    let rhs = target.lowercased()
    let sourceSound = Self.phonetic(source)
    let targetSound = Self.phonetic(target)
    let closeName =
      target.first?.isUppercase == true && min(source.count, target.count) >= 5
      && [source, target].allSatisfy { $0.allSatisfy { $0.isASCII && $0.isLetter } }
      && (BilingualText.distance(lhs, rhs) <= 1
        || (lhs.commonPrefix(with: rhs).count >= 4 && BilingualText.distance(lhs, rhs) <= 3
          && BilingualText.distance(sourceSound, targetSound) <= 1))
    let explicit = terms.contains { $0.word.caseInsensitiveCompare(target) == .orderedSame }
    guard
      closeName || explicit || source.caseInsensitiveCompare(target) == .orderedSame
        || sourceSound == targetSound
    else { return }
    let numbers = CharacterSet(charactersIn: "0123456789零一二三四五六七八九十百千万亿两〇")
    if source.rangeOfCharacter(from: numbers) != nil
      && target.rangeOfCharacter(from: numbers) != nil
      && source.filter({ numbers.contains($0.unicodeScalars.first!) })
        != target.filter({ numbers.contains($0.unicodeScalars.first!) })
    {
      return
    }
    let context = Self.words(original).subtracting(Self.words(source)).sorted().prefix(12).joined(
      separator: "|")
    do {
      try execute(
        "DELETE FROM terms WHERE manual=0 AND heard=? COLLATE NOCASE AND word=? COLLATE NOCASE",
        [target, source])
      try execute(
        "INSERT INTO terms(word,heard,app,cues,learnedAt) VALUES(?,?,?,?,julianday('now')) ON CONFLICT(word) DO UPDATE SET heard=excluded.heard,app=excluded.app,cues=excluded.cues,evidence=terms.evidence+1,learnedAt=excluded.learnedAt,word=excluded.word",
        [target, source, app, context])
      reload()
    } catch { storageError = error.localizedDescription }
  }
}
