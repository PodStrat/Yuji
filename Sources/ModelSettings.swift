import AppKit
import SwiftUI

@MainActor final class ModelSettings: ObservableObject {
  @Published private(set) var entries: [LibraryModel] = []
  @Published var choices: [ModelRole: String] = [:] {
    didSet { if choices != oldValue { operationMessage = "" } }
  }
  @Published private var operationMessage = ""
  @Published private var catalogError: String?
  var message: String {
    [operationMessage.isEmpty ? nil : operationMessage, catalogError].compactMap { $0 }
      .joined(separator: "\n")
  }
  @Published private(set) var progress: Double?
  enum Operation { case preparing, removing }
  @Published private(set) var operation: Operation?
  private var progressID: UUID?
  var running: Bool { operation != nil }

  private(set) var activeIDs: [ModelRole: String] = [:]
  @Published private(set) var localModels: [LocalModel] = []
  @Published private(set) var storageSummary = ModelStorageSummary(
    installedBytes: 0, reclaimableCacheBytes: 0, hasStaleCacheEntries: false,
    hasDownloadedModels: false)
  private var allEntries: [LibraryModel] = []
  private var defaultModels: [LibraryModel] = []
  private let installer = ModelInstaller()
  private var job: Task<Void, Never>?

  func reload() {
    guard !running else { return }
    do {
      defaultModels = try ModelLibrary.defaults()
      let catalog = ModelLibrary.settingsCatalog(builtIn: defaultModels)
      allEntries = catalog.entries
      refreshInstallations()
      for role in ModelRole.allCases {
        let group = entries.filter { $0.role == role }
        let ids = [
          choices[role],
          ModelLibrary.selectedID(role),
          activeIDs[role],
          ModelLibrary.recommendedDefault(for: role, in: entries)?.id,
        ]
        choices[role] =
          ids.compactMap { $0 }.first { id in group.contains { $0.id == id } } ?? group.first?.id
      }
      catalogError = catalog.warning
    } catch {
      defaultModels = []
      allEntries = []
      refreshInstallations()
      catalogError = "无法读取模型清单。\n" + error.localizedDescription
    }
  }

  private func refreshInstallations() {
    var selected: [ModelRole: String] = [:]
    for role in ModelRole.allCases { selected[role] = ModelLibrary.selectedID(role) }
    localModels = ModelLibrary.localModels(
      entries: allEntries, defaults: defaultModels, selected: selected)
    storageSummary = ModelLibrary.storageSummary(
      entries: allEntries, defaults: defaultModels, selected: selected)
    entries = ModelLibrary.visibleEntries(allEntries, installedIDs: Set(localModels.map(\.id)),
      selectedIDs: Set(selected.values))
    activeIDs = [:]
    for local in localModels {
      if let role = local.activeRole { activeIDs[role] = local.id }
    }
  }

  var writerPresets: [LibraryModel] {
    let available = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
    return defaultModels.filter { $0.role == .writer }.compactMap { available[$0.id].map(enriched) }
  }

  func isInstalled(_ model: LibraryModel) -> Bool {
    localModels.contains { $0.id == model.id }
  }

  func installedSizeText(for model: LibraryModel) -> String? {
    localModels.first(where: { $0.id == model.id })?.sizeText
  }

  func enriched(_ model: LibraryModel) -> LibraryModel {
    guard let preset = defaultModels.first(where: { $0.id == model.id }) else { return model }
    var merged = model
    if merged.category == nil { merged.category = preset.category }
    // Refresh the old built-in wording for display while preserving custom catalog descriptions.
    if let summary = preset.summary,
      merged.summary == nil || merged.summary == summary.replacingOccurrences(of: "任务", with: "技能") {
      merged.summary = summary
    }
    if merged.downloadBytes == nil { merged.downloadBytes = preset.downloadBytes }
    if merged.recommendedMemoryGB == nil { merged.recommendedMemoryGB = preset.recommendedMemoryGB }
    if merged.tags == nil { merged.tags = preset.tags }
    return merged
  }

  func add(_ model: LibraryModel) {
    do {
      try model.validate()
      try ModelLibrary.add(model)
      operationMessage = ""
      reload()
      choices[model.role] = model.id
    } catch { operationMessage = error.localizedDescription }
  }

  func addHuggingFace(
    role: ModelRole, name: String, repository: String, revision: String
  ) async throws {
    let cleanRepo = repository.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanRev = revision.trimmingCharacters(in: .whitespacesAndNewlines)
    let fallbackName = cleanRepo.split(separator: "/").last.map(String.init) ?? cleanRepo
    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalName = cleanName.isEmpty ? fallbackName : cleanName

    let pinnedRevision: String
    let estimatedBytes: Int64?
    if cleanRev.isEmpty {
      let resolved = try await installer.resolveHuggingFaceModel(repository: cleanRepo)
      pinnedRevision = resolved.revision
      estimatedBytes = resolved.downloadBytes > 0 ? resolved.downloadBytes : nil
    } else {
      pinnedRevision = cleanRev
      estimatedBytes = nil
    }
    let model = LibraryModel(
      name: finalName, role: role, repository: cleanRepo, revision: pinnedRevision,
      downloadBytes: estimatedBytes)
    try model.validate()
    try ModelLibrary.add(model)
    operationMessage = ""
    reload()
    choices[model.role] = model.id
  }

  func apply(_ owner: VoiceApp) {
    guard !running, !owner.busy, !owner.updates.relaunching else {
      operationMessage = "请先结束当前操作。"
      return
    }
    let pair = ModelRole.allCases.compactMap { role in
      entries.first { $0.role == role && $0.id == choices[role] }
    }
    guard pair.count == ModelRole.allCases.count else {
      operationMessage = "请分别选择语音和文字模型。"
      return
    }
    let recovery = NetworkRecovery()
    operation = .preparing
    operationMessage = "正在准备模型…"
    progress = nil
    job = Task {
      defer {
        recovery.close()
        refreshInstallations()
        operation = nil
        progress = nil
        job = nil
        owner.updates.resumeIfIdle()
      }
      do {
        await owner.prepareForModelRemoval()
        for model in pair {
          try Task.checkCancellation()
          operationMessage = "正在准备 \(model.name)…"
          progress = nil
          while true {
            do {
              let id = UUID()
              progressID = id
              defer { progressID = nil }
              try await installer.install(model) { text, fraction in
                guard self.progressID == id else { return }
                self.operationMessage = text
                self.progress = fraction
              }
              break
            } catch {
              try Task.checkCancellation()
              if let rateLimit = error as? DownloadRateLimit {
                recovery.noteRateLimit(rateLimit)
                operationMessage = "服务器暂时限流，稍后继续下载 \(model.name)…"
              } else if NetworkInterruption.matches(error) {
                recovery.noteFailure()
                operationMessage = "网络中断，等待连接恢复后继续下载 \(model.name)…"
              } else {
                throw error
              }
              progress = nil
              try await recovery.waitForConnection()
              operationMessage = "正在继续下载 \(model.name)…"
            }
          }
        }
        try Task.checkCancellation()
        try ModelLibrary.select(pair)
        operationMessage = "模型已启用，可以离线使用。"
        owner.modelsDidChange()
      } catch {
        operationMessage =
          Task.isCancelled
          ? "已取消。已完成的文件会复用，未完成的下载可从中断处继续，也可在模型库中清理缓存。"
          : error.localizedDescription
      }
    }
  }

  func remove(_ local: LocalModel, deleteFromCatalog: Bool = false, owner: VoiceApp) {
    guard !running, !owner.busy, !owner.updates.relaunching else {
      operationMessage = "请先结束当前操作。"
      return
    }
    operation = .removing
    operationMessage = "正在删除 \(local.name)…"
    job = Task {
      await owner.prepareForModelRemoval(role: local.roleHint)
      let result: String
      do {
        let freed = try ModelLibrary.removeLocal(local, deleteFromCatalog: deleteFromCatalog)
        if let role = local.roleHint, choices[role] == local.id { choices[role] = nil }
        let freedText = freed > 0
          ? "，已释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))"
          : ""
        result = deleteFromCatalog
          ? "已删除「\(local.name)」并从清单移除\(freedText)。"
          : "已彻底删除「\(local.name)」\(freedText)。可随时重新下载。"
      } catch {
        result = error.localizedDescription
      }
      operation = nil
      progress = nil
      job = nil
      reload()
      operationMessage = result
      owner.modelsDidChange()
      owner.updates.resumeIfIdle()
    }
  }

  func cleanupUnusedCache(owner: VoiceApp) {
    guard !running, !owner.busy, !owner.updates.relaunching else {
      operationMessage = "请先结束当前操作。"
      return
    }
    operation = .removing
    operationMessage = "正在清理未使用的下载缓存…"
    let currentEntries = entries
    let currentDefaults = defaultModels
    var selected: [ModelRole: String] = [:]
    for role in ModelRole.allCases { selected[role] = ModelLibrary.selectedID(role) }
    job = Task {
      let result: String
      do {
        let freed = try ModelLibrary.cleanupUnusedCache(
          entries: currentEntries, defaults: currentDefaults, selected: selected)
        if freed > 0 {
          result = "已清理未使用的下载缓存与残留，释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))。"
        } else {
          result = "已清理下载缓存目录。"
        }
      } catch {
        result = "清理缓存失败：\(error.localizedDescription)"
      }
      operation = nil
      progress = nil
      job = nil
      reload()
      operationMessage = result
      owner.updates.resumeIfIdle()
    }
  }

  func clearDownloadedModels(owner: VoiceApp) {
    guard !running, !owner.busy, !owner.updates.relaunching else {
      operationMessage = "请先结束当前操作。"
      return
    }
    operation = .removing
    operationMessage = "正在清除所有已下载模型…"
    job = Task {
      await owner.prepareForModelRemoval()
      let result: String
      do {
        let models = try ModelLibrary.entries()
        let freed = try ModelLibrary.clearDownloadedModels(models)
        let freedText = freed > 0
          ? "，共释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))"
          : ""
        result = "已清除所有已下载模型与下载缓存\(freedText)。需要时可重新下载。"
      } catch {
        result = "未能清除全部模型：\(error.localizedDescription)"
      }
      operation = nil
      progress = nil
      job = nil
      reload()
      operationMessage = result
      owner.modelsDidChange()
      owner.updates.resumeIfIdle()
    }
  }

  func cancel() { progressID = nil; job?.cancel() }
}

struct ModelSettingsView: View {
  @ObservedObject var settings: ModelSettings
  let owner: VoiceApp
  @State private var adding = false
  @State private var role = ModelRole.writer
  @State private var name = ""
  @State private var repo = ""
  @State private var revision = ""
  @State private var addingRemote = false
  @State private var addError = ""
  @State private var removing: LocalModel?
  @State private var cleaningCache = false
  @State private var clearingDownloaded = false

  private var selectedModels: [LibraryModel] {
    settings.entries.filter { settings.choices[$0.role] == $0.id }
  }

  private var allActive: Bool {
    selectedModels.count == ModelRole.allCases.count
      && selectedModels.allSatisfy { settings.activeIDs[$0.role] == $0.id }
  }

  private var writerPresets: [LibraryModel] { settings.writerPresets }

  private func status(for model: LibraryModel) -> String {
    if settings.activeIDs[model.role] == model.id { return "使用中" }
    if settings.isInstalled(model) { return "已安装" }
    return model.folder != nil ? "待导入" : "待下载"
  }

  private var applyTitle: String {
    if selectedModels.contains(where: { $0.repository != nil && !settings.isInstalled($0) }) {
      return "下载并启用"
    }
    return "启用所选模型"
  }

  private var storageSubtitle: String {
    let summary = settings.storageSummary
    var parts: [String] = []
    if summary.totalManagedBytes > 0 {
      parts.append(
        "共占 \(ByteCountFormatter.string(fromByteCount: summary.totalManagedBytes, countStyle: .file))")
    }
    if summary.reclaimableCacheBytes > 0 {
      parts.append(
        "可清理缓存 \(ByteCountFormatter.string(fromByteCount: summary.reclaimableCacheBytes, countStyle: .file))")
    }
    return parts.joined(separator: " · ")
  }

  var body: some View {
    SettingsPage(.models) {
      if MemoryProfile.shared.physicalGB > 0 {
        Label("本机内存 \(MemoryProfile.shared.physicalGB) GB", systemImage: "memorychip")
          .settingsNote()
      }
    } content: {
      VStack(alignment: .leading, spacing: SettingsStyle.sectionGap) {
        SettingsGroup("模型选择") {
          ForEach(ModelRole.allCases, id: \.self) { role in
            if role != ModelRole.allCases.first { Divider() }
            modelRow(role)
          }
          if !allActive || settings.running || !settings.message.isEmpty {
            Divider()
            preparation.settingsRow()
          }
        }
        presetHeader
        SettingsForm {
          presetList
          library
        }
      }
    }
    .sheet(isPresented: $adding) {
      SettingsSheet("添加 Hugging Face 模型") {
        Picker("用途", selection: $role) {
          ForEach(ModelRole.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        TextField("公开仓库，例如 mlx-community/Qwen3-14B-8bit", text: $repo)
        TextField("显示名称（留空则使用仓库名）", text: $name)
        TextField("仓库提交编号（40 位，留空自动锁定最新提交）", text: $revision)
        Text("文字模型支持 Qwen3、Qwen3-MoE、Qwen2.5、Llama、Gemma、GLM 等 MLX 文本指令架构。")
          .settingsNote()
          .fixedSize(horizontal: false, vertical: true)
        if !addError.isEmpty {
          Text(addError)
            .font(SettingsStyle.note)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          Spacer()
          if addingRemote {
            ProgressView().controlSize(.small)
          }
          Button("取消") { adding = false }
            .keyboardShortcut(.cancelAction)
            .disabled(addingRemote)
          Button(addingRemote ? "正在获取…" : "添加") {
            submitHuggingFaceModel()
          }
          .keyboardShortcut(.defaultAction)
          .disabled(addingRemote || repo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
    .alert(
      "彻底删除模型？",
      isPresented: Binding(
        get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
    ) { local in
      if local.isCustomCatalogEntry {
        Button("仅删除文件", role: .destructive) {
          settings.remove(local, deleteFromCatalog: false, owner: owner)
        }
        Button("删除文件并从清单移除", role: .destructive) {
          settings.remove(local, deleteFromCatalog: true, owner: owner)
        }
      } else {
        Button("彻底删除", role: .destructive) {
          settings.remove(local, deleteFromCatalog: false, owner: owner)
        }
      }
      Button("取消", role: .cancel) {}
    } message: { local in
      Text("将彻底删除「\(local.name)」在应用内的模型文件及关联下载缓存（\(local.sizeText)），立即释放磁盘空间。之后可随时重新下载。")
    }
    .confirmationDialog("清理未使用的下载缓存？", isPresented: $cleaningCache, titleVisibility: .visible) {
      Button("清理缓存", role: .destructive) { settings.cleanupUnusedCache(owner: owner) }
      Button("取消", role: .cancel) {}
    } message: {
      Text("将删除未完成的下载文件、临时安装目录以及未被当前模型使用的缓存，不会影响正在使用的模型。")
    }
    .confirmationDialog("清除所有已下载模型？", isPresented: $clearingDownloaded, titleVisibility: .visible) {
      Button("清除所有已下载模型", role: .destructive) { settings.clearDownloadedModels(owner: owner) }
      Button("取消", role: .cancel) {}
    } message: {
      Text("将彻底删除应用内所有已下载的语音与文字模型、下载缓存以及旧版模型目录。手动导入的本地模型、个人词典、识别历史与剪贴板记录不受影响。")
    }
  }

  private func submitHuggingFaceModel() {
    addError = ""
    addingRemote = true
    let selectedRole = role
    let modelName = name
    let modelRepo = repo
    let modelRev = revision
    Task {
      defer { addingRemote = false }
      do {
        try await settings.addHuggingFace(
          role: selectedRole, name: modelName, repository: modelRepo, revision: modelRev)
        name = ""
        repo = ""
        revision = ""
        adding = false
      } catch {
        addError = error.localizedDescription
      }
    }
  }

  private func modelRow(_ role: ModelRole) -> some View {
    let models = settings.entries.filter { $0.role == role }
    let selected = selectedModels.first(where: { $0.role == role }).map { settings.enriched($0) }
    return HStack(spacing: SettingsStyle.controlGap) {
      Text(role.title).fixedSize()
      Spacer()
      if models.isEmpty {
        Text("暂无可选模型").foregroundStyle(.secondary)
      } else {
        if let selected { Text(status(for: selected)).settingsNote().fixedSize() }
        Picker(role.title, selection: Binding(
          get: { settings.choices[role] ?? "" }, set: { settings.choices[role] = $0 })
        ) {
          ForEach(models) { model in Text(model.name).tag(model.id) }
        }
        .labelsHidden()
        .frame(width: 280, alignment: .trailing)
        .help(selected?.name ?? role.title)
        .disabled(settings.running)
      }
    }.settingsRow()
  }

  private var presetHeader: some View {
    VStack(alignment: .leading, spacing: SettingsStyle.controlGap) {
      Text("文字模型下载预设").font(.headline).accessibilityAddTraits(.isHeader)
      Text("日常整理选轻量默认；长文、复杂改写和翻译可选通用进阶。")
        .settingsNote()
    }
  }

  private var presetList: some View {
    SettingsGroup {
      if writerPresets.isEmpty {
        Text("暂无文字模型预设。").settingsNote().settingsRow()
      } else {
        ForEach(writerPresets) { model in
          if model.id != writerPresets.first?.id { Divider() }
          writerPresetRow(model)
        }
      }
    }.disabled(settings.running)
  }

  private func writerPresetRow(_ model: LibraryModel) -> some View {
    let active = settings.activeIDs[.writer] == model.id
    let selected = settings.choices[.writer] == model.id
    let installedSize = settings.installedSizeText(for: model)
    let fit = ModelLibrary.memoryFit(for: model)
    return HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Text(model.name)
            .font(.callout.weight(.medium))
            .lineLimit(1)
            .truncationMode(.middle)
            .help(model.name)
          if fit == .recommended {
            badge("推荐本机", color: .green)
          }
          if let tags = model.tags {
            ForEach(tags.prefix(3), id: \.self) { tag in
              badge(tag, color: .secondary)
            }
          }
        }
        if let summary = model.summary {
          Text(summary)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
      VStack(alignment: .trailing, spacing: 2) {
        if let size = installedSize ?? model.estimatedDownloadText {
          Text(installedSize != nil ? "已下载 \(size)" : "约 \(size)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(installedSize != nil ? .primary : .secondary)
        }
        if let mem = model.recommendedMemoryGB {
          Text("\(mem) GB+ 内存")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(fit == .tight ? Color.orange : Color.secondary)
        }
      }
      Group {
        if active {
          Label("使用中", systemImage: "checkmark.circle.fill")
            .font(.caption.weight(.medium))
            .foregroundStyle(.green)
        } else if selected {
          Text("已选中")
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.accentColor)
        } else {
          Button("选用") { settings.choices[.writer] = model.id }
            .controlSize(.small)
        }
      }
      .frame(width: 68, alignment: .trailing)
    }
    .padding(.vertical, 9)
  }

  private func badge(_ text: String, color: Color) -> some View {
    Text(text)
      .font(.caption2.weight(.medium))
      .foregroundStyle(color)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(color.opacity(0.12), in: Capsule())
      .fixedSize()
  }

  private var preparation: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        if settings.running && settings.progress == nil {
          ProgressView().controlSize(.small)
        }
        if !settings.message.isEmpty {
          Text(settings.message).settingsNote()
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        if settings.operation == .preparing {
          Button("取消准备") { settings.cancel() }.fixedSize()
        } else if !allActive {
          Button(applyTitle) { settings.apply(owner) }
            .buttonStyle(.borderedProminent)
            .disabled(settings.running || selectedModels.count != ModelRole.allCases.count)
        }
      }
      if settings.running, let value = settings.progress {
        HStack {
          ProgressView(value: value)
          Text(value, format: .percent.precision(.fractionLength(0)))
            .font(SettingsStyle.note.monospacedDigit()).foregroundStyle(.secondary)
        }
      }
    }
  }

  private var library: some View {
    VStack(alignment: .leading, spacing: SettingsStyle.controlGap) {
      HStack(spacing: SettingsStyle.controlGap) {
        Text("模型库").font(.headline).accessibilityAddTraits(.isHeader)
        if !storageSubtitle.isEmpty {
          Text(storageSubtitle).settingsNote().monospacedDigit()
        }
        Spacer()
        if settings.storageSummary.canCleanCache {
          Button("清理缓存…") { cleaningCache = true }.fixedSize()
        }
        Menu("添加模型") {
          Button("从 Hugging Face 添加…") {
            role = .writer
            addError = ""
            adding = true
          }
          ForEach(ModelRole.allCases, id: \.self) { role in
            Button("导入\(role.title)文件夹…") { pickFolder(role) }
          }
        }.fixedSize()
        Menu("管理") {
          Button("在访达中显示模型目录") { revealModelStorage() }
          Button("编辑本地清单…") {
            NSWorkspace.shared.open(
              [ModelLibrary.catalog],
              withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
              configuration: .init())
          }
          Button("重新读取") { settings.reload() }
          Divider()
          Button("清理未使用的下载缓存…") { cleaningCache = true }
            .disabled(!settings.storageSummary.canCleanCache)
          Button("清除所有已下载模型…", role: .destructive) { clearingDownloaded = true }
            .disabled(!settings.storageSummary.hasDownloadedModels)
        }.fixedSize()
      }.disabled(settings.running)
      SettingsGroup {
        if settings.localModels.isEmpty {
          Text("还没有安装模型").settingsNote().settingsRow()
        } else {
          ForEach(settings.localModels, id: \.directory) { local in
            if local.directory != settings.localModels.first?.directory { Divider() }
            HStack(spacing: SettingsStyle.controlGap) {
              Text(local.name).lineLimit(1).truncationMode(.middle).help(local.name)
              if local.storage == .legacySet {
                badge("旧版目录", color: .secondary)
              }
              Spacer()
              Text(local.isActive ? "使用中" : "已安装").settingsNote()
              Text(local.sizeText).settingsNote().monospacedDigit()
                .frame(width: 80, alignment: .trailing)
              Group {
                if local.canRemove {
                  Button("移除…") { removing = local }
                } else {
                  Button("打开目录") { NSWorkspace.shared.open(local.directory) }
                    .help("在访达中打开模型文件夹")
                }
              }.frame(width: 80, alignment: .trailing)
            }.settingsRow()
          }
        }
      }.disabled(settings.running)
    }
  }

  private func revealModelStorage() {
    let dir = ModelLibrary.root
    if !FileManager.default.fileExists(atPath: dir.path) {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    NSWorkspace.shared.open(dir)
  }

  private func pickFolder(_ role: ModelRole) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    if panel.runModal() == .OK, let url = panel.url {
      settings.add(LibraryModel(name: url.lastPathComponent, role: role, folder: url.path))
    }
  }
}
