import AppKit
import Sparkle

@MainActor final class AppUpdates: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
  unowned let owner: VoiceApp
  private lazy var driver = UpdateUserDriver(hostBundle: .main, delegate: self)
  private lazy var updater = SPUUpdater(
    hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
  private var deferredInstall: (() -> Void)?
  private var committed = false
  private(set) var relaunching = false

  init(owner: VoiceApp) { self.owner = owner }

  func check() {
    if updater.sessionInProgress {
      driver.showUpdateInFocus()
      return
    }
    guard !owner.busy else {
      inform("语记正在工作", "当前操作完成后即可检查更新。")
      return
    }
    NSApp.activate(ignoringOtherApps: true)
    owner.isUpdateSessionActive = true
    do {
      try updater.start()
      updater.checkForUpdates()
    } catch {
      owner.isUpdateSessionActive = false
      restoreAccessoryPolicyIfNeeded()
      inform("无法启动更新检查", error.localizedDescription)
    }
  }

  func focusIfInProgress() {
    guard owner.isUpdateSessionActive || updater.sessionInProgress else { return }
    driver.showUpdateInFocus()
  }

  nonisolated func standardUserDriverWillShowModalAlert() {
    MainActor.assumeIsolated { driver.prepareForModalAlert() }
  }

  func updater(
    _ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
    untilInvokingBlock installHandler: @escaping () -> Void
  ) -> Bool {
    if owner.busy {
      deferredInstall = installHandler
      return true
    }
    relaunching = true
    return false
  }
  func resumeIfIdle() {
    guard !owner.busy, let install = deferredInstall else { return }
    deferredInstall = nil
    relaunching = true
    install()
  }
  func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
    committed = true
    relaunching = true
  }
  func updater(
    _ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?
  ) {
    owner.isUpdateSessionActive = false
    deferredInstall = nil
    if error != nil { committed = false }
    relaunching = committed
    restoreAccessoryPolicyIfNeeded()
  }

  private func restoreAccessoryPolicyIfNeeded() {
    if !owner.ui.isSettingsVisible && NSApp.activationPolicy() == .regular {
      NSApp.setActivationPolicy(.accessory)
    }
  }

  private func inform(_ title: String, _ detail: String) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = detail
    alert.addButton(withTitle: "好")
    driver.prepareForModalAlert()
    alert.runModal()
  }
}

@MainActor private final class UpdateUserDriver: SPUStandardUserDriver {
  private let trackedWindows = NSHashTable<NSWindow>.weakObjects()

  private func isSparkleWindow(_ window: NSWindow) -> Bool {
    if window.identifier?.rawValue == "SUStatus" { return true }
    guard let controller = window.windowController else { return false }
    let name = NSStringFromClass(type(of: controller))
    return name.hasPrefix("SU") || name.hasPrefix("SPU")
  }

  private func bringToFront(_ window: NSWindow, repositionIfNew: Bool = false) {
    window.collectionBehavior.remove(.canJoinAllSpaces)
    window.collectionBehavior.insert([.moveToActiveSpace, .fullScreenAuxiliary])
    if repositionIfNew && NSScreen.screens.count > 1 {
      let mouse = NSEvent.mouseLocation
      if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
        let visible = screen.visibleFrame
        if !visible.intersects(window.frame) {
          let size = window.frame.size
          let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2)
          window.setFrameOrigin(origin)
        }
      }
    }
    if window.isMiniaturized { window.deminiaturize(nil) }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    DispatchQueue.main.async { [weak window] in
      guard let window, window.isVisible else { return }
      NSApp.activate(ignoringOtherApps: true)
      window.makeKeyAndOrderFront(nil)
      window.orderFrontRegardless()
    }
  }

  private func surfaceWindows(createdSince existing: Set<ObjectIdentifier>) {
    NSApp.activate(ignoringOtherApps: true)
    var surfacedNew = false
    for window in NSApp.windows {
      if !existing.contains(ObjectIdentifier(window)) && (window.isVisible || isSparkleWindow(window)) {
        trackedWindows.add(window)
        bringToFront(window, repositionIfNew: true)
        surfacedNew = true
      } else if isSparkleWindow(window) {
        trackedWindows.add(window)
      }
    }
    guard !surfacedNew else { return }
    if let modal = NSApp.modalWindow {
      bringToFront(modal, repositionIfNew: false)
    }
    for window in trackedWindows.allObjects where window.isVisible {
      bringToFront(window, repositionIfNew: false)
    }
  }

  func prepareForModalAlert() {
    NSApp.activate(ignoringOtherApps: true)
    RunLoop.main.perform(inModes: [.common, .modalPanel]) { [weak self] in
      guard let self else { return }
      NSApp.activate(ignoringOtherApps: true)
      if let modal = NSApp.modalWindow {
        self.bringToFront(modal, repositionIfNew: true)
      }
    }
  }

  override func show(
    _ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void
  ) {
    let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
    super.show(request, reply: reply)
    surfaceWindows(createdSince: existing)
  }

  override func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
    let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
    super.showUserInitiatedUpdateCheck(cancellation: cancellation)
    surfaceWindows(createdSince: existing)
  }

  override func showUpdateFound(
    with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
    reply: @escaping (SPUUserUpdateChoice) -> Void
  ) {
    let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
    super.showUpdateFound(with: appcastItem, state: state, reply: reply)
    if state.userInitiated {
      surfaceWindows(createdSince: existing)
    }
  }

  override func showDownloadInitiated(cancellation: @escaping () -> Void) {
    let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
    super.showDownloadInitiated(cancellation: cancellation)
    surfaceWindows(createdSince: existing)
  }

  override func showDownloadDidStartExtractingUpdate() {
    let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
    super.showDownloadDidStartExtractingUpdate()
    surfaceWindows(createdSince: existing)
  }

  override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
    let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
    super.showReady(toInstallAndRelaunch: reply)
    surfaceWindows(createdSince: existing)
  }

  override func showUpdateInFocus() {
    let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
    super.showUpdateInFocus()
    surfaceWindows(createdSince: existing)
  }

  override func showUpdateNotFoundWithError(
    _ error: Error, acknowledgement: @escaping () -> Void
  ) {
    prepareForModalAlert()
    let original = error as NSError
    guard let reason = original.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber,
      reason.int32Value == SPUNoUpdateFoundReason.onNewerThanLatestVersion.rawValue,
      let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    else {
      super.showUpdateNotFoundWithError(error, acknowledgement: acknowledgement)
      return
    }
    var info = original.userInfo
    info[NSLocalizedDescriptionKey] = "暂无可用更新"
    info[NSLocalizedRecoverySuggestionErrorKey] = "你正在使用语记 \(version)，当前版本比公开发布的版本更新。"
    let notice = NSError(domain: original.domain, code: original.code, userInfo: info)
    super.showUpdateNotFoundWithError(notice, acknowledgement: acknowledgement)
  }

  override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
    prepareForModalAlert()
    var failure = error as NSError
    if failure.domain == SUSparkleErrorDomain, failure.code == SUError.appcastParseError.rawValue {
      var details = failure.userInfo
      details[NSLocalizedDescriptionKey] = "无法验证更新目录的格式或签名。请稍后重新检查。"
      failure = NSError(domain: failure.domain, code: failure.code, userInfo: details)
    }
    super.showUpdaterError(failure, acknowledgement: acknowledgement)
  }

  override func showUpdateInstalledAndRelaunched(
    _ relaunched: Bool, acknowledgement: @escaping () -> Void
  ) {
    if !relaunched { prepareForModalAlert() }
    super.showUpdateInstalledAndRelaunched(relaunched, acknowledgement: acknowledgement)
  }

  override func dismissUpdateInstallation() {
    super.dismissUpdateInstallation()
    trackedWindows.removeAllObjects()
  }
}
