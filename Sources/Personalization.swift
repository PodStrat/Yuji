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
    guard !terms.isEmpty else { return [] }
    let tokens = Lexicon.words(context)
    // Reserve a few slots for newly learned names even in a blank editor or another app.
    let recent = terms.lazy.filter { !$0.heard.isEmpty }.prefix(4)
    let candidates = terms.filter { term in
      term.manual || !term.cues.isDisjoint(with: tokens) || (term.app == app && term.count >= 2)
    }
    let relevant = ranked(candidates, app: app, text: context, tokens: tokens)
    var seen = Set<Int64>()
    return (Array(recent) + relevant).filter { seen.insert($0.id).inserted }.prefix(48).map(\.word)
  }
  func hints(app: String, text: String, includeManual: Bool = false) -> String {
    guard !terms.isEmpty else { return styles.joined(separator: "\n") }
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
    return
      (candidates.map { t in
        t.heard.isEmpty || (includeManual && t.manual)
          ? "Preferred spelling: " + t.word
          : "In this context the user previously corrected " + t.heard + " to " + t.word
      } + styles).joined(separator: "\n")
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
  func snapshot(app: String) -> Vocabulary {
    Vocabulary(terms: terms, styles: stylesByApp[app] ?? [])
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
  // A lexical confusion is evidence only when its sound or spelling is close.
  // This keeps content edits (e.g. 明天 → 后天) out of the personal dictionary.
  private static func phonetic(_ value: String) -> String {
    let latin =
      value.applyingTransform(.toLatin, reverse: false)?.folding(
        options: [.caseInsensitive, .diacriticInsensitive],
        locale: Locale(identifier: "en_US_POSIX")
      ).lowercased() ?? value.lowercased()
    let letters = latin.filter { $0.isASCII && $0.isLetter }
    guard let first = letters.first else { return latin }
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
