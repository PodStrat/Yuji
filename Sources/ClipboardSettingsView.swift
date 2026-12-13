import SwiftUI

struct ClipboardSettingsView: View {
  @ObservedObject var manager: ClipboardManager

  @State private var query = ""
  @State private var filter: ClipboardFilter = .text
  @State private var selectedID: Int64?

  var body: some View {
    let entries = manager.store.search(query: query, filter: filter)
    SettingsPage(.clipboard) {
      SettingsSearchField(prompt: "搜索内容或来源", query: $query)
    } content: {
      Picker("内容类型", selection: $filter) {
        ForEach(ClipboardFilter.allCases) { item in Text(item.rawValue).tag(item) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      if let error = manager.store.storageError {
        Text(error).font(SettingsStyle.note).foregroundStyle(.red)
      }
      if entries.isEmpty {
        if manager.store.entries.isEmpty {
          SettingsEmptyState(title: "还没有剪贴板记录", hint: "在「使用与权限」中可以设置收录范围。")
        } else if query.isEmpty {
          SettingsEmptyState(title: "还没有\(filter.rawValue)记录", hint: "试试其他类型。")
        } else {
          SettingsEmptyState(title: "没有匹配的记录", hint: "试试其他关键词或筛选条件。")
        }
      } else {
        SettingsSplit {
          List(entries, selection: $selectedID) { entry in
            ClipboardEntryRow(manager: manager, entry: entry)
              .tag(entry.id)
              .contentShape(Rectangle())
              .simultaneousGesture(TapGesture(count: 2).onEnded {
                selectedID = entry.id
                _ = manager.copyEntry(entry, asPlainText: false)
              })
          }
        } detail: {
          if let entry = entries.first(where: { $0.id == selectedID }) {
            ClipboardEntryDetailView(manager: manager, entry: entry)
              .id(entry.id)
          } else {
            Text("选择一条记录查看内容").foregroundStyle(.secondary)
          }
        }
      }
    }
    .onChange(of: entries.map(\.id), initial: true) { _, ids in
      if let current = selectedID, ids.contains(current) { return }
      selectedID = ids.first
    }
  }
}

struct ClipboardCaptureSettingsView: View {
  @ObservedObject var manager: ClipboardManager
  @ObservedObject var keys: Hotkeys
  let onViewHistory: () -> Void
  let onEditShortcut: () -> Void

  @State private var storageBytes: Int64 = 0
  @State private var confirmingClear = false
  @State private var pendingHistoryLimit: Int?
  @State private var confirmingHistoryLimit = false
  @State private var confirmingIgnoreReset = false

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsStyle.controlGap) {
      HStack(spacing: SettingsStyle.controlGap) {
        Text("剪贴板").font(.headline).accessibilityAddTraits(.isHeader)
        Spacer()
        let enabled = manager.captureSystemClipboard || manager.captureVoiceOutputs
        Label(manager.isPaused ? "已暂停" : (enabled ? "收录中" : "未开启"),
          systemImage: manager.isPaused ? "pause.circle" : (enabled ? "checkmark.circle" : "minus.circle"))
          .settingsNote()
        if enabled || manager.isPaused {
          Button(manager.isPaused ? "恢复" : "暂停") { manager.isPaused.toggle() }
            .help("恢复后不会补录暂停期间的内容")
            .accessibilityLabel(manager.isPaused ? "恢复剪贴板收录" : "暂停剪贴板收录")
        }
      }
      SettingsGroup {
        captureToggle("自动收录系统剪贴板", isOn: $manager.captureSystemClipboard)
        Divider()
        captureToggle("收录语记成稿", isOn: $manager.captureVoiceOutputs)

        if !manager.ignoredBundleIDs.isEmpty {
          Divider()
          DisclosureGroup("旧版排除应用（\(manager.ignoredBundleIDs.count)）") {
            VStack(alignment: .leading, spacing: SettingsStyle.controlGap) {
              Text("保留排除名单时，无法确认来源的复制不会收录。").settingsNote()
              Text(manager.ignoredBundleIDs.joined(separator: "\n"))
                .font(SettingsStyle.note.monospaced())
                .textSelection(.enabled)
              Button("重置旧版名单…", role: .destructive) { confirmingIgnoreReset = true }
            }.padding(.top, SettingsStyle.controlGap)
          }.settingsRow()
        }
        Divider()
        HStack {
          Text("保留条数")
          Spacer()
          Picker("保留条数", selection: Binding(
            get: { manager.historyLimit }, set: requestHistoryLimit
          )) {
            ForEach(ClipboardStore.historyLimitOptions, id: \.self) { limit in
              Text("\(limit) 条").tag(limit)
            }
          }
          .labelsHidden()
          .fixedSize()
          .help("历史仅保存在本机，置顶记录也计入保留条数")
        }.settingsRow()
        Divider()
        HStack(spacing: SettingsStyle.controlGap) {
          Text("剪贴板历史快捷键")
          Spacer()
          ShortcutValue(shortcut: keys.bindings.clipboard)
          Button("前往快捷键", action: onEditShortcut)
            .accessibilityLabel("更改剪贴板历史快捷键")
        }.settingsRow()
        Divider()
        HStack(spacing: SettingsStyle.controlGap) {
          let sizeText = ByteCountFormatter.string(
            fromByteCount: storageBytes, countStyle: .file)
          Text("共 \(manager.store.entries.count) 条 · \(sizeText)").settingsNote()
          Spacer()
          Button("查看历史", action: onViewHistory)
          Button("清空历史…", role: .destructive) { confirmingClear = true }
            .disabled(manager.store.entries.isEmpty)
        }.settingsRow()
        if let error = manager.store.storageError {
          Text(error).font(SettingsStyle.note).foregroundStyle(.red).settingsRow()
        }
      }
    }
    .task(id: manager.store.entries) {
      let bytes = await manager.store.totalStorageBytes()
      if !Task.isCancelled { storageBytes = bytes }
    }
    .alert("清空剪贴板历史？", isPresented: $confirmingClear) {
      Button("清空", role: .destructive) { manager.store.clearAll() }
      Button("取消", role: .cancel) {}
    } message: {
      Text("将删除此版本的剪贴板历史（包括置顶），不会清除系统当前剪贴板或语记识别历史。")
    }
    .alert("重置旧版排除名单？", isPresented: $confirmingIgnoreReset) {
      Button("重置名单", role: .destructive) { manager.resetLegacyIgnoredApps() }
      Button("取消", role: .cancel) {}
    } message: {
      Text("原先手动排除的应用可能重新被收录。密码管理器和标记为敏感的内容仍受保护，不会补录之前跳过的内容。")
    }
    .alert("减少剪贴板保留条数？", isPresented: $confirmingHistoryLimit, presenting: pendingHistoryLimit) { limit in
      Button("删除较旧记录", role: .destructive) {
        manager.setHistoryLimit(limit)
        pendingHistoryLimit = nil
      }
      Button("取消", role: .cancel) { pendingHistoryLimit = nil }
    } message: { limit in
      Text("只保留最近 \(limit) 条。较旧记录（可能包括置顶）会永久删除。")
    }
  }

  private func captureToggle(_ title: String, isOn: Binding<Bool>) -> some View {
    HStack {
      Text(title).accessibilityHidden(true)
      Spacer()
      Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
    }.settingsRow()
  }

  private func requestHistoryLimit(_ limit: Int) {
    if limit < manager.store.entries.count {
      pendingHistoryLimit = limit
      confirmingHistoryLimit = true
    } else {
      manager.setHistoryLimit(limit)
    }
  }
}
