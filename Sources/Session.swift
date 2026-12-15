import AVFoundation
import AppKit
import SwiftUI

private let traceControls = ProcessInfo.processInfo.environment["YUJI_TEST_CONTROLS"] == "1"
private func traceControl(_ text: String) { if traceControls { fputs(text + "\n", stderr) } }
private enum CapturePurpose {
  case voice(VoiceMode, Vocabulary)
  case files([TaskFile])
  case rewrite(RewriteSelection)
  case compose(caret: EditTarget?, clipboardVersion: Int)
  case practice
}

@MainActor private final class Capture {
  let id = UUID(), stream = AudioStream(), app: String
  let purpose: CapturePurpose
  let origin: NSRunningApplication?
  let languageMemory: String
  let profileASRTerms: [String]
  var recognitionContextTask: Task<String, Never>?
  lazy var recognitionTerms: Task<[String], Never> = {
    switch purpose {
    case .voice(_, let vocab):
      let contextTask = self.recognitionContextTask
      return Task.detached(priority: .userInitiated) { [app, contextTask] in
        let context = await contextTask?.value ?? ""
        return vocab.recognitionTerms(app: app, context: context)
      }
    case .rewrite, .compose:
      let terms = profileASRTerms
      return Task { terms }
    case .files, .practice:
      return Task { [] }
    }
  }()
  var segments: [Task<Void, Error>] = []
  var parts: [Transcript] = []

  func cancel() {
    recognitionContextTask?.cancel()
    for segment in segments { segment.cancel() }
  }

  init(
    _ purpose: CapturePurpose,
    origin: NSRunningApplication?,
    languageMemory: String = "",
    profileASRTerms: [String] = []
  ) {
    self.purpose = purpose
    self.origin = origin
    self.app = origin?.bundleIdentifier ?? ""
    self.languageMemory = languageMemory
    self.profileASRTerms = profileASRTerms
  }
}

enum VoicePracticeState: Equatable {
  case idle, recording, processing, result(String), failed(String)
}

@MainActor final class VoiceApp: NSObject, NSApplicationDelegate, NSMenuDelegate, ObservableObject {
  let speech = SpeechEngine(), writer = Writer(), keys = Hotkeys(), mic = Microphone()
  private(set) lazy var lexicon = Lexicon()
  private(set) lazy var clipboard = ClipboardManager()
  private(set) lazy var languageMemory = makeLanguageMemory()
  lazy var clipboardPanel = ClipboardPanelController(manager: clipboard)
  lazy var overlay = VoiceOverlay()
  private lazy var filePanel: FileTaskPanel = {
    let panel = FileTaskPanel()
    overlay.willShow = { [weak panel] frame in panel?.avoidOverlap(with: frame) }
    return panel
  }()
  lazy var ui = Windows(owner: self)
  let modelSettings = ModelSettings()
  lazy var updates = AppUpdates(owner: self)
  private var status: NSStatusItem!, meter: Timer?, speechSleepJob: Timer?, writerSleepJob: Timer?, permissionTimer: Timer?
  private var sleepObserver: NSObjectProtocol?
  private var warmTask: Task<Void, Never>?
  private var writerReleaseTask: Task<Void, Never>?
  private var speechReleaseTask: Task<Void, Never>?
  private var active: Capture?, working: UUID?
  private var finishingCapture: Capture?
  private var selectionTask: Task<Void, Never>?
  private var renderTask: Task<Void, Never>?
  private let edits = CorrectionTracker()
  private var keysInstalled = false
  @Published private(set) var microphoneAllowed = false
  @Published private(set) var accessibilityAllowed = false
  @Published var permissionsReady = false
  private var statusVoiceItems: [NSMenuItem] = []
  private var statusClipboardItem: NSMenuItem?
  private var statusStateItem: NSMenuItem?
  private(set) var settingsPreview = false
  @Published private(set) var voicePractice: VoicePracticeState = .idle
  static let voicePracticeSample = "把设计稿发给我，今天下班前要。"
  private var statusUpdateItem: NSMenuItem?
  var isUpdateSessionActive = false
  var busy: Bool { modelSettings.running || selectionTask != nil || active != nil || working != nil }
  func applicationDidFinishLaunching(_ notification: Notification) {
    // Connecting the correction callback below creates the vocabulary database.
    let defaults = UserDefaults.standard
    let firstLaunch = !defaults.bool(forKey: "hasLaunched")
      && !defaults.bool(forKey: "onboardingCompleted")
      && !FileManager.default.fileExists(atPath: Lexicon.storageURL.path)
    // An update from an older version can leave a temporary draft pasteboard.
    if let name = UserDefaults.standard.string(forKey: "updateDraftHandoff") {
      if name.hasPrefix("local.yuji.upgrade.") { NSPasteboard(name: .init(name)).releaseGlobally() }
      UserDefaults.standard.removeObject(forKey: "updateDraftHandoff")
    }
    let hasCustomMenuIcon = installStatusMenu()
    ScriptPackageManager.shared.onDownload = { [weak self] name, fraction in
      guard let self else { return }
      filePanel.packageDownload(name: name, fraction: fraction)
      if overlay.panel.isVisible && filePanel.running == nil {
        filePanel.avoidOverlap(with: overlay.panel.frame)
      }
    }
    ScriptPackageManager.shared.onDownloadEnd = { [weak self] in self?.filePanel.packageDownloadEnded() }
    ClipboardTransaction.onIgnoreChangeCount = { [weak clipboard] count in
      clipboard?.ignoreChangeCount(count)
    }
    ClipboardTransaction.onSuppressChanged = { [weak clipboard] suppressed, count in
      clipboard?.setSuppressed(suppressed, currentChangeCount: count)
    }
    lexicon.onCorrection = { [weak clipboard] recordID, corrected in
      clipboard?.updateVoiceEntryAsync(recognitionID: recordID, text: corrected)
    }
    clipboard.onNotice = { [weak self] message, notice in
      let style: VoiceNotice = switch notice {
      case .copied: .clipboard
      case .changed: .warning
      case .failed: .failure
      }
      guard let self, active == nil, working == nil else { return }
      overlay.showNotice(message, style: style)
    }
    clipboard.startMonitoring()
    keys.toggle = { [weak self] action in self?.trigger(action) }
    keys.cancel = { [weak self] in
      guard let self else { return false }
      // Use the panel's window-local Escape handling, including IME composition.
      if self.clipboardPanel.isVisible { return false }
      guard self.busy, !self.modelSettings.running else { return false }
      self.cancel()
      return true
    }
    overlay.bar.cancel = { [weak self] in self?.cancel() }
    overlay.bar.finish = { [weak self] in self?.finish() }
    checkPermissions()
    if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--launch-check" {
      let data = try? JSONSerialization.data(withJSONObject: [
        "keys": keysInstalled, "mic": AVCaptureDevice.authorizationStatus(for: .audio).rawValue,
        "pid": ProcessInfo.processInfo.processIdentifier,
        "customMenuIcon": hasCustomMenuIcon,
      ])
      try? data?.write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: .atomic)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { NSApp.terminate(nil) }
      return
    }
    if CommandLine.arguments.contains("--check-for-updates") {
      DispatchQueue.main.async { self.checkForUpdates() }
    } else {
      defaults.set(true, forKey: "hasLaunched")
      if firstLaunch {
        ui.onboarding()
      } else if !ModelLibrary.ready {
        ui.settings(.models)
      } else if !permissionsReady {
        ui.settings(.permissions)
      }
    }
    if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { mic.prepare() }
    permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.checkPermissions() }
    }
    ModelStorageCache.shared.ensureLoaded(force: true)
    languageMemory.startHeartbeat()
    sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.languageMemory.preempt() }
    }
    Task {
      await Task.yield()
      if !busy { warm() }
    }
  }

  static func summarizeLanguageMemory(
    using writer: Writer,
    payload: String,
    instructions: String,
    shouldEagerWarmWriter: @escaping @MainActor @Sendable () -> Bool,
    isIdle: @escaping @MainActor @Sendable () -> Bool
  ) async throws -> String {
    let wasLoaded = await writer.isLoaded
    let releaseIfStillIdle: @MainActor () async -> Void = {
      guard !wasLoaded, !shouldEagerWarmWriter(), isIdle(), !Task.isCancelled else { return }
      await writer.releaseModels { @MainActor in
        !shouldEagerWarmWriter() && isIdle()
      }
    }
    do {
      let result = try await writer.summarizeLanguageMemory(payload, instructions: instructions)
      await releaseIfStillIdle()
      return result
    } catch {
      await releaseIfStillIdle()
      throw error
    }
  }

  private func makeLanguageMemory() -> LanguageMemoryManager {
    LanguageMemoryManager(
      entriesProvider: { [weak self] in self?.clipboard.store.entries ?? [] },
      canRunAutomatically: { [weak self] in
        guard let self else { return false }
        return !self.busy && self.warmTask == nil && !self.updates.relaunching
          && !self.settingsPreview && ModelStorageCache.shared.ready
      },
      canRunManually: { [weak self] in
        guard let self else { return false }
        return !self.busy && !self.updates.relaunching && !self.settingsPreview && ModelStorageCache.shared.ready
      },
      summarize: { [weak self] payload, instructions in
        guard let self else { throw CancellationError() }
        return try await Self.summarizeLanguageMemory(
          using: self.writer,
          payload: payload,
          instructions: instructions,
          shouldEagerWarmWriter: { [weak self] in self?.shouldEagerWarmWriter ?? true },
          isIdle: { [weak self] in
            guard let self else { return false }
            return !self.busy && self.warmTask == nil
          }
        )
      },
      onRunFinished: { [weak self] in
        guard let self, !self.busy else { return }
        self.scheduleWriterIdle()
      }
    )
  }
  @discardableResult
  private func installStatusMenu() -> Bool {
    status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menuIcon = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "svg")
      .flatMap { NSImage(contentsOf: $0) }
    menuIcon?.size = NSSize(width: 18, height: 18)
    menuIcon?.isTemplate = true
    menuIcon?.accessibilityDescription = "语记"
    status.button?.image =
      menuIcon ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "语记")
    status.button?.toolTip = "语记 · 本地语音输入"
    let menu = NSMenu()
    @discardableResult func item(_ title: String, _ action: Selector) -> NSMenuItem {
      let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
      i.target = self
      menu.addItem(i)
      return i
    }
    let stateItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    stateItem.isHidden = true
    stateItem.isEnabled = false
    menu.addItem(stateItem)
    statusStateItem = stateItem
    statusVoiceItems = [
      item("开始听写", #selector(menuDictate)),
      item("中英互译", #selector(menuTranslate)),
      item("语音指令", #selector(menuRewrite)),
    ]
    menu.addItem(.separator())
    statusClipboardItem = item("剪贴板历史", #selector(menuClipboard))
    menu.addItem(.separator())
    item("设置…", #selector(showSettings))
    statusUpdateItem = item("检查更新…", #selector(checkForUpdates))
    item("退出语记", #selector(quit))
    menu.autoenablesItems = false
    menu.delegate = self
    keys.bindingsChanged = { [weak self] in self?.refreshStatusMenu() }
    refreshStatusMenu()
    status.menu = menu
    return menuIcon != nil && status.button?.image?.isTemplate == true
  }

  // Local UX fixture. Do not run app launch hooks, intercept global keys,
  // record a microphone, or read the user's real clipboard history.
  func previewSettings(_ pane: SettingsPane) {
    settingsPreview = true
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("yuji-settings-preview-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let suite = "local.yuji.settings.preview.\(UUID().uuidString)"
    let previewDefaults = UserDefaults(suiteName: suite) ?? .standard
    clipboard = ClipboardManager(databaseURL: directory.appendingPathComponent("Clipboard.sqlite"),
      board: .withUniqueName(), defaults: previewDefaults)
    languageMemory = LanguageMemoryManager(
      storageURL: directory.appendingPathComponent("LanguageMemory.json"),
      defaults: previewDefaults,
      entriesProvider: { [weak self] in self?.clipboard.store.entries ?? [] },
      canRunAutomatically: { false },
      canRunManually: { false },
      summarize: { _, _ in throw CancellationError() }
    )
    installStatusMenu()
    let menuBar = NSMenu()
    let appMenu = NSMenu()
    menuBar.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu
    appMenu.addItem(withTitle: "关闭设置预览", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let qaMenu = NSMenu(title: "预览")
    menuBar.addItem(withTitle: "预览", action: nil, keyEquivalent: "").submenu = qaMenu
    let item = qaMenu.addItem(withTitle: "打开语记菜单", action: #selector(openStatusPreview), keyEquivalent: "")
    item.target = self
    NSApp.mainMenu = menuBar
    ui.settings(pane)
  }

  @objc private func openStatusPreview() {
    guard settingsPreview, let view = NSApp.keyWindow?.contentView else { return }
    refreshStatusMenu()
    status.menu?.popUp(positioning: nil, at: NSPoint(x: view.bounds.midX, y: view.bounds.midY), in: view)
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    guard menu === status?.menu else { return }
    refreshStatusMenu()
  }

  private func refreshStatusMenu() {
    guard statusVoiceItems.count == 3 else { return }
    let bindings = keys.bindings
    let recording = active != nil
    let canStart = !busy && !updates.relaunching
    let message: String? = if updates.relaunching { "正在重启" }
      else if recording { "正在录音" }
      else if modelSettings.operation == .preparing { "正在准备模型" }
      else if modelSettings.operation == .removing { "正在管理模型存储" }
      else if working != nil { "正在处理" }
      else if selectionTask != nil { "正在获取选区" }
      else { nil }
    statusStateItem?.title = message ?? ""
    statusStateItem?.isHidden = message == nil
    let rows: [StatusMenuLayout.Row] = [
      .init(title: recording ? "完成录音" : "开始听写", shortcut: recording ? nil : bindings.dictate.menuTitle),
      .init(title: "中英互译", shortcut: bindings.translate.menuTitle),
      .init(title: "语音指令", shortcut: bindings.rewrite?.menuTitle),
      .init(title: "剪贴板历史", shortcut: bindings.clipboard?.menuTitle),
    ]
    let plainTitles = [message, "设置…", "检查更新…", "退出语记"].compactMap { $0 }
    StatusMenuLayout.apply(
      rows: rows,
      to: statusVoiceItems.map(Optional.some) + [statusClipboardItem],
      plainTitles: plainTitles
    )
    statusVoiceItems[0].isEnabled = (recording || canStart) && !updates.relaunching
    for item in statusVoiceItems.dropFirst() { item.isEnabled = canStart }
    statusClipboardItem?.isEnabled = !updates.relaunching
    statusUpdateItem?.isEnabled = canStart
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    edits.finish()
    languageMemory.stop()
    if let sleepObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
      self.sleepObserver = nil
    }
    clipboard.stopMonitoring()
    clipboardPanel.close(restoreFocus: false)
    cancelIdleReleaseJobs()
    selectionTask?.cancel()
    renderTask?.cancel()
    cancelCapture()
    return .terminateNow
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if sender.activationPolicy() == .regular {
      if isUpdateSessionActive && !ui.isSettingsVisible {
        updates.focusIfInProgress()
      } else {
        ui.settings()
      }
      return false
    }
    if !flag { ui.settings(ModelLibrary.ready ? .permissions : .models) }
    return true
  }
  func checkPermissions() {
    let trusted = AXIsProcessTrusted()
    if !trusted { keys.uninstall() }
    let keyStatus = trusted && keys.install()
    keysInstalled = keyStatus
    if traceControls && keyStatus != permissionsReady {
      traceControl(
        "shortcut ready: \(keyStatus) mic: \(AVCaptureDevice.authorizationStatus(for:.audio).rawValue)"
      )
    }
    let micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    if micAllowed != microphoneAllowed { microphoneAllowed = micAllowed }
    if trusted != accessibilityAllowed { accessibilityAllowed = trusted }
    let ready = keyStatus && micAllowed
    if ready != permissionsReady { permissionsReady = ready }
  }
  func allowMic() {
    let state = AVCaptureDevice.authorizationStatus(for: .audio)
    if state == .notDetermined {
      AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
        DispatchQueue.main.async { self?.checkPermissions() }
      }
    } else if state != .authorized {
      NSWorkspace.shared.open(
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }
  }
  func allowAX() {
    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    NSWorkspace.shared.open(
      URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
  }
  func prepareForModelRemoval(role: ModelRole? = nil) async {
    cancelIdleReleaseJobs()
    let pending = warmTask
    warmTask = nil
    pending?.cancel()
    await pending?.value
    if role == nil || role == .writer {
      await languageMemory.cancelAndWait()
    }
    if role == nil || role == .speech {
      await speech.releaseModels()
    }
    if role == nil || role == .writer {
      await writer.releaseModels()
    }
  }
  private var shouldEagerWarmWriter: Bool {
    MemoryProfile.shared.shouldEagerWarmWriter(
      modelBytes: ModelStorageCache.shared.activeWriterBytes)
  }
  func modelsDidChange() {
    ModelStorageCache.shared.invalidateAndRefresh()
    warm()
    if !permissionsReady { ui.settings(.permissions) }
  }
  private func warm() {
    guard ModelStorageCache.shared.ready else { return }
    cancelIdleReleaseJobs()
    warmTask?.cancel()
    let warmWriter = shouldEagerWarmWriter
    warmTask = Task {
      try? await speech.warm()
      if !Task.isCancelled && warmWriter {
        try? await writer.warm()
      }
      if !Task.isCancelled {
        warmTask = nil
        if active == nil && working == nil { scheduleIdle() }
      }
    }
  }
  private func cancelIdleReleaseJobs() {
    speechSleepJob?.invalidate()
    speechSleepJob = nil
    writerSleepJob?.invalidate()
    writerSleepJob = nil
    speechReleaseTask?.cancel()
    speechReleaseTask = nil
    writerReleaseTask?.cancel()
    writerReleaseTask = nil
  }
  private func scheduleWriterIdle() {
    writerSleepJob?.invalidate()
    writerReleaseTask?.cancel()
    writerReleaseTask = nil
    let profile = MemoryProfile.shared
    writerSleepJob = Timer.scheduledTimer(withTimeInterval: profile.writerIdleSeconds, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, !self.busy, self.warmTask == nil, !self.languageMemory.isSummarizing else { return }
        let writer = self.writer
        self.writerReleaseTask?.cancel()
        self.writerReleaseTask = Task { [weak self] in
          await writer.releaseModels { @MainActor [weak self] in
            guard let self else { return false }
            return !self.busy && self.warmTask == nil && !self.languageMemory.isSummarizing
          }
        }
      }
    }
  }
  private func scheduleIdle(includeLanguageMemory: Bool = true) {
    updates.resumeIfIdle()
    speechSleepJob?.invalidate()
    speechReleaseTask?.cancel()
    speechReleaseTask = nil
    scheduleWriterIdle()
    let profile = MemoryProfile.shared
    speechSleepJob = Timer.scheduledTimer(withTimeInterval: profile.speechIdleSeconds, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, !self.busy, self.warmTask == nil else { return }
        let speech = self.speech
        self.speechReleaseTask?.cancel()
        self.speechReleaseTask = Task { [weak self] in
          await speech.releaseModels { @MainActor [weak self] in
            guard let self else { return false }
            return !self.busy && self.warmTask == nil
          }
        }
      }
    }
    if includeLanguageMemory {
      languageMemory.scheduleIdleCheck()
    }
  }
  @objc func showSettings() { ui.settings() }
  @objc func menuDictate() { toggle(.dictate) }
  @objc func menuTranslate() { toggle(.translate) }
  @objc func menuRewrite() { toggle(.rewrite) }
  @objc func menuClipboard() { clipboardPanel.toggle() }
  func finishEdits() { edits.finish() }
  @objc func checkForUpdates() { updates.check() }
  @objc func quit() { NSApp.terminate(nil) }
  func toggle(_ mode: VoiceMode) { trigger(.voice(mode)) }

  private func trigger(_ action: ShortcutAction) {
    guard !updates.relaunching else { return }
    if case .clipboard = action {
      clipboardPanel.toggle()
      return
    }
    if case .voice(let mode) = action { traceControl("toggle " + mode.rawValue) }
    if active != nil {
      finish()
      return
    }
    guard !busy else { return }
    languageMemory.preempt()
    let origin = NSWorkspace.shared.frontmostApplication
    guard ModelStorageCache.shared.ready else { ui.settings(.models); return }
    switch action {
    case .voice(let mode) where mode != .rewrite:
      if requireMicrophone() {
        let vocab = lexicon.snapshot(
          app: origin?.bundleIdentifier ?? "",
          profileTerms: languageMemory.asrTerms,
          profileMemory: languageMemory.styleMemory,
          profileDomains: languageMemory.domainMemory)
        startCapture(.voice(mode, vocab), in: origin)
      }
    case .voice:
      guard requireMicrophone(), requireAccessibility() else { return }
      if origin?.bundleIdentifier == "com.apple.finder" {
        prepareFiles(in: origin)
      } else {
        prepareVoiceCommand(in: origin)
      }
    case .clipboard:
      break
    }
  }

  private func prepareFiles(in origin: NSRunningApplication?) {
    selectionTask = Task { [weak self] in
      let selection = await FinderSelection.capture(in: origin)
      guard let self, !Task.isCancelled else { return }
      switch selection {
      case .files(let paths):
        let files = await FileBatch.snapshot(paths)
        guard !Task.isCancelled else { return }
        selectionTask = nil
        guard !files.isEmpty, NSWorkspace.shared.frontmostApplication == origin else {
          show(message: "Finder 选区已变化，请重新选择文件")
          return
        }
        startCapture(.files(files), in: origin)
      case .unavailable(let reason):
        selectionTask = nil
        show(message: reason)
      case nil:
        selectionTask = nil
        prepareVoiceCommand(in: origin)
      }
    }
  }

  private func prepareVoiceCommand(in origin: NSRunningApplication?) {
    selectionTask = Task {
      let caret = EditTarget.capture(in: origin)
      let selection: RewriteSelection?
      if let origin { selection = try? await EditTarget.captureSelection(in: origin) }
      else { selection = nil }
      guard !Task.isCancelled else { return }
      selectionTask = nil
      guard NSWorkspace.shared.frontmostApplication == origin else {
        show(message: "选区已变化，请重新选择")
        return
      }
      if let selection {
        startCapture(.rewrite(selection), in: origin)
      } else {
        let target = caret?.isEditable == true && caret?.range?.length == 0 ? caret : nil
        startCapture(.compose(caret: target, clipboardVersion: NSPasteboard.general.changeCount), in: origin)
      }
    }
  }

  func startVoicePractice() {
    if voicePractice == .recording { finish(); return }
    guard !busy, !updates.relaunching else {
      voicePractice = .failed("请先结束当前操作")
      return
    }
    guard ModelLibrary.ready else {
      voicePractice = .failed("请先启用语音和文字模型")
      ui.settings(.models)
      return
    }
    guard requireMicrophone() else { return }
    languageMemory.preempt()
    voicePractice = .recording
    startCapture(.practice, in: nil)
  }

  func cancelVoicePractice() {
    if voicePractice == .recording || voicePractice == .processing { cancel() }
  }

  private func requireMicrophone() -> Bool {
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
      ui.settings(.permissions)
      allowMic()
      return false
    }
    return true
  }

  private func requireAccessibility() -> Bool {
    guard AXIsProcessTrusted() else {
      ui.settings(.permissions)
      allowAX()
      return false
    }
    return true
  }

  private func startCapture(_ purpose: CapturePurpose, in origin: NSRunningApplication?) {
    edits.finish()
    languageMemory.preempt()
    cancelIdleReleaseJobs()
    let useMemory: Bool
    switch purpose {
    case .voice, .rewrite, .compose: useMemory = true
    case .files, .practice: useMemory = false
    }
    let s = Capture(
      purpose,
      origin: origin,
      languageMemory: useMemory ? languageMemory.styleMemory : "",
      profileASRTerms: useMemory ? languageMemory.asrTerms : [])
    switch purpose {
    case .voice(let mode, _): overlay.show(.listening(mode))
    case .files:
      overlay.show(.fileListening)
    case .rewrite, .practice:
      overlay.show(.listening(.rewrite))
    case .compose:
      overlay.show(.composeListening)
    }
    traceControl("panel visible \(overlay.panel.isVisible) window \(overlay.panel.windowNumber)")
    CATransaction.flush()
    active = s
    overlay.bar.sampleProvider = { [weak s] in
      guard let bands = s?.stream.meterBands() else { return .silent }
      return VoiceSample(level: bands.level, low: bands.low, mid: bands.mid, high: bands.high)
    }
    mic.begin(s.stream) { [weak self, weak s] error in
      guard let error else { return }
      DispatchQueue.main.async {
        guard let self, let s, self.active === s else { return }
        self.cancel()
        if case .practice = s.purpose { self.voicePractice = .failed(error.localizedDescription) }
        self.overlay.showNotice(error.localizedDescription, style: .failure)
      }
    }
    if case .voice = purpose, let origin {
      let pid = origin.processIdentifier
      let appID = origin.bundleIdentifier ?? ""
      s.recognitionContextTask = Task.detached(priority: .userInitiated) {
        EditTarget.capturePrecedingText(pid: pid, appID: appID)
      }
    }
    warm()
    meter = Timer(timeInterval: 0.1, repeats: true) { [weak self, weak s] _ in
      MainActor.assumeIsolated {
        guard let self, let s else { return }
        if let audio = s.stream.chunk(final: false) { self.enqueue(audio, s) }
      }
    }
    RunLoop.main.add(meter!, forMode: .common)
  }
  private func enqueue(_ audio: [Float], _ s: Capture) {
    let previous = s.segments.last
    let engine = speech
    let terms = s.recognitionTerms
    s.segments.append(Task {
      try await previous?.value
      try Task.checkCancellation()
      let transcript = try await engine.read(audio, terms: terms.value)
      try Task.checkCancellation()
      if !transcript.text.isEmpty { s.parts.append(transcript) }
    })
  }
  func finish() {
    guard let s = active else { return }
    active = nil
    finishingCapture = s
    meter?.invalidate()
    overlay.bar.sampleProvider = nil
    switch s.purpose {
    case .files: overlay.show(.fileCommand)
    case .rewrite: overlay.show(.rewriting)
    case .compose, .voice: overlay.show(.thinking)
    case .practice:
      voicePractice = .processing
      overlay.show(.thinking)
    }
    render(s.id) {
      defer { if self.finishingCapture === s { self.finishingCapture = nil } }
      try Task.checkCancellation()
      await withCheckedContinuation { continuation in self.mic.end { continuation.resume() } }
      try Task.checkCancellation()
      if let tail = s.stream.chunk(final: true) { self.enqueue(tail, s) }
      let total = s.segments.count
      self.overlay.bar.reach(.recognizing(completed: 0, total: total))
      for (index, segment) in s.segments.enumerated() {
        try await segment.value
        try Task.checkCancellation()
        self.overlay.bar.reach(.recognizing(completed: index + 1, total: total))
      }
      let raw = try Transcript.joined(s.parts)
      self.overlay.bar.reach(.composing)
      let sourceText = raw.text
      switch s.purpose {
      case .practice:
        let draft = try await self.writer.rewrite(Self.voicePracticeSample, instruction: sourceText)
        try Task.checkCancellation()
        self.working = nil
        self.voicePractice = .result(draft)
        self.overlay.hide()
        self.scheduleIdle()
      case .files(let files):
        guard try await self.writer.isFileOperation(sourceText) else {
          if Writer.needsLanguageModel(sourceText) {
            throw VoiceError("翻译或改写请先选中文字，再按语音指令快捷键")
          }
          throw VoiceError("未执行文件操作，请直接说出处理要求")
        }
        try Task.checkCancellation()
        self.runFiles(files, instruction: sourceText, id: s.id)
      case .rewrite(let selection):
        let record = self.lexicon.record(raw: sourceText, mode: .rewrite, app: s.app)
        let id = s.id
        let rewrite = try await self.writer.rewriteResult(
          selection.text, instruction: sourceText, languageMemory: s.languageMemory
        ) { [weak self] done, total in
          guard let self, self.working == id, !Task.isCancelled else { return }
          self.overlay.show(.rewritingParts(done, total))
        }
        try await self.deliver(rewrite.text, record: record, capture: s, verifiedRewriteOnly: rewrite.requiresVerifiedTarget)
      case .compose:
        guard let text = try await self.writer.compose(sourceText, languageMemory: s.languageMemory) else {
          throw VoiceError("请说出写作要求和内容，或先选中文字或文件")
        }
        let record = self.lexicon.record(raw: sourceText, mode: .rewrite, app: s.app)
        try await self.deliver(text, record: record, capture: s)
      case .voice(let mode, let vocab):
        let record = self.lexicon.record(raw: sourceText, mode: mode, app: s.app)
        let hints = vocab.hints(
          app: s.app, text: raw.text,
          includeManual: mode == .dictate,
          includeStyleMemory: mode == .dictate)
        let text = try await self.writer.draft(raw, mode: mode, hints: hints)
        try await self.deliver(text, record: record, capture: s)
      }
    }
  }

  private func render(_ id: UUID, _ operation: @escaping () async throws -> Void) {
    working = id
    cancelIdleReleaseJobs()
    renderTask = Task {
      do { try await operation() }
      catch {
        guard working == id else { return }
        working = nil
        if voicePractice == .processing { voicePractice = .failed(error.localizedDescription) }
        overlay.showNotice(error.localizedDescription, style: .failure)
        scheduleIdle()
      }
    }
  }

  private func runFiles(_ files: [TaskFile], instruction: String, id: UUID) {
    guard let first = files.first else {
      working = nil
      show(message: "请先在 Finder 中选中文件")
      scheduleIdle()
      return
    }
    let name = "文件处理"
    let screen = overlay.panel.isVisible ? overlay.panel.screen : nil
    let voice = finishingCapture?.id == id ? overlay.fileHandoff : nil
    filePanel.start(id, name: name, input: first.url.lastPathComponent, screen: screen, from: voice) { [weak self] in
      self?.cancel()
    }
    overlay.hide()
    renderTask = Task {
      let writer = self.writer
      let many = FileScriptLoop.combines(instruction)
      let inputTypes = FileBatch.inputTypes(files)
      let panel = self.filePanel
      let result = await FileBatch.run(files: files, instruction: instruction,
        generate: { feedback in
          try await writer.pythonSource(instruction, many: many, inputTypes: inputTypes, feedback: feedback)
        }, attempt: { [weak panel] round, limit in
          panel?.preparing(id, attempt: round, limit: limit, count: files.count)
        }, begin: { [weak panel] input, index, total in
          panel?.beginFile(id, name: name, input: input, index: index, total: total)
        }, progress: { [weak panel] stage in panel?.update(id, stage: stage) })
      guard self.working == id else { return }
      self.lexicon.recordFileTask(request: instruction, summary: result.historySummary, audit: result.auditSummary)
      let urls = result.outputs.map(\.url)
      let outcome: FileTaskPanel.Outcome
      if let stopped = result.stopped { outcome = .failed(stopped) }
      else if result.cancelled && urls.isEmpty { outcome = .cancelled }
      else if result.successful, let output = result.outputs.first, urls.count == 1 {
        let size = ByteCountFormatter.string(fromByteCount: Int64(output.bytes), countStyle: .file)
        outcome = .saved(file: output.url.lastPathComponent, size: size)
      } else if (files.count == 1 || result.combined), let error = result.failures.first {
        outcome = result.emptyCount > 0 ? .empty(error) : .failed(error)
      } else { outcome = .batch(result.summary, hasFailures: !result.successful) }
      self.filePanel.finish(id, outcome)
      // Only reveal the results if the user still has this exact selection in Finder.
      if !urls.isEmpty, !result.cancelled,
        case .files(let paths) = await FinderSelection.capture(in: NSWorkspace.shared.frontmostApplication),
        paths == files.map({ $0.url.path }), !Task.isCancelled, self.working == id {
        NSWorkspace.shared.activateFileViewerSelecting(urls)
      }
      if self.working == id {
        self.working = nil
        self.scheduleIdle()
      }
    }
  }

  private func deliver(_ text: String, record: Int64?, capture: Capture, verifiedRewriteOnly: Bool = false) async throws {
    try Task.checkCancellation()
    if let record { lexicon.saveDraft(text, id: record) }
    overlay.bar.reach(.delivering)
    let delivery: DraftDelivery
    let voiceMode: VoiceMode
    switch capture.purpose {
    case .compose(let caret, let version):
      voiceMode = .rewrite
      delivery = try await DraftDelivery.deliverComposition(text, to: caret, clipboardVersion: version)
    case .rewrite(let selection):
      voiceMode = .rewrite
      delivery = try await DraftDelivery.deliver(text, replacing: selection, verifiedTargetOnly: verifiedRewriteOnly)
    case .voice(let mode, _):
      voiceMode = mode
      delivery = try await DraftDelivery.deliver(text)
    case .files, .practice:
      preconditionFailure("Only live text capture can paste")
    }
    try Task.checkCancellation()
    let unchanged: Bool
    if case .unchanged = delivery { unchanged = true } else { unchanged = false }
    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !unchanged {
      clipboard.recordVoiceAsync(
        text: text,
        mode: voiceMode,
        targetAppBundleID: capture.app,
        targetAppName: capture.origin?.localizedName ?? "",
        recognitionID: record)
    }
    working = nil
    overlay.finish(delivery)
    if case .voice(let learn, _) = capture.purpose, case .inserted(let target) = delivery,
      target.tracksEdits, let record {
      edits.track(target, text, id: record, mode: learn, lexicon: lexicon)
    }
    scheduleIdle()
  }

  private func cancelCapture() {
    warmTask?.cancel()
    warmTask = nil
    active?.cancel()
    finishingCapture?.cancel()
    if active != nil || finishingCapture != nil { mic.end() }
    active = nil
    finishingCapture = nil
  }

  func cancel() {
    if let id = working, filePanel.running == id {
      renderTask?.cancel()
      return
    }
    selectionTask?.cancel()
    selectionTask = nil
    renderTask?.cancel()
    cancelCapture()
    if voicePractice == .recording || voicePractice == .processing { voicePractice = .idle }
    working = nil
    meter?.invalidate()
    overlay.bar.sampleProvider = nil
    overlay.hide()
    scheduleIdle()
  }

  func benchmarkHotkeyTurn(origin: NSRunningApplication?) -> (keyToFlushMs: Double, turnTotalMs: Double) {
    let t0 = now()
    guard ModelStorageCache.shared.ready else {
      let elapsed = (now() - t0) * 1000
      return (elapsed, elapsed)
    }
    let vocab = lexicon.snapshot(app: origin?.bundleIdentifier ?? "")
    edits.finish()
    speechSleepJob?.invalidate()
    writerSleepJob?.invalidate()
    let s = Capture(.voice(.dictate, vocab), origin: origin)
    overlay.show(.listening(.dictate))
    CATransaction.flush()
    let tFlush = now()
    if let origin {
      let pid = origin.processIdentifier
      let appID = origin.bundleIdentifier ?? ""
      s.recognitionContextTask = Task.detached(priority: .userInitiated) {
        EditTarget.capturePrecedingText(pid: pid, appID: appID)
      }
    }
    _ = shouldEagerWarmWriter
    let tEnd = now()
    s.cancel()
    overlay.hide()
    return ((tFlush - t0) * 1000, (tEnd - t0) * 1000)
  }

  private func show(message: String) {
    overlay.showNotice(message)
  }
}
