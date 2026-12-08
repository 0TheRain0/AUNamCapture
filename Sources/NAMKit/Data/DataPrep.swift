import Foundation

public struct DataChecks: Codable, Equatable, Sendable {
    public var version: Int
    public var passed: Bool
}

public enum DataPrepError: Error, LocalizedError {
    case sampleRateMismatch(Int, Int)
    case lengthMismatch(Double)
    case unknownInput
    case unsupportedInputVersion(String)
    case latencyNotDetected
    case checksFailed(String)
    case outputClipped(String)
    case notSilentBeforeStart(String)
    case notMono(Int)
    case tooShort

    public var errorDescription: String? {
        switch self {
        case .sampleRateMismatch(let a, let b):
            return "Input (\(a) Hz) and output (\(b) Hz) sample rates differ."
        case .lengthMismatch(let d):
            return String(format: "The output differs in length from the input by %.2f seconds.", d)
        case .unknownInput:
            return "The input file isn't a recognized NAM capture signal. Use the v3 input.wav."
        case .unsupportedInputVersion(let v):
            return "Input version \(v) is deprecated. Use the v3 input.wav."
        case .latencyNotDetected:
            return "No response activated the trigger in response to the input blips, so latency couldn't be calibrated. Is the plugin passing audio? Set the latency manually if needed."
        case .checksFailed(let m): return m
        case .outputClipped(let s): return "Output clipped (\(s)). Lower the plugin's output level and render again."
        case .notSilentBeforeStart(let s): return "Input isn't silent before the \(s) start."
        case .notMono(let c): return "Audio must be mono; this file has \(c) channels."
        case .tooShort: return "Audio is too short for this model's receptive field."
        }
    }
}

/// Training and validation audio, aligned and normalized exactly like the A2 trainer.
public struct PreparedData: Sendable {
    public var sampleRate: Int
    public var inputVersion: InputVersion
    public var latency: LatencyCalibration
    public var manualLatency: Int?
    public var finalLatency: Int
    public var checks: DataChecks
    public var replicateESR: Double
    /// The multiplier applied to the output so the training target sits at -18 dBFS RMS.
    /// Export divides it back out through `head_scale`.
    public var yScale: Double
    public var trainX: [Float]
    public var trainY: [Float]
    public var validationX: [Float]
    public var validationY: [Float]
}

public enum DataPrep {
    public static let requireInputPreSilenceSeconds = 0.4
    public static let normalizeLevelDBFS = -18.0
    public static let replicateESRThreshold = 0.01

    /// Ported from `nam.train.core.train` / `_get_data_config` / `nam.data.Dataset`.
    ///
    /// - Parameters:
    ///   - inputFileData: raw bytes of input.wav, used for the strong version hash.
    ///   - nx: The model's receptive field (6347 for A2).
    ///   - log: Receives the same diagnostics the Python trainer prints.
    public static func prepare(
        inputFileData: Data?,
        input: [Double], inputRate: Int,
        output: [Double], outputRate: Int,
        nx: Int,
        manualLatency: Int? = nil,
        ignoreChecks: Bool = false,
        log: (String) -> Void = { print($0) }
    ) throws -> PreparedData {
        guard inputRate == outputRate else { throw DataPrepError.sampleRateMismatch(inputRate, outputRate) }
        let delta = Double(output.count - input.count) / Double(inputRate)
        if delta < 0 || delta > 1.0 { throw DataPrepError.lengthMismatch(delta) }

        guard let version = InputVersionDetector.detect(fileData: inputFileData, samples: input, sampleRate: inputRate)
        else { throw DataPrepError.unknownInput }
        log("Input version \(version) (\(version.strongMatch ? "strong" : "weak") match)")
        guard version.major == 3 else { throw DataPrepError.unsupportedInputVersion(version.description) }

        // Latency
        let calibration = LatencyCalibrator.calibrateV3(output: output)
        if let r = calibration.recommended {
            log("Delay based on average is \(calibration.delays[0]); after safety factor, \(r)")
        }
        if calibration.warnings.matches_lookahead {
            log("WARNING: the measured delay is at the minimum value possible. Something may be wrong with the data.")
        }
        let finalLatency: Int
        if let manualLatency { finalLatency = manualLatency }
        else if let r = calibration.recommended { finalLatency = r }
        else { throw DataPrepError.latencyNotDetected }

        // V3 checks: the two validation replicates must match.
        let n = input.count
        let t = V3DataInfo.tValidate
        let replicate = esr(output[0..<t], output[(n - t)..<n])
        log(String(format: "Replicate ESR is %.8f.", replicate))
        let passed = replicate <= replicateESRThreshold
        let checks = DataChecks(version: 3, passed: passed)
        if !passed {
            let msg = String(format: "Validation replicates have a self-ESR of %.4f (over %.2f). Your gear doesn't sound like itself when played twice. Check for time-based effects (chorus, delay, reverb), modulation, noise, or settings that changed during the render.", replicate, replicateESRThreshold)
            if ignoreChecks { log("WARNING: " + msg) } else { throw DataPrepError.checksFailed(msg) }
        }

        // Truncate both to the shorter length (allow_unequal_lengths).
        let m = min(input.count, output.count)
        let x = Array(input[0..<m]), y = Array(output[0..<m])

        func split(start: Int, stop: Int?, label: String) throws -> ([Double], [Double]) {
            let s = start < 0 ? m + start : start
            let e = stop.map { $0 < 0 ? m + $0 : $0 } ?? m
            let silent = Int(requireInputPreSilenceSeconds * Double(inputRate))
            let checkStart = max(s - silent, 0)
            if x[checkStart..<s].contains(where: { $0 != 0 }) { throw DataPrepError.notSilentBeforeStart(label) }
            var xs = Array(x[s..<e]), ys = Array(y[s..<e])
            if finalLatency > 0 {
                xs.removeLast(finalLatency); ys.removeFirst(finalLatency)
            } else if finalLatency < 0 {
                xs.removeFirst(-finalLatency); ys.removeLast(-finalLatency)
            }
            guard xs.count >= nx else { throw DataPrepError.tooShort }
            if let peak = ys.map({ abs($0) }).max(), peak >= 1.0 { throw DataPrepError.outputClipped(label) }
            return (xs, ys)
        }
        let (trainX, trainY) = try split(start: V3DataInfo.trainStart, stop: V3DataInfo.validationStart, label: "training")
        let (valX, valY) = try split(start: V3DataInfo.validationStart, stop: nil, label: "validation")

        // NormalizeJointDatasetOutput(level_rms_dbfs=-18)
        let sumSquares = trainY.reduce(0.0) { $0 + $1 * $1 }
        guard sumSquares > 0 else { throw DataPrepError.checksFailed("The training output is silent. Is the plugin passing audio?") }
        let rms = (sumSquares / Double(trainY.count)).squareRoot()
        let yScale = pow(10.0, normalizeLevelDBFS / 20.0) / rms
        log(String(format: "Output RMS %.2f dBFS; scaling by %.4f for training.", 20 * log10(rms), yScale))

        return PreparedData(
            sampleRate: inputRate, inputVersion: version, latency: calibration,
            manualLatency: manualLatency, finalLatency: finalLatency, checks: checks,
            replicateESR: replicate, yScale: yScale,
            trainX: trainX.map(Float.init), trainY: trainY.map { Float($0 * yScale) },
            validationX: valX.map(Float.init), validationY: valY.map { Float($0 * yScale) })
    }

    static func esr(_ a: ArraySlice<Double>, _ b: ArraySlice<Double>) -> Double {
        var num = 0.0, den = 0.0
        for (p, t) in zip(a, b) { num += (p - t) * (p - t); den += t * t }
        let n = Double(min(a.count, b.count))
        return (num / n) / (den / n)
    }
}
