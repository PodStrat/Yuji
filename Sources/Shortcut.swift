import Carbon
import Cocoa
import IOKit.hidsystem

enum VoiceMode: String, CaseIterable {
  case dictate, translate, rewrite

  var title: String {
    switch self {
    case .dictate: "听写"
    case .translate: "翻译"
    case .rewrite: "语音指令"
    }
  }
}

let editorShortcutEvent: Int64 = 90731

enum ShortcutModifier: UInt16, Codable, CaseIterable {
  case fn = 63
  case leftControl = 59
  case rightControl = 62
  case leftOption = 58
  case rightOption = 61
  case leftShift = 56
  case rightShift = 60
  case leftCommand = 55
  case rightCommand = 54

  var title: String {
    switch self {
    case .fn: "Fn"
    case .leftControl: "左 Control"
    case .rightControl: "右 Control"
    case .leftOption: "左 ⌥"
    case .rightOption: "右 ⌥"
    case .leftShift: "左 ⇧"
    case .rightShift: "右 ⇧"
    case .leftCommand: "左 ⌘"
    case .rightCommand: "右 ⌘"
    }
  }

  var flag: CGEventFlags {
    switch self {
    case .fn: .maskSecondaryFn
    case .leftControl: .init(rawValue: UInt64(NX_DEVICELCTLKEYMASK))
    case .rightControl: .init(rawValue: UInt64(NX_DEVICERCTLKEYMASK))
    case .leftOption: .init(rawValue: UInt64(NX_DEVICELALTKEYMASK))
    case .rightOption: .init(rawValue: UInt64(NX_DEVICERALTKEYMASK))
    case .leftShift: .init(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK))
    case .rightShift: .init(rawValue: UInt64(NX_DEVICERSHIFTKEYMASK))
    case .leftCommand: .init(rawValue: UInt64(NX_DEVICELCMDKEYMASK))
    case .rightCommand: .init(rawValue: UInt64(NX_DEVICERCMDKEYMASK))
    }
  }
}

enum ShortcutAction: Equatable {
  case voice(VoiceMode)
  case clipboard
}

struct Shortcut: Codable, Hashable {
  var modifiers: Set<ShortcutModifier>
  var key: CGKeyCode? = nil

  var keyTitles: [String] {
    var parts = ShortcutModifier.allCases.filter(modifiers.contains).map(\.title)
    if let key { parts.append(Self.keyName(key)) }
    return parts
  }

  var title: String { keyTitles.joined(separator: " + ") }

  var menuTitle: String {
    var parts = ShortcutModifier.allCases.filter(modifiers.contains).map { modifier in
      switch modifier {
      case .leftControl: "左⌃"
      case .rightControl: "右⌃"
      default: modifier.title
      }
    }
    if let key { parts.append(Self.keyName(key)) }
    return parts.joined(separator: " + ")
  }

  var auxiliarySymbols: String? {
    let symbols = ShortcutModifier.allCases.filter(modifiers.contains).compactMap { modifier in
      modifier == .leftControl || modifier == .rightControl ? "⌃" : nil
    }
    return symbols.isEmpty ? nil : Array(Set(symbols)).joined(separator: " ")
  }

  var typingAction: String? {
    guard modifiers.isEmpty, let key else { return nil }
    switch key {
    case 36, 76: return "回车"
    case 48: return "使用 Tab"
    case 49: return "输入空格"
    case 51, 117: return "删除文字"
    default:
      if let name = Self.specialNames[key] {
        return name.hasPrefix("数字键盘 ") ? "输入「" + name.dropFirst("数字键盘 ".count) + "」" : nil
      }
      return "输入「" + Self.keyName(key) + "」"
    }
  }

  private static let specialNames: [CGKeyCode: String] = [
    36: "Return", 48: "Tab", 49: "空格", 51: "Delete", 57: "Caps Lock", 64: "F17",
    65: "数字键盘 .", 67: "数字键盘 *", 69: "数字键盘 +", 71: "Clear", 72: "音量+", 73: "音量−",
    74: "静音", 75: "数字键盘 /", 76: "数字键盘 Enter", 78: "数字键盘 −", 79: "F18", 80: "F19",
    81: "数字键盘 =", 82: "数字键盘 0", 83: "数字键盘 1", 84: "数字键盘 2", 85: "数字键盘 3",
    86: "数字键盘 4", 87: "数字键盘 5", 88: "数字键盘 6", 89: "数字键盘 7", 90: "F20",
    91: "数字键盘 8", 92: "数字键盘 9", 96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8",
    101: "F9", 103: "F11", 105: "F13", 106: "F16", 107: "F14", 109: "F10", 111: "F12",
    113: "F15", 114: "Help", 115: "Home", 116: "Page Up", 117: "向前删除", 118: "F4",
    119: "End", 120: "F2", 121: "Page Down", 122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑",
  ]

  private static func keyName(_ key: CGKeyCode) -> String {
    if let name = specialNames[key] { return name }
    return withKeyboardLayout { character(for: key, layout: $0, modifiers: 0)?.uppercased() }
      ?? "按键 \(key)"
  }

  static func commandKey(for letter: String) -> CGKeyCode? {
    withKeyboardLayout { layout in
      (0..<128).first {
        character(for: $0, layout: layout, modifiers: UInt32(cmdKey >> 8))?.lowercased() == letter
      }
    }
  }

  private static func withKeyboardLayout<T>(_ read: (UnsafePointer<UCKeyboardLayout>) -> T?) -> T? {
    let current = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
    let fallback = TISCopyCurrentASCIICapableKeyboardLayoutInputSource().takeRetainedValue()
    for source in [current, fallback] {
      if let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) {
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        let layout = UnsafeRawPointer(CFDataGetBytePtr(data)!).assumingMemoryBound(to: UCKeyboardLayout.self)
        if let result = read(layout) { return result }
      }
    }
    return nil
  }

  private static func character(
    for key: CGKeyCode, layout: UnsafePointer<UCKeyboardLayout>, modifiers: UInt32
  ) -> String? {
    var state: UInt32 = 0
    var count = 0
    var chars = [UniChar](repeating: 0, count: 8)
    guard UCKeyTranslate(layout, key, UInt16(kUCKeyActionDisplay), modifiers, UInt32(LMGetKbdType()),
      OptionBits(kUCKeyTranslateNoDeadKeysMask), &state, chars.count, &count, &chars) == noErr,
      count > 0 else { return nil }
    return String(utf16CodeUnits: chars, count: count)
  }
}

struct ShortcutBindings: Codable, Equatable {
  var dictate = Shortcut(modifiers: [.fn])
  var translate = Shortcut(modifiers: [.fn, .leftShift])
  var rewrite: Shortcut? = Self.defaultRewrite
  var clipboard: Shortcut? = Self.defaultClipboard
  private static let defaultRewrite = Shortcut(modifiers: [.fn], key: UInt16(kVK_Space))
  private static let defaultClipboard = Shortcut(modifiers: [.fn], key: UInt16(kVK_ANSI_V))

  private enum CodingKeys: String, CodingKey { case dictate, translate, rewrite, clipboard }

  init() {}

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    dictate = try values.decode(Shortcut.self, forKey: .dictate)
    translate = try values.decode(Shortcut.self, forKey: .translate)
    if values.contains(.rewrite) {
      rewrite = try values.decodeIfPresent(Shortcut.self, forKey: .rewrite)
    } else if Self.defaultRewrite == dictate || Self.defaultRewrite == translate {
      rewrite = nil
    }
    if values.contains(.clipboard) {
      clipboard = try values.decodeIfPresent(Shortcut.self, forKey: .clipboard)
    } else if Self.defaultClipboard == dictate || Self.defaultClipboard == translate
      || Self.defaultClipboard == rewrite
    {
      clipboard = nil
    }
  }

  func encode(to encoder: Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(dictate, forKey: .dictate)
    try values.encode(translate, forKey: .translate)
    try values.encode(rewrite, forKey: .rewrite)
    try values.encode(clipboard, forKey: .clipboard)
  }

  subscript(mode: VoiceMode) -> Shortcut? {
    switch mode {
    case .dictate: dictate
    case .translate: translate
    case .rewrite: rewrite
    }
  }

  mutating func set(_ shortcut: Shortcut, for mode: VoiceMode) {
    switch mode {
    case .dictate: dictate = shortcut
    case .translate: translate = shortcut
    case .rewrite: rewrite = shortcut
    }
  }
}
