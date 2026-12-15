import AppKit
import QuartzCore

enum BarPhase {
  case listening(VoiceMode), composeListening
  case thinking
  case rewriting
  case rewritingParts(Int, Int)
  case fileListening, fileCommand
  case notice(String, style: VoiceNotice = .info)
}

enum VoiceNotice {
  case info, unchanged, clipboard, warning, failure

  var symbol: NSImage? {
    let (name, color): (String, NSColor) = switch self {
    case .info: ("info.circle", BottomPanelStyle.blue)
    case .unchanged: ("equal.circle", .lightGray)
    case .clipboard: ("list.clipboard", BottomPanelStyle.clipboardYellow)
    case .warning: ("exclamationmark.circle", BottomPanelStyle.amber)
    case .failure: ("xmark.circle", BottomPanelStyle.coral)
    }
    let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
      .applying(.init(paletteColors: [color]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
  }
}

// The ring follows confirmed stages. Leave a gap until delivery completes.
enum VoiceStage {
  case recognizing(completed: Int, total: Int)
  case composing
  case delivering

  var stop: CGFloat {
    switch self {
    case .recognizing(let done, let total):
      return total > 0 ? 0.55 * CGFloat(done) / CGFloat(total) : 0
    case .composing: return 0.65
    case .delivering: return 0.88
    }
  }
}

struct VoiceJourney {
  private(set) var position: CGFloat = 0
  private var start: CGFloat = 0
  private var target: CGFloat = 0
  private var elapsed: CGFloat = 0

  mutating func reach(_ stage: VoiceStage) {
    guard stage.stop > target else { return }
    start = position
    target = stage.stop
    elapsed = 0
  }

  mutating func advance(_ dt: CGFloat) {
    guard position < target else { return }
    elapsed += dt
    let u = min(1, elapsed / 0.24)
    position = u == 1 ? target : start + (target - start) * u * u * (3 - 2 * u)
  }
}

struct VoiceSample {
  var level: Float
  var low: Float
  var mid: Float
  var high: Float
  static let silent = VoiceSample(level: 0, low: 0, mid: 0, high: 0)
}

private extension VoiceMode {
  func symbol(file: Bool) -> NSImage? {
    let name: String
    switch self {
    case .dictate: name = "mic.fill"
    case .translate: name = "translate"
    case .rewrite: name = file ? "doc" : "square.and.pencil"
    }
    let image = NSImage(systemSymbolName: name, accessibilityDescription: title)
      ?? NSImage(systemSymbolName: "character.bubble", accessibilityDescription: title)
    let config = NSImage.SymbolConfiguration(pointSize: self == .translate ? 11 : 12, weight: .semibold)
      .applying(.init(paletteColors: [.white]))
    return image?.withSymbolConfiguration(config)
  }

  var accent: NSColor {
    switch self {
    case .dictate: BottomPanelStyle.mint
    case .translate: BottomPanelStyle.blue
    case .rewrite: BottomPanelStyle.amber
    }
  }
}

private struct BarContent: Equatable {
  enum Kind { case listening, progress, notice }
  let kind: Kind
  let mode: VoiceMode
  let title: String
  var fileInput = false
  var noticeStyle: VoiceNotice?

  init(_ phase: BarPhase, previous: BarContent?) {
    switch phase {
    case .listening(let mode):
      kind = .listening
      self.mode = mode
      // Prompts belong in the tooltip and accessibility label only.
      title = mode == .rewrite ? "请说改写要求" : mode.title
    case .composeListening:
      kind = .listening
      mode = .rewrite
      title = "请说要写什么"
    case .thinking:
      kind = .progress
      mode = previous?.mode ?? .dictate
      title = mode == .translate ? "翻译中" : (mode == .rewrite ? "生成中" : "整理中")
    case .rewriting:
      kind = .progress
      mode = .rewrite
      title = "改写中"
    case .rewritingParts(let done, let total):
      kind = .progress
      mode = .rewrite
      title = "改写中 \(done)/\(total)"
    case .fileListening:
      kind = .listening
      mode = .rewrite
      fileInput = true
      title = "请说处理要求"
    case .fileCommand:
      kind = .progress
      fileInput = true
      mode = .rewrite
      title = "正在识别文件操作"
    case .notice(let message, let style):
      kind = .notice
      noticeStyle = style
      mode = .dictate
      title = message
    }
  }

  var accessibilityLabel: String {
    if fileInput && kind == .progress { return title + "，点击取消" }
    guard kind == .listening else { return title }
    return "正在录音，" + title + "，左侧取消，右侧完成"
  }
}

private struct VoiceMeter {
  // Each column uses a short, fixed delay measured from the centre, independent of refresh rate.
  private static let weights: [CGFloat] = [
    0.24, 0.49, 0.37, 0.78, 0.55, 0.92, 1, 0.61, 0.85, 0.52, 0.74, 0.42, 0.23,
  ]
  static let count = weights.count
  private var history = Array(repeating: VoiceSample.silent, count: count / 2 + 2)
  private var head = 0
  private var elapsed: CGFloat = 0
  private(set) var levels = Array(repeating: CGFloat.zero, count: count)

  mutating func update(_ sample: VoiceSample, dt: CGFloat, reduceMotion: Bool) {
    elapsed += dt
    while elapsed >= 1 / 60 {
      head = (head + 1) % history.count
      history[head] = sample
      elapsed -= 1 / 60
    }
    for i in levels.indices {
      let offset = i - Self.count / 2
      let delay = reduceMotion ? 0 : abs(offset) + (offset < 0 ? 1 : 0)
      let input = delay == 0 ? sample : history[(head + history.count - delay) % history.count]
      let band: Float
      switch (i + 1) % 3 {
      case 0: band = input.high
      case 1: band = input.low
      default: band = input.mid
      }
      // The input is already logarithmic. Keep quieter syllables visible without flattening peaks.
      let energy = max(0, CGFloat(input.level * 0.38 + band * 1.28) - 0.04)
      let target = Self.weights[i] * min(1, energy * (0.32 + 0.85 * energy))
      let tau: CGFloat = target > levels[i] ? 0.018 : 0.060
      levels[i] += (target - levels[i]) * (1 - exp(-dt / tau))
    }
  }
}

private final class DisplayLinkProxy: NSObject {
  weak var target: VoiceBar?
  init(_ target: VoiceBar) { self.target = target }
  @objc func tick(_ link: CADisplayLink) { target?.stepFrame(link) }
}

final class VoiceBar: NSView {
  enum Completion {
    case inserted, clipboard

    var label: String { self == .clipboard ? "已保留到剪贴板" : "整理完成" }
    var holdDuration: CGFloat { self == .clipboard ? 1.05 : 0.44 }
  }

  fileprivate static let panelSize = NSSize(width: 320, height: Metrics.height + 2 * BottomPanelPlacement.gap)
  var cancel: () -> Void = {}
  var finish: () -> Void = {}
  var sampleProvider: (() -> VoiceSample)?
  var onFrame: ((Double) -> Void)?

  private enum Metrics {
    static let height: CGFloat = 28
    static let recordingWidth: CGFloat = 108
    static let cancelFill = NSColor(white: 1, alpha: 0.13)
    static let buttonSize: CGFloat = 20
    static let transitionDuration: CGFloat = 0.24
    static let ringFillDuration: CGFloat = 0.09
    static let columnWidth: CGFloat = 2
    static let step: CGFloat = 3.5
    static let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    static let symbolWidth: CGFloat = 20
  }

  private struct Layout {
    var width: CGFloat
    var titleX: CGFloat
    var titleWidth: CGFloat
    var listening: CGFloat
    var notice: CGFloat
    var ring: CGFloat

    init(content: BarContent, maxWidth: CGFloat) {
      listening = content.kind == .listening ? 1 : 0
      notice = content.kind == .notice ? 1 : 0
      ring = content.kind == .progress ? 1 : 0
      let trailing: CGFloat
      switch content.kind {
      case .progress:
        width = Metrics.height
        titleX = width / 2
        titleWidth = 0
        return
      case .listening:
        width = min(maxWidth, Metrics.recordingWidth)
        titleWidth = Metrics.symbolWidth
        titleX = (width - titleWidth) / 2
        return
      case .notice:
        titleX = 30
        trailing = 12
      }
      let labelWidth = (content.title as NSString).size(withAttributes: [.font: Metrics.font]).width + 1
      width = min(maxWidth, 2 * ceil((titleX + labelWidth + trailing) / 2))
      titleWidth = max(0, width - titleX - trailing)
    }

    func interpolated(to end: Layout, progress: CGFloat) -> Layout {
      func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * progress }
      var result = self
      result.width = mix(width, end.width)
      result.titleX = mix(titleX, end.titleX)
      result.titleWidth = mix(titleWidth, end.titleWidth)
      result.listening = mix(listening, end.listening)
      result.notice = mix(notice, end.notice)
      result.ring = mix(ring, end.ring)
      return result
    }
  }

  private let capsule = CALayer()
  fileprivate var visibleSize: CGSize { capsule.frame.size }
  private let surface = CAGradientLayer()
  private let title = CATextLayer()
  private let outgoingTitle = CATextLayer()
  private let modeIcon = CALayer()
  private let columns = (0..<VoiceMeter.count).map { _ in CALayer() }
  private let noticeIcon = CALayer()
  private let cancelButton = CAShapeLayer()
  private let finishButton = CAShapeLayer()
  private let ringTrack = CAShapeLayer()
  private let ringProgress = CAShapeLayer()
  private let completionCheck = CAShapeLayer()
  private let clipboardIcon = CALayer()
  private var journey = VoiceJourney()
  private var completion: (result: Completion, arrival: CGFloat)?
  private var dismissAfterCompletion: (() -> Void)?

  private var content: BarContent?
  private var startLayout: Layout?
  private var endLayout: Layout?
  private var transition: CGFloat = 1
  private var outgoingOpacity: Float = 0
  private var entryProgress: CGFloat = 1
  private var processingTime: CGFloat = 0
  private var meterState = VoiceMeter()
  private var targetSample = VoiceSample.silent
  private var trackingArea: NSTrackingArea?
  private enum Control { case cancel, finish }
  private var hovered: Control? { didSet { if hovered != oldValue { updateButtons() } } }
  private var pressed: Control? { didSet { if pressed != oldValue { updateButtons() } } }
  private var displayLink: CADisplayLink?
  private var lastTickTime: Double = 0
  private var activeRunning = false

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    setupLayers()
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
  }

  required init?(coder: NSCoder) { nil }
  deinit { stopDisplayLink() }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(
      rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
      owner: self, userInfo: nil)
    addTrackingArea(area)
    trackingArea = area
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    updateBackingScale()
    if activeRunning {
      stopDisplayLink()
      if window != nil { startDisplayLink() }
    }
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateBackingScale()
  }

  private func updateBackingScale() {
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    for item in [capsule, surface] + (surface.sublayers ?? []) {
      item.contentsScale = scale
    }
    if let content, content.kind == .listening { setSymbol(content.mode.symbol(file: content.fileInput), on: modeIcon) }
    if let style = content?.noticeStyle { setSymbol(style.symbol, on: noticeIcon) }
    let config = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
      .applying(.init(paletteColors: [BottomPanelStyle.clipboardYellow]))
    if let clipboard = NSImage(systemSymbolName: "list.clipboard", accessibilityDescription: nil)?
      .withSymbolConfiguration(config) {
      setSymbol(clipboard, on: clipboardIcon)
      // Center the symbol, excluding the extra space above its clip.
      clipboardIcon.contentsRect.origin.y = clipboard.alignmentRect.midY / clipboard.size.height - 0.5
    }
    render(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
  }

  private func setSymbol(_ image: NSImage?, on icon: CALayer) {
    guard let image else { return }
    let scale = icon.contentsScale
    let size = CGSize(width: ceil(image.size.width * scale) / scale,
                      height: ceil(image.size.height * scale) / scale)
    icon.bounds = CGRect(origin: .zero, size: size)
    icon.contents = image.layerContents(forContentsScale: scale)
  }

  private func setupLayers() {
    capsule.shadowColor = NSColor.black.cgColor
    capsule.shadowOpacity = Float(BottomPanelStyle.shadowOpacity)
    capsule.shadowRadius = BottomPanelStyle.shadowRadius
    capsule.shadowOffset = CGSize(width: 0, height: -BottomPanelStyle.shadowDrop)
    layer?.addSublayer(capsule)

    surface.cornerRadius = Metrics.height / 2
    surface.masksToBounds = true
    surface.colors = BottomPanelStyle.surface.map(\.cgColor)
    surface.borderWidth = BottomPanelStyle.borderWidth
    surface.borderColor = BottomPanelStyle.border.cgColor
    capsule.addSublayer(surface)

    surface.addSublayer(modeIcon)
    for text in [outgoingTitle, title] {
      text.font = Metrics.font
      text.fontSize = Metrics.font.pointSize
      text.foregroundColor = BottomPanelStyle.foreground.cgColor
      text.truncationMode = .middle
      surface.addSublayer(text)
    }
    for column in columns {
      column.cornerRadius = Metrics.columnWidth / 2
      surface.addSublayer(column)
    }
    surface.addSublayer(noticeIcon)
    for button in [cancelButton, finishButton] {
      button.bounds = CGRect(x: 0, y: 0, width: Metrics.buttonSize, height: Metrics.buttonSize)
      button.cornerRadius = Metrics.buttonSize / 2
      button.fillColor = nil
      button.lineWidth = 1.7
      button.lineCap = .round
      button.lineJoin = .round
      surface.addSublayer(button)
    }
    let circle = CGMutablePath()
    let center = CGPoint(x: Metrics.buttonSize / 2, y: Metrics.buttonSize / 2)
    circle.addArc(center: center, radius: 9.5, startAngle: .pi / 2, endAngle: -.pi * 1.5, clockwise: true)
    for shape in [ringTrack, ringProgress, completionCheck] {
      shape.bounds = finishButton.bounds
      shape.fillColor = nil
      shape.lineWidth = 2
      shape.lineCap = .round
      shape.lineJoin = .round
      shape.opacity = 0
      surface.addSublayer(shape)
    }
    ringTrack.path = circle
    ringTrack.strokeColor = NSColor(white: 1, alpha: 0.18).cgColor
    ringProgress.name = "voiceProgress"
    ringProgress.path = circle
    completionCheck.name = "voiceCheck"
    clipboardIcon.name = "voiceClipboard"
    clipboardIcon.opacity = 0
    surface.addSublayer(clipboardIcon)

    let cross = CGMutablePath()
    cross.move(to: CGPoint(x: 6.5, y: 6.5))
    cross.addLine(to: CGPoint(x: 13.5, y: 13.5))
    cross.move(to: CGPoint(x: 6.5, y: 13.5))
    cross.addLine(to: CGPoint(x: 13.5, y: 6.5))
    cancelButton.path = cross
    cancelButton.strokeColor = NSColor.white.cgColor
    cancelButton.backgroundColor = Metrics.cancelFill.cgColor

    let check = CGMutablePath()
    check.move(to: CGPoint(x: 5.5, y: 10))
    check.addLine(to: CGPoint(x: 8.5, y: 7))
    check.addLine(to: CGPoint(x: 14.5, y: 13))
    completionCheck.path = check
    finishButton.path = CGPath(roundedRect: finishButton.bounds.insetBy(dx: 6.25, dy: 6.25),
                               cornerWidth: 1.6, cornerHeight: 1.6, transform: nil)
    finishButton.borderWidth = 1.4
    finishButton.fillColor = NSColor.white.cgColor
    finishButton.borderColor = NSColor.white.cgColor
    finishButton.backgroundColor = NSColor(white: 1, alpha: 0.09).cgColor
    updateBackingScale()
  }

  func setActive(_ active: Bool) {
    activeRunning = active
    if active {
      startDisplayLink()
    } else {
      stopDisplayLink()
      hovered = nil
      pressed = nil
    }
  }

  private func startDisplayLink() {
    guard window != nil, displayLink == nil else { return }
    let link = self.displayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    link.add(to: .main, forMode: .common)
    displayLink = link
  }

  private func stopDisplayLink() {
    displayLink?.invalidate()
    displayLink = nil
    lastTickTime = 0
  }

  private var currentLayout: Layout? {
    guard let startLayout, let endLayout else { return nil }
    if transition == 1 { return endLayout }
    let eased = transition * transition * (3 - 2 * transition)
    if endLayout.ring == 1 { return startLayout.interpolated(to: endLayout, progress: eased) }
    // Make room before a longer title appears, or wait for it to fade before contracting.
    let expanding = endLayout.titleWidth > startLayout.titleWidth
    let progress = expanding ? 1 - pow(1 - eased, 2) : eased * eased
    return startLayout.interpolated(to: endLayout, progress: progress)
  }

  func configure(_ phase: BarPhase, animate: Bool) {
    let previous = activeRunning && completion == nil ? content : nil
    completion = nil
    dismissAfterCompletion = nil
    let next = BarContent(phase, previous: previous)
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let animated = animate && !reduceMotion
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    let compact = next.kind == .listening
    let maxWidth = compact ? min(BottomPanelStyle.fileWidth, bounds.width - 24) : bounds.width - 24
    let layout = Layout(content: next, maxWidth: maxWidth)
    // A new recording must not inherit the width or text of a pending notice.
    let changed = previous != nil && previous != next
    let sameProgressChrome = previous?.kind == .progress && next.kind == .progress
      && previous?.mode == next.mode && previous?.fileInput == next.fileInput
    let morph = changed && !(previous?.kind == .notice && compact)
    if (changed && !sameProgressChrome) || previous == nil || !animated {
      startLayout = morph ? currentLayout : layout
      endLayout = layout
      transition = animated && morph ? 0 : 1
      entryProgress = animated && previous == nil ? 0 : 1
      if title.opacity >= outgoingTitle.opacity {
        outgoingTitle.string = title.string
        outgoingTitle.bounds = title.bounds
      }
      outgoingOpacity = max(title.opacity, outgoingTitle.opacity)
      if next.kind == .listening { setSymbol(next.mode.symbol(file: next.fileInput), on: modeIcon) }
      if let style = next.noticeStyle { setSymbol(style.symbol, on: noticeIcon) }
      title.string = next.kind == .notice ? next.title : nil
      title.bounds = CGRect(x: 0, y: 0, width: layout.titleWidth, height: 16)
      let accent = next.mode.accent.cgColor
      if next.kind == .progress {
        ringProgress.strokeColor = accent
        completionCheck.strokeColor = accent
        journey = VoiceJourney()
      }
      for column in columns { column.backgroundColor = accent }
      processingTime = 0
    }
    if previous?.kind != .listening || next.kind != .listening {
      targetSample = .silent
      // Freeze the last shape while it contracts. A fresh capture always starts silent.
      if next.kind == .listening { meterState = VoiceMeter() }
      hovered = nil
      pressed = nil
    }
    content = next
    setAccessibilityLabel(next.accessibilityLabel)
    toolTip = compact ? next.title : (next.fileInput ? "取消文件操作" : nil)
    render(reduceMotion: reduceMotion)
    setActive(true)
  }

  func reach(_ stage: VoiceStage) {
    guard activeRunning, content?.kind == .progress, completion == nil else { return }
    journey.reach(stage)
    switch stage {
    case .recognizing(let done, let total):
      setAccessibilityLabel("正在识别语音，已完成\(done)段，共\(total)段")
    case .composing: setAccessibilityLabel(content?.accessibilityLabel)
    case .delivering: setAccessibilityLabel("正在写入")
    }
  }

  func meter(_ input: Float) {
    meter(VoiceSample(level: input, low: input * 1.05, mid: input * 0.94, high: (input - 0.14) * 1.15))
  }

  func meter(_ sample: VoiceSample) {
    targetSample = sample
    if displayLink == nil { advance(dt: 1 / 60) }
  }

  fileprivate func stepFrame(_ link: CADisplayLink) {
    let t = link.targetTimestamp
    let dt = t - (lastTickTime > 0 ? lastTickTime : link.timestamp)
    lastTickTime = t
    onFrame?(t)
    if content?.kind == .listening, let sampleProvider {
      targetSample = sampleProvider()
    }
    advance(dt: max(1 / 240, min(1 / 24, dt)))
  }

  func advance(dt: CGFloat) {
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let settled = entryProgress == 1 && transition == 1
    entryProgress = reduceMotion ? 1 : min(1, entryProgress + dt / 0.16)
    transition = reduceMotion ? 1 : min(1, transition + dt / Metrics.transitionDuration)
    if content?.kind == .listening {
      meterState.update(targetSample, dt: dt, reduceMotion: reduceMotion)
    } else if content?.kind != .notice {
      processingTime += dt
      if content?.kind == .progress {
        if !reduceMotion && processingTime >= Metrics.transitionDuration { transition = 1 }
        journey.advance(reduceMotion ? 1 : dt)
      }
    }
    render(reduceMotion: reduceMotion, settled: settled)
    if let completion, processingTime - completion.arrival >= completion.result.holdDuration,
      let dismiss = dismissAfterCompletion {
      dismissAfterCompletion = nil
      dismiss()
    }
    if entryProgress == 1, transition == 1, content?.kind == .notice, onFrame == nil {
      stopDisplayLink()
    }
  }

  private func render(reduceMotion: Bool, settled: Bool = false) {
    guard let layout = currentLayout else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    if layout.ring > 0 {
      renderProgress(layout, reduceMotion: reduceMotion)
    } else if !settled {
      ringTrack.opacity = 0
      ringProgress.opacity = 0
      completionCheck.opacity = 0
      clipboardIcon.opacity = 0
    }
    if !settled || layout.listening > 0 { renderMeter(layout) }
    if settled { return }

    let y = Metrics.height / 2
    let width = layout.width
    let remaining = pow(1 - entryProgress, 3)
    let scale = 1 - 0.06 * remaining
    let size = CGSize(width: width, height: Metrics.height)
    if capsule.bounds.size != size {
      capsule.bounds = CGRect(origin: .zero, size: size)
      surface.frame = capsule.bounds
      capsule.shadowPath = CGPath(roundedRect: capsule.bounds, cornerWidth: y, cornerHeight: y, transform: nil)
    }
    capsule.position = CGPoint(x: bounds.midX, y: BottomPanelPlacement.gap + y - 3 * remaining)
    capsule.transform = CATransform3DMakeScale(scale, scale, 1)
    capsule.opacity = Float(1 - 0.75 * remaining)

    // Retain the outgoing text until it fades, without reflowing either label as the capsule moves.
    for text in [title, outgoingTitle] {
      text.position = CGPoint(x: layout.titleX + text.bounds.width / 2, y: y)
    }
    outgoingTitle.opacity = outgoingOpacity * Float(max(0, 1 - transition * 3))
    let room = min(1, max(0, (layout.titleWidth - title.bounds.width + 10) / 8))
    title.opacity = Float(room * max(0, min(1, (transition - 0.36) * 2)))
    modeIcon.position = CGPoint(x: width / 2, y: y)
    modeIcon.opacity = Float(max(0, layout.listening * 2 - 1 - layout.ring))
    noticeIcon.position = CGPoint(x: 15, y: y)
    noticeIcon.opacity = Float(max(0, layout.notice * 2 - 1))

    let buttons = max(0, layout.listening * 4 - 3)
    cancelButton.position = CGPoint(x: y, y: y)
    finishButton.position = CGPoint(x: width - y, y: y)
    cancelButton.opacity = Float(buttons)
    finishButton.opacity = Float(buttons)
  }

  func complete(_ result: Completion, dismiss: @escaping () -> Void) {
    if !activeRunning || content?.kind != .progress { configure(.thinking, animate: true) }
    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    // Overlap remaining capsule collapse with ring-closing so fast pastes feel immediate.
    let remainingCollapse = max(0, (1 - transition) * Metrics.transitionDuration)
    let arrival = reduced ? processingTime : processingTime + max(remainingCollapse, Metrics.ringFillDuration)
    completion = (result, arrival)
    dismissAfterCompletion = dismiss
    setAccessibilityLabel(result.label)
    render(reduceMotion: reduced)
  }

  private func renderProgress(_ layout: Layout, reduceMotion: Bool) {
    func ease(_ value: CGFloat) -> CGFloat {
      let u = min(1, max(0, value))
      return u * u * (3 - 2 * u)
    }
    let center = CGPoint(x: layout.width / 2, y: Metrics.height / 2)
    let reveal = ease((layout.ring - 0.25) / 0.55)
    let elapsed = completion.map { processingTime - $0.arrival } ?? -1
    let closing = ease(1 + elapsed / Metrics.ringFillDuration)
    let progress = max(0.08, journey.position)
    ringTrack.position = center
    ringProgress.position = center
    ringTrack.opacity = Float(reveal)
    ringProgress.opacity = Float(reveal)
    ringProgress.strokeEnd = progress + (1 - progress) * closing

    let copied = completion?.result == .clipboard
    if copied, let accent = content?.mode.accent {
      let yellow = BottomPanelStyle.clipboardYellow
      let tint = closing == 1 ? yellow : accent.blended(withFraction: closing, of: yellow) ?? yellow
      ringProgress.strokeColor = tint.cgColor
    }
    let icon = copied ? clipboardIcon : completionCheck
    let other = copied ? completionCheck : clipboardIcon
    other.opacity = 0
    guard elapsed >= 0, transition == 1 else {
      icon.opacity = 0
      return
    }
    icon.position = center
    let rise = ease(elapsed / 0.11)
    let settle = ease((elapsed - 0.11) / 0.11)
    let pop = reduceMotion ? 1 : 1 - 0.65 * (1 - rise) + 0.16 * (rise - settle)
    icon.opacity = reduceMotion ? 1 : Float(ease(elapsed / 0.06))
    icon.setAffineTransform(CGAffineTransform(scaleX: pop, y: pop))
  }

  private func updateButtons() {
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    CATransaction.begin()
    CATransaction.setAnimationDuration(reduceMotion ? 0 : 0.09)
    CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
    cancelButton.backgroundColor = hovered == .cancel
      ? BottomPanelStyle.cancelHover.cgColor
      : Metrics.cancelFill.cgColor
    for (button, control) in [(cancelButton, Control.cancel), (finishButton, .finish)] {
      let scale: CGFloat = reduceMotion || hovered != control ? 1 : (pressed == control ? 0.90 : 1.06)
      button.transform = CATransform3DMakeScale(scale, scale, 1)
    }
    CATransaction.commit()
  }

  private func renderMeter(_ layout: Layout) {
    // All listening modes share the same compact layout.
    let live = max(0, layout.listening * 3 - 2)
    let gap = Metrics.symbolWidth / 2 * layout.listening
    let step = Metrics.step - 0.5 * layout.listening
    for (index, column) in columns.enumerated() {
      let distance = index - columns.count / 2
      let offset = CGFloat(distance)
      let level = meterState.levels[index]
      let opacity = min(1, 0.74 + level - 0.045 * abs(offset))
      // Leave five bars on each side and keep the controls clear.
      let outsideWave = distance == 0 || abs(distance) > 5
      column.opacity = Float(live * opacity * (outsideWave ? 0 : 1))
      guard column.opacity > 0 else { continue }
      let height = Metrics.columnWidth + level * 16 * live
      let x = layout.width / 2 + offset * step + CGFloat(distance.signum()) * gap
      column.frame = CGRect(x: x - Metrics.columnWidth / 2, y: (Metrics.height - height) / 2,
                            width: Metrics.columnWidth, height: height)
    }
  }

  private func control(at event: NSEvent) -> Control? {
    guard activeRunning, let content else { return nil }
    let point = convert(event.locationInWindow, from: nil)
    let local = surface.convert(point, from: layer)
    let radius = BottomPanelStyle.hitSize / 2
    guard abs(local.y - Metrics.height / 2) <= radius else { return nil }
    if content.fileInput && content.kind == .progress {
      return abs(local.x - surface.bounds.midX) <= radius ? .cancel : nil
    }
    guard content.kind == .listening, cancelButton.opacity > 0.1 else { return nil }
    if abs(local.x - cancelButton.position.x) <= radius { return .cancel }
    if abs(local.x - finishButton.position.x) <= radius { return .finish }
    return nil
  }

  override func mouseMoved(with event: NSEvent) { hovered = control(at: event) }
  override func mouseEntered(with event: NSEvent) { hovered = control(at: event) }
  override func mouseExited(with event: NSEvent) { hovered = nil }
  override func mouseDown(with event: NSEvent) {
    pressed = control(at: event)
    hovered = pressed
  }

  override func mouseDragged(with event: NSEvent) { hovered = control(at: event) }

  override func mouseUp(with event: NSEvent) {
    let action = pressed
    pressed = nil
    hovered = control(at: event)
    guard let action, action == hovered else { return }
    switch action {
    case .cancel: cancel()
    case .finish: finish()
    }
  }
}

@MainActor final class VoiceOverlay {
  let panel: NSPanel
  let bar: VoiceBar
  var willShow: ((NSRect) -> Void)?
  private var placement: BottomPanelPlacement?
  private var showingNotice = false
  private var generation = 0

  init() {
    let frame = NSRect(origin: .zero, size: VoiceBar.panelSize)
    panel = NSPanel(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    bar = VoiceBar(frame: frame)
    panel.contentView = bar
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.acceptsMouseMovedEvents = true
    panel.level = .statusBar
    panel.hidesOnDeactivate = false
    panel.isFloatingPanel = true
    panel.collectionBehavior = [
      .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
    ]
    panel.isReleasedWhenClosed = false
  }

  private func restoreBar() {
    guard let placement else { return }
    let frame = placement.frame(size: VoiceBar.panelSize, bottomInset: BottomPanelPlacement.gap)
    panel.setFrame(frame, display: false)
  }

  var fileHandoff: VoiceHandoff? {
    guard panel.isVisible, !showingNotice,
      !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return nil }
    return VoiceHandoff(window: panel, size: bar.visibleSize)
  }

  func show(_ p: BarPhase, on screen: NSScreen? = nil) {
    generation += 1
    let listening: Bool = switch p {
    case .listening, .composeListening, .fileListening: true
    default: false
    }
    let fileCommand = if case .fileCommand = p { true } else { false }
    panel.ignoresMouseEvents = !listening && !fileCommand
    // Follow the pointer for a new recording, then stay on that display until delivery.
    if !panel.isVisible || placement == nil || screen != nil || (showingNotice && listening) {
      placement = BottomPanelPlacement(screen: screen)
    }
    showingNotice = if case .notice = p { true } else { false }
    restoreBar()
    willShow?(panel.frame)
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0
      panel.animator().alphaValue = 1
    }
    bar.configure(p, animate: true)
    if !panel.isVisible { panel.orderFrontRegardless() }
  }

  enum DeliveryFeedback: Equatable {
    case complete(VoiceBar.Completion)
    case notice(String, style: VoiceNotice)
  }

  static func feedback(for delivery: DraftDelivery) -> DeliveryFeedback {
    switch delivery {
    case .inserted, .pasteRequested: .complete(.inserted)
    case .unchanged: .notice("原文未改动", style: .unchanged)
    case .unverifiedCompositionPaste: .notice("未确认写入，可在识别历史查看", style: .warning)
    case .unverifiedRewriteCopied, .copied: .complete(.clipboard)
    case .partiallyPasted: .notice("长稿未完整写入，可在识别历史查看", style: .warning)
    case .clipboardChanged: .notice("剪贴板已更改，可在识别历史查看", style: .warning)
    case .clipboardBackupUnavailable: .notice("未能备份剪贴板，结果已保留在历史", style: .warning)
    case .rewriteRetained: .notice("未确认写入，长文已保留在历史", style: .warning)
    case .copyFailed: .notice("未能复制到剪贴板", style: .failure)
    }
  }

  func finish(_ delivery: DraftDelivery) {
    switch Self.feedback(for: delivery) {
    case .complete(let result): complete(result)
    case .notice(let message, let style): showNotice(message, style: style)
    }
  }

  private func complete(_ result: VoiceBar.Completion) {
    if !panel.isVisible || placement == nil { show(.thinking) }
    generation += 1
    let token = generation
    showingNotice = true
    panel.ignoresMouseEvents = true
    bar.complete(result) { [weak self] in
      guard let self, generation == token else { return }
      hide()
    }
    if result == .clipboard { announce(result.label) }
  }

  private func announce(_ message: String) {
    NSAccessibility.post(
      element: panel, notification: .announcementRequested,
      userInfo: [
        .announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
      ])
  }

  func showNotice(_ message: String, style: VoiceNotice = .info) {
    show(.notice(message, style: style))
    announce(message)
    let token = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
      guard let self, self.generation == token else { return }
      self.hide()
    }
  }

  func hide() {
    generation += 1
    let token = generation
    bar.setActive(false)
    panel.ignoresMouseEvents = true
    placement = nil
    NSAnimationContext.runAnimationGroup { c in
      c.duration = 0.10
      panel.animator().alphaValue = 0
    } completionHandler: { [weak self] in
      Task { @MainActor in
        guard let self, self.generation == token else { return }
        self.panel.orderOut(nil)
        self.restoreBar()
        self.panel.alphaValue = 1
      }
    }
  }
}
