//
//  Qwen3ASR.swift
//  MLXAudioSTT
//
// Created by Prince Canuma on 06/02/2026.
//

import CoreML
import Foundation
import MLX
import MLXNN
import MLXLMCommon
import Tokenizers

// MARK: - Helper Functions

private func floorDiv(_ a: MLXArray, _ b: Int) -> MLXArray {
    return floor(a.asType(.float32) / Float(b)).asType(.int32)
}

private func featureLengthAfterConvStem(_ inputLength: Int) -> Int {
    (0..<3).reduce(inputLength) { length, _ in (length + 1) / 2 }
}

private let qwen3ASRLanguageAliases: [String: String] = [
    "zh": "Chinese",
    "chinese": "Chinese",
    "mandarin": "Chinese",
    "汉语": "Chinese",
    "漢語": "Chinese",
    "中文": "Chinese",
    "普通话": "Chinese",
    "普通話": "Chinese",
    "yue": "Cantonese",
    "cantonese": "Cantonese",
    "en": "English",
    "english": "English",
    "de": "German",
    "german": "German",
    "es": "Spanish",
    "spanish": "Spanish",
    "fr": "French",
    "french": "French",
    "it": "Italian",
    "italian": "Italian",
    "pt": "Portuguese",
    "portuguese": "Portuguese",
    "ru": "Russian",
    "russian": "Russian",
    "ko": "Korean",
    "korean": "Korean",
    "ja": "Japanese",
    "japanese": "Japanese",
]

private func featExtractOutputLength(_ inputLength: Int) -> Int {
    let leave = inputLength % 100
    let f1 = Int(floor(Double(leave - 1) / 2.0)) + 1
    let f2 = Int(floor(Double(f1 - 1) / 2.0)) + 1
    let f3 = Int(floor(Double(f2 - 1) / 2.0)) + 1
    return f3 + (inputLength / 100) * 13
}

func getFeatExtractOutputLengths(_ inputLengths: MLXArray) -> MLXArray {
    let inputLengthsLeave = inputLengths % 100
    let featLengths = floorDiv(inputLengthsLeave - 1, 2) + 1
    let outputLengths = (
        floorDiv(floorDiv(featLengths - 1, 2) + 1 - 1, 2)
        + 1
        // MLX `/` performs floating-point division, even for integer arrays.
        + floorDiv(inputLengths, 100) * 13
    )
    return outputLengths
}

func computeChunkedEncoderWindowLengths(
    chunkFeatureLengthsAfterCnn: [Int],
    chunkCountsPerInput: [Int],
    chunksPerWindow: Int
) -> [Int] {
    let clampedChunksPerWindow = max(1, chunksPerWindow)
    var windowLengths: [Int] = []
    var chunkOffset = 0

    for chunkCount in chunkCountsPerInput {
        var remaining = chunkCount
        while remaining > 0 {
            let take = min(clampedChunksPerWindow, remaining)
            let end = min(chunkOffset + take, chunkFeatureLengthsAfterCnn.count)
            guard chunkOffset < end else { break }

            let windowLen = chunkFeatureLengthsAfterCnn[chunkOffset..<end].reduce(0, +)
            if windowLen > 0 {
                windowLengths.append(windowLen)
            }

            chunkOffset = end
            remaining -= take
        }
    }

    if chunkOffset < chunkFeatureLengthsAfterCnn.count {
        windowLengths.append(chunkFeatureLengthsAfterCnn[chunkOffset...].reduce(0, +))
    }

    return windowLengths
}

// MARK: - Sinusoidal Position Embedding

class Qwen3ASRSinusoidalPE: Module {
    let _positionalEmbedding: MLXArray

    init(length: Int, channels: Int, maxTimescale: Float = 10000.0) {
        precondition(channels % 2 == 0, "SinusoidalPE channels must be even")

        let logTimescaleIncrement = log(maxTimescale) / Float(channels / 2 - 1)
        let invTimescales = MLX.exp(
            -logTimescaleIncrement * MLXArray(0..<(channels / 2)).asType(.float32)
        )
        let positions = MLXArray(0..<length).asType(.float32).reshaped(-1, 1)
        let scaledTime = positions * invTimescales.reshaped(1, -1)
        self._positionalEmbedding = MLX.concatenated(
            [MLX.sin(scaledTime), MLX.cos(scaledTime)], axis: 1
        )
        super.init()
    }

    func callAsFunction(_ seqLen: Int) -> MLXArray {
        return _positionalEmbedding[0..<seqLen]
    }
}

// MARK: - Audio Encoder Attention

class Qwen3ASRAttention: Module {
    let embedDim: Int
    let numHeads: Int
    let headDim: Int
    let scaling: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(_ config: Qwen3AudioEncoderConfig) {
        self.embedDim = config.dModel
        self.numHeads = config.encoderAttentionHeads
        self.headDim = embedDim / numHeads
        self.scaling = pow(Float(headDim), -0.5)

        precondition(headDim * numHeads == embedDim,
            "embed_dim must be divisible by num_heads")

        self._qProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._kProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._vProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._outProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
    }

    func callAsFunction(_ hiddenStates: MLXArray, mask: MLXArray? = nil) -> MLXArray {
        let B = hiddenStates.dim(0)
        let L = hiddenStates.dim(1)

        var queries = qProj(hiddenStates)
        var keys = kProj(hiddenStates)
        var values = vProj(hiddenStates)

        queries = queries.reshaped(B, L, numHeads, headDim).transposed(0, 2, 1, 3)
        keys = keys.reshaped(B, L, numHeads, headDim).transposed(0, 2, 1, 3)
        values = values.reshaped(B, L, numHeads, headDim).transposed(0, 2, 1, 3)

        let maskMode: MLXFast.ScaledDotProductAttentionMaskMode = mask != nil ? .array(mask!) : .none
        let attnOutput = MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: keys,
            values: values,
            scale: scaling,
            mask: maskMode
        )

        let output = attnOutput.transposed(0, 2, 1, 3).reshaped(B, L, embedDim)
        return outProj(output)
    }
}

// MARK: - Audio Encoder Layer

class Qwen3ASRAudioEncoderLayer: Module {
    let embedDim: Int

    @ModuleInfo(key: "self_attn") var selfAttn: Qwen3ASRAttention
    @ModuleInfo(key: "self_attn_layer_norm") var selfAttnLayerNorm: LayerNorm
    @ModuleInfo(key: "fc1") var fc1: Linear
    @ModuleInfo(key: "fc2") var fc2: Linear
    @ModuleInfo(key: "final_layer_norm") var finalLayerNorm: LayerNorm

    init(_ config: Qwen3AudioEncoderConfig) {
        self.embedDim = config.dModel

        self._selfAttn.wrappedValue = Qwen3ASRAttention(config)
        self._selfAttnLayerNorm.wrappedValue = LayerNorm(dimensions: embedDim)
        self._fc1.wrappedValue = Linear(embedDim, config.encoderFfnDim)
        self._fc2.wrappedValue = Linear(config.encoderFfnDim, embedDim)
        self._finalLayerNorm.wrappedValue = LayerNorm(dimensions: embedDim)
    }

    func callAsFunction(_ hiddenStates: MLXArray, mask: MLXArray? = nil) -> MLXArray {
        // Pre-norm attention
        var residual = hiddenStates
        var h = selfAttnLayerNorm(hiddenStates)
        h = selfAttn(h, mask: mask)
        h = residual + h

        // Pre-norm FFN
        residual = h
        h = finalLayerNorm(h)
        h = gelu(fc1(h))
        h = fc2(h)
        h = residual + h

        return h
    }
}

// MARK: - CoreML Neural Engine Audio Encoder

public final class CoreMLAudioEncoder {
    let model: MLModel
    let dModel: Int
    let outputDim: Int
    let maxWindowLen: Int

    private let hiddenArray: MLMultiArray
    private let maskArray: MLMultiArray
    private let hStrideRow: Int
    private let mStrideCol: Int

    init?(directory: URL, dModel: Int, outputDim: Int, maxWindowLen: Int = 104) {
        guard ProcessInfo.processInfo.environment["YUJI_DISABLE_COREML_ANE"] != "1" else {
            return nil
        }
        let compiledURL = directory.appendingPathComponent("audio_encoder_ane.mlmodelc", isDirectory: true)
        guard FileManager.default.fileExists(atPath: compiledURL.path) else {
            return nil
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let loaded = try? MLModel(contentsOf: compiledURL, configuration: config),
              let hiddenArray = try? MLMultiArray(
                shape: [1, NSNumber(value: maxWindowLen), NSNumber(value: dModel)], dataType: .float16),
              let maskArray = try? MLMultiArray(
                shape: [1, 1, 1, NSNumber(value: maxWindowLen)], dataType: .float16),
              hiddenArray.strides.count >= 3,
              hiddenArray.strides[2].intValue == 1,
              maskArray.strides.count >= 4
        else {
            return nil
        }
        self.model = loaded
        self.dModel = dModel
        self.outputDim = outputDim
        self.maxWindowLen = maxWindowLen
        self.hiddenArray = hiddenArray
        self.maskArray = maskArray
        self.hStrideRow = hiddenArray.strides[1].intValue
        self.mStrideCol = maskArray.strides[3].intValue
    }

    func encode(window: MLXArray, actualLen: Int) -> MLXArray? {
        guard actualLen > 0, actualLen <= maxWindowLen else { return nil }
        let inputData = window.asType(.float16).asData(access: .copy).data
        let expectedBytes = actualLen * dModel * MemoryLayout<Float16>.size
        guard inputData.count >= expectedBytes else { return nil }

        let hPtr = hiddenArray.dataPointer.assumingMemoryBound(to: Float16.self)
        inputData.withUnsafeBytes { raw in
            guard let srcBase = raw.baseAddress?.assumingMemoryBound(to: Float16.self) else { return }
            if hStrideRow == dModel {
                memcpy(hPtr, srcBase, expectedBytes)
            } else {
                let rowBytes = dModel * MemoryLayout<Float16>.size
                for row in 0..<actualLen {
                    memcpy(hPtr.advanced(by: row * hStrideRow), srcBase.advanced(by: row * dModel), rowBytes)
                }
            }
        }
        if actualLen < maxWindowLen {
            if hStrideRow == dModel {
                let tailCount = (maxWindowLen - actualLen) * dModel
                hPtr.advanced(by: actualLen * dModel).initialize(repeating: Float16(0), count: tailCount)
            } else {
                for row in actualLen..<maxWindowLen {
                    hPtr.advanced(by: row * hStrideRow).initialize(repeating: Float16(0), count: dModel)
                }
            }
        }

        let mPtr = maskArray.dataPointer.assumingMemoryBound(to: Float16.self)
        let zero = Float16(0)
        let masked = Float16(-1e4)
        for col in 0..<actualLen {
            mPtr[col * mStrideCol] = zero
        }
        for col in actualLen..<maxWindowLen {
            mPtr[col * mStrideCol] = masked
        }

        guard let features = try? MLDictionaryFeatureProvider(dictionary: [
            "hidden_states": MLFeatureValue(multiArray: hiddenArray),
            "attn_mask": MLFeatureValue(multiArray: maskArray),
        ]),
              let prediction = try? model.prediction(from: features),
              let outArray = prediction.featureValue(for: "audio_features")?.multiArrayValue,
              outArray.dataType == .float16,
              outArray.strides.count >= 3,
              outArray.strides[2].intValue == 1
        else {
            return nil
        }

        let outRowStride = outArray.strides[1].intValue
        let outPtr = outArray.dataPointer.assumingMemoryBound(to: Float16.self)
        if outRowStride == outputDim {
            let totalBytes = actualLen * outputDim * MemoryLayout<Float16>.size
            return MLXArray(UnsafeRawBufferPointer(start: outPtr, count: totalBytes), [actualLen, outputDim], type: Float16.self)
        }
        var packed = [Float16](repeating: 0, count: actualLen * outputDim)
        let rowBytes = outputDim * MemoryLayout<Float16>.size
        packed.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: Float16.self) else { return }
            for row in 0..<actualLen {
                memcpy(dstBase.advanced(by: row * outputDim), outPtr.advanced(by: row * outRowStride), rowBytes)
            }
        }
        return packed.withUnsafeBytes { raw in
            MLXArray(raw, [actualLen, outputDim], type: Float16.self)
        }
    }
}

// MARK: - Audio Encoder

public class Qwen3ASRAudioEncoder: Module {
    let config: Qwen3AudioEncoderConfig
    let nWindow: Int
    let nWindowInfer: Int
    var coremlEncoder: CoreMLAudioEncoder?

    @ModuleInfo(key: "conv2d1") var conv2d1: Conv2d
    @ModuleInfo(key: "conv2d2") var conv2d2: Conv2d
    @ModuleInfo(key: "conv2d3") var conv2d3: Conv2d
    @ModuleInfo(key: "conv_out") var convOut: Linear
    @ModuleInfo(key: "layers") var layers: [Qwen3ASRAudioEncoderLayer]
    @ModuleInfo(key: "ln_post") var lnPost: LayerNorm
    @ModuleInfo(key: "proj1") var proj1: Linear
    @ModuleInfo(key: "proj2") var proj2: Linear

    let positionalEmbedding: Qwen3ASRSinusoidalPE

    public init(_ config: Qwen3AudioEncoderConfig, coremlEncoder: CoreMLAudioEncoder? = nil) {
        self.config = config
        let embedDim = config.dModel
        self.nWindow = config.nWindow
        self.nWindowInfer = config.nWindowInfer
        self.coremlEncoder = coremlEncoder

        // Conv2d frontend: input is [batch, mel_bins, time, 1]
        self._conv2d1.wrappedValue = Conv2d(
            inputChannels: 1,
            outputChannels: config.downsampleHiddenSize,
            kernelSize: 3,
            stride: 2,
            padding: 1
        )
        self._conv2d2.wrappedValue = Conv2d(
            inputChannels: config.downsampleHiddenSize,
            outputChannels: config.downsampleHiddenSize,
            kernelSize: 3,
            stride: 2,
            padding: 1
        )
        self._conv2d3.wrappedValue = Conv2d(
            inputChannels: config.downsampleHiddenSize,
            outputChannels: config.downsampleHiddenSize,
            kernelSize: 3,
            stride: 2,
            padding: 1
        )

        // Frequency dimension after 3 conv layers with stride 2
        let freqAfterConv = ((((config.numMelBins + 1) / 2) + 1) / 2 + 1) / 2
        self._convOut.wrappedValue = Linear(
            config.downsampleHiddenSize * freqAfterConv, embedDim, bias: false
        )

        self.positionalEmbedding = Qwen3ASRSinusoidalPE(
            length: config.maxSourcePositions, channels: embedDim
        )

        self._layers.wrappedValue = coremlEncoder != nil
            ? []
            : (0..<config.encoderLayers).map { _ in Qwen3ASRAudioEncoderLayer(config) }
        self._lnPost.wrappedValue = LayerNorm(dimensions: embedDim)
        self._proj1.wrappedValue = Linear(embedDim, embedDim)
        self._proj2.wrappedValue = Linear(embedDim, config.outputDim)
    }

    public func callAsFunction(
        _ inputFeatures: MLXArray,
        featureAttentionMask: MLXArray? = nil
    ) -> MLXArray {
        // inputFeatures shape: [batch, n_mels, n_frames]
        let batchSize = inputFeatures.dim(0)
        let nFrames = inputFeatures.dim(2)

        // Determine feature lengths
        let featureLens: [Int]
        if let mask = featureAttentionMask {
            let lens = mask.sum(axis: -1).asType(.int32)
            featureLens = (0..<batchSize).map { Int(lens[$0].item(Int32.self)) }
        } else {
            featureLens = [Int](repeating: nFrames, count: batchSize)
        }

        let chunkSize = nWindow * 2

        // Split features into chunks
        var chunkLengths: [Int] = []
        var chunks: [MLXArray] = []
        var chunkCountsPerInput: [Int] = []

        for i in 0..<batchSize {
            let featLen = featureLens[i]
            let numChunks = Int(ceil(Double(featLen) / Double(chunkSize)))
            let feat = inputFeatures[i]  // [n_mels, n_frames]
            chunkCountsPerInput.append(numChunks)

            var pos = 0
            for j in 0..<numChunks {
                let clen: Int
                if j == numChunks - 1 {
                    let remainder = featLen % chunkSize
                    clen = remainder == 0 ? chunkSize : remainder
                } else {
                    clen = chunkSize
                }
                let chunk = feat[0..., pos..<(pos + clen)]  // [n_mels, clen]
                chunks.append(chunk)
                chunkLengths.append(clen)
                pos += clen
            }
        }

        // Full-width padding preserves the reference conv boundary behavior.
        let paddedChunkLen = chunkSize

        var paddedChunks: [MLXArray] = []
        for (idx, chunk) in chunks.enumerated() {
            let clen = chunkLengths[idx]
            if clen < paddedChunkLen {
                let padWidth = paddedChunkLen - clen
                let padded = MLX.padded(chunk, widths: [IntOrPair((0, 0)), IntOrPair((0, padWidth))])
                paddedChunks.append(padded)
            } else {
                paddedChunks.append(chunk)
            }
        }

        // Compute output lengths after CNN for each chunk
        let featureLensAfterCnnValues = chunkLengths.map(featureLengthAfterConvStem)

        // Process Conv2d layers in bounded batches to keep peak Metal buffer footprint low.
        let convBatchSize = MemoryProfile.shared.physicalBytes > 16 * 1024 * 1024 * 1024 ? 32 : 16
        var hiddenList: [MLXArray] = []
        var chunkIdx = 0

        let needChunkEval = paddedChunks.count > convBatchSize
        for batchStart in stride(from: 0, to: paddedChunks.count, by: convBatchSize) {
            let batchEnd = min(batchStart + convBatchSize, paddedChunks.count)
            let batchSlice = Array(paddedChunks[batchStart..<batchEnd])
            let batchLen = batchSlice.count

            // [batchLen, n_mels, paddedChunkLen, 1]
            var x = MLX.stacked(batchSlice, axis: 0).expandedDimensions(axis: -1)
            x = gelu(conv2d1(x))
            x = gelu(conv2d2(x))
            x = gelu(conv2d3(x))

            // Reshape: [batchLen, f, t, c] -> [batchLen, t, c*f]
            let f = x.dim(1)
            let t = x.dim(2)
            let c = x.dim(3)
            x = x.transposed(0, 2, 3, 1).reshaped(batchLen, t, c * f)
            x = convOut(x)  // [batchLen, t, d_model]

            // Add positional embeddings
            let posEmb = positionalEmbedding(x.dim(1))
            x = x + posEmb.expandedDimensions(axis: 0)

            if needChunkEval {
                eval(x)
            }

            // Extract valid-length hidden states
            for i in 0..<batchLen {
                let validLen = featureLensAfterCnnValues[chunkIdx]
                hiddenList.append(x[i, 0..<validLen])
                chunkIdx += 1
            }
        }

        var hiddenStates = MLX.concatenated(hiddenList, axis: 0)  // [totalValidLen, d_model]

        // Process transformer layers per-window instead of building dense O(seqLen²) mask.
        // Derive window lengths from the actual per-conv output lengths so the final
        // window plan always matches the hidden state sequence we just constructed.
        let chunksPerWindow = max(1, nWindowInfer / chunkSize)
        let windowLengths = computeChunkedEncoderWindowLengths(
            chunkFeatureLengthsAfterCnn: featureLensAfterCnnValues,
            chunkCountsPerInput: chunkCountsPerInput,
            chunksPerWindow: chunksPerWindow
        )

        let seqLen = hiddenStates.dim(0)
        if let ane = coremlEncoder {
            eval(hiddenStates)
            var aneOutputs: [MLXArray] = []
            aneOutputs.reserveCapacity(windowLengths.count + 1)
            var offset = 0
            var failedANE = false
            for winLen in windowLengths {
                let end = min(offset + winLen, seqLen)
                guard offset < end else { continue }
                let actualLen = end - offset
                if let encoded = ane.encode(window: hiddenStates[offset..<end], actualLen: actualLen) {
                    aneOutputs.append(encoded)
                } else {
                    failedANE = true
                    break
                }
                offset = end
            }
            if !failedANE && offset < seqLen {
                let actualLen = seqLen - offset
                if let encoded = ane.encode(window: hiddenStates[offset..<seqLen], actualLen: actualLen) {
                    aneOutputs.append(encoded)
                } else {
                    failedANE = true
                }
            }
            if !failedANE, !aneOutputs.isEmpty {
                return MLX.concatenated(aneOutputs, axis: 0)
            }
        }

        // Extract windows and group by length for batched processing
        var windowsByLen: [Int: [(index: Int, data: MLXArray)]] = [:]
        var windowOffset = 0
        var windowIndex = 0
        for winLen in windowLengths {
            let end = min(windowOffset + winLen, seqLen)
            guard windowOffset < end else { continue }
            let window = hiddenStates[windowOffset..<end]
            let actualLen = end - windowOffset
            windowsByLen[actualLen, default: []].append((index: windowIndex, data: window))
            windowOffset = end
            windowIndex += 1
        }
        if windowOffset < seqLen {
            let window = hiddenStates[windowOffset..<seqLen]
            windowsByLen[seqLen - windowOffset, default: []].append((index: windowIndex, data: window))
        }

        // Process each size-group through all transformer layers in bounded window batches.
        let encoderBatchSize = MemoryProfile.shared.physicalBytes > 16 * 1024 * 1024 * 1024 ? 8 : 4
        let totalWindowBatches = windowsByLen.values.reduce(0) {
            $0 + (($1.count + encoderBatchSize - 1) / encoderBatchSize)
        }
        let needWindowEval = totalWindowBatches > 1
        var processedWindows: [(index: Int, data: MLXArray)] = []

        for (_, group) in windowsByLen {
            for bStart in stride(from: 0, to: group.count, by: encoderBatchSize) {
                let bEnd = min(bStart + encoderBatchSize, group.count)
                let batchItems = Array(group[bStart..<bEnd])

                // [batchLen, windowLen, d_model] — full self-attention within each window
                var batch = MLX.stacked(batchItems.map { $0.data }, axis: 0)
                for layer in layers {
                    batch = layer(batch, mask: nil)
                }
                if needWindowEval {
                    eval(batch)
                }

                for (j, item) in batchItems.enumerated() {
                    processedWindows.append((index: item.index, data: batch[j]))
                }
            }
        }

        // Reconstruct in original order
        processedWindows.sort { $0.index < $1.index }
        hiddenStates = MLX.concatenated(processedWindows.map { $0.data }, axis: 0)

        // Post-processing
        hiddenStates = lnPost(hiddenStates)
        hiddenStates = gelu(proj1(hiddenStates))
        hiddenStates = proj2(hiddenStates)

        return hiddenStates  // [seqLen, outputDim]
    }
}

// MARK: - Text Decoder Attention

class Qwen3ASRTextAttention: Module {
    let hiddenSize: Int
    let numHeads: Int
    let numKvHeads: Int
    let headDim: Int
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    let rope: RoPE

    init(_ config: Qwen3TextConfig) {
        self.hiddenSize = config.hiddenSize
        self.numHeads = config.numAttentionHeads
        self.numKvHeads = config.numKeyValueHeads
        self.headDim = config.headDim
        self.scale = pow(Float(config.headDim), -0.5)

        self._qProj.wrappedValue = Linear(config.hiddenSize, numHeads * headDim, bias: false)
        self._kProj.wrappedValue = Linear(config.hiddenSize, numKvHeads * headDim, bias: false)
        self._vProj.wrappedValue = Linear(config.hiddenSize, numKvHeads * headDim, bias: false)
        self._oProj.wrappedValue = Linear(numHeads * headDim, config.hiddenSize, bias: false)

        self._qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: config.rmsNormEps)
        self._kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: config.rmsNormEps)
        self.rope = RoPE(dimensions: headDim, traditional: false, base: config.ropeTheta)
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: KVCache?
    ) -> MLXArray {
        let B = hiddenStates.dim(0)
        let L = hiddenStates.dim(1)

        var queries = qProj(hiddenStates)
        var keys = kProj(hiddenStates)
        var values = vProj(hiddenStates)

        queries = queries.reshaped(B, L, numHeads, headDim)
        keys = keys.reshaped(B, L, numKvHeads, headDim)
        values = values.reshaped(B, L, numKvHeads, headDim)

        // Apply Q/K normalization before transpose
        queries = qNorm(queries)
        keys = kNorm(keys)

        queries = queries.transposed(0, 2, 1, 3)
        keys = keys.transposed(0, 2, 1, 3)
        values = values.transposed(0, 2, 1, 3)

        // Apply RoPE using the pre-update cache offset, matching the previous
        // manual cache.update + scaledDotProductAttention sequence.
        if let cache = cache {
            queries = rope(queries, offset: cache.offset)
            keys = rope(keys, offset: cache.offset)
        } else {
            queries = rope(queries)
            keys = rope(keys)
        }

        // Routes to quantized attention when the cache is a QuantizedKVCache,
        // and performs the cache update internally for all cache types.
        let output = attentionWithCacheUpdate(
            queries: queries,
            keys: keys,
            values: values,
            cache: cache,
            scale: scale,
            mask: mask
        ).transposed(0, 2, 1, 3).reshaped(B, L, -1)

        return oProj(output)
    }
}

// MARK: - Text Decoder MLP

class Qwen3ASRTextMLP: Module {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(_ config: Qwen3TextConfig) {
        self._gateProj.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        self._upProj.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        self._downProj.wrappedValue = Linear(config.intermediateSize, config.hiddenSize, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        return downProj(silu(gateProj(x)) * upProj(x))
    }
}

// MARK: - Text Decoder Layer

class Qwen3ASRTextDecoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: Qwen3ASRTextAttention
    @ModuleInfo(key: "mlp") var mlp: Qwen3ASRTextMLP
    @ModuleInfo(key: "input_layernorm") var inputLayernorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayernorm: RMSNorm

    init(_ config: Qwen3TextConfig) {
        self._selfAttn.wrappedValue = Qwen3ASRTextAttention(config)
        self._mlp.wrappedValue = Qwen3ASRTextMLP(config)
        self._inputLayernorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        self._postAttentionLayernorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: KVCache?
    ) -> MLXArray {
        var residual = hiddenStates
        var h = inputLayernorm(hiddenStates)
        h = selfAttn(h, mask: mask, cache: cache)
        h = residual + h

        residual = h
        h = postAttentionLayernorm(h)
        h = mlp(h)
        h = residual + h

        return h
    }
}

// MARK: - Text Model

public class Qwen3ASRTextModel: Module {
    let config: Qwen3TextConfig

    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") var layers: [Qwen3ASRTextDecoderLayer]
    @ModuleInfo(key: "norm") var norm: RMSNorm

    public init(_ config: Qwen3TextConfig) {
        self.config = config

        self._embedTokens.wrappedValue = Embedding(
            embeddingCount: config.vocabSize,
            dimensions: config.hiddenSize
        )
        self._layers.wrappedValue = (0..<config.numHiddenLayers).map { _ in
            Qwen3ASRTextDecoderLayer(config)
        }
        self._norm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
    }

    public func callAsFunction(
        inputIds: MLXArray? = nil,
        inputsEmbeds: MLXArray? = nil,
        cache: [KVCache]? = nil
    ) -> MLXArray {
        var h: MLXArray
        if let embeds = inputsEmbeds {
            h = embeds
        } else if let ids = inputIds {
            h = embedTokens(ids)
        } else {
            fatalError("Either inputIds or inputsEmbeds must be provided")
        }

        let mask = Self.attentionMask(h: h, cache: cache?.first)

        let caches = cache ?? [KVCache?](repeating: nil, count: layers.count)
        for (i, layer) in layers.enumerated() {
            h = layer(h, mask: mask, cache: caches[i])
        }

        return norm(h)
    }

    /// Multi-token steps over a quantized cache need an exact additive mask:
    /// the quantized attention path replaces boolean-mask positions with a
    /// finite constant, letting future positions leak into the softmax.
    static func attentionMask(
        h: MLXArray, cache: KVCache?
    ) -> MLXFast.ScaledDotProductAttentionMaskMode {
        let n = h.dim(1)
        if n > 1, let cache, cache is QuantizedKVCacheProtocol {
            let offset = cache.offset
            let boolMask = createCausalMask(n: n, offset: offset)
            let additive = MLX.where(
                boolMask, MLXArray(Float(0)), MLXArray(Float(-1e9))
            ).asType(h.dtype)
            return .array(additive)
        }
        return createAttentionMask(h: h, cache: cache)
    }
}

// MARK: - Qwen3 ASR Model

public class Qwen3ASRModel: Module {
    public let config: Qwen3ASRConfig
    private let spectrogram: MelSpectrogram

    @ModuleInfo(key: "audio_tower") var audioTower: Qwen3ASRAudioEncoder
    @ModuleInfo(key: "model") var model: Qwen3ASRTextModel
    @ModuleInfo(key: "lm_head") var lmHead: Linear?

    public var tokenizer: Tokenizers.Tokenizer?
    private let useCalibratedDecoder: Bool

    /// Sample rate expected by the model (16kHz).
    public let sampleRate: Int = 16000

    public init(
        _ config: Qwen3ASRConfig,
        useCalibratedDecoder: Bool = false,
        coremlEncoder: CoreMLAudioEncoder? = nil
    ) {
        self.config = config
        self.useCalibratedDecoder = useCalibratedDecoder
        spectrogram = MelSpectrogram(
            sampleRate: 16_000, nFft: 400, hopLength: 160,
            nMels: config.audioConfig.numMelBins, melScale: .slaney, hannPeriodic: true
        )

        self._audioTower.wrappedValue = Qwen3ASRAudioEncoder(config.audioConfig, coremlEncoder: coremlEncoder)
        self._model.wrappedValue = Qwen3ASRTextModel(config.textConfig)

        if config.textConfig.tieWordEmbeddings {
            self._lmHead.wrappedValue = nil
        } else {
            self._lmHead.wrappedValue = Linear(
                config.textConfig.hiddenSize,
                config.textConfig.vocabSize,
                bias: false
            )
        }
    }

    // MARK: - Audio Features

    public func getAudioFeatures(
        _ inputFeatures: MLXArray,
        featureAttentionMask: MLXArray? = nil
    ) -> MLXArray {
        return audioTower(inputFeatures, featureAttentionMask: featureAttentionMask)
    }

    // MARK: - Forward Pass

    public func callAsFunction(
        inputIds: MLXArray,
        inputEmbeddings: MLXArray? = nil,
        inputFeatures: MLXArray? = nil,
        featureAttentionMask: MLXArray? = nil,
        cache: [KVCache]? = nil
    ) -> MLXArray {
        var inputsEmbeds: MLXArray
        if let embeddings = inputEmbeddings {
            inputsEmbeds = embeddings
        } else {
            inputsEmbeds = model.embedTokens(inputIds)
        }

        // Encode and merge audio features on first pass
        if let features = inputFeatures,
           cache == nil || cache?.first == nil || (cache?.first as? KVCacheSimple)?.offset == 0 {
            let audioFeatures = getAudioFeatures(features, featureAttentionMask: featureAttentionMask)
                .asType(inputsEmbeds.dtype)

            inputsEmbeds = mergeAudioFeatures(
                inputsEmbeds: inputsEmbeds,
                audioFeatures: audioFeatures,
                inputIds: inputIds
            )
        }

        let hiddenStates = model(inputsEmbeds: inputsEmbeds, cache: cache)

        if let lmHead = lmHead {
            return lmHead(hiddenStates)
        } else {
            return model.embedTokens.asLinear(hiddenStates)
        }
    }

    // MARK: - Audio-Text Merging

    public func mergeAudioFeatures(
        inputsEmbeds: MLXArray,
        audioFeatures: MLXArray,
        tokenIds: [Int]
    ) -> MLXArray {
        let batchSize = inputsEmbeds.dim(0)
        let seqLen = inputsEmbeds.dim(1)
        let hiddenDim = inputsEmbeds.dim(2)

        guard let firstAudioPos = tokenIds.firstIndex(of: config.audioTokenId),
              audioFeatures.dim(0) > 0
        else {
            return inputsEmbeds
        }

        var numAudioTokens = 0
        for id in tokenIds[firstAudioPos...] {
            if id == config.audioTokenId { numAudioTokens += 1 }
            else { break }
        }
        guard numAudioTokens > 0 else { return inputsEmbeds }

        let numToReplace = min(numAudioTokens, audioFeatures.dim(0))
        let flatEmbeds = inputsEmbeds.reshaped(-1, hiddenDim)
        let totalLen = flatEmbeds.dim(0)
        let endAudioPos = firstAudioPos + numToReplace
        var parts: [MLXArray] = []
        if firstAudioPos > 0 {
            parts.append(flatEmbeds[0..<firstAudioPos])
        }
        parts.append(audioFeatures[0..<numToReplace])
        if endAudioPos < totalLen {
            parts.append(flatEmbeds[endAudioPos..<totalLen])
        }

        return MLX.concatenated(parts, axis: 0).reshaped(batchSize, seqLen, hiddenDim)
    }

    public func mergeAudioFeatures(
        inputsEmbeds: MLXArray,
        audioFeatures: MLXArray,
        inputIds: MLXArray
    ) -> MLXArray {
        let flatMask = (inputIds .== MLXArray(Int32(config.audioTokenId))).reshaped(-1)
        let batchSize = inputsEmbeds.dim(0)
        let seqLen = inputsEmbeds.dim(1)
        let hiddenDim = inputsEmbeds.dim(2)

        let numAudioTokens = Int(flatMask.asType(.int32).sum().item(Int32.self))
        guard numAudioTokens > 0 && audioFeatures.dim(0) > 0 else {
            return inputsEmbeds
        }

        let numToReplace = min(numAudioTokens, audioFeatures.dim(0))
        let flatEmbeds = inputsEmbeds.reshaped(-1, hiddenDim)
        let totalLen = flatEmbeds.dim(0)

        // Audio tokens are contiguous in the prompt — find start and splice directly
        let maskValues = flatMask.asType(.int32).asArray(Int32.self)
        var firstAudioPos = -1
        for (i, v) in maskValues.enumerated() {
            if v != 0 { firstAudioPos = i; break }
        }
        guard firstAudioPos >= 0 else { return inputsEmbeds }

        let endAudioPos = firstAudioPos + numToReplace
        var parts: [MLXArray] = []
        if firstAudioPos > 0 {
            parts.append(flatEmbeds[0..<firstAudioPos])
        }
        parts.append(audioFeatures[0..<numToReplace])
        if endAudioPos < totalLen {
            parts.append(flatEmbeds[endAudioPos..<totalLen])
        }

        return MLX.concatenated(parts, axis: 0).reshaped(batchSize, seqLen, hiddenDim)
    }

    func preprocessSingleAudio(_ audio: MLXArray) -> (MLXArray, Int) {
        let melSpec = spectrogram(audio)
        let inputFeatures = melSpec.transposed(1, 0).expandedDimensions(axis: 0)
        let numFrames = melSpec.dim(0)
        let numAudioTokens = featExtractOutputLength(numFrames)
        return (inputFeatures, numAudioTokens)
    }

    // MARK: - Audio Preprocessing

    public func preprocessAudio(_ audio: MLXArray) -> (MLXArray, MLXArray, Int) {
        let melSpec = spectrogram(audio)

        // melSpec shape: [numFrames, nMels] -> need [1, nMels, numFrames]
        let transposed = melSpec.transposed(1, 0)
        let inputFeatures = transposed.expandedDimensions(axis: 0)

        // Create attention mask (all ones for single audio)
        let numFrames = melSpec.dim(0)
        let featureAttentionMask = MLX.ones([1, numFrames]).asType(.int32)
        let numAudioTokens = featExtractOutputLength(numFrames)

        return (inputFeatures, featureAttentionMask, numAudioTokens)
    }

    // MARK: - Prompt Building

    private func extractLanguage(from text: String) -> (language: String?, text: String) {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Short utterances can echo the model's turn delimiter before the
        // language header. Do not treat the delimiter as spoken content.
        for lead in ["<|im_start|>assistant\n", "<|im_start|>"] where trimmed.hasPrefix(lead) {
            let remainder = trimmed.dropFirst(lead.count).trimmingCharacters(in: .whitespacesAndNewlines)
            if remainder.hasPrefix("language "), remainder.contains("<asr_text>") { trimmed = remainder }
            break
        }
        let prefix = "language "
        let marker = "<asr_text>"

        guard trimmed.hasPrefix(prefix), let markerRange = trimmed.range(of: marker) else {
            return (nil, trimmed)
        }

        let languageStart = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
        let detectedLanguage = trimmed[languageStart..<markerRange.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let transcript = trimmed[markerRange.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return (detectedLanguage.isEmpty ? nil : detectedLanguage, transcript)
    }

    func normalizeLanguageName(_ language: String?) -> String? {
        guard let rawLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawLanguage.isEmpty else {
            return nil
        }

        let supported = Dictionary(
            uniqueKeysWithValues: config.supportLanguages.map { ($0.lowercased(), $0) }
        )
        let lowercased = rawLanguage.lowercased()

        if let supportedName = supported[lowercased] {
            return supportedName
        }

        if let aliasName = qwen3ASRLanguageAliases[lowercased] {
            if supported.isEmpty {
                return aliasName
            }
            if let supportedName = supported[aliasName.lowercased()] {
                return supportedName
            }
        }

        return rawLanguage
    }

    func parseGeneratedChunk(_ decodedText: String, forcedLanguage: String?) -> (language: String?, text: String) {
        let normalizedForcedLanguage = normalizeLanguageName(forcedLanguage)
        let trimmed = decodedText.trimmingCharacters(in: .whitespacesAndNewlines)

        if let normalizedForcedLanguage {
            return (normalizedForcedLanguage, trimmed)
        }

        let parsed = extractLanguage(from: decodedText)
        if let detectedLanguage = normalizeLanguageName(parsed.language) {
            return (detectedLanguage, parsed.text)
        }

        guard !trimmed.isEmpty else {
            return (nil, "")
        }

        return (nil, parsed.text.isEmpty ? trimmed : parsed.text)
    }

    func buildPromptText(
        numAudioTokens: Int,
        context: String = "",
        language: String? = nil
    ) -> String {
        let systemContext = context.replacingOccurrences(of: "<|", with: "< |")

        let assistantPrefix: String
        if let langName = normalizeLanguageName(language) {
            assistantPrefix = "language \(langName)<asr_text>"
        } else {
            assistantPrefix = ""
        }

        return "<|im_start|>system\n\(systemContext)<|im_end|>\n"
            + "<|im_start|>user\n<|audio_start|>"
            + String(repeating: "<|audio_pad|>", count: numAudioTokens)
            + "<|audio_end|><|im_end|>\n"
            + "<|im_start|>assistant\n"
            + assistantPrefix
    }

    public func buildPromptWithTokenIds(
        numAudioTokens: Int,
        context: String = "",
        language: String? = nil
    ) -> (inputIds: MLXArray, tokenIds: [Int]) {
        guard let tokenizer = tokenizer else {
            fatalError("Tokenizer not loaded")
        }

        let prompt = buildPromptText(
            numAudioTokens: numAudioTokens,
            context: context,
            language: language
        )
        let tokenIds = tokenizer.encode(text: prompt)
        return (MLXArray(tokenIds.map { Int32($0) }).expandedDimensions(axis: 0), tokenIds)
    }

    public func buildPrompt(
        numAudioTokens: Int,
        context: String = "",
        language: String? = nil
    ) -> MLXArray {
        buildPromptWithTokenIds(numAudioTokens: numAudioTokens, context: context, language: language).inputIds
    }

    // MARK: - Cache Creation

    public func makeCache() -> [KVCache] {
        return (0..<config.textConfig.numHiddenLayers).map { _ in
            KVCacheSimple()
        }
    }

    // MARK: - Single Chunk Generation (internal)

    func generateSingleChunk(
        audio: MLXArray,
        maxTokens: Int,
        context: String,
        terms: [String] = [],
        shouldContinue: (() -> Bool)? = nil
    ) throws -> (text: String, language: String?) {
        let keepFeatures = !terms.isEmpty
        func decode(
            _ samples: MLXArray,
            context promptContext: String = context,
            language: String?,
            checkRepeatedWord: Bool = true,
            precomputedFeatures: (audioFeatures: MLXArray, numAudioTokens: Int)? = nil,
            retainFeatures: Bool = keepFeatures
        ) throws -> DecodedChunk {
            try decodeChunk(audio: samples, maxTokens: maxTokens, context: promptContext, language: language,
                checkRepeatedWord: useCalibratedDecoder && checkRepeatedWord,
                precomputedFeatures: precomputedFeatures,
                retainFeatures: retainFeatures,
                shouldContinue: shouldContinue)
        }
        var result = try decode(audio, language: nil)
        if shouldContinue?() == false {
            return ("", nil)
        }
        if result.triedMixedLanguage && SpeechTextPolicy.retryEnglishAfterAmbiguousHeader(result.text) {
            let cached = result.cachedFeatures
            let english = try decode(audio, language: "English", precomputedFeatures: cached)
            if SpeechTextPolicy.acceptEnglishRetry(english.text, original: result.text) { result = english }
        }
        if shouldContinue?() == false {
            return ("", nil)
        }
        if let alternative = result.polarityAlternative {
            // Re-listen only if negation nearly tied the first of two identical tokens.
            // A second acoustic view must support the entire proposed sentence.
            let frames = Int(Float(audio.size - 1) / 0.95) + 1
            let positions = MLXArray(0..<frames).asType(.float32) * 0.95
            let left = positions.asType(.int32)
            let fraction = positions - left.asType(.float32)
            let resampled = audio[left] * (1 - fraction) + audio[minimum(left + 1, audio.size - 1)] * fraction
            let replay = try decode(resampled, language: result.language, checkRepeatedWord: false, retainFeatures: false)
            if spokenUnits(replay.text) == spokenUnits(alternative) {
                result.text = alternative
            }
        }
        if !terms.isEmpty,
           SpeechTextPolicy.isDictionaryEchoCandidate(result.text, terms: terms),
           shouldContinue?() != false
        {
            // When the decoder outputs mostly dictionary prompt terms, verify against
            // a context-free pass over the same audio features to reject silence hallucinations.
            let unbiased = try decode(
                audio,
                context: "",
                language: nil,
                checkRepeatedWord: false,
                precomputedFeatures: result.cachedFeatures,
                retainFeatures: false
            )
            if !SpeechTextPolicy.unbiasedCorroborates(result.text, unbiased: unbiased.text) {
                return ("", nil)
            }
        }
        return (result.text, result.language)
    }

    private struct DecodedChunk {
        var text: String
        let language: String?
        let triedMixedLanguage: Bool
        let polarityAlternative: String?
        let cachedFeatures: (audioFeatures: MLXArray, numAudioTokens: Int)?
    }

    private func projectLastToken(_ hiddenStates: MLXArray) -> MLXArray {
        let seqLen = hiddenStates.dim(1)
        let last = hiddenStates[0..., (seqLen - 1)..<seqLen, 0...]
        if let lmHead {
            return lmHead(last)
        }
        return model.embedTokens.asLinear(last)
    }

    private func decodeChunk(
        audio: MLXArray,
        maxTokens: Int,
        context: String,
        language: String?,
        checkRepeatedWord: Bool,
        precomputedFeatures: (audioFeatures: MLXArray, numAudioTokens: Int)? = nil,
        retainFeatures: Bool = false,
        shouldContinue: (() -> Bool)? = nil
    ) throws -> DecodedChunk {
        try Task.checkCancellation()
        guard let tokenizer = tokenizer else {
            fatalError("Tokenizer not loaded")
        }

        let eosTokenIds = [151645, 151643]
        let prefillStepSize = 2048

        let numAudioTokens: Int
        let audioFeatures: MLXArray
        if let precomputedFeatures {
            audioFeatures = precomputedFeatures.audioFeatures
            numAudioTokens = precomputedFeatures.numAudioTokens
        } else {
            let (inputFeatures, count) = preprocessSingleAudio(audio)
            numAudioTokens = count
            audioFeatures = getAudioFeatures(inputFeatures, featureAttentionMask: nil)
        }
        let (inputIds, tokenIds) = buildPromptWithTokenIds(
            numAudioTokens: numAudioTokens,
            context: context,
            language: language
        )

        let inputsEmbeds: MLXArray = {
            let embeds = model.embedTokens(inputIds)
            return mergeAudioFeatures(
                inputsEmbeds: embeds,
                audioFeatures: audioFeatures.asType(embeds.dtype),
                tokenIds: tokenIds
            )
        }()

        let cache = makeCache()

        let totalTokens = tokenIds.count
        let firstLogits: MLXArray
        if totalTokens <= prefillStepSize {
            try Task.checkCancellation()
            let hidden = model(inputsEmbeds: inputsEmbeds, cache: cache)
            firstLogits = projectLastToken(hidden)
        } else {
            var processedTokens = 0
            var terminalHidden: MLXArray?
            while processedTokens < totalTokens {
                try Task.checkCancellation()
                let remaining = totalTokens - processedTokens
                let n = min(prefillStepSize, remaining)
                let chunkEmbeds = inputsEmbeds[0..., processedTokens..<(processedTokens + n), 0...]
                let hidden = model(inputsEmbeds: chunkEmbeds, cache: cache)
                processedTokens += n
                if processedTokens < totalTokens {
                    eval(cache.flatMap { $0.innerState() })
                } else {
                    terminalHidden = hidden
                }
            }
            firstLogits = projectLastToken(terminalHidden!)
        }

        let firstLast = firstLogits[0..., -1, 0...]
        var curTokenArr = firstLast.argMax(axis: -1)
        asyncEval(curTokenArr)

        if shouldContinue?() == false {
            return DecodedChunk(text: "", language: nil, triedMixedLanguage: false, polarityAlternative: nil, cachedFeatures: nil)
        }

        var generatedTokens: [Int] = []
        var triedMixedLanguage = false
        var currentLogits: MLXArray? = checkRepeatedWord ? firstLast : nil
        var previousLogits: MLXArray?
        var polarityAlternative: (index: Int, token: Int)?

        // Pipelined AR loop: submit GPU forward pass for step t+1 before blocking on .item() for step t.
        for tokenIndex in 0..<maxTokens {
            let needCalibratedHeaderCheck = tokenIndex == 0 && useCalibratedDecoder && language == nil
            var nextLast: MLXArray?
            var nextTokenArr: MLXArray?

            if !needCalibratedHeaderCheck && tokenIndex < maxTokens - 1 {
                let nextInArr = curTokenArr.asType(.int32).reshaped([1, 1])
                let nextLogits = callAsFunction(inputIds: nextInArr, cache: cache)
                let slice = nextLogits[0..., -1, 0...]
                let argmaxArr = slice.argMax(axis: -1)
                asyncEval(argmaxArr)
                nextLast = slice
                nextTokenArr = argmaxArr
            }

            let curTokenInt = curTokenArr.item(Int.self)
            try Task.checkCancellation()

            if eosTokenIds.contains(curTokenInt) {
                break
            }
            if checkRepeatedWord, polarityAlternative == nil, curTokenInt == generatedTokens.last,
               let previousLogits, let token = competingNegation(previousLogits, selected: curTokenInt, tokenizer: tokenizer) {
                polarityAlternative = (generatedTokens.count - 1, token)
            }
            generatedTokens.append(curTokenInt)

            // Stop decoding when it loops over a small set of tokens.
            if generatedTokens.count >= 24, Set(generatedTokens.suffix(24)).count <= 3 {
                break
            }

            if tokenIndex == maxTokens - 1 {
                break
            }

            if needCalibratedHeaderCheck {
                let nextInArr = MLXArray([Int32(curTokenInt)]).expandedDimensions(axis: 0)
                let nextLogits = callAsFunction(inputIds: nextInArr, cache: cache)
                let slice = nextLogits[0..., -1, 0...]
                var argmaxArr = slice.argMax(axis: -1)
                if curTokenInt == tokenizer.convertTokenToId("language"),
                   let english = tokenizer.convertTokenToId("ĠEnglish"),
                   let chinese = tokenizer.convertTokenToId("ĠChinese"),
                   argmaxArr.item(Int.self) == english,
                   (slice[0, english] - slice[0, chinese]).item(Float.self) <= log(Float(100)) {
                    // An ambiguous English header can translate code-switching before the words are emitted.
                    argmaxArr = MLXArray([Int32(chinese)])
                    triedMixedLanguage = true
                }
                asyncEval(argmaxArr)
                nextLast = slice
                nextTokenArr = argmaxArr
            }

            if checkRepeatedWord {
                previousLogits = currentLogits
                currentLogits = nextLast
            }
            curTokenArr = nextTokenArr!

            if tokenIndex > 0 && tokenIndex % 256 == 0 {
                GPU.clearCache()
            }
        }

        let decodedText = tokenizer.decode(tokens: generatedTokens)
        let parsed = parseGeneratedChunk(decodedText, forcedLanguage: language)

        let alternativeText = polarityAlternative.map { alternative in
            generatedTokens[alternative.index] = alternative.token
            return parseGeneratedChunk(tokenizer.decode(tokens: generatedTokens), forcedLanguage: language).text
        }
        let cachedFeatures = (triedMixedLanguage || retainFeatures) ? (audioFeatures, numAudioTokens) : nil
        return DecodedChunk(text: parsed.text, language: parsed.language,
            triedMixedLanguage: triedMixedLanguage, polarityAlternative: alternativeText,
            cachedFeatures: cachedFeatures)
    }



    private func spokenUnits(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains))
    }

    private func competingNegation(_ logits: MLXArray, selected: Int, tokenizer: Tokenizers.Tokenizer) -> Int? {
        let top = argPartition(logits, kth: logits.dim(-1) - 2, axis: -1)[0, (-2)...].asArray(Int32.self)
        guard let other = top.first(where: { Int($0) != selected }).map(Int.init),
              ["不", "别", "没", "不要", "没有", "勿"].contains(tokenizer.decode(tokens: [other])),
              (logits[0, selected] - logits[0, other]).item(Float.self) <= log(Float(10)) else { return nil }
        return other
    }

    // MARK: - Weight Sanitization

    public static func sanitize(weights: [String: MLXArray], skipLmHead: Bool = true) -> [String: MLXArray] {
        var sanitized: [String: MLXArray] = [:]
        let isFormatted = !weights.keys.contains { $0.hasPrefix("thinker.") }

        for (key, var value) in weights {
            var newKey = key

            // Strip thinker prefix
            if newKey.hasPrefix("thinker.") {
                newKey = String(newKey.dropFirst("thinker.".count))
            }

            // Skip lm_head for ASR (tied to embeddings)
            if skipLmHead && newKey == "lm_head.weight" {
                continue
            }

            // Transpose Conv2d weights from PyTorch format
            if !isFormatted && newKey.contains("conv2d") && newKey.contains("weight") && value.ndim == 4 {
                value = value.transposed(0, 2, 3, 1)
            }

            sanitized[newKey] = value
        }

        return sanitized
    }

    public static func fromModelDirectory(_ modelDir: URL, useCalibratedDecoder: Bool = false) async throws -> Qwen3ASRModel {
        // Load config
        let configPath = modelDir.appendingPathComponent("config.json")
        let configData = try Data(contentsOf: configPath)
        let config = try JSONDecoder().decode(Qwen3ASRConfig.self, from: configData)

        // Get per-layer quantization
        let perLayerQuantization = config.perLayerQuantization

        let ane: CoreMLAudioEncoder? = (config.audioConfig.nWindow == 50 && config.audioConfig.nWindowInfer == 800)
            ? CoreMLAudioEncoder(
                directory: modelDir, dModel: config.audioConfig.dModel, outputDim: config.audioConfig.outputDim)
            : nil

        // Create model
        let model = Qwen3ASRModel(config, useCalibratedDecoder: useCalibratedDecoder, coremlEncoder: ane)

        // The installer prepares tokenizer.json for repositories that only ship BPE files.
        guard FileManager.default.fileExists(atPath:modelDir.appendingPathComponent("tokenizer.json").path) else {throw VoiceError("语音分词器不完整，请在模型管理中重新准备模型。")}

        // Load tokenizer
        model.tokenizer = try await SpeechTokenizer.load(from: modelDir)

        // Load and apply weights inside a local scope so raw safetensor buffers are released before eval.
        try {
            var weights: [String: MLXArray] = [:]
            let fileManager = FileManager.default
            let files = try fileManager.contentsOfDirectory(at: modelDir, includingPropertiesForKeys: nil)
            let safetensorFiles = files.filter { $0.pathExtension == "safetensors" }

            for file in safetensorFiles {
                let fileWeights = try MLX.loadArrays(url: file)
                weights.merge(fileWeights) { _, new in new }
            }

            let skipLmHead = config.textConfig.tieWordEmbeddings
            var sanitizedWeights = Qwen3ASRModel.sanitize(weights: weights, skipLmHead: skipLmHead)
            weights.removeAll()
            if ane != nil {
                sanitizedWeights = sanitizedWeights.filter { !$0.key.hasPrefix("audio_tower.layers.") }
            }

            if perLayerQuantization != nil {
                quantize(model: model) { path, module in
                    // Don't quantize audio tower
                    if path.hasPrefix("audio_tower") {
                        return nil
                    }
                    // Check if scales exist for this layer in sanitized weights
                    if sanitizedWeights["\(path).scales"] != nil {
                        return perLayerQuantization?.quantization(layer: path)?.asTuple
                    }
                    return nil
                }
            }

            try model.update(parameters: ModuleParameters.unflattened(sanitizedWeights), verify: .all)
        }()

        if ane == nil, ProcessInfo.processInfo.environment["YUJI_ENABLE_ASR_ENC_Q8"] == "1" {
            MLXNN.quantize(model: model.audioTower, groupSize: 64, bits: 8) { _, module in
                module is Linear
            }
        }

        eval(model)
        GPU.clearCache()

        return model
    }

}
