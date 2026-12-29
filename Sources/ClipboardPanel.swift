import AppKit
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers

private final class ClipboardFloatingPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

@MainActor final class ClipboardPanelState: ObservableObject {
  @Published var canPaste = false
  @Published var selectedID: Int64?
  @Published var keyboardScrollToken = 0
}

@MainActor final class ClipboardPanelController: NSObject, NSWindowDelegate {
  let manager: ClipboardManager
  private let state = ClipboardPanelState()
  private var panel: ClipboardFloatingPanel?
  private var pasteTarget: EditTarget?
  private var previousApp: NSRunningApplication?
  private var keyMonitor: Any?

  var isVisible: Bool { panel?.isVisible == true }

  init(manager: ClipboardManager) {
    self.manager = manager
    super.init()
  }

  deinit { if let keyMonitor { NSEvent.removeMonitor(keyMonitor) } }

  func toggle() {
    if isVisible {
      close(restoreFocus: true)
    } else {
      open()
    }
  }

  func open() {
    let front = NSWorkspace.shared.frontmostApplication
    previousApp = front.flatMap {
      $0.processIdentifier != ProcessInfo.processInfo.processIdentifier ? $0 : nil
    }

    pasteTarget = EditTarget.clipboardTarget(in: previousApp)
    state.canPaste = pasteTarget != nil
    state.selectedID = manager.store.entries.first?.id

    let panel = ensurePanel()
    position(panel)
    installKeyMonitor()
    panel.makeKeyAndOrderFront(nil)
  }

  func close(restoreFocus: Bool) {
    let target = previousApp
    previousApp = nil
    pasteTarget = nil
    removeKeyMonitor()
    panel?.orderOut(nil)
    if restoreFocus, let app = target, !app.isTerminated {
      NSApp.yieldActivation(to: app)
      app.activate()
    }
  }

  func windowDidResignKey(_ notification: Notification) {
    if notification.object as? NSWindow === panel {
      close(restoreFocus: false)
    }
  }

  private func ensurePanel() -> ClipboardFloatingPanel {
    if let panel { return panel }
    let size = NSSize(width: 416, height: 640)
    let p = ClipboardFloatingPanel(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
      backing: .buffered,
      defer: false)
    p.level = .floating
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = false
    p.hidesOnDeactivate = false
    p.isFloatingPanel = true
    p.isMovableByWindowBackground = false
    p.isReleasedWhenClosed = false
    p.acceptsMouseMovedEvents = true
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    p.delegate = self

    let root = ClipboardPanelView(
      manager: manager,
      state: state,
      onPaste: { [weak self] entry, asPlainText in
        self?.paste(entry, asPlainText: asPlainText)
      },
      onClose: { [weak self] in
        self?.close(restoreFocus: true)
      })
    let host = NSHostingView(rootView: root)
    host.sizingOptions = []
    p.contentView = host
    panel = p
    return p
  }

  private func position(_ panel: NSPanel) {
    let screen =
      NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
      ?? NSScreen.main
    let frame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
    let width = min(416, max(1, frame.width - 16))
    let height = min(max(320, frame.height - 28), min(760, max(1, frame.height - 16)))
    panel.setFrame(
      NSRect(x: frame.maxX - width, y: round(frame.midY - height / 2),
             width: width, height: height),
      display: false)
  }

  private func filteredEntries() -> [ClipboardEntry] {
    manager.store.entries
  }

  private func selectedEntry(in list: [ClipboardEntry]) -> ClipboardEntry? {
    if let id = state.selectedID, let found = list.first(where: { $0.id == id }) {
      return found
    }
    return list.first
  }

  private func paste(_ entry: ClipboardEntry, asPlainText: Bool) {
    guard let editor = pasteTarget else {
      copy(entry, asPlainText: asPlainText)
      return
    }
    let target = previousApp
    close(restoreFocus: false)
    Task { @MainActor in
      await manager.pasteEntry(entry, asPlainText: asPlainText, to: target) {
        editor.canPasteClipboard()
      }
    }
  }

  private func copy(_ entry: ClipboardEntry, asPlainText: Bool) {
    _ = manager.copyEntry(entry, asPlainText: asPlainText, showNotice: true)
    close(restoreFocus: true)
  }

  private func moveSelection(delta: Int) {
    let list = filteredEntries()
    guard !list.isEmpty else {
      state.selectedID = nil
      return
    }
    if let current = state.selectedID, let idx = list.firstIndex(where: { $0.id == current }) {
      let next = max(0, min(list.count - 1, idx + delta))
      state.selectedID = list[next].id
    } else {
      state.selectedID = list.first?.id
    }
    state.keyboardScrollToken &+= 1
  }

  private func installKeyMonitor() {
    removeKeyMonitor()
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, self.isVisible, event.window === self.panel else { return event }
      return self.handleKeyDown(event) ? nil : event
    }
  }

  private func removeKeyMonitor() {
    if let keyMonitor {
      NSEvent.removeMonitor(keyMonitor)
      self.keyMonitor = nil
    }
  }

  private func handleKeyDown(_ event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection([.shift, .control, .command, .option])
    let character = event.characters(byApplyingModifiers: [])?.lowercased()
    let keyCode = event.keyCode
    let list = filteredEntries()

    // Esc
    if keyCode == 53 && flags.isEmpty {
      close(restoreFocus: true)
      return true
    }

    // Up / Down or Ctrl+P / Ctrl+N
    if (keyCode == 125 && flags.isEmpty) || (character == "n" && flags == .control) {
      moveSelection(delta: 1)
      return true
    }
    if (keyCode == 126 && flags.isEmpty) || (character == "p" && flags == .control) {
      moveSelection(delta: -1)
      return true
    }

    // Enter / Return
    if (keyCode == 36 || keyCode == 76), flags.isEmpty || flags == .shift || flags == .option {
      guard let entry = selectedEntry(in: list) else { return true }
      if flags.contains(.shift) {
        copy(entry, asPlainText: false)
      } else {
        paste(entry, asPlainText: flags.contains(.option))
      }
      return true
    }

    // Direct quick-paste: 1..9 or Cmd+1..9
    if (flags.isEmpty || flags == .command), let character, let number = Int(character),
      (1...9).contains(number), number <= list.count {
      paste(list[number - 1], asPlainText: false)
      return true
    }

    // Cmd+C / Option+Cmd+C
    if flags.contains(.command) && !flags.contains(.control) && !flags.contains(.shift)
      && character == "c" {
      if let entry = selectedEntry(in: list) {
        copy(entry, asPlainText: flags.contains(.option))
      }
      return true
    }

    return false
  }
}

// MARK: - Card Presentation Helpers

enum ClipboardCardPresentation {
  static let cardMaxWidth: CGFloat = 272
  static let rightEdgeMargin: CGFloat = 14
  static let selectedShift: CGFloat = -12

  private static let dimensionRegex = try! NSRegularExpression(pattern: #"(\d{1,5})\s*[×xX]\s*(\d{1,5})"#)
  private static let hexColorRegex = try! NSRegularExpression(pattern: #"^#([0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$"#)
  @MainActor private static var iconCache: [String: NSImage] = [:]

  static func sanitizedSource(for entry: ClipboardEntry) -> String? {
    if entry.isVoice {
      let summary = entry.sourceSummary.trimmingCharacters(in: .whitespacesAndNewlines)
      return summary.isEmpty ? nil : summary
    }
    let raw = entry.sourceSummary.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return nil }
    let lower = raw.lowercased()
    if ["-", "未知应用", "纯文本", "localhost", "127.0.0.1", "::1", "0.0.0.0"].contains(lower) {
      return nil
    }
    if lower.hasPrefix("127.0.0.1:") || lower.hasPrefix("localhost:")
      || lower.hasPrefix("0.0.0.0:") || lower.hasPrefix("[::1]:") {
      return nil
    }
    return raw
  }

  static func parsedDimensions(from text: String) -> CGSize? {
    let range = NSRange(text.startIndex..., in: text)
    guard let match = dimensionRegex.firstMatch(in: text, range: range),
      let wRange = Range(match.range(at: 1), in: text),
      let hRange = Range(match.range(at: 2), in: text),
      let w = Double(text[wRange]), let h = Double(text[hRange]),
      w > 0, h > 0
    else { return nil }
    return CGSize(width: w, height: h)
  }

  static func imageCardSize(
    pixelSize: CGSize?,
    fallbackText: String,
    maxWidth: CGFloat = cardMaxWidth,
    minWidth: CGFloat = 132,
    minHeight: CGFloat = 54,
    maxHeight: CGFloat = 168
  ) -> (size: CGSize, shouldFill: Bool) {
    let validPixel = pixelSize.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
    guard let dims = validPixel ?? parsedDimensions(from: fallbackText) else {
      return (CGSize(width: 240, height: 135), false)
    }
    let aspect = dims.width / dims.height
    if aspect >= 1 {
      var w = maxWidth
      var h = round(w / aspect)
      if h > maxHeight {
        h = maxHeight
        w = max(minWidth, round(h * aspect))
      }
      if h < minHeight {
        return (CGSize(width: maxWidth, height: minHeight), true)
      }
      return (CGSize(width: w, height: h), false)
    } else {
      let h = maxHeight
      let w = round(h * aspect)
      if w < minWidth {
        return (CGSize(width: minWidth, height: h), true)
      }
      return (CGSize(width: w, height: h), false)
    }
  }

  static func imageDimensionLabel(pixelSize: CGSize?, fallbackText: String) -> String? {
    let validPixel = pixelSize.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
    guard let dims = parsedDimensions(from: fallbackText) ?? validPixel else { return nil }
    return "\(Int(dims.width.rounded()))×\(Int(dims.height.rounded()))"
  }

  static func parsedHexColor(from text: String) -> (hex: String, color: Color)? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let range = NSRange(trimmed.startIndex..., in: trimmed)
    guard let match = hexColorRegex.firstMatch(in: trimmed, range: range),
      let digitsRange = Range(match.range(at: 1), in: trimmed)
    else { return nil }
    var hex = String(trimmed[digitsRange]).uppercased()
    if hex.count == 3 {
      hex = hex.map { "\($0)\($0)" }.joined()
    }
    guard let value = UInt64(hex, radix: 16) else { return nil }
    let r, g, b, a: Double
    if hex.count == 8 {
      r = Double((value >> 24) & 0xFF) / 255
      g = Double((value >> 16) & 0xFF) / 255
      b = Double((value >> 8) & 0xFF) / 255
      a = Double(value & 0xFF) / 255
    } else {
      r = Double((value >> 16) & 0xFF) / 255
      g = Double((value >> 8) & 0xFF) / 255
      b = Double(value & 0xFF) / 255
      a = 1
    }
    return ("#\(hex)", Color(.sRGB, red: r, green: g, blue: b, opacity: a))
  }

  static func isCodeSnippet(_ entry: ClipboardEntry) -> Bool {
    if entry.formatLabel == "代码格式" { return true }
    guard entry.contentKind == .text else { return false }
    let text = entry.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return false }
    let tokens = ["func ", "struct ", "class ", "enum ", "const ", "let ", "import ", "return ", "->", "=>", "#!/"]
    if tokens.contains(where: { text.contains($0) }) { return true }
    let linePrefixes = ["git ", "curl ", "npm ", "swift ", "python "]
    return text.split(separator: "\n", omittingEmptySubsequences: true).contains { line in
      let trimmedLine = line.trimmingCharacters(in: .whitespaces)
      return linePrefixes.contains(where: { trimmedLine.hasPrefix($0) })
    }
  }

  static func fileNames(for entry: ClipboardEntry) -> [String] {
    let parts = entry.plainText
      .split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    return parts.isEmpty ? [entry.previewTitle] : parts
  }

  static func parsedLink(for entry: ClipboardEntry) -> (host: String, path: String)? {
    let candidates = [
      entry.plainText.trimmingCharacters(in: .whitespacesAndNewlines),
      entry.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
    ]
    for raw in candidates where !raw.isEmpty {
      guard let url = URL(string: raw), let rawHost = url.host, !rawHost.isEmpty else { continue }
      let host = rawHost.lowercased().hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
      var path = url.path
      if let query = url.query, !query.isEmpty {
        path += "?\(query)"
      }
      if path == "/" { path = "" }
      return (host, path)
    }
    return nil
  }

  @MainActor static func fileIcon(forFilename name: String) -> NSImage {
    let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
    let key = ext.isEmpty ? "__data__" : ext
    if let cached = iconCache[key] { return cached }
    let icon: NSImage
    if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
      icon = NSWorkspace.shared.icon(for: type)
    } else {
      icon = NSWorkspace.shared.icon(for: .data)
    }
    iconCache[key] = icon
    return icon
  }

  static func canPasteAsPlainText(_ entry: ClipboardEntry) -> Bool {
    entry.hasRichFormat && !entry.plainText.isEmpty && entry.contentKind != .image && entry.contentKind != .file
  }
}

// MARK: - Frameless Floating Dock Stack View

private struct ClipboardPanelView: View {
  @ObservedObject var manager: ClipboardManager
  @ObservedObject var state: ClipboardPanelState
  let onPaste: (ClipboardEntry, Bool) -> Void
  let onClose: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme

  private var entries: [ClipboardEntry] {
    manager.store.entries
  }

  private var selectedID: Int64? {
    if let id = state.selectedID, entries.contains(where: { $0.id == id }) { return id }
    return entries.first?.id
  }

  var body: some View {
    ZStack(alignment: .trailing) {
      Color.clear
        .contentShape(Rectangle())
        .onTapGesture { onClose() }

      if entries.isEmpty {
        emptyCard
          .padding(.trailing, ClipboardCardPresentation.rightEdgeMargin)
      } else {
        GeometryReader { geo in
          ScrollViewReader { proxy in
            ScrollView(.vertical) {
              LazyVStack(alignment: .trailing, spacing: 10) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                  FloatingClipboardRow(
                    manager: manager,
                    entry: entry,
                    index: index,
                    selected: selectedID == entry.id,
                    canPaste: state.canPaste,
                    onHover: { id in
                      if state.selectedID != id { state.selectedID = id }
                    },
                    onPaste: onPaste
                  )
                  .id(entry.id)
                }
              }
              .frame(maxWidth: .infinity, alignment: .trailing)
              .padding(.vertical, 24)
              .frame(minHeight: geo.size.height, alignment: .center)
              .background {
                Color.clear
                  .contentShape(Rectangle())
                  .onTapGesture { onClose() }
              }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .mask {
              VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                  .frame(height: 16)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                  .frame(height: 16)
              }
            }
            .onChange(of: state.keyboardScrollToken) { _, _ in
              guard let id = selectedID else { return }
              withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                proxy.scrollTo(id)
              }
            }
          }
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .onChange(of: entries.map(\.id)) { _, ids in
      if let current = state.selectedID, ids.contains(current) { return }
      state.selectedID = ids.first
    }
  }

  private var emptyCard: some View {
    let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
    return Text(emptyMessage)
      .font(.callout)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .frame(maxWidth: ClipboardCardPresentation.cardMaxWidth)
      .background {
        shape
          .fill(.regularMaterial)
          .overlay {
            shape.fill(colorScheme == .dark ? Color.black.opacity(0.18) : Color.white.opacity(0.45))
          }
      }
      .overlay {
        shape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.13), lineWidth: 1)
          .allowsHitTesting(false)
      }
      .shadow(
        color: .black.opacity(colorScheme == .dark ? 0.42 : 0.14),
        radius: 14, x: 0, y: 6)
  }

  private var emptyMessage: String {
    if manager.isPaused { return "收录已暂停，可前往设置恢复。" }
    if !manager.captureSystemClipboard { return "还没有记录。可在设置中开启系统剪贴板收录。" }
    return "暂无剪贴板记录"
  }
}

private struct FloatingClipboardRow: View {
  @ObservedObject var manager: ClipboardManager
  let entry: ClipboardEntry
  let index: Int
  let selected: Bool
  let canPaste: Bool
  let onHover: (Int64) -> Void
  let onPaste: (ClipboardEntry, Bool) -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    HStack(alignment: .center, spacing: 8) {
      if selected {
        actionColumn
          .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.92, anchor: .trailing)))
      }
      Button { onPaste(entry, false) } label: {
        cardContent
      }
      .buttonStyle(.plain)
      .accessibilityAddTraits(selected ? .isSelected : [])
    }
    .offset(x: selected ? ClipboardCardPresentation.selectedShift : 0)
    .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.16), value: selected)
    .padding(.trailing, ClipboardCardPresentation.rightEdgeMargin)
    .padding(.leading, 12)
    .frame(maxWidth: .infinity, alignment: .trailing)
    .contentShape(Rectangle())
    .onHover { hovering in
      if hovering { onHover(entry.id) }
    }
  }

  private var actionColumn: some View {
    let pillShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    return VStack(alignment: .trailing, spacing: 4) {
      Button { onPaste(entry, false) } label: {
        Text(canPaste ? "↵ 粘贴" : "↵ 复制")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.white)
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(Color.accentColor, in: pillShape)
          .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.2), radius: 8, x: 0, y: 3)
      }
      .buttonStyle(.plain)

      if ClipboardCardPresentation.canPasteAsPlainText(entry) {
        Button { onPaste(entry, true) } label: {
          Text("⌥↵ 纯文本")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background {
              pillShape
                .fill(.regularMaterial)
                .overlay {
                  pillShape.fill(colorScheme == .dark ? Color.black.opacity(0.2) : Color.white.opacity(0.5))
                }
            }
            .overlay {
              pillShape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.2 : 0.14), lineWidth: 0.8)
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.12), radius: 6, x: 0, y: 2)
        }
        .buttonStyle(.plain)
      }
    }
    .fixedSize()
  }

  @ViewBuilder private var cardContent: some View {
    if entry.contentKind == .image {
      imageCard
    } else if entry.contentKind == .file {
      fileCard
    } else if entry.isVoice {
      voiceCard
    } else if entry.contentKind == .text, let parsed = ClipboardCardPresentation.parsedHexColor(from: entry.plainText) {
      hexColorCard(hex: parsed.hex, color: parsed.color)
    } else if entry.contentKind == .link {
      linkCard
    } else if entry.contentKind == .platformObject {
      platformObjectCard
    } else if ClipboardCardPresentation.isCodeSnippet(entry) {
      codeCard
    } else {
      textCard
    }
  }

  // 1. Image Thumbnail Card
  private var imageCard: some View {
    let _ = manager.store.thumbnailRevision
    let cached = manager.store.cachedThumbnail(for: entry)
    let fallbackText = entry.formatLabel + " " + entry.previewTitle
    let layout = ClipboardCardPresentation.imageCardSize(pixelSize: cached?.size, fallbackText: fallbackText)
    let dimLabel = ClipboardCardPresentation.imageDimensionLabel(pixelSize: cached?.size, fallbackText: fallbackText)
    let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)

    return ZStack {
      if let image = cached {
        ZStack {
          Color(nsColor: .windowBackgroundColor)
          if layout.shouldFill {
            Image(nsImage: image)
              .resizable()
              .scaledToFill()
              .frame(width: layout.size.width, height: layout.size.height)
              .clipped()
          } else {
            Image(nsImage: image)
              .resizable()
              .scaledToFit()
              .frame(width: layout.size.width, height: layout.size.height)
          }
        }
      } else {
        ZStack {
          shape.fill(.regularMaterial)
          VStack(spacing: 5) {
            Image(systemName: "photo")
              .font(.system(size: 20))
              .foregroundStyle(.secondary)
            Text(entry.formattedSize)
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
              .monospacedDigit()
          }
        }
      }
    }
    .frame(width: layout.size.width, height: layout.size.height)
    .clipShape(shape)
    .overlay(alignment: .topTrailing) {
      if selected && index < 9 {
        Text("⌘\(index + 1)")
          .font(.system(size: 9.5, weight: .bold))
          .monospacedDigit()
          .foregroundStyle(.white)
          .padding(.horizontal, 5.5)
          .padding(.vertical, 2)
          .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
          .padding(6)
      }
    }
    .overlay(alignment: .topLeading) {
      if entry.pinned {
        Image(systemName: "pin.fill")
          .font(.system(size: 9.5, weight: .semibold))
          .foregroundStyle(Color(nsColor: BottomPanelStyle.amber))
          .padding(5)
          .background(Color(red: 12 / 255, green: 15 / 255, blue: 20 / 255, opacity: 0.72), in: Circle())
          .padding(6)
          .accessibilityLabel("已置顶")
      }
    }
    .overlay(alignment: .bottomTrailing) {
      let badgeText: String = {
        if let dimLabel {
          return selected ? "\(dimLabel) · \(entry.formattedSize)" : dimLabel
        }
        return entry.formattedSize
      }()
      Text(verbatim: badgeText)
        .font(.system(size: 9.5, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(.white)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2.5)
        .background(Color(red: 12 / 255, green: 15 / 255, blue: 20 / 255, opacity: 0.72), in: Capsule())
        .opacity(selected ? 1 : 0.78)
        .padding(6)
    }
    .overlay {
      shape.strokeBorder(
        selected ? Color.accentColor : Color.primary.opacity(colorScheme == .dark ? 0.22 : 0.14),
        lineWidth: selected ? 2.5 : 1
      )
      .allowsHitTesting(false)
    }
    .shadow(
      color: .black.opacity(
        colorScheme == .dark
          ? (selected ? 0.62 : 0.44)
          : (selected ? 0.28 : 0.16)
      ),
      radius: selected ? 20 : 12, x: 0, y: selected ? 8 : 5
    )
    .contentShape(shape)
    .task(id: entry.thumbnailBlob) {
      manager.store.requestThumbnail(for: entry)
    }
  }

  // 2. File / Multi-File Stacked Card
  private var fileCard: some View {
    let names = ClipboardCardPresentation.fileNames(for: entry)
    let count = max(entry.itemCount, names.count)
    let primary = names.first ?? entry.previewTitle
    let ext = URL(fileURLWithPath: primary).pathExtension.uppercased()
    let isMulti = count > 1
    let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)

    let front = HStack(spacing: 10) {
      Image(nsImage: ClipboardCardPresentation.fileIcon(forFilename: primary))
        .resizable()
        .scaledToFit()
        .frame(width: 34, height: 34)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 4) {
          if entry.pinned {
            Image(systemName: "pin.fill")
              .font(.system(size: 9))
              .foregroundStyle(Color(nsColor: BottomPanelStyle.amber))
              .accessibilityLabel("已置顶")
          }
          Text(verbatim: primary)
            .font(.system(size: 12.5, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)
        }

        HStack(spacing: 5) {
          if isMulti {
            Text("共 \(count) 个文件")
              .font(.system(size: 9.5, weight: .semibold))
              .padding(.horizontal, 5)
              .padding(.vertical, 1.5)
              .background(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                          in: RoundedRectangle(cornerRadius: 4, style: .continuous))
              .fixedSize()
            if names.count > 1 {
              Text(verbatim: names[1])
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
          } else {
            if !ext.isEmpty {
              Text(verbatim: ext)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .fixedSize()
            }
            if entry.totalBytes > 0 {
              Text(verbatim: entry.formattedSize)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize()
            }
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(10)
    .frame(width: ClipboardCardPresentation.cardMaxWidth, alignment: .leading)
    .floatingCardSurface(selected: selected, index: index, shape: shape, colorScheme: colorScheme)

    return Group {
      if isMulti {
        ZStack {
          shape
            .fill(.regularMaterial)
            .overlay { shape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.1), lineWidth: 0.8) }
            .opacity(0.62)
            .rotationEffect(.degrees(-2.0))
            .offset(x: -3, y: 4)
            .padding(.horizontal, 4)
          shape
            .fill(.regularMaterial)
            .overlay { shape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12), lineWidth: 0.8) }
            .opacity(0.82)
            .rotationEffect(.degrees(1.4))
            .offset(x: 2, y: 2)
            .padding(.horizontal, 2)
          front
        }
        .padding(.bottom, 4)
      } else {
        front
      }
    }
  }

  // 3. Yuji Voice Card
  private var voiceCard: some View {
    let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
    let accent = voiceAccentColor
    let bodyText = trimmedSnippet(entry.plainText, fallback: entry.previewTitle)

    return VStack(alignment: .leading, spacing: 5) {
      Text(verbatim: bodyText)
        .font(.system(size: 12.5))
        .lineLimit(3)
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)

      HStack(spacing: 4) {
        if entry.pinned {
          Image(systemName: "pin.fill")
            .font(.system(size: 9))
            .accessibilityLabel("已置顶")
        }
        Text(verbatim: entry.sourceSummary)
          .font(.system(size: 10.5, weight: .medium))
          .lineLimit(1)
      }
      .foregroundStyle(accent)
    }
    .padding(.leading, 13)
    .padding(.trailing, 12)
    .padding(.vertical, 9)
    .frame(maxWidth: ClipboardCardPresentation.cardMaxWidth, alignment: .leading)
    .overlay(alignment: .leading) {
      RoundedRectangle(cornerRadius: 2, style: .continuous)
        .fill(accent)
        .frame(width: 3)
        .padding(.vertical, 9)
        .padding(.leading, 1)
        .allowsHitTesting(false)
    }
    .floatingCardSurface(selected: selected, index: index, shape: shape, colorScheme: colorScheme)
  }

  private var voiceAccentColor: Color {
    switch entry.voiceMode {
    case "translate":
      colorScheme == .dark
        ? Color(nsColor: BottomPanelStyle.blue)
        : Color(.sRGB, red: 0.14, green: 0.42, blue: 0.88)
    case "rewrite":
      colorScheme == .dark
        ? Color(nsColor: BottomPanelStyle.amber)
        : Color(.sRGB, red: 0.82, green: 0.48, blue: 0.04)
    default:
      colorScheme == .dark
        ? Color(nsColor: BottomPanelStyle.mint)
        : Color(.sRGB, red: 0.03, green: 0.59, blue: 0.42)
    }
  }

  // 4. HEX Color Pill Card
  private func hexColorCard(hex: String, color: Color) -> some View {
    let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
    return HStack(spacing: 8) {
      Circle()
        .fill(color)
        .frame(width: 16, height: 16)
        .overlay {
          Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.7)
        }
      Text(verbatim: hex)
        .font(.system(size: 12, weight: .semibold, design: .monospaced))
      if entry.pinned {
        Image(systemName: "pin.fill")
          .font(.system(size: 9))
          .foregroundStyle(Color(nsColor: BottomPanelStyle.amber))
          .accessibilityLabel("已置顶")
      }
    }
    .padding(.leading, 9)
    .padding(.trailing, 14)
    .padding(.vertical, 8)
    .floatingCardSurface(selected: selected, index: index, shape: shape, colorScheme: colorScheme)
  }

  // 5. Link Card
  private var linkCard: some View {
    let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
    let parsed = ClipboardCardPresentation.parsedLink(for: entry)
    let cyan = colorScheme == .dark
      ? Color(.sRGB, red: 0.49, green: 0.83, blue: 0.99)
      : Color(.sRGB, red: 0.01, green: 0.52, blue: 0.78)

    return HStack(spacing: 9) {
      ZStack {
        Circle().fill(cyan.opacity(0.16))
        Image(systemName: "link")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(cyan)
      }
      .frame(width: 22, height: 22)
      .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 4) {
          if entry.pinned {
            Image(systemName: "pin.fill")
              .font(.system(size: 9))
              .foregroundStyle(Color(nsColor: BottomPanelStyle.amber))
              .accessibilityLabel("已置顶")
          }
          Text(verbatim: parsed?.host ?? entry.previewTitle)
            .font(.system(size: 12.5, weight: .semibold))
            .lineLimit(1)
        }
        if let path = parsed?.path, !path.isEmpty {
          Text(verbatim: path)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 8.5)
    .frame(maxWidth: ClipboardCardPresentation.cardMaxWidth, alignment: .leading)
    .floatingCardSurface(selected: selected, index: index, shape: shape, colorScheme: colorScheme)
  }

  // 6. Platform Native Object Card
  private var platformObjectCard: some View {
    let _ = manager.store.thumbnailRevision
    let cached = manager.store.cachedThumbnail(for: entry)
    let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
    let badgeTint = colorScheme == .dark
      ? Color(.sRGB, red: 0.77, green: 0.71, blue: 0.99)
      : Color(.sRGB, red: 0.49, green: 0.23, blue: 0.93)

    return HStack(spacing: 10) {
      if let image = cached {
        Image(nsImage: image)
          .resizable()
          .scaledToFill()
          .frame(width: 56, height: 40)
          .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
          .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8)
          }
      }
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 4) {
          if entry.pinned {
            Image(systemName: "pin.fill")
              .font(.system(size: 9))
              .foregroundStyle(Color(nsColor: BottomPanelStyle.amber))
              .accessibilityLabel("已置顶")
          }
          Text(verbatim: entry.formatLabel)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(badgeTint)
            .lineLimit(1)
        }
        Text(verbatim: entry.previewTitle)
          .font(.system(size: 12, weight: .medium))
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
        if entry.totalBytes > 0 {
          Text(verbatim: entry.formattedSize)
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(9)
    .frame(width: ClipboardCardPresentation.cardMaxWidth, alignment: .leading)
    .floatingCardSurface(selected: selected, index: index, shape: shape, colorScheme: colorScheme)
    .task(id: entry.thumbnailBlob) {
      if entry.thumbnailBlob != nil {
        manager.store.requestThumbnail(for: entry)
      }
    }
  }

  // 7. Code Snippet Card
  private var codeCard: some View {
    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    let codeText = trimmedSnippet(entry.plainText, fallback: entry.previewTitle)
    let source = ClipboardCardPresentation.sanitizedSource(for: entry)
      ?? (entry.formatLabel == "代码格式" ? entry.formatLabel : nil)

    return VStack(alignment: .leading, spacing: 5) {
      Text(verbatim: codeText)
        .font(.system(size: 11.5, design: .monospaced))
        .lineLimit(3)
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
      if entry.pinned || source != nil {
        HStack(spacing: 4) {
          if entry.pinned {
            Image(systemName: "pin.fill")
              .font(.system(size: 9))
              .foregroundStyle(Color(nsColor: BottomPanelStyle.amber))
              .accessibilityLabel("已置顶")
          }
          if let source {
            Text(verbatim: source)
              .font(.system(size: 10))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
      }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 8.5)
    .frame(maxWidth: ClipboardCardPresentation.cardMaxWidth, alignment: .leading)
    .floatingCardSurface(selected: selected, index: index, shape: shape, colorScheme: colorScheme)
  }

  // 8. Rich Text / HTML / Plain Text Card
  private var textCard: some View {
    let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
    let bodyText = trimmedSnippet(entry.plainText, fallback: entry.previewTitle)
    let isRichOrHTML = entry.contentKind == .richText || entry.contentKind == .html
    let source = ClipboardCardPresentation.sanitizedSource(for: entry)
    let showSource = source != nil && (!isRichOrHTML || source != entry.formatLabel)
    let showFooter = entry.pinned || isRichOrHTML || showSource

    return VStack(alignment: .leading, spacing: 5) {
      Text(verbatim: bodyText)
        .font(.system(size: 12.5))
        .lineLimit(3)
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
      if showFooter {
        HStack(spacing: 5) {
          if entry.pinned {
            Image(systemName: "pin.fill")
              .font(.system(size: 9))
              .foregroundStyle(Color(nsColor: BottomPanelStyle.amber))
              .accessibilityLabel("已置顶")
          }
          if isRichOrHTML {
            Text(verbatim: entry.formatLabel)
              .font(.system(size: 9.5, weight: .medium))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5)
              .padding(.vertical, 1.5)
              .background(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07),
                          in: RoundedRectangle(cornerRadius: 4, style: .continuous))
              .fixedSize()
          }
          if showSource, let source {
            Text(verbatim: source)
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .frame(maxWidth: ClipboardCardPresentation.cardMaxWidth, alignment: .leading)
    .floatingCardSurface(selected: selected, index: index, shape: shape, colorScheme: colorScheme)
  }

  private func trimmedSnippet(_ text: String, fallback: String) -> String {
    let trimmed = String(text.prefix(480)).trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? fallback : trimmed
  }
}

private extension View {
  func floatingCardSurface<S: InsettableShape>(
    selected: Bool,
    index: Int,
    shape: S,
    colorScheme: ColorScheme
  ) -> some View {
    self
      .background {
        shape
          .fill(.regularMaterial)
          .overlay {
            shape.fill(colorScheme == .dark ? Color.black.opacity(0.18) : Color.white.opacity(0.45))
          }
      }
      .overlay(alignment: .topTrailing) {
        if selected && index < 9 {
          Text("⌘\(index + 1)")
            .font(.system(size: 9, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .padding(5)
            .allowsHitTesting(false)
        }
      }
      .overlay {
        shape.strokeBorder(
          selected ? Color.accentColor : Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.13),
          lineWidth: selected ? 2.5 : 1
        )
        .allowsHitTesting(false)
      }
      .shadow(
        color: .black.opacity(
          colorScheme == .dark
            ? (selected ? 0.56 : 0.42)
            : (selected ? 0.26 : 0.14)
        ),
        radius: selected ? 20 : 12, x: 0, y: selected ? 8 : 5
      )
      .contentShape(shape)
  }
}

// MARK: - Clipboard history in Settings

struct ClipboardEntryRow: View {
  @ObservedObject var manager: ClipboardManager
  let entry: ClipboardEntry

  var body: some View {
    let _ = manager.store.thumbnailRevision
    HStack(spacing: SettingsStyle.controlGap) {
      if let thumb = manager.store.cachedThumbnail(for: entry) {
        Image(nsImage: thumb)
          .resizable().scaledToFill()
          .frame(width: 32, height: 32)
          .clipShape(RoundedRectangle(cornerRadius: 5))
      } else if !entry.isVoice, let icon = manager.icon(for: entry) {
        Image(nsImage: icon).resizable().scaledToFit().frame(width: 24, height: 24)
          .accessibilityHidden(true)
      }
      VStack(alignment: .leading, spacing: 4) {
        Text(entry.previewTitle).lineLimit(2)
        HStack(spacing: 5) {
          if entry.pinned {
            Image(systemName: "pin.fill").accessibilityLabel("已置顶")
          }
          let source = entry.isVoice ? entry.formatLabel : entry.platformName + " · " + entry.formatLabel
          Text(source).lineLimit(1).help(source)
          Spacer(minLength: 2)
          Text(entry.updatedAt, format: .relative(presentation: .named)).fixedSize()
        }
        .settingsNote()
      }
    }
    .task(id: entry.thumbnailBlob) {
      manager.store.requestThumbnail(for: entry)
    }
    .padding(.vertical, 5)
  }
}

struct ClipboardEntryDetailView: View {
  @ObservedObject var manager: ClipboardManager
  let entry: ClipboardEntry
  @State private var showFormats = false
  @State private var preview = ClipboardStore.Preview()

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsStyle.sectionGap) {
      header
      formatDetails
      contentPreview
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      HStack(spacing: SettingsStyle.controlGap) {
        Button("复制") { _ = manager.copyEntry(entry, asPlainText: false) }
          .help(entry.hasRichFormat ? "复制并保留原始格式" : "复制到系统剪贴板")
        if entry.hasRichFormat && !entry.plainText.isEmpty {
          Button("纯文本复制") { _ = manager.copyEntry(entry, asPlainText: true) }
        }
        Spacer()
        Button(entry.pinned ? "取消置顶" : "置顶") { manager.store.togglePin(entry.id) }
        Button("删除", role: .destructive) { manager.store.delete(entry.id) }
          .help("删除此条记录")
      }
    }
    .task(id: entry) {
      preview = ClipboardStore.Preview()
      do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
      let loaded = await manager.store.preview(for: entry)
      if !Task.isCancelled { preview = loaded }
    }
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(entry.sourceSummary).font(.headline).lineLimit(2).help(entry.sourceSummary)
      HStack(spacing: SettingsStyle.controlGap) {
        Text(entry.updatedAt.formatted(date: .abbreviated, time: .shortened))
          .fixedSize()
        if let urlString = entry.sourceURL, let url = URL(string: urlString),
          ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        {
          Link(destination: url) {
            Label(url.host ?? "来源网页", systemImage: "arrow.up.right.square").lineLimit(1)
          }
        }
      }
      .settingsNote()
      if let title = entry.windowTitle, !title.isEmpty {
        Text(title).settingsNote().lineLimit(1).help(title)
      }
    }
  }

  private var formatDetails: some View {
    let reps = preview.formats
    return DisclosureGroup(isExpanded: $showFormats) {
      ScrollView {
        VStack(alignment: .leading, spacing: 6) {
          let tags = [entry.formatLabel] + entry.formatTags.filter { $0 != entry.formatLabel }
          Text(tags.joined(separator: "、"))
          ForEach(reps) { rep in
            HStack {
              Text(ClipboardPlatformDetector.humanReadableUTI(rep.uti)).lineLimit(1)
              Spacer()
              Text(rep.uti).lineLimit(1).truncationMode(.middle).help(rep.uti)
              Text(ByteCountFormatter.string(fromByteCount: Int64(rep.byteSize), countStyle: .file))
                .monospacedDigit().fixedSize()
            }
          }
        }.padding(.top, 6)
      }.frame(maxHeight: 100)
    } label: {
      HStack {
        Text("格式详情").fixedSize()
        Spacer()
        Text("\(entry.itemCount) 项 · \(reps.count) 种格式 · \(entry.formattedSize)").fixedSize()
      }
    }
    .settingsNote()
  }

  @ViewBuilder private var contentPreview: some View {
    if entry.contentKind == .image, let image = preview.image {
      ScrollView([.horizontal, .vertical]) {
        Image(nsImage: image)
          .resizable().scaledToFit()
          .frame(maxWidth: 420, maxHeight: 280)
          .clipShape(RoundedRectangle(cornerRadius: 6))
      }
    } else if entry.contentKind == .file {
      let urls = preview.urls
      ScrollView {
        VStack(alignment: .leading, spacing: SettingsStyle.controlGap) {
          ForEach(urls, id: \.self) { url in
            HStack(spacing: SettingsStyle.controlGap) {
              Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable().frame(width: 24, height: 24)
              VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent).lineLimit(2)
                Text(url.path).settingsNote().lineLimit(1).truncationMode(.middle).help(url.path)
              }
              Spacer()
              Button("在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
              }.fixedSize()
            }
          }
        }
      }
    } else if entry.contentKind == .richText, let attr = preview.richText {
      SafeAttributedPreview(attributedString: attr)
    } else {
      ScrollView {
        Text(entry.plainText)
          .lineSpacing(3)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }
}

private struct SafeAttributedPreview: NSViewRepresentable {
  let attributedString: NSAttributedString

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = false
    scroll.drawsBackground = false

    let tv = NSTextView()
    tv.isEditable = false
    tv.isSelectable = true
    tv.drawsBackground = false
    tv.textContainerInset = NSSize(width: 10, height: 10)
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.textContainer?.widthTracksTextView = true
    scroll.documentView = tv
    return scroll
  }

  func updateNSView(_ nsView: NSScrollView, context: Context) {
    guard let tv = nsView.documentView as? NSTextView else { return }
    tv.textStorage?.setAttributedString(attributedString)
  }
}
