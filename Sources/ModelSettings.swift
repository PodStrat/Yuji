import AppKit
import Combine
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
  private var cacheSink: AnyCancellable?

  init() {
    cacheSink = ModelStorageCache.shared.$snapshot
      .compactMap { $0 }
      .sink { [weak self] snap in
        self?.applySnapshot(snap)
      }
  }

  func ensureLoaded() {
    guard !running else { return }
    if let snap = ModelStorageCache.shared.snapshot {
      applySnapshot(snap)
    }
    ModelStorageCache.shared.ensureLoaded(force: false)
  }

  func reload() {
    guard !running else { return }
    ModelStorageCache.shared.ensureLoaded(force: true)
  }

  private func applySnapshot(_ snap: ModelStorageSnapshot) {
    guard !running else { return }
    defaultModels = snap.defaultModels
    allEntries = snap.allEntries
    localModels = snap.localModels
    storageSummary = snap.storageSummary
    entries = snap.visibleEntries
    activeIDs = snap.activeIDs
    catalogError = snap.catalogError
    for role in ModelRole.allCases {
      let group = entries.filter { $0.role == role }
      let ids = [
        choices[role],
        snap.selected[role],
        activeIDs[role],
        ModelLibrary.recommendedDefault(for: role, in: entries)?.id,
      ]
      choices[role] =
        ids.compactMap { $0 }.first { id in group.contains { $0.id == id } } ?? group.first?.id
    }
  }

  private func refreshInstallations() {
    ModelStorageCache.shared.ensureLoaded(force: true)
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
    // Refresh built-in display copy without rewriting existing registries.
    merged.summary = merged.summary?.replacingOccurrences(of: "语记只使用它的文字能力。", with: "")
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
    prepare(pair, owner: owner, singleRole: nil)
  }

  func enable(_ model: LibraryModel, owner: VoiceApp) {
    guard !running, !owner.busy, !owner.updates.relaunching else {
      operationMessage = "请先结束当前操作。"
      return
    }
    guard entries.contains(where: { $0.id == model.id && $0.role == model.role }),
      activeIDs[model.role] != model.id else { return }
    prepare([model], owner: owner, singleRole: model.role)
  }

  private func prepare(_ pair: [LibraryModel], owner: VoiceApp, singleRole: ModelRole?) {
    let recovery = NetworkRecovery()
    operation = .preparing
    operationMessage = "正在准备模型…"
    progress = nil
    job = Task {
      defer {
        recovery.close()
        operation = nil
        progress = nil
        job = nil
        refreshInstallations()
        owner.updates.resumeIfIdle()
      }
      do {
        await owner.prepareForModelRemoval(role: singleRole)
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
        if singleRole != nil, let model = pair.first {
          try ModelLibrary.selectOnly(model)
          choices[model.role] = model.id
          operationMessage = "\(model.role.title)已切换"
        } else {
          try ModelLibrary.select(pair)
          operationMessage = "模型已启用，可以离线使用。"
        }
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
        let freed = try await Task.detached(priority: .userInitiated) {
          try ModelLibrary.removeLocal(local, deleteFromCatalog: deleteFromCatalog)
        }.value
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
      let snap = await ModelStorageCache.shared.refreshNow(force: true)
      applySnapshot(snap)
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
        let freed = try await Task.detached(priority: .userInitiated) {
          try ModelLibrary.cleanupUnusedCache(
            entries: currentEntries, defaults: currentDefaults, selected: selected)
        }.value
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
      let snap = await ModelStorageCache.shared.refreshNow(force: true)
      applySnapshot(snap)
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
        let freed = try await Task.detached(priority: .userInitiated) {
          let models = try ModelLibrary.entries()
          return try ModelLibrary.clearDownloadedModels(models)
        }.value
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
      let snap = await ModelStorageCache.shared.refreshNow(force: true)
      applySnapshot(snap)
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

  @State private var detailsModel: LibraryModel?
  @State private var showOtherWriters = false

  private var writerPresets: [LibraryModel] { settings.writerPresets }
  private var otherWriters: [LibraryModel] {
    let presets = Set(writerPresets.map(\.id))
    return settings.entries.filter { $0.role == .writer && !presets.contains($0.id) }
  }

  private func shortName(_ model: LibraryModel) -> String {
    switch model.repository {
    case "mlx-community/Qwen3-4B-Instruct-2507-4bit": "日常 4B"
    case "mlx-community/Qwen3.5-9B-4bit": "进阶 9B"
    case "mlx-community/Qwen3-ASR-0.6B-4bit": "轻量 0.6B"
    case "mlx-community/Qwen3-ASR-1.7B-4bit": "高精度 1.7B"
    default: model.name
    }
  }

  private func libraryDisplayName(_ local: LocalModel) -> String {
    let catalogEntry = local.removableModel ?? settings.entries.first { $0.id == local.id }
    if let catalogEntry { return shortName(catalogEntry) }
    // Older model sets may not have a catalog ID. Match the stored preset name,
    // not user-added names, and retain the separate storage badge.
    let legacy = local.name.replacingOccurrences(of: "（旧版）", with: "")
    let builtIn = settings.entries.first {
      $0.name.hasPrefix(legacy + "（") && $0.role == local.roleHint && $0.userAdded != true
    }
    return builtIn.map(shortName) ?? local.name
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
        if settings.running || !settings.message.isEmpty {
          preparation
        }
        SettingsForm {
          availableModels("语音识别", models: settings.entries.filter { $0.role == .speech })
          availableModels("文字处理", models: writerPresets)
          if !otherWriters.isEmpty {
            DisclosureGroup("其他文字模型", isExpanded: $showOtherWriters) {
              availableModels(nil, models: otherWriters)
                .padding(.top, SettingsStyle.controlGap)
            }
          }
          library
        }
      }
    }
    .sheet(item: $detailsModel) { model in
      SettingsSheet(shortName(model)) {
        Text(model.name).textSelection(.enabled)
        if let repository = model.repository {
          Text(repository).settingsNote().textSelection(.enabled)
        }
        if let revision = model.revision {
          Text("版本 \(revision.prefix(12))").settingsNote().textSelection(.enabled)
        }
        if let summary = model.summary { Text(summary).settingsNote() }
        if let ram = model.recommendedMemoryGB {
          Label("建议内存 \(ram) GB", systemImage: "memorychip").settingsNote()
        }
        HStack { Spacer(); Button("完成") { detailsModel = nil }.keyboardShortcut(.defaultAction) }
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

  private func availableModels(_ title: String?, models: [LibraryModel]) -> some View {
    SettingsGroup(title) {
      if models.isEmpty {
        Text("暂无可用模型").settingsNote().settingsRow()
      } else {
        ForEach(models) { item in
          if item.id != models.first?.id { Divider() }
          availableModelRow(settings.enriched(item))
        }
      }
    }
  }

  private func availableModelRow(_ model: LibraryModel) -> some View {
    let active = settings.activeIDs[model.role] == model.id
    let installed = settings.isInstalled(model)
    let action = installed ? "启用" : (model.folder != nil ? "导入并启用" : "下载并启用")
    return HStack(spacing: SettingsStyle.controlGap) {
      VStack(alignment: .leading, spacing: 3) {
        Text(shortName(model)).font(.callout.weight(.medium)).lineLimit(1)
        if let size = settings.installedSizeText(for: model) ?? model.estimatedDownloadText {
          Text(installed ? size : "下载约 \(size)").settingsNote().monospacedDigit()
        }
      }
      Spacer(minLength: 8)
      if ModelLibrary.memoryFit(for: model) == .tight, let ram = model.recommendedMemoryGB {
        Label("建议 \(ram) GB 内存", systemImage: "exclamationmark.triangle")
          .font(SettingsStyle.note).foregroundStyle(.orange).fixedSize()
      }
      Button { detailsModel = model } label: {
        Label("详情", systemImage: "info.circle").labelStyle(.iconOnly)
      }
      .buttonStyle(.borderless)
      .help("查看" + shortName(model) + "详情")
      .accessibilityLabel("查看" + shortName(model) + "详情")
      Group {
        if active {
          Label("使用中", systemImage: "checkmark.circle.fill")
            .font(.callout.weight(.medium)).foregroundStyle(.green)
        } else {
          Button(action) { settings.enable(model, owner: owner) }
            .accessibilityLabel(action + shortName(model))
            .disabled(settings.running)
        }
      }.frame(minWidth: 105, alignment: .trailing)
    }.settingsRow()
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
              Text(libraryDisplayName(local)).lineLimit(1).truncationMode(.middle).help(local.name)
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
