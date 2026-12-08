import Foundation
import MLX

/// One WaveNet layer array as used by NAM's A2 trainer: a single layer array, LeakyReLU,
/// no gating, layer1x1 active, no head1x1, a head-rechannel convolution, no top-level head.
public struct WaveNetConfig: Sendable, Equatable {
    public var name: String
    public var channels: Int
    public var kernelSizes: [Int]
    public var dilations: [Int]
    public var headKernelSize: Int
    public var headScale: Double
    public var negativeSlope: Double = 0.01  // Double so the export writes 0.01 like Python

    public static let a2KernelSizes = [6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 15, 15, 6, 6, 6, 6, 6, 6, 6]
    public static let a2Dilations = [1, 3, 7, 17, 41, 101, 239, 1, 3, 7, 17, 41, 101, 239, 1, 13, 1, 3, 7, 17, 41, 101, 239]

    public static func a2(channels: Int) -> WaveNetConfig {
        WaveNetConfig(name: "channels_\(channels)", channels: channels, kernelSizes: a2KernelSizes,
                      dilations: a2Dilations, headKernelSize: 16, headScale: 0.01)
    }

    /// The packed submodels of NAM's A2 configuration, smallest first.
    public static let a2Submodels: [WaveNetConfig] = [a2(channels: 3), a2(channels: 8)]

    public var receptiveFieldWithoutHead: Int {
        1 + zip(kernelSizes, dilations).reduce(0) { $0 + ($1.0 - 1) * $1.1 }
    }

    public var receptiveField: Int { receptiveFieldWithoutHead + headKernelSize - 1 }

    /// Parameter tensor shapes, in PyTorch layout and NAM export order.
    /// rechannel W; per layer: conv W, conv b, input mixer W, layer1x1 W, layer1x1 b; head W, head b.
    public var parameterShapes: [[Int]] {
        let c = channels
        var shapes: [[Int]] = [[c, 1, 1]]
        for k in kernelSizes {
            shapes += [[c, c, k], [c], [c, 1, 1], [c, c, 1], [c]]
        }
        shapes += [[1, c, headKernelSize], [1]]
        return shapes
    }

    /// Fan-in for PyTorch's default Conv1d initialization, per parameter tensor.
    var parameterFanIns: [Int] {
        let c = channels
        var f: [Int] = [1]
        for k in kernelSizes { f += [c * k, c * k, 1, c, c] }
        f += [c * headKernelSize, c * headKernelSize]
        return f
    }

    /// Number of exported weights, including the trailing head_scale.
    public var exportedWeightCount: Int {
        parameterShapes.reduce(0) { $0 + $1.reduce(1, *) } + 1
    }
}

public enum ConvImplementation: String, Sendable, CaseIterable {
    /// Gathers the K dilated taps into channels and does one matmul. Fast for NAM's tiny
    /// channel counts.
    case unfold
    /// MLX's native conv1d.
    case conv1d
}

/// Pure-function WaveNet on MLX arrays. Tensors are (batch, time, channels).
public enum WaveNet {
    /// PyTorch's default Conv1d init: U(-1/sqrt(fan_in), 1/sqrt(fan_in)) for weights and biases.
    public static func initialParameters(_ config: WaveNetConfig, rng: inout SplitMix64) -> [MLXArray] {
        zip(config.parameterShapes, config.parameterFanIns).map { shape, fanIn in
            let bound = Float(1.0 / Double(fanIn).squareRoot())
            let count = shape.reduce(1, *)
            var values = [Float](repeating: 0, count: count)
            for i in 0..<count { values[i] = (rng.nextUniformFloat() * 2 - 1) * bound }
            return MLXArray(values, shape)
        }
    }

    /// Splits a flat NAM weight list (with or without trailing head_scale) into tensors.
    public static func parameters(_ config: WaveNetConfig, fromFlat flat: [Float]) -> [MLXArray] {
        var offset = 0
        return config.parameterShapes.map { shape in
            let count = shape.reduce(1, *)
            defer { offset += count }
            return MLXArray(Array(flat[offset..<offset + count]), shape)
        }
    }

    /// Flattens tensors to NAM's weight order (without head_scale).
    public static func flatten(_ params: [MLXArray]) -> [Float] {
        params.flatMap { $0.asType(.float32).reshaped([-1]).asArray(Float.self) }
    }

    static func conv(_ x: MLXArray, weight: MLXArray, bias: MLXArray?, kernelSize k: Int, dilation d: Int,
                     impl: ConvImplementation) -> MLXArray {
        let lx = x.dim(1)
        let lout = lx - (k - 1) * d
        let cin = weight.dim(1), cout = weight.dim(0)
        var y: MLXArray
        switch impl {
        case .unfold:
            let taps: MLXArray
            if k == 1 {
                taps = x
            } else {
                var cols: [MLXArray] = []
                cols.reserveCapacity(k)
                for j in 0..<k { cols.append(x[0..., (j * d)..<(j * d + lout), 0...]) }
                taps = concatenated(cols, axis: -1)
            }
            // (Cout, Cin, K) -> (K, Cin, Cout) -> (K*Cin, Cout) to match the tap order above.
            let w = weight.transposed(2, 1, 0).reshaped([k * cin, cout])
            y = matmul(taps, w)
        case .conv1d:
            y = conv1d(x, weight.transposed(0, 2, 1), dilation: d)
        }
        if let bias { y = y + bias }
        return y
    }

    /// - Parameters:
    ///   - x: (batch, time) input audio.
    ///   - headScale: Multiplies the output (NAM's `head_scale`).
    /// - Returns: (batch, time - receptiveField + 1)
    public static func forward(_ config: WaveNetConfig, params: [MLXArray], x: MLXArray,
                               headScale: Float? = nil, impl: ConvImplementation = .unfold) -> MLXArray {
        MLXPrecision.ensure()
        let c = config.channels
        let cond = x.expandedDimensions(axis: -1)  // (B, L, 1)
        let length = cond.dim(1)
        var h = cond * params[0].reshaped([1, 1, c])  // 1x1 rechannel, no bias
        let outLength = length - (config.receptiveFieldWithoutHead - 1)
        var headSum: MLXArray?
        var p = 1
        let slope = Float(config.negativeSlope)
        for (k, d) in zip(config.kernelSizes, config.dilations) {
            let convW = params[p], convB = params[p + 1], mixW = params[p + 2]
            let l1W = params[p + 3], l1B = params[p + 4]
            p += 5
            let lx = h.dim(1)
            let z = conv(h, weight: convW, bias: convB, kernelSize: k, dilation: d, impl: impl)
            let lz = z.dim(1)
            let mix = cond[0..., (length - lz)..., 0...] * mixW.reshaped([1, 1, c])
            let z1 = z + mix
            let post = maximum(z1, z1 * slope)  // LeakyReLU, slope < 1
            let layerOut = matmul(post, l1W.reshaped([c, c]).transposed()) + l1B
            let headTerm = post[0..., (lz - outLength)..., 0...]
            headSum = headSum.map { $0 + headTerm } ?? headTerm
            h = h[0..., (lx - lz)..., 0...] + layerOut
        }
        let headW = params[p], headB = params[p + 1]
        let y = conv(headSum!, weight: headW, bias: headB, kernelSize: config.headKernelSize, dilation: 1, impl: impl)
        let scale = headScale ?? Float(config.headScale)
        return (y * scale).squeezed(axis: -1)
    }

    /// Runs the model over a long signal in chunks, prepending receptiveField-1 zeros
    /// (NAM's `pad_start=True`). Output has the same length as the input.
    public static func process(_ config: WaveNetConfig, params: [MLXArray], input: [Float],
                               headScale: Float? = nil, chunk: Int = 1 << 17,
                               impl: ConvImplementation = .unfold) -> [Float] {
        let rf = config.receptiveField
        let padded = [Float](repeating: 0, count: rf - 1) + input
        var out: [Float] = []
        out.reserveCapacity(input.count)
        var start = 0
        while start < input.count {
            let n = min(chunk, input.count - start)
            let xs = Array(padded[start..<(start + n + rf - 1)])
            let y = forward(config, params: params, x: MLXArray(xs, [1, xs.count]), headScale: headScale, impl: impl)
            out += y.reshaped([-1]).asArray(Float.self)
            start += n
        }
        return out
    }
}

/// Small deterministic RNG so training runs are reproducible.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    public mutating func nextUniformFloat() -> Float {
        Float(next() >> 40) / Float(1 << 24)
    }
}
