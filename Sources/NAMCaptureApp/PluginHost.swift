import AVFoundation
import AppKit
import AudioToolbox
import CoreAudioKit

enum PluginHostError: Error, LocalizedError {
    case noPlugin
    case renderFailed(String)
    case cancelled
    case audioDevice(String)
    var errorDescription: String? {
        switch self {
        case .noPlugin: return "Load a plugin first."
        case .renderFailed(let s): return "Rendering through the plugin failed: \(s)"
        case .cancelled: return "Cancelled."
        case .audioDevice(let s): return s
        }
    }
}

/// Hosts one Audio Unit effect: discovery, its window, live monitoring and offline rendering.
/// Monitoring and rendering each use their own AVAudioEngine; the plugin moves between them,
/// so a render never touches the audio hardware.
final class PluginHost: ObservableObject {
    @Published private(set) var components: [AVAudioUnitComponent] = []
    @Published private(set) var loadedComponent: AVAudioUnitComponent?
    @Published private(set) var isMonitoring = false
    /// Peak level of the monitored input channel, in dBFS (about 20 updates a second).
    @Published private(set) var inputLevelDB: Double = -120

    private(set) var audioUnit: AVAudioUnit?
    private var liveEngine: AVAudioEngine?
    private var aggregate: PrivateAggregateDevice?
    private var configObserver: NSObjectProtocol?
    private var pluginWindow: NSWindow?
    private let renderLock = NSLock()

    /// Called on the main queue if monitoring stops on its own (device unplugged, format change).
    var onMonitoringInterrupted: ((String) -> Void)?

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
        stopMonitoring()
        closePluginWindow()
        audioUnit = nil
        let au = try await AVAudioUnit.instantiate(with: component.audioComponentDescription, options: [])
        audioUnit = au
        loadedComponent = component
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

    // MARK: Live monitoring

    /// Plays one input channel (mono, to both plugin inputs) through the plugin to the output
    /// device's first two channels.
    /// - Parameters:
    ///   - inputChannel: Zero-based channel of `input`.
    ///   - bufferFrames: Requested I/O buffer size; the device clamps it to what it supports.
    func startMonitoring(input: AudioDevice, inputChannel: Int, output: AudioDevice, bufferFrames: UInt32 = 128) throws {
        guard let au = audioUnit else { throw PluginHostError.noPlugin }
        stopMonitoring()

        // One AVAudioEngine drives input and output through a single I/O unit, so two
        // different devices need a (private, temporary) aggregate device.
        let deviceID: AudioDeviceID
        var outputOffset = 0
        if input.uid == output.uid {
            deviceID = input.id
        } else {
            guard let agg = PrivateAggregateDevice(input: input, output: output) else {
                throw PluginHostError.audioDevice("Couldn't combine \(input.name) and \(output.name). Try using the same device for input and output.")
            }
            aggregate = agg
            deviceID = agg.id
            outputOffset = agg.outputChannelOffset
        }
        AudioDevices.setBufferSize(deviceID, frames: bufferFrames)

        let engine = AVAudioEngine()
        guard let io = engine.inputNode.audioUnit else { throw PluginHostError.audioDevice("No audio input available.") }
        var dev = deviceID
        var err = AudioUnitSetProperty(io, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard err == noErr else { throw PluginHostError.audioDevice("Couldn't open \(input.name) (error \(err)).") }

        // Read only the chosen device channel, twice, as a stereo pair: the I/O unit's channel
        // map does the selection. (Feeding all of an interface's channels to a mixer doesn't
        // work: AVAudioMixerNode can't downmix e.g. 10 unlabeled channels and outputs silence.)
        let hwFormat = engine.inputNode.inputFormat(forBus: 0)
        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            throw PluginHostError.audioDevice("\(input.name) has no usable input.")
        }
        let sr = hwFormat.sampleRate
        let stereo = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        var inMap: [Int32] = [Int32(inputChannel), Int32(inputChannel)]
        err = AudioUnitSetProperty(io, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1,
                                   &inMap, UInt32(inMap.count * MemoryLayout<Int32>.size))
        if err != noErr { throw PluginHostError.audioDevice("Couldn't select input \(inputChannel + 1) (error \(err)).") }

        // Plugin output goes out as stereo at the device rate (the engine's implicit main-mixer
        // connection can keep a stale 44.1 kHz format). The I/O unit maps the stereo pair to
        // the output device's first two channels: within an aggregate, those come after the
        // input device's own outputs.
        if outputOffset > 0, let outIO = engine.outputNode.audioUnit {
            let outChannels = Int(engine.outputNode.outputFormat(forBus: 0).channelCount)
            var outMap = [Int32](repeating: -1, count: outChannels)
            if outputOffset < outChannels { outMap[outputOffset] = 0 }
            if outputOffset + 1 < outChannels { outMap[outputOffset + 1] = 1 }
            _ = AudioUnitSetProperty(outIO, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Input, 0,
                                     &outMap, UInt32(outMap.count * MemoryLayout<Int32>.size))
        }

        let channelMixer = AVAudioMixerNode()
        engine.attach(channelMixer)
        engine.attach(au)
        engine.connect(engine.inputNode, to: channelMixer, format: stereo)
        engine.connect(channelMixer, to: au, format: stereo)
        engine.connect(au, to: engine.mainMixerNode, format: stereo)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: stereo)
        engine.mainMixerNode.outputVolume = 1

        channelMixer.installTap(onBus: 0, bufferSize: 1024, format: stereo) { [weak self] buf, _ in
            guard let ch = buf.floatChannelData?[0] else { return }
            var peak: Float = 0
            for i in 0..<Int(buf.frameLength) { peak = max(peak, abs(ch[i])) }
            let db = 20 * log10(Double(max(peak, 1e-6)))
            DispatchQueue.main.async { self?.inputLevelDB = db }
        }

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, self.isMonitoring else { return }
            self.stopMonitoring()
            self.onMonitoringInterrupted?("The audio device changed, so monitoring stopped.")
        }

        liveEngine = engine
        do {
            try engine.start()
        } catch {
            stopMonitoring()
            throw PluginHostError.audioDevice("Couldn't start audio with \(input.name) → \(output.name). Check that both devices run at the same sample rate, or pick other devices.")
        }
        isMonitoring = true
    }

    func stopMonitoring() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if let engine = liveEngine {
            engine.stop()
            if let au = audioUnit, engine.attachedNodes.contains(au) { engine.detach(au) }
        }
        liveEngine = nil
        aggregate = nil
        isMonitoring = false
        inputLevelDB = -120
    }

    // MARK: Offline render

    /// Renders `input` (mono) through the loaded plugin and returns a mono output aligned to
    /// the input: `preRoll` frames of silence warm the plugin up first, and the plugin's
    /// reported latency is removed. NAM's blip calibration handles any residual delay.
    func renderOffline(input: [Float], sampleRate: Double, preRoll: Int,
                       progress: @escaping (Double) -> Void, isCancelled: () -> Bool = { false }) throws -> [Float] {
        renderLock.lock(); defer { renderLock.unlock() }
        guard let au = audioUnit else { throw PluginHostError.noPlugin }
        let engine = AVAudioEngine()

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
            engine.detach(au)
            engine.disableManualRenderingMode()
        }
        engine.attach(au)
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
            if isCancelled() { throw PluginHostError.cancelled }
            let n = AVAudioFrameCount(min(Int(maxFrames), total - rendered.count))
            let status = try engine.renderOffline(n, to: out)
            switch status {
            case .success:
                let frames = Int(out.frameLength)
                let channels = Int(out.format.channelCount)
                let l = out.floatChannelData![0]
                let r = out.floatChannelData![channels > 1 ? 1 : 0]
                for i in 0..<frames { rendered.append(0.5 * (l[i] + r[i])) }  // mono sum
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
