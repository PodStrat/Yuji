import AppKit
import Foundation

struct VoiceError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

let now = { ProcessInfo.processInfo.systemUptime }

@main struct TargetDeliveryChecks {
  @MainActor static func main() throws {
    func require(_ condition: Bool, _ message: String) throws {
      if !condition {
        throw NSError(
          domain: "TargetDeliveryChecks", code: 1,
          userInfo: [NSLocalizedDescriptionKey: message])
      }
    }

    // 1. EditTarget.expectedInsertion
    try require(
      EditTarget.expectedInsertion("你好", at: NSRange(location: 0, length: 0), in: "") == "你好",
      "Empty box expectedInsertion failed")
    try require(
      EditTarget.expectedInsertion("B", at: NSRange(location: 1, length: 0), in: "AC") == "ABC",
      "In-bounds insertion expectedInsertion failed")
    try require(
      EditTarget.expectedInsertion("X", at: NSRange(location: 1, length: 2), in: "ABCD") == "AXD",
      "Selection replacement expectedInsertion failed")
    let staleInitial = String(repeating: "字", count: 18)
    try require(
      EditTarget.expectedInsertion("新内容", at: NSRange(location: 84, length: 0), in: staleInitial) == nil,
      "Stale AXValue range should yield nil expectedInsertion")
    try require(
      EditTarget.expectedInsertion("新内容", at: nil, in: staleInitial) == nil,
      "Nil range should yield nil expectedInsertion")
    try require(
      EditTarget.expectedInsertion("新内容", at: NSRange(location: 0, length: 0), in: nil) == nil,
      "Nil initial should yield nil expectedInsertion")

    // 2. EditTarget.staleValueCaretAdvanced
    let draft66 = String(repeating: "啊", count: 66)
    let draft14 = String(repeating: "哦", count: 14)

    // First freeze: 18 + 66 -> 84 > 18 (both Chromium and non-Chromium)
    for isChromium in [false, true] {
      try require(
        EditTarget.staleValueCaretAdvanced(
          draft66, from: NSRange(location: 18, length: 0), initial: staleInitial,
          to: NSRange(location: 84, length: 0), currentInitial: staleInitial,
          isChromium: isChromium, allowInBoundsAdvance: true),
        "First freeze (isChromium=\(isChromium)) should verify caret advance past stale AXValue")
    }

    // Subsequent frozen paste: 84 + 14 -> 98 > 18
    try require(
      EditTarget.staleValueCaretAdvanced(
        draft14, from: NSRange(location: 84, length: 0), initial: staleInitial,
        to: NSRange(location: 98, length: 0), currentInitial: staleInitial,
        isChromium: true, allowInBoundsAdvance: true),
      "Subsequent frozen paste should verify caret advance")

    // 1-char past-end paste: 18 + 1 -> 19 > 18
    try require(
      EditTarget.staleValueCaretAdvanced(
        "A", from: NSRange(location: 18, length: 0), initial: staleInitial,
        to: NSRange(location: 19, length: 0), currentInitial: staleInitial,
        isChromium: false, allowInBoundsAdvance: false),
      "1-char past-end paste should verify caret advance")

    // Middle-of-text Chromium multi-char paste: 20 + 14 -> 34 <= 100
    let longStale = String(repeating: "文", count: 100)
    try require(
      EditTarget.staleValueCaretAdvanced(
        draft14, from: NSRange(location: 20, length: 0), initial: longStale,
        to: NSRange(location: 34, length: 0), currentInitial: longStale,
        isChromium: true, allowInBoundsAdvance: true),
      "In-bounds Chromium multi-char dictation paste should verify caret advance")

    // Middle-of-text non-Chromium -> false
    try require(
      !EditTarget.staleValueCaretAdvanced(
        draft14, from: NSRange(location: 20, length: 0), initial: longStale,
        to: NSRange(location: 34, length: 0), currentInitial: longStale,
        isChromium: false, allowInBoundsAdvance: true),
      "In-bounds non-Chromium paste should not verify via stale caret")

    // Middle-of-text rewrite (allowInBoundsAdvance == false) -> false
    try require(
      !EditTarget.staleValueCaretAdvanced(
        draft14, from: NSRange(location: 20, length: 0), initial: longStale,
        to: NSRange(location: 34, length: 0), currentInitial: longStale,
        isChromium: true, allowInBoundsAdvance: false),
      "In-bounds rewrite should not verify via stale caret")

    // Single-char in-bounds Right Arrow (20, 0) -> (21, 0) with 1-char text -> false
    try require(
      !EditTarget.staleValueCaretAdvanced(
        "A", from: NSRange(location: 20, length: 0), initial: longStale,
        to: NSRange(location: 21, length: 0), currentInitial: longStale,
        isChromium: true, allowInBoundsAdvance: true),
      "Single-char in-bounds advance must not false-positive")

    // Same-length selection collapse (20, 5) -> (25, 0) with 5-char text -> false
    try require(
      !EditTarget.staleValueCaretAdvanced(
        "ABCDE", from: NSRange(location: 20, length: 5), initial: longStale,
        to: NSRange(location: 25, length: 0), currentInitial: longStale,
        isChromium: true, allowInBoundsAdvance: true),
      "Same-length selection collapse must not false-positive")

    // initial == nil or currentInitial == nil -> false
    try require(
      !EditTarget.staleValueCaretAdvanced(
        draft14, from: NSRange(location: 20, length: 0), initial: nil,
        to: NSRange(location: 34, length: 0), currentInitial: longStale,
        isChromium: true, allowInBoundsAdvance: true),
      "Nil initial must return false")
    try require(
      !EditTarget.staleValueCaretAdvanced(
        draft14, from: NSRange(location: 20, length: 0), initial: longStale,
        to: NSRange(location: 34, length: 0), currentInitial: nil,
        isChromium: true, allowInBoundsAdvance: true),
      "Nil currentInitial must return false")

    // currentInitial != initial -> false
    try require(
      !EditTarget.staleValueCaretAdvanced(
        draft14, from: NSRange(location: 18, length: 0), initial: staleInitial,
        to: NSRange(location: 32, length: 0), currentInitial: staleInitial + "x",
        isChromium: true, allowInBoundsAdvance: true),
      "Changed AXValue must return false")

    // Unchanged caret, wrong delta, non-zero selection length, empty text -> false
    try require(
      !EditTarget.staleValueCaretAdvanced(
        draft14, from: NSRange(location: 18, length: 0), initial: staleInitial,
        to: NSRange(location: 18, length: 0), currentInitial: staleInitial,
        isChromium: true, allowInBoundsAdvance: true),
      "Unchanged caret must return false")
    try require(
      !EditTarget.staleValueCaretAdvanced(
        draft14, from: NSRange(location: 18, length: 0), initial: staleInitial,
        to: NSRange(location: 31, length: 0), currentInitial: staleInitial,
        isChromium: true, allowInBoundsAdvance: true),
      "Wrong caret delta must return false")
    try require(
      !EditTarget.staleValueCaretAdvanced(
        draft14, from: NSRange(location: 18, length: 0), initial: staleInitial,
        to: NSRange(location: 32, length: 1), currentInitial: staleInitial,
        isChromium: true, allowInBoundsAdvance: true),
      "Non-zero final selection length must return false")
    try require(
      !EditTarget.staleValueCaretAdvanced(
        "", from: NSRange(location: 18, length: 0), initial: staleInitial,
        to: NSRange(location: 18, length: 0), currentInitial: staleInitial,
        isChromium: true, allowInBoundsAdvance: true),
      "Empty text must return false")

    // 3. EditTarget.chromiumNodeID
    try require(
      EditTarget.chromiumNodeID("13859" as CFTypeRef) == "13859",
      "String ChromeAXNodeId failed")
    try require(
      EditTarget.chromiumNodeID("" as CFTypeRef) == nil,
      "Empty String ChromeAXNodeId should be nil")
    try require(
      EditTarget.chromiumNodeID(NSNumber(value: 24)) == "24",
      "NSNumber ChromeAXNodeId failed")
    try require(
      EditTarget.chromiumNodeID(nil) == nil,
      "Nil ChromeAXNodeId should be nil")

    print("PASS: TargetDeliveryChecks")
  }
}
