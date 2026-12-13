import AppKit
import SwiftUI

// MARK: - 视觉基调

private enum OnboardingInk {
  static let paperTop = adaptive(0xf1ecdf, 0x242a27)
  static let paperBottom = adaptive(0xe0d9c9, 0x171c1a)
  static let card = adaptive(0xfcfaf5, 0x2c3430)
  static let panel = adaptive(0xfefdfa, 0x343e38)
  static let panelEdge = adaptive(0xffffff, 0x47534b)
  static let glow = adaptive(0xffffff, 0x46534a)
  static let ink = adaptive(0x161e1a, 0xf0eee5)
  static let inkSoft = adaptive(0x56605a, 0xc7cec4)
  static let inkFaint = adaptive(0x626d64, 0xa5b0a6)
  static let green = adaptive(0x315e4f, 0x9cd1b8)
  static let onGreen = adaptive(0xffffff, 0x16251d)
  static let highlight = adaptive(0xe5dbb3, 0x5b5236)
  static let warn = adaptive(0xeedbd0, 0x65483c)
  static let line = ink.opacity(0.14)

  private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
      let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
      return NSColor(
        srgbRed: CGFloat((rgb >> 16) & 0xff) / 255,
        green: CGFloat((rgb >> 8) & 0xff) / 255,
        blue: CGFloat(rgb & 0xff) / 255,
        alpha: 1)
    })
  }
}

private enum OnboardingStep: Int, CaseIterable, Identifiable {
  case welcome, dictate, translate, rewrite, files, clipboard, dictionary, permissions, models, done
  var id: Int { rawValue }
  var title: String {
    switch self {
    case .welcome: return "欢迎使用语记"
    case .done: return "可以开始说了"
    case .dictate: return "说到一半改口也没关系"
    case .translate: return "说中文写英文，也能反过来"
    case .rewrite: return "用一句话改写或起草"
    case .files: return "选中文件，直接说你想怎么处理"
    case .clipboard: return "找回刚才复制的内容"
    case .dictionary: return "找回成稿，纠正听错的词"
    case .permissions: return "开启权限"
    case .models: return "下载离线模型"
    }
  }
  var introducesFeatures: Bool {
    rawValue < OnboardingStep.permissions.rawValue
  }
}

struct OnboardingView: View {
  static let windowSize = NSSize(width: 820, height: 550)

  @ObservedObject var owner: VoiceApp
  @ObservedObject var settings: ModelSettings
  @ObservedObject var keys: Hotkeys
  let onFinish: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var step: OnboardingStep = .welcome
  @State private var skippedFrom: OnboardingStep?
  private var modelsReady: Bool {
    !settings.running && ModelRole.allCases.allSatisfy { role in
      guard let choice = settings.choices[role], settings.activeIDs[role] == choice,
        let model = settings.entries.first(where: { $0.id == choice && $0.role == role })
      else { return false }
      return settings.isInstalled(model)
    }
  }

  var body: some View {
    ZStack(alignment: .top) {
      backdrop
      VStack(spacing: 0) {
        topBar
        ZStack {
          content
            .id(step)
            .transition(
              .asymmetric(
                insertion: .opacity.combined(with: .offset(x: 26)),
                removal: .opacity.combined(with: .offset(x: -26))))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        footer
      }
      .padding(.top, 36)
      .padding(.horizontal, 44)
      .padding(.bottom, 24)
    }
    .frame(minWidth: Self.windowSize.width, minHeight: Self.windowSize.height)
    .tint(OnboardingInk.green)
  }

  // MARK: 骨架

  private var backdrop: some View {
    ZStack {
      LinearGradient(
        colors: [OnboardingInk.paperTop, OnboardingInk.paperBottom],
        startPoint: .top, endPoint: .bottom)
      RadialGradient(
        colors: [OnboardingInk.glow.opacity(0.48), OnboardingInk.glow.opacity(0)],
        center: UnitPoint(x: 0.5, y: 0.06), startRadius: 8, endRadius: 510)
    }
    .ignoresSafeArea()
  }

  private var topBar: some View {
    HStack(spacing: 9) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .frame(width: 25, height: 25)
      Text("语记")
        .font(.system(size: 14, weight: .semibold))
        .tracking(0.8)
        .foregroundStyle(OnboardingInk.ink)
      Spacer(minLength: 0)
      if step.introducesFeatures {
        Button("跳过介绍") {
          skippedFrom = step
          go(.permissions)
        }
        .buttonStyle(.plain)
        .font(.system(size: 12))
        .foregroundStyle(OnboardingInk.inkFaint)
      }
    }
    .frame(height: 28)
  }

  private var footer: some View {
    HStack(spacing: 16) {
      HStack(spacing: 5) {
        ForEach(OnboardingStep.allCases) { item in
          Capsule(style: .continuous)
            .fill(
              item.rawValue <= step.rawValue
                ? OnboardingInk.ink : OnboardingInk.ink.opacity(0.14)
            )
            .frame(width: item == step ? 22 : 12, height: 3)
        }
      }
      .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: step)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("第 \(step.rawValue + 1) 步，共 \(OnboardingStep.allCases.count) 步")
      Spacer(minLength: 0)
      if step != .welcome {
        Button {
          if step == .permissions, let skippedFrom {
            go(skippedFrom)
            self.skippedFrom = nil
          } else {
            go(OnboardingStep(rawValue: step.rawValue - 1) ?? .welcome)
          }
        } label: {
          Image(systemName: "chevron.left")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(OnboardingInk.inkSoft)
            .frame(width: 40, height: 40)
            .background(Circle().strokeBorder(OnboardingInk.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("上一步")
      }
      Button(primaryLabel, action: primaryAction)
        .buttonStyle(OnboardingPrimaryButton())
        .keyboardShortcut(.defaultAction)
        .disabled(primaryDisabled)
    }
    .padding(.top, 16)
  }

  private var primaryLabel: String {
    switch step {
    case .welcome: return "看看怎么用"
    case .permissions: return owner.permissionsReady ? "继续" : "等待授权"
    case .models:
      if modelsReady { return "继续" }
      return settings.running ? "下载中…" : "下载模型"
    case .done: return "开始使用"
    default: return "继续"
    }
  }

  private var primaryDisabled: Bool {
    switch step {
    case .permissions: return !owner.permissionsReady
    case .models: return !modelsReady && settings.running
    default: return false
    }
  }

  private func primaryAction() {
    switch step {
    case .models where !modelsReady:
      if settings.entries.isEmpty { settings.reload() }
      settings.apply(owner)
    case .done:
      onFinish()
    default:
      go(OnboardingStep(rawValue: step.rawValue + 1) ?? .done)
    }
  }

  private func go(_ target: OnboardingStep) {
    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) { step = target }
  }

  // MARK: 分步内容

  @ViewBuilder private var content: some View {
    switch step {
    case .welcome:
      welcome
    case .dictate:
      lesson("把光标放在输入框里，按一下 \(keys.bindings.dictate.title) 开始说话，再按一下写入整理好的文字。") {
        DictateDemo()
      }
    case .translate:
      let shortcut = keys.bindings.translate.title.replacingOccurrences(of: "⇧", with: "Shift")
      lesson("按 \(shortcut) 开始说话，说完按 \(keys.bindings.dictate.title)，译文就会写到光标处。") {
        TranslateDemo()
      }
    case .rewrite:
      lesson(taskHint) {
        TaskDemo(examples: [.rewrite, .compose],
          note: "选中文字，语记会替换原文。没有选中文字时，新稿会写到光标处。")
      }
    case .files:
      lesson(taskHint + "一次可以处理多个文件。") {
        TaskDemo(examples: [.photos, .pdf, .excel],
          note: "语记在本机处理副本，结果另存到原文件夹。屏幕底部可查看进度，按 Esc 可取消。")
      }
    case .clipboard:
      lesson(clipboardHint) { ClipboardDemo() }
    case .dictionary:
      lesson("在「设置 → 识别历史」复制成稿或纠正文字。常用的人名、项目名也可以直接加进个人词典。") {
        HistoryDemo()
      }
    case .permissions:
      setup(caption: "语记不保存录音。你可以随时在系统设置中管理这两项权限。") {
        PermissionSetup(owner: owner, usesFn: keys.usesFn)
      }
    case .models:
      setup(caption: modelsReady ? "听写、翻译和语音任务现在都能离线使用。" : modelDownloadCaption) {
        ModelSetup(settings: settings, ready: modelsReady)
      }
    case .done:
      finished
    }
  }

  private var taskHint: String {
    guard let shortcut = keys.bindings.rewrite else { return "请先在「设置 → 快捷键」设置语音任务快捷键。" }
    return "按 \(shortcut.title)，用自己的话下指令，说完再按一次。"
  }

  private var clipboardHint: String {
    let open = keys.bindings.clipboard.map { "按 \($0.title)" } ?? "从菜单栏打开「剪贴板历史」"
    return "\(open)，输入关键词，用方向键选中记录，按回车粘贴到原来的输入框。"
  }

  private var welcome: some View {
    VStack(spacing: 18) {
      Image(nsImage: NSApp.applicationIconImage)
        .resizable()
        .frame(width: 76, height: 76)
      titleBlock("下载模型后，语音和文件都在这台 Mac 上处理，无需注册。")
      VStack(spacing: 0) {
        overviewRow("waveform", "听写", "说出想写的话，自动整理口误和断句", keys.bindings.dictate)
        overviewRow("character.bubble", "中英互译", "直接把译文写进邮件或消息", keys.bindings.translate)
        overviewRow("wand.and.stars", "语音任务", "说出要求，起草、改写或处理文件", keys.bindings.rewrite)
        overviewRow("clipboard", "剪贴板历史", "搜索成稿、文字、图片和文件", keys.bindings.clipboard)
      }
      .padding(.horizontal, 22)
      .padding(.vertical, 8)
      .frame(maxWidth: 560)
      .background(OnboardingInk.card, in: RoundedRectangle(cornerRadius: 20))
    }
  }

  private func overviewRow(_ icon: String, _ label: String, _ detail: String, _ shortcut: Shortcut?) -> some View {
    HStack(spacing: 12) {
      Image(systemName: icon)
        .font(.system(size: 16))
        .foregroundStyle(OnboardingInk.green)
        .frame(width: 22)
        .accessibilityHidden(true)
      Text(label).fontWeight(.semibold).foregroundStyle(OnboardingInk.ink)
        .frame(width: 72, alignment: .leading)
      Text(detail).foregroundStyle(OnboardingInk.inkSoft)
      Spacer(minLength: 4)
      if let shortcut { KeyHint(keys: shortcut.keyTitles) }
    }
    .font(.system(size: 13))
    .frame(minHeight: 43)
  }

  private var finished: some View {
    VStack(spacing: 28) {
      ZStack {
        Circle().fill(OnboardingInk.green.opacity(0.12)).frame(width: 72, height: 72)
        Image(systemName: "checkmark")
          .font(.system(size: 30, weight: .semibold))
          .foregroundStyle(OnboardingInk.green)
      }
      titleBlock("打开备忘录，按一下 \(keys.bindings.dictate.title)，说「明天三点，不对，四点见」，再按一下 \(keys.bindings.dictate.title)。")
      HStack(spacing: 24) {
        ShortcutNote(keys: keys.bindings.dictate.keyTitles, title: "听写")
        ShortcutNote(keys: keys.bindings.translate.keyTitles, title: "翻译")
        if let rewrite = keys.bindings.rewrite {
          ShortcutNote(keys: rewrite.keyTitles, title: "语音任务")
        }
        if let clipboard = keys.bindings.clipboard {
          ShortcutNote(keys: clipboard.keyTitles, title: "剪贴板历史")
        }
      }
      Text("点击菜单栏的语记图标，打开「设置」可更改快捷键、管理词典和查看历史。")
        .font(.system(size: 13))
        .foregroundStyle(OnboardingInk.inkSoft)
    }
    .padding(.bottom, 12)
  }

  private func lesson<Demo: View>(
    _ caption: String, @ViewBuilder demo: () -> Demo
  ) -> some View {
    VStack(spacing: 18) {
      titleBlock(caption)
      DemoStage { demo().frame(maxWidth: 690) }
    }
    .frame(maxWidth: 720)
  }

  private func setup<Content: View>(
    caption: String? = nil, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(spacing: 28) {
      titleBlock(caption)
      content().frame(maxWidth: 650)
    }
    .frame(maxWidth: 720)
  }

  private func titleBlock(_ caption: String?) -> some View {
    VStack(spacing: 9) {
      Text(title)
        .font(.system(size: 31, weight: .semibold))
        .tracking(-0.4)
        .foregroundStyle(OnboardingInk.ink)
      if let caption {
        Text(caption)
          .multilineTextAlignment(.center)
          .font(.system(size: 13))
          .foregroundStyle(OnboardingInk.inkSoft)
      }
    }
  }

  private var modelDownloadCaption: String {
    let selected = ModelRole.allCases.compactMap { role -> LibraryModel? in
      settings.entries.first { $0.role == role && $0.id == settings.choices[role] }
        .map { settings.enriched($0) }
    }
    var total: Int64 = 0
    for model in selected {
      if let bytes = model.downloadBytes, bytes > 0 {
        total += bytes
      } else if model.role == .speech {
        total += model.repository?.contains("1.7B") == true ? 1_607_630_579 : 712_778_752
      } else {
        total += 2_278_969_697
      }
    }
    let size = total > 0
      ? ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
      : "3 GB"
    return "约 \(size)，下载后可断网使用。也可稍后在设置中随时切换或清理模型。"
  }

  private var title: String {
    step == .models && modelsReady ? "模型已就绪" : step.title
  }
}

// MARK: - 功能演示

private struct DictateDemo: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(spacing: 4) {
      if !reduceMotion {
        VoicePill()
          .frame(width: 210, height: 70)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
      HStack(spacing: 14) {
        ExamplePanel(icon: "mic", label: "你说",
          text: "嗯，会议定在周四下午三点，不对，改到周五下午三点。请带上第二版预算。", highlight: "周四")
        Image(systemName: "arrow.right").foregroundStyle(OnboardingInk.green)
        ExamplePanel(icon: "square.and.pencil", label: "写入备忘录",
          text: "会议定在周五下午三点，请带上第二版预算。", emphasized: true, highlight: "周五")
      }
    }
  }
}

private struct TranslateDemo: View {
  @State private var toEnglish = true
  private let chinese = "请在周四前把第二版预算发给我。"
  private let english = "Please send me the second draft of the budget before Thursday."

  var body: some View {
    VStack(spacing: 18) {
      Picker("翻译示例", selection: $toEnglish) {
        Text("中文译英文").tag(true)
        Text("英文译中文").tag(false)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      HStack(spacing: 14) {
        ExamplePanel(icon: "mic", label: "你说", text: toEnglish ? chinese : english)
        Image(systemName: "arrow.right").foregroundStyle(OnboardingInk.green)
        ExamplePanel(icon: "envelope", label: "写入邮件",
          text: toEnglish ? english : chinese, emphasized: true)
      }
    }
  }
}

private struct TaskExample {
  let title: String
  let source: String
  let command: String
  let result: String
  var fileIcon: String? = nil

  static let rewrite = Self(
    title: "改写选中文字", source: "把第二版预算发给我，今天下班前就要。",
    command: "把这句话改得客气一点", result: "方便在今天下班前把第二版预算发给我吗？谢谢！")
  static let compose = Self(
    title: "从空白处起草", source: "光标在空白的消息框里",
    command: "写条通知，明天下午两点在一号会议室开会", result: "请大家明天下午两点到一号会议室开会，谢谢！")
  static let photos = Self(
    title: "压缩照片", source: "海边.png、日落.png",
    command: "把这两张照片转成 JPG，每张压到 150 KB 以下",
    result: "两张 JPG 照片", fileIcon: "photo.on.rectangle")
  static let pdf = Self(
    title: "合成 PDF", source: "手稿 1.png、手稿 2.png",
    command: "把这两张图片合成一个 PDF，每张一页",
    result: "一份两页的 PDF", fileIcon: "doc.richtext")
  static let excel = Self(
    title: "转成 Excel", source: "报名名单.csv",
    command: "把这份名单转成 Excel，保留表头和所有行",
    result: "一份 Excel 表格（.xlsx）", fileIcon: "tablecells")
}

private struct TaskDemo: View {
  let examples: [TaskExample]
  let note: String
  @State private var index = 0

  var body: some View {
    let example = examples[index]
    VStack(spacing: 14) {
      HStack(spacing: 10) {
        Text("指令示例")
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(OnboardingInk.inkSoft)
        Picker("切换示例", selection: $index) {
          ForEach(examples.indices, id: \.self) { i in Text(examples[i].title).tag(i) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
      }
      CommandBubble(text: example.command)
      HStack(spacing: 14) {
        ExamplePanel(icon: example.fileIcon ?? "square.and.pencil",
          label: example.fileIcon == nil ? "输入框" : "选中的文件", text: example.source)
        Image(systemName: "arrow.right").foregroundStyle(OnboardingInk.green)
        ExamplePanel(icon: "checkmark.circle",
          label: example.fileIcon == nil ? "成稿" : "另存结果", text: example.result, emphasized: true)
      }
      demoNote(note)
    }
  }
}

private struct ClipboardDemo: View {
  @State private var selection = "西岸美术馆"

  var body: some View {
    VStack(spacing: 14) {
      HStack(spacing: 14) {
        VStack(alignment: .leading, spacing: 12) {
          Label("西岸", systemImage: "magnifyingglass")
            .foregroundStyle(OnboardingInk.inkSoft)
          Divider()
          ForEach(["西岸美术馆", "西岸艺术中心"], id: \.self) { item in
            let selected = selection == item
            Button {
              selection = item
            } label: {
              HStack {
                Text(item)
                Spacer()
                if selected { Image(systemName: "return") }
              }
              .padding(9)
              .foregroundStyle(selected ? OnboardingInk.onGreen : OnboardingInk.ink)
              .background(selected ? OnboardingInk.green : .clear, in: RoundedRectangle(cornerRadius: 8))
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
          }
        }
        .foregroundStyle(OnboardingInk.ink)
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(OnboardingInk.panel, in: RoundedRectangle(cornerRadius: 16))
        Image(systemName: "arrow.right").foregroundStyle(OnboardingInk.green)
        ExamplePanel(icon: "message", label: "粘贴到消息",
          text: "我们明天去\(selection)", emphasized: true, highlight: selection)
      }
      demoNote(
        "默认收录语记成稿。要记录复制的文字、图片和文件，可在「设置 → 使用与权限」开启自动收录。\n"
          + "记录只保存在本机。复制密码前，建议先暂停收录。")
    }
  }
}

private struct HistoryDemo: View {
  var body: some View {
    VStack(spacing: 16) {
      HStack(spacing: 14) {
        ExamplePanel(icon: "clock", label: "识别历史 · 成稿", text: "我用雨记写了一封邮件。", highlight: "雨记")
        Image(systemName: "arrow.right").foregroundStyle(OnboardingInk.green)
        ExamplePanel(icon: "pencil", label: "纠正文字", text: "我用语记写了一封邮件。",
          emphasized: true, highlight: "语记")
      }
      Label("把「语记」加入个人词典，听写时就能参考这个写法。", systemImage: "book")
        .foregroundStyle(OnboardingInk.green)
        .font(.system(size: 14, weight: .medium))
      demoNote("文件任务也在识别历史里。打开「结果审计」，可以查看语记检查了哪些内容。")
    }
  }
}

private struct ExamplePanel: View {
  let icon: String
  let label: String
  let text: String
  var emphasized = false
  var highlight: String? = nil

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(label, systemImage: icon)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(emphasized ? OnboardingInk.green : OnboardingInk.inkSoft)
      Text(highlight.map { highlighted(text, $0, color: emphasized ? OnboardingInk.highlight : OnboardingInk.warn) }
        ?? AttributedString(text))
        .font(.system(size: 16))
        .lineSpacing(4)
        .foregroundStyle(OnboardingInk.ink)
    }
    .padding(16)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    .background(emphasized ? OnboardingInk.green.opacity(0.08) : OnboardingInk.panel,
      in: RoundedRectangle(cornerRadius: 16))
  }
}

private func demoNote(_ text: String) -> some View {
  Text(text)
    .font(.system(size: 13))
    .foregroundStyle(OnboardingInk.inkSoft)
    .multilineTextAlignment(.center)
    .lineSpacing(4)
    .fixedSize(horizontal: false, vertical: true)
}

// MARK: - 权限与模型

private struct PermissionSetup: View {
  @ObservedObject var owner: VoiceApp
  let usesFn: Bool

  var body: some View {
    VStack(spacing: 12) {
      PermissionRow(
        icon: "mic.fill", title: "麦克风", caption: "把你说的话写下来",
        granted: owner.microphoneAllowed
      ) { owner.allowMic() }
      PermissionRow(
        icon: "accessibility", title: "辅助功能", caption: "监听快捷键、读取选中文字，并把成稿写到光标处",
        granted: owner.accessibilityAllowed
      ) { owner.allowAX() }
      if owner.microphoneAllowed && owner.accessibilityAllowed && !owner.permissionsReady {
        Text("快捷键监听未启动，请检查辅助功能权限。")
        Button("重新检查") { owner.checkPermissions() }
      }
      if usesFn { FnKeyHint() }
    }
    .task {
      while !Task.isCancelled {
        owner.checkPermissions()
        do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
      }
    }
  }
}

private struct PermissionRow: View {
  let icon: String
  let title: String
  let caption: String
  let granted: Bool
  let allow: () -> Void

  var body: some View {
    HStack(spacing: 15) {
      ZStack {
        Circle().fill(OnboardingInk.green.opacity(0.10)).frame(width: 42, height: 42)
        Image(systemName: icon)
          .font(.system(size: 15, weight: .medium))
          .foregroundStyle(OnboardingInk.green)
      }
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(OnboardingInk.ink)
        Text(caption)
          .font(.system(size: 11))
          .foregroundStyle(OnboardingInk.inkFaint)
      }
      Spacer(minLength: 0)
      if granted {
        HStack(spacing: 5) {
          Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
          Text("已允许").font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(OnboardingInk.green)
        .transition(.opacity)
      } else {
        Button("允许", action: allow)
          .buttonStyle(OnboardingGhostButton())
      }
    }
    .padding(.horizontal, 20)
    .frame(height: 74)
    .background(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .fill(OnboardingInk.card.opacity(0.75)))
    .overlay(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .strokeBorder(OnboardingInk.line, lineWidth: 1))
    .animation(.easeInOut(duration: 0.25), value: granted)
  }
}

private struct ModelSetup: View {
  @ObservedObject var settings: ModelSettings
  let ready: Bool

  var body: some View {
    VStack(spacing: 16) {
      HStack(spacing: 12) {
        modelCard(.speech)
        modelCard(.writer)
      }
      .fixedSize(horizontal: false, vertical: true)
      status
    }
    .onAppear { if settings.entries.isEmpty { settings.reload() } }
  }

  private func modelCard(_ role: ModelRole) -> some View {
    let model = settings.entries.first { $0.role == role && $0.id == settings.choices[role] }
      .map { settings.enriched($0) }
    let writerModels = role == .writer
      ? settings.entries.filter { $0.role == .writer }.map { settings.enriched($0) }
      : []
    let name = model?.name ?? (role == .speech ? "Qwen3-ASR-0.6B" : "Qwen3-4B-Instruct")
    let downloaded = model.map { settings.isInstalled($0) } ?? false
    return VStack(alignment: .leading, spacing: 9) {
      HStack(spacing: 6) {
        Text(role == .speech ? role.title : "文字整理、翻译与语音任务")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(OnboardingInk.inkFaint)
        Spacer(minLength: 0)
        if role == .writer, writerModels.count > 1, !settings.running {
          Menu {
            ForEach(writerModels) { candidate in
              let suffix = [
                candidate.estimatedDownloadText,
                candidate.recommendedMemoryGB.map { "\($0) GB+" },
              ].compactMap { $0 }.joined(separator: " · ")
              Button {
                settings.choices[.writer] = candidate.id
              } label: {
                let label = suffix.isEmpty ? candidate.name : "\(candidate.name)（\(suffix)）"
                if candidate.id == settings.choices[.writer] {
                  Label(label, systemImage: "checkmark")
                } else {
                  Text(label)
                }
              }
            }
          } label: {
            Text("切换预设")
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(OnboardingInk.green)
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
        }
      }
      Text(name)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(OnboardingInk.ink)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
      if role == .writer, let model {
        let details = [
          model.estimatedDownloadText.map { "约 \($0)" },
          model.recommendedMemoryGB.map { "建议 \($0) GB+ 内存" },
        ].compactMap { $0 }.joined(separator: " · ")
        if !details.isEmpty {
          Text(details)
            .font(.system(size: 10))
            .foregroundStyle(
              ModelLibrary.memoryFit(for: model) == .tight ? Color.orange : OnboardingInk.inkFaint)
            .lineLimit(1)
        }
      }
      HStack(spacing: 5) {
        Image(systemName: downloaded ? "checkmark.circle.fill" : "arrow.down.circle")
        Text(downloaded ? "已下载" : "待下载")
      }
      .font(.system(size: 10, weight: .medium))
      .foregroundStyle(downloaded ? OnboardingInk.green : OnboardingInk.inkFaint)
    }
    .padding(15)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(OnboardingInk.card.opacity(0.75)))
    .overlay(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .strokeBorder(OnboardingInk.line, lineWidth: 1))
  }

  @ViewBuilder private var status: some View {
    VStack(spacing: 9) {
      if settings.running, let progress = settings.progress {
        HStack(spacing: 12) {
          OnboardingProgressBar(value: progress)
          Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(OnboardingInk.inkFaint)
            .frame(width: 34, alignment: .leading)
        }
      } else if settings.running {
        ProgressView().controlSize(.small)
      }
      if settings.running {
        Button("取消下载") { settings.cancel() }
          .buttonStyle(.plain)
          .font(.system(size: 11))
          .foregroundStyle(OnboardingInk.inkFaint)
      }
      if !settings.message.isEmpty {
        Text(settings.message)
          .font(.system(size: 11))
          .foregroundStyle(OnboardingInk.inkSoft)
          .multilineTextAlignment(.center)
          .frame(maxWidth: 460)
          .textSelection(.enabled)
      } else if ready {
        Label("已就绪", systemImage: "checkmark.circle.fill")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(OnboardingInk.green)
      } else {
        Text("从 Hugging Face 下载，可断点续传。")
          .font(.system(size: 11))
          .foregroundStyle(OnboardingInk.inkFaint)
      }
    }
    .frame(minHeight: 40)
  }
}

// MARK: - 共享元件

private struct DemoStage<Content: View>: View {
  let content: Content

  init(@ViewBuilder content: () -> Content) { self.content = content() }

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 28, style: .continuous)
        .fill(OnboardingInk.card)
      RoundedRectangle(cornerRadius: 28, style: .continuous)
        .strokeBorder(OnboardingInk.panelEdge.opacity(0.65), lineWidth: 1)
      content
        .padding(20)
    }
    .frame(height: 272)
    .shadow(color: Color.black.opacity(0.07), radius: 26, y: 14)
  }
}

private struct VoicePill: NSViewRepresentable {
  func makeNSView(context: Context) -> VoiceBar {
    let bar = VoiceBar(frame: NSRect(x: 0, y: 0, width: 210, height: 70))
    bar.sampleProvider = {
      let t = CACurrentMediaTime()
      let level = Float(0.42 + 0.28 * sin(t * 9) + 0.18 * sin(t * 19))
      return VoiceSample(level: level, low: level * 0.95, mid: level * 0.7, high: level * 0.6)
    }
    bar.configure(.listening(.dictate), animate: false)
    return bar
  }

  func updateNSView(_ bar: VoiceBar, context: Context) {}
  static func dismantleNSView(_ bar: VoiceBar, coordinator: ()) { bar.setActive(false) }
}

private struct TwinSilkRibbonPreview: View {
  let primary: Color
  let counter: Color
  var width: CGFloat = 88
  var height: CGFloat = 26

  var body: some View {
    TimelineView(.animation) { context in
      let t = context.date.timeIntervalSinceReferenceDate
      Canvas { ctx, size in
        let midY = size.height * 0.5
        let maxAmp = size.height * 0.38
        let steps = 40
        let level = 0.42 + 0.34 * sin(t * 2.3) + 0.18 * sin(t * 5.1)

        func path(phaseOffset: Double, sign: Double, freq: Double) -> Path {
          var p = Path()
          for i in 0...steps {
            let u = Double(i) / Double(steps)
            let x = 2 + (size.width - 4) * u
            let env = pow(sin(.pi * u), 1.4)
            let wave = sin(2 * .pi * freq * u - t * 3.8 * sign + phaseOffset)
              + 0.35 * sin(2 * .pi * (freq * 1.7) * u + t * 2.4 * sign)
            let y = midY + maxAmp * CGFloat(env * level * wave * 0.72)
            let pt = CGPoint(x: x, y: y)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
          }
          return p
        }

        let counterPath = path(phaseOffset: 0.7, sign: -1, freq: 2.1)
        let primaryPath = path(phaseOffset: 0.0, sign: 1, freq: 1.8)
        ctx.stroke(counterPath, with: .color(counter.opacity(0.85)), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
        ctx.stroke(primaryPath, with: .color(primary.opacity(0.95)), style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
      }
      .frame(width: width, height: height)
    }
  }
}

private struct KeyHint: View {
  let keys: [String]

  var body: some View {
    HStack(spacing: 5) {
      ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
        KeyCap(text: key)
      }
    }
  }
}

private struct KeyCap: View {
  let text: String

  var body: some View {
    Text(text)
      .font(.system(size: 11, weight: .semibold, design: .rounded))
      .foregroundStyle(OnboardingInk.inkSoft)
      .padding(.horizontal, 9)
      .frame(height: 26)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(OnboardingInk.card))
      .overlay(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .strokeBorder(OnboardingInk.line, lineWidth: 1))
      .shadow(color: Color.black.opacity(0.06), radius: 2, y: 1)
  }
}

private struct ShortcutNote: View {
  let keys: [String]
  let title: String

  var body: some View {
    VStack(spacing: 9) {
      KeyHint(keys: keys)
      Text(title)
        .font(.system(size: 11))
        .foregroundStyle(OnboardingInk.inkFaint)
    }
  }
}

private struct CommandBubble: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let text: String

  var body: some View {
    HStack(spacing: 8) {
      if reduceMotion {
        Image(systemName: "mic.fill")
      } else {
        TwinSilkRibbonPreview(
          primary: OnboardingInk.onGreen,
          counter: OnboardingInk.onGreen.opacity(0.62),
          width: 34,
          height: 16
        )
      }
      Text(text).font(.system(size: 13, weight: .medium))
    }
    .foregroundStyle(OnboardingInk.onGreen)
    .padding(.horizontal, 12)
    .frame(height: 30)
    .background(Capsule(style: .continuous).fill(OnboardingInk.green))
  }
}

private struct OnboardingProgressBar: View {
  let value: Double

  var body: some View {
    GeometryReader { geometry in
      ZStack(alignment: .leading) {
        Capsule(style: .continuous)
          .fill(OnboardingInk.ink.opacity(0.08))
        Capsule(style: .continuous)
          .fill(OnboardingInk.green)
          .frame(width: max(3, geometry.size.width * min(max(value, 0), 1)))
      }
    }
    .frame(width: 340, height: 5)
    .animation(.easeOut(duration: 0.2), value: value)
  }
}

private struct OnboardingPrimaryButton: ButtonStyle {
  @Environment(\.isEnabled) private var enabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 13, weight: .semibold))
      .foregroundStyle(enabled ? OnboardingInk.onGreen : OnboardingInk.inkFaint)
      .padding(.horizontal, 22)
      .frame(height: 42)
      .background(
        Capsule(style: .continuous)
          .fill(
            enabled
              ? OnboardingInk.green.opacity(configuration.isPressed ? 0.82 : 1)
              : OnboardingInk.ink.opacity(0.06)))
      .overlay(
        Capsule(style: .continuous)
          .strokeBorder(enabled ? Color.clear : OnboardingInk.line, lineWidth: 1))
      .scaleEffect(configuration.isPressed ? 0.98 : 1)
      .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
  }
}

private struct OnboardingGhostButton: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(OnboardingInk.green)
      .padding(.horizontal, 14)
      .frame(height: 28)
      .background(
        Capsule(style: .continuous)
          .fill(OnboardingInk.green.opacity(configuration.isPressed ? 0.14 : 0.08)))
      .overlay(
        Capsule(style: .continuous)
          .strokeBorder(OnboardingInk.green.opacity(0.22), lineWidth: 1))
  }
}

// MARK: - 工具

private func highlighted(_ text: String, _ part: String, color: Color) -> AttributedString {
  var value = AttributedString(text)
  if let range = value.range(of: part) {
    value[range].backgroundColor = color
  }
  return value
}
