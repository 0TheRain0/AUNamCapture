import AVFoundation
import AppKit
import Foundation
import NAMKit

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

@MainActor
final class AppModel: ObservableObject {
    let host = PluginHost()

    // Capture settings
    @Published var inputURL: URL? = AppModel.defaultInputURL()
    @Published var outputFolder: URL = AppModel.defaultOutputFolder()
    @Published var channelMode: OutputChannelMode = .mid
    @Published var preRollSeconds = 1.0
    @Published var auditionSource: AuditionSource = .file
    @Published var diFile: URL? = UserDefaults.standard.url(forKey: "diFile")

    // Metadata / training settings
    @Published var metadata = NamUserMetadata(name: "", modeledBy: UserDefaults.standard.string(forKey: "modeledBy") ?? "")
    @Published var epochs = 100
    @Published var ignoreChecks = false
    @Published var useManualLatency = false
    @Published var manualLatency = 0

    // State
    @Published var status = "Choose a plugin."
    @Published var renderProgress: Double?
    @Published var outputPeakDB: Double?
    @Published var capturedOutputURL: URL?
    @Published var isTraining = false
    @Published var epochReports: [EpochReport] = []
    @Published var trainProgressNote = ""
    @Published var resultURL: URL?
    @Published var log: [String] = []
    @Published var errorMessage: String?

    private var capturedOutput: [Float]?
    private var cancelFlag = CancelFlag()

    static func defaultInputURL() -> URL? {
        if let saved = UserDefaults.standard.url(forKey: "inputURL"), FileManager.default.fileExists(atPath: saved.path) {
            return saved
        }
        return Bundle.main.url(forResource: "input", withExtension: "wav")
    }

    static func defaultOutputFolder() -> URL {
        if let saved = UserDefaults.standard.url(forKey: "outputFolder") { return saved }
        return FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NAM Captures", isDirectory: true)
    }

    func appendLog(_ s: String) {
        log.append(s)
        if log.count > 2000 { log.removeFirst(log.count - 2000) }
    }

    // MARK: Plugin

    func load(_ component: AVAudioUnitComponent) {
        Task {
            do {
                status = "Loading \(component.name)…"
                try await host.load(component)
                if (metadata.name ?? "").isEmpty { metadata.name = component.name }
                if (metadata.gearMake ?? "").isEmpty { metadata.gearMake = component.manufacturerName }
                if (metadata.gearModel ?? "").isEmpty { metadata.gearModel = component.name }
                status = "Loaded \(component.name). Open its window and dial in your sound."
                capturedOutput = nil
                capturedOutputURL = nil
                await host.openPluginWindow()
            } catch {
                errorMessage = "Couldn't load \(component.name): \(error.localizedDescription)"
            }
        }
    }

    func toggleAudition() {
        do {
            if host.isAuditioning { host.stopAudition() }
            else { try host.startAudition(source: auditionSource, diFile: diFile) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Capture

    func runCaptureAndTrain() {
        Task { @MainActor in
            if await render() { train() }
        }
    }

    @discardableResult
    func render() async -> Bool {
        guard host.audioUnit != nil else { errorMessage = "Load a plugin first."; return false }
        guard let inputURL else { errorMessage = "Choose NAM's input.wav first."; return false }
        UserDefaults.standard.set(inputURL, forKey: "inputURL")
        status = "Rendering input.wav through \(host.loadedComponent?.name ?? "plugin")…"
        renderProgress = 0
        let host = self.host
        let preRoll = Int(preRollSeconds * 48_000)
        let mode = channelMode
        do {
            let (input, info) = try WAV.read(url: inputURL)
            guard info.sampleRate == 48_000 else { throw DataPrepError.sampleRateMismatch(info.sampleRate, 48_000) }
            let floats = input.map(Float.init)
            let output = try await Task.detached(priority: .userInitiated) {
                try host.renderOffline(input: floats, sampleRate: 48_000, preRoll: preRoll, channelMode: mode) { p in
                    Task { @MainActor in self.renderProgress = p }
                }
            }.value
            renderProgress = nil
            let peak = output.reduce(Float(0)) { max($0, abs($1)) }
            outputPeakDB = 20 * log10(Double(max(peak, 1e-12)))
            capturedOutput = output
            let dir = try captureDirectory()
            let url = dir.appendingPathComponent("output.wav")
            try WAV.write(url: url, samples: output, sampleRate: 48_000)
            if let state = host.pluginState() {
                let data = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
                try data.write(to: dir.appendingPathComponent("plugin-state.aupreset"))
            }
            capturedOutputURL = url
            appendLog("Rendered \(output.count) samples to \(url.path), peak \(String(format: "%.2f", outputPeakDB!)) dBFS")
            if peak >= 1 {
                errorMessage = String(format: "The plugin's output peaks at %+.2f dBFS. NAM can't train on output at or above 0 dBFS; turn the plugin's output down and render again.", outputPeakDB!)
                status = "Output clipped. Lower the plugin output and render again."
                return false
            }
            status = "Rendered output.wav."
            return true
        } catch {
            renderProgress = nil
            errorMessage = error.localizedDescription
            status = "Render failed."
            return false
        }
    }

    func chooseExistingOutput(_ url: URL) {
        do {
            let (y, info) = try WAV.read(url: url)
            guard info.channels == 1 else { throw DataPrepError.notMono(info.channels) }
            capturedOutput = y.map(Float.init)
            capturedOutputURL = url
            currentCaptureDir = nil
            status = "Using \(url.lastPathComponent) as the output recording."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private var currentCaptureDir: URL?

    private func captureDirectory() throws -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = sanitized(metadata.name ?? "") .isEmpty ? "Capture" : sanitized(metadata.name ?? "")
        let dir = outputFolder.appendingPathComponent("\(base) \(f.string(from: Date()))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        UserDefaults.standard.set(outputFolder, forKey: "outputFolder")
        currentCaptureDir = dir
        return dir
    }

    private func sanitized(_ s: String) -> String {
        s.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: Training

    func train() {
        guard let inputURL else { errorMessage = "Choose NAM's input.wav first."; return }
        guard let output = capturedOutput else { errorMessage = "Render (or choose) an output recording first."; return }
        UserDefaults.standard.set(metadata.modeledBy, forKey: "modeledBy")
        var pipeline = CapturePipeline()
        pipeline.options.epochs = epochs
        pipeline.ignoreChecks = ignoreChecks
        pipeline.manualLatency = useManualLatency ? manualLatency : nil
        pipeline.user = metadata
        let flag = CancelFlag()
        cancelFlag = flag
        isTraining = true
        epochReports = []
        resultURL = nil
        status = "Training…"
        let outputDouble = output.map(Double.init)
        let dir: URL
        do { dir = try currentCaptureDir ?? captureDirectory() } catch { errorMessage = error.localizedDescription; return }
        let baseName = sanitized(metadata.name ?? "").isEmpty ? "model" : sanitized(metadata.name ?? "")
        Task.detached(priority: .userInitiated) {
            do {
                let result = try pipeline.run(
                    inputURL: inputURL, output: outputDouble, outputRate: 48_000,
                    progress: { r in Task { @MainActor in self.epochReports.append(r) } },
                    log: { s in Task { @MainActor in self.appendLog(s) } },
                    isCancelled: { flag.isSet })
                let url = dir.appendingPathComponent("\(baseName).nam")
                try NamExport.write(result.nam, to: url)
                let esr = result.result.bestValidationESR.last ?? .nan
                await MainActor.run {
                    self.isTraining = false
                    self.resultURL = url
                    self.status = String(format: "Done. Validation ESR %.4f %@", esr, CapturePipeline.esrComment(esr))
                    self.appendLog("Wrote \(url.path)")
                }
            } catch {
                await MainActor.run {
                    self.isTraining = false
                    self.errorMessage = error.localizedDescription
                    self.status = "Training stopped."
                }
            }
        }
    }

    func stopTraining() {
        cancelFlag.set()
        status = "Stopping after this step; the best model so far will be exported…"
    }
}
