import AppKit
import ApplicationServices
import Carbon.HIToolbox

private func attr(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
  var value: CFTypeRef?
  return AXUIElementCopyAttributeValue(e, key as CFString, &value) == .success ? value : nil
}
private func elementAttr(_ e: AXUIElement, _ key: String) -> AXUIElement? {
  guard let v = attr(e, key), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
  return (v as! AXUIElement)
}
private func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool? {
  var writable: DarwinBoolean = false
  guard AXUIElementIsAttributeSettable(element, attribute as CFString, &writable) == .success
  else { return nil }
  return writable.boolValue
}

@MainActor private func sendEditorShortcut(_ character: String, to pid: pid_t) -> Bool {
  guard CGPreflightPostEventAccess(), let key = Shortcut.commandKey(for: character),
    let source = CGEventSource(stateID: .privateState),
    let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
    let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false),
    NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
  else { return false }
  for event in [down, up] {
    event.flags = .maskCommand
    event.setIntegerValueField(.eventSourceUserData, value: editorShortcutEvent)
    event.postToPid(pid)
  }
  return true
}

private func selection(_ e: AXUIElement) -> NSRange? {
  guard let v = attr(e, kAXSelectedTextRangeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else {
    return nil
  }
  var r = CFRange()
  guard AXValueGetValue(v as! AXValue, .cfRange, &r), r.location >= 0, r.length >= 0 else {
    return nil
  }
  return NSRange(location: r.location, length: r.length)
}
private func rect(_ e: AXUIElement) -> CGRect? {
  guard let p = attr(e, kAXPositionAttribute), let s = attr(e, kAXSizeAttribute),
    CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID()
  else { return nil }
  var origin = CGPoint.zero
  var size = CGSize.zero
  guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
    AXValueGetValue(s as! AXValue, .cgSize, &size), size.width > 0, size.height > 0
  else { return nil }
  return CGRect(origin: origin, size: size)
}

// Copying a selection, fallback copies, and multi-part pastes share one system pasteboard.
@MainActor private enum ClipboardQueue {
  private static var busy = false
  private static var waiting: [CheckedContinuation<Void, Never>] = []
  private static var idleWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

  static func enter() async {
    if busy { await withCheckedContinuation { waiting.append($0) } }
    else { busy = true }
  }

  static func leave() {
    if waiting.isEmpty {
      busy = false
      let waiters = idleWaiters
      idleWaiters.removeAll()
      for waiter in waiters { waiter.continuation.resume() }
    } else {
      waiting.removeFirst().resume()
    }
  }

  static func waitUntilIdle() async throws {
    try Task.checkCancellation()
    guard busy else { return }
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
        } else if !busy {
          continuation.resume()
        } else {
          idleWaiters.append((id: id, continuation: continuation))
        }
      }
    } onCancel: {
      Task { @MainActor in
        guard let index = idleWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = idleWaiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
      }
    }
  }
}

@MainActor enum ClipboardTransaction {
  static var onIgnoreChangeCount: ((Int) -> Void)?
  static var onSuppressChanged: ((Bool, Int?) -> Void)?
  static func ignore(_ changeCount: Int) { onIgnoreChangeCount?(changeCount) }
  static func beginSuppression() { onSuppressChanged?(true, nil) }
  static func endSuppression(board: NSPasteboard = .general) {
    onSuppressChanged?(false, board.changeCount)
  }
}

@MainActor struct ClipboardSnapshot {
  private let items: [NSPasteboardItem]

  init?(board: NSPasteboard) { self.init(items: board.pasteboardItems) }

  init?(items originals: [NSPasteboardItem]?) {
    // nil is a read failure; [] is a genuinely empty pasteboard.
    guard let originals else { return nil }
    var copies: [NSPasteboardItem] = []
    for original in originals {
      let copy = NSPasteboardItem()
      let types = original.types
      guard !types.isEmpty else { return nil }
      for type in types {
        guard let data = original.data(forType: type), copy.setData(data, forType: type)
        else { return nil }
      }
      copies.append(copy)
    }
    items = copies
  }

  @discardableResult
  func restore(to board: NSPasteboard) -> Bool {
    board.clearContents()
    return items.isEmpty || board.writeObjects(items)
  }
}

@MainActor private struct PasteLease {
  private let saved: ClipboardSnapshot
  let version: Int

  init?(_ text: String, replacingVersion: Int, saved: ClipboardSnapshot, restored: inout Bool) {
    let board = NSPasteboard.general
    guard board.changeCount == replacingVersion else { return nil }
    self.saved = saved
    board.clearContents()
    guard board.setString(text, forType: .string) else {
      restored = saved.restore(to: board)
      ClipboardTransaction.ignore(board.changeCount)
      return nil
    }
    version = board.changeCount
    ClipboardTransaction.ignore(version)
  }

  func restore() {
    let board = NSPasteboard.general
    if board.changeCount == version {
      saved.restore(to: board)
      ClipboardTransaction.ignore(board.changeCount)
    }
  }
}

enum FinderSelection: Sendable {
  case files(paths: [String])
  case unavailable(String)

  // Query only the focused Finder view. A search field or a rename editor is still a text input.
  @MainActor static func capture(in app: NSRunningApplication?) async -> Self? {
    guard !Task.isCancelled, let app, app.bundleIdentifier == "com.apple.finder", AXIsProcessTrusted(),
      !IsSecureEventInputEnabled(), NSWorkspace.shared.frontmostApplication == app
    else { return nil }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.15)
    guard let focus = elementAttr(root, kAXFocusedUIElementAttribute),
      !["AXTextField", "AXTextArea", "AXComboBox"].contains(attr(focus, kAXRoleAttribute) as? String ?? ""),
      let items = selectedItems(in: focus)
    else { return nil }
    guard !items.isEmpty else { return .unavailable("请先在 Finder 中选中文件") }
    let snapshot = await resolve(items)
    guard !Task.isCancelled else { return nil }
    guard NSWorkspace.shared.frontmostApplication == app, !IsSecureEventInputEnabled(),
      let current = elementAttr(root, kAXFocusedUIElementAttribute), CFEqual(current, focus),
      let selected = selectedItems(in: current), selected.elementsEqual(items, by: { CFEqual($0, $1) })
    else { return .unavailable("Finder 选区已变化，请重新选择文件") }
    return snapshot
  }

  private static func selectedItems(in focus: AXUIElement) -> [AXUIElement]? {
    attr(focus, kAXSelectedRowsAttribute) as? [AXUIElement]
      ?? attr(focus, kAXSelectedChildrenAttribute) as? [AXUIElement]
  }

  // Finder may need several cross-process calls for each row. Resolve the entire snapshot off-main.
  @concurrent private static func resolve(_ items: [AXUIElement]) async -> Self? {
    var paths: [String] = []
    paths.reserveCapacity(items.count)
    for item in items {
      guard !Task.isCancelled else { return nil }
      guard let path = autoreleasepool(invoking: { fileURL(in: item)?.path }) else {
        return .unavailable("无法获取所有文件路径，请重新选择")
      }
      var info = stat()
      guard lstat(path, &info) == 0 else { return .unavailable("无法读取所选文件，请重新选择") }
      switch info.st_mode & S_IFMT {
      case S_IFREG: paths.append(path)
      case S_IFDIR: return .unavailable("请选择文件，不能选择文件夹")
      default: return .unavailable("请选择普通文件，不支持链接或特殊文件")
      }
    }
    return .files(paths: paths)
  }

  // List rows expose the URL under a cell. The other views use a group with an image or text field.
  private static func fileURL(in element: AXUIElement, depth: Int = 0) -> URL? {
    guard !Task.isCancelled else { return nil }
    if let reference = attr(element, kAXURLAttribute) as? NSURL, reference.isFileURL {
      // Resolve Finder's file ID now, before a later selection or rename can change the input.
      return reference.filePathURL
    }
    guard depth < 2, let children = attr(element, kAXChildrenAttribute) as? [AXUIElement]
    else { return nil }
    for child in children {
      if let url = fileURL(in: child, depth: depth + 1) { return url }
    }
    return nil
  }
}

@MainActor final class RewriteSelection {
  let text: String
  let clipboardVersion: Int
  private(set) var target: EditTarget?
  private var observer: AXObserver?
  private var activation: NSObjectProtocol?

  init(text: String, target: EditTarget?) {
    self.text = text
    self.target = target
    clipboardVersion = NSPasteboard.general.changeCount
    guard let target, let editor = target.element else { return }
    activation = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] event in
      let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      MainActor.assumeIsolated {
        if app?.processIdentifier != target.pid { self?.target = nil }
      }
    }
    let root = AXUIElementCreateApplication(target.pid)
    let result = AXObserverCreate(target.pid, { _, _, _, context in
      guard let context else { return }
      MainActor.assumeIsolated {
        let selection = Unmanaged<RewriteSelection>.fromOpaque(context).takeUnretainedValue()
        if selection.target?.selectionIsCurrent() == false { selection.target = nil }
      }
    }, &observer)
    guard result == .success, let observer else { return }
    let context = Unmanaged.passUnretained(self).toOpaque()
    for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification] {
      AXObserverAddNotification(observer, root, name as CFString, context)
    }
    for name in [kAXSelectedTextChangedNotification, kAXValueChangedNotification] {
      AXObserverAddNotification(observer, editor, name as CFString, context)
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
  }

  deinit {
    if let observer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
    if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
  }
}

enum DraftDelivery {
  case inserted(EditTarget)
  case pasteRequested
  case unverifiedRewriteCopied
  case unverifiedCompositionPaste
  case unchanged
  case partiallyPasted
  case copied
  case copyFailed
  case clipboardChanged
  case clipboardBackupUnavailable
  case rewriteRetained

  @MainActor static func waitForClipboardIdle() async throws {
    try await ClipboardQueue.waitUntilIdle()
  }

  @MainActor static func deliver(
    _ text: String, clipboard: NSPasteboard = .general,
    onDispatched: (@MainActor () -> Void)? = nil
  ) async throws -> Self {
    try Task.checkCancellation()
    let target = EditTarget.capture()
    await ClipboardQueue.enter()
    defer { ClipboardQueue.leave() }
    // A preceding queued draft may have advanced the caret in this editor.
    let live = EditTarget.capture()
    let current = live.flatMap { target?.sameDestination($0) == true ? $0 : nil }
    return try await deliverWhileHoldingClipboard(
      text, to: current, clipboard: clipboard, onDispatched: onDispatched)
  }

  @MainActor static func deliver(
    _ text: String, to target: EditTarget?, clipboard: NSPasteboard = .general,
    onDispatched: (@MainActor () -> Void)? = nil
  ) async throws -> Self {
    await ClipboardQueue.enter()
    defer { ClipboardQueue.leave() }
    return try await deliverWhileHoldingClipboard(
      text, to: target, clipboard: clipboard, onDispatched: onDispatched)
  }

  @MainActor static func deliver(
    _ text: String, replacing selection: RewriteSelection, verifiedTargetOnly: Bool = false,
    clipboard: NSPasteboard = .general, onVerified: (@MainActor () -> Void)? = nil
  ) async throws -> Self {
    await ClipboardQueue.enter()
    defer { ClipboardQueue.leave() }
    return try await deliverWhileHoldingClipboard(
      text, to: selection.target, replacing: selection, clipboard: clipboard,
      verifiedTargetOnly: verifiedTargetOnly, onVerified: onVerified)
  }

  @MainActor static func deliverComposition(
    _ text: String, to caret: EditTarget?, clipboardVersion: Int,
    onVerified: (@MainActor () -> Void)? = nil
  ) async throws -> Self {
    await ClipboardQueue.enter()
    defer { ClipboardQueue.leave() }
    return try await deliverWhileHoldingClipboard(
      text, to: caret, clipboard: .general, compositionVersion: clipboardVersion,
      onVerified: onVerified)
  }

  @MainActor private static func deliverWhileHoldingClipboard(
    _ text: String, to target: EditTarget?, replacing selection: RewriteSelection? = nil,
    clipboard: NSPasteboard, compositionVersion: Int? = nil, verifiedTargetOnly: Bool = false,
    onDispatched: (@MainActor () -> Void)? = nil, onVerified: (@MainActor () -> Void)? = nil
  ) async throws -> Self {
    try Task.checkCancellation()
    if let selection, text == selection.text { return .unchanged }
    if verifiedTargetOnly, target?.selectionIsCurrent() != true { return .rewriteRetained }
    if let target {
      switch await target.paste(text, replacing: selection, compositionVersion: compositionVersion,
        verifiedTargetOnly: verifiedTargetOnly, onDispatched: onDispatched, onVerified: onVerified) {
      case .verified: return .inserted(target)
      case .verifiedCaret: return .inserted(target.withoutEditTracking())
      case .posted: return verifiedTargetOnly ? .rewriteRetained :
        (compositionVersion == nil ? .pasteRequested : .unverifiedCompositionPaste)
      case .unverifiedRewriteCopied: return .unverifiedRewriteCopied
      case .partiallyPosted: return .partiallyPasted
      case .copied: return .copied
      case .clipboardChanged: return .clipboardChanged
      case .clipboardBackupUnavailable: return .clipboardBackupUnavailable
      case .notPosted, .rejected: break
      }
    }
    try Task.checkCancellation()
    if verifiedTargetOnly { return .rewriteRetained }
    let before = clipboard.changeCount
    if let expectedVersion = selection?.clipboardVersion ?? compositionVersion,
      before != expectedVersion { return .clipboardChanged }
    guard let saved = ClipboardSnapshot(board: clipboard) else { return .clipboardBackupUnavailable }
    guard clipboard.changeCount == before else { return .clipboardChanged }
    clipboard.clearContents()
    let copied = clipboard.setString(text, forType: .string)
    if !copied { saved.restore(to: clipboard) }
    if clipboard === NSPasteboard.general {
      ClipboardTransaction.ignore(clipboard.changeCount)
    }
    return copied ? .copied : .copyFailed
  }
}

struct EditTarget {
  let pid: pid_t
  let appID: String
  let element: AXUIElement?
  let range: NSRange?
  let initial: String?
  private let window: AXUIElement?
  private let frame: CGRect?
  private let chromiumNode: String?
  private let isCodexComposer: Bool
  private(set) var tracksEdits: Bool

  @MainActor static func captureSelection(in app: NSRunningApplication) async throws
    -> RewriteSelection?
  {
    guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(), app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
      NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
    else { return nil }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.15)
    let focus = elementAttr(root, kAXFocusedUIElementAttribute)
    if let focus, attr(focus, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole {
      return nil
    }
    let target = focus.flatMap {
      capture($0, pid: app.processIdentifier, appID: app.bundleIdentifier ?? "", root: root)
    }
    let selectable = target?.element ?? focus
    let editable = target?.isEditable == true
    let rangeText = target?.textInRange
    let selected = selectable.flatMap { attr($0, kAXSelectedTextAttribute) as? String }
    if let text = selected.flatMap({ $0.isEmpty ? nil : $0 }) ?? rangeText {
      return RewriteSelection(text: text, target: editable && rangeText == text ? target : nil)
    }
    if editable && target?.range?.length == 0 { return nil }

    // Some document views expose Copy without exposing selected text to AX.
    await ClipboardQueue.enter()
    defer { ClipboardQueue.leave() }
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
      !IsSecureEventInputEnabled() else { return nil }
    let board = NSPasteboard.general
    ClipboardTransaction.beginSuppression()
    defer { ClipboardTransaction.endSuppression(board: board) }
    let version = board.changeCount
    guard let saved = ClipboardSnapshot(board: board), board.changeCount == version else { return nil }
    try Task.checkCancellation()
    // Once Copy is dispatched, finish the clipboard transaction even if the session is cancelled.
    let text = await Task { @MainActor () -> String? in
      guard sendEditorShortcut("c", to: app.processIdentifier) else { return nil }
      let deadline = ContinuousClock.now + .milliseconds(350)
      repeat {
        let copiedVersion = board.changeCount
        if copiedVersion != version {
          // A copied Finder item can also offer its filename as text. Only an actual text
          // selection should reach rewrite, even if Finder could not resolve a file URL via AX.
          let finderItem = app.bundleIdentifier == "com.apple.finder" && board.types?.contains(.fileURL) == true
          let text = finderItem ? nil : board.string(forType: .string)
          guard board.changeCount == copiedVersion else { return nil }
          saved.restore(to: board)
          return text
        }
        try? await Task.sleep(for: .milliseconds(15))
      } while ContinuousClock.now < deadline
      return nil
    }.value
    try Task.checkCancellation()
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
      let text, !text.isEmpty
    else { return nil }
    return RewriteSelection(text: text, target: editable && rangeText == text ? target : nil)
  }

  static func capture(
    in application: NSRunningApplication? = NSWorkspace.shared.frontmostApplication
  ) -> EditTarget? {
    guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(), let app = application,
      app.processIdentifier != ProcessInfo.processInfo.processIdentifier
    else { return nil }
    return capture(pid: app.processIdentifier, appID: app.bundleIdentifier ?? "")
  }

  private static func capture(pid: pid_t, appID: String) -> EditTarget? {
    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(root, 0.15)
    var focus: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focus)
    if status == .success, let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() {
      return capture(focus as! AXUIElement, pid: pid, appID: appID, root: root)
    }
    guard status == .noValue || status == .attributeUnsupported,
      let window = elementAttr(root, kAXFocusedWindowAttribute) else { return nil }
    return EditTarget(pid: pid, appID: appID, element: nil,
      range: nil, initial: nil, window: window, frame: nil, chromiumNode: nil,
      isCodexComposer: false, tracksEdits: false)
  }

  @concurrent private static func captureOffMain(pid: pid_t, appID: String) async -> EditTarget? {
    autoreleasepool { capture(pid: pid, appID: appID) }
  }

  @concurrent private static func stringForRangeOffMain(
    _ element: AXUIElement, location: Int, length: Int
  ) async -> String? {
    autoreleasepool {
      var inserted = CFRange(location: location, length: length)
      var value: CFTypeRef?
      guard let parameter = AXValueCreate(.cfRange, &inserted),
        AXUIElementCopyParameterizedAttributeValue(
          element, kAXStringForRangeParameterizedAttribute as CFString,
          parameter, &value) == .success
      else { return nil }
      return value as? String
    }
  }

  private static func capture(
    _ focus: AXUIElement, pid: pid_t, appID: String, root: AXUIElement
  ) -> Self? {
    var e = focus
    if appID == "com.openai.codex", let editor = elementAttr(focus, "AXEditableAncestor"),
      (attr(editor, "AXDOMClassList") as? [String])?.contains("ProseMirror") == true
    {
      e = editor
    }
    let composer =
      appID == "com.openai.codex"
      && (attr(e, "AXDOMClassList") as? [String])?.contains("ProseMirror") == true
    let role = attr(e, kAXRoleAttribute) as? String ?? ""
    guard attr(e, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
      attr(e, kAXEnabledAttribute) as? Bool != false, attr(e, "AXEditable") as? Bool != false,
      attr(e, "AXReadOnly") as? Bool != true,
      !["AXButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXList", "AXTable",
        "AXOutline", "AXRow", "AXStaticText", "AXLink", "AXMenuItem"].contains(role)
    else { return nil }
    let chromiumNode = attr(e, "ChromeAXNodeId")
    let caret = selection(e)
    if !composer, ["AXTextArea", "AXTextField", "AXComboBox"].contains(role),
      isSettable(e, kAXValueAttribute) == false,
      chromiumNode != nil || (caret != nil && isSettable(e, kAXSelectedTextAttribute) == false)
    {
      // Read-only AppKit text views still expose a selection range.
      return nil
    }
    var value = attr(e, kAXValueAttribute) as? String
    // Codex exposes the editor's CSS placeholder as 13 characters of AXValue
    // on this machine. Detect the placeholder element, independent of locale.
    if composer, caret == NSRange(location: 0, length: 0),
      let children = attr(e, kAXChildrenAttribute) as? [AXUIElement], children.count == 1,
      (attr(children[0], "AXDOMClassList") as? [String])?.contains("placeholder") == true
    {
      value = ""
    }
    return EditTarget(
      pid: pid, appID: appID, element: e, range: caret, initial: value,
      window: elementAttr(e, kAXWindowAttribute) ?? elementAttr(root, kAXFocusedWindowAttribute),
      frame: rect(e),
      chromiumNode: Self.chromiumNodeID(chromiumNode),
      isCodexComposer: composer, tracksEdits: true)
  }

  func withoutEditTracking() -> Self {
    var copy = self
    copy.tracksEdits = false
    return copy
  }

  static func chromiumNodeID(_ value: CFTypeRef?) -> String? {
    if let id = value as? String, !id.isEmpty { return id }
    if let id = value as? NSNumber { return id.stringValue }
    return nil
  }

  static func expectedInsertion(_ text: String, at range: NSRange?, in initial: String?) -> String? {
    guard let range, let initial, NSMaxRange(range) <= (initial as NSString).length else {
      return nil
    }
    return (initial as NSString).replacingCharacters(in: range, with: text)
  }

  static func staleValueCaretAdvanced(
    _ text: String, from range: NSRange?, initial: String?,
    to currentRange: NSRange?, currentInitial: String?,
    isChromium: Bool, allowInBoundsAdvance: Bool
  ) -> Bool {
    let added = text.utf16.count
    guard added > 0, let range, let currentRange, let initial, let currentInitial,
      currentInitial == initial
    else { return false }
    let expectedCaret = NSRange(location: range.location + added, length: 0)
    guard currentRange == expectedCaret else { return false }
    if expectedCaret.location > (currentInitial as NSString).length { return true }
    return isChromium && allowInBoundsAdvance && added > 1 && range.length != added
  }
  nonisolated static func capturePrecedingText(pid: pid_t, appID: String) -> String {
    guard AXIsProcessTrusted(), pid != ProcessInfo.processInfo.processIdentifier else {
      return ""
    }
    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(root, 0.15)
    var focus: CFTypeRef?
    guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focus) == .success,
      let focus, CFGetTypeID(focus) == AXUIElementGetTypeID()
    else { return "" }
    var e = focus as! AXUIElement
    if appID == "com.openai.codex", let editor = elementAttr(e, "AXEditableAncestor"),
      (attr(editor, "AXDOMClassList") as? [String])?.contains("ProseMirror") == true
    {
      e = editor
    }
    let composer =
      appID == "com.openai.codex"
      && (attr(e, "AXDOMClassList") as? [String])?.contains("ProseMirror") == true
    let role = attr(e, kAXRoleAttribute) as? String ?? ""
    guard attr(e, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
      attr(e, kAXEnabledAttribute) as? Bool != false, attr(e, "AXEditable") as? Bool != false,
      attr(e, "AXReadOnly") as? Bool != true,
      !["AXButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXList", "AXTable",
        "AXOutline", "AXRow", "AXStaticText", "AXLink", "AXMenuItem"].contains(role)
    else { return "" }
    let chromiumNode = attr(e, "ChromeAXNodeId")
    guard let caret = selection(e), caret.location > 0 else { return "" }
    if !composer, ["AXTextArea", "AXTextField", "AXComboBox"].contains(role),
      isSettable(e, kAXValueAttribute) == false,
      chromiumNode != nil || isSettable(e, kAXSelectedTextAttribute) == false
    {
      return ""
    }
    if composer, caret == NSRange(location: 0, length: 0),
      let children = attr(e, kAXChildrenAttribute) as? [AXUIElement], children.count == 1,
      (attr(children[0], "AXDOMClassList") as? [String])?.contains("placeholder") == true
    {
      return ""
    }
    let start = max(0, caret.location - 160)
    let len = caret.location - start
    var cfRange = CFRange(location: start, length: len)
    if let axRange = AXValueCreate(.cfRange, &cfRange) {
      var slice: CFTypeRef?
      if AXUIElementCopyParameterizedAttributeValue(
        e, kAXStringForRangeParameterizedAttribute as CFString, axRange, &slice) == .success,
        let sliceText = slice as? String
      {
        return sliceText
      }
    }
    guard let value = attr(e, kAXValueAttribute) as? String,
      caret.location <= (value as NSString).length
    else { return "" }
    return (value as NSString).substring(with: NSRange(location: start, length: len))
  }

  var precedingText: String {
    guard let initial, let pos = range?.location, pos <= (initial as NSString).length else {
      return ""
    }
    let start = max(0, pos - 160)
    return (initial as NSString).substring(with: NSRange(location: start, length: pos - start))
  }
  var isEditable: Bool {
    guard let element else { return false }
    return isCodexComposer || isSettable(element, kAXSelectedTextAttribute) == true
      || isSettable(element, kAXValueAttribute) == true
  }
  private var textInRange: String? {
    guard let initial, let range, range.length > 0,
      NSMaxRange(range) <= (initial as NSString).length
    else { return nil }
    return (initial as NSString).substring(with: range)
  }
  private func sameWindow(_ live: Self) -> Bool {
    guard pid == live.pid, let window, let other = live.window else { return false }
    return CFEqual(window, other)
  }
  private func sameEditor(_ live: Self) -> Bool {
    guard pid == live.pid, let element, let other = live.element else { return false }
    if CFEqual(element, other) { return true }
    guard isCodexComposer, live.isCodexComposer, sameWindow(live) else { return false }
    if let chromiumNode, chromiumNode == live.chromiumNode { return true }
    return frame != nil && frame == live.frame && range != nil && live.range != nil
  }
  static func clipboardTarget(in app: NSRunningApplication?) -> Self? {
    guard let target = capture(in: app), target.isEditable,
      let range = target.range, range.location != NSNotFound else { return nil }
    return target
  }

  func canPasteClipboard() -> Bool {
    guard let live = Self.clipboardTarget(in: NSWorkspace.shared.frontmostApplication) else {
      return false
    }
    return sameEditor(live) && live.range == range
  }

  fileprivate func selectionIsCurrent() -> Bool {
    guard let live = Self.capture() else { return false }
    return sameEditor(live) && live.range == range && live.initial == initial
  }

  fileprivate func sameDestination(_ live: Self) -> Bool {
    guard sameWindow(live) else { return false }
    return (element == nil && live.element == nil) || sameEditor(live)
  }

  fileprivate enum PasteResult {
    case notPosted, rejected, posted, partiallyPosted, verified(EditTarget), verifiedCaret(EditTarget)
    case copied, unverifiedRewriteCopied, clipboardChanged, clipboardBackupUnavailable
  }

  @MainActor fileprivate func paste(
    _ text: String, replacing selection: RewriteSelection?, compositionVersion: Int? = nil,
    verifiedTargetOnly: Bool = false, onDispatched: (@MainActor () -> Void)? = nil,
    onVerified: (@MainActor () -> Void)? = nil
  ) async -> PasteResult {
    if let compositionVersion {
      guard isEditable, range?.length == 0 else { return .notPosted }
      // Long Codex pastes are converted to attachments instead of inline text.
      if isCodexComposer && text.utf16.count > 2000 { return .notPosted }
      return await insertOnce(text, clipboardVersion: compositionVersion,
        confirmedFailureOnly: true, onDispatched: nil, onVerified: onVerified,
        caretConfirmDelay: 0.03)
    }
    if let selection {
      guard isEditable, textInRange == selection.text else { return .notPosted }
      if isCodexComposer && text.utf16.count > 2000 { return .notPosted }
    }
    if isCodexComposer, text.utf16.count > 2000 {
      return await insertCodexParagraphs(text, onFinalDispatched: onDispatched)
    }
    return await insertOnce(text, clipboardVersion: selection?.clipboardVersion,
      retainUnverifiedRewrite: !verifiedTargetOnly,
      onDispatched: selection == nil ? onDispatched : nil,
      onVerified: selection == nil ? nil : onVerified,
      caretConfirmDelay: selection == nil ? 0.1 : 0.03)
  }

  @MainActor private func insertCodexParagraphs(
    _ text: String, onFinalDispatched: (@MainActor () -> Void)? = nil
  ) async -> PasteResult {
    // Codex converts a large individual paste into an attachment. Smaller
    // pastes insert inline. Confirm each paste and its caret before continuing.
    var target = self
    var start = text.startIndex
    var usedCaretVerification = false
    while start < text.endIndex {
      var end = start
      var length = 0
      while end < text.endIndex {
        let nextLength = text[end].utf16.count
        if end > start, length + nextLength > 2000 { break }
        length += nextLength
        text.formIndex(after: &end)
      }
      if end < text.endIndex {
        // Codex can add a paragraph break when a paste ends with a newline.
        // Carry boundary line breaks into the next paste with its text.
        while text.index(before: end) > start, text[text.index(before: end)].isNewline {
          text.formIndex(before: &end)
          length -= text[end].utf16.count
        }
      }
      let part = String(text[start..<end])
      guard let range = target.range else { return start == text.startIndex ? .notPosted : .partiallyPosted }
      let nextCaret = end < text.endIndex ? NSRange(location: range.location + length, length: 0) : nil
      let result = await target.insertOnce(
        part, nextCaret: nextCaret,
        onDispatched: end == text.endIndex ? onFinalDispatched : nil)
      switch result {
      case .verified(let written): target = written
      case .verifiedCaret(let written):
        target = written
        usedCaretVerification = true
      case .notPosted where start != text.startIndex,
        .clipboardBackupUnavailable where start != text.startIndex,
        .posted where end != text.endIndex:
        return .partiallyPosted
      default: return result
      }
      start = end
    }
    return usedCaretVerification ? .verifiedCaret(target) : .verified(target)
  }

  @MainActor private func insertOnce(
    _ text: String, nextCaret: NSRange? = nil, clipboardVersion: Int? = nil,
    confirmedFailureOnly: Bool = false, retainUnverifiedRewrite: Bool = true,
    onDispatched: (@MainActor () -> Void)? = nil,
    onVerified: (@MainActor () -> Void)? = nil,
    caretConfirmDelay: TimeInterval = 0.1
  ) async -> PasteResult {
    guard !Task.isCancelled, let live = Self.capture(), sameDestination(live),
      live.range == range, (range == nil || live.initial == initial) else { return .notPosted }
    let expected = Self.expectedInsertion(text, at: range, in: initial)
    let board = NSPasteboard.general
    let before = board.changeCount
    if let clipboardVersion, before != clipboardVersion { return .clipboardChanged }
    guard let saved = ClipboardSnapshot(board: board) else { return .clipboardBackupUnavailable }
    var restored = false
    guard let lease = PasteLease(text, replacingVersion: before, saved: saved, restored: &restored) else {
      return restored || board.changeCount == before ? .notPosted : .clipboardChanged
    }
    var keepDraft = false
    defer { if !keepDraft { lease.restore() } }
    // Materializing a promised clipboard item can take time. Recheck immediately before posting.
    let focused = Self.capture()
    guard board.changeCount == lease.version else { return .clipboardChanged }
    guard !Task.isCancelled, let focused, sameDestination(focused), focused.range == range,
      (range == nil || focused.initial == initial), sendEditorShortcut("v", to: pid)
    else {
      guard retainUnverifiedRewrite, clipboardVersion != nil, !Task.isCancelled else { return .notPosted }
      // The rewrite already holds the clipboard, so keep it as the fallback.
      keepDraft = true
      return .copied
    }

    onDispatched?()

    // Cancellation after dispatch cannot shorten the time the receiver has to consume the draft.
    let result = await Task { @MainActor in
      if range == nil && initial == nil {
        try? await Task.sleep(for: .seconds(1))
        return PasteResult.posted
      }
      return await verifyPaste(
        text, expected: expected, nextCaret: nextCaret, reportRejection: confirmedFailureOnly,
        allowInBoundsCaretVerification: clipboardVersion == nil || confirmedFailureOnly,
        caretConfirmDelay: caretConfirmDelay)
    }.value
    if !Task.isCancelled {
      switch result {
      case .verified, .verifiedCaret: onVerified?()
      default: break
      }
    }
    // Keep the existing draft only when the composition paste is known to have failed.
    // Unreadable editors are not evidence of failure, and must never trigger a second paste.
    if confirmedFailureOnly, case .rejected = result {
      guard !Task.isCancelled, board.changeCount == lease.version else { return .clipboardChanged }
      keepDraft = true
      return .copied
    }
    // Preserve the ordinary rewrite fallback separately from composition.
    if !confirmedFailureOnly, clipboardVersion != nil, case .posted = result, !Task.isCancelled {
      guard retainUnverifiedRewrite else { return .posted }
      guard board.changeCount == lease.version else { return .clipboardChanged }
      keepDraft = true
      return .unverifiedRewriteCopied
    }
    return result
  }

  @MainActor private func verifyPaste(
    _ text: String, expected: String?, nextCaret: NSRange?, reportRejection: Bool,
    allowInBoundsCaretVerification: Bool, caretConfirmDelay: TimeInterval
  ) async -> PasteResult {
    // Codex can replace its empty AXGroup with an AXTextArea on first input.
    // Read the live editor instead of verifying through the old proxy.
    let until = ProcessInfo.processInfo.systemUptime + 1.0
    var stayedUnchanged = true
    var caretVerifiedAt: TimeInterval?
    let selfPid = ProcessInfo.processInfo.processIdentifier
    @MainActor func probeLiveEditor() async -> Self? {
      guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
        let app = NSWorkspace.shared.frontmostApplication,
        app.processIdentifier != selfPid
      else { return nil }
      return await Self.captureOffMain(pid: app.processIdentifier, appID: app.bundleIdentifier ?? "")
    }
    try? await Task.sleep(for: .milliseconds(16))
    repeat {
      let currentEditor = await probeLiveEditor()
      if let current = currentEditor, nextCaret == nil || current.range == nextCaret,
        sameEditor(current) || (isCodexComposer && current.isCodexComposer && sameWindow(current))
      {
        if let expected, current.initial == expected,
          initial != expected || current.range != range { return .verified(current) }
        if range == nil, let initial, let value = current.initial,
          Self.containsInsertion(text, from: initial, to: value) { return .verified(current) }
        if expected == nil, let range, let currentField = current.element,
          await Self.stringForRangeOffMain(currentField, location: range.location, length: text.utf16.count) == text
        {
          return .verified(current)
        }
        if Self.staleValueCaretAdvanced(
          text, from: range, initial: initial,
          to: current.range, currentInitial: current.initial,
          isChromium: chromiumNode != nil, allowInBoundsAdvance: allowInBoundsCaretVerification)
        {
          let timestamp = ProcessInfo.processInfo.systemUptime
          if let since = caretVerifiedAt {
            if timestamp - since >= caretConfirmDelay { return .verifiedCaret(current) }
          } else {
            caretVerifiedAt = timestamp
          }
        } else {
          caretVerifiedAt = nil
        }
      } else {
        caretVerifiedAt = nil
      }
      if reportRejection, !confirmedUnchangedEditor(currentEditor) { stayedUnchanged = false }
      try? await Task.sleep(for: .milliseconds(16))
    } while ProcessInfo.processInfo.systemUptime < until
    let finalEditor = await probeLiveEditor()
    if caretVerifiedAt != nil, let final = finalEditor,
      nextCaret == nil || final.range == nextCaret,
      sameEditor(final) || (isCodexComposer && final.isCodexComposer && sameWindow(final)),
      Self.staleValueCaretAdvanced(
        text, from: range, initial: initial,
        to: final.range, currentInitial: final.initial,
        isChromium: chromiumNode != nil, allowInBoundsAdvance: allowInBoundsCaretVerification)
    {
      return .verifiedCaret(final)
    }
    if reportRejection && stayedUnchanged && confirmedUnchangedEditor(finalEditor) { return .rejected }
    return .posted
  }
  private func confirmedUnchangedEditor(_ current: Self?) -> Bool {
    guard let initial, let current, sameEditor(current), sameWindow(current) else { return false }
    return current.initial == initial && current.range == range
  }

  // With a readable value but no caret, prove the new value equals the old one
  // plus exactly this draft somewhere between an unchanged prefix and suffix.
  private static func containsInsertion(_ text: String, from before: String, to after: String) -> Bool {
    let added = text.utf16.count
    let length = before.utf16.count
    guard added > 0, after.utf16.count == length + added else { return false }
    let prefix = zip(before.utf16, after.utf16).prefix(while: ==).count
    let suffix = zip(before.utf16.reversed(), after.utf16.reversed()).prefix(while: ==).count
    let first = length - suffix
    guard first <= prefix else { return false }
    let possible = NSRange(location: first, length: prefix - first + added)
    return (after as NSString).range(of: text, options: .literal, range: possible).location != NSNotFound
  }

  func editedFragment(original: String) -> String? {
    guard tracksEdits, let live = Self.capture(), sameEditor(live), let initial, let range,
      NSMaxRange(range) <= (initial as NSString).length, let value = live.initial
    else { return nil }
    let before = (initial as NSString).substring(to: range.location)
    let after = (initial as NSString).substring(from: NSMaxRange(range))
    guard value.hasPrefix(before), value.hasSuffix(after) else { return nil }
    let length =
      (value as NSString).length - (before as NSString).length - (after as NSString).length
    guard length >= 0, length <= max(256, (original as NSString).length * 3) else { return nil }
    return (value as NSString).substring(
      with: NSRange(location: (before as NSString).length, length: length))
  }
}

@MainActor final class CorrectionTracker {
  private var editTimer: Timer?
  private var finishEdit: (() -> Void)?
  func finish() { finishEdit?() }
  func track(_ target: EditTarget, _ text: String, id: Int64, mode: VoiceMode, lexicon: Lexicon) {
    self.finish()
    let end = now() + 35
    var stable = text
    var pending = text
    var changed = now()
    func sample() -> Bool {
      guard let fragment = target.editedFragment(original: text), !fragment.isEmpty else {
        return false
      }
      if fragment != stable, fragment.hasSuffix(stable) && !fragment.hasPrefix(stable) {
        return false
      }
      if fragment != stable, fragment.hasPrefix(stable) {
        // Allow finishing a spelling at the end of a word, but not a new sentence.
        let suffix = fragment.dropFirst(stable.count)
        guard suffix.count <= 2, stable.last?.isLetter == true,
          suffix.allSatisfy({ $0.isASCII && $0.isLetter })
        else { return false }
      }
      if fragment != pending {
        pending = fragment
        changed = now()
      }
      if now() - changed >= 1.3 { stable = pending }
      return true
    }
    func finish(_ final: String) {
      if final != text {
        lexicon.correct(
          id: id, original: text, corrected: final, app: target.appID,
          learn: mode == .dictate)
      }
      editTimer?.invalidate()
      editTimer = nil
      finishEdit = nil
    }
    finishEdit = { finish(sample() ? pending : stable) }
    editTimer = Timer.scheduledTimer(withTimeInterval: 0.32, repeats: true) { _ in
      MainActor.assumeIsolated {
        if !sample() { finish(stable) } else if now() >= end { finish(pending) }
      }
    }
  }
}
