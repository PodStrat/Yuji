import AppKit
import Carbon.HIToolbox
import SwiftUI

private final class ClipboardFloatingPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

@MainActor final class ClipboardPanelState: ObservableObject {
  @Published var canPaste = false
  @Published var query = ""
  @Published var selectedID: Int64?
  @Published var focusSearchToken = 0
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
    state.query = ""
    state.selectedID = manager.store.entries.first?.id
    state.focusSearchToken += 1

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
    let size = NSSize(width: 380, height: 470)
    let p = ClipboardFloatingPanel(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
      backing: .buffered,
      defer: false)
    p.level = .floating
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = true
    p.hidesOnDeactivate = false
    p.isFloatingPanel = true
    p.isMovableByWindowBackground = false
    p.isReleasedWhenClosed = false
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
    let margin: CGFloat = 16
    let width = min(380, max(1, frame.width - margin * 2))
    let height = min(470, max(1, frame.height - margin * 2))
    panel.setFrame(
      NSRect(x: frame.maxX - width - margin, y: round(frame.midY - height / 2),
             width: width, height: height),
      display: false)
  }

  private func filteredEntries() -> [ClipboardEntry] {
    manager.store.search(query: state.query)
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
    // Let the input method commit or cancel its candidate before acting on a history item.
    if let editor = panel?.firstResponder as? NSTextView, editor.hasMarkedText() {
      return false
    }
    let flags = event.modifierFlags.intersection([.shift, .control, .command, .option])
    let character = event.characters(byApplyingModifiers: [])?.lowercased()
    let keyCode = event.keyCode
    let list = filteredEntries()

    // Esc
    if keyCode == 53 && flags.isEmpty {
      if !state.query.isEmpty {
        state.query = ""
      } else {
        close(restoreFocus: true)
      }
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

    // Cmd shortcuts
    if flags.contains(.command) && !flags.contains(.control) {
      // Cmd+1..9
      if flags == .command, let character, let number = Int(character),
        (1...9).contains(number), number <= list.count {
        paste(list[number - 1], asPlainText: false)
        return true
      }
      // Cmd+C
      if character == "c", !flags.contains(.shift) {
        if let tv = panel?.firstResponder as? NSTextView, tv.selectedRange().length > 0 {
          return false
        }
        if let entry = selectedEntry(in: list) {
          copy(entry, asPlainText: flags.contains(.option))
        }
        return true
      }

    }

    return false
  }
}

// MARK: - Quick Panel View

private struct ClipboardPanelView: View {
  @ObservedObject var manager: ClipboardManager
  @ObservedObject var state: ClipboardPanelState
  let onPaste: (ClipboardEntry, Bool) -> Void
  let onClose: () -> Void

  @FocusState private var searchFocused: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var entries: [ClipboardEntry] {
    manager.store.search(query: state.query)
  }

  private var selectedID: Int64? {
    if let id = state.selectedID, entries.contains(where: { $0.id == id }) { return id }
    return entries.first?.id
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Image(systemName: "magnifyingglass")
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        TextField("搜索剪贴板", text: $state.query)
          .textFieldStyle(.plain)
          .font(.system(size: 14))
          .focused($searchFocused)
        if !state.query.isEmpty {
          Button { state.query = "" } label: {
            Image(systemName: "xmark.circle.fill")
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .accessibilityLabel("清除搜索")
        }
        Button(action: onClose) {
          Image(systemName: "xmark")
            .frame(width: 26, height: 24)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel("关闭")
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)

      Divider()
      if entries.isEmpty {
        Text(emptyMessage)
          .font(.callout)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .padding(18)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(spacing: 3) {
              ForEach(entries) { entry in
                Button { onPaste(entry, false) } label: {
                  row(entry, selected: selectedID == entry.id)
                }
                .buttonStyle(.plain)
                .id(entry.id)
                .accessibilityAddTraits(selectedID == entry.id ? .isSelected : [])
              }
            }
            .padding(8)
          }
          .onChange(of: selectedID) { _, id in
            guard let id else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
              proxy.scrollTo(id)
            }
          }
        }
        Divider()
        HStack(spacing: 12) {
          Text("↑↓ 选择")
          Text(state.canPaste ? "↵ 粘贴" : "↵ 复制")
          Spacer()
          Text(state.query.isEmpty ? "Esc 关闭" : "Esc 清除搜索")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    .overlay {
      RoundedRectangle(cornerRadius: 14).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        .allowsHitTesting(false)
    }
    .clipShape(RoundedRectangle(cornerRadius: 14))
    .onChange(of: state.focusSearchToken) { _, _ in focusSearch() }
    .onChange(of: entries.map(\.id)) { _, ids in
      if let current = state.selectedID, ids.contains(current) { return }
      state.selectedID = ids.first
    }
    .onAppear { focusSearch() }
  }

  private var emptyMessage: String {
    if !state.query.isEmpty { return "没有匹配的内容" }
    if manager.isPaused { return "收录已暂停，可前往设置恢复。" }
    if !manager.captureSystemClipboard { return "还没有记录。可在设置中开启系统剪贴板收录。" }
    return "暂无剪贴板记录"
  }

  private func focusSearch() {
    DispatchQueue.main.async { searchFocused = true }
  }

  private func row(_ entry: ClipboardEntry, selected: Bool) -> some View {
    let _ = manager.store.thumbnailRevision
    return HStack(spacing: 10) {
      ZStack {
        RoundedRectangle(cornerRadius: 7).fill(.primary.opacity(0.06))
        if entry.contentKind == .image, let image = manager.store.cachedThumbnail(for: entry) {
          Image(nsImage: image).resizable().scaledToFit()
        } else {
          Image(systemName: rowIcon(entry))
            .font(.system(size: 15))
            .foregroundStyle(selected ? Color.accentColor : .secondary)
        }
      }
      .frame(width: 40, height: 40)
      .clipShape(RoundedRectangle(cornerRadius: 7))
      .accessibilityHidden(true)
      .task(id: entry.thumbnailBlob) {
        if entry.contentKind == .image {
          manager.store.requestThumbnail(for: entry)
        }
      }

      VStack(alignment: .leading, spacing: 4) {
        Text(verbatim: rowText(entry))
          .font(.system(size: 13))
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 5) {
          Text(rowSource(entry)).truncationMode(.tail)
          Spacer(minLength: 0)
          Text(entry.updatedAt, format: .dateTime.month().day().hour().minute())
            .monospacedDigit().fixedSize()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      Image(systemName: state.canPaste ? "return" : "doc.on.doc")
        .font(.caption)
        .foregroundStyle(Color.accentColor)
        .frame(width: 14)
        .opacity(selected ? 1 : 0)
        .accessibilityHidden(true)
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 8)
    .background(
      selected ? Color.accentColor.opacity(0.17) : .clear,
      in: RoundedRectangle(cornerRadius: 8))
    .overlay(alignment: .bottom) {
      if !selected {
        Divider().padding(.leading, 59).padding(.trailing, 9)
      }
    }
    .contentShape(Rectangle())
  }

  private func rowSource(_ entry: ClipboardEntry) -> String {
    let source = entry.sourceSummary
    guard source.isEmpty || source == "未知应用" else { return source }
    return entry.contentKind == .image ? entry.formattedSize : entry.formatLabel
  }

  private func rowText(_ entry: ClipboardEntry) -> String {
    if entry.contentKind == .image || entry.contentKind == .file { return entry.previewTitle }
    let text = String(entry.plainText.prefix(480)).trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? entry.previewTitle : text
  }

  private func rowIcon(_ entry: ClipboardEntry) -> String {
    switch entry.contentKind {
    case .image: "photo"
    case .file: "doc"
    case .link: "link"
    default: entry.isVoice ? "waveform" : "text.alignleft"
    }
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
