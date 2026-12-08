import AVFoundation
import AppKit
import NAMKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct NAMCaptureApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("NAM Capture") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.host)
                .frame(minWidth: 980, minHeight: 680)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (swift run / xcodebuild products).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var host: PluginHost
    @State private var search = ""
    @State private var selection: AVAudioUnitComponent?

    var filtered: [AVAudioUnitComponent] {
        guard !search.isEmpty else { return host.components }
        return host.components.filter {
            $0.name.localizedCaseInsensitiveContains(search) || $0.manufacturerName.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        NavigationSplitView {
            List(filtered, id: \.self, selection: $selection) { c in
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.name)
                    Text(c.manufacturerName).font(.caption).foregroundStyle(.secondary)
                }
                .tag(c)
            }
            .searchable(text: $search, placement: .sidebar, prompt: "Search Audio Units")
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
            .onChange(of: selection) { _, new in if let new { model.load(new) } }
            .toolbar {
                Button { host.refreshComponents() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Rescan Audio Units")
            }
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    PluginSection()
                    CaptureSection()
                    TrainSection()
                    LogSection()
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear { host.refreshComponents() }
        .alert("NAM Capture", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

struct SectionBox<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var content: Content
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
        } label: {
            Label(title, systemImage: systemImage).font(.headline)
        }
    }
}

func pickFile(types: [UTType], directory: Bool = false) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = !directory
    panel.canChooseDirectories = directory
    panel.canCreateDirectories = directory
    panel.allowedContentTypes = types
    return panel.runModal() == .OK ? panel.url : nil
}

struct PluginSection: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var host: PluginHost
    var body: some View {
        SectionBox(title: "1. Plugin", systemImage: "slider.horizontal.3") {
            if let c = host.loadedComponent {
                HStack {
                    Text("\(c.manufacturerName) \(c.name)").font(.title3)
                    Text("v\(c.versionString)").foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Plugin Window") { Task { await host.openPluginWindow() } }
                }
                Text("Reported latency: \(host.latencySamples48k) samples at 48 kHz. Turn off time-based effects (delay, reverb, chorus) and noise gates before capturing.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Picker("Audition", selection: $model.auditionSource) {
                        ForEach(AuditionSource.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .frame(maxWidth: 320)
                    if model.auditionSource == .file {
                        Button(model.diFile?.lastPathComponent ?? "Choose DI file…") {
                            if let u = pickFile(types: [.audio]) {
                                model.diFile = u
                                UserDefaults.standard.set(u, forKey: "diFile")
                            }
                        }
                    }
                    Button(host.isAuditioning ? "Stop" : "Play") { model.toggleAudition() }
                        .keyboardShortcut(.space, modifiers: [])
                }
            } else {
                Text("Pick an Audio Unit effect from the list. Its window opens so you can dial in the sound you want to capture.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct CaptureSection: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        SectionBox(title: "2. Render the capture signal", systemImage: "waveform") {
            HStack {
                Text("Input:")
                Button(model.inputURL?.lastPathComponent ?? "Choose NAM input.wav…") {
                    if let u = pickFile(types: [.wav]) { model.inputURL = u }
                }
                Text("Save to:")
                Button(model.outputFolder.lastPathComponent) {
                    if let u = pickFile(types: [.folder], directory: true) { model.outputFolder = u }
                }
            }
            HStack {
                Picker("Plugin output", selection: $model.channelMode) {
                    ForEach(OutputChannelMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .frame(maxWidth: 300)
                Stepper(String(format: "Warm-up %.1f s", model.preRollSeconds), value: $model.preRollSeconds, in: 0...5, step: 0.5)
            }
            HStack {
                Button("Render output.wav") { Task { await model.render() } }
                    .disabled(model.renderProgress != nil || model.isTraining)
                Button("Use an existing output.wav…") {
                    if let u = pickFile(types: [.wav]) { model.chooseExistingOutput(u) }
                }
                .disabled(model.renderProgress != nil || model.isTraining)
                if let p = model.renderProgress { ProgressView(value: p).frame(width: 200) }
            }
            if let url = model.capturedOutputURL {
                HStack {
                    Text("Output: \(url.lastPathComponent)")
                    if let db = model.outputPeakDB { Text(String(format: "peak %.2f dBFS", db)).foregroundStyle(db >= 0 ? .red : .secondary) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                .font(.callout)
            }
        }
    }
}

struct TrainSection: View {
    @EnvironmentObject var model: AppModel

    func binding(_ kp: WritableKeyPath<NamUserMetadata, String?>) -> Binding<String> {
        Binding(get: { model.metadata[keyPath: kp] ?? "" }, set: { model.metadata[keyPath: kp] = $0.isEmpty ? nil : $0 })
    }

    var body: some View {
        SectionBox(title: "3. Train A2 model", systemImage: "cpu") {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    TextField("Name", text: binding(\.name))
                    TextField("Modeled by", text: binding(\.modeledBy))
                }
                GridRow {
                    TextField("Gear make", text: binding(\.gearMake))
                    TextField("Gear model", text: binding(\.gearModel))
                }
                GridRow {
                    Picker("Gear type", selection: binding(\.gearType)) {
                        Text("—").tag("")
                        ForEach(NamUserMetadata.gearTypes, id: \.self) { Text($0).tag($0) }
                    }
                    Picker("Tone type", selection: binding(\.toneType)) {
                        Text("—").tag("")
                        ForEach(NamUserMetadata.toneTypes, id: \.self) { Text($0).tag($0) }
                    }
                }
            }
            .frame(maxWidth: 640)
            HStack(spacing: 16) {
                Stepper("Epochs: \(model.epochs)", value: $model.epochs, in: 1...1000, step: 10)
                Toggle("Manual latency", isOn: $model.useManualLatency)
                if model.useManualLatency {
                    TextField("samples", value: $model.manualLatency, format: .number).frame(width: 70)
                }
                Toggle("Ignore data checks", isOn: $model.ignoreChecks)
            }
            HStack {
                Button("Render + Train") { model.runCaptureAndTrain() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.isTraining || model.renderProgress != nil)
                Button("Train") { model.train() }
                    .disabled(model.isTraining || model.capturedOutputURL == nil)
                if model.isTraining { Button("Stop and export best") { model.stopTraining() } }
            }
            if let last = model.epochReports.last {
                ProgressView(value: Double(last.epoch), total: Double(last.totalEpochs)) {
                    Text("Epoch \(last.epoch) of \(last.totalEpochs)")
                } currentValueLabel: {
                    let remaining = Double(last.totalEpochs - last.epoch) * last.epochSeconds
                    Text(String(format: "loss %.5f · ESR 3ch %.4f · 8ch %.4f · best 8ch %.4f · ~%.0f min left",
                                last.trainLoss, last.validationESR.first ?? .nan, last.validationESR.last ?? .nan,
                                last.bestValidationESR.last ?? .nan, remaining / 60))
                }
            } else if model.isTraining {
                ProgressView("Preparing data and compiling…")
            }
            Text(model.status).font(.callout)
            if let url = model.resultURL {
                HStack {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    Text(url.lastPathComponent)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
        }
    }
}

struct LogSection: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        DisclosureGroup("Log") {
            ScrollView {
                Text(model.log.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 180)
        }
    }
}
