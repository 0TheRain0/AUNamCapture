import CryptoKit
import Foundation
import MLX

/// User metadata stored in a .nam file (`nam.models.metadata.UserMetadata`).
public struct NamUserMetadata: Codable, Sendable, Equatable {
    public static let gearTypes = ["amp", "pedal", "pedal_amp", "amp_cab", "amp_pedal_cab", "preamp", "studio"]
    public static let toneTypes = ["clean", "overdrive", "crunch", "hi_gain", "fuzz"]

    public var name: String?
    public var modeledBy: String?
    public var gearType: String?
    public var gearMake: String?
    public var gearModel: String?
    public var toneType: String?
    public var inputLevelDBu: Double?
    public var outputLevelDBu: Double?

    public init(name: String? = nil, modeledBy: String? = nil, gearType: String? = nil, gearMake: String? = nil,
                gearModel: String? = nil, toneType: String? = nil, inputLevelDBu: Double? = nil, outputLevelDBu: Double? = nil) {
        self.name = name; self.modeledBy = modeledBy; self.gearType = gearType; self.gearMake = gearMake
        self.gearModel = gearModel; self.toneType = toneType
        self.inputLevelDBu = inputLevelDBu; self.outputLevelDBu = outputLevelDBu
    }

    var json: [(String, JSONValue)] {
        func s(_ v: String?) -> JSONValue { v.flatMap { $0.isEmpty ? nil : JSONValue.string($0) } ?? .null }
        func d(_ v: Double?) -> JSONValue { v.map(JSONValue.double) ?? .null }
        return [("name", s(name)), ("modeled_by", s(modeledBy)), ("gear_type", s(gearType)),
                ("gear_make", s(gearMake)), ("gear_model", s(gearModel)), ("tone_type", s(toneType)),
                ("input_level_dbu", d(inputLevelDBu)), ("output_level_dbu", d(outputLevelDBu))]
    }
}

/// `nam.train.metadata.TrainingMetadata`
public struct NamTrainingMetadata: Sendable {
    public var ignoreChecks: Bool
    public var manualLatency: Int?
    public var calibration: LatencyCalibration
    public var checks: DataChecks
    public var validationESR: Double?

    public init(ignoreChecks: Bool, manualLatency: Int?, calibration: LatencyCalibration, checks: DataChecks, validationESR: Double?) {
        self.ignoreChecks = ignoreChecks; self.manualLatency = manualLatency; self.calibration = calibration
        self.checks = checks; self.validationESR = validationESR
    }

    var json: JSONValue {
        let c = calibration
        return .object([
            ("settings", .object([("ignore_checks", .bool(ignoreChecks))])),
            ("data", .object([
                ("latency", .object([
                    ("manual", manualLatency.map(JSONValue.int) ?? .null),
                    ("calibration", .object([
                        ("algorithm_version", .int(c.algorithm_version)),
                        ("delays", .array(c.delays.map(JSONValue.int))),
                        ("safety_factor", .int(c.safety_factor)),
                        ("recommended", c.recommended.map(JSONValue.int) ?? .null),
                        ("warnings", .object([
                            ("matches_lookahead", .bool(c.warnings.matches_lookahead)),
                            ("disagreement_too_high", .bool(c.warnings.disagreement_too_high)),
                            ("not_detected", .bool(c.warnings.not_detected)),
                        ])),
                    ])),
                ])),
                ("checks", .object([("version", .int(checks.version)), ("passed", .bool(checks.passed))])),
            ])),
            ("validation_esr", validationESR.map(JSONValue.double) ?? .null),
        ])
    }
}

public enum NamExport {
    public static let modelVersion = "0.7.0"
    public static let weightsHashTag = "nam-content-v1"

    // MARK: Loudness (nam/models/base.py)

    static let kWeightingSOS: [[Double]] = [
        [1.53512485958697, -2.69169618940638, 1.19839281085285, 1.0, -1.69065929318241, 0.73248077421585],
        [1.0, -2.0, 1.0, 1.0, -1.99004745483398, 0.99007225036621],
    ]

    static func sosfilt(_ x: [Double]) -> [Double] {
        var y = x
        for s in kWeightingSOS {
            let (b0, b1, b2, a1, a2) = (s[0] / s[3], s[1] / s[3], s[2] / s[3], s[4] / s[3], s[5] / s[3])
            var z1 = 0.0, z2 = 0.0
            for i in y.indices {
                let xi = y[i]
                let yi = b0 * xi + z1
                z1 = b1 * xi - a1 * yi + z2
                z2 = b2 * xi - a2 * yi
                y[i] = yi
            }
        }
        return y
    }

    /// `_burst_train_loudness_db`
    static func burstTrainLoudnessDB(_ output: [Float], inputCount: Int) -> Double {
        let y = sosfilt(output.map(Double.init))
        let bursts = 7
        let burstLength = inputCount / bursts
        let trim = min(Int(0.030 * 48_000), burstLength / 4)
        let offset = y.count - inputCount
        var levels: [Double] = []
        for b in 0..<bursts {
            let start = max(b * burstLength + trim + offset, 0)
            let stop = max((b + 1) * burstLength - trim + offset, 0)
            guard stop > start else { return -.infinity }
            var ms = 0.0
            for i in start..<stop { ms += y[i] * y[i] }
            ms /= Double(stop - start)
            if ms <= 0 { return -.infinity }
            levels.append(-0.691 + 10 * log10(ms))
        }
        return levels.reduce(0, +) / Double(levels.count) + 3.0
    }

    public static func loudnessStimulus() throws -> [Float] {
        guard let url = Bundle.module.url(forResource: "loudness_input", withExtension: "wav") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try WAV.read(url: url).samples.map(Float.init)
    }

    /// Returns (loudness dB, gain 0...1) like `_metadata_loudness` / `_metadata_gain`.
    public static func loudnessAndGain(config: WaveNetConfig, params: [MLXArray], headScale: Float,
                                       stimulus: [Float]) -> (loudness: Double, gain: Double) {
        func loudness(_ g: Float) -> Double {
            let y = WaveNet.process(config, params: params, input: stimulus.map { $0 * g }, headScale: headScale)
            return burstTrainLoudnessDB(y, inputCount: stimulus.count)
        }
        let db = loudness(1)
        let gains = (0...10).map { Float($0) / 10 }
        let linear = gains.map { g -> Double in
            let l = loudness(g)
            return l == -.infinity ? 0 : pow(10, l / 20)
        }
        let maxGain = linear.last! * Double(linear.count)
        let minGain = 0.5 * maxGain
        let normalized = (linear.reduce(0, +) - minGain) / (maxGain - minGain)
        return (db, min(max(normalized.isFinite ? normalized : 0, 0), 1))
    }

    // MARK: Model dictionaries

    static func dateJSON(_ date: Date) -> JSONValue {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return .object([("year", .int(c.year!)), ("month", .int(c.month!)), ("day", .int(c.day!)),
                        ("hour", .int(c.hour!)), ("minute", .int(c.minute!)), ("second", .int(c.second!))])
    }

    static func layerConfigJSON(_ config: WaveNetConfig) -> JSONValue {
        let n = config.kernelSizes.count
        let film: JSONValue = .object([("active", .bool(false)), ("shift", .bool(true)), ("groups", .int(1))])
        let activation: JSONValue = .object([("type", .string("LeakyReLU")), ("negative_slope", .double(Double(config.negativeSlope)))])
        var pairs: [(String, JSONValue)] = [
            ("input_size", .int(1)),
            ("condition_size", .int(1)),
            ("head", .object([("out_channels", .int(1)), ("kernel_size", .int(config.headKernelSize)), ("bias", .bool(true))])),
            ("channels", .int(config.channels)),
            ("kernel_sizes", .array(config.kernelSizes.map(JSONValue.int))),
            ("dilations", .array(config.dilations.map(JSONValue.int))),
            ("activation", .array(Array(repeating: activation, count: n))),
            ("bottleneck", .int(config.channels)),
            ("head1x1", .object([("active", .bool(false)), ("out_channels", .int(1)), ("groups", .int(1))])),
            ("layer1x1", .object([("active", .bool(true)), ("groups", .int(1))])),
            ("groups_input", .int(1)),
            ("groups_input_mixin", .int(1)),
        ]
        for key in ["conv_pre_film", "conv_post_film", "input_mixin_pre_film", "input_mixin_post_film",
                    "activation_pre_film", "activation_post_film", "layer1x1_post_film", "head1x1_post_film"] {
            pairs.append((key, film))
        }
        pairs += [
            ("gating_mode", .array(Array(repeating: .string("none"), count: n))),
            ("secondary_activation", .array(Array(repeating: .null, count: n))),
            ("slimmable", .null),
        ]
        return .object(pairs)
    }

    /// A single exported WaveNet (`WaveNet._get_export_dict` after the output scale hook).
    /// - Parameter outputScale: 1 / yScale, undoing the training-data normalization.
    public static func waveNetModel(config: WaveNetConfig, weights: [Float], outputScale: Double,
                                    sampleRate: Double, loudness: Double, gain: Double, date: Date) -> JSONValue {
        // Python: config head_scale (float64) *= scale; weights[-1] (float32 head_scale) *= scale.
        let configHeadScale = config.headScale * outputScale
        let weightHeadScale = Double(Float(config.headScale)) * outputScale
        var w: [JSONValue] = weights.map { .double(Double($0)) }
        w.append(.double(weightHeadScale))
        var metadata: [(String, JSONValue)] = [("date", dateJSON(date))]
        if loudness.isFinite { metadata.append(("loudness", .double(loudness))) }
        metadata.append(("gain", .double(gain)))
        return .object([
            ("version", .string(modelVersion)),
            ("metadata", .object(metadata)),
            ("architecture", .string("WaveNet")),
            ("config", .object([
                ("layers", .array([layerConfigJSON(config)])),
                ("head", .null),
                ("head_scale", .double(configHeadScale)),
            ])),
            ("weights", .array(w)),
            ("sample_rate", .double(sampleRate)),
        ])
    }

    /// Builds the A2 `SlimmableContainer` exactly like `PackedWaveNet.export_container`.
    public static func container(result: TrainResult, yScale: Double, sampleRate: Double,
                                 user: NamUserMetadata?, training: NamTrainingMetadata?,
                                 date: Date = Date(), log: (String) -> Void = { print($0) }) throws -> JSONValue {
        let outputScale = 1.0 / yScale
        let stimulus = try loudnessStimulus()
        var submodels: [JSONValue] = []
        var lastLoudness = -Double.infinity, lastGain = 0.0
        let n = result.configs.count
        for (i, config) in result.configs.enumerated() {
            let params = WaveNet.parameters(config, fromFlat: result.weights[i])
            let headScale = Float(config.headScale * outputScale)
            let (loudness, gain) = loudnessAndGain(config: config, params: params, headScale: headScale, stimulus: stimulus)
            log(String(format: "%@: loudness %.2f dB, gain %.3f", config.name, loudness, gain))
            let model = waveNetModel(config: config, weights: result.weights[i], outputScale: outputScale,
                                     sampleRate: sampleRate, loudness: loudness, gain: gain, date: date)
            var maxValue = Double(i + 1) / Double(n)
            if i == n - 1 { maxValue = 1.0 }
            submodels.append(.object([("max_value", .double(maxValue)), ("model", model)]))
            lastLoudness = loudness; lastGain = gain  // highest max_value is last
        }
        var metadata: [(String, JSONValue)] = [("date", dateJSON(date))]
        if lastLoudness.isFinite { metadata.append(("loudness", .double(lastLoudness))) }
        metadata.append(("gain", .double(lastGain)))
        if let user { metadata += user.json }
        if let training { metadata.append(("training", training.json)) }
        var container: JSONValue = .object([
            ("version", .string(modelVersion)),
            ("metadata", .object(metadata)),
            ("architecture", .string("SlimmableContainer")),
            ("config", .object([("submodels", .array(submodels))])),
            ("weights", .array([])),
            ("sample_rate", .double(sampleRate)),
        ])
        if let hash = weightsHash(container), case .object(var top) = container,
           let mi = top.firstIndex(where: { $0.0 == "metadata" }), case .object(var md) = top[mi].1 {
            md.append(("weights_hash", .string(hash)))
            top[mi].1 = .object(md)
            container = .object(top)
        }
        return container
    }

    // MARK: Weights hash (nam/models/content_hash.py)

    public static func weightsHash(_ model: JSONValue) -> String? {
        var leaves: [[Double]] = []
        func walk(_ m: JSONValue) -> Bool {
            guard case .string(let arch)? = m["architecture"] else { return false }
            if arch == "SlimmableContainer" {
                guard case .array(let subs)? = m["config"]?["submodels"], !subs.isEmpty else { return false }
                let sorted = subs.compactMap { s -> (Double, JSONValue)? in
                    guard let v = s["max_value"]?.doubleValue, let child = s["model"] else { return nil }
                    return (v, child)
                }.sorted { $0.0 < $1.0 }
                guard sorted.count == subs.count, Set(sorted.map(\.0)).count == sorted.count else { return false }
                return sorted.allSatisfy { walk($0.1) }
            } else if arch == "Sequential" {
                guard case .array(let models)? = m["config"]?["models"], !models.isEmpty else { return false }
                return models.allSatisfy(walk)
            } else {
                guard case .array(let w)? = m["weights"], !w.isEmpty else { return false }
                let values = w.compactMap(\.doubleValue)
                guard values.count == w.count, values.allSatisfy(\.isFinite) else { return false }
                leaves.append(values)
                return true
            }
        }
        guard walk(model) else { return nil }
        var hasher = SHA256()
        hasher.update(data: Data((weightsHashTag + "\0").utf8))
        for leaf in leaves {
            var count = UInt64(leaf.count).littleEndian
            withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
            var bytes = Data(capacity: leaf.count * 4)
            for v in leaf {
                var f = Float(v)
                if !f.isFinite { return nil }
                if f == 0 { f = 0 }  // -0 -> +0
                var bits = f.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { bytes.append(contentsOf: $0) }
            }
            hasher.update(data: bytes)
        }
        return weightsHashTag + ":" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func write(_ model: JSONValue, to url: URL) throws {
        try Data(model.serialized().utf8).write(to: url, options: .atomic)
    }
}
