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
        WindowGroup("AU NAM Capture") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.host)
                .frame(minWidth: 680, idealWidth: 720, minHeight: 600, idealHeight: 640)
                .tint(.accent)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 720, height: 640)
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

extension Color {
    static let accent = Color(red: 1.0, green: 0.48, blue: 0.18)
}

// MARK: - Layout

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var host: PluginHost

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                PluginStep()
                PlayStep()
                CaptureStep()
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { host.refreshComponents() }
        .alert("AU NAM Capture", isPresented: Binding(get: { model.pluginError != nil }, set: { if !$0 { model.pluginError = nil } })) {
            Button("OK") { model.pluginError = nil }
        } message: {
            Text(model.pluginError ?? "")
        }
    }
}

/// A rounded card with a numbered step header. Disabled steps are dimmed.
struct StepCard<Content: View, Accessory: View>: View {
    let number: Int
    let title: String
    let subtitle: String
    var done = false
    var enabled = true
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(done ? Color.accent : Color.primary.opacity(0.08))
                    if done {
                        Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                    } else {
                        Text("\(number)").font(.system(size: 14, weight: .semibold, design: .rounded))
                    }
                }
                .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 17, weight: .semibold))
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                accessory
            }
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
        .opacity(enabled ? 1 : 0.45)
        .disabled(!enabled)
    }
}

extension StepCard where Accessory == EmptyView {
    init(number: Int, title: String, subtitle: String, done: Bool = false, enabled: Bool = true,
         @ViewBuilder content: () -> Content) {
        self.init(number: number, title: title, subtitle: subtitle, done: done, enabled: enabled,
                  accessory: { EmptyView() }, content: content)
    }
}

struct InlineMessage: View {
    let text: String
    var symbol = "exclamationmark.triangle.fill"
    var color: Color = .orange
    var body: some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .font(.callout)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(color.opacity(0.12)))
    }
}

// MARK: - 1. Plugin

struct PluginStep: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var host: PluginHost
    @State private var search = ""
    @State private var showList = true

    var filtered: [AVAudioUnitComponent] {
        guard !search.isEmpty else { return host.components }
        return host.components.filter {
            $0.name.localizedCaseInsensitiveContains(search) || $0.manufacturerName.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        StepCard(number: 1, title: "Plugin", subtitle: "Pick the Audio Unit to capture, then dial it in.",
                 done: host.loadedComponent != nil, enabled: !model.stage.isRunning) {
            if host.loadedComponent != nil, !showList {
                Button("Change…") { showList = true }
                    .buttonStyle(.borderless)
            }
        } content: {
            if let c = host.loadedComponent, !showList {
                HStack(spacing: 12) {
                    Image(systemName: "dial.medium.fill").font(.title2).foregroundStyle(Color.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.name).font(.title3.weight(.semibold))
                        Text(c.manufacturerName).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { Task { await host.openPluginWindow() } } label: {
                        Label("Open Plugin Window", systemImage: "macwindow")
                    }
                    .controlSize(.large)
                }
            } else {
                VStack(spacing: 8) {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search \(host.components.count) Audio Units", text: $search)
                            .textFieldStyle(.plain)
                        Button { host.refreshComponents() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).help("Rescan Audio Units")
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    List(filtered, id: \.self) { c in
                        Button {
                            model.load(c)
                            showList = false
                        } label: {
                            HStack {
                                Text(c.name)
                                Spacer()
                                Text(c.manufacturerName).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(host.loadedComponent == c ? Color.accent.opacity(0.18) : Color.clear)
                    }
                    .listStyle(.plain)
                    .frame(height: 170)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    if host.loadedComponent != nil {
                        HStack { Spacer(); Button("Done") { showList = false }.buttonStyle(.borderless) }
                    }
                }
            }
        }
    }
}

// MARK: - 2. Play

struct PlayStep: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var host: PluginHost
    @State private var showSettings = false

    var body: some View {
        StepCard(number: 2, title: "Play", subtitle: "Hear your guitar through the plugin while you dial it in.",
                 enabled: host.loadedComponent != nil && !model.stage.isRunning) {
            Button { showSettings.toggle() } label: { Image(systemName: "gearshape").font(.title3) }
                .buttonStyle(.borderless)
                .help("Audio devices")
                .popover(isPresented: $showSettings, arrowEdge: .bottom) { DeviceSettings().environmentObject(model) }
        } content: {
            HStack(spacing: 18) {
                Toggle(isOn: Binding(get: { host.isMonitoring }, set: { model.monitoring = $0 })) {
                    Label(host.isMonitoring ? "Monitoring" : "Monitor", systemImage: host.isMonitoring ? "speaker.wave.2.fill" : "speaker.slash")
                        .font(.headline)
                        .frame(width: 130)
                }
                .toggleStyle(.button)
                .controlSize(.extraLarge)
                .tint(host.isMonitoring ? .accent : .secondary)
                VStack(alignment: .leading, spacing: 6) {
                    LevelMeter(db: host.isMonitoring ? host.inputLevelDB : -120)
                        .frame(height: 10)
                    Text(deviceSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let msg = model.monitorMessage { InlineMessage(text: msg) }
        }
    }

    var deviceSummary: String {
        guard let i = model.selectedInput, let o = model.selectedOutput else { return "No audio devices" }
        let ch = min(model.inputChannel, max(0, i.inputChannels - 1)) + 1
        return "\(i.name) · input \(ch)  →  \(o.name)"
    }
}

struct LevelMeter: View {
    let db: Double
    var body: some View {
        GeometryReader { geo in
            let frac = max(0, min(1, (db + 60) / 60))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                    .mask(alignment: .leading) { Rectangle().frame(width: geo.size.width * frac) }
                    .animation(.linear(duration: 0.08), value: frac)
            }
        }
        .accessibilityLabel("Input level")
        .accessibilityValue(String(format: "%.0f dB", db))
    }
}

struct DeviceSettings: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Picker("Input", selection: Binding(get: { model.selectedInput?.uid ?? "" }, set: { model.inputUID = $0 })) {
                ForEach(model.inputDevices) { Text($0.name).tag($0.uid) }
            }
            Picker("Input channel", selection: $model.inputChannel) {
                ForEach(0..<max(1, model.selectedInput?.inputChannels ?? 1), id: \.self) { Text("Input \($0 + 1)").tag($0) }
            }
            Picker("Output", selection: Binding(get: { model.selectedOutput?.uid ?? "" }, set: { model.outputUID = $0 })) {
                ForEach(model.outputDevices) { Text($0.name).tag($0.uid) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 360)
        .padding(4)
    }
}

// MARK: - 3. Capture

struct CaptureStep: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var host: PluginHost
    @State private var showDetails = false

    var detailsCount: Int {
        let d = model.details
        return [d.name, d.modeledBy, d.gearMake, d.gearModel, d.gearType, d.toneType].compactMap { $0 }.count
            + [d.inputLevelDBu, d.outputLevelDBu].compactMap { $0 }.count
    }

    var isDone: Bool { if case .done = model.stage { return true } else { return false } }

    var body: some View {
        StepCard(number: 3, title: "Capture", subtitle: "Record the plugin with NAM's test signal and train an A2 model.",
                 done: isDone, enabled: host.loadedComponent != nil) {
            VStack(alignment: .leading, spacing: 14) {
                if !model.stage.isRunning && !isDone {
                    form
                }
                switch model.stage {
                case .idle:
                    EmptyView()
                case .failed(let msg):
                    InlineMessage(text: msg)
                default:
                    ProgressCard()
                }
            }
        }
    }

    var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Name").foregroundStyle(.secondary)
                    HStack {
                        TextField("Model name", text: $model.name).textFieldStyle(.roundedBorder)
                        Button { showDetails = true } label: {
                            Label(detailsCount == 0 ? "Edit Info…" : "Info added", systemImage: detailsCount == 0 ? "tag" : "checkmark.circle.fill")
                        }
                        .help("Optional info stored in the .nam file: name, modeled by, gear, tone, levels")
                        .sheet(isPresented: $showDetails) { DetailsSheet().environmentObject(model) }
                    }
                }
                GridRow {
                    Text("Save to").foregroundStyle(.secondary)
                    HStack {
                        Image(systemName: "folder.fill").foregroundStyle(Color.accent)
                        Text(model.saveFolder.path(percentEncoded: false).replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") { chooseFolder() }
                    }
                }
            }
            Button { model.capture() } label: {
                Label("Capture", systemImage: "record.circle").font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.extraLarge)
            .keyboardShortcut(.return, modifiers: .command)
            Text("Takes about an hour: rendering is quick, then 100 epochs of training on the GPU. Monitoring stops while it runs.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = model.saveFolder
        panel.prompt = "Save Here"
        if panel.runModal() == .OK, let url = panel.url { model.saveFolder = url }
    }
}

struct ProgressCard: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 18) {
                StageDot(label: "Rendering", state: state(0))
                StageDot(label: "Checking", state: state(1))
                StageDot(label: "Training", state: state(2))
                StageDot(label: "Done", state: state(3))
            }
            switch model.stage {
            case .rendering(let p):
                ProgressView(value: p) { Text("Playing the test signal through the plugin…") }
            case .checking:
                ProgressView { Text("Lining up and checking the recording…") }
            case .training(let epoch, let total, let left):
                ProgressView(value: Double(epoch), total: Double(total)) {
                    Text(epoch == 0 ? "Starting training…" : "Training: epoch \(epoch) of \(total)")
                } currentValueLabel: {
                    if let left { Text(Self.timeLeft(left)) }
                }
            case .finishing:
                ProgressView { Text("Saving the best model so far…") }
            case .done(let url, let esr, let cancelled):
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "checkmark.seal.fill").font(.largeTitle).foregroundStyle(Color.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(url.lastPathComponent).font(.headline)
                        Text(Self.quality(esr) + (cancelled ? " (stopped early)" : ""))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            default:
                EmptyView()
            }
            HStack {
                Spacer()
                if case .done(let url, _, _) = model.stage {
                    Button("New Capture") { model.dismissResult() }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(.borderedProminent)
                } else if model.stage == .finishing {
                    EmptyView()
                } else {
                    Button(role: .cancel) { model.cancel() } label: {
                        Text(isTraining ? "Stop and Save Best" : "Cancel")
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    var isTraining: Bool { if case .training = model.stage { return true } else { return false } }

    var index: Int {
        switch model.stage {
        case .rendering: return 0
        case .checking: return 1
        case .training, .finishing: return 2
        case .done: return 3
        default: return -1
        }
    }

    func state(_ i: Int) -> StageDot.State {
        if case .done = model.stage { return .done }
        return i < index ? .done : i == index ? .active : .pending
    }

    static func timeLeft(_ s: Double) -> String {
        let m = Int((s / 60).rounded(.up))
        if m <= 1 { return "about a minute left" }
        if m < 60 { return "about \(m) min left" }
        return String(format: "about %d h %02d min left", m / 60, m % 60)
    }

    static func quality(_ esr: Double) -> String {
        let s = String(format: "Accuracy (ESR) %.4f", esr)
        if esr < 0.01 { return s + " · great" }
        if esr < 0.035 { return s + " · good" }
        if esr < 0.1 { return s + " · might sound OK" }
        return s + " · probably not usable; check the plugin settings"
    }
}

struct StageDot: View {
    enum State { case pending, active, done }
    let label: String
    let state: State
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: state == .done ? "checkmark.circle.fill" : state == .active ? "circle.dotted.circle.fill" : "circle")
                .foregroundStyle(state == .pending ? Color.secondary : Color.accent)
                .symbolEffect(.pulse, isActive: state == .active)
            Text(label).font(.callout.weight(state == .active ? .semibold : .regular))
                .foregroundStyle(state == .pending ? .secondary : .primary)
        }
    }
}

/// Optional metadata written into the .nam file. Everything starts blank.
struct DetailsSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    static let gearTypeNames = ["amp": "Amp", "pedal": "Pedal", "pedal_amp": "Pedal + amp", "amp_cab": "Amp + cab",
                                "amp_pedal_cab": "Pedal + amp + cab", "preamp": "Preamp", "studio": "Studio"]
    static let toneTypeNames = ["clean": "Clean", "overdrive": "Overdrive", "crunch": "Crunch",
                                "hi_gain": "High gain", "fuzz": "Fuzz"]

    func text(_ kp: WritableKeyPath<NamUserMetadata, String?>) -> Binding<String> {
        Binding(get: { model.details[keyPath: kp] ?? "" },
                set: { let t = $0.trimmingCharacters(in: .whitespaces); model.details[keyPath: kp] = t.isEmpty ? nil : t })
    }

    func number(_ kp: WritableKeyPath<NamUserMetadata, Double?>) -> Binding<String> {
        Binding(get: { model.details[keyPath: kp].map { String(format: "%g", $0) } ?? "" },
                set: { model.details[keyPath: kp] = Double($0.replacingOccurrences(of: ",", with: ".")) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Model info").font(.title3.weight(.semibold))
                Text("Optional. Shown by NAM players and sites like ToneHunt. Leave anything blank.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Name", text: text(\.name), prompt: Text(model.name.isEmpty ? "Model name" : model.name))
                    TextField("Modeled by", text: text(\.modeledBy), prompt: Text("Your name"))
                }
                Section {
                    TextField("Gear make", text: text(\.gearMake), prompt: Text(model.host.loadedComponent?.manufacturerName ?? "e.g. Ibanez"))
                    TextField("Gear model", text: text(\.gearModel), prompt: Text(model.host.loadedComponent?.name ?? "e.g. TS9"))
                    Picker("Gear type", selection: text(\.gearType)) {
                        Text("—").tag("")
                        ForEach(NamUserMetadata.gearTypes, id: \.self) { Text(Self.gearTypeNames[$0] ?? $0).tag($0) }
                    }
                    Picker("Tone type", selection: text(\.toneType)) {
                        Text("—").tag("")
                        ForEach(NamUserMetadata.toneTypes, id: \.self) { Text(Self.toneTypeNames[$0] ?? $0).tag($0) }
                    }
                }
                Section {
                    TextField("Input level (dBu)", text: number(\.inputLevelDBu), prompt: Text("Hardware only"))
                    TextField("Output level (dBu)", text: number(\.outputLevelDBu), prompt: Text("Hardware only"))
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("Clear All") { model.details = NamUserMetadata() }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 440)
    }
}
