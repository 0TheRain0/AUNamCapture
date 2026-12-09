import Foundation

/// Input/output pair to A2 .nam file: the native equivalent of NAM's simplified trainer.
public struct CapturePipeline {
    public var options = TrainingOptions()
    public var manualLatency: Int?
    public var ignoreChecks = false
    public var user: NamUserMetadata?

    public init() {}

    public struct Output {
        public var nam: JSONValue
        public var data: PreparedData
        public var result: TrainResult
    }

    /// - Parameters:
    ///   - inputURL: NAM's input.wav (v3).
    ///   - output: The rendered/reamped output at the input's sample rate.
    public func run(inputURL: URL, output: [Double], outputRate: Int,
                    progress: (EpochReport) -> Void = { _ in },
                    log: (String) -> Void = { print($0) },
                    isCancelled: () -> Bool = { false },
                    onTrainingStart: () -> Void = {}) throws -> Output {
        let fileData = try Data(contentsOf: inputURL)
        let (input, info) = try WAV.read(data: fileData)
        guard info.channels == 1 else { throw DataPrepError.notMono(info.channels) }
        let configs = WaveNetConfig.a2Submodels
        let data = try DataPrep.prepare(
            inputFileData: fileData, input: input, inputRate: info.sampleRate,
            output: output, outputRate: outputRate, nx: configs[0].receptiveField,
            manualLatency: manualLatency, ignoreChecks: ignoreChecks, log: log)
        let trainer = Trainer(data: data, configs: configs, options: options)
        onTrainingStart()
        let result = try trainer.run(progress: progress, log: log, isCancelled: isCancelled)
        for (c, (e, ep)) in zip(configs, zip(result.bestValidationESR, result.bestEpoch)) {
            log(String(format: "%@: best validation ESR %.5f (epoch %d)", c.name, e, ep))
        }
        let training = NamTrainingMetadata(
            ignoreChecks: ignoreChecks, manualLatency: manualLatency, calibration: data.latency,
            checks: data.checks, validationESR: result.bestValidationESR.last)
        let nam = try NamExport.container(result: result, yScale: data.yScale, sampleRate: Double(data.sampleRate),
                                          user: user, training: training, log: log)
        return Output(nam: nam, data: data, result: result)
    }

    public static func esrComment(_ esr: Double) -> String {
        if esr < 0.01 { return "Great!" }
        if esr < 0.035 { return "Not bad!" }
        if esr < 0.1 { return "...This *might* sound ok!" }
        if esr < 0.3 { return "...This probably won't sound great :(" }
        return "...Something seems to have gone wrong."
    }
}
