import AppKit
import CryptoKit
import Foundation
import ImageIO
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct ClipboardError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

struct ClipboardEntry: Identifiable, Equatable {
  let id: Int64
  let createdAt: Date
  let updatedAt: Date
  let pinned: Bool
  let originKind: ClipboardOriginKind
  let voiceMode: String?
  let voiceSkill: String?
  let recognitionID: Int64?
  let sourceBundleID: String
  let sourceAppName: String
  let platformID: String
  let platformName: String
  let sourceURL: String?
  let windowTitle: String?
  let targetAppName: String?
  let contentKind: ClipboardContentKind
  let formatLabel: String
  let formatTags: [String]
  let plainText: String
  let previewTitle: String
  let itemCount: Int
  let representationCount: Int
  let totalBytes: Int
  let contentHash: String
  let thumbnailBlob: String?

  var isVoice: Bool { originKind == .voice }

  var hasRichFormat: Bool {
    contentKind != .text || itemCount > 1 || formatTags.contains { $0 != "纯文本" }
  }

  var sourceSummary: String {
    if isVoice {
      let label: String
      if let voiceSkill, !voiceSkill.isEmpty {
        label = voiceSkill
      } else {
        switch voiceMode {
        case "translate": label = "翻译"
        case "rewrite": label = "语音指令"
        default: label = "听写"
        }
      }
      if let targetAppName, !targetAppName.isEmpty {
        return "语记 · \(label) → \(targetAppName)"
      }
      return "语记 · \(label)"
    }
    if !sourceAppName.isEmpty && platformName != sourceAppName {
      return "\(platformName) · \(sourceAppName)"
    }
    return platformName
  }

  var formattedSize: String {
    ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
  }
}

struct ClipboardRepresentationInfo: Identifiable, Equatable {
  let id: Int64
  let itemIndex: Int
  let typeOrder: Int
  let uti: String
  let byteSize: Int
}

struct ClipboardPayloadItem: Equatable {
  let itemIndex: Int
  let representations: [(uti: String, data: Data)]

  static func == (lhs: ClipboardPayloadItem, rhs: ClipboardPayloadItem) -> Bool {
    guard lhs.itemIndex == rhs.itemIndex, lhs.representations.count == rhs.representations.count else {
      return false
    }
    return zip(lhs.representations, rhs.representations).allSatisfy { a, b in
      a.uti == b.uti && a.data == b.data
    }
  }
}

@MainActor final class ClipboardStore: ObservableObject {
  private static let applicationSupport = FileManager.default.urls(
    for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Yuji", isDirectory: true)
  static let defaultDatabaseURL = versionedDatabaseURL(in: applicationSupport)

  static func versionedDatabaseURL(in support: URL) -> URL {
    support.appendingPathComponent("ClipboardHistory-v2", isDirectory: true)
      .appendingPathComponent("Clipboard.sqlite")
  }

  // v1.0.18 prunes its own database on startup. Never let it open the expanded history.
  // Publish the new directory only after both the SQLite snapshot and its blobs are present.
  static func migrateLegacyClipboard(in support: URL) throws {
    let fm = FileManager.default
    let legacy = support.appendingPathComponent("Clipboard.sqlite")
    let target = versionedDatabaseURL(in: support)
    guard !fm.fileExists(atPath: target.path), fm.fileExists(atPath: legacy.path) else { return }

    let stage = support.appendingPathComponent(".clipboard-migration-" + UUID().uuidString)
    try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: stage) }
    let snapshot = stage.appendingPathComponent(target.lastPathComponent)
    let stageBlobs = stage.appendingPathComponent("ClipboardBlobs", isDirectory: true)
    let legacyBlobs = support.appendingPathComponent("ClipboardBlobs", isDirectory: true)
    try fm.createDirectory(at: stageBlobs, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    guard fm.createFile(atPath: snapshot.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
      throw ClipboardError("无法创建剪贴板迁移副本。旧版历史未更改。")
    }

    var source: OpaquePointer?
    var destination: OpaquePointer?
    do {
      defer {
        if let destination { sqlite3_close(destination) }
        if let source { sqlite3_close(source) }
      }
      guard sqlite3_open_v2(legacy.path, &source, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
        sqlite3_open_v2(snapshot.path, &destination, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
        let backup = sqlite3_backup_init(destination, "main", source, "main")
      else { throw ClipboardError("无法打开剪贴板迁移数据库。旧版历史未更改。") }
      let copied = sqlite3_backup_step(backup, -1)
      let finished = sqlite3_backup_finish(backup)
      guard copied == SQLITE_DONE, finished == SQLITE_OK else {
        throw ClipboardError("无法复制剪贴板数据库。请关闭旧版语记后重试。")
      }

      var statement: OpaquePointer?
      let sql = """
        SELECT blob_key FROM clipboard_representations WHERE blob_key IS NOT NULL
        UNION SELECT thumbnail_blob FROM clipboard_entries WHERE thumbnail_blob IS NOT NULL
        """
      guard sqlite3_prepare_v2(destination, sql, -1, &statement, nil) == SQLITE_OK else {
        throw ClipboardError("无法读取剪贴板迁移文件清单。旧版历史未更改。")
      }
      defer { sqlite3_finalize(statement) }
      while true {
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { break }
        guard step == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0) else {
          throw ClipboardError("无法读取完整的剪贴板迁移文件清单。旧版历史未更改。")
        }
        let name = String(cString: bytes)
        guard name.range(of: #"^(?:[0-9a-f]{64}\.blob|thumb_[0-9a-f]{64}\.png)$"#,
          options: .regularExpression) != nil else {
          throw ClipboardError("剪贴板迁移遇到无效文件名。旧版历史未更改。")
        }
        do {
          try fm.copyItem(at: legacyBlobs.appendingPathComponent(name), to: stageBlobs.appendingPathComponent(name))
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
          NSLog("旧版剪贴板缺少附件，已跳过该附件。")
        }
      }
    }

    do {
      let folder = target.deletingLastPathComponent()
      // rmdir only succeeds for an empty directory, even if another process is migrating.
      _ = rmdir(folder.path)
      try fm.moveItem(at: stage, to: folder)
    } catch {
      // Another instance may have published a complete store while we copied.
      guard fm.fileExists(atPath: target.path) else { throw error }
    }
  }

  static let inlineThresholdBytes = 65_536

  @Published private(set) var entries: [ClipboardEntry] = []
  @Published var storageError: String?
  nonisolated static let historyLimit = 10
  nonisolated static let historyLimitOptions = [5, historyLimit, 25, 50, 100]
  private(set) var maxEntries: Int

  let databaseURL: URL
  let blobsDirectory: URL
  private var db: OpaquePointer?
  private let thumbnailCache = NSCache<NSString, NSImage>()

  init(at customURL: URL? = nil, maxEntries: Int = ClipboardStore.historyLimit) {
    let url = customURL ?? Self.defaultDatabaseURL
    self.databaseURL = url
    self.blobsDirectory = url.deletingLastPathComponent().appendingPathComponent(
      "ClipboardBlobs", isDirectory: true)
    self.maxEntries = Self.historyLimitOptions.contains(maxEntries) ? maxEntries : Self.historyLimit
    thumbnailCache.countLimit = 120

    do {
      if customURL == nil {
        do { try Self.migrateLegacyClipboard(in: Self.applicationSupport) }
        catch { NSLog("旧版剪贴板迁移失败，保留原库并启用新库。%@", error.localizedDescription) }
      }
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.createDirectory(
        at: blobsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      if !FileManager.default.fileExists(atPath: url.path) {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
          throw ClipboardError("无法创建剪贴板数据库。")
        }
      }
      guard sqlite3_open(url.path, &db) == SQLITE_OK else {
        throw ClipboardError("无法打开剪贴板数据库。")
      }
      sqlite3_busy_timeout(db, 1000)
      try execute("PRAGMA journal_mode = WAL")
      try execute("PRAGMA foreign_keys = ON")
      try execute("PRAGMA secure_delete = ON")
      try createSchema()
      try pruneIfNeeded()
    } catch {
      storageError = error.localizedDescription
    }
  }

  deinit {
    if let db { sqlite3_close(db) }
  }

  private func createSchema() throws {
    try execute(
      """
      CREATE TABLE IF NOT EXISTS clipboard_entries (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL,
        pinned INTEGER NOT NULL DEFAULT 0,
        origin_kind TEXT NOT NULL,
        voice_mode TEXT,
        voice_skill TEXT,
        recognition_id INTEGER,
        source_bundle_id TEXT NOT NULL DEFAULT '',
        source_app_name TEXT NOT NULL DEFAULT '',
        platform_id TEXT NOT NULL DEFAULT '',
        platform_name TEXT NOT NULL DEFAULT '',
        source_url TEXT,
        window_title TEXT,
        target_app_name TEXT,
        content_kind TEXT NOT NULL,
        format_label TEXT NOT NULL DEFAULT '',
        format_tags TEXT NOT NULL DEFAULT '[]',
        plain_text TEXT NOT NULL DEFAULT '',
        preview_title TEXT NOT NULL DEFAULT '',
        item_count INTEGER NOT NULL DEFAULT 1,
        representation_count INTEGER NOT NULL DEFAULT 1,
        total_bytes INTEGER NOT NULL DEFAULT 0,
        content_hash TEXT NOT NULL,
        thumbnail_blob TEXT
      )
      """)
    try execute(
      """
      CREATE TABLE IF NOT EXISTS clipboard_representations (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        entry_id INTEGER NOT NULL REFERENCES clipboard_entries(id) ON DELETE CASCADE,
        item_index INTEGER NOT NULL,
        type_order INTEGER NOT NULL,
        uti TEXT NOT NULL,
        byte_size INTEGER NOT NULL,
        inline_data BLOB,
        blob_key TEXT
      )
      """)
    try execute(
      "CREATE INDEX IF NOT EXISTS idx_clipboard_order ON clipboard_entries(pinned DESC, updated_at DESC, id DESC)"
    )
    try execute(
      "CREATE INDEX IF NOT EXISTS idx_clipboard_hash ON clipboard_entries(content_hash)"
    )
    try execute(
      "CREATE INDEX IF NOT EXISTS idx_clipboard_origin ON clipboard_entries(origin_kind)"
    )
    try execute(
      "CREATE INDEX IF NOT EXISTS idx_clipboard_platform ON clipboard_entries(platform_id)"
    )
    try execute(
      "CREATE INDEX IF NOT EXISTS idx_clipboard_recognition ON clipboard_entries(recognition_id)"
    )
    try execute(
      "CREATE INDEX IF NOT EXISTS idx_clipboard_reps_entry ON clipboard_representations(entry_id, item_index, type_order)"
    )
  }

  // MARK: - Save & Update

  @discardableResult
  func saveSystemCopy(
    items: [[CapturedRepresentation]],
    analysis: PlatformAnalysis,
    windowTitle: String?,
    thumbnailData: Data?
  ) -> ClipboardEntry? {
    let flat = items.flatMap { $0 }
    guard !flat.isEmpty else { return nil }

    let hash = computeContentHash(originKind: .system, items: items)
    let nowTs = Date().timeIntervalSince1970

    do {
      if let existing = try findExistingSystemEntry(hash: hash) {
        let nextPlatformID =
          (existing.platformID.isEmpty || existing.platformID == "unknown")
          ? analysis.platformID : existing.platformID
        let nextPlatformName =
          (existing.platformName.isEmpty || existing.platformName == "未知应用")
          ? analysis.platformName : existing.platformName
        let nextBundleID =
          existing.sourceBundleID.isEmpty ? analysis.sourceBundleID : existing.sourceBundleID
        let nextAppName =
          existing.sourceAppName.isEmpty ? analysis.sourceAppName : existing.sourceAppName
        let nextSourceURL = existing.sourceURL ?? analysis.sourceURL
        let nextWindowTitle = existing.windowTitle ?? windowTitle
        var nextThumb = existing.thumbnailBlob
        if nextThumb == nil, let thumbnailData {
          nextThumb = try writeBlob(thumbnailData, prefix: "thumb_")
        }

        try execute(
          """
          UPDATE clipboard_entries
          SET updated_at = ?, source_bundle_id = ?, source_app_name = ?,
              platform_id = ?, platform_name = ?, source_url = ?, window_title = ?,
              thumbnail_blob = ?
          WHERE id = ?
          """,
          [
            .double(nowTs), .text(nextBundleID), .text(nextAppName),
            .text(nextPlatformID), .text(nextPlatformName),
            .optionalText(nextSourceURL), .optionalText(nextWindowTitle),
            .optionalText(nextThumb), .int64(existing.id),
          ])
        reload()
        return entries.first { $0.id == existing.id }
      }

      let totalBytes = flat.reduce(0) { $0 + $1.data.count }
      let tagsJSON = encodeTags(analysis.formatTags)
      let thumbKey = try thumbnailData.map { try writeBlob($0, prefix: "thumb_") }

      try execute("BEGIN IMMEDIATE")
      do {
        try execute(
          """
          INSERT INTO clipboard_entries(
            created_at, updated_at, pinned, origin_kind, voice_mode, voice_skill, recognition_id,
            source_bundle_id, source_app_name, platform_id, platform_name, source_url, window_title,
            target_app_name, content_kind, format_label, format_tags, plain_text, preview_title,
            item_count, representation_count, total_bytes, content_hash, thumbnail_blob
          ) VALUES(?,?,0,'system',NULL,NULL,NULL,?,?,?,?,?,?,NULL,?,?,?,?,?,?,?,?,?,?)
          """,
          [
            .double(nowTs), .double(nowTs),
            .text(analysis.sourceBundleID), .text(analysis.sourceAppName),
            .text(analysis.platformID), .text(analysis.platformName),
            .optionalText(analysis.sourceURL), .optionalText(windowTitle),
            .text(analysis.contentKind.rawValue), .text(analysis.formatLabel), .text(tagsJSON),
            .text(analysis.plainText), .text(analysis.previewTitle),
            .int64(Int64(items.count)), .int64(Int64(flat.count)),
            .int64(Int64(totalBytes)), .text(hash), .optionalText(thumbKey),
          ])
        let entryID = sqlite3_last_insert_rowid(db)
        try insertRepresentations(entryID: entryID, items: items)
        try execute("COMMIT")
        try pruneIfNeeded(collectBlobs: true)
        reload()
        return entries.first { $0.id == entryID }
      } catch {
        try? execute("ROLLBACK")
        throw error
      }
    } catch {
      storageError = error.localizedDescription
      return nil
    }
  }

  @discardableResult
  func saveVoiceEntry(
    text: String,
    mode: VoiceMode,
    targetAppBundleID: String,
    targetAppName: String,
    recognitionID: Int64?
  ) -> ClipboardEntry? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    let data = Data(text.utf8)
    let rep = CapturedRepresentation(
      itemIndex: 0, typeOrder: 0, uti: "public.utf8-plain-text", data: data)
    let items = [[rep]]
    let hash = computeContentHash(originKind: .voice, items: items)
    let nowTs = Date().timeIntervalSince1970
    let formatLabel = mode == .rewrite ? mode.title : "语音\(mode.title)"
    let formatTags = [formatLabel, "纯文本"]
    let previewTitle = ClipboardPlatformDetector.makePreviewTitle(from: text, fallback: formatLabel)

    do {
      if let existing = try findExistingVoiceEntry(
        hash: hash, mode: mode.rawValue)
      {
        try execute(
          """
          UPDATE clipboard_entries
          SET updated_at = ?, recognition_id = COALESCE(?, recognition_id),
              target_app_name = CASE WHEN ? != '' THEN ? ELSE target_app_name END
          WHERE id = ?
          """,
          [
            .double(nowTs), .optionalInt64(recognitionID),
            .text(targetAppName), .text(targetAppName), .int64(existing.id),
          ])
        reload()
        return entries.first { $0.id == existing.id }
      }

      try execute("BEGIN IMMEDIATE")
      do {
        try execute(
          """
          INSERT INTO clipboard_entries(
            created_at, updated_at, pinned, origin_kind, voice_mode, voice_skill, recognition_id,
            source_bundle_id, source_app_name, platform_id, platform_name, source_url, window_title,
            target_app_name, content_kind, format_label, format_tags, plain_text, preview_title,
            item_count, representation_count, total_bytes, content_hash, thumbnail_blob
          ) VALUES(?,?,0,'voice',?,NULL,?,'local.yuji.voice','语记','yuji','语记',NULL,NULL,?, 'text', ?,?,?,?, 1, 1, ?, ?, NULL)
          """,
          [
            .double(nowTs), .double(nowTs),
            .text(mode.rawValue), .optionalInt64(recognitionID),
            .optionalText(targetAppName.isEmpty ? nil : targetAppName),
            .text(formatLabel), .text(encodeTags(formatTags)),
            .text(text), .text(previewTitle),
            .int64(Int64(data.count)), .text(hash),
          ])
        let entryID = sqlite3_last_insert_rowid(db)
        try insertRepresentations(entryID: entryID, items: items)
        try execute("COMMIT")
        try pruneIfNeeded(collectBlobs: true)
        reload()
        return entries.first { $0.id == entryID }
      } catch {
        try? execute("ROLLBACK")
        throw error
      }
    } catch {
      storageError = error.localizedDescription
      return nil
    }
  }

  func updateVoiceEntry(recognitionID: Int64, correctedText: String) {
    let trimmed = correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    do {
      var entryID: Int64?
      var formatLabel = "语音听写"
      try query(
        "SELECT id, format_label FROM clipboard_entries WHERE recognition_id = ? LIMIT 1",
        [.int64(recognitionID)]
      ) { stmt in
        entryID = sqlite3_column_int64(stmt, 0)
        if let cStr = sqlite3_column_text(stmt, 1) { formatLabel = String(cString: cStr) }
      }
      guard let entryID else { return }

      let data = Data(correctedText.utf8)
      let rep = CapturedRepresentation(
        itemIndex: 0, typeOrder: 0, uti: "public.utf8-plain-text", data: data)
      let newHash = computeContentHash(originKind: .voice, items: [[rep]])
      let previewTitle = ClipboardPlatformDetector.makePreviewTitle(
        from: correctedText, fallback: formatLabel)
      let nowTs = Date().timeIntervalSince1970

      try execute("BEGIN IMMEDIATE")
      do {
        try execute(
          """
          UPDATE clipboard_entries
          SET updated_at = ?, plain_text = ?, preview_title = ?, total_bytes = ?, content_hash = ?
          WHERE id = ?
          """,
          [
            .double(nowTs), .text(correctedText), .text(previewTitle),
            .int64(Int64(data.count)), .text(newHash), .int64(entryID),
          ])
        try execute("DELETE FROM clipboard_representations WHERE entry_id = ?", [.int64(entryID)])
        try insertRepresentations(entryID: entryID, items: [[rep]])
        try execute("COMMIT")
        garbageCollectBlobs()
        reload()
      } catch {
        try? execute("ROLLBACK")
        throw error
      }
    } catch {
      storageError = error.localizedDescription
    }
  }

  // MARK: - Reads & Previews

  func loadPayload(for entryID: Int64) -> [ClipboardPayloadItem] {
    do { return try Self.loadPayload(db, entryID, blobsDirectory: blobsDirectory) }
    catch { storageError = error.localizedDescription; return [] }
  }

  private nonisolated static func loadPayload(_ db: OpaquePointer?, _ entryID: Int64, blobsDirectory: URL) throws -> [ClipboardPayloadItem] {
    var grouped: [Int: [(uti: String, data: Data)]] = [:]
    try query(db,
      """
      SELECT item_index, uti, inline_data, blob_key
      FROM clipboard_representations
      WHERE entry_id = ?
      ORDER BY item_index ASC, type_order ASC
      """,
      [.int64(entryID)]
    ) { stmt in
      let itemIdx = Int(sqlite3_column_int(stmt, 0))
      let uti = String(cString: sqlite3_column_text(stmt, 1))
      let data: Data?
      if sqlite3_column_type(stmt, 2) != SQLITE_NULL {
        let bytes = sqlite3_column_blob(stmt, 2)
        let count = Int(sqlite3_column_bytes(stmt, 2))
        data = bytes.map { Data(bytes: $0, count: count) } ?? Data()
      } else if let keyPtr = sqlite3_column_text(stmt, 3) {
        let key = String(cString: keyPtr)
        data = try? Data(contentsOf: blobsDirectory.appendingPathComponent(key))
      } else {
        data = nil
      }
      if let data {
        grouped[itemIdx, default: []].append((uti, data))
      }
    }
    return grouped.keys.sorted().map { idx in
    ClipboardPayloadItem(itemIndex: idx, representations: grouped[idx] ?? [])
    }
  }

  private nonisolated static func representationInfos(_ db: OpaquePointer?, _ entryID: Int64) throws -> [ClipboardRepresentationInfo] {
    var infos: [ClipboardRepresentationInfo] = []
    try query(db,
      """
      SELECT id, item_index, type_order, uti, byte_size
      FROM clipboard_representations
      WHERE entry_id = ?
      ORDER BY item_index ASC, type_order ASC
      """,
      [.int64(entryID)]
    ) { stmt in
      infos.append(
        ClipboardRepresentationInfo(
          id: sqlite3_column_int64(stmt, 0),
          itemIndex: Int(sqlite3_column_int(stmt, 1)),
          typeOrder: Int(sqlite3_column_int(stmt, 2)),
          uti: String(cString: sqlite3_column_text(stmt, 3)),
          byteSize: Int(sqlite3_column_int(stmt, 4))
        ))
    }
    return infos
  }

  func loadThumbnail(for entry: ClipboardEntry) -> NSImage? {
    guard let key = entry.thumbnailBlob else { return nil }
    if let cached = thumbnailCache.object(forKey: key as NSString) { return cached }
    let url = blobsDirectory.appendingPathComponent(key)
    guard let image = NSImage(contentsOf: url) else { return nil }
    thumbnailCache.setObject(image, forKey: key as NSString)
    return image
  }

  private nonisolated static func loadPreviewImage(_ items: [ClipboardPayloadItem]) -> NSImage? {
    let preferred = ["public.png", "public.jpeg", "public.tiff", "com.compuserve.gif", "org.webmproject.webp", "public.heic", "com.adobe.pdf"]
    for uti in preferred {
      for item in items {
        if let rep = item.representations.first(where: { $0.uti == uti }),
          let image = NSImage(data: rep.data)
        {
          return image
        }
      }
    }
    return nil
  }

  private nonisolated static func loadRTFPreview(_ items: [ClipboardPayloadItem]) -> NSAttributedString? {
    for item in items {
      if let rtfd = item.representations.first(where: { $0.uti == "com.apple.flat-rtfd" }),
        let attr = NSAttributedString(rtfd: rtfd.data, documentAttributes: nil)
      {
        return attr
      }
      if let rtf = item.representations.first(where: { $0.uti == "public.rtf" }),
        let attr = NSAttributedString(rtf: rtf.data, documentAttributes: nil)
      {
        return attr
      }
    }
    return nil
  }

  private nonisolated static func loadFileURLs(_ items: [ClipboardPayloadItem]) -> [URL] {
    let reps = items.flatMap { item in
      item.representations.enumerated().map { idx, rep in
        CapturedRepresentation(itemIndex: item.itemIndex, typeOrder: idx, uti: rep.uti, data: rep.data)
      }
    }
    return ClipboardPlatformDetector.extractFileURLs(from: reps)
  }

  // Construct previews on a separate read-only connection. AppKit values are immutable after handoff.
  struct Preview: @unchecked Sendable {
    var formats: [ClipboardRepresentationInfo] = []
    var image: NSImage?
    var richText: NSAttributedString?
    var urls: [URL] = []
  }

  func preview(for entry: ClipboardEntry) async -> Preview {
    let database = databaseURL, blobs = blobsDirectory
    do {
      return try await Task.detached(priority: .userInitiated) {
        var reader: OpaquePointer?
        defer { if let reader { sqlite3_close(reader) } }
        guard sqlite3_open_v2(database.path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
          throw ClipboardError("无法读取剪贴板预览。")
        }
        sqlite3_busy_timeout(reader, 1000)
        var result = Preview(formats: try Self.representationInfos(reader, entry.id))
        guard [.image, .richText, .file].contains(entry.contentKind) else { return result }
        let items = try Self.loadPayload(reader, entry.id, blobsDirectory: blobs)
        switch entry.contentKind {
        case .image: result.image = Self.loadPreviewImage(items)
        case .richText: result.richText = Self.loadRTFPreview(items)
        case .file: result.urls = Self.loadFileURLs(items)
        default: break
        }
        return result
      }.value
    } catch {
      storageError = error.localizedDescription
      return Preview()
    }
  }

  // MARK: - Management

  func touch(_ id: Int64) {
    do {
      try execute(
        "UPDATE clipboard_entries SET updated_at = ? WHERE id = ?",
        [.double(Date().timeIntervalSince1970), .int64(id)])
      reload()
    } catch {
      storageError = error.localizedDescription
    }
  }

  func togglePin(_ id: Int64) {
    do {
      try execute(
        "UPDATE clipboard_entries SET pinned = CASE WHEN pinned = 0 THEN 1 ELSE 0 END WHERE id = ?",
        [.int64(id)])
      reload()
    } catch {
      storageError = error.localizedDescription
    }
  }

  func delete(_ id: Int64) {
    do {
      try execute("DELETE FROM clipboard_entries WHERE id = ?", [.int64(id)])
      garbageCollectBlobs()
      reload()
    } catch {
      storageError = error.localizedDescription
    }
  }

  func clearAll() {
    do {
      try execute("DELETE FROM clipboard_entries")
      try? execute("PRAGMA wal_checkpoint(TRUNCATE)")
      garbageCollectBlobs()
      reload()
    } catch {
      storageError = error.localizedDescription
    }
  }

  func setHistoryLimit(_ limit: Int) throws {
    guard Self.historyLimitOptions.contains(limit), limit != maxEntries else { return }
    if limit < maxEntries {
      try pruneIfNeeded(limit: limit)
    }
    maxEntries = limit
  }

  private func pruneIfNeeded(collectBlobs: Bool = true, limit: Int? = nil) throws {
    try execute(
      """
      DELETE FROM clipboard_entries
      WHERE id NOT IN (
        SELECT id FROM clipboard_entries
        ORDER BY updated_at DESC, id DESC
        LIMIT ?
      )
      """,
      [.int64(Int64(limit ?? maxEntries))])
    if collectBlobs { garbageCollectBlobs() }
    reload()
  }

  func garbageCollectBlobs() {
    var referenced = Set<String>()
    do {
      try query(
        "SELECT DISTINCT blob_key FROM clipboard_representations WHERE blob_key IS NOT NULL"
      ) { stmt in
        if let s = sqlite3_column_text(stmt, 0) { referenced.insert(String(cString: s)) }
      }
      try query(
        "SELECT DISTINCT thumbnail_blob FROM clipboard_entries WHERE thumbnail_blob IS NOT NULL"
      ) { stmt in
        if let s = sqlite3_column_text(stmt, 0) { referenced.insert(String(cString: s)) }
      }
    } catch {
      // Never discard files without a complete list of live references.
      storageError = error.localizedDescription
      return
    }
    guard let files = try? FileManager.default.contentsOfDirectory(
      at: blobsDirectory, includingPropertiesForKeys: nil)
    else { return }
    for file in files where !referenced.contains(file.lastPathComponent) {
      try? FileManager.default.removeItem(at: file)
      thumbnailCache.removeObject(forKey: file.lastPathComponent as NSString)
    }
  }

  func totalStorageBytes() async -> Int64 {
    let database = databaseURL, blobs = blobsDirectory
    return await Task.detached(priority: .utility) {
      Self.storageBytes(databaseURL: database, blobsDirectory: blobs)
    }.value
  }

  private nonisolated static func storageBytes(databaseURL: URL, blobsDirectory: URL) -> Int64 {
    var total: Int64 = 0
    if let attrs = try? FileManager.default.attributesOfItem(atPath: databaseURL.path),
      let size = attrs[.size] as? NSNumber
    {
      total += size.int64Value
    }
    if let files = FileManager.default.enumerator(
      at: blobsDirectory, includingPropertiesForKeys: [.fileSizeKey])
    {
      for case let url as URL in files {
        total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      }
    }
    return total
  }

  func search(query: String, filter: ClipboardFilter? = nil) -> [ClipboardEntry] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return entries.filter { entry in
      if let filter, ClipboardFilter(entry.contentKind) != filter { return false }
      if !trimmed.isEmpty {
        let matched =
          entry.plainText.localizedCaseInsensitiveContains(trimmed)
          || entry.previewTitle.localizedCaseInsensitiveContains(trimmed)
          || entry.platformName.localizedCaseInsensitiveContains(trimmed)
          || entry.sourceAppName.localizedCaseInsensitiveContains(trimmed)
          || entry.formatLabel.localizedCaseInsensitiveContains(trimmed)
          || (entry.sourceURL?.localizedCaseInsensitiveContains(trimmed) == true)
          || (entry.voiceSkill?.localizedCaseInsensitiveContains(trimmed) == true)
        if !matched { return false }
      }
      return true
    }
  }

  // MARK: - Internal SQLite Helpers

  func reload() {
    var list: [ClipboardEntry] = []
    do {
      try query(
        """
        SELECT id, created_at, updated_at, pinned, origin_kind, voice_mode, voice_skill, recognition_id,
               source_bundle_id, source_app_name, platform_id, platform_name, source_url, window_title,
               target_app_name, content_kind, format_label, format_tags, plain_text, preview_title,
               item_count, representation_count, total_bytes, content_hash, thumbnail_blob
        FROM clipboard_entries
        ORDER BY pinned DESC, updated_at DESC, id DESC
        """
      ) { stmt in
        list.append(Self.decodeEntry(stmt))
      }
      if storageError != nil { storageError = nil }
      entries = list
    } catch {
      storageError = error.localizedDescription
    }
  }

  private static func decodeEntry(_ stmt: OpaquePointer) -> ClipboardEntry {
    func text(_ idx: Int32) -> String {
      sqlite3_column_text(stmt, idx).map { String(cString: $0) } ?? ""
    }
    func optText(_ idx: Int32) -> String? {
      sqlite3_column_text(stmt, idx).map { String(cString: $0) }
    }
    func optInt64(_ idx: Int32) -> Int64? {
      sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, idx)
    }
    let tagsRaw = text(17)
    let tags =
      (try? JSONDecoder().decode([String].self, from: Data(tagsRaw.utf8))) ?? []
    return ClipboardEntry(
      id: sqlite3_column_int64(stmt, 0),
      createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
      updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
      pinned: sqlite3_column_int(stmt, 3) != 0,
      originKind: ClipboardOriginKind(rawValue: text(4)) ?? .system,
      voiceMode: optText(5),
      voiceSkill: optText(6),
      recognitionID: optInt64(7),
      sourceBundleID: text(8),
      sourceAppName: text(9),
      platformID: text(10),
      platformName: text(11),
      sourceURL: optText(12),
      windowTitle: optText(13),
      targetAppName: optText(14),
      contentKind: ClipboardContentKind(rawValue: text(15)) ?? .text,
      formatLabel: text(16),
      formatTags: tags,
      plainText: text(18),
      previewTitle: text(19),
      itemCount: Int(sqlite3_column_int(stmt, 20)),
      representationCount: Int(sqlite3_column_int(stmt, 21)),
      totalBytes: Int(sqlite3_column_int(stmt, 22)),
      contentHash: text(23),
      thumbnailBlob: optText(24)
    )
  }

  private func findExistingSystemEntry(hash: String) throws -> ClipboardEntry? {
    var found: ClipboardEntry?
    try query(
      """
      SELECT id, created_at, updated_at, pinned, origin_kind, voice_mode, voice_skill, recognition_id,
             source_bundle_id, source_app_name, platform_id, platform_name, source_url, window_title,
             target_app_name, content_kind, format_label, format_tags, plain_text, preview_title,
             item_count, representation_count, total_bytes, content_hash, thumbnail_blob
      FROM clipboard_entries
      WHERE content_hash = ? AND origin_kind = 'system'
      ORDER BY id DESC LIMIT 1
      """,
      [.text(hash)]
    ) { stmt in
      found = Self.decodeEntry(stmt)
    }
    return found
  }

  private func findExistingVoiceEntry(hash: String, mode: String) throws -> ClipboardEntry? {
    var found: ClipboardEntry?
    try query(
      """
      SELECT id, created_at, updated_at, pinned, origin_kind, voice_mode, voice_skill, recognition_id,
             source_bundle_id, source_app_name, platform_id, platform_name, source_url, window_title,
             target_app_name, content_kind, format_label, format_tags, plain_text, preview_title,
             item_count, representation_count, total_bytes, content_hash, thumbnail_blob
      FROM clipboard_entries
      WHERE content_hash = ? AND origin_kind = 'voice'
        AND COALESCE(voice_mode, '') = ? AND COALESCE(voice_skill, '') = ''
      ORDER BY id DESC LIMIT 1
      """,
      [.text(hash), .text(mode)]
    ) { stmt in
      found = Self.decodeEntry(stmt)
    }
    return found
  }

  private func insertRepresentations(entryID: Int64, items: [[CapturedRepresentation]]) throws {
    for group in items {
      for rep in group {
        if rep.data.count <= Self.inlineThresholdBytes {
          try execute(
            """
            INSERT INTO clipboard_representations(
              entry_id, item_index, type_order, uti, byte_size, inline_data, blob_key
            ) VALUES(?,?,?,?,?,?,NULL)
            """,
            [
              .int64(entryID), .int64(Int64(rep.itemIndex)), .int64(Int64(rep.typeOrder)),
              .text(rep.uti), .int64(Int64(rep.data.count)), .blob(rep.data),
            ])
        } else {
          let key = try writeBlob(rep.data)
          try execute(
            """
            INSERT INTO clipboard_representations(
              entry_id, item_index, type_order, uti, byte_size, inline_data, blob_key
            ) VALUES(?,?,?,?,?,NULL,?)
            """,
            [
              .int64(entryID), .int64(Int64(rep.itemIndex)), .int64(Int64(rep.typeOrder)),
              .text(rep.uti), .int64(Int64(rep.data.count)), .text(key),
            ])
        }
      }
    }
  }

  private func writeBlob(_ data: Data, prefix: String = "") throws -> String {
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let ext = prefix.isEmpty ? "blob" : "png"
    let filename = "\(prefix)\(digest).\(ext)"
    let url = blobsDirectory.appendingPathComponent(filename)
    if !FileManager.default.fileExists(atPath: url.path) {
      try data.write(to: url, options: .atomic)
    }
    return filename
  }

  private func computeContentHash(
    originKind: ClipboardOriginKind, items: [[CapturedRepresentation]]
  ) -> String {
    var hasher = SHA256()
    hasher.update(data: Data(originKind.rawValue.utf8))
    hasher.update(data: Data([0]))
    for group in items {
      for rep in group {
        var idx = Int32(rep.itemIndex).littleEndian
        var order = Int32(rep.typeOrder).littleEndian
        var len = Int64(rep.data.count).littleEndian
        withUnsafeBytes(of: &idx) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: &order) { hasher.update(bufferPointer: $0) }
        hasher.update(data: Data(rep.uti.utf8))
        hasher.update(data: Data([0]))
        withUnsafeBytes(of: &len) { hasher.update(bufferPointer: $0) }
        hasher.update(data: rep.data)
      }
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private func encodeTags(_ tags: [String]) -> String {
    (try? String(data: JSONEncoder().encode(tags), encoding: .utf8)) ?? "[]"
  }

  private enum SQLParam {
    case text(String)
    case optionalText(String?)
    case int64(Int64)
    case optionalInt64(Int64?)
    case double(Double)
    case blob(Data)
  }

  private func query(
    _ sql: String, _ params: [SQLParam] = [], _ onRow: ((OpaquePointer) -> Void)? = nil
  ) throws {
    try Self.query(db, sql, params, onRow)
  }

  private nonisolated static func query(_ db: OpaquePointer?, _ sql: String,
    _ params: [SQLParam], _ onRow: ((OpaquePointer) -> Void)?
  ) throws {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "SQLite prepare error"
      throw ClipboardError(msg)
    }
    defer { sqlite3_finalize(stmt) }
    for (i, param) in params.enumerated() {
      let col = Int32(i + 1)
      switch param {
      case .text(let s):
        sqlite3_bind_text(stmt, col, s, -1, sqliteTransient)
      case .optionalText(let s):
        if let s { sqlite3_bind_text(stmt, col, s, -1, sqliteTransient) }
        else { sqlite3_bind_null(stmt, col) }
      case .int64(let n):
        sqlite3_bind_int64(stmt, col, n)
      case .optionalInt64(let n):
        if let n { sqlite3_bind_int64(stmt, col, n) }
        else { sqlite3_bind_null(stmt, col) }
      case .double(let d):
        sqlite3_bind_double(stmt, col, d)
      case .blob(let data):
        if data.isEmpty {
          sqlite3_bind_blob(stmt, col, nil, 0, sqliteTransient)
        } else {
          _ = data.withUnsafeBytes { ptr in
            sqlite3_bind_blob(stmt, col, ptr.baseAddress, Int32(data.count), sqliteTransient)
          }
        }
      }
    }
    while true {
      switch sqlite3_step(stmt) {
      case SQLITE_ROW:
        onRow?(stmt)
      case SQLITE_DONE:
        return
      default:
        let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "SQLite step error"
        throw ClipboardError(msg)
      }
    }
  }

  private func execute(_ sql: String, _ params: [SQLParam] = []) throws {
    try query(sql, params)
  }
}

enum ClipboardFilter: String, CaseIterable, Identifiable {
  case text = "文字"
  case files = "文件"
  case images = "图片"

  var id: Self { self }

  init(_ kind: ClipboardContentKind) {
    switch kind {
    case .text, .richText, .html, .link, .platformObject: self = .text
    case .file: self = .files
    case .image: self = .images
    }
  }
}
