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

/// Where a capture is: one card in step 3 shows it.
enum CaptureStage: Equatable {
    case idle
    case rendering(Double)
    case checking
    case training(epoch: Int, total: Int, secondsLeft: Double?)
    case finishing
    case done(nam: URL, esr: Double, cancelled: Bool)
    case failed(String)

    var isRunning: Bool {
        switch self {
        case .rendering, .checking, .training, .finishing: return true
        default: return false
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    let host = PluginHost()

    static let epochs = 100
    static let preRollSeconds = 1.0

    // Step 2: monitoring
    @Published private(set) var inputDevices: [AudioDevice] = []
    @Published private(set) var outputDevices: [AudioDevice] = []
    @Published var inputUID: String? { didSet { saveDevices(); restartMonitoringIfNeeded() } }
    @Published var inputChannel = 0 { didSet { saveDevices(); restartMonitoringIfNeeded() } }
    @Published var outputUID: String? { didSet { saveDevices(); restartMonitoringIfNeeded() } }
    @Published var monitorMessage: String?

    // Step 3: capture
    @Published var name = ""
    /// Optional .nam metadata the user adds with "Details…". Blank by default (written as
    /// null, like the Python trainer); `name` only sets the file and folder name.
    @Published var details = NamUserMetadata()
    @Published var saveFolder: URL = AppModel.defaultSaveFolder() {
        didSet { UserDefaults.standard.set(saveFolder, forKey: "saveFolder") }
    }
    @Published private(set) var stage: CaptureStage = .idle

    @Published var pluginError: String?

    private var cancelFlag = CancelFlag()
    private var deviceObserver: AnyObject?
    private var suppressRestart = false

    init() {
        let d = UserDefaults.standard
        suppressRestart = true
        inputUID = d.string(forKey: "inputUID")
        inputChannel = d.integer(forKey: "inputChannel")
        outputUID = d.string(forKey: "outputUID")
        suppressRestart = false
        refreshDevices()
        deviceObserver = AudioDevices.observeChanges { [weak self] in
            Task { @MainActor in self?.refreshDevices() }
        }
        host.onMonitoringInterrupted = { [weak self] msg in
            Task { @MainActor in self?.monitorMessage = msg }
        }
    }

    static func defaultSaveFolder() -> URL {
        if let saved = UserDefaults.standard.url(forKey: "saveFolder") { return saved }
        return FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NAM Captures", isDirectory: true)
    }

    static var bundledInput: URL? { Bundle.main.url(forResource: "input", withExtension: "wav") }

    // MARK: Step 1: plugin

    func load(_ component: AVAudioUnitComponent) {
        guard !stage.isRunning else { return }
        Task {
            do {
                try await host.load(component)
                if name.isEmpty || name == previousAutoName { name = component.name }
                previousAutoName = component.name
                if case .done = stage { stage = .idle }
                if case .failed = stage { stage = .idle }
                await host.openPluginWindow()
            } catch {
                pluginError = "Couldn't load \(component.name): \(error.localizedDescription)"
            }
        }
    }
    private var previousAutoName = ""

    // MARK: Step 2: devices and monitoring

    func refreshDevices() {
        let all = AudioDevices.all()
        inputDevices = all.filter { $0.inputChannels > 0 }
        outputDevices = all.filter { $0.outputChannels > 0 }
        // A device that went away: monitoring falls back to the system default.
        if host.isMonitoring, let current = activeDevices(), !all.contains(where: { $0.uid == current.input.uid })
            || !all.contains(where: { $0.uid == current.output.uid }) {
            host.stopMonitoring()
            monitorMessage = "Your audio device was disconnected, so monitoring stopped."
        }
    }

    /// The selected devices, or the system defaults when nothing (or a missing device) is selected.
    var selectedInput: AudioDevice? {
        inputDevices.first { $0.uid == inputUID }
            ?? AudioDevices.defaultDevice(input: true).flatMap { id in inputDevices.first { $0.id == id } }
            ?? inputDevices.first
    }

    var selectedOutput: AudioDevice? {
        outputDevices.first { $0.uid == outputUID }
            ?? AudioDevices.defaultDevice(input: false).flatMap { id in outputDevices.first { $0.id == id } }
            ?? outputDevices.first
    }

    private var monitoredDevices: (input: AudioDevice, output: AudioDevice)?
    private func activeDevices() -> (input: AudioDevice, output: AudioDevice)? { monitoredDevices }

    var monitoring: Bool {
        get { host.isMonitoring }
        set { newValue ? startMonitoring() : host.stopMonitoring() }
    }

    func startMonitoring() {
        monitorMessage = nil
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    if granted { self.startMonitoring() } else { self.monitorMessage = AppModel.micDeniedMessage }
                }
            }
            return
        default:
            monitorMessage = AppModel.micDeniedMessage
            return
        }
        guard let input = selectedInput, let output = selectedOutput else {
            monitorMessage = "No audio input or output found. Connect your audio interface."
            return
        }
        let channel = min(inputChannel, max(0, input.inputChannels - 1))
        do {
            try host.startMonitoring(input: input, inputChannel: channel, output: output)
            monitoredDevices = (input, output)
        } catch {
            monitorMessage = error.localizedDescription
        }
    }

    static let micDeniedMessage = "AU NAM Capture isn't allowed to use audio input. Turn it on in System Settings → Privacy & Security → Microphone, then try again."

    private func restartMonitoringIfNeeded() {
        guard !suppressRestart, host.isMonitoring else { return }
        startMonitoring()
    }

    private func saveDevices() {
        let d = UserDefaults.standard
        d.set(inputUID, forKey: "inputUID")
        d.set(inputChannel, forKey: "inputChannel")
        d.set(outputUID, forKey: "outputUID")
    }

    // MARK: Step 3: capture

    func capture() {
        guard !stage.isRunning else { return }
        guard let component = host.loadedComponent, host.audioUnit != nil else {
            stage = .failed("Load a plugin first.")
            return
        }
        guard let inputURL = AppModel.bundledInput else {
            stage = .failed("NAM's input.wav is missing from the app.")
            return
        }
        host.stopMonitoring()
        let flag = CancelFlag()
        cancelFlag = flag
        let modelName = name.trimmingCharacters(in: .whitespaces).isEmpty ? component.name : name.trimmingCharacters(in: .whitespaces)
        let user = details
        let dir: URL
        do {
            dir = try makeCaptureFolder(for: modelName)
        } catch {
            stage = .failed("Couldn't create a folder in \(saveFolder.path): \(error.localizedDescription)")
            return
        }
        let logger = FileLog(url: dir.appendingPathComponent("capture-log.txt"))
        logger.write("Capturing \(component.manufacturerName) \(component.name) v\(component.versionString)")
        let host = self.host
        stage = .rendering(0)

        Task.detached(priority: .userInitiated) {
            do {
                // Render
                let (input, info) = try WAV.read(url: inputURL)
                guard info.sampleRate == 48_000 else { throw DataPrepError.sampleRateMismatch(info.sampleRate, 48_000) }
                let output = try host.renderOffline(
                    input: input.map(Float.init), sampleRate: 48_000, preRoll: Int(AppModel.preRollSeconds * 48_000),
                    progress: { p in Task { @MainActor in if case .rendering = self.stage { self.stage = .rendering(p) } } },
                    isCancelled: { flag.isSet })
                let peak = output.reduce(Float(0)) { max($0, abs($1)) }
                let peakDB = 20 * log10(Double(max(peak, 1e-12)))
                try WAV.write(url: dir.appendingPathComponent("output.wav"), samples: output, sampleRate: 48_000)
                if let state = host.pluginState() {
                    let data = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
                    try data.write(to: dir.appendingPathComponent("\(component.name).aupreset"))
                }
                logger.write(String(format: "Rendered output.wav, peak %.2f dBFS", peakDB))
                if peak >= 1 {
                    throw FriendlyError(String(format: "The plugin's output is too loud (it peaks at %+.1f dBFS). Turn its output level down a few dB and capture again.", peakDB))
                }
                if flag.isSet { throw PluginHostError.cancelled }

                // Check + train
                await MainActor.run { self.stage = .checking }
                var pipeline = CapturePipeline()
                pipeline.options.epochs = AppModel.epochs
                pipeline.user = user
                let started = Date()
                let result = try pipeline.run(
                    inputURL: inputURL, output: output.map(Double.init), outputRate: 48_000,
                    progress: { r in
                        let left = Date().timeIntervalSince(started) / Double(r.epoch) * Double(r.totalEpochs - r.epoch)
                        Task { @MainActor in
                            switch self.stage {
                            case .checking, .training:
                                self.stage = .training(epoch: r.epoch, total: r.totalEpochs, secondsLeft: left)
                            default: break  // finishing after Cancel
                            }
                        }
                        logger.write(String(format: "epoch %d/%d loss %.6f val ESR %@", r.epoch, r.totalEpochs, r.trainLoss,
                                            r.validationESR.map { String(format: "%.5f", $0) }.joined(separator: " / ")))
                    },
                    log: { logger.write($0) },
                    isCancelled: { flag.isSet },
                    onTrainingStart: {
                        Task { @MainActor in
                            if case .checking = self.stage { self.stage = .training(epoch: 0, total: AppModel.epochs, secondsLeft: nil) }
                        }
                    })
                if result.result.epochsCompleted == 0 { throw PluginHostError.cancelled }
                let url = dir.appendingPathComponent("\(AppModel.sanitized(modelName)).nam")
                try NamExport.write(result.nam, to: url)
                let esr = result.result.bestValidationESR.last ?? .nan
                logger.write("Wrote \(url.path)")
                await MainActor.run {
                    self.stage = .done(nam: url, esr: esr, cancelled: result.result.epochsCompleted < AppModel.epochs)
                }
            } catch {
                logger.write("Stopped: \(error.localizedDescription)")
                let message = AppModel.friendlyMessage(for: error)
                await MainActor.run {
                    self.stage = flag.isSet && message == nil ? .idle : .failed(message ?? "Cancelled.")
                }
            }
        }
    }

    /// Stops a capture. During training the best model so far is exported.
    func cancel() {
        cancelFlag.set()
        if case .training = stage { stage = .finishing }
    }

    /// "New Capture": back to the form, with the details blank again.
    func dismissResult() {
        guard !stage.isRunning else { return }
        if case .done = stage { details = NamUserMetadata() }
        stage = .idle
    }

    private func makeCaptureFolder(for modelName: String) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        let base = AppModel.sanitized(modelName)
        var dir = saveFolder.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while fm.fileExists(atPath: dir.path) {
            dir = saveFolder.appendingPathComponent("\(base) \(n)", isDirectory: true)
            n += 1
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func sanitized(_ s: String) -> String {
        let cleaned = s.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Capture" : cleaned
    }

    /// Plain-language versions of the data checks' errors; nil for a user cancel.
    nonisolated static func friendlyMessage(for error: Error) -> String? {
        if case PluginHostError.cancelled = error { return nil }
        if let e = error as? FriendlyError { return e.message }
        if let e = error as? DataPrepError {
            switch e {
            case .checksFailed:
                return "The plugin didn't sound the same at the start and end of the capture signal. Turn off anything that changes over time (modulation, delay, reverb, randomness, auto-gain, noise gates) and capture again."
            case .outputClipped:
                return "The plugin's output is too loud. Turn its output level down a few dB and capture again."
            case .latencyNotDetected:
                return "No sound came out of the plugin, so the capture couldn't be lined up. Check that the plugin isn't bypassed or muted."
            default:
                return e.localizedDescription
            }
        }
        return error.localizedDescription
    }
}

struct FriendlyError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Appends timestamped lines to the capture's log file.
final class FileLog: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init(url: URL) {
        self.url = url
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }

    func write(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        h.seekToEndOfFile()
        h.write(Data("[\(formatter.string(from: Date()))] \(line)\n".utf8))
        try? h.close()
    }
}
