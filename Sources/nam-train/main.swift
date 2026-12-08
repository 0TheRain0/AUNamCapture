import Foundation
import NAMKit

// Headless A2 trainer: nam-train input.wav output.wav [options]
//   --out DIR          where to write the .nam (default: current directory)
//   --name NAME        model name / file basename (default: model)
//   --epochs N         (default 100)
//   --latency N        manual latency in samples
//   --ignore-checks
//   --no-compile
//   --conv unfold|conv1d
//   --seed N

func usage() -> Never {
    print("usage: nam-train input.wav output.wav [--out DIR] [--name NAME] [--epochs N] [--latency N] [--ignore-checks] [--no-compile] [--conv unfold|conv1d] [--seed N]")
    exit(2)
}

var args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { usage() }
let inputURL = URL(fileURLWithPath: args.removeFirst())
let outputURL = URL(fileURLWithPath: args.removeFirst())
var outDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
var name = "model"
var pipeline = CapturePipeline()
while !args.isEmpty {
    let a = args.removeFirst()
    func value() -> String { guard !args.isEmpty else { usage() }; return args.removeFirst() }
    switch a {
    case "--out": outDir = URL(fileURLWithPath: value())
    case "--name": name = value()
    case "--epochs": pipeline.options.epochs = Int(value()) ?? 100
    case "--latency": pipeline.manualLatency = Int(value())
    case "--ignore-checks": pipeline.ignoreChecks = true
    case "--no-compile": pipeline.options.compile = false
    case "--conv": pipeline.options.convImplementation = ConvImplementation(rawValue: value()) ?? .unfold
    case "--seed": pipeline.options.seed = UInt64(value()) ?? 0
    default: usage()
    }
}
pipeline.user = NamUserMetadata(name: name)

do {
    let (output, info) = try WAV.read(url: outputURL)
    let started = Date()
    let result = try pipeline.run(
        inputURL: inputURL, output: output, outputRate: info.sampleRate,
        progress: { r in
            let esr = r.validationESR.map { String(format: "%.5f", $0) }.joined(separator: " / ")
            print(String(format: "epoch %3d/%d  loss %.6f  val ESR %@  lr %.5f  %.1fs",
                         r.epoch, r.totalEpochs, r.trainLoss, esr, r.learningRate, r.epochSeconds))
        })
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let url = outDir.appendingPathComponent("\(name).nam")
    try NamExport.write(result.nam, to: url)
    let esr = result.result.bestValidationESR.last ?? .nan
    print(String(format: "Validation ESR %.5f %@", esr, CapturePipeline.esrComment(esr)))
    print(String(format: "Wrote %@ in %.0f s", url.path, Date().timeIntervalSince(started)))
} catch {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
    exit(1)
}
