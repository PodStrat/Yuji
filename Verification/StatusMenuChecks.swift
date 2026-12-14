import AppKit

@main struct StatusMenuChecks {
  @MainActor static func main() {
    _ = NSApplication.shared

    func makeStatusMenu(
      message: String?,
      rows: [StatusMenuLayout.Row]
    ) -> (menu: NSMenu, actionItems: [NSMenuItem], tabLocation: CGFloat) {
      let menu = NSMenu()
      let stateItem = NSMenuItem(title: message ?? "", action: nil, keyEquivalent: "")
      stateItem.isHidden = message == nil
      stateItem.isEnabled = false
      menu.addItem(stateItem)

      let dictateItem = NSMenuItem(title: "开始听写", action: nil, keyEquivalent: "")
      let translateItem = NSMenuItem(title: "中英互译", action: nil, keyEquivalent: "")
      let rewriteItem = NSMenuItem(title: "语音指令", action: nil, keyEquivalent: "")
      let clipboardItem = NSMenuItem(title: "剪贴板历史", action: nil, keyEquivalent: "")
      for item in [dictateItem, translateItem, rewriteItem] { menu.addItem(item) }
      menu.addItem(.separator())
      menu.addItem(clipboardItem)
      menu.addItem(.separator())
      menu.addItem(NSMenuItem(title: "设置…", action: nil, keyEquivalent: ""))
      menu.addItem(NSMenuItem(title: "检查更新…", action: nil, keyEquivalent: ""))
      menu.addItem(NSMenuItem(title: "退出语记", action: nil, keyEquivalent: ""))

      let actionItems = [dictateItem, translateItem, rewriteItem, clipboardItem]
      let plainTitles = [message, "设置…", "检查更新…", "退出语记"].compactMap { $0 }
      let tabLocation = StatusMenuLayout.apply(
        rows: rows,
        to: actionItems,
        plainTitles: plainTitles
      )
      return (menu, actionItems, tabLocation)
    }

    func assertCompactMenu(
      _ rows: [StatusMenuLayout.Row],
      message: String? = nil,
      label: String
    ) -> (menu: NSMenu, actionItems: [NSMenuItem], tabLocation: CGFloat) {
      let built = makeStatusMenu(message: message, rows: rows)
      precondition(
        built.menu.items.allSatisfy { $0.keyEquivalent.isEmpty },
        "\(label): status menu must not reserve a keyEquivalent column"
      )
      for (index, item) in built.actionItems.enumerated() {
        let row = rows[index]
        if let shortcut = row.shortcut, !shortcut.isEmpty {
          guard let attributed = item.attributedTitle else {
            preconditionFailure("\(label): missing attributedTitle on \(row.title)")
          }
          precondition(
            !attributed.string.contains("\n"),
            "\(label): shortcut row should be single-line"
          )
          precondition(
            attributed.size().width <= built.tabLocation + 0.5,
            "\(label): attributedTitle width \(attributed.size().width) exceeds tabLocation \(built.tabLocation)"
          )
          precondition(item.toolTip == row.title + "：" + shortcut, "\(label): unexpected toolTip")
        } else {
          precondition(item.title == row.title, "\(label): unexpected title \(item.title)")
          precondition(item.attributedTitle == nil, "\(label): expected nil attributedTitle on \(row.title)")
          precondition(item.toolTip == nil, "\(label): expected nil toolTip on \(row.title)")
        }
      }
      let extraWidth = built.menu.size.width - built.tabLocation
      precondition(
        extraWidth <= 40,
        "\(label): menu chrome excess \(extraWidth)pt indicates trailing hollow margin (menu.size.width=\(built.menu.size.width), tabLocation=\(built.tabLocation))"
      )
      return built
    }

    // 1. User screenshot bindings: 左⌃, 左⌃ + 左 ⇧, 左⌃ + 空格, 左⌃ + V
    let userBuilt = assertCompactMenu(
      [
        .init(title: "开始听写", shortcut: "左⌃"),
        .init(title: "中英互译", shortcut: "左⌃ + 左 ⇧"),
        .init(title: "语音指令", shortcut: "左⌃ + 空格"),
        .init(title: "剪贴板历史", shortcut: "左⌃ + V"),
      ],
      label: "user-bindings"
    )
    precondition(
      userBuilt.menu.size.width < 200,
      "user-bindings: expected compact menu width < 200pt, got \(userBuilt.menu.size.width)"
    )

    // 2. Default Fn bindings: Fn, Fn + 左 ⇧, Fn + 空格, Fn + V
    _ = assertCompactMenu(
      [
        .init(title: "开始听写", shortcut: "Fn"),
        .init(title: "中英互译", shortcut: "Fn + 左 ⇧"),
        .init(title: "语音指令", shortcut: "Fn + 空格"),
        .init(title: "剪贴板历史", shortcut: "Fn + V"),
      ],
      label: "default-fn-bindings"
    )

    // 3. Recording state: 完成录音 with nil shortcut + 正在录音 status message
    let recordingBuilt = assertCompactMenu(
      [
        .init(title: "完成录音", shortcut: nil),
        .init(title: "中英互译", shortcut: "左⌃ + 左 ⇧"),
        .init(title: "语音指令", shortcut: "左⌃ + 空格"),
        .init(title: "剪贴板历史", shortcut: "左⌃ + V"),
      ],
      message: "正在录音",
      label: "recording-state"
    )
    precondition(recordingBuilt.actionItems[0].title == "完成录音")
    precondition(recordingBuilt.actionItems[0].attributedTitle == nil)
    precondition(recordingBuilt.actionItems[0].toolTip == nil)

    // 4. Short shortcuts + wide status message ("正在管理模型存储")
    let wideStatus = "正在管理模型存储"
    let wideBuilt = assertCompactMenu(
      [
        .init(title: "开始听写", shortcut: "Fn"),
        .init(title: "中英互译", shortcut: "F1"),
        .init(title: "语音指令", shortcut: nil),
        .init(title: "剪贴板历史", shortcut: nil),
      ],
      message: wideStatus,
      label: "wide-status"
    )
    let font = NSFont.menuFont(ofSize: 0)
    let wideStatusWidth = (wideStatus as NSString).size(withAttributes: [.font: font]).width
    precondition(
      wideBuilt.tabLocation >= wideStatusWidth,
      "wide-status: tabLocation \(wideBuilt.tabLocation) smaller than status width \(wideStatusWidth)"
    )

    print("Passed status menu layout width, alignment, recording state, and wide status checks")
  }
}
