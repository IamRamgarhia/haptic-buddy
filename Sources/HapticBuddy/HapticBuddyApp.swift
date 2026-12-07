import SwiftUI
import GameController

@main
struct HapticBuddyApp: App {
    @StateObject private var state = AppState()

    init() {
        // Docs helper: HB_SNAPSHOT=<dir> renders each tab to PNG and quits.
        if let dir = ProcessInfo.processInfo.environment["HB_SNAPSHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Snapshot.run(to: dir) }
        }
    }

    var body: some Scene {
        MenuBarExtra("Haptic Buddy", systemImage: "gamecontroller.fill") {
            ContentView().environmentObject(state)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Three short pages, no ScrollView: inside a MenuBarExtra window a ScrollView collapses to a strip.
struct ContentView: View {
    @EnvironmentObject var state: AppState
    // Fallback values only matter if registration failed; real defaults are in Pref.defaults.
    @AppStorage(Pref.master) private var strength = 0.8
    @AppStorage(Pref.detection) private var detection = 0.5
    @AppStorage(Pref.eventsOnly) private var eventsOnly = true
    @AppStorage(Pref.events) private var soundHits = true
    @AppStorage(Pref.screenFX) private var screenFX = true
    @AppStorage(Pref.frontOnly) private var frontOnly = true
    @AppStorage(Pref.playGate) private var playGate = true
    @AppStorage(Pref.duckVoice) private var duckVoice = true
    @AppStorage(Pref.useTriggers) private var useTriggers = true
    @AppStorage(Pref.heartbeat) private var heartbeat = true
    @AppStorage(Pref.lightFX) private var lightFX = true
    @AppStorage(Pref.triggerFX) private var triggerFX = true
    @AppStorage(Pref.stereo) private var stereo = true
    @AppStorage(Pref.inputLayout) private var inputLayout = "Off"
    @AppStorage(Pref.engineLevel) private var engineLevel = 0.35
    @AppStorage(Pref.engineHold) private var engineHold = true
    @AppStorage(Pref.buttonStrength) private var buttonStrength = 1.0
    @AppStorage(Pref.autoStart) private var autoStart = true
    @AppStorage(Pref.eventAPI) private var eventAPI = false

    enum Tab: String, CaseIterable { case play = "Play", buttons = "Buttons", settings = "Settings" }
    @State private var tab: Tab
    init(tab: Tab = .play) { _tab = State(initialValue: tab) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch tab {
            case .play: playPage
            case .buttons: buttonsPage
            case .settings: settingsPage
            }

            Divider()
            HStack {
                Text("L3 + R3 pauses").font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { state.refreshApps() }
    }

    // MARK: header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(isOn: Binding(get: { state.reactiveOn }, set: { state.setReactive($0) })) {
                    Text("Haptic Buddy").font(.headline)
                }
                .toggleStyle(.switch)
                Spacer()
                if let b = state.battery {
                    Label(b.text, systemImage: b.icon).font(.caption).foregroundStyle(.secondary)
                        .help("Controller battery")
                }
            }
            HStack(spacing: 6) {
                Circle().fill(state.status.color).frame(width: 7, height: 7)
                Text(state.status.text).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if state.reactiveOn {
                    // Tiny live meters: what the game sounds like vs. what you feel.
                    meter(value: max(0, min(1, (state.inputDb + 70) / 60)), color: .blue).help("Game sound")
                    meter(value: state.meter, color: .orange).help("Vibration")
                }
            }
        }
    }

    private func meter(value: Double, color: Color) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.secondary.opacity(0.2))
            Capsule().fill(color).frame(width: 40 * max(0, min(1, value)))
        }
        .frame(width: 40, height: 5)
    }

    // MARK: Play

    @ViewBuilder private var playPage: some View {
        HStack {
            Picker("Game", selection: $state.targetApp) {
                Text("All apps").tag("")
                if !state.targetApp.isEmpty && !state.apps.contains(where: { $0.id == state.targetApp }) {
                    Text(state.targetApp + " (not running)").tag(state.targetApp)
                }
                ForEach(state.apps) { Text($0.name).tag($0.id) }
            }
            Button { state.refreshApps() } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh the list of running apps")
        }
        if !state.capturePermitted {
            HStack(alignment: .top) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Can't hear the game yet. Button effects still work.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    Button("Allow sound access…") { state.openPrivacySettings() }.controlSize(.small)
                }
            }
        }
        Menu("Preset: \(state.presetName)") {
            ForEach(Preset.allCases) { p in
                Button { state.apply(p) } label: {
                    if p.rawValue == state.presetName { Label(p.rawValue, systemImage: "checkmark") } else { Text(p.rawValue) }
                }
            }
        }

        Picker("", selection: $eventsOnly) {
            Text("Hits & actions").tag(true)
            Text("Constant + hits").tag(false)
        }
        .pickerStyle(.segmented)
        .labelsHidden()

        labeledSlider("Strength", $strength, 0...1, left: "Soft", right: "Strong")
        labeledSlider("Sensitivity", $detection, 0...1, left: "Big hits only", right: "Small hits too")

        HStack {
            Toggle("Sound", isOn: $soundHits).help("Crashes, shots, explosions heard in the game")
            Toggle("Screen", isOn: $screenFX).help("Flashes, red damage edges, camera shake")
            Toggle("Light bar", isOn: $lightFX)
        }
        .toggleStyle(.checkbox)

        if !state.events.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(state.events.prefix(3)) { e in
                    HStack {
                        Text(e.name).font(.caption)
                        Spacer()
                        meter(value: min(1, e.strength), color: .orange)
                    }
                }
            }
        }

        HStack {
            Button("Test") { state.testPulse() }
            Menu("Try…") {
                ForEach([GameEvent.crash, .impact, .gunshot, .explosion, .damage, .glass, .lowHealth], id: \.self) { e in
                    Button(e.rawValue) { state.preview(e) }
                }
            }
            .fixedSize()
            Spacer()
            Toggle("Pause", isOn: $state.paused).toggleStyle(.button)
        }
        if let m = state.message, !m.hasPrefix("Ready") && !m.contains("Rumble active") {
            Text(m).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Buttons

    @ViewBuilder private var buttonsPage: some View {
        Text("Make any button vibrate when you press it. Works even with no game sound.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
            ForEach(Array(stride(from: 0, to: InputHaptics.Button.allCases.count, by: 2)), id: \.self) { i in
                GridRow {
                    buttonCell(InputHaptics.Button.allCases[i])
                    if i + 1 < InputHaptics.Button.allCases.count {
                        buttonCell(InputHaptics.Button.allCases[i + 1])
                    }
                }
            }
        }
        labeledSlider("Button strength", $buttonStrength, 0...1.5, left: "Soft", right: "Strong")
        HStack {
            Text("Recoil = gun · Surge = nitro").font(.caption2).foregroundStyle(.tertiary)
            Spacer()
            Button("Clear all") { state.clearButtonEffects() }.controlSize(.small)
        }
    }

    private func buttonCell(_ b: InputHaptics.Button) -> some View {
        Picker(selection: Binding(get: { state.effect(for: b) }, set: { state.setEffect($0, for: b) })) {
            ForEach(InputHaptics.Effect.allCases) { Text($0.rawValue).tag($0) }
        } label: {
            Text(b.rawValue.replacingOccurrences(of: "D-pad ", with: "D-"))
                .font(.caption).frame(width: 46, alignment: .leading)
        }
        .controlSize(.small)
        .frame(width: 160)
    }

    // MARK: Settings

    @ViewBuilder private var settingsPage: some View {
        if state.controllers.count > 1 {
            Picker("Controller", selection: $state.selectedIndex) {
                ForEach(Array(state.controllers.enumerated()), id: \.offset) { i, c in
                    Text(c.vendorName ?? "Controller \(i + 1)").tag(i)
                }
            }
        }
        Group {
            Toggle("Only while the game is in front", isOn: $frontOnly)
            Toggle("Ignore sound in menus and cutscenes", isOn: $playGate)
                .help("Sound only vibrates within a few seconds of you using the controller")
            Toggle("Ignore dialogue and soundtrack", isOn: $duckVoice)
            Toggle("Trigger presses confirm gunshots", isOn: $useTriggers)
            Toggle("Heartbeat when health is low", isOn: $heartbeat).disabled(!screenFX)
            Toggle("Trigger motors / adaptive triggers", isOn: $triggerFX)
            Toggle("Left / right from stereo", isOn: $stereo)
        }

        if !eventsOnly {
            Divider()
            Text("Constant rumble").font(.caption).foregroundStyle(.secondary)
            Toggle("Racing engine from throttle (R2), brake (L2), steering", isOn: Binding(
                get: { inputLayout == InputHaptics.Layout.racing.rawValue },
                set: { inputLayout = $0 ? InputHaptics.Layout.racing.rawValue : InputHaptics.Layout.off.rawValue }))
            if inputLayout == InputHaptics.Layout.racing.rawValue {
                labeledSlider("Engine", $engineLevel, 0...1, left: "Subtle", right: "Strong")
                Toggle("Keep engine on until I pause (Menu button)", isOn: $engineHold)
            }
        }

        Divider()
        Toggle("Start when the game opens", isOn: $autoStart)
        Toggle("Open at login", isOn: Binding(get: { state.launchAtLogin }, set: { state.setLaunchAtLogin($0) }))
        Toggle("Accept events from game mods (UDP \(String(EventServer.port)))", isOn: $eventAPI)
        if eventAPI, let s = state.apiStatus { Text(s).font(.caption).foregroundStyle(.secondary) }
    }

    // MARK: helpers

    private func labeledSlider(_ title: String, _ v: Binding<Double>, _ r: ClosedRange<Double>,
                               left: String, right: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text("\(Int(((v.wrappedValue - r.lowerBound) / (r.upperBound - r.lowerBound) * 100).rounded()))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: v, in: r)
            HStack { Text(left); Spacer(); Text(right) }
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }
}

/// Renders the panel's tabs to PNG files for the README (no screen-recording permission needed).
@MainActor enum Snapshot {
    static func run(to dir: String) {
        let state = AppState()
        state.apply(.racing)
        var windows: [NSWindow] = []
        for (i, tab) in ContentView.Tab.allCases.enumerated() {
            let host = NSHostingView(rootView: ContentView(tab: tab).environmentObject(state)
                .background(Color(nsColor: .windowBackgroundColor)))
            let size = host.fittingSize
            let w = NSWindow(contentRect: NSRect(x: CGFloat(40 + i * 380), y: 100, width: size.width, height: size.height),
                             styleMask: [.borderless], backing: .buffered, defer: false)
            w.contentView = host
            w.orderFrontRegardless()
            windows.append(w)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            for (w, tab) in zip(windows, ContentView.Tab.allCases) {
                guard let v = w.contentView,
                      let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width * 2),
                                                 pixelsHigh: Int(v.bounds.height * 2), bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
                else { continue }
                rep.size = v.bounds.size   // 2x pixels for Retina-sharp screenshots
                v.cacheDisplay(in: v.bounds, to: rep)
                let url = URL(fileURLWithPath: dir).appendingPathComponent("\(tab.rawValue.lowercased()).png")
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
            }
            exit(0)
        }
    }
}
