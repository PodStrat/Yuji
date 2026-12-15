// swiftc Sources/{Shortcut,BottomPanel,Overlay}.swift Verification/VoiceJourneyChecks.swift -o /tmp/yuji-journey && /tmp/yuji-journey
import AppKit

enum DraftDelivery {
  case inserted, pasteRequested, unverifiedRewriteCopied, unverifiedCompositionPaste, unchanged
  case partiallyPasted, copied, copyFailed, clipboardChanged, clipboardBackupUnavailable, rewriteRetained
}

@main @MainActor struct VoiceJourneyChecks {
  static func main() {
    for rate in [60, 120] {
      let dt = CGFloat(1) / CGFloat(rate)
      var journey = VoiceJourney()
      func waitForFrames(_ count: Int) {
        for _ in 0..<count { journey.advance(dt) }
      }
      waitForFrames(rate * 30)
      precondition(journey.position == 0)
      for completed in 1...3 {
        let stage = VoiceStage.recognizing(completed: completed, total: 3)
        let previous = journey.position
        journey.reach(stage)
        waitForFrames(1)
        precondition(previous < journey.position && journey.position < stage.stop)
        waitForFrames(rate * 30)
        precondition(journey.position == stage.stop)
      }
      journey.reach(.composing)
      waitForFrames(rate)
      let writing = journey.position
      journey.reach(.recognizing(completed: 1, total: 3))
      waitForFrames(rate * 60)
      precondition(journey.position == writing && writing < VoiceStage.delivering.stop)
      journey.reach(.delivering)
      waitForFrames(rate)
      precondition(journey.position == VoiceStage.delivering.stop && journey.position < 1)
      checkProgressRing(rate: rate, reduceMotion: false)
      checkProgressRing(rate: rate, reduceMotion: true)
      print("PASS at \(rate) Hz: stage stops, centered ring, checkmark, yellow clipboard and warning notice")
    }
    precondition(VoiceOverlay.feedback(for: .inserted) == .complete(.inserted))
    precondition(VoiceOverlay.feedback(for: .pasteRequested) == .complete(.inserted))
    precondition(VoiceOverlay.feedback(for: .copied) == .complete(.clipboard))
    precondition(VoiceOverlay.feedback(for: .unverifiedRewriteCopied) == .complete(.clipboard))
    precondition(
      VoiceOverlay.feedback(for: .unverifiedCompositionPaste)
        == .notice("未确认写入，可在识别历史查看", style: .warning))
  }

  private static func checkProgressRing(rate: Int, reduceMotion: Bool) {
    let bar = VoiceBar(frame: NSRect(x: 0, y: 0, width: 320, height: 64))
    bar.reduceMotionOverride = reduceMotion
    bar.configure(.listening(.dictate), animate: false)
    defer { bar.setActive(false) }
    guard let capsule = bar.layer?.sublayers?.first, let elements = capsule.sublayers?.first?.sublayers,
      let ring = elements.first(where: { $0.name == "voiceProgress" }) as? CAShapeLayer,
      let check = elements.first(where: { $0.name == "voiceCheck" }),
      let clipboard = elements.first(where: { $0.name == "voiceClipboard" })
    else { fatalError("Missing voice progress layers") }
    func centered(_ layer: CALayer) -> Bool {
      let frame = layer.convert(layer.bounds, to: bar.layer)
      return abs(frame.midX - bar.bounds.midX) < 0.001 && abs(frame.midY - capsule.frame.midY) < 0.001
    }
    func tick() {
      bar.advance(dt: 1 / CGFloat(rate))
      precondition(centered(capsule), "Off-center capsule: \(capsule.frame)")
    }

    let modes: [(BarPhase, BarPhase)] = [
      (.listening(.dictate), .thinking), (.listening(.translate), .thinking),
      (.listening(.rewrite), .rewriting), (.composeListening, .thinking), (.fileListening, .fileCommand)
    ]
    for (recording, processing) in modes {
      bar.configure(.notice("长稿未完整写入，可在识别历史查看", style: .warning), animate: false)
      bar.configure(recording, animate: true)
      for _ in 0..<(rate / 3) {
        tick()
        precondition(capsule.frame.size == CGSize(width: 108, height: 28))
        precondition(!elements.contains { ($0 as? CATextLayer)?.string != nil && $0.opacity > 0 })
      }
      if case .composeListening = recording { precondition(bar.toolTip == "请说要写什么") }
      precondition(elements.contains { $0.contents != nil && $0.opacity == 1 && centered($0) })
      bar.configure(processing, animate: true)
      for _ in 0..<(rate / 3) { tick() }
      precondition(capsule.frame.size == CGSize(width: 28, height: 28))
      precondition(ring.opacity == 1 && centered(ring) && check.opacity == 0 && clipboard.opacity == 0)
    }
    bar.configure(.listening(.dictate), animate: false)
    bar.configure(.thinking, animate: true)
    for frame in 0..<rate {
      if frame == rate / 2 {
        // The capsule closes even if recognition hasn't reported progress yet.
        precondition(capsule.frame.width == capsule.frame.height)
        bar.reach(.delivering)
      }
      tick()
      precondition(check.opacity == 0 && clipboard.opacity == 0 && ring.strokeEnd < 1)
    }
    precondition(ring.opacity > 0 && centered(ring))
    precondition(abs(ring.strokeEnd - VoiceStage.delivering.stop) < 0.001)

    func checkSuccess(_ result: VoiceBar.Completion) {
      let (icon, other) = result == .clipboard ? (clipboard, check) : (check, clipboard)
      bar.complete(result) {}
      var startedSmall = false, overshot = false
      for _ in 0..<(rate * 3 / 5) {
        tick()
        precondition(other.opacity == 0)
        guard icon.opacity > 0 else { continue }
        precondition(capsule.frame.width == capsule.frame.height && ring.strokeEnd == 1 && centered(icon))
        if icon.transform.m11 < 1 { startedSmall = true }
        if startedSmall && icon.transform.m11 > 1 { overshot = true }
      }
      precondition(icon.opacity == 1 && abs(icon.transform.m11 - 1) < 0.001)
      precondition(overshot == !reduceMotion)
    }

    let accent = ring.strokeColor
    checkSuccess(.clipboard)
    precondition(clipboard.contents != nil && bar.accessibilityLabel() == "已保留到剪贴板")
    guard let stroke = ring.strokeColor, let color = NSColor(cgColor: stroke)?.usingColorSpace(.sRGB)
    else { fatalError("Missing clipboard ring color") }
    precondition(color.redComponent > 0.9 && color.greenComponent > 0.75 && color.blueComponent < 0.35)

    bar.configure(.listening(.dictate), animate: false)
    checkSuccess(.inserted) // Insertion confirmed before the first progress frame.
    precondition(ring.strokeColor == accent)

    func checkPasteRequested(waitForCollapse: Bool) {
      bar.configure(.listening(.dictate), animate: false)
      bar.configure(.thinking, animate: true)
      if waitForCollapse {
        for _ in 0..<(rate / 3) { tick() }
        bar.reach(.delivering)
        for _ in 0..<(rate / 3) { tick() }
        precondition(abs(ring.strokeEnd - VoiceStage.delivering.stop) < 0.001)
      }
      guard case .complete(let result) = VoiceOverlay.feedback(for: .pasteRequested) else {
        fatalError("Expected completion animation for .pasteRequested")
      }
      var dismissed = false
      bar.complete(result) { dismissed = true }
      precondition(bar.accessibilityLabel() == "整理完成")
      var sawCheck = false
      for _ in 0..<rate {
        tick()
        if dismissed { break }
        if check.opacity > 0 {
          sawCheck = true
          precondition(capsule.frame.size == CGSize(width: 28, height: 28) && ring.strokeEnd == 1)
          precondition(centered(check) && clipboard.opacity == 0)
        }
      }
      precondition(sawCheck && dismissed && check.opacity == 1)
    }
    checkPasteRequested(waitForCollapse: true)
    checkPasteRequested(waitForCollapse: false)

    // .rewriting -> .rewritingParts must keep the progress ring & collapse state intact.
    bar.configure(.listening(.rewrite), animate: false)
    bar.configure(.rewriting, animate: true)
    for _ in 0..<(rate / 3) { tick() }
    bar.reach(.composing)
    for _ in 0..<(rate / 3) { tick() }
    let beforePartsStroke = ring.strokeEnd
    precondition(capsule.frame.size == CGSize(width: 28, height: 28) && beforePartsStroke > 0.5)
    bar.configure(.rewritingParts(1, 2), animate: true)
    precondition(capsule.frame.size == CGSize(width: 28, height: 28) && ring.strokeEnd == beforePartsStroke)
    precondition(bar.accessibilityLabel() == "改写中 1/2")
    var partsCheckFrames = 0
    bar.complete(.inserted) {}
    while check.opacity == 0 && partsCheckFrames < rate {
      tick()
      partsCheckFrames += 1
    }
    let partsCheckDelay = Double(partsCheckFrames) / Double(rate)
    precondition(check.opacity > 0 && partsCheckDelay < 0.15, "rewritingParts added extra collapse delay: \(partsCheckDelay)s")

    // Fast mid-collapse completion (~0.10s into collapse) overlaps ring fill with remaining collapse.
    bar.configure(.listening(.dictate), animate: false)
    bar.configure(.thinking, animate: true)
    let midCollapseFrames = max(1, Int((0.10 * Double(rate)).rounded()))
    for _ in 0..<midCollapseFrames { tick() }
    bar.complete(.inserted) {}
    var midCheckFrames = midCollapseFrames
    while check.opacity == 0 && midCheckFrames < rate {
      tick()
      midCheckFrames += 1
    }
    let totalMidDelay = Double(midCheckFrames) / Double(rate)
    precondition(
      check.opacity > 0 && capsule.frame.size == CGSize(width: 28, height: 28) && ring.strokeEnd == 1
        && totalMidDelay < 0.28,
      "Mid-collapse completion took too long: \(totalMidDelay)s")

    for style: VoiceNotice in [.info, .unchanged, .clipboard, .warning, .failure] {
      precondition(style.symbol != nil, "Missing notice symbol for \(style)")
    }
    let message = "长稿未完整写入，可在识别历史查看"
    bar.configure(.thinking, animate: false)
    bar.configure(.notice(message, style: .warning), animate: true)
    for _ in 0..<(rate / 2) {
      tick()
      precondition(check.opacity == 0 && clipboard.opacity == 0)
    }
    precondition(elements.contains { ($0 as? CATextLayer)?.string as? String == message && $0.opacity == 1 })
  }
}
