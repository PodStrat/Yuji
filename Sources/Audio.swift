import AVFoundation
import Accelerate
import AudioToolbox
import CFVAD
import SoundAnalysis

final class SpeechActivity: NSObject, SNResultsObserving {
  private let (detections, continuation) = AsyncThrowingStream<Void, Error>.makeStream(
    bufferingPolicy: .bufferingOldest(1))
  private let shortUtterance: Bool

  private init(shortUtterance: Bool) {
    self.shortUtterance = shortUtterance
    super.init()
  }

  static func hasActiveSignal(in samples: [Float]) -> Bool {
    guard samples.count >= 1600 else { return false }
    let peak = vDSP.maximumMagnitude(samples)
    guard peak > 0.003 else { return false }
    return peakWindowRMS(in: samples) > 0.001
  }

  private static func peakWindowRMS(in samples: [Float]) -> Float {
    let window = 1600
    let hop = 800
    var best: Float = 0
    samples.withUnsafeBufferPointer { buf in
      guard let base = buf.baseAddress else { return }
      var pos = 0
      while pos + window <= samples.count {
        var rms: Float = 0
        vDSP_rmsqv(base.advanced(by: pos), 1, &rms, vDSP_Length(window))
        if rms > best { best = rms }
        pos += hop
      }
    }
    return best
  }

  static func containsSpeech(in samples: [Float]) async throws -> Bool {
    guard hasActiveSignal(in: samples) else { return false }
    let peak = vDSP.maximumMagnitude(samples)

    let sampleRate = 16_000
    let window = sampleRate / 2
    let hop = window / 2
    let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
    request.windowDuration = CMTime(value: Int64(window), timescale: Int32(sampleRate))
    request.overlapFactor = 0.5

    let paddedLength = max(window, (samples.count + hop - 1) / hop * hop)
    let shortUtterance = samples.count <= sampleRate
    let length = shortUtterance ? paddedLength * 3 : paddedLength
    let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length))!
    buffer.frameLength = buffer.frameCapacity
    let channel = buffer.floatChannelData![0]
    // Boost quiet microphones for the classifier only, capped so room noise is not mistaken for whispers.
    var gain = min(16, max(1, 0.1 / peak))
    vDSP_vsmul(samples, 1, &gain, channel, 1, vDSP_Length(samples.count))
    channel.advanced(by: samples.count).initialize(repeating: 0, count: length - samples.count)
    if shortUtterance {
      // Give the classifier another window centered on the short reply. ASR receives it only once.
      let repeatStart = paddedLength + hop / 2
      var offset = repeatStart
      while offset < length {
        let count = min(samples.count, length - offset)
        channel.advanced(by: offset).update(from: channel, count: count)
        offset += count
      }
    }

    let analyzer = SNAudioStreamAnalyzer(format: format)
    let observer = SpeechActivity(shortUtterance: shortUtterance)
    try analyzer.add(request, withObserver: observer)
    defer { withExtendedLifetime(observer) { analyzer.removeAllRequests() } }
    analyzer.analyze(buffer, atAudioFramePosition: 0)
    analyzer.completeAnalysis()
    var results = observer.detections.makeAsyncIterator()
    return try await results.next() != nil
  }

  func request(_ request: SNRequest, didProduce result: SNResult) {
    guard let result = result as? SNClassificationResult else { return }
    for label in ["speech", "whispering", "shout"] {
      if let voice = result.classification(forIdentifier: label),
        voice.confidence >= 0.5
          || (shortUtterance && result.classifications.first?.identifier == label && voice.confidence >= 0.4)
      {
        continuation.yield(())
        continuation.finish()
        return
      }
    }
  }

  func requestDidComplete(_ request: SNRequest) { continuation.finish() }
  func request(_ request: SNRequest, didFailWithError error: Error) {
    continuation.finish(throwing: error)
  }
}

final class AudioStream {
  static let sampleRate = 16_000
  private static let frameSize = sampleRate / 50
  private static let pauseSize = sampleRate * 4 / 10
  private static let minimumSpeechSize = sampleRate * 4
  // Let a brief hesitation and the following words stay together, but bound long idle recording.
  private static let shortPhrasePauseSize = sampleRate * 8
  private static let paddingSize = pauseSize / 2
  private static let softMaxChunkSize = sampleRate * 22
  private static let softPauseSize = sampleRate * 18 / 100
  private static let hardMaxChunkSize = sampleRate * 32
  private static let hardSearchWindow = sampleRate * 2

  private let detector = fvad_new()!
  private var pcm = [Int16](repeating: 0, count: frameSize)
  private var analyzed = 0
  private var voiced = 0
  private var speechEnd = 0

  private let lock = NSLock()
  private var samples: [Float] = []
  private var peak: Float = 0
  private var dc: Float = 0
  private var lp1: Float = 0
  private var lp2: Float = 0
  private var lowLevel: Float = 0
  private var midLevel: Float = 0
  private var highLevel: Float = 0
  private var enabled = true
  private(set) var firstBuffer: Double?
  init() {
    fvad_set_sample_rate(detector, Int32(Self.sampleRate))
    fvad_set_mode(detector, 1)
  }

  deinit { fvad_free(detector) }

  func append(_ values: UnsafeBufferPointer<Float>) {
    var rms: Float = 0
    if let ptr = values.baseAddress { vDSP_rmsqv(ptr, 1, &rms, vDSP_Length(values.count)) }
    lock.lock()
    defer { lock.unlock() }
    guard enabled else { return }
    if firstBuffer == nil { firstBuffer = now() }
    samples.append(contentsOf: values)
    peak = max(0, min(1, (20 * log10(max(rms, 0.00001)) + 55) / 46))
    guard !values.isEmpty else { return }
    var sumLow: Float = 0
    var sumMid: Float = 0
    var sumHigh: Float = 0
    for x in values {
      dc += 0.027 * (x - dc)
      let clean = x - dc
      lp1 += 0.152 * (clean - lp1)
      lp2 += 0.507 * (clean - lp2)
      let mid = lp2 - lp1
      let high = clean - lp2
      sumLow += lp1 * lp1
      sumMid += mid * mid
      sumHigh += high * high
    }
    let invCount = 1.0 / Float(values.count)
    func normDB(_ rms: Float, floor: Float, span: Float) -> Float {
      max(0, min(1, (20 * log10(max(rms, 0.00001)) - floor) / span))
    }
    lowLevel = normDB(sqrt(sumLow * invCount), floor: -54, span: 44)
    midLevel = normDB(sqrt(sumMid * invCount), floor: -54, span: 44)
    highLevel = normDB(sqrt(sumHigh * invCount), floor: -60, span: 42)
  }
  func firstTime() -> Double? {
    lock.lock()
    defer { lock.unlock() }
    return firstBuffer
  }
  func meterBands() -> (level: Float, low: Float, mid: Float, high: Float) {
    lock.lock()
    defer { lock.unlock() }
    return (peak, lowLevel, midLevel, highLevel)
  }
  private func lowestEnergyCut(from start: Int, to end: Int) -> Int {
    let clampedStart = max(0, min(start, samples.count))
    let clampedEnd = max(clampedStart, min(end, samples.count))
    guard clampedEnd - clampedStart >= Self.frameSize else { return clampedEnd }
    var bestPos = clampedEnd
    var bestRMS = Float.greatestFiniteMagnitude
    var pos = clampedStart
    while pos + Self.frameSize <= clampedEnd {
      var rms: Float = 0
      samples.withUnsafeBufferPointer { buf in
        if let base = buf.baseAddress {
          vDSP_rmsqv(base.advanced(by: pos), 1, &rms, vDSP_Length(Self.frameSize))
        }
      }
      if rms < bestRMS {
        bestRMS = rms
        bestPos = pos + Self.frameSize / 2
      }
      pos += Self.frameSize
    }
    return bestPos
  }

  func chunk(final: Bool) -> [Float]? {
    lock.lock()
    defer { lock.unlock() }
    while analyzed + Self.frameSize <= samples.count || (final && analyzed < samples.count) {
      let count = min(Self.frameSize, samples.count - analyzed)
      for i in 0..<count {
        pcm[i] = Int16(clamping: Int(samples[analyzed + i] * Float(Int16.max)))
      }
      for i in count..<Self.frameSize { pcm[i] = 0 }
      let speaking = pcm.withUnsafeBufferPointer {
        fvad_process(detector, $0.baseAddress, $0.count) == 1
      }
      analyzed += count
      var cutPoint: Int?
      var hardCut = false
      if speaking {
        voiced += count
        speechEnd = analyzed
        if !final && analyzed >= Self.hardMaxChunkSize {
          cutPoint = lowestEnergyCut(
            from: max(Self.minimumSpeechSize, analyzed - Self.hardSearchWindow), to: analyzed)
          hardCut = true
        }
      } else if !final, voiced > 0 {
        let pauseThreshold: Int
        if voiced < Self.minimumSpeechSize {
          pauseThreshold = Self.shortPhrasePauseSize
        } else {
          pauseThreshold = analyzed >= Self.softMaxChunkSize ? Self.softPauseSize : Self.pauseSize
        }
        if analyzed - speechEnd >= pauseThreshold {
          cutPoint = min(samples.count, speechEnd + Self.paddingSize)
        } else if analyzed >= Self.hardMaxChunkSize {
          cutPoint = lowestEnergyCut(
            from: max(Self.minimumSpeechSize, analyzed - Self.hardSearchWindow), to: analyzed)
          hardCut = true
        }
      }
      if let cut = cutPoint {
        let chunk = Array(samples.prefix(cut))
        samples.removeFirst(cut)
        // The processed portion following the cut is already known to be quiet.
        analyzed = hardCut ? 0 : max(0, analyzed - cut)
        voiced = 0
        speechEnd = 0
        return chunk
      }
    }
    if final {
      enabled = false
      let tail = voiced > 0 ? Array(samples.prefix(speechEnd + Self.paddingSize)) : nil
      samples = []
      return tail
    }
    if voiced == 0 {
      let silence = max(0, analyzed - Self.paddingSize)
      samples.removeFirst(silence)
      analyzed -= silence
    }
    return nil
  }
}
final class Microphone {
  private let deviceQueue = DispatchQueue(label: "local.yuji.microphone", qos: .userInteractive)
  private let targetLock = NSLock()
  private var target: AudioStream?
  private var queue: AudioQueueRef?
  private var buffers: [AudioQueueBufferRef] = []
  func prepare() { deviceQueue.async { try? self.prepareDevice() } }
  private func prepareDevice() throws {
    if queue != nil { return }
    var format = AudioStreamBasicDescription(
      mSampleRate: Double(AudioStream.sampleRate), mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
      mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32,
      mReserved: 0)
    let status = AudioQueueNewInput(
      &format,
      { context, queue, buffer, _, _, _ in
        let mic = Unmanaged<Microphone>.fromOpaque(context!).takeUnretainedValue()
        mic.targetLock.lock()
        let stream = mic.target
        mic.targetLock.unlock()
        if let stream {
          let samples = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)
          stream.append(
            UnsafeBufferPointer(start: samples, count: Int(buffer.pointee.mAudioDataByteSize) / 4))
          AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }
      }, Unmanaged.passUnretained(self).toOpaque(), nil, nil, 0, &queue)
    guard status == noErr, let queue else { throw VoiceError("无法打开麦克风（\(status)）。") }
    for _ in 0..<3 {
      var buffer: AudioQueueBufferRef?
      guard AudioQueueAllocateBuffer(queue, 640, &buffer) == noErr, let buffer else {
        dispose()
        throw VoiceError("无法准备录音缓冲区。")
      }
      buffers.append(buffer)
    }
  }
  func begin(_ stream: AudioStream, _ completion: @escaping (Error?) -> Void) {
    deviceQueue.async {
      do {
        try self.prepareDevice()
        guard let queue = self.queue else { throw VoiceError("麦克风不可用。") }
        self.targetLock.lock()
        self.target = stream
        self.targetLock.unlock()
        for b in self.buffers {
          guard AudioQueueEnqueueBuffer(queue, b, 0, nil) == noErr else {
            throw VoiceError("无法开始麦克风采集。")
          }
        }
        guard AudioQueueStart(queue, nil) == noErr else { throw VoiceError("未能启动麦克风，请检查系统权限。") }
        completion(nil)
      } catch {
        self.dispose()
        completion(error)
      }
    }
  }
  func end(_ completion: @escaping () -> Void = {}) {
    deviceQueue.async {
      self.targetLock.lock()
      self.target = nil
      self.targetLock.unlock()
      if let queue = self.queue {
        AudioQueueStop(queue, true)
        AudioQueueReset(queue)
      }
      completion()
    }
  }
  private func dispose() {
    targetLock.lock()
    target = nil
    targetLock.unlock()
    if let queue { AudioQueueDispose(queue, true) }
    queue = nil
    buffers.removeAll()
  }
  deinit { dispose() }
  static func file(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let input = file.processingFormat
    let dest = AVAudioFormat(
      commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioStream.sampleRate), channels: 1, interleaved: false)!
    guard let converter = AVAudioConverter(from: input, to: dest),
      let buffer = AVAudioPCMBuffer(
        pcmFormat: input, frameCapacity: AVAudioFrameCount(file.length)),
      let out = AVAudioPCMBuffer(
        pcmFormat: dest,
        frameCapacity: AVAudioFrameCount(Double(file.length) * Double(AudioStream.sampleRate) / input.sampleRate) + 128)
    else { throw VoiceError("音频格式不受支持。") }
    try file.read(into: buffer)
    var fed = false
    var err: NSError?
    _ = converter.convert(to: out, error: &err) { _, s in
      if fed {
        s.pointee = .endOfStream
        return nil
      }
      fed = true
      s.pointee = .haveData
      return buffer
    }
    if let err { throw err }
    return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
  }
}
