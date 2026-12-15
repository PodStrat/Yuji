import AppKit
import Darwin

MemoryProfile.ensureApplied()

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.count == 2, arguments[0] == "--preview-settings", let pane = SettingsPane(rawValue: arguments[1]) {
  MainActor.assumeIsolated {
    let application = NSApplication.shared
    application.setActivationPolicy(.regular)
    let owner = VoiceApp()
    owner.previewSettings(pane)
    withExtendedLifetime(owner) { application.run() }
  }
  exit(0)
}
if arguments == ["--check-python-runtime"] {
  Task {
    do { try await PythonRuntimeCheck.run(); exit(0) }
    catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
  }
  dispatchMain()
}
if arguments.count == 3, arguments[0] == "--probe-model", let role = ModelRole(rawValue: arguments[1]) {
  Task {
    do { try await ModelProbe.infer(role, folder: URL(fileURLWithPath: arguments[2])); exit(0) }
    catch { fputs(error.localizedDescription, stderr); exit(1) }
  }
  dispatchMain()
}
if arguments.count == 3,
  ["--measure-microphone", "--check-placement", "--check-codex-placement"].contains(arguments[0])
{
  Task { @MainActor in
    do {
      if arguments[0] == "--measure-microphone" {
        try await SystemChecks.microphone(arguments[1], rounds: Int(arguments[2]) ?? 1)
      } else {
        try await SystemChecks.place(
          arguments[1], arguments[2], codex: arguments[0] == "--check-codex-placement")
      }
      exit(0)
    } catch {
      fputs(error.localizedDescription, stderr)
      exit(1)
    }
  }
  dispatchMain()
}
if arguments.count >= 2, arguments[0] == "--bench-models-ui" {
  let rounds = arguments.count >= 3 ? (Int(arguments[2]) ?? 30) : 30
  MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
      await SystemChecks.benchModelsUI(outputPath: arguments[1], rounds: rounds)
      exit(0)
    }
    app.run()
  }
}
if arguments.count >= 2, arguments[0] == "--bench-hotkey-ui" {
  let rounds = arguments.count >= 3 ? (Int(arguments[2]) ?? 50) : 50
  MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
      await SystemChecks.benchHotkeyUI(outputPath: arguments[1], rounds: rounds)
      exit(0)
    }
    app.run()
  }
}
if arguments.count == 3, arguments[0] == "--bench-stop-to-draft" {
  Task {
    do { try await Evaluation.benchStopToDraft(arguments[1], arguments[2]); exit(0) }
    catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
  }
  dispatchMain()
}
if arguments.count == 2, arguments[0] == "--bench-long-capacity" {
  Task {
    do { try await Evaluation.benchLongCapacity(arguments[1]); exit(0) }
    catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
  }
  dispatchMain()
}
if [2, 3].contains(arguments.count), ["--evaluate", "--evaluate-drafts"].contains(arguments[0]) {
  Task {
    do {
      let modelDirectory = arguments.count == 3 ? URL(fileURLWithPath: arguments[2], isDirectory: true) : nil
      if arguments[0] == "--evaluate-drafts" { try await Evaluation.drafts(arguments[1], modelDirectory: modelDirectory) }
      else { try await Evaluation.run([arguments[1]], speechModelDirectory: modelDirectory) }
      exit(0)
    } catch {
      FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
      exit(1)
    }
  }
  dispatchMain()
}
if arguments.first == "--check-voice-tasks", arguments.count == 2 {
  Task {
    do {
      try await VoiceTaskCheck.run(arguments[1])
      exit(0)
    } catch {
      fputs(error.localizedDescription + "\n", stderr)
      exit(1)
    }
  }
  dispatchMain()
}
if arguments.first == "--check-learning", arguments.count == 2 {
  do {
    try PersonalizationCheck.run(arguments[1])
    exit(0)
  } catch {
    fputs(error.localizedDescription, stderr)
    exit(1)
  }
}
if arguments.first == "--check-language-memory", [1, 2].contains(arguments.count) {
  Task { @MainActor in
    do {
      let modelDirectory = arguments.count == 2 ? URL(fileURLWithPath: arguments[1], isDirectory: true) : nil
      try await LanguageMemoryModelCheck.run(modelDirectory: modelDirectory)
      exit(0)
    } catch {
      fputs(error.localizedDescription + "\n", stderr)
      exit(1)
    }
  }
  dispatchMain()
}
if arguments.first == "--check-pipeline", arguments.count == 1 {
  Task {
    do {
      try await PipelineCheck.run()
      exit(0)
    } catch {
      fputs(error.localizedDescription + "\n", stderr)
      exit(1)
    }
  }
  dispatchMain()
}
if arguments.first == "--install-model", arguments.count == 2 {
  Task {
    do {
      try await PipelineCheck.installModel(arguments[1])
      exit(0)
    } catch {
      fputs(error.localizedDescription + "\n", stderr)
      exit(1)
    }
  }
  dispatchMain()
}
if arguments.first == "--overlay-replay", arguments.count == 3 {
  MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    do {
      let replay = try OverlayReplay(arguments[1], arguments[2])
      app.delegate = replay
      withExtendedLifetime(replay) { app.run() }
    } catch { fputs(error.localizedDescription, stderr); exit(1) }
  }
  exit(0)
}
MainActor.assumeIsolated {
  let application = NSApplication.shared
  let delegate = VoiceApp()
  application.setActivationPolicy(.accessory)
  let menu = NSMenu()
  let appMenu = NSMenu()
  menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu
  let settingsItem = appMenu.addItem(
    withTitle: "设置…", action: #selector(VoiceApp.showSettings), keyEquivalent: ",")
  settingsItem.target = delegate
  appMenu.addItem(.separator())
  appMenu.addItem(withTitle: "退出语记", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
  let edit = NSMenu(title: "编辑")
  menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = edit
  for (title, action, key) in [("撤销", "undo:", "z"), ("重做", "redo:", "Z"),
    ("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
    edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
  }
  application.mainMenu = menu
  application.delegate = delegate
  withExtendedLifetime(delegate) { application.run() }
}
