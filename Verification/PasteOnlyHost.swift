// Build as a macOS app with bundle identifier local.yuji.paste-only.
// The test reads the draft via AXHelp. The app gets neither AXValue nor a caret.
import AppKit

final class PasteOnlyEditor: NSView {
  private var draft = ""

  override var acceptsFirstResponder: Bool { true }
  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
  override func accessibilityHelp() -> String? { draft }
  override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "v"
    else { return super.performKeyEquivalent(with: event) }
    if let text = NSPasteboard.general.string(forType: .string) { draft += text }
    return true
  }
}

final class StaleValueEditor: NSView {
  private var draft = ""
  private var exposedValue = ""
  private var caret = 0

  override var acceptsFirstResponder: Bool { true }
  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
  override func accessibilityHelp() -> String? { draft }
  override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }
  override func accessibilityValue() -> Any? { exposedValue }
  override func setAccessibilityValue(_ accessibilityValue: Any?) {
    if let text = accessibilityValue as? String {
      draft = text
      exposedValue = text
      caret = (text as NSString).length
    }
  }
  override func accessibilitySelectedText() -> String? { "" }
  override func setAccessibilitySelectedText(_ accessibilitySelectedText: String?) {}
  override func accessibilitySelectedTextRange() -> NSRange { NSRange(location: caret, length: 0) }
  override func setAccessibilitySelectedTextRange(_ accessibilitySelectedTextRange: NSRange) {
    caret = max(0, min((draft as NSString).length, accessibilitySelectedTextRange.location))
  }
  override func accessibilityNumberOfCharacters() -> Int { (exposedValue as NSString).length }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "v"
    else { return super.performKeyEquivalent(with: event) }
    guard let text = NSPasteboard.general.string(forType: .string) else { return true }
    if text == "SWALLOW_COMPOSITION" { return true }
    let wasEmpty = draft.isEmpty
    draft += text
    caret = (draft as NSString).length
    if wasEmpty { exposedValue = draft }
    return true
  }
}

@main struct PasteOnlyHost {
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let staleValue = CommandLine.arguments.contains("--with-stale-value-editor")
    let editor: NSView = staleValue ? StaleValueEditor() : PasteOnlyEditor()
    let window = NSWindow(contentRect: NSRect(x: 100, y: 120, width: 420, height: 180),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.title = staleValue ? "语记 · 滞后缓存验收" : "语记 · 无光标验收"
    window.contentView = editor
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(editor)
    app.activate(ignoringOtherApps: true)
    app.run()
  }
}
