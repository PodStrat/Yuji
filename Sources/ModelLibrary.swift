import CryptoKit
import Darwin
import Foundation
import MLXLLM

enum ModelRole: String, Codable, CaseIterable, Sendable {
  case speech = "Speech"
  case writer = "Writer"
  var title: String { self == .speech ? "语音识别" : "文字整理与翻译" }

  // MLXLLM can load the text backbone of these wrapped Qwen checkpoints.
  private static let textBackboneWrappers: Set<String> = [
    "qwen3_5", "qwen3_5_moe", "qwen3_8", "qwen3_8_moe", "prism_hadamard_qwen35",
  ]

  func checkConfig(in folder: URL) async throws {
    let data = try Data(contentsOf: folder.appendingPathComponent("config.json"))
    let config = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let type = config?["model_type"] as? String ?? ""
    switch self {
    case .speech:
      guard type == "qwen3_asr",
        !(try JSONDecoder().decode(Qwen3ASRConfig.self, from: data)).isForcedAligner
      else { throw VoiceError("语音识别需要 MLX Qwen3-ASR 模型。") }
    case .writer:
      let hasVision = config?["vision_config"].map { !($0 is NSNull) } ?? false
      let hasTextBackbone = config?["text_config"] is [String: Any]
      guard (!hasVision || (Self.textBackboneWrappers.contains(type) && hasTextBackbone)),
        await LLMTypeRegistry.shared.contains(type, configuration: data)
      else {
        let label = type.isEmpty ? "未知架构" : type
        throw VoiceError("文字整理与翻译暂不支持该模型架构（\(label)）。请使用带对话模板的 MLX 文本指令模型。")
      }
    }
  }
}

enum ModelMemoryFit: Equatable {
  case recommended
  case compatible
  case tight
  case unknown
}

struct LibraryModel: Codable, Hashable, Identifiable, Sendable {
  var name: String
  let role: ModelRole
  var repository: String? = nil
  var revision: String? = nil
  var folder: String? = nil
  var category: String? = nil
  var summary: String? = nil
  var downloadBytes: Int64? = nil
  var recommendedMemoryGB: Int? = nil
  var tags: [String]? = nil
  var userAdded: Bool? = nil

  // Labels and display metadata are editable without invalidating the downloaded files.
  var id: String {
    let source = [role.rawValue, repository ?? "", revision ?? "", folder ?? ""].joined(
      separator: "\n")
    return SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
  }
  var location: URL { ModelLibrary.root.appendingPathComponent(id) }
  var estimatedDownloadText: String? {
    guard let downloadBytes, downloadBytes > 0 else { return nil }
    return ByteCountFormatter.string(fromByteCount: downloadBytes, countStyle: .file)
  }
  func validate() throws {
    guard !name.isEmpty else { throw VoiceError("请为模型填写名称。") }
    if let folder, folder.hasPrefix("/"), repository == nil, revision == nil { return }
    guard folder == nil,
      repository?.range(
        of: #"^[A-Za-z0-9_-][A-Za-z0-9._-]*/[A-Za-z0-9_-][A-Za-z0-9._-]*$"#,
        options: .regularExpression) != nil,
      revision?.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) != nil
    else { throw VoiceError("模型「\(name)」需要本地绝对目录，或 Hugging Face 仓库名和 40 位提交编号。") }
  }
}

enum LocalModelStorage: Equatable, Sendable {
  case library
  case legacySet
  case bundled
}

struct LocalModel: Identifiable, Sendable {
  let id: String
  let name: String
  let directory: URL
  let activeRole: ModelRole?
  let roleHint: ModelRole?
  let storage: LocalModelStorage
  let bytes: Int64
  let sizeText: String
  // Only ordinary catalog-backed library copies in Models/<id> set removableModel.
  let removableModel: LibraryModel?
  let isCustomCatalogEntry: Bool
  var isActive: Bool { activeRole != nil }
  var canRemove: Bool { storage != .bundled }

  init(
    id: String, name: String, directory: URL, activeRole: ModelRole?,
    roleHint: ModelRole? = nil, storage: LocalModelStorage = .library,
    removableModel: LibraryModel?, isCustomCatalogEntry: Bool = false,
    precomputedBytes: Int64? = nil
  ) {
    self.id = id
    self.name = name
    self.directory = directory
    self.activeRole = activeRole
    self.roleHint = roleHint ?? activeRole ?? removableModel?.role
    self.storage = storage
    self.removableModel = removableModel
    self.isCustomCatalogEntry = isCustomCatalogEntry
    let total = precomputedBytes ?? ModelLibrary.installedBytes(in: directory)
    self.bytes = total
    self.sizeText = total > 0
      ? ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
      : "大小未知"
  }
}

struct ModelStorageSummary: Equatable, Sendable {
  let installedBytes: Int64
  let reclaimableCacheBytes: Int64
  let hasStaleCacheEntries: Bool
  let hasDownloadedModels: Bool

  var totalManagedBytes: Int64 { installedBytes + reclaimableCacheBytes }
  var canCleanCache: Bool { reclaimableCacheBytes > 0 || hasStaleCacheEntries }
}

enum ModelLibrary {
  static let root = ModelLocation.root.deletingLastPathComponent().appendingPathComponent("Models")
  static let catalog = root.deletingLastPathComponent().appendingPathComponent("models.json")
  static let selection = root.deletingLastPathComponent().appendingPathComponent(
    "selected-models.json")

  // Match shipped revisions, not whole model families: other revisions and local
  // folders can still be added explicitly. Retired presets are never deleted.
  private static let retiredWriterRevisions = [
    "Qwen2.5-Coder-14B-Instruct-4bit": "29efdbab55a161237ab1e432a3abaf6c7ae2b477",
    "Qwen3-8B-4bit": "545dc4251c05440727734bcd94334791f6ab0192",
    "Qwen3-14B-4bit": "a4d9b2df59d2c150bef02fcbe0d91046b7ca33a4",
    "Qwen3-30B-A3B-Instruct-2507-4bit": "e9675aa3ca5f900ccef55267914466d55ab325fa",
    "Qwen3-Coder-30B-A3B-Instruct-4bit": "6e302ea604ad9ab206367e2c501d1571023e7b6d",
    "Qwen3-32B-4bit": "bcaaf7f538adf166c1080a2befdb4f6019f66639",
    "Qwen3-30B-A3B-Instruct-2507-6bit": "f5ace4e14ed07217d0f3628ece83ca368f19ee70",
    "Qwen3-Coder-30B-A3B-Instruct-6bit": "8730fb50f41e7f3ad7af9d10cb928274e479f071",
    "Qwen3-30B-A3B-Instruct-2507-8bit": "cc56d334b04419b9178729f2ced9e4003f18073b",
    "Qwen3-Coder-30B-A3B-Instruct-8bit": "7c6ee1bbb5ee3051c4b3bc6553f24bdc2d01393a",
    "Qwen3-32B-8bit": "916c25b033bc96694567ad50c60ab4759a21bad2",
  ]

  private static func isRetiredPreset(_ model: LibraryModel) -> Bool {
    guard model.role == .writer, model.userAdded != true, let repo = model.repository,
      repo.hasPrefix("mlx-community/"), let revision = model.revision
    else { return false }
    return retiredWriterRevisions[String(repo.dropFirst("mlx-community/".count))] == revision
  }

  static func visibleEntries(
    _ entries: [LibraryModel], installedIDs: Set<String>, selectedIDs: Set<String>
  ) -> [LibraryModel] {
    entries.filter {
      !isRetiredPreset($0) || installedIDs.contains($0.id) || selectedIDs.contains($0.id)
    }
  }

  private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t
  }

  private struct FileStatInfo {
    let identity: FileIdentity
    let linkCount: Int
    let bytes: Int64
    let isRegularFile: Bool
  }

  private static func fileStat(_ url: URL) -> FileStatInfo? {
    var st = stat()
    guard lstat(url.path, &st) == 0 else { return nil }
    return FileStatInfo(
      identity: FileIdentity(device: st.st_dev, inode: st.st_ino),
      linkCount: Int(st.st_nlink),
      bytes: Int64(st.st_size),
      isRegularFile: (st.st_mode & S_IFMT) == S_IFREG)
  }

  private static func managedFolderExists(_ url: URL) throws -> Bool {
    do {
      let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
      let values = try url.resourceValues(forKeys: keys)
      guard values.isDirectory == true, values.isSymbolicLink != true else {
        throw VoiceError("模型目录不是应用管理的普通文件夹。")
      }
      return true
    } catch let error as CocoaError where [.fileReadNoSuchFile, .fileNoSuchFile].contains(error.code) {
      return false
    }
  }

  private static func isStrictlyInside(_ child: URL, root parent: URL) -> Bool {
    let childPath = child.standardizedFileURL.path
    let parentPath = parent.standardizedFileURL.path
    return childPath.hasPrefix(parentPath + "/")
  }

  private static let debugScanLock = NSLock()
  private static var _debugFileStatFolderScans = 0
  static var debugFileStatFolderScans: Int {
    debugScanLock.lock()
    defer { debugScanLock.unlock() }
    return _debugFileStatFolderScans
  }
  static func resetDebugFileStatFolderScans() {
    debugScanLock.lock()
    _debugFileStatFolderScans = 0
    debugScanLock.unlock()
  }

  private static func collectFileStats(in folder: URL) -> [FileStatInfo] {
    debugScanLock.lock()
    _debugFileStatFolderScans += 1
    debugScanLock.unlock()
    guard let files = FileManager.default.enumerator(
      at: folder, includingPropertiesForKeys: nil)
    else { return [] }
    var stats: [FileStatInfo] = []
    for case let url as URL in files {
      if let info = fileStat(url), info.isRegularFile {
        stats.append(info)
      }
    }
    return stats
  }

  private static func uniqueRegularBytes(in folders: [URL]) -> Int64 {
    var seen = Set<FileIdentity>()
    var total: Int64 = 0
    for folder in folders {
      for info in collectFileStats(in: folder) where seen.insert(info.identity).inserted {
        total += info.bytes
      }
    }
    return total
  }

  static func installedBytes(in folder: URL) -> Int64 {
    uniqueRegularBytes(in: [folder])
  }

  static func defaults() throws -> [LibraryModel] {
    try JSONDecoder().decode([LibraryModel].self, from: Data(contentsOf: resource("ModelCatalog")))
  }
  static func resource(_ name: String) throws -> URL {
    guard let url = Bundle.main.url(forResource: name, withExtension: "json")
    else { throw VoiceError("安装包缺少 \(name).json。") }
    return url
  }

  static func recommendedDefault(
    for role: ModelRole, in list: [LibraryModel],
    physicalBytes: Int = MemoryProfile.shared.physicalBytes
  ) -> LibraryModel? {
    let group = list.filter { $0.role == role }
    if role == .writer {
      return group.first {
        $0.repository?.contains("Qwen3-4B-Instruct-2507") == true
          || $0.name.contains("Qwen3-4B-Instruct-2507")
      } ?? group.first
    }
    let preferLarge = physicalBytes <= 0 || physicalBytes > 16 * 1024 * 1024 * 1024
    let keyword = preferLarge ? "Qwen3-ASR-1.7B" : "Qwen3-ASR-0.6B"
    return group.first { $0.repository?.contains(keyword) == true || $0.name.contains(keyword) }
      ?? group.first
  }

  static func memoryFit(
    for model: LibraryModel,
    physicalBytes: Int = MemoryProfile.shared.physicalBytes
  ) -> ModelMemoryFit {
    guard physicalBytes > 0, let required = model.recommendedMemoryGB, required > 0 else {
      return .unknown
    }
    let physicalGB = MemoryProfile.gigabytes(from: physicalBytes)
    guard physicalGB >= required else { return .tight }
    guard model.role == .writer else { return .compatible }
    // Both advanced recommendations fit the 24 GB tier and up.
    if required == 24 { return .recommended }
    let matchesTopTier: Bool
    switch physicalGB {
    case 64...: matchesTopTier = required >= 64
    case 48..<64: matchesTopTier = required == 48
    case 36..<48: matchesTopTier = required == 32 || required == 36
    case 32..<36: matchesTopTier = required == 32
    case 24..<32: matchesTopTier = required == 24
    default: matchesTopTier = required <= 16
    }
    return matchesTopTier ? .recommended : .compatible
  }

  static func legacyDefaultID(for role: ModelRole, in defaults: [LibraryModel]) -> String? {
    if let url = try? resource("YujiModels"), let data = try? Data(contentsOf: url),
      let inventory = try? ModelInventory.read(data),
      let urlString = inventory.files.first(where: {
        $0.path.hasPrefix(role.rawValue + "/") && $0.url != nil
      })?.url?.absoluteString,
      let matched = defaults.first(where: {
        guard $0.role == role, let repo = $0.repository, let rev = $0.revision else {
          return false
        }
        return urlString.hasPrefix("https://huggingface.co/\(repo)/resolve/\(rev)/")
      })
    {
      return matched.id
    }
    if role == .speech {
      return defaults.first {
        $0.role == .speech && $0.repository?.contains("Qwen3-ASR-0.6B") == true
      }?.id ?? defaults.first { $0.role == .speech }?.id
    }
    return defaults.first { $0.role == role }?.id
  }

  private static func hexDirectories(in root: URL) -> [URL] {
    let children = (try? FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
      options: .skipsHiddenFiles)) ?? []
    return children.filter { url in
      guard url.lastPathComponent.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
        let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      else { return false }
      return info.isDirectory == true && info.isSymbolicLink != true
    }
  }

  static func localModels(
    entries: [LibraryModel], defaults: [LibraryModel], selected: [ModelRole: String],
    library: URL = root, sets: URL = ModelLocation.root, activeSet: URL = ModelLocation.active()
  ) -> [LocalModel] {
    let catalog = Dictionary(
      (entries + defaults).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let defaultIDs = Set(defaults.map(\.id))
    var models: [String: LocalModel] = [:]

    for folder in hexDirectories(in: library) where installed(folder) {
      let id = folder.lastPathComponent
      let model = catalog[id]
      let catalogEntry = entries.first { $0.id == id }
      models[id] = LocalModel(
        id: id, name: model?.name ?? "本地模型 · \(id.prefix(8))", directory: folder,
        activeRole: selected.first { $0.value == id }?.key,
        roleHint: model?.role, storage: .library,
        removableModel: catalogEntry,
        isCustomCatalogEntry: catalogEntry != nil && !defaultIDs.contains(id))
    }

    // A role can be overridden independently. The other set members still exist on disk.
    let current = activeSet.standardizedFileURL.path
    let otherSets = hexDirectories(in: sets).filter { $0.standardizedFileURL.path != current }
    for set in [activeSet] + otherSets {
      let isCurrent = set.standardizedFileURL.path == current
      let storage: LocalModelStorage = isStrictlyInside(set, root: sets) ? .legacySet : .bundled
      for role in ModelRole.allCases {
        let folder = set.appendingPathComponent(role.rawValue, isDirectory: true)
        guard installed(folder) else { continue }
        // Only the current manifest identifies its exact repository and revision.
        let knownID = isCurrent ? legacyDefaultID(for: role, in: defaults) : nil
        let id = knownID ?? "\(set.lastPathComponent):\(role.rawValue)"
        let active = isCurrent && selected[role] == nil
        let key = models[id] == nil ? id : "\(set.lastPathComponent):\(role.rawValue)"
        models[key] = LocalModel(
          id: id, name: catalog[id].map { $0.name + "（旧版）" } ?? "旧版\(role.title)模型 · \(set.lastPathComponent.prefix(8))",
          directory: folder, activeRole: active ? role : nil,
          roleHint: role, storage: storage, removableModel: nil, isCustomCatalogEntry: false)
      }
    }
    return models.values.sorted {
      if $0.isActive != $1.isActive { return $0.isActive }
      if $0.activeRole != $1.activeRole { return $0.activeRole == .speech }
      return $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
  }

  static func mergeCatalog(
    existing: [LibraryModel], builtIn: [LibraryModel]
  ) -> (entries: [LibraryModel], changed: Bool) {
    // Built-in presets describe what can be downloaded, not what was downloaded before.
    var result = existing
    var changed = false
    for model in builtIn {
      if let index = result.firstIndex(where: { $0.id == model.id }) {
        var entry = result[index]
        var updated = false
        if entry.category == nil, let value = model.category { entry.category = value; updated = true }
        if entry.summary == nil, let value = model.summary { entry.summary = value; updated = true }
        if entry.downloadBytes == nil, let value = model.downloadBytes { entry.downloadBytes = value; updated = true }
        if entry.recommendedMemoryGB == nil, let value = model.recommendedMemoryGB {
          entry.recommendedMemoryGB = value
          updated = true
        }
        if entry.tags == nil, let value = model.tags { entry.tags = value; updated = true }
        if updated {
          result[index] = entry
          changed = true
        }
      } else {
        result.append(model)
        changed = true
      }
    }
    return (result, changed)
  }

  private struct RecoverableCatalog: Decodable {
    let entries: [LibraryModel]
    let skipped: Int

    init(from decoder: Decoder) throws {
      var list = try decoder.unkeyedContainer()
      var valid: [LibraryModel] = []
      var seen = Set<String>()
      var rejected = 0
      while !list.isAtEnd {
        // Advance independently of decoding an individual model.
        let item = try list.superDecoder()
        if let entry = try? LibraryModel(from: item), (try? entry.validate()) != nil,
          seen.insert(entry.id).inserted
        {
          valid.append(entry)
        } else {
          rejected += 1
        }
      }
      entries = valid
      skipped = rejected
    }
  }

  static func settingsCatalog(
    builtIn: [LibraryModel], file: URL = catalog
  ) -> (entries: [LibraryModel], warning: String?) {
    do {
      let raw = try JSONDecoder().decode(RecoverableCatalog.self, from: Data(contentsOf: file))
      let merged = mergeCatalog(existing: raw.entries, builtIn: builtIn)
      if raw.skipped != 0 {
        // Do not replace the user's original catalog with a filtered projection.
        return (merged.entries, "已忽略 \(raw.skipped) 条无法读取或重复的模型记录，原始清单未修改。")
      }
      if merged.changed {
        do { try writeCatalog(merged.entries, to: file) }
        catch { return (merged.entries, "无法保存更新后的模型清单，仍可选择内置预设。") }
      }
      return (merged.entries, nil)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      do {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeCatalog(builtIn, to: file)
        return (builtIn, nil)
      } catch { return (builtIn, "无法保存模型清单，仍可选择内置预设。") }
    } catch {
      return (builtIn, "无法读取本地模型清单，已显示内置预设，原始清单未修改。")
    }
  }

  private static func writeCatalog(_ entries: [LibraryModel], to file: URL = catalog) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(entries).write(to: file, options: .atomic)
  }

  static func entries() throws -> [LibraryModel] {
    if !FileManager.default.fileExists(atPath: catalog.path) {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: resource("ModelCatalog"), to: catalog)
    }
    var entries = try JSONDecoder().decode([LibraryModel].self, from: Data(contentsOf: catalog))
    for entry in entries { try entry.validate() }
    guard Set(entries.map(\.id)).count == entries.count else { throw VoiceError("清单里有重复的模型来源。") }
    if let builtIn = try? defaults() {
      let merged = mergeCatalog(existing: entries, builtIn: builtIn)
      if merged.changed {
        entries = merged.entries
        try writeCatalog(entries)
      }
    }
    return entries
  }
  static func add(_ entry: LibraryModel) throws {
    var all = try entries()
    if let index = all.firstIndex(where: { $0.id == entry.id }) {
      guard isRetiredPreset(all[index]) else { return }
      all[index].userAdded = true
    } else {
      var entry = entry
      entry.userAdded = true
      all.append(entry)
    }
    try writeCatalog(all)
  }

  static func selectedID(_ role: ModelRole, from file: URL = selection) -> String? {
    guard let data = try? Data(contentsOf: file),
      let ids = try? JSONDecoder().decode([String: String].self, from: data)
    else { return nil }
    return ids[role.rawValue]
  }
  static func select(_ models: [LibraryModel], to file: URL = selection) throws {
    let ids = Dictionary(uniqueKeysWithValues: models.map { ($0.role.rawValue, $0.id) })
    try JSONEncoder().encode(ids).write(to: file, options: .atomic)
  }

  // Settings switch one role at a time. Do not install or rewrite the other role,
  // including when it still relies on the bundled or legacy default.
  static func selectOnly(_ model: LibraryModel, to file: URL = selection) throws {
    var ids: [String: String] = [:]
    if FileManager.default.fileExists(atPath: file.path) {
      ids = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
    }
    ids[model.role.rawValue] = model.id
    try JSONEncoder().encode(ids).write(to: file, options: .atomic)
  }

  private static func pruneDownloadBlobs(matching inodes: Set<FileIdentity>, library: URL) {
    guard !inodes.isEmpty else { return }
    let fm = FileManager.default
    let downloads = library.appendingPathComponent(".downloads", isDirectory: true)
    guard (try? managedFolderExists(downloads)) == true,
      let items = try? fm.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil)
    else { return }
    for item in items where !item.lastPathComponent.hasSuffix(".part") {
      guard let info = fileStat(item), info.isRegularFile,
        inodes.contains(info.identity), info.linkCount <= 1
      else { continue }
      try? fm.removeItem(at: item)
    }
    if let remaining = try? fm.contentsOfDirectory(atPath: downloads.path), remaining.isEmpty {
      try? fm.removeItem(at: downloads)
    }
  }

  private static func pruneEmptyLegacySet(_ setFolder: URL, under sets: URL) {
    let fm = FileManager.default
    guard isStrictlyInside(setFolder, root: sets),
      (try? managedFolderExists(setFolder)) == true,
      let items = try? fm.contentsOfDirectory(atPath: setFolder.path)
    else { return }
    let visible = items.filter { $0 != ".DS_Store" }
    if visible.isEmpty {
      try? fm.removeItem(at: setFolder)
    }
  }

  private static func removeSelectionEntries(
    matchingIDs idsToClear: Set<String>, from selectionFile: URL
  ) throws {
    guard !idsToClear.isEmpty,
      let data = try? Data(contentsOf: selectionFile),
      var ids = try? JSONDecoder().decode([String: String].self, from: data)
    else { return }
    let before = ids
    for (role, id) in ids where idsToClear.contains(id) {
      ids.removeValue(forKey: role)
    }
    if ids != before {
      try JSONEncoder().encode(ids).write(to: selectionFile, options: .atomic)
    }
  }

  static func remove(_ model: LibraryModel) throws {
    let local = LocalModel(
      id: model.id, name: model.name, directory: model.location,
      activeRole: selectedID(model.role) == model.id ? model.role : nil,
      roleHint: model.role, storage: .library, removableModel: model)
    _ = try removeLocal(local)
  }

  @discardableResult
  static func removeLocal(
    _ local: LocalModel, deleteFromCatalog: Bool = false,
    library: URL = root, sets: URL = ModelLocation.root,
    selectionFile: URL = selection, catalogFile: URL = catalog
  ) throws -> Int64 {
    guard local.canRemove else {
      throw VoiceError("应用内置模型无法直接移除。")
    }
    let container = local.storage == .library ? library : sets
    guard isStrictlyInside(local.directory, root: container) else {
      throw VoiceError("只能移除应用模型目录内的模型。")
    }
    let fm = FileManager.default
    var removedInodes = Set<FileIdentity>()
    var freedBytes: Int64 = 0
    if try managedFolderExists(local.directory) {
      let stats = collectFileStats(in: local.directory)
      for info in stats {
        if removedInodes.insert(info.identity).inserted {
          freedBytes += info.bytes
        }
      }
      try fm.removeItem(at: local.directory)
    }
    if local.storage == .library {
      pruneDownloadBlobs(matching: removedInodes, library: library)
    } else if local.storage == .legacySet {
      pruneEmptyLegacySet(local.directory.deletingLastPathComponent(), under: sets)
    }
    if local.storage == .library { try removeSelectionEntries(matchingIDs: [local.id], from: selectionFile) }
    if deleteFromCatalog, fm.fileExists(atPath: catalogFile.path),
      let data = try? Data(contentsOf: catalogFile),
      var entries = try? JSONDecoder().decode([LibraryModel].self, from: data)
    {
      let beforeCount = entries.count
      entries.removeAll { $0.id == local.id }
      if entries.count != beforeCount {
        try writeCatalog(entries, to: catalogFile)
      }
    }
    return freedBytes
  }

  static func storageSummary(
    entries: [LibraryModel], defaults: [LibraryModel], selected: [ModelRole: String],
    library: URL = root, sets: URL = ModelLocation.root, activeSet: URL = ModelLocation.active()
  ) -> ModelStorageSummary {
    let locals = localModels(
      entries: entries, defaults: defaults, selected: selected,
      library: library, sets: sets, activeSet: activeSet)
    let managedLocals = locals.filter { $0.storage != .bundled }
    let installedDirs = managedLocals.map(\.directory)
    let installedBytes = uniqueRegularBytes(in: installedDirs)
    let installedPaths = Set(installedDirs.map { $0.standardizedFileURL.path })

    let fm = FileManager.default
    var reclaimableBytes: Int64 = 0
    var hasStaleCacheEntries = false

    if (try? managedFolderExists(library)) == true {
      let downloads = library.appendingPathComponent(".downloads", isDirectory: true)
      if (try? managedFolderExists(downloads)) == true,
        let items = try? fm.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil)
      {
        for item in items {
          guard let info = fileStat(item), info.isRegularFile else { continue }
          hasStaleCacheEntries = true
          if item.lastPathComponent.hasSuffix(".part") || info.linkCount <= 1 {
            reclaimableBytes += info.bytes
          }
        }
      }
      if let children = try? fm.contentsOfDirectory(at: library, includingPropertiesForKeys: nil) {
        for child in children {
          let name = child.lastPathComponent
          if name.hasPrefix(".install-") {
            hasStaleCacheEntries = true
            reclaimableBytes += uniqueRegularBytes(in: [child])
          } else if name.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
            !installed(child)
          {
            hasStaleCacheEntries = true
            reclaimableBytes += uniqueRegularBytes(in: [child])
          }
        }
      }
    }

    if (try? managedFolderExists(sets)) == true {
      for set in hexDirectories(in: sets) {
        for role in ModelRole.allCases {
          let folder = set.appendingPathComponent(role.rawValue, isDirectory: true)
          guard fm.fileExists(atPath: folder.path),
            !installedPaths.contains(folder.standardizedFileURL.path)
          else { continue }
          hasStaleCacheEntries = true
          reclaimableBytes += uniqueRegularBytes(in: [folder])
        }
      }
    }

    let importedIDs = Set(entries.filter { $0.folder != nil && $0.repository == nil }.map(\.id))
    let hasDownloadedModels =
      managedLocals.contains { $0.storage == .legacySet || !importedIDs.contains($0.id) }
      || reclaimableBytes > 0
      || hasStaleCacheEntries

    return ModelStorageSummary(
      installedBytes: installedBytes,
      reclaimableCacheBytes: reclaimableBytes,
      hasStaleCacheEntries: hasStaleCacheEntries,
      hasDownloadedModels: hasDownloadedModels)
  }

  @discardableResult
  static func cleanupUnusedCache(
    entries: [LibraryModel] = [], defaults: [LibraryModel] = [], selected: [ModelRole: String] = [:],
    library: URL = root, sets: URL = ModelLocation.root, activeSet: URL = ModelLocation.active()
  ) throws -> Int64 {
    let fm = FileManager.default
    let locals = localModels(
      entries: entries, defaults: defaults, selected: selected,
      library: library, sets: sets, activeSet: activeSet)
    let keptPaths = Set(locals.map { $0.directory.standardizedFileURL.path })
    var freedBytes: Int64 = 0

    if try managedFolderExists(library) {
      let downloads = library.appendingPathComponent(".downloads", isDirectory: true)
      if try managedFolderExists(downloads) {
        let items = try fm.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil)
        for item in items {
          if let info = fileStat(item), info.isRegularFile,
            item.lastPathComponent.hasSuffix(".part") || info.linkCount <= 1
          {
            freedBytes += info.bytes
          }
          try fm.removeItem(at: item)
        }
        try? fm.removeItem(at: downloads)
      }
      let children = try fm.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)
      for child in children {
        let name = child.lastPathComponent
        if name.hasPrefix(".install-") {
          freedBytes += uniqueRegularBytes(in: [child])
          try fm.removeItem(at: child)
        } else if name.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
          !installed(child)
        {
          freedBytes += uniqueRegularBytes(in: [child])
          try fm.removeItem(at: child)
        }
      }
    }

    if try managedFolderExists(sets) {
      for set in hexDirectories(in: sets) {
        for role in ModelRole.allCases {
          let folder = set.appendingPathComponent(role.rawValue, isDirectory: true)
          guard fm.fileExists(atPath: folder.path),
            !keptPaths.contains(folder.standardizedFileURL.path)
          else { continue }
          freedBytes += uniqueRegularBytes(in: [folder])
          try fm.removeItem(at: folder)
        }
        pruneEmptyLegacySet(set, under: sets)
      }
    }
    return freedBytes
  }

  // Only deletes app-managed downloaded models, download caches, staging directories,
  // and legacy ModelSets. User-imported models, models.json, and bundled app resources stay intact.
  @discardableResult
  static func clearDownloadedModels(
    _ models: [LibraryModel],
    library: URL = root, sets: URL = ModelLocation.root, selectionFile: URL = selection
  ) throws -> Int64 {
    let fm = FileManager.default
    let importedIDs = Set(models.filter { $0.folder != nil && $0.repository == nil }.map(\.id))
    var foldersToRemove: [URL] = []
    var clearedIDs = Set<String>()

    if try managedFolderExists(library) {
      let children = try fm.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)
      for child in children {
        let name = child.lastPathComponent
        if name == ".downloads" || name.hasPrefix(".install-") {
          foldersToRemove.append(child)
        } else if name.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
          !importedIDs.contains(name)
        {
          foldersToRemove.append(child)
          clearedIDs.insert(name)
        }
      }
    }
    if try managedFolderExists(sets) {
      for set in hexDirectories(in: sets) {
        foldersToRemove.append(set)
      }
    }
    let freedBytes = uniqueRegularBytes(in: foldersToRemove)
    for folder in foldersToRemove where fm.fileExists(atPath: folder.path) {
      try fm.removeItem(at: folder)
    }
    try removeSelectionEntries(matchingIDs: clearedIDs, from: selectionFile)
    return freedBytes
  }

  static func directory(
    _ role: ModelRole, selected: [ModelRole: String]? = nil,
    library: URL = root, activeSet: URL = ModelLocation.active()
  ) -> URL {
    let key = selected?[role] ?? selectedID(role)
    if let key { return library.appendingPathComponent(key) }
    return activeSet.appendingPathComponent(role.rawValue)
  }
  static func installed(_ folder: URL) -> Bool {
    FileManager.default.fileExists(atPath: folder.appendingPathComponent("config.json").path)
      && FileManager.default.fileExists(
        atPath: folder.appendingPathComponent("tokenizer.json").path)
      && ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).contains {
        $0.hasSuffix(".safetensors")
      }
  }
  static var ready: Bool { ModelRole.allCases.allSatisfy { installed(directory($0)) } }

  static func mtpCompanion(for writerDirectory: URL) -> URL? {
    let env = ProcessInfo.processInfo.environment
    guard env["YUJI_DISABLE_MTP"] != "1" else { return nil }
    let candidates: [URL] = {
      if let override = env["YUJI_MTP_DIR"], !override.isEmpty {
        return [URL(fileURLWithPath: override, isDirectory: true)]
      }
      return [writerDirectory.appendingPathComponent("mtp", isDirectory: true)]
    }()
    for dir in candidates {
      let config = dir.appendingPathComponent("config.json")
      guard FileManager.default.fileExists(atPath: config.path),
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains(where: {
          $0.hasSuffix(".safetensors")
        })
      else { continue }
      return dir
    }
    return nil
  }

  static func scanSnapshot(
    library: URL = root, sets: URL = ModelLocation.root,
    activeSet: URL = ModelLocation.active(), catalogFile: URL = catalog,
    selectionFile: URL = selection
  ) -> ModelStorageSnapshot {
    let fingerprint = ModelStorageFingerprint.capture(
      library: library, sets: sets, catalogFile: catalogFile, selectionFile: selectionFile)
    let defaultModels: [LibraryModel]
    var allEntries: [LibraryModel] = []
    var catalogError: String?
    do {
      defaultModels = try defaults()
      let catalogResult = settingsCatalog(builtIn: defaultModels, file: catalogFile)
      allEntries = catalogResult.entries
      catalogError = catalogResult.warning
    } catch {
      defaultModels = []
      allEntries = []
      catalogError = "无法读取模型清单。\n" + error.localizedDescription
    }

    var selected: [ModelRole: String] = [:]
    for role in ModelRole.allCases {
      selected[role] = selectedID(role, from: selectionFile)
    }

    let catalogMap = Dictionary(
      (allEntries + defaultModels).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let defaultIDs = Set(defaultModels.map(\.id))

    var models: [String: LocalModel] = [:]
    var managedSeenInodes = Set<FileIdentity>()
    var managedInstalledBytes: Int64 = 0
    var bytesByPath: [String: Int64] = [:]
    var installedPathSet = Set<String>()

    func registerInstalledFolder(_ folder: URL, storage: LocalModelStorage) -> Int64 {
      let stats = collectFileStats(in: folder)
      var perModelSeen = Set<FileIdentity>()
      var perModelBytes: Int64 = 0
      for info in stats {
        if perModelSeen.insert(info.identity).inserted {
          perModelBytes += info.bytes
        }
        if storage != .bundled, managedSeenInodes.insert(info.identity).inserted {
          managedInstalledBytes += info.bytes
        }
      }
      let stdPath = folder.standardizedFileURL.path
      bytesByPath[stdPath] = perModelBytes
      installedPathSet.insert(stdPath)
      return perModelBytes
    }

    for folder in hexDirectories(in: library) where installed(folder) {
      let id = folder.lastPathComponent
      let model = catalogMap[id]
      let catalogEntry = allEntries.first { $0.id == id }
      let bytes = registerInstalledFolder(folder, storage: .library)
      models[id] = LocalModel(
        id: id, name: model?.name ?? "本地模型 · \(id.prefix(8))", directory: folder,
        activeRole: selected.first { $0.value == id }?.key,
        roleHint: model?.role, storage: .library,
        removableModel: catalogEntry,
        isCustomCatalogEntry: catalogEntry != nil && !defaultIDs.contains(id),
        precomputedBytes: bytes)
    }

    let current = activeSet.standardizedFileURL.path
    let otherSets = hexDirectories(in: sets).filter { $0.standardizedFileURL.path != current }
    for set in [activeSet] + otherSets {
      let isCurrent = set.standardizedFileURL.path == current
      let storage: LocalModelStorage = isStrictlyInside(set, root: sets) ? .legacySet : .bundled
      for role in ModelRole.allCases {
        let folder = set.appendingPathComponent(role.rawValue, isDirectory: true)
        guard installed(folder) else { continue }
        let knownID = isCurrent ? legacyDefaultID(for: role, in: defaultModels) : nil
        let id = knownID ?? "\(set.lastPathComponent):\(role.rawValue)"
        let active = isCurrent && selected[role] == nil
        let key = models[id] == nil ? id : "\(set.lastPathComponent):\(role.rawValue)"
        let bytes = registerInstalledFolder(folder, storage: storage)
        models[key] = LocalModel(
          id: id,
          name: catalogMap[id].map { $0.name + "（旧版）" }
            ?? "旧版\(role.title)模型 · \(set.lastPathComponent.prefix(8))",
          directory: folder, activeRole: active ? role : nil,
          roleHint: role, storage: storage, removableModel: nil,
          isCustomCatalogEntry: false, precomputedBytes: bytes)
      }
    }

    let sortedLocals = models.values.sorted {
      if $0.isActive != $1.isActive { return $0.isActive }
      if $0.activeRole != $1.activeRole { return $0.activeRole == .speech }
      return $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }

    let managedLocals = sortedLocals.filter { $0.storage != .bundled }
    let installedPaths = Set(managedLocals.map { $0.directory.standardizedFileURL.path })
    let fm = FileManager.default
    var reclaimableBytes: Int64 = 0
    var hasStaleCacheEntries = false

    if (try? managedFolderExists(library)) == true {
      let downloads = library.appendingPathComponent(".downloads", isDirectory: true)
      if (try? managedFolderExists(downloads)) == true,
        let items = try? fm.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil)
      {
        for item in items {
          guard let info = fileStat(item), info.isRegularFile else { continue }
          hasStaleCacheEntries = true
          if item.lastPathComponent.hasSuffix(".part") || info.linkCount <= 1 {
            reclaimableBytes += info.bytes
          }
        }
      }
      if let children = try? fm.contentsOfDirectory(at: library, includingPropertiesForKeys: nil) {
        for child in children {
          let name = child.lastPathComponent
          if name.hasPrefix(".install-") {
            hasStaleCacheEntries = true
            reclaimableBytes += uniqueRegularBytes(in: [child])
          } else if name.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
            !installed(child)
          {
            hasStaleCacheEntries = true
            reclaimableBytes += uniqueRegularBytes(in: [child])
          }
        }
      }
    }

    if (try? managedFolderExists(sets)) == true {
      for set in hexDirectories(in: sets) {
        for role in ModelRole.allCases {
          let folder = set.appendingPathComponent(role.rawValue, isDirectory: true)
          guard fm.fileExists(atPath: folder.path),
            !installedPaths.contains(folder.standardizedFileURL.path)
          else { continue }
          hasStaleCacheEntries = true
          reclaimableBytes += uniqueRegularBytes(in: [folder])
        }
      }
    }

    let importedIDs = Set(allEntries.filter { $0.folder != nil && $0.repository == nil }.map(\.id))
    let hasDownloadedModels =
      managedLocals.contains { $0.storage == .legacySet || !importedIDs.contains($0.id) }
      || reclaimableBytes > 0
      || hasStaleCacheEntries

    let summary = ModelStorageSummary(
      installedBytes: managedInstalledBytes,
      reclaimableCacheBytes: reclaimableBytes,
      hasStaleCacheEntries: hasStaleCacheEntries,
      hasDownloadedModels: hasDownloadedModels)

    let visible = visibleEntries(
      allEntries, installedIDs: Set(sortedLocals.map(\.id)), selectedIDs: Set(selected.values))
    var activeIDs: [ModelRole: String] = [:]
    for local in sortedLocals {
      if let role = local.activeRole { activeIDs[role] = local.id }
    }

    let isReady = ModelRole.allCases.allSatisfy { role in
      let dir = directory(role, selected: selected, library: library, activeSet: activeSet)
      return installedPathSet.contains(dir.standardizedFileURL.path) || installed(dir)
    }
    let writerDir = directory(.writer, selected: selected, library: library, activeSet: activeSet)
    let writerBytes = bytesByPath[writerDir.standardizedFileURL.path] ?? installedBytes(in: writerDir)

    return ModelStorageSnapshot(
      defaultModels: defaultModels,
      allEntries: allEntries,
      catalogError: catalogError,
      selected: selected,
      localModels: sortedLocals,
      visibleEntries: visible,
      storageSummary: summary,
      activeIDs: activeIDs,
      ready: isReady,
      activeWriterBytes: writerBytes,
      fingerprint: fingerprint)
  }
}

struct ModelStorageFingerprint: Equatable, Sendable {
  struct StatStamp: Equatable, Sendable {
    let exists: Bool
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64

    static func capture(_ url: URL) -> StatStamp {
      var st = stat()
      guard lstat(url.path, &st) == 0 else {
        return StatStamp(exists: false, mtimeSec: 0, mtimeNsec: 0, size: 0)
      }
      return StatStamp(
        exists: true,
        mtimeSec: Int(st.st_mtimespec.tv_sec),
        mtimeNsec: Int(st.st_mtimespec.tv_nsec),
        size: Int64(st.st_size))
    }
  }

  let library: StatStamp
  let sets: StatStamp
  let catalog: StatStamp
  let selection: StatStamp

  static func capture(
    library: URL = ModelLibrary.root,
    sets: URL = ModelLocation.root,
    catalogFile: URL = ModelLibrary.catalog,
    selectionFile: URL = ModelLibrary.selection
  ) -> ModelStorageFingerprint {
    ModelStorageFingerprint(
      library: .capture(library),
      sets: .capture(sets),
      catalog: .capture(catalogFile),
      selection: .capture(selectionFile))
  }
}

struct ModelStorageSnapshot: Sendable {
  let defaultModels: [LibraryModel]
  let allEntries: [LibraryModel]
  let catalogError: String?
  let selected: [ModelRole: String]
  let localModels: [LocalModel]
  let visibleEntries: [LibraryModel]
  let storageSummary: ModelStorageSummary
  let activeIDs: [ModelRole: String]
  let ready: Bool
  let activeWriterBytes: Int64
  let fingerprint: ModelStorageFingerprint
}

@MainActor final class ModelStorageCache: ObservableObject {
  static let shared = ModelStorageCache()

  @Published private(set) var snapshot: ModelStorageSnapshot?
  private var inFlightTask: Task<ModelStorageSnapshot, Never>?
  private var generation: UInt64 = 0

  var ready: Bool { snapshot?.ready ?? ModelLibrary.ready }
  var activeWriterBytes: Int64 {
    snapshot?.activeWriterBytes ?? ModelLibrary.installedBytes(in: ModelLibrary.directory(.writer))
  }

  func ensureLoaded(force: Bool = false) {
    if !force, let snap = snapshot, snap.fingerprint == ModelStorageFingerprint.capture() {
      return
    }
    if inFlightTask != nil, !force { return }
    _ = startScan(force: force)
  }

  @discardableResult
  func refreshNow(force: Bool = true) async -> ModelStorageSnapshot {
    if !force, let snap = snapshot, snap.fingerprint == ModelStorageFingerprint.capture() {
      return snap
    }
    if let existing = inFlightTask, !force {
      return await existing.value
    }
    let task = startScan(force: force)
    return await task.value
  }

  func waitForIdle() async {
    while let task = inFlightTask {
      _ = await task.value
    }
  }

  func invalidateAndRefresh() {
    generation &+= 1
    _ = startScan(force: true)
  }

  private func startScan(force: Bool) -> Task<ModelStorageSnapshot, Never> {
    if force { generation &+= 1 }
    let expectedGen = generation
    let task = Task<ModelStorageSnapshot, Never> { [weak self] in
      let scanned = await Task.detached(priority: .utility) {
        ModelLibrary.scanSnapshot()
      }.value
      if let self, self.generation == expectedGen {
        self.snapshot = scanned
        self.inFlightTask = nil
      }
      return scanned
    }
    inFlightTask = task
    return task
  }
}

private struct HubSnapshot: Decodable {
  struct File: Decodable {
    struct LFS: Decodable { let sha256: String }
    let rfilename: String
    let size: Int64?
    let blobId: String?
    let lfs: LFS?
  }
  let sha: String
  let siblings: [File]
}

struct ModelAsset {
  let name: String
  let bytes: Int64
  let digest: String
  let url: URL

  func matches(_ file: URL) throws -> Bool {
    guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      Int64(size) == bytes
    else { return false }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var sha = SHA256()
    var git = Insecure.SHA1()
    if digest.count == 40 { git.update(data: Data("blob \(bytes)\0".utf8)) }
    while let data = try handle.read(upToCount: 2 << 20), !data.isEmpty {
      try Task.checkCancellation()
      if digest.count == 40 { git.update(data: data) } else { sha.update(data: data) }
    }
    let actual = digest.count == 40 ? Array(git.finalize()) : Array(sha.finalize())
    return actual.map { String(format: "%02x", $0) }.joined() == digest
  }
}

actor ModelInstaller {
  private static let network: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.httpShouldSetCookies = false
    config.timeoutIntervalForRequest = 30
    return URLSession(configuration: config)
  }()

  private let fm = FileManager.default

  private func checkDownload(_ response: URLResponse) throws {
    let http = response as? HTTPURLResponse
    if let http, http.statusCode == 429 { throw DownloadRateLimit(http) }
    let code = http?.statusCode
    if let code, (500..<600).contains(code) { throw URLError(.resourceUnavailable) }
    if [401, 403, 404, 410].contains(code) {
      throw VoiceError("Hugging Face 无法提供这个文件。请检查仓库是否公开、提交编号是否正确，或导入本地模型文件夹。")
    }
    guard code == 200, response.url?.scheme == "https"
    else { throw VoiceError("模型下载失败，请检查网络后重试。") }
  }

  private func copy(_ source: URL, to destination: URL) throws {
    if clonefile(source.path, destination.path, 0) != 0 {
      try fm.copyItem(at: source, to: destination)
    }
  }

  private func supported(_ name: String) -> Bool {
    guard !name.contains("/") else { return false }
    return [
      "config.json", "generation_config.json", "preprocessor_config.json", "tokenizer.json",
      "tokenizer_config.json", "special_tokens_map.json", "added_tokens.json", "vocab.json",
      "merges.txt", "chat_template.json", "chat_template.jinja", "model.safetensors.index.json",
    ].contains(name)
      || name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*\.safetensors$"#, options: .regularExpression) != nil
  }

  func resolveHuggingFaceModel(repository: String) async throws -> (revision: String, downloadBytes: Int64) {
    let repo = repository.trimmingCharacters(in: .whitespacesAndNewlines)
    guard repo.range(
      of: #"^[A-Za-z0-9_-][A-Za-z0-9._-]*/[A-Za-z0-9_-][A-Za-z0-9._-]*$"#,
      options: .regularExpression) != nil,
      let api = URL(string: "https://huggingface.co/api/models/\(repo)?blobs=true")
    else { throw VoiceError("请填写有效的公开仓库名，例如 mlx-community/Qwen3-14B-4bit。") }
    let (data, response) = try await Self.network.data(from: api)
    try checkDownload(response)
    let snapshot = try JSONDecoder().decode(HubSnapshot.self, from: data)
    guard snapshot.sha.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) != nil else {
      throw VoiceError("未能从 Hugging Face 获取有效的提交编号。")
    }
    let files = snapshot.siblings.filter { supported($0.rfilename) }
    guard files.contains(where: { $0.rfilename == "config.json" }),
      files.contains(where: { $0.rfilename.hasSuffix(".safetensors") })
    else { throw VoiceError("仓库根目录需要 config.json 和 MLX safetensors 权重。") }
    let totalBytes = files.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
    return (snapshot.sha, totalBytes)
  }

  private func assets(_ model: LibraryModel) async throws -> [ModelAsset] {
    guard let repo = model.repository, let version = model.revision else {
      throw VoiceError("缺少仓库信息。")
    }
    let base = URL(string: "https://huggingface.co/\(repo)/resolve/\(version)/")!
    let inventory = try ModelInventory.read(Data(contentsOf: ModelLibrary.resource("YujiModels")))
    let pinned = inventory.files.filter {
      $0.path.hasPrefix(model.role.rawValue + "/") && $0.url != nil
    }
    if !pinned.isEmpty,
      pinned.allSatisfy({ $0.url?.absoluteString.hasPrefix(base.absoluteString) == true })
    {
      return pinned.compactMap { file in
        guard let url = file.url else { return nil }
        return ModelAsset(
          name: url.lastPathComponent, bytes: file.bytes, digest: file.sha256, url: url)
      }
    }
    let api = URL(
      string: "https://huggingface.co/api/models/\(repo)/revision/\(version)?blobs=true")!
    let (data, response) = try await Self.network.data(from: api)
    try checkDownload(response)
    let snapshot = try JSONDecoder().decode(HubSnapshot.self, from: data)
    guard snapshot.sha == version else { throw VoiceError("仓库返回的版本与清单不一致。") }

    return try snapshot.siblings.filter { supported($0.rfilename) }.map { file in
      guard let bytes = file.size, let hash = file.lfs?.sha256 ?? file.blobId,
        hash.range(of: #"^([a-f0-9]{40}|[a-f0-9]{64})$"#, options: .regularExpression) != nil
      else { throw VoiceError("仓库缺少文件大小或校验信息。") }
      return ModelAsset(
        name: file.rfilename, bytes: bytes, digest: hash,
        url: base.appendingPathComponent(file.rfilename))
    }
  }

  func install(
    _ model: LibraryModel, status: @escaping @MainActor (String, Double?) -> Void
  ) async throws {
    try model.validate()
    if ModelLibrary.installed(model.location) { return }
    let root = ModelLibrary.root
    let stage = root.appendingPathComponent(".install-" + UUID().uuidString)
    try fm.createDirectory(at: stage, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: stage) }
    var linkedDownloads: [URL] = []
    let parts = root.appendingPathComponent(".downloads", isDirectory: true)
    if let path = model.folder {
      let folder = URL(fileURLWithPath: path)
      try await model.role.checkConfig(in: folder)
      let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
      for file in files where supported(file.lastPathComponent) {
        try Task.checkCancellation()
        try copy(
          file.resolvingSymlinksInPath(), to: stage.appendingPathComponent(file.lastPathComponent))
      }
    } else {
      let files = try await assets(model)
      guard files.contains(where: { $0.name == "config.json" }),
        files.contains(where: { $0.name.hasSuffix(".safetensors") })
      else { throw VoiceError("仓库根目录需要 config.json 和 MLX safetensors 权重。") }
      try fm.createDirectory(at: parts, withIntermediateDirectories: true)
      let legacy = ModelLocation.active().appendingPathComponent(model.role.rawValue)
      func priority(_ name: String) -> Int {
        if name == "config.json" { return 0 }
        return name.hasSuffix(".safetensors") ? 2 : 1
      }
      let ordered = files.sorted { (priority($0.name), $0.name) < (priority($1.name), $1.name) }
      let totalBytes = ordered.reduce(Int64(0)) { $0 + $1.bytes }
      let shardNames = ordered.map(\.name).filter { $0.hasSuffix(".safetensors") }
      let shardCount = shardNames.count
      var completedBytes: Int64 = 0
      for file in ordered {
        try Task.checkCancellation()
        if file.name == shardNames.first {
          if model.role == .writer { try ModelProbe.validateWriterTokenizer(in: stage) }
          else { try SpeechTokenizer.prepare(in: stage) }
        }
        let destination = stage.appendingPathComponent(file.name)
        let saved = parts.appendingPathComponent(file.digest)
        let old = legacy.appendingPathComponent(file.name)
        if try file.matches(old) {
          try copy(old, to: destination)
        } else {
          if try !file.matches(saved) {
            let sizeText = ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file)
            let detail: String
            if shardCount > 1, let idx = shardNames.firstIndex(of: file.name) {
              detail = "分片 \(idx + 1)/\(shardCount)，\(sizeText)"
            } else {
              detail = sizeText
            }
            let label = "\(model.name) · \(file.name)（\(detail)）"
            let partial = parts.appendingPathComponent(file.digest + ".part")
            let baseCompleted = completedBytes
            let download = ResumableDownload(
              name: file.name, label: label, url: file.url, expected: file.bytes,
              partial: partial, verify: { try file.matches($0) },
              report: { update in
                let overall: Double?
                if totalBytes > 0, let fraction = update.fraction {
                  let current = baseCompleted + Int64((fraction * Double(file.bytes)).rounded())
                  overall = min(1, Double(current) / Double(totalBytes))
                } else {
                  overall = update.fraction
                }
                status(update.message, overall)
              })
            try await download.start()
            // Publish complete files only. Other app instances may finish the same file first.
            if rename(partial.path, saved.path) != 0 {
              throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
          }
          try fm.linkItem(at: saved, to: destination)
          linkedDownloads.append(saved)
        }
        completedBytes += file.bytes
        if totalBytes > 0 {
          let overall = min(1, Double(completedBytes) / Double(totalBytes))
          await status(
            "\(model.name) · 已准备 \(ByteCountFormatter.string(fromByteCount: completedBytes, countStyle: .file))",
            overall)
        }
        if file.name == "config.json" { try await model.role.checkConfig(in: stage) }
      }
    }
    try await model.role.checkConfig(in: stage)
    if model.role == .speech { try SpeechTokenizer.prepare(in: stage) }
    guard ModelLibrary.installed(stage) else { throw VoiceError("模型缺少分词器或权重文件。") }
    await status("正在试运行 " + model.name, nil)
    try await ModelProbe.run(model.role, folder: stage)
    try Task.checkCancellation()
    do { try fm.moveItem(at: stage, to: model.location) } catch {
      if ModelLibrary.installed(model.location) {
        Self.unlinkCommittedDownloads(linkedDownloads, in: parts, fm: fm)
        return
      }
      // Repair an incomplete installation only after the replacement has passed the probe.
      guard fm.fileExists(atPath: model.location.path),
        renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, model.location.path, UInt32(RENAME_SWAP)) == 0
      else { throw error }
    }
    // Release the staging hard links in .downloads once committed so removing the model frees 100% disk space.
    Self.unlinkCommittedDownloads(linkedDownloads, in: parts, fm: fm)
    if model.role == .writer,
      let repo = model.repository,
      repo == "mlx-community/Qwen3.5-9B-4bit"
    {
      await installMTPCompanionIfPossible(to: model.location.appendingPathComponent("mtp", isDirectory: true))
    }
  }

  private func installMTPCompanionIfPossible(to destination: URL) async {
    guard !fm.fileExists(atPath: destination.appendingPathComponent("model.safetensors").path) else {
      return
    }
    let stage = destination.deletingLastPathComponent().appendingPathComponent(".mtp-" + UUID().uuidString)
    defer { try? fm.removeItem(at: stage) }
    do {
      try fm.createDirectory(at: stage, withIntermediateDirectories: true)
      let companionRepo = "mlx-community/Qwen3.5-9B-MTP-4bit"
      let rev = "222dfd2c23fc9518d7b817e4f8e0cb0571787489"
      let base = URL(string: "https://huggingface.co/\(companionRepo)/resolve/\(rev)/")!
      for file in ["config.json", "model.safetensors.index.json", "model.safetensors"] {
        try Task.checkCancellation()
        let (tmpURL, response) = try await Self.network.download(from: base.appendingPathComponent(file))
        try checkDownload(response)
        let target = stage.appendingPathComponent(file)
        if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: target) }
        try fm.moveItem(at: tmpURL, to: target)
      }
      if fm.fileExists(atPath: destination.path) { try? fm.removeItem(at: destination) }
      try fm.moveItem(at: stage, to: destination)
    } catch {
      // Best-effort acceleration companion; base Writer works identically without it.
    }
  }

  private static func unlinkCommittedDownloads(_ files: [URL], in downloads: URL, fm: FileManager) {
    for saved in files {
      try? fm.removeItem(at: saved)
    }
    if let remaining = try? fm.contentsOfDirectory(atPath: downloads.path), remaining.isEmpty {
      try? fm.removeItem(at: downloads)
    }
  }
}
