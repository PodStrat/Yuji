import AppKit
import Carbon.HIToolbox
import Foundation

@main struct ClipboardChecks {
  @MainActor static func main() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("yuji-clipboard-checks-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let suiteName = "local.yuji.clipboard.checks." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    let dbURL = tempDir.appendingPathComponent("Clipboard.sqlite")
    let manager = ClipboardManager(databaseURL: dbURL, board: board, defaults: defaults)
    let store = manager.store

    func check(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) throws {
      if !condition() {
        throw ClipboardError("Check failed (line \(line)): \(message)")
      }
    }

    try check(manager.historyLimit == 10, "Default retention was not ten")
    try check(!manager.captureSystemClipboard, "Global capture did not require opt-in")
    board.setString("not yet enabled", forType: .string)
    try check(manager.pollNow() == nil, "Captured with global capture disabled")
    manager.captureSystemClipboard = true
    try check(manager.pollNow() == nil, "Captured clipboard from before consent")

    // 1. Chromium Pickle parsing
    let pairs: [(String, String)] = [
      ("text/_notion-blocks-v3-production", "{\"blocks\":[1,2]}"),
      ("vscode-editor-data", "{\"mode\":\"swift\"}"),
      ("lark/record", "feishu-payload"),
      ("application/x-vnd.google-docs-document-slice-clip+wrapped", "gdocs-payload"),
    ]
    let pickleData = makeChromiumPickle(pairs)
    let parsed = ChromiumPickleParser.parse(pickleData)
    try check(parsed.count == pairs.count, "Pickle count mismatch: \(parsed.count)")
    for (a, b) in zip(parsed, pairs) {
      try check(a.mime == b.0 && a.value == b.1, "Pickle pair mismatch: \(a) vs \(b)")
    }

    // 2. Platform detection checks
    let figma = ClipboardPlatformDetector.analyze(
      items: [[
        CapturedRepresentation(
          itemIndex: 0, typeOrder: 0, uti: "public.html",
          data: Data("<meta charset='utf-8'><!--(figmeta)abc(/figmeta)--><div>Rect</div>".utf8)),
        CapturedRepresentation(
          itemIndex: 0, typeOrder: 1, uti: "public.utf8-plain-text",
          data: Data("Rect".utf8)),
      ]],
      frontmostBundleID: "com.google.Chrome",
      frontmostAppName: "Google Chrome")
    try check(figma.platformID == "figma" && figma.formatLabel == "Figma 图层", "Figma detection failed")

    let feishu = ClipboardPlatformDetector.analyze(
      items: [[
        CapturedRepresentation(
          itemIndex: 0, typeOrder: 0, uti: "public.html",
          data: Data("<div data-lark-record-data=\"xyz\">飞书文档内容</div>".utf8)),
        CapturedRepresentation(
          itemIndex: 0, typeOrder: 1, uti: "public.utf8-plain-text",
          data: Data("飞书文档内容".utf8)),
      ]],
      frontmostBundleID: "com.google.Chrome",
      frontmostAppName: "Google Chrome")
    try check(feishu.platformID == "feishu" && feishu.formatLabel == "飞书格式", "Feishu detection failed")

    let notion = ClipboardPlatformDetector.analyze(
      items: [[
        CapturedRepresentation(
          itemIndex: 0, typeOrder: 0, uti: "org.chromium.web-custom-data",
          data: makeChromiumPickle([("text/_notion-blocks-v3-production", "{\"id\":1}")])),
        CapturedRepresentation(
          itemIndex: 0, typeOrder: 1, uti: "public.utf8-plain-text",
          data: Data("Notion Block".utf8)),
      ]],
      frontmostBundleID: "com.google.Chrome",
      frontmostAppName: "Google Chrome")
    try check(notion.platformID == "notion" && notion.formatLabel == "Notion 块", "Notion detection failed")

    let gdocs = ClipboardPlatformDetector.analyze(
      items: [[
        CapturedRepresentation(
          itemIndex: 0, typeOrder: 0, uti: "public.html",
          data: Data("<b id=\"docs-internal-guid-123\">Hello</b>".utf8)),
        CapturedRepresentation(
          itemIndex: 0, typeOrder: 1, uti: "public.utf8-plain-text",
          data: Data("Hello".utf8)),
      ]],
      frontmostBundleID: "com.google.Chrome",
      frontmostAppName: "Google Chrome")
    try check(gdocs.platformID == "google-docs" && gdocs.formatLabel == "Google 文档", "GDocs failed")

    let yuque = ClipboardPlatformDetector.analyze(
      items: [[
        CapturedRepresentation(
          itemIndex: 0, typeOrder: 0, uti: "public.html",
          data: Data("<div data-lake=\"true\">语雀</div>".utf8)),
        CapturedRepresentation(
          itemIndex: 0, typeOrder: 1, uti: "public.utf8-plain-text",
          data: Data("语雀".utf8)),
      ]],
      frontmostBundleID: "com.google.Chrome",
      frontmostAppName: "Google Chrome")
    try check(yuque.platformID == "yuque" && yuque.formatLabel == "语雀格式", "Yuque detection failed")

    let webArchivePlist: [String: Any] = [
      "WebMainResource": [
        "WebResourceURL": "https://docs.qq.com/doc/DQW123",
        "WebResourceMIMEType": "text/html",
      ]
    ]
    let webArchiveData = try PropertyListSerialization.data(
      fromPropertyList: webArchivePlist, format: .binary, options: 0)
    let safariDoc = ClipboardPlatformDetector.analyze(
      items: [[
        CapturedRepresentation(itemIndex: 0, typeOrder: 0, uti: "com.apple.webarchive", data: webArchiveData),
        CapturedRepresentation(itemIndex: 0, typeOrder: 1, uti: "public.utf8-plain-text", data: Data("腾讯文档正文".utf8)),
      ]],
      frontmostBundleID: "com.apple.Safari",
      frontmostAppName: "Safari")
    try check(safariDoc.platformID == "tencent-docs" && safariDoc.sourceURL == "https://docs.qq.com/doc/DQW123",
      "Safari webarchive detection failed: \(safariDoc)")

    for (url, expectedID) in [
      ("https://feishu.cn/docx/1", "feishu"),
      ("https://github.com/Paikchu/Yuji", "github"),
      ("https://www.xiaohongshu.com/explore/1", "xiaohongshu"),
    ] {
      let analyzed = ClipboardPlatformDetector.analyze(
        items: [[
          CapturedRepresentation(itemIndex: 0, typeOrder: 0, uti: "org.chromium.source-url", data: Data(url.utf8)),
          CapturedRepresentation(itemIndex: 0, typeOrder: 1, uti: "public.utf8-plain-text", data: Data("片段".utf8)),
        ]],
        frontmostBundleID: "com.google.Chrome",
        frontmostAppName: "Google Chrome")
      try check(analyzed.platformID == expectedID, "URL mapping failed for \(url): \(analyzed.platformID)")
    }

    let word = ClipboardPlatformDetector.analyze(
      items: [[
        CapturedRepresentation(itemIndex: 0, typeOrder: 0, uti: "com.microsoft.Word.native", data: Data([1, 2, 3])),
        CapturedRepresentation(itemIndex: 0, typeOrder: 1, uti: "public.utf8-plain-text", data: Data("Word".utf8)),
      ]],
      frontmostBundleID: "com.microsoft.Word",
      frontmostAppName: "Microsoft Word")
    try check(word.platformID == "word" && word.formatLabel == "Word 格式", "Word detection failed")

    let wechat = ClipboardPlatformDetector.analyze(
      items: [[
        CapturedRepresentation(itemIndex: 0, typeOrder: 0, uti: "public.utf8-plain-text", data: Data("微信消息".utf8)),
      ]],
      frontmostBundleID: "com.tencent.xinWeChat",
      frontmostAppName: "WeChat")
    try check(wechat.platformID == "wechat" && wechat.platformName == "微信", "WeChat detection failed")

    // 3. Lossless round-trip fidelity on NSPasteboard
    let notionPickle = makeChromiumPickle([("text/_notion-blocks-v3-production", "{\"block\":\"uuid-1\"}")])
    let rtfString = NSAttributedString(string: "Notion Styled Text")
    let rtfData = try rtfString.data(
      from: NSRange(location: 0, length: rtfString.length),
      documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    let customBinary = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02])
    let customUTI = "local.yuji.test.notion-custom"
    let htmlData = Data("<div data-block-id=\"1\">Notion Styled Text</div>".utf8)
    let plainData = Data("Notion Styled Text".utf8)
    let sourceURLData = Data("https://www.notion.so/page-123".utf8)

    let richItem = NSPasteboardItem()
    let expectedOrder: [(String, Data)] = [
      ("org.chromium.web-custom-data", notionPickle),
      ("public.html", htmlData),
      ("public.rtf", rtfData),
      (customUTI, customBinary),
      ("public.utf8-plain-text", plainData),
      ("org.chromium.source-url", sourceURLData),
    ]
    for (uti, data) in expectedOrder {
      try check(richItem.setData(data, forType: NSPasteboard.PasteboardType(uti)), "setData failed for \(uti)")
    }
    board.clearContents()
    try check(board.writeObjects([richItem]), "writeObjects failed")
    let originalBoardTypes = board.pasteboardItems?.first?.types.map(\.rawValue) ?? []

    guard let richEntry = manager.pollNow(frontmostOverride: ("com.google.Chrome", "Google Chrome")) else {
      throw ClipboardError("Failed to capture rich Notion item")
    }
    try check(richEntry.platformID == "notion" && richEntry.hasRichFormat, "Captured entry metadata mismatch")
    try check(richEntry.sourceSummary == "Notion" && richEntry.sourceBundleID.isEmpty, "Unexpected sourceSummary: \(richEntry.sourceSummary)")

    board.clearContents()
    try check(manager.copyEntry(richEntry, asPlainText: false, showNotice: false), "Lossless copy back failed")
    let restoredItems = board.pasteboardItems ?? []
    try check(restoredItems.count == 1, "Expected 1 restored item")
    let restoredTypes = restoredItems[0].types.map(\.rawValue)
    try check(restoredTypes == originalBoardTypes, "Restored UTI order mismatch: \(restoredTypes) vs \(originalBoardTypes)")
    for (uti, data) in expectedOrder {
      try check(
        restoredItems[0].data(forType: NSPasteboard.PasteboardType(uti)) == data,
        "Byte mismatch for \(uti)")
    }

    // Plain-text copy back
    var copyNotice: (String, ClipboardManager.Notice)?
    manager.onNotice = { copyNotice = ($0, $1) }
    try check(manager.copyEntry(richEntry, asPlainText: true), "Plain text copy failed")
    try check(copyNotice?.0 == "已复制纯文本" && copyNotice?.1 == .copied, "Wrong plain text copy notice")
    manager.onNotice = nil
    let plainRestored = board.pasteboardItems ?? []
    try check(plainRestored.count == 1, "Plain text copy should have 1 item")
    let plainTypes = plainRestored[0].types.map(\.rawValue)
    try check(!plainTypes.contains("public.html") && !plainTypes.contains("org.chromium.web-custom-data"),
      "Plain text copy leaked rich formats: \(plainTypes)")
    try check(board.string(forType: .string) == "Notion Styled Text", "Plain text string mismatch")

    // Multi-item file copy round-trip
    let file1 = tempDir.appendingPathComponent("alpha.txt")
    let file2 = tempDir.appendingPathComponent("beta.md")
    try Data("a".utf8).write(to: file1)
    try Data("b".utf8).write(to: file2)
    let fItem1 = NSPasteboardItem()
    let fItem2 = NSPasteboardItem()
    fItem1.setData(Data(file1.absoluteString.utf8), forType: .fileURL)
    fItem2.setData(Data(file2.absoluteString.utf8), forType: .fileURL)
    board.clearContents()
    board.writeObjects([fItem1, fItem2])
    guard let fileEntry = manager.pollNow(frontmostOverride: ("com.apple.finder", "Finder")) else {
      throw ClipboardError("Failed to capture multi-file copy")
    }
    try check(fileEntry.contentKind == .file && fileEntry.itemCount == 2, "Multi-file metadata mismatch")
    board.clearContents()
    try check(manager.copyEntry(fileEntry, asPlainText: false, showNotice: false), "Multi-file copy back failed")
    let restoredFiles = board.pasteboardItems ?? []
    try check(
      restoredFiles.count == 2
        && restoredFiles[0].data(forType: .fileURL) == Data(file1.absoluteString.utf8)
        && restoredFiles[1].data(forType: .fileURL) == Data(file2.absoluteString.utf8),
      "Multi-file pasteboard items mismatch")

    // Large PNG (> 64 KB) blob externalization & thumbnail generation
    let largePNG = makeLargePNG(width: 480, height: 320)
    try check(largePNG.count > ClipboardStore.inlineThresholdBytes, "Test PNG was not > 64 KB: \(largePNG.count)")
    let imgItem = NSPasteboardItem()
    imgItem.setData(largePNG, forType: .png)
    board.clearContents()
    board.writeObjects([imgItem])
    guard let imgEntry = manager.pollNow(frontmostOverride: ("com.apple.Preview", "Preview")) else {
      throw ClipboardError("Failed to capture large image")
    }
    try check(imgEntry.contentKind == .image && imgEntry.thumbnailBlob != nil, "Image thumbnail missing")
    try check(store.loadThumbnail(for: imgEntry) != nil, "Failed to load thumbnail image")
    let blobFiles = try FileManager.default.contentsOfDirectory(at: store.blobsDirectory, includingPropertiesForKeys: nil)
    try check(blobFiles.count >= 2, "Expected image blob and thumbnail blob on disk")
    board.clearContents()
    try check(manager.copyEntry(imgEntry, asPlainText: false, showNotice: false), "Image copy back failed")
    try check(board.data(forType: .png) == largePNG, "Restored PNG bytes differ")

    // Retina thumbnail resolution check (960x540 -> max pixel dimension == 640)
    let retinaPNG = makeLargePNG(width: 960, height: 540)
    let retinaThumbData = ClipboardPlatformDetector.makeThumbnailPNG(from: [
      CapturedRepresentation(itemIndex: 0, typeOrder: 0, uti: "public.png", data: retinaPNG)
    ])
    guard let retinaThumbData,
      let retinaThumbRep = NSBitmapImageRep(data: retinaThumbData)
    else {
      throw ClipboardError("Failed to create 640px Retina thumbnail")
    }
    let retinaMaxDim = max(retinaThumbRep.pixelsWide, retinaThumbRep.pixelsHigh)
    try check(retinaMaxDim == 640, "Expected Retina thumbnail max dimension 640, got \(retinaMaxDim)")

    // 4. Yuji voice recording + post-correction update
    guard let voiceEntry = manager.recordVoice(
      text: "帮我把雨记的剪贴板打开。",
      mode: .dictate,
      targetAppBundleID: "com.apple.Notes",
      targetAppName: "备忘录",
      recognitionID: 42)
    else {
      throw ClipboardError("Failed to record voice entry")
    }
    try check(voiceEntry.isVoice && voiceEntry.platformID == "yuji", "Voice entry metadata mismatch")
    let textIDs = Set(store.search(query: "", filter: .text).map(\.id))
    let fileIDs = Set(store.search(query: "", filter: .files).map(\.id))
    let imageIDs = Set(store.search(query: "", filter: .images).map(\.id))
    try check(textIDs.contains(voiceEntry.id) && textIDs.contains(richEntry.id), "Missing text")
    try check(fileIDs.contains(fileEntry.id) && imageIDs.contains(imgEntry.id), "Missing file or image")
    try check(textIDs.isDisjoint(with: fileIDs) && textIDs.isDisjoint(with: imageIDs)
      && fileIDs.isDisjoint(with: imageIDs), "Overlapping clipboard filters")
    try check(textIDs.union(fileIDs).union(imageIDs) == Set(store.search(query: "").map(\.id)),
      "Filtered history lost entries")
    manager.updateVoiceEntry(recognitionID: 42, text: "帮我把语记的剪贴板打开。")
    guard let updatedVoice = store.entries.first(where: { $0.id == voiceEntry.id }) else {
      throw ClipboardError("Updated voice entry missing")
    }
    try check(updatedVoice.plainText == "帮我把语记的剪贴板打开。", "Voice entry text did not update")
    board.clearContents()
    try check(manager.copyEntry(updatedVoice, asPlainText: false, showNotice: false), "Voice copy back failed")
    try check(board.string(forType: .string) == "帮我把语记的剪贴板打开。", "Voice copied string mismatch")

    // 5. Privacy, suppression, and deduplication
    let countBeforeHidden = store.entries.count
    let hiddenItem = NSPasteboardItem()
    hiddenItem.setString("secret-password-123", forType: .string)
    hiddenItem.setData(Data([1]), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    board.clearContents()
    board.writeObjects([hiddenItem])
    try check(manager.pollNow(frontmostOverride: ("com.apple.Safari", "Safari")) == nil, "Concealed item was captured")
    try check(store.entries.count == countBeforeHidden, "Store count changed after concealed copy")

    let transientItem = NSPasteboardItem()
    transientItem.setString("transient", forType: .string)
    transientItem.setData(Data([1]), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    board.clearContents()
    board.writeObjects([transientItem])
    try check(manager.pollNow(frontmostOverride: ("com.apple.Safari", "Safari")) == nil, "Transient item was captured")

    manager.setSuppressed(true, currentChangeCount: nil)
    board.clearContents()
    board.setString("internal-selection-copy", forType: .string)
    try check(manager.pollNow(frontmostOverride: ("com.apple.TextEdit", "TextEdit")) == nil, "Suppressed copy was captured")
    manager.setSuppressed(false, currentChangeCount: board.changeCount)
    try check(manager.pollNow(frontmostOverride: ("com.apple.TextEdit", "TextEdit")) == nil, "Ended suppression still captured stale changeCount")

    // Deduplication vs distinct platform formats
    let sameTextPlain = NSPasteboardItem()
    sameTextPlain.setString("Shared Text", forType: .string)
    board.clearContents()
    board.writeObjects([sameTextPlain])
    let firstShared = manager.pollNow(frontmostOverride: ("com.apple.TextEdit", "TextEdit"))
    try check(firstShared != nil, "Expected first shared text entry")
    let afterFirstCount = store.entries.count

    board.clearContents()
    board.setString("Shared Text", forType: .string)
    let dedupShared = manager.pollNow(frontmostOverride: ("com.apple.TextEdit", "TextEdit"))
    try check(dedupShared?.id == firstShared?.id && store.entries.count == afterFirstCount,
      "Identical copy created duplicate entry")

    let sameTextHTML = NSPasteboardItem()
    sameTextHTML.setString("Shared Text", forType: .string)
    sameTextHTML.setData(Data("<b>Shared Text</b>".utf8), forType: .html)
    board.clearContents()
    board.writeObjects([sameTextHTML])
    let distinctRich = manager.pollNow(frontmostOverride: ("com.google.Chrome", "Google Chrome"))
    try check(distinctRich != nil && distinctRich?.id != firstShared?.id && store.entries.count == afterFirstCount + 1,
      "Different format with same plain text should remain distinct")

    // 6. Ten entries including pinned items, timer-independent privacy, and reopen.
    store.togglePin(imgEntry.id)
    manager.isPaused = true
    board.clearContents()
    board.setString("copied during pause", forType: .string)
    try check(manager.pollNow() == nil, "Captured during pause")
    try check(manager.recordVoice(text: "paused voice", mode: .dictate,
      targetAppBundleID: "", targetAppName: "", recognitionID: nil) == nil,
      "Voice capture ignored pause")
    manager.isPaused = false
    try check(manager.pollNow() == nil, "Captured paused content after resume")

    board.clearContents()
    board.setString("password-manager fixture", forType: .string)
    try check(manager.pollNow(frontmostOverride: ("com.agilebits.onepassword7", "1Password")) == nil,
      "Password manager copy was stored")

    let sourceType = NSPasteboard.PasteboardType("org.nspasteboard.source")
    func sourceItem(_ text: String, _ source: String? = nil) -> NSPasteboardItem {
      let item = NSPasteboardItem()
      item.setString(text, forType: .string)
      if let source { item.setString(source, forType: sourceType) }
      return item
    }

    let finder = (bundleID: "com.apple.finder", name: "Finder")
    board.clearContents()
    board.writeObjects([sourceItem("unknown before filter")])
    let unattributed = manager.pollNow(frontmostOverride: finder)
    try check(unattributed?.sourceBundleID == "" && unattributed?.platformName == "未知应用",
      "A foreground app was incorrectly treated as the clipboard source")

    defaults.set(["com.apple.TextEdit"], forKey: "clipboardIgnoredApps")
    let legacyManager = ClipboardManager(databaseURL: dbURL, board: board, defaults: defaults)
    try check(legacyManager.ignoredBundleIDs == ["com.apple.TextEdit"], "Legacy exclusions were not carried forward")
    let countBeforeSourceChecks = legacyManager.store.entries.count
    for items in [
      [sourceItem("unlabeled background copy")],
      [sourceItem("explicitly excluded background app", "com.apple.TextEdit")],
      [sourceItem("empty label", " ")],
      [sourceItem("conflicting label A", "com.apple.Preview"), sourceItem("conflicting label B", "com.apple.TextEdit")],
    ] {
      board.clearContents()
      board.writeObjects(items)
      try check(legacyManager.pollNow(frontmostOverride: finder) == nil,
        "A disallowed or unknown background source was captured")
    }
    try check(legacyManager.store.entries.count == countBeforeSourceChecks, "Blocked copy changed persisted history")
    board.clearContents()
    board.writeObjects([sourceItem("allowed background app", "com.apple.Preview")])
    try check(legacyManager.pollNow(frontmostOverride: finder)?.sourceBundleID == "com.apple.Preview",
      "Explicitly allowed source was lost or mislabeled")
    board.clearContents()
    board.writeObjects([sourceItem("do not backfill")])
    legacyManager.resetLegacyIgnoredApps()
    try check(legacyManager.pollNow(frontmostOverride: finder) == nil, "Reset retroactively captured skipped content")
    try check(defaults.stringArray(forKey: "clipboardIgnoredApps") == [], "Reset was not persisted")
    board.clearContents()
    board.writeObjects([sourceItem("password manager after reset", "com.apple.Passwords")])
    try check(legacyManager.pollNow(frontmostOverride: finder) == nil, "Reset removed built-in source protection")
    board.clearContents()
    let concealed = sourceItem("sensitive after reset")
    concealed.setData(Data([1]), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    board.writeObjects([concealed])
    try check(legacyManager.pollNow(frontmostOverride: finder) == nil, "Reset removed concealed-content protection")
    let afterReset = ClipboardManager(databaseURL: dbURL, board: board, defaults: defaults)
    try check(afterReset.ignoredBundleIDs.isEmpty, "Reset did not survive restart")
    board.clearContents()
    board.writeObjects([sourceItem("new unknown copy after reset")])
    try check(afterReset.pollNow(frontmostOverride: finder)?.plainText == "new unknown copy after reset",
      "New unknown copies were still blocked after reset")
    store.reload()

    for n in 1...12 {
      board.clearContents()
      board.setString("history test \(n)", forType: .string)
      try check(manager.pollNow(frontmostOverride: ("com.apple.TextEdit", "TextEdit")) != nil,
        "Capture failed for copy \(n)")
      try check(store.entries.count <= 10, "More than ten entries stored")
    }
    let reopened = ClipboardStore(at: dbURL)
    try check(reopened.entries.count == 10, "Unexpected count after restart")
    try check(reopened.entries.map(\.plainText) == (3...12).reversed().map { "history test \($0)" },
      "Retention did not keep the newest ten in order")

    reopened.clearAll()
    try check(reopened.entries.isEmpty, "clearAll did not empty entries")
    let blobsAfterClear = try FileManager.default.contentsOfDirectory(
      at: reopened.blobsDirectory, includingPropertiesForKeys: nil)
    try check(blobsAfterClear.isEmpty, "Orphan blobs remained after clearAll: \(blobsAfterClear)")

    // 7. Increasing retention, startup with saved settings, and shrinking.
    let configurableURL = tempDir.appendingPathComponent("configurable/Clipboard.sqlite")
    let configurable = ClipboardManager(databaseURL: configurableURL, board: board, defaults: defaults)
    configurable.setHistoryLimit(25)
    try check(configurable.historyLimit == 25, "The new limit was not applied")
    for n in 1...27 {
      try check(configurable.recordVoice(text: "retention test \(n)", mode: .dictate,
        targetAppBundleID: "", targetAppName: "", recognitionID: nil) != nil,
        "Configurable capture failed at \(n)")
    }
    try check(configurable.store.entries.count == 25, "The store still used the original limit")
    let restarted = ClipboardManager(databaseURL: configurableURL, board: board, defaults: defaults)
    try check(restarted.historyLimit == 25 && restarted.store.entries.count == 25,
      "Startup did not apply the saved limit before pruning")
    restarted.setHistoryLimit(999)
    try check(restarted.historyLimit == 25, "An unsupported limit was accepted")
    restarted.setHistoryLimit(5)
    try check(restarted.store.entries.map(\.plainText) == (23...27).reversed().map { "retention test \($0)" },
      "Reducing the limit did not retain the five newest records")
    let restartedAgain = ClipboardManager(databaseURL: configurableURL, board: board, defaults: defaults)
    try check(restartedAgain.historyLimit == 5 && restartedAgain.store.entries.count == 5,
      "The lower limit was not persisted")
    restartedAgain.setHistoryLimit(100)
    try check(restartedAgain.store.entries.count == 5, "Increasing the limit changed existing history")

    // 8. An older build can only see its legacy database and blob directory.
    let migrationRoot = tempDir.appendingPathComponent("upgrade")
    let legacyURL = migrationRoot.appendingPathComponent("Clipboard.sqlite")
    let legacy = ClipboardStore(at: legacyURL)
    let largeText = String(repeating: "旧版迁移", count: 8_000)
    guard let oldEntry = legacy.saveVoiceEntry(text: largeText, mode: .dictate,
      targetAppBundleID: "", targetAppName: "", recognitionID: nil) else {
      throw ClipboardError("Could not seed legacy clipboard")
    }
    legacy.togglePin(oldEntry.id)
    try FileManager.default.createDirectory(at: ClipboardStore.versionedDatabaseURL(in: migrationRoot)
      .deletingLastPathComponent(), withIntermediateDirectories: true)
    try ClipboardStore.migrateLegacyClipboard(in: migrationRoot)
    let currentURL = ClipboardStore.versionedDatabaseURL(in: migrationRoot)
    let migrated = ClipboardStore(at: currentURL, maxEntries: 25)
    try check(migrated.entries.first?.pinned == true && migrated.loadPayload(for: oldEntry.id) == legacy.loadPayload(for: oldEntry.id),
      "Migration lost the pin or external payload")
    for n in 1...24 {
      _ = migrated.saveVoiceEntry(text: "expanded \(n)", mode: .dictate,
        targetAppBundleID: "", targetAppName: "", recognitionID: nil)
    }
    try check(migrated.entries.count == 25, "Expanded store should have 25 entries")
    let downgraded = ClipboardStore(at: legacyURL)
    try check(downgraded.entries.count == 1, "Legacy app should see only its own history")
    downgraded.clearAll()
    try ClipboardStore.migrateLegacyClipboard(in: migrationRoot)
    let openedAgain = ClipboardStore(at: currentURL, maxEntries: 25)
    try check(openedAgain.entries.count == 25 && !openedAgain.loadPayload(for: oldEntry.id).isEmpty,
      "Legacy cleanup or repeated migration affected expanded history")

    let damaged = tempDir.appendingPathComponent("damaged")
    let damagedStore = ClipboardStore(at: damaged.appendingPathComponent("Clipboard.sqlite"))
    _ = damagedStore.saveVoiceEntry(text: largeText, mode: .dictate,
      targetAppBundleID: "", targetAppName: "", recognitionID: nil)
    try FileManager.default.removeItem(at: damagedStore.blobsDirectory)
    try ClipboardStore.migrateLegacyClipboard(in: damaged)
    let recovered = ClipboardStore(at: ClipboardStore.versionedDatabaseURL(in: damaged))
    try check(recovered.saveVoiceEntry(text: "new", mode: .dictate,
      targetAppBundleID: "", targetAppName: "", recognitionID: nil) != nil, "missing blob blocked new writes")

    // Async pipeline, hash-first thumbnail dedup, clearAll safety, and polling boundary checks
    let asyncDir = tempDir.appendingPathComponent("async-checks", isDirectory: true)
    try FileManager.default.createDirectory(at: asyncDir, withIntermediateDirectories: true)
    let asyncSuite = "local.yuji.clipboard.async." + UUID().uuidString
    let asyncDefaults = UserDefaults(suiteName: asyncSuite)!
    defer { asyncDefaults.removePersistentDomain(forName: asyncSuite) }
    let asyncBoard = NSPasteboard.withUniqueName()
    defer { asyncBoard.releaseGlobally() }

    let asyncManager = ClipboardManager(
      databaseURL: asyncDir.appendingPathComponent("Clipboard.sqlite"),
      board: asyncBoard,
      defaults: asyncDefaults)
    asyncManager.captureSystemClipboard = true

    let pngBytes = makeLargePNG(width: 240, height: 180)
    ClipboardManager.debugThumbnailBuildCount = 0
    let imgItem1 = NSPasteboardItem()
    imgItem1.setData(pngBytes, forType: .png)
    asyncBoard.clearContents()
    asyncBoard.writeObjects([imgItem1])
    try check(asyncManager.pollAsync(frontmostOverride: ("com.apple.Preview", "Preview")),
      "pollAsync did not enqueue first image")
    await asyncManager.store.waitForIdle()
    try check(ClipboardManager.debugThumbnailBuildCount == 1,
      "Expected 1 thumbnail build for first image, got \(ClipboardManager.debugThumbnailBuildCount)")
    try check(asyncManager.store.entries.count == 1 && asyncManager.store.entries[0].thumbnailBlob != nil,
      "First async image entry missing thumbnail")
    let seededEntryID = asyncManager.store.entries[0].id

    // Duplicate PNG must skip thumbnail decoding/encoding completely
    ClipboardManager.debugThumbnailBuildCount = 0
    for _ in 0..<5 {
      let dupItem = NSPasteboardItem()
      dupItem.setData(pngBytes, forType: .png)
      asyncBoard.clearContents()
      asyncBoard.writeObjects([dupItem])
      try check(asyncManager.pollAsync(frontmostOverride: ("com.apple.Preview", "Preview")),
        "pollAsync did not enqueue duplicate image")
    }
    await asyncManager.store.waitForIdle()
    try check(ClipboardManager.debugThumbnailBuildCount == 0,
      "Duplicate image triggered \(ClipboardManager.debugThumbnailBuildCount) thumbnail builds (expected 0)")
    try check(asyncManager.store.entries.count == 1 && asyncManager.store.entries[0].id == seededEntryID,
      "Duplicate image did not deduplicate to existing entry")
    try check(!asyncManager.store.loadPayload(for: seededEntryID).isEmpty,
      "Read-only loadPayload returned empty after async writes")

    // clearAll must prevent queued older async copies from resurrecting
    for idx in 1...4 {
      asyncBoard.clearContents()
      asyncBoard.setString("burst-\(idx)", forType: .string)
      _ = asyncManager.pollAsync(frontmostOverride: ("com.apple.TextEdit", "TextEdit"))
    }
    asyncManager.store.clearAll()
    await asyncManager.store.waitForIdle()
    try check(asyncManager.store.entries.isEmpty, "clearAll resurrected queued async copies")

    // Polling boundary: A followed by B before a single poll retains only B
    asyncBoard.clearContents()
    asyncBoard.setString("boundary-first-A", forType: .string)
    asyncBoard.clearContents()
    asyncBoard.setString("boundary-second-B", forType: .string)
    try check(asyncManager.pollAsync(frontmostOverride: ("com.apple.TextEdit", "TextEdit")),
      "pollAsync missed latest pasteboard copy")
    await asyncManager.store.waitForIdle()
    try check(asyncManager.store.entries.count == 1
      && asyncManager.store.entries[0].plainText == "boundary-second-B",
      "Polling boundary failed to retain only the latest copy")
    print("PASS")
  }

  private static func makeChromiumPickle(_ pairs: [(String, String)]) -> Data {
    var payload = Data()
    appendUInt32(UInt32(pairs.count), to: &payload)
    for (mime, value) in pairs {
      appendUTF16(mime, to: &payload)
      appendUTF16(value, to: &payload)
    }
    var out = Data()
    appendUInt32(UInt32(payload.count), to: &out)
    out.append(payload)
    return out
  }

  private static func appendUInt32(_ value: UInt32, to data: inout Data) {
    var le = value.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
  }

  private static func appendUTF16(_ string: String, to data: inout Data) {
    let units = Array(string.utf16)
    appendUInt32(UInt32(units.count), to: &data)
    for unit in units {
      var le = unit.littleEndian
      withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    let remainder = (units.count * 2) % 4
    if remainder != 0 {
      data.append(contentsOf: [UInt8](repeating: 0, count: 4 - remainder))
    }
  }

  private static func makeLargePNG(width: Int, height: Int) -> Data {
    let bytesPerPixel = 4
    var pixels = [UInt8](repeating: 0, count: width * height * bytesPerPixel)
    var state: UInt32 = 0x12345678
    for i in stride(from: 0, to: pixels.count, by: 4) {
      state = state &* 1664525 &+ 1013904223
      pixels[i] = UInt8((state >> 24) & 0xff)
      pixels[i + 1] = UInt8((state >> 16) & 0xff)
      pixels[i + 2] = UInt8((state >> 8) & 0xff)
      pixels[i + 3] = 255
    }
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: width,
      pixelsHigh: height,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: width * 4,
      bitsPerPixel: 32)!
    memcpy(rep.bitmapData, pixels, pixels.count)
    return rep.representation(using: .png, properties: [:])!
  }
}
