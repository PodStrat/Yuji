// Standalone AppKit check. Also link Shortcut, Target, BottomPanel, Overlay, Personalization and Language.
// The recording HUD only needs these two engine inputs; no model is loaded.
import AppKit
import Darwin

struct VoiceError: Error {
  let message: String
  init(_ message: String) { self.message = message }
}

let now = { ProcessInfo.processInfo.systemUptime }

@main struct ClipboardFallbackCheck {
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
      do {
        try await check()
        print("PASS")
        exit(0)
      } catch {
        fputs("\(error)\n", stderr)
        exit(1)
      }
    }
    app.run()
  }

  @MainActor static func check() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let overlay = VoiceOverlay()
    defer { overlay.panel.orderOut(nil) }
    func require(_ condition: Bool, _ message: String) throws {
      if !condition {
        throw NSError(
          domain: "ClipboardFallbackCheck", code: 1,
          userInfo: [NSLocalizedDescriptionKey: message])
      }
    }
    func waitForDismissal() async throws {
      let deadline = ContinuousClock.now + .seconds(4)
      while overlay.panel.isVisible && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(40))
      }
      try require(!overlay.panel.isVisible, "Speech bar did not dismiss after the completion animation")
    }
    func requireDeliveryReceipt(_ result: DraftDelivery, _ label: String) async throws {
      overlay.finish(result)
      try require(
        overlay.panel.isVisible && overlay.bar.accessibilityLabel() == label
          && overlay.panel.ignoresMouseEvents,
        "Wrong delivery receipt or mouse events intercepted")
      try await waitForDismissal()
    }

    let sample = "请检查 API 文档。\nPlease review the docs."
    overlay.show(.thinking)
    let fallback = try await DraftDelivery.deliver(sample, to: nil, clipboard: board)
    guard case .copied = fallback else { throw CocoaError(.fileWriteUnknown) }
    overlay.finish(fallback)
    try require(board.string(forType: .string) == sample, "Incomplete clipboard text")
    try require(
      overlay.panel.isVisible && overlay.bar.accessibilityLabel() == "已保留到剪贴板",
      "Missing status on the speech bar")
    try require(
      !overlay.panel.isKeyWindow && overlay.panel.ignoresMouseEvents,
      "The clipboard toast took focus or mouse input")
    try require(
      !NSApp.windows.contains { $0.isVisible && $0.title == "成稿" },
      "Result window opened automatically")
    try await waitForDismissal()
    try require(
      !overlay.panel.isVisible && board.string(forType: .string) == sample,
      "Toast did not expire or its expiry erased the clipboard")
    print("No input target: copied full text, transient nonactivating toast, no result window")

    if let flag = CommandLine.arguments.firstIndex(of: "--host-pid"),
      let raw = CommandLine.arguments.dropFirst(flag + 1).first, let pid = pid_t(raw)
    {
      let launchDeadline = ContinuousClock.now + .seconds(5)
      var url: URL?
      while ContinuousClock.now < launchDeadline {
        if let host = NSRunningApplication(processIdentifier: pid),
          let bundleURL = host.bundleURL,
          ["local.yuji.paste-only", "local.yuji.acceptance"].contains(host.bundleIdentifier)
        {
          url = bundleURL
          break
        }
        try await Task.sleep(for: .milliseconds(30))
      }
      if let url {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
          _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
        let activateDeadline = ContinuousClock.now + .seconds(3)
        while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid
          && ContinuousClock.now < activateDeadline
        {
          try await Task.sleep(for: .milliseconds(30))
        }
        try require(
          NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
          "Fixture did not activate")
      }
    }

    let front = NSWorkspace.shared.frontmostApplication
    overlay.finish(.copied)
    try await Task.sleep(for: .milliseconds(100))
    overlay.show(.listening(.dictate))
    try await Task.sleep(for: .milliseconds(3000))
    try require(
      overlay.panel.isVisible && !overlay.panel.ignoresMouseEvents,
      "The previous toast interrupted the next recording")
    let voiceFrame = overlay.panel.frame
    guard let visible = overlay.panel.screen?.visibleFrame else { throw CocoaError(.fileReadUnknown) }
    try require(abs(voiceFrame.minY - visible.minY) <= 1 && abs(voiceFrame.midX - visible.midX) <= 1,
      "Recording panel moved away from bottom center")
    try require(overlay.bar.toolTip == "听写" && overlay.bar.accessibilityLabel()?.contains("听写") == true,
      "Dictation lost its accessible label")
    let currentFront = NSWorkspace.shared.frontmostApplication
    try require(!overlay.panel.isKeyWindow && currentFront == front,
      "Recording took focus from the editor (was \(front?.bundleIdentifier ?? "nil"), now \(currentFront?.bundleIdentifier ?? "nil"))")
    print("Visible screen", visible, "recording panel", voiceFrame)
    overlay.show(.listening(.translate))
    overlay.show(.thinking)
    try require(overlay.bar.accessibilityLabel() == "翻译中" && overlay.panel.ignoresMouseEvents,
      "Wrong translation status or processing panel intercepted clicks")

    overlay.show(.listening(.rewrite))
    try require(overlay.bar.toolTip?.contains("改写要求") == true,
      "Missing voice command guidance")
    overlay.show(.rewriting)
    overlay.show(.composeListening)
    try require(overlay.bar.accessibilityLabel()?.contains("请说要写什么") == true,
      "Missing composition guidance")
    overlay.show(.thinking)
    try require(overlay.bar.accessibilityLabel() == "生成中", "Missing composition status")
    overlay.hide()

    overlay.show(.listening(.dictate))
    overlay.show(.thinking)
    overlay.bar.reach(.delivering)
    try await requireDeliveryReceipt(.pasteRequested, "整理完成")

    overlay.show(.listening(.dictate))
    overlay.hide()
    overlay.finish(.pasteRequested)
    try require(
      overlay.panel.isVisible && overlay.panel.alphaValue == 1
        && overlay.bar.accessibilityLabel() == "整理完成"
        && overlay.panel.ignoresMouseEvents,
      "Interrupted hide failed to show paste completion")
    try await waitForDismissal()

    let cancelled = Task { @MainActor in
      try await DraftDelivery.deliver("cancelled", to: nil, clipboard: board)
    }
    cancelled.cancel()
    do {
      _ = try await cancelled.value
      try require(false, "Cancellation was ignored")
    } catch is CancellationError {}
    try require(
      board.string(forType: .string) == sample, "Cancelled recording changed the clipboard")

    if CommandLine.arguments.contains("--with-swallowed-rewrite") {
      guard let target = EditTarget.capture(), target.appID == "local.yuji.acceptance",
        target.initial == "原句需要修改", let field = target.element
      else { throw VoiceError("Focus the isolated rewrite fixture first") }
      var range = CFRange(location: 0, length: ("原句需要修改" as NSString).length)
      guard let value = AXValueCreate(.cfRange, &range),
        AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success,
        let app = NSRunningApplication(processIdentifier: target.pid),
        let selected = try await EditTarget.captureSelection(in: app), selected.target != nil
      else { throw VoiceError("Could not select the original sentence") }

      let board = NSPasteboard.general
      let savedVersion = board.changeCount
      let saved = (board.pasteboardItems ?? []).map { item in
        let copy = NSPasteboardItem()
        for type in item.types {
          if let data = item.data(forType: type) { copy.setData(data, forType: type) }
        }
        return copy
      }
      try require(board.changeCount == savedVersion, "Clipboard changed during fixture setup")
      var ownedVersion: Int?
      defer {
        if board.changeCount == ownedVersion {
          board.clearContents()
          if !saved.isEmpty { board.writeObjects(saved) }
        }
      }
      let original = "原句需要修改"
      let draft = "修改后的句子 👩🏽‍💻。"
      let same = try await DraftDelivery.deliver(original, replacing: selected)
      guard case .unchanged = same else { throw VoiceError("Unchanged rewrite was not reported") }
      try require(board.changeCount == savedVersion, "Unchanged rewrite edited the clipboard")
      let result = try await DraftDelivery.deliver(draft, replacing: selected)
      if board.string(forType: .string) == draft { ownedVersion = board.changeCount }
      guard case .unverifiedRewriteCopied = result else { throw VoiceError("Paste failure hid the result") }
      try require(board.string(forType: .string) == draft && EditTarget.capture()?.initial == original,
        "Clipboard does not hold the full rewrite, or the fixture did not swallow paste")
      overlay.finish(result)
      try require(overlay.bar.accessibilityLabel() == "已保留到剪贴板",
        "Missing unverified rewrite notice")
      print("Swallowed rewrite: original untouched, complete clipboard draft, visible notice")

      guard let pending = try await EditTarget.captureSelection(in: app), pending.target != nil
      else { throw VoiceError("Could not capture the next rewrite") }
      let detached = RewriteSelection(text: original, target: nil)
      let newerCopy = "用户在生成期间复制的内容"
      board.clearContents()
      board.setString(newerCopy, forType: .string)
      let newerVersion = board.changeCount
      ownedVersion = newerVersion
      for rewrite in [pending, detached] {
        let delivery = try await DraftDelivery.deliver(draft, replacing: rewrite)
        if board.string(forType: .string) == draft { ownedVersion = board.changeCount }
        guard case .clipboardChanged = delivery else { throw VoiceError("Newer copy was not preferred") }
        try require(board.changeCount == newerVersion && board.string(forType: .string) == newerCopy,
          "Delivery modified the newer copy")
        overlay.finish(delivery)
      }
      try require(EditTarget.capture()?.initial == original
        && overlay.bar.accessibilityLabel() == "剪贴板已更改，可在识别历史查看",
        "Rewrite altered the editor or omitted the history notice")
      let protectedComposition = try await DraftDelivery.deliverComposition(
        draft, to: nil, clipboardVersion: newerVersion - 1)
      guard case .clipboardChanged = protectedComposition else { throw VoiceError("Composition overwrote a newer copy") }
      try require(board.changeCount == newerVersion && board.string(forType: .string) == newerCopy,
        "A composition without an editor changed the newer copy")
      print("Copy during rewrite: newer clipboard and original preserved with or without a target")
    }

    if CommandLine.arguments.contains("--with-readonly-editor") {
      let result = try await DraftDelivery.deliver("只读备用稿", clipboard: board)
      guard case .copied = result else { throw VoiceError("Read-only control received a paste") }
      try require(board.string(forType: .string) == "只读备用稿", "Read-only fallback missing")
      print("Read-only native editor: copied only")
    }

    if CommandLine.arguments.contains("--with-paste-only-editor") {
      guard let target = EditTarget.capture(), target.appID == "local.yuji.paste-only",
        target.range == nil, target.initial == nil else {
        throw VoiceError("Focus a fresh PasteOnlyHost first")
      }
      func received() -> String? {
        guard let field = target.element else { return nil }
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXHelpAttribute as CFString, &value)
        return value as? String
      }
      let text = "中文 👩🏽‍💻\nSecond line"
      let systemBoard = NSPasteboard.general
      let saved = (systemBoard.pasteboardItems ?? []).map { item in
        let copy = NSPasteboardItem()
        for type in item.types {
          if let data = item.data(forType: type) { copy.setData(data, forType: type) }
        }
        return copy
      }
      var ownedVersion: Int?
      defer {
        if systemBoard.changeCount == ownedVersion {
          systemBoard.clearContents()
          if !saved.isEmpty { systemBoard.writeObjects(saved) }
        }
      }
      let seed = NSPasteboardItem()
      seed.setString("原剪贴板", forType: .string)
      let image = NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in
        NSColor.blue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 1, height: 1)).fill()
        return true
      }.tiffRepresentation!
      seed.setData(image, forType: .tiff)
      let extra = NSPasteboardItem()
      let bytes = Data([0, 42, 255])
      let custom = NSPasteboard.PasteboardType("local.yuji.test-binary")
      extra.setData(bytes, forType: custom)
      systemBoard.clearContents()
      systemBoard.writeObjects([seed, extra])
      ownedVersion = systemBoard.changeCount
      overlay.show(.thinking)
      let first = Task { @MainActor in try await DraftDelivery.deliver(text) }
      let deadline = ContinuousClock.now + .seconds(2)
      while systemBoard.string(forType: .string) != text && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      let second = try await DraftDelivery.deliver("下一句")
      let result = try await first.value
      ownedVersion = systemBoard.changeCount
      guard case .pasteRequested = result, case .pasteRequested = second else {
        throw VoiceError("Expected two dispatched pastes")
      }
      try await requireDeliveryReceipt(result, "整理完成")
      try require(received() == text + "下一句", "Drafts not delivered once in order")
      let restored = systemBoard.pasteboardItems ?? []
      try require(restored.count == 2 && restored[0].string(forType: .string) == "原剪贴板"
        && restored[0].data(forType: .tiff) == image && restored[1].data(forType: custom) == bytes, "Multi-item clipboard not restored")
      let unverifiableDraft = "Composition on paste-only editor"
      guard let pasteOnlyTarget = EditTarget.capture() else { throw VoiceError("Missing paste-only target") }
      let unverifiable = try await DraftDelivery.deliverComposition(
        unverifiableDraft, to: pasteOnlyTarget, clipboardVersion: systemBoard.changeCount)
      ownedVersion = systemBoard.changeCount
      guard case .copied = unverifiable else { throw VoiceError("No-caret composition was not copied") }
      try require(received() == text + "下一句"
        && systemBoard.string(forType: .string) == unverifiableDraft,
        "Composition changed an unverified target or lost the clipboard draft")
      print("No caret: composition stays on the clipboard without changing the editor")

      let pending = Task { @MainActor in try await DraftDelivery.deliver("第三句") }
      let until = ContinuousClock.now + .seconds(2)
      while received() != text + "下一句" + "第三句" && ContinuousClock.now < until {
        try await Task.sleep(for: .milliseconds(15))
      }
      systemBoard.clearContents()
      systemBoard.setString("用户的新复制", forType: .string)
      ownedVersion = systemBoard.changeCount
      pending.cancel()
      _ = try? await pending.value
      try require(systemBoard.string(forType: .string) == "用户的新复制", "User copy was overwritten")
      print("No caret or Paste menu: ordered drafts, full clipboard restored, user copy wins")

      let seed2 = NSPasteboardItem()
      seed2.setString("原剪贴板", forType: .string)
      seed2.setData(image, forType: .tiff)
      let extra2 = NSPasteboardItem()
      extra2.setData(bytes, forType: custom)
      systemBoard.clearContents()
      systemBoard.writeObjects([seed2, extra2])
      ownedVersion = systemBoard.changeCount
      overlay.show(.listening(.dictate))
      overlay.show(.thinking)
      overlay.bar.reach(.delivering)
      let dispatchStart = now()
      var dispatchedAt: TimeInterval?
      var sawImmediateReceipt = false
      let fastTask = Task { @MainActor in
        try await DraftDelivery.deliver("即时反馈") {
          dispatchedAt = now() - dispatchStart
          overlay.finish(.pasteRequested)
          sawImmediateReceipt = overlay.panel.isVisible && overlay.bar.accessibilityLabel() == "整理完成"
        }
      }
      let idleWaitStart = now()
      var idleResumedAt: TimeInterval?
      let idleWaiter = Task { @MainActor in
        try await DraftDelivery.waitForClipboardIdle()
        idleResumedAt = now() - idleWaitStart
      }
      let cancelledIdle = Task { @MainActor in
        try await DraftDelivery.waitForClipboardIdle()
      }
      try await Task.sleep(for: .milliseconds(25))
      cancelledIdle.cancel()
      do {
        _ = try await cancelledIdle.value
        try require(false, "waitForClipboardIdle ignored cancellation")
      } catch is CancellationError {}

      let fastDelivery = try await fastTask.value
      ownedVersion = systemBoard.changeCount
      _ = try await idleWaiter.value
      guard case .pasteRequested = fastDelivery else {
        throw VoiceError("Expected pasteRequested from PasteOnlyHost")
      }
      try require(
        sawImmediateReceipt && (dispatchedAt ?? 99) < 0.15,
        "onDispatched lagged on paste-only editor: \(dispatchedAt.map { "\($0)s" } ?? "nil")")
      try require(
        (idleResumedAt ?? 0) >= 0.8,
        "waitForClipboardIdle resumed before background clipboard lease finished: \(idleResumedAt.map { "\($0)s" } ?? "nil")")
      let restoredAfterFast = systemBoard.pasteboardItems ?? []
      try require(
        restoredAfterFast.count == 2 && restoredAfterFast[0].string(forType: .string) == "原剪贴板"
          && restoredAfterFast[0].data(forType: .tiff) == image
          && restoredAfterFast[1].data(forType: custom) == bytes,
        "Multi-item clipboard not restored after immediate completion")
      try await waitForDismissal()
      print("Paste-only immediate feedback: onDispatched < 0.15s, clipboard idle sync and restore verified")

      if let index = CommandLine.arguments.firstIndex(of: "--switch-to"),
        let path = CommandLine.arguments.dropFirst(index + 1).first {
        let first = Task { @MainActor in try await DraftDelivery.deliver("切换前", clipboard: board) }
        let deadline = ContinuousClock.now + .seconds(2)
        while received()?.hasSuffix("切换前") != true && ContinuousClock.now < deadline {
          try await Task.sleep(for: .milliseconds(10))
        }
        try require(received()?.hasSuffix("切换前") == true, "Missing draft before switching")
        let queued = Task { @MainActor in try await DraftDelivery.deliver("原位置已变化", clipboard: board) }
        await Task.yield()
        let application = try await NSWorkspace.shared.openApplication(
          at: URL(fileURLWithPath: path), configuration: .init())
        defer { application.terminate() }
        _ = try await first.value
        guard case .copied = try await queued.value, board.string(forType: .string) == "原位置已变化",
          let current = EditTarget.capture(), current.pid == application.processIdentifier,
          current.initial == "" else { throw VoiceError("Queued paste changed its destination") }
        guard case .inserted = try await DraftDelivery.deliver("新光标", clipboard: board),
          EditTarget.capture()?.initial == "新光标" else { throw VoiceError("Missed the new front editor") }
        ownedVersion = systemBoard.changeCount
        print("Focus switch: queued paste copied only, next finished draft went to the new app")
      }
    }

    if CommandLine.arguments.contains("--with-stale-value-editor") {
      guard let target = EditTarget.capture(), target.appID == "local.yuji.paste-only",
        target.isEditable, target.initial == "", target.range == NSRange(location: 0, length: 0)
      else { throw VoiceError("Focus a fresh StaleValueEditor first") }
      func received() -> String? {
        guard let field = target.element else { return nil }
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXHelpAttribute as CFString, &value)
        return value as? String
      }
      let systemBoard = NSPasteboard.general
      let saved = (systemBoard.pasteboardItems ?? []).map { item in
        let copy = NSPasteboardItem()
        for type in item.types {
          if let data = item.data(forType: type) { copy.setData(data, forType: type) }
        }
        return copy
      }
      var ownedVersion: Int?
      defer {
        if systemBoard.changeCount == ownedVersion {
          systemBoard.clearContents()
          if !saved.isEmpty { systemBoard.writeObjects(saved) }
        }
      }
      systemBoard.clearContents()
      systemBoard.setString("原剪贴板", forType: .string)
      ownedVersion = systemBoard.changeCount

      let s1 = "第一句测试文本，共十八个字在这里。"
      let d1 = try await DraftDelivery.deliver(s1)
      ownedVersion = systemBoard.changeCount
      guard case .inserted(let t1) = d1 else { throw VoiceError("First stale-editor paste failed") }
      try require(t1.tracksEdits, "First normal paste should preserve edit tracking")
      try require(received() == s1 && systemBoard.string(forType: .string) == "原剪贴板",
        "First stale-editor paste did not deliver or restore clipboard")

      let s2 = "第二句测试文本，粘贴后 AXValue 不会更新。"
      let t2Start = now()
      let d2 = try await DraftDelivery.deliver(s2)
      let t2Elapsed = now() - t2Start
      ownedVersion = systemBoard.changeCount
      guard case .inserted(let t2) = d2 else { throw VoiceError("Second stale-editor paste failed") }
      try require(!t2.tracksEdits, "Stale AXValue paste must disable edit tracking")
      try require(t2Elapsed < 0.6, "Second stale-editor paste hit full timeout (\(t2Elapsed)s)")
      try require(received() == s1 + s2 && systemBoard.string(forType: .string) == "原剪贴板",
        "Second stale-editor paste did not deliver or restore clipboard")

      guard let staleSnapshot = EditTarget.capture(), let staleRange = staleSnapshot.range,
        let staleInitial = staleSnapshot.initial,
        NSMaxRange(staleRange) > (staleInitial as NSString).length
      else { throw VoiceError("StaleValueEditor did not expose out-of-bounds caret") }

      let s3 = "第三句测试文本，起点光标已经超出旧 AXValue 长度。"
      let t3Start = now()
      let d3 = try await DraftDelivery.deliver(s3)
      let t3Elapsed = now() - t3Start
      ownedVersion = systemBoard.changeCount
      guard case .inserted(let t3) = d3 else { throw VoiceError("Third stale-editor paste failed") }
      try require(!t3.tracksEdits, "Third stale AXValue paste must disable edit tracking")
      try require(t3Elapsed < 0.6, "Third stale-editor paste hit full timeout (\(t3Elapsed)s)")
      try require(received() == s1 + s2 + s3 && systemBoard.string(forType: .string) == "原剪贴板",
        "Third stale-editor paste did not deliver or restore clipboard")

      guard let compTarget = EditTarget.capture() else { throw VoiceError("Missing composition target") }
      let s4 = "第四句语音写作内容。"
      let t4Start = now()
      let d4 = try await DraftDelivery.deliverComposition(
        s4, to: compTarget, clipboardVersion: systemBoard.changeCount)
      let t4Elapsed = now() - t4Start
      ownedVersion = systemBoard.changeCount
      guard case .inserted = d4 else { throw VoiceError("Composition on stale AXValue editor failed") }
      try require(t4Elapsed < 0.6, "Composition on stale AXValue editor hit full timeout (\(t4Elapsed)s)")
      try require(received() == s1 + s2 + s3 + s4 && systemBoard.string(forType: .string) == "原剪贴板",
        "Composition on stale AXValue editor did not deliver or restore clipboard")

      guard let swallowTarget = EditTarget.capture() else { throw VoiceError("Missing swallow target") }
      let d5 = try await DraftDelivery.deliverComposition(
        "SWALLOW_COMPOSITION", to: swallowTarget, clipboardVersion: systemBoard.changeCount)
      ownedVersion = systemBoard.changeCount
      guard case .copied = d5 else { throw VoiceError("Swallowed composition was not kept on clipboard") }
      try require(systemBoard.string(forType: .string) == "SWALLOW_COMPOSITION"
        && received() == s1 + s2 + s3 + s4,
        "Swallowed composition modified draft or lost clipboard")
      print("Stale AXValue editor: multi-turn pastes and composition succeeded without 1s stall")
    }

    if CommandLine.arguments.contains("--with-editor") {
      guard let t = EditTarget.capture(), t.appID == "local.yuji.acceptance", t.initial == "" else {
        throw NSError(
          domain: "ClipboardFallbackCheck", code: 2,
          userInfo: [NSLocalizedDescriptionKey: "Focus the isolated AcceptanceHost editor first"])
      }
      func clipboardData() -> [[String: Data]] {
        (NSPasteboard.general.pasteboardItems ?? []).map { item in
          Dictionary(uniqueKeysWithValues: item.types.compactMap { t in item.data(forType: t).map { (t.rawValue, $0) } })
        }
      }
      let original = clipboardData()
      overlay.show(.thinking)
      let success = try await DraftDelivery.deliver("Original editor text", clipboard: board)
      guard case .inserted = success else { throw VoiceError("First native draft was not inserted") }
      try await requireDeliveryReceipt(success, "整理完成")
      try require(
        board.string(forType: .string) == sample
          && clipboardData() == original,
        "Successful native insertion replaced a clipboard")
      let next = try await DraftDelivery.deliver(" followed by a draft", clipboard: board)
      guard case .inserted = next else { throw VoiceError("Second native draft was not inserted") }
      overlay.finish(next)
      try require(
        board.string(forType: .string) == sample
          && clipboardData() == original,
        "Delivery after a text change replaced a clipboard")
      try require(
        EditTarget.capture()?.initial == "Original editor text followed by a draft",
        "Delivery did not use the current caret")
      guard let compositionTarget = EditTarget.capture() else { throw VoiceError("Missing native composition target") }
      let composition = try await DraftDelivery.deliverComposition(
        " + composition", to: compositionTarget, clipboardVersion: NSPasteboard.general.changeCount)
      guard case .inserted = composition else { throw VoiceError("Composition did not paste into the live editor") }
      try require(EditTarget.capture()?.initial == "Original editor text followed by a draft + composition"
        && clipboardData() == original, "Successful composition failed to restore the original clipboard")
      print("Both verified drafts used the current caret and restored the clipboard")
    }
  }
}
