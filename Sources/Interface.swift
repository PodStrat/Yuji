import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

enum SettingsPane: String, CaseIterable, Identifiable {
  case permissions = "使用与权限"
  case models = "模型管理"
  case shortcuts = "快捷键"
  case dictionary = "个人词典"
  case clipboard = "剪贴板历史"
  case history = "识别历史"

  static let input: [Self] = [.permissions, .shortcuts]
  static let voice: [Self] = [.models, .dictionary]
  static let historyPanes: [Self] = [.clipboard, .history]

  var id: Self { self }
  var symbol: String {
    switch self {
    case .permissions: "hand.raised"
    case .models: "arrow.down.circle"
    case .shortcuts: "keyboard"
    case .dictionary: "text.book.closed"
    case .clipboard: "doc.on.clipboard"
    case .history: "clock.arrow.circlepath"
    }
  }
}

@MainActor private final class SettingsSelection: ObservableObject {
  @Published var pane: SettingsPane = .permissions
}

@MainActor final class Windows: NSObject, NSWindowDelegate {
  unowned let owner: VoiceApp
  private let settingsSelection = SettingsSelection()
  private var paneAfterSheet: SettingsPane?
  private var settingsWindow: NSWindow?
  private var onboardingWindow: NSWindow?

  init(owner: VoiceApp) { self.owner = owner }

  func settings(_ pane: SettingsPane? = nil) {
    owner.finishEdits()
    if let pane {
      if settingsWindow?.attachedSheet != nil {
        paneAfterSheet = pane
      } else {
        settingsSelection.pane = pane
      }
    }
    if let settingsWindow {
      show(settingsWindow)
      return
    }
    let size = NSSize(width: 860, height: 550)
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    window.title = owner.settingsPreview ? "语记设置预览" : "设置"
    window.isReleasedWhenClosed = false
    let content = NSHostingView(
      rootView: SettingsView(owner: owner, selection: settingsSelection))
    content.sizingOptions = []
    window.contentView = content
    window.center()
    window.delegate = self
    settingsWindow = window
    show(window)
  }

  func onboarding() {
    if let onboardingWindow {
      show(onboardingWindow)
      return
    }
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: OnboardingView.windowSize),
      styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
    window.title = "欢迎使用语记"
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.isMovableByWindowBackground = true
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(
      rootView: OnboardingView(owner: owner, settings: owner.modelSettings, keys: owner.keys) { [weak window] in
        DispatchQueue.main.async { window?.close() }
      })
    window.setContentSize(OnboardingView.windowSize)
    window.center()
    window.delegate = self
    onboardingWindow = window
    show(window)
  }

  func windowDidResignKey(_ notification: Notification) {
    if notification.object as? NSWindow === settingsWindow { owner.keys.endEditing() }
  }

  func windowDidEndSheet(_ notification: Notification) {
    guard notification.object as? NSWindow === settingsWindow, let paneAfterSheet else { return }
    self.paneAfterSheet = nil
    settingsSelection.pane = paneAfterSheet
  }

  func windowWillClose(_ notification: Notification) {
    if notification.object as? NSWindow === onboardingWindow { onboardingWindow = nil }
    if notification.object as? NSWindow === settingsWindow {
      paneAfterSheet = nil
      owner.keys.endEditing()
      if !owner.isUpdateSessionActive {
        NSApp.setActivationPolicy(.accessory)
      }
    }
  }

  var isSettingsVisible: Bool { settingsWindow?.isVisible == true }

  private func show(_ window: NSWindow) {
    // Keep Settings in the Dock and app switcher even while minimized or in the background.
    if window === settingsWindow, NSApp.activationPolicy() != .regular {
      NSApp.setActivationPolicy(.regular)
    }
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func ensureSettingsWindowForBenchmark() -> NSWindow {
    if let settingsWindow { return settingsWindow }
    let size = NSSize(width: 860, height: 550)
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    window.title = "设置"
    window.isReleasedWhenClosed = false
    let content = NSHostingView(
      rootView: SettingsView(owner: owner, selection: settingsSelection))
    content.sizingOptions = []
    window.contentView = content
    window.center()
    window.delegate = self
    settingsWindow = window
    return window
  }

  func setSettingsPaneForBenchmark(_ pane: SettingsPane) {
    settingsSelection.pane = pane
  }
}

private struct SettingsView: View {
  let owner: VoiceApp
  @ObservedObject var selection: SettingsSelection
  @State private var visitedPanes: Set<SettingsPane> = []

  var body: some View {
    HStack(spacing: 0) {
      List(selection: Binding<SettingsPane?>(
        get: { selection.pane },
        set: { if let pane = $0 { selection.pane = pane } }
      )) {
        Section("输入") { paneRows(SettingsPane.input) }
        Section("语音工具") { paneRows(SettingsPane.voice) }
        Section("历史记录") { paneRows(SettingsPane.historyPanes) }
      }
      .listStyle(.sidebar)
      .frame(width: 172)
      Divider()
      detail
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    .onAppear {
      visitedPanes.insert(selection.pane)
      if selection.pane == .models { owner.modelSettings.ensureLoaded() }
    }
    .onChange(of: selection.pane) { _, pane in
      visitedPanes.insert(pane)
      if pane == .models { owner.modelSettings.ensureLoaded() }
      owner.keys.endEditing()
    }
  }

  private func paneRows(_ panes: [SettingsPane]) -> some View {
    ForEach(panes) { pane in
      Label(pane.rawValue, systemImage: pane.symbol)
        .font(.body)
        .tag(pane)
    }
  }

  @ViewBuilder private var detail: some View {
    ZStack(alignment: .topLeading) {
      ForEach(SettingsPane.allCases) { pane in
        if pane == selection.pane || visitedPanes.contains(pane) {
          paneView(pane)
            .opacity(selection.pane == pane ? 1 : 0)
            .allowsHitTesting(selection.pane == pane)
            .accessibilityHidden(selection.pane != pane)
        }
      }
    }
  }

  @ViewBuilder private func paneView(_ pane: SettingsPane) -> some View {
    switch pane {
    case .permissions:
      HelpView(
        owner: owner,
        keys: owner.keys,
        onEditShortcuts: { selection.pane = .shortcuts },
        onViewClipboardHistory: { selection.pane = .clipboard }
      )
    case .models:
      ModelSettingsView(settings: owner.modelSettings, owner: owner)
    case .shortcuts:
      ShortcutSettings(keys: owner.keys, owner: owner)
    case .dictionary:
      DictionaryView(store: owner.lexicon, languageMemory: owner.languageMemory)
    case .clipboard:
      ClipboardSettingsView(manager: owner.clipboard)
    case .history:
      HistoryView(store: owner.lexicon)
    }
  }
}

enum LoginItemAction: Equatable {
  case register, unregister, requestApproval, none

  static func resolve(enabled: Bool, status: SMAppService.Status) -> Self {
    if status == .requiresApproval { return enabled ? .requestApproval : .unregister }
    if enabled { return status == .enabled ? .none : .register }
    return status == .enabled ? .unregister : .none
  }
}

private struct LoginItemSettings: View {
  @State private var status = SMAppService.mainApp.status
  @State private var failure: String?

  var body: some View {
    SettingsGroup {
      HStack {
        Text("登录时自动启动语记")
        Spacer()
        Toggle("登录时自动启动语记", isOn: Binding(
          get: { status == .enabled }, set: setEnabled
        ))
        .labelsHidden().toggleStyle(.switch).controlSize(.small)
      }.settingsRow()
      if status == .requiresApproval {
        HStack {
          Text("待批准：请在系统设置的「登录项」中允许语记启动。")
            .settingsNote()
          Spacer()
          Button("打开登录项") { SMAppService.openSystemSettingsLoginItems() }
          Button("取消注册") { setEnabled(false) }
        }.settingsRow()
      }
      if let failure {
        Text(failure).settingsNote().settingsRow()
      }
    }
    .onAppear { refresh() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      refresh()
    }
  }

  private func refresh() {
    status = SMAppService.mainApp.status
    failure = nil
  }

  private func setEnabled(_ enabled: Bool) {
    refresh()
    do {
      switch LoginItemAction.resolve(enabled: enabled, status: status) {
      case .requestApproval: SMAppService.openSystemSettingsLoginItems()
      case .register: try SMAppService.mainApp.register()
      case .unregister: try SMAppService.mainApp.unregister()
      case .none: break
      }
    } catch {
      failure = "无法更改登录项。\(error.localizedDescription)"
    }
    status = SMAppService.mainApp.status
  }
}

struct HelpView: View {
  @ObservedObject var owner: VoiceApp
  @ObservedObject var keys: Hotkeys
  let onEditShortcuts: () -> Void
  let onViewClipboardHistory: () -> Void

  var body: some View {
    SettingsPage(.permissions) {
      SettingsForm {
        SettingsGroup("系统权限") {
          permissionRow("麦克风", reason: "录制语音", allowed: owner.microphoneAllowed, allow: owner.allowMic)
          Divider()
          permissionRow("辅助功能", reason: "使用全局快捷键和粘贴成稿", allowed: owner.accessibilityAllowed, allow: owner.allowAX)
          if owner.microphoneAllowed && owner.accessibilityAllowed && !owner.permissionsReady {
            Divider()
            HStack {
              Text("快捷键尚未就绪").foregroundStyle(.secondary)
              Spacer()
              Button("重新检查") { owner.checkPermissions() }
            }.settingsRow()
          }
        }
        LoginItemSettings()
        ClipboardCaptureSettingsView(
          manager: owner.clipboard,
          keys: keys,
          onViewHistory: onViewClipboardHistory,
          onEditShortcut: onEditShortcuts
        )
      }
    }
  }

  private func permissionRow(_ title: String, reason: String, allowed: Bool, allow: @escaping () -> Void) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
        Text(reason).settingsNote()
      }
      Spacer()
      if allowed {
        Label("已开启", systemImage: "checkmark").foregroundStyle(.secondary)
      } else {
        Button("开启…", action: allow).accessibilityLabel("开启" + title + "权限")
      }
    }.settingsRow()
  }
}

struct HistoryView: View {
  @ObservedObject var store: Lexicon
  @State private var rows: [RecognitionEntry] = []
  @State private var pages = [Int64.max]
  @State private var selected: Int64?
  @State private var editing: RecognitionEntry?
  @State private var deleting: RecognitionEntry?

  var body: some View {
    SettingsPage(.history) {
      if let error = store.storageError { Text(error).foregroundStyle(.red) }
      if rows.isEmpty {
        SettingsEmptyState(title: "还没有识别记录", hint: "听写、改写和文件任务会显示在这里。")
      } else {
        SettingsSplit {
          VStack(spacing: 0) {
            List(rows.prefix(50), selection: $selected) { entry in
              VStack(alignment: .leading, spacing: 4) {
                if entry.mode == "file" {
                  Label(entry.latest, systemImage: "doc.badge.gearshape").lineLimit(2)
                } else {
                  Text(entry.latest).lineLimit(2)
                }
                Text(entry.date.formatted(date: .abbreviated, time: .shortened)).settingsNote()
              }
              .padding(.vertical, 5)
              .tag(entry.id)
            }
            if pages.count > 1 || rows.count > 50 {
              HStack(spacing: SettingsStyle.controlGap) {
                Button("较新记录") {
                  pages.removeLast()
                  reload()
                }.disabled(pages.count < 2)
                Button("更早记录") {
                  if let last = rows.prefix(50).last {
                    pages.append(last.id)
                    reload()
                  }
                }.disabled(rows.count <= 50)
              }.padding(SettingsStyle.controlGap)
            }
          }
        } detail: {
          if let entry = rows.first(where: { $0.id == selected }) {
            if entry.mode == "file" {
              fileDetail(entry).id(entry.id)
            } else {
              historyDetail(entry)
            }
          } else {
            Text("选择一条记录查看内容").foregroundStyle(.secondary)
          }
        }
      }
    }
    .onAppear { reload() }.onChange(of: store.historyRevision) { reload() }
    .sheet(item: $editing) { entry in CorrectionView(store: store, entry: entry) }
    .alert(
      "删除这条识别记录？",
      isPresented: Binding(
        get: { deleting != nil },
        set: { if !$0 { deleting = nil } }), presenting: deleting
    ) { entry in
      Button("删除", role: .destructive) { store.deleteRecord(entry.id) }
      Button("取消", role: .cancel) {}
    }
  }

  private func fileDetail(_ entry: RecognitionEntry) -> some View {
    VStack(alignment: .leading, spacing: SettingsStyle.sectionGap) {
      Label(entry.skill ?? "文件任务", systemImage: "doc.badge.gearshape").font(.headline).lineLimit(1)
      ScrollView {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionGap) {
          if !entry.raw.isEmpty { passage("语音指令", entry.raw) }
          if let task = entry.fileTask {
            if !task.instruction.isEmpty && task.instruction != entry.raw {
              passage("执行要求", task.instruction)
            }
            let lines = task.summary.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
            passage("处理结果", lines.prefix(2).joined(separator: "\n"))
            if let audit = task.audit { passage("结果审计", audit) }
            if lines.count == 3 {
              DisclosureGroup("文件明细") {
                Text(verbatim: String(lines[2])).textSelection(.enabled)
                  .frame(maxWidth: .infinity, alignment: .leading)
              }
            }
            if let script = task.script, !script.isEmpty {
              DisclosureGroup(task.isPython ? "Python 脚本" : "图片处理指令") {
                Text(verbatim: script)
                  .font(.system(.callout, design: .monospaced))
                  .textSelection(.enabled)
                  .fixedSize(horizontal: false, vertical: true)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .padding(SettingsStyle.controlGap)
                  .settingsSurface()
              }
            }
          } else {
            Text("无法读取这条文件任务记录。").foregroundStyle(.secondary)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack(spacing: SettingsStyle.controlGap) {
        if let script = entry.fileTask?.script, !script.isEmpty {
          Button("复制脚本") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(script, forType: .string)
          }
        }
        Spacer()
        Button("删除…", role: .destructive) { deleting = entry }
      }
    }
  }

  private func historyDetail(_ entry: RecognitionEntry) -> some View {
    VStack(alignment: .leading, spacing: SettingsStyle.sectionGap) {
      Text(entry.skill ?? (VoiceMode(rawValue: entry.mode) ?? .dictate).title).font(.headline)
      ScrollView {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionGap) {
          passage(entry.skill != nil ? "输入" : entry.mode == "rewrite" ? "语音指令" : "识别原文", entry.raw)
          if let draft = entry.draft { passage("成稿", draft) }
          if let corrected = entry.corrected { passage("修改后", corrected) }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack(spacing: SettingsStyle.controlGap) {
        Button("复制") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(entry.latest, forType: .string)
        }
        Button("纠正文字…") { editing = entry }
        Spacer()
        Button("删除…", role: .destructive) { deleting = entry }
      }
    }
  }

  private func reload() {
    rows = store.history(before: pages.last!)
    if rows.isEmpty && pages.count > 1 {
      pages.removeLast()
      reload()
      return
    }
    if !rows.prefix(50).contains(where: { $0.id == selected }) { selected = rows.first?.id }
  }

  private func passage(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title).settingsNote()
      Text(value).lineSpacing(3).textSelection(.enabled)
    }
  }
}

private struct CorrectionView: View {
  @ObservedObject var store: Lexicon
  let entry: RecognitionEntry
  @Environment(\.dismiss) private var dismiss
  @State private var text: String
  @State private var remember = false
  init(store: Lexicon, entry: RecognitionEntry) {
    self.store = store
    self.entry = entry
    _text = State(initialValue: entry.latest)
  }
  private var name: String? {
    guard entry.mode == "dictate", text != entry.latest else { return nil }
    let (old, new) = Lexicon.difference(entry.latest, text)
    let word = new.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !old.isEmpty, (1...32).contains(word.count),
      word.contains(where: { $0.isLetter }),
      word.allSatisfy({ $0.isLetter || $0.isNumber || "-_+#.".contains($0) })
    else { return nil }
    return word
  }
  var body: some View {
    SettingsSheet("纠正文字") {
      TextEditor(text: $text).settingsEditor().accessibilityLabel("纠正文字")
      if let name { Toggle("将「" + name + "」记入个人词典", isOn: $remember) }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("保存") {
          store.correct(
            id: entry.id, original: entry.latest, corrected: text, app: entry.app,
            learn: entry.mode == "dictate", preferredName: remember ? name : nil)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(
          text == entry.latest || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
  }
}

struct DictionaryView: View {
  @ObservedObject var store: Lexicon
  @ObservedObject var languageMemory: LanguageMemoryManager
  @State private var filter = ""
  @State private var word = ""
  @State private var edit = ""
  @State private var selected: Int64?
  private var visible: [Term] {
    store.terms.filter {
      filter.isEmpty || $0.word.localizedCaseInsensitiveContains(filter)
        || $0.heard.localizedCaseInsensitiveContains(filter)
    }
  }
  var body: some View {
    SettingsPage(.dictionary) {
      SettingsSearchField(prompt: "搜索词典", query: $filter)
    } content: {
      LanguageMemorySection(manager: languageMemory)
      HStack(spacing: SettingsStyle.controlGap) {
        TextField("添加人名、产品名或缩写", text: $word).onSubmit(add)
        Button("添加", action: add).disabled(word.trimmingCharacters(in: .whitespaces).isEmpty)
      }
      if visible.isEmpty {
        SettingsEmptyState(title: filter.isEmpty ? "词典里还没有词" : "没有匹配的词",
          hint: filter.isEmpty ? "可以在上方添加词语，也可以导入 CSV 文件。" : nil)
      } else {
        List(visible, selection: $selected) { term in
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Text(term.word)
              if !term.heard.isEmpty { Text("曾识别为 " + term.heard).settingsNote() }
            }
            Spacer()
            Text(term.manual ? "手动添加" : "从修改中学到").settingsNote()
          }
          .frame(minHeight: 30)
          .tag(term.id)
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .settingsSurface()
      }
      if let selected, visible.contains(where: { $0.id == selected }) {
        HStack(spacing: SettingsStyle.controlGap) {
          TextField("正确写法", text: $edit)
          Button("保存") { store.rename(selected, edit) }
          Button("删除", role: .destructive) {
            store.delete(selected)
            self.selected = nil
          }
        }
      }
      if let msg = store.storageError { Text(msg).foregroundStyle(.red) }
      HStack(spacing: SettingsStyle.controlGap) {
        Button("导入 CSV…", action: loadFile)
        Menu("学习记录") {
          Button("清除写作风格偏好") { store.forgetStyle() }
          Button("清除本地语言记忆") { languageMemory.clearMemory() }
        }.fixedSize()
        Spacer()
        Text("\(store.terms.count) 个词").settingsNote()
      }
    }
    .onChange(of: selected) { _, id in
      edit = store.terms.first(where: { $0.id == id })?.word ?? ""
    }
  }

  private func add() {
    store.add([word])
    word = ""
  }
  private func loadFile() {
    let p = NSOpenPanel()
    p.allowedContentTypes = [.commaSeparatedText, .plainText]
    p.allowsMultipleSelection = false
    if p.runModal() == .OK, let url = p.url, let s = try? String(contentsOf: url, encoding: .utf8) {
      store.add(Self.csv(s))
    }
  }
  static func csv(_ input: String) -> [String] {
    var words: [String] = []
    var field = ""
    var first = true
    var quoted = false
    let text = Array(
      input.replacingOccurrences(of: "\u{feff}", with: "").replacingOccurrences(
        of: "\r\n", with: "\n"))
    var i = 0
    while i < text.count {
      let c = text[i]
      if c == "\"" {
        if quoted && i + 1 < text.count && text[i + 1] == "\"" {
          field.append("\"")
          i += 1
        } else {
          quoted.toggle()
        }
      } else if !quoted && (c == "," || c == "\n" || c == "\r") {
        if first { words.append(field) }
        field = ""
        first = c != ","
      } else {
        field.append(c)
      }
      i += 1
    }
    if first { words.append(field) }
    if let first = words.first, ["word", "term", "词条", "词语"].contains(first.lowercased()) {
      words.removeFirst()
    }
    return words
  }
}

private struct LanguageMemorySection: View {
  @ObservedObject var manager: LanguageMemoryManager

  var body: some View {
    SettingsGroup {
      HStack(spacing: SettingsStyle.controlGap) {
        VStack(alignment: .leading, spacing: 2) {
          Text("本地语言记忆").font(SettingsStyle.label)
          Text("闲时归纳剪贴板习惯，辅助语音识别、整理与改写，仅保存在本机。").settingsNote()
        }
        Spacer()
        Toggle("闲时自动更新本地语言记忆", isOn: $manager.isEnabled)
          .labelsHidden()
          .toggleStyle(.switch)
          .controlSize(.small)
      }
      .settingsRow()

      Divider()

      VStack(alignment: .leading, spacing: 6) {
        if manager.isSummarizing {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("正在整理剪贴板语言偏好…").settingsNote()
          }
        } else if let profile = manager.profile, !profile.isEmpty {
          Text(profile.promptMemory)
            .font(SettingsStyle.note)
            .foregroundStyle(manager.isEnabled ? .primary : .secondary)
            .lineLimit(3)
            .textSelection(.enabled)
        } else {
          Text("尚未形成语言记忆，将在闲时自动分析剪贴板与语音成稿。").settingsNote()
        }

        HStack(spacing: SettingsStyle.controlGap) {
          if let error = manager.lastError {
            Text(error).font(SettingsStyle.note).foregroundStyle(.red).lineLimit(2)
          } else if let note = manager.statusNote {
            Text(note).settingsNote().lineLimit(1)
          } else if let profile = manager.profile, !profile.isEmpty {
            Text("已归纳 \(profile.analyzedCount) 条 · \(profile.updatedAt.formatted(date: .abbreviated, time: .shortened))")
              .settingsNote()
          }
          Spacer()
          Button("立即整理") { manager.refreshNow() }
            .controlSize(.small)
            .disabled(!manager.isEnabled || manager.isSummarizing)
          Button("清空", role: .destructive) { manager.clearMemory() }
            .controlSize(.small)
            .disabled(manager.profile == nil && manager.lastError == nil)
        }
      }
      .padding(.vertical, SettingsStyle.controlGap)
    }
  }
}
