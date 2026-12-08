import Foundation
import MLX

/// The A2 learning recipe from nam/train/_resources/config_model_packed.json and
/// `nam.train.core._get_configs`.
public struct TrainingOptions: Sendable {
    public var epochs = 100
    public var batchSize = 16
    public var ny = 8192
    public var learningRate = 0.004
    public var weightDecay = 3.17e-7
    public var lrGamma = 0.994
    public var mrstftWeight = 0.0005
    public var seed: UInt64 = 0
    public var compile = true
    public var convImplementation: ConvImplementation = .unfold
    public init() {}
}

public struct EpochReport: Sendable {
    public var epoch: Int
    public var totalEpochs: Int
    public var stepsPerEpoch: Int
    public var trainLoss: Double
    public var validationESR: [Double]
    public var bestValidationESR: [Double]
    public var learningRate: Double
    public var epochSeconds: Double
}

public struct TrainResult: Sendable {
    public var configs: [WaveNetConfig]
    /// Best weights per submodel, flattened in NAM export order (no head_scale).
    public var weights: [[Float]]
    public var bestValidationESR: [Double]
    public var bestEpoch: [Int]
    public var epochsCompleted: Int
}

/// PyTorch's Adam (L2-style weight decay, bias correction).
struct Adam {
    var lr: Float
    let beta1: Float = 0.9, beta2: Float = 0.999, eps: Float = 1e-8
    let weightDecay: Float
    var m: [MLXArray]
    var v: [MLXArray]
    var step = 0

    init(params: [MLXArray], lr: Float, weightDecay: Float) {
        self.lr = lr
        self.weightDecay = weightDecay
        m = params.map { zeros($0.shape, dtype: .float32) }
        v = params.map { zeros($0.shape, dtype: .float32) }
    }

    mutating func update(_ params: [MLXArray], _ grads: [MLXArray]) -> [MLXArray] {
        step += 1
        let bc1 = 1 - pow(beta1, Float(step))
        let bc2 = 1 - pow(beta2, Float(step))
        let stepSize = lr / bc1
        let bc2Sqrt = bc2.squareRoot()
        var out: [MLXArray] = []
        out.reserveCapacity(params.count)
        for i in params.indices {
            let g = weightDecay != 0 ? grads[i] + params[i] * weightDecay : grads[i]
            m[i] = m[i] * beta1 + g * (1 - beta1)
            v[i] = v[i] * beta2 + square(g) * (1 - beta2)
            let denom = sqrt(v[i]) / bc2Sqrt + eps
            out.append(params[i] - stepSize * m[i] / denom)
        }
        return out
    }
}

public enum TrainingError: Error, LocalizedError {
    case notEnoughData
    public var errorDescription: String? { "Not enough training data for one batch." }
}

/// Trains NAM's packed A2 submodels. Packed training sums each submodel's loss over the
/// same batches with block-diagonal (independent) weights, so training the submodels side
/// by side with a summed loss is the same optimization.
public final class Trainer {
    public let configs: [WaveNetConfig]
    public let data: PreparedData
    public let options: TrainingOptions

    public init(data: PreparedData, configs: [WaveNetConfig] = WaveNetConfig.a2Submodels, options: TrainingOptions = .init()) {
        self.data = data
        self.configs = configs
        self.options = options
    }

    public var receptiveField: Int { configs.map(\.receptiveField).max()! }

    public func run(progress: (EpochReport) -> Void = { _ in },
                    log: (String) -> Void = { print($0) },
                    isCancelled: () -> Bool = { false }) throws -> TrainResult {
        let nx = receptiveField
        precondition(configs.allSatisfy { $0.receptiveField == nx }, "Packed submodels must share a receptive field")
        let ny = options.ny
        let itemCount = (data.trainX.count - nx + 1) / ny
        let stepsPerEpoch = itemCount / options.batchSize
        guard stepsPerEpoch > 0 else { throw TrainingError.notEnoughData }

        var rng = SplitMix64(seed: options.seed)
        var params: [MLXArray] = []
        var ranges: [Range<Int>] = []
        for config in configs {
            let p = WaveNet.initialParameters(config, rng: &rng)
            ranges.append(params.count..<(params.count + p.count))
            params += p
        }
        let paramCount = params.count
        let impl = options.convImplementation
        let mrstft = MultiResolutionSTFTLoss(length: ny)
        let mrstftWeight = Float(options.mrstftWeight)
        let configs = self.configs

        // arrays = params + [x, y]; returns [loss]
        let lossFunction: ([MLXArray]) -> [MLXArray] = { arrays in
            let x = arrays[paramCount], y = arrays[paramCount + 1]
            var loss = MLXArray(Float(0))
            for (config, range) in zip(configs, ranges) {
                let pred = WaveNet.forward(config, params: Array(arrays[range]), x: x, impl: impl)
                loss = loss + Losses.mse(pred, y) + mrstftWeight * mrstft(pred, y)
            }
            return [loss]
        }
        let valueAndGradient = valueAndGrad(lossFunction, argumentNumbers: Array(0..<paramCount))
        let step: ([MLXArray]) -> [MLXArray]
        if options.compile {
            step = compile { arrays in
                let (value, grads) = valueAndGradient(arrays)
                return value + grads
            }
        } else {
            step = { arrays in
                let (value, grads) = valueAndGradient(arrays)
                return value + grads
            }
        }

        var adam = Adam(params: params, lr: Float(options.learningRate), weightDecay: Float(options.weightDecay))
        var best = [Double](repeating: .infinity, count: configs.count)
        var bestEpoch = [Int](repeating: 0, count: configs.count)
        var bestParams: [[MLXArray]] = ranges.map { Array(params[$0]) }

        let valX = MLXArray(data.validationX, [1, data.validationX.count])
        let valY = MLXArray(Array(data.validationY[(nx - 1)...]), [1, data.validationY.count - nx + 1])

        log("Training \(configs.map(\.name).joined(separator: " + ")) for \(options.epochs) epochs, \(stepsPerEpoch) steps per epoch")
        let xLength = nx + ny - 1
        var order = Array(0..<itemCount)
        var epochsCompleted = 0
        var xb = [Float](repeating: 0, count: options.batchSize * xLength)
        var yb = [Float](repeating: 0, count: options.batchSize * ny)

        for epoch in 0..<options.epochs {
            if isCancelled() { break }
            let start = Date()
            order.shuffle(using: &rng)
            var lossSum = 0.0
            var stepsDone = 0
            for s in 0..<stepsPerEpoch {
                if isCancelled() { break }
                for b in 0..<options.batchSize {
                    let item = order[s * options.batchSize + b]
                    let i = item * ny
                    data.trainX.withUnsafeBufferPointer { src in
                        xb.withUnsafeMutableBufferPointer { dst in
                            dst.baseAddress!.advanced(by: b * xLength)
                                .update(from: src.baseAddress!.advanced(by: i), count: xLength)
                        }
                    }
                    data.trainY.withUnsafeBufferPointer { src in
                        yb.withUnsafeMutableBufferPointer { dst in
                            dst.baseAddress!.advanced(by: b * ny)
                                .update(from: src.baseAddress!.advanced(by: i + nx - 1), count: ny)
                        }
                    }
                }
                let out = step(params + [MLXArray(xb, [options.batchSize, xLength]), MLXArray(yb, [options.batchSize, ny])])
                let grads = Array(out[1...])
                params = adam.update(params, grads)
                eval(params + adam.m + adam.v + [out[0]])
                let loss = Double(out[0].item(Float.self))
                if loss.isFinite { lossSum += loss }
                stepsDone += 1
            }
            if stepsDone == 0 { break }

            // Validation: ESR of each submodel over the whole validation segment.
            var esrs: [Double] = []
            for (k, (config, range)) in zip(configs, ranges).enumerated() {
                let pred = WaveNet.forward(config, params: Array(params[range]), x: valX, impl: impl)
                let e = Double(Losses.esr(pred, valY).item(Float.self))
                esrs.append(e)
                if e.isFinite, e < best[k] {
                    best[k] = e
                    bestEpoch[k] = epoch + 1
                    bestParams[k] = Array(params[range])
                }
            }
            epochsCompleted = epoch + 1
            // ExponentialLR, stepped once per epoch.
            adam.lr = Float(options.learningRate * pow(options.lrGamma, Double(epoch + 1)))
            progress(EpochReport(
                epoch: epoch + 1, totalEpochs: options.epochs, stepsPerEpoch: stepsPerEpoch,
                trainLoss: lossSum / Double(stepsDone), validationESR: esrs, bestValidationESR: best,
                learningRate: Double(adam.lr), epochSeconds: Date().timeIntervalSince(start)))
        }

        return TrainResult(configs: configs, weights: bestParams.map(WaveNet.flatten),
                           bestValidationESR: best, bestEpoch: bestEpoch, epochsCompleted: epochsCompleted)
    }
}
