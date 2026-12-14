import AppKit

enum StatusMenuLayout {
  static let shortcutColumnGap: CGFloat = 24

  struct Row {
    let title: String
    let shortcut: String?
  }

  /// Computes the right-aligned tab stop location that fits every shortcut row and plain menu title without extra hollow margin.
  static func tabLocation(
    rows: [Row],
    plainTitles: [String],
    font: NSFont = .menuFont(ofSize: 0)
  ) -> CGFloat {
    let attributes: [NSAttributedString.Key: Any] = [.font: font]
    func measure(_ text: String) -> CGFloat {
      (text as NSString).size(withAttributes: attributes).width
    }

    var shortcutRowMax: CGFloat = 0
    var plainCandidates = plainTitles.filter { !$0.isEmpty }
    for row in rows {
      if let shortcut = row.shortcut, !shortcut.isEmpty {
        shortcutRowMax = max(
          shortcutRowMax,
          measure(row.title) + measure(shortcut) + shortcutColumnGap
        )
      } else if !row.title.isEmpty {
        plainCandidates.append(row.title)
      }
    }

    let plainMax = plainCandidates.map(measure).max() ?? 0
    return ceil(max(shortcutRowMax, plainMax))
  }

  /// Applies aligned right-tab shortcut formatting to status menu items and clears stale attributed titles when no shortcut is present.
  @discardableResult
  static func apply(
    rows: [Row],
    to items: [NSMenuItem?],
    plainTitles: [String],
    font: NSFont = .menuFont(ofSize: 0)
  ) -> CGFloat {
    let location = tabLocation(rows: rows, plainTitles: plainTitles, font: font)
    let style = NSMutableParagraphStyle()
    style.tabStops = [NSTextTab(textAlignment: .right, location: location)]

    for (index, item) in items.enumerated() where index < rows.count {
      guard let item else { continue }
      let row = rows[index]
      item.title = row.title
      if let shortcut = row.shortcut, !shortcut.isEmpty {
        item.attributedTitle = NSAttributedString(
          string: row.title + "\t" + shortcut,
          attributes: [.font: font, .paragraphStyle: style]
        )
        item.toolTip = row.title + "：" + shortcut
      } else {
        item.attributedTitle = nil
        item.toolTip = nil
      }
    }
    return location
  }
}
