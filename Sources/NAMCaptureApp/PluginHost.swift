import AVFoundation
import AppKit
import AudioToolbox
import CoreAudioKit

enum OutputChannelMode: String, CaseIterable, Identifiable {
    case mid = "Mono sum (L+R)/2"
    case left = "Left"
    case right = "Right"
    var id: String { rawValue }
}

enum AuditionSource: String, CaseIterable, Identifiable {
    case file = "DI file (loop)"
    case liveInput = "Audio interface input"
    var id: String { rawValue }
}

enum PluginHostError: Error, LocalizedError {
    case noPlugin
    case renderFailed(String)
    var errorDescription: String? {
        switch self {
        case .noPlugin: return "Load a plugin first."
        case .renderFailed(let s): return "Offline render failed: \(s)"
        }
    }
}

/// Hosts one Audio Unit effect: discovery, UI, live audition and offline rendering.
final class PluginHost: ObservableObject {
    @Published private(set) var components: [AVAudioUnitComponent] = []
    @Published private(set) var loadedComponent: AVAudioUnitComponent?
    @Published private(set) var isAuditioning = false

    private(set) var audioUnit: AVAudioUnit?
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let inputMixer = AVAudioMixerNode()
    private var pluginWindow: NSWindow?
    private let renderLock = NSLock()

    init() {
        engine.attach(player)
        engine.attach(inputMixer)
    }

    // MARK: Discovery

    func refreshComponents() {
        func list(_ type: OSType) -> [AVAudioUnitComponent] {
            let d = AudioComponentDescription(componentType: type, componentSubType: 0, componentManufacturer: 0,
                                              componentFlags: 0, componentFlagsMask: 0)
            return AVAudioUnitComponentManager.shared().components(matching: d)
        }
        // Apple's built-in example/utility AUs (AUDelay, AUMatrixReverb, ...) aren't capture targets.
        let all = list(kAudioUnitType_Effect) + list(kAudioUnitType_MusicEffect)
        components = all.filter { $0.audioComponentDescription.componentManufacturer != kAudioUnitManufacturer_Apple }.sorted {
            ($0.manufacturerName.lowercased(), $0.name.lowercased()) < ($1.manufacturerName.lowercased(), $1.name.lowercased())
        }
    }

    // MARK: Loading

    @MainActor
    func load(_ component: AVAudioUnitComponent) async throws {
        stopAudition()
        closePluginWindow()
        if let old = audioUnit {
            engine.detach(old)
            audioUnit = nil
        }
        let au = try await AVAudioUnit.instantiate(with: component.audioComponentDescription, options: [])
        engine.attach(au)
        audioUnit = au
        loadedComponent = component
    }

    var latencySamples48k: Int {
        guard let au = audioUnit else { return 0 }
        return Int((au.auAudioUnit.latency * 48_000).rounded())
    }

    // MARK: Plugin window

    @MainActor
    func openPluginWindow() async {
        guard let au = audioUnit else { return }
        if let w = pluginWindow { w.makeKeyAndOrderFront(nil); return }
        let vc: NSViewController? = await withCheckedContinuation { cont in
            au.auAudioUnit.requestViewController { cont.resume(returning: $0) }
        }
        let controller = vc ?? GenericParametersViewController(audioUnit: au.auAudioUnit)
        var size = controller.preferredContentSize
        if size.width < 50 || size.height < 50 { size = controller.view.frame.size }
        if size.width < 50 || size.height < 50 { size = NSSize(width: 640, height: 400) }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = loadedComponent?.name ?? "Plugin"
        window.contentViewController = controller
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        pluginWindow = window
    }

    @MainActor
    func closePluginWindow() {
        pluginWindow?.close()
        pluginWindow = nil
    }

    // MARK: Audition

    func startAudition(source: AuditionSource, diFile: URL?) throws {
        guard let au = audioUnit else { throw PluginHostError.noPlugin }
        stopAudition()
        let sr = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let stereo = AVAudioFormat(standardFormatWithSampleRate: sr > 0 ? sr : 48_000, channels: 2)!
        engine.connect(au, to: engine.mainMixerNode, format: stereo)
        switch source {
        case .file:
            guard let diFile else { throw PluginHostError.renderFailed("Choose a DI file to loop.") }
            let file = try AVAudioFile(forReading: diFile)
            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
            else { return }
            try file.read(into: buf)
            engine.connect(player, to: inputMixer, format: file.processingFormat)
            engine.connect(inputMixer, to: au, format: stereo)
            try engine.start()
            player.scheduleBuffer(buf, at: nil, options: .loops)
            player.play()
        case .liveInput:
            let inFormat = engine.inputNode.inputFormat(forBus: 0)
            engine.connect(engine.inputNode, to: inputMixer, format: inFormat)
            engine.connect(inputMixer, to: au, format: stereo)
            try engine.start()
        }
        isAuditioning = true
    }

    func stopAudition() {
        player.stop()
        engine.stop()
        engine.disconnectNodeInput(inputMixer)
        engine.disconnectNodeOutput(engine.inputNode)
        if let au = audioUnit {
            engine.disconnectNodeInput(au)
            engine.disconnectNodeOutput(au)
        }
        isAuditioning = false
    }

    // MARK: Offline render

    /// Renders `input` (mono) through the loaded plugin and returns a mono output aligned to
    /// the input: `preRoll` frames of silence warm the plugin up first, and the plugin's
    /// reported latency is removed. NAM's blip calibration handles any residual delay.
    func renderOffline(input: [Float], sampleRate: Double, preRoll: Int, channelMode: OutputChannelMode,
                       progress: @escaping (Double) -> Void) throws -> [Float] {
        renderLock.lock(); defer { renderLock.unlock() }
        guard let au = audioUnit else { throw PluginHostError.noPlugin }
        stopAudition()

        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let maxFrames: AVAudioFrameCount = 4096
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxFrames)
        let source = AVAudioPlayerNode()
        engine.attach(source)
        defer {
            source.stop()
            engine.stop()
            engine.disconnectNodeOutput(source)
            engine.detach(source)
            engine.disconnectNodeInput(au)
            engine.disconnectNodeOutput(au)
            engine.disableManualRenderingMode()
        }
        engine.connect(source, to: au, format: format)
        engine.connect(au, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 1
        au.auAudioUnit.reset()

        let latency = max(0, Int((au.auAudioUnit.latency * sampleRate).rounded()))
        let total = preRoll + input.count + latency
        guard let srcBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)) else {
            throw PluginHostError.renderFailed("Couldn't allocate \(total) frames")
        }
        srcBuf.frameLength = AVAudioFrameCount(total)
        for ch in 0..<2 {
            let p = srcBuf.floatChannelData![ch]
            p.update(repeating: 0, count: total)
            input.withUnsafeBufferPointer { p.advanced(by: preRoll).update(from: $0.baseAddress!, count: input.count) }
        }
        source.scheduleBuffer(srcBuf, at: nil)
        try engine.start()
        source.play()

        guard let out = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: maxFrames) else {
            throw PluginHostError.renderFailed("Couldn't allocate output buffer")
        }
        var rendered = [Float]()
        rendered.reserveCapacity(total)
        var stalls = 0
        while rendered.count < total {
            let n = AVAudioFrameCount(min(Int(maxFrames), total - rendered.count))
            let status = try engine.renderOffline(n, to: out)
            switch status {
            case .success:
                let frames = Int(out.frameLength)
                let channels = Int(out.format.channelCount)
                let l = out.floatChannelData![0]
                let r = out.floatChannelData![channels > 1 ? 1 : 0]
                for i in 0..<frames {
                    switch channelMode {
                    case .mid: rendered.append(0.5 * (l[i] + r[i]))
                    case .left: rendered.append(l[i])
                    case .right: rendered.append(r[i])
                    }
                }
                stalls = 0
            case .insufficientDataFromInputNode, .cannotDoInCurrentContext:
                stalls += 1
                if stalls > 1000 { throw PluginHostError.renderFailed("plugin stopped producing audio") }
                Thread.sleep(forTimeInterval: 0.001)
            case .error:
                throw PluginHostError.renderFailed("render error")
            @unknown default:
                throw PluginHostError.renderFailed("unknown status")
            }
            if rendered.count % (Int(maxFrames) * 64) < Int(maxFrames) {
                progress(Double(rendered.count) / Double(total))
            }
        }
        progress(1)
        return Array(rendered[(preRoll + latency)..<(preRoll + latency + input.count)])
    }

    /// The plugin's full state, saved next to the capture so it can be reproduced.
    func pluginState() -> [String: Any]? {
        audioUnit?.auAudioUnit.fullState
    }
}

/// Fallback UI for plugins without a custom view: one slider per parameter.
final class GenericParametersViewController: NSViewController {
    let audioUnit: AUAudioUnit
    private var observerToken: AUParameterObserverToken?
    private var sliders: [AUParameterAddress: NSSlider] = [:]

    init(audioUnit: AUAudioUnit) {
        self.audioUnit = audioUnit
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 520, height: 420)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        let params = audioUnit.parameterTree?.allParameters ?? []
        if params.isEmpty {
            stack.addArrangedSubview(NSTextField(labelWithString: "This plugin has no custom view or parameters."))
        }
        for p in params {
            let label = NSTextField(labelWithString: p.displayName)
            label.widthAnchor.constraint(equalToConstant: 180).isActive = true
            let slider = NSSlider(value: Double(p.value), minValue: Double(p.minValue), maxValue: Double(p.maxValue),
                                  target: self, action: #selector(changed(_:)))
            slider.tag = Int(truncatingIfNeeded: p.address)
            slider.widthAnchor.constraint(equalToConstant: 280).isActive = true
            sliders[p.address] = slider
            let row = NSStackView(views: [label, slider])
            stack.addArrangedSubview(row)
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = stack
        stack.translatesAutoresizingMaskIntoConstraints = false
        view = scroll
        observerToken = audioUnit.parameterTree?.token(byAddingParameterObserver: { [weak self] address, value in
            DispatchQueue.main.async { self?.sliders[address]?.doubleValue = Double(value) }
        })
    }

    @objc private func changed(_ sender: NSSlider) {
        guard let p = audioUnit.parameterTree?.allParameters.first(where: { Int(truncatingIfNeeded: $0.address) == sender.tag })
        else { return }
        p.setValue(AUValue(sender.doubleValue), originator: observerToken)
    }
}
