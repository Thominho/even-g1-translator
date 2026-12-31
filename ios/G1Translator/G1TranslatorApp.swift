import SwiftUI
import UIKit

@main
struct G1TranslatorApp: App {
    @StateObject private var settings: Settings
    @StateObject private var glasses: G1Glasses
    @StateObject private var engine: TranslatorEngine

    init() {
        let s = Settings()
        let g = G1Glasses()
        _settings = StateObject(wrappedValue: s)
        _glasses = StateObject(wrappedValue: g)
        let e = TranslatorEngine(settings: s, glasses: g)
        _engine = StateObject(wrappedValue: e)
        #if DEBUG
        Demo.startIfAsked(settings: s, engine: e)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
                .environmentObject(glasses)
                .environmentObject(engine)
                .environmentObject(engine.listener)
                .preferredColorScheme(.dark)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var settings: Settings
    @EnvironmentObject var glasses: G1Glasses
    @EnvironmentObject var engine: TranslatorEngine
    @EnvironmentObject var listener: SpeechListener
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @State private var showSettings = false
    @FocusState private var editingGoal: Bool

    static let green = Color(red: 0.24, green: 1.0, blue: 0.56)
    private var green: Color { Self.green }

    /// Side by side – or below each other when the text is very large.
    private var row: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    glassesStatus
                    display
                    messages
                    if engine.running, !engine.replies.isEmpty { suggestions }
                    goalField
                    if engine.running { conversationTools }
                    if !engine.transcript.isEmpty { transcript }
                    Text("\(settings.localeName(settings.speechLocale)) → \(settings.languageName(settings.nativeLanguage))")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    LogSection()
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) { if !editingGoal { controls } }
            .navigationTitle("G1 Translator")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel(settings.t("Settings"))
            }
            .sheet(isPresented: $showSettings, onDismiss: { engine.settingsChanged() }) {
                SettingsView().environmentObject(settings).environmentObject(engine).environmentObject(glasses)
            }
            .onAppear {
                if !settings.isConfigured { showSettings = true }
            }
        }
    }

    // MARK: - Glasses

    @ViewBuilder private var glassesStatus: some View {
        row {
            HStack {
                Image(systemName: "eyeglasses").accessibilityHidden(true)
                switch glasses.state {
                case .idle: Text(settings.t("Glasses not connected"))
                case .scanning: Text(settings.t("Searching for G1…"))
                case .connecting: Text(settings.t("Connecting…"))
                case .connected: Text(settings.t("G1 connected")).foregroundStyle(green)
                case .failed(let msg): Text(settings.t(msg)).foregroundStyle(.orange)
                }
                if let level = glasses.battery { BatteryLabel(level: level) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            GlassesButton(disconnects: !engine.running)
        }
        .font(.subheadline)
        if showNearby {
            VStack(alignment: .leading, spacing: 2) {
                Text(settings.t("Nearby Bluetooth devices")).font(.caption.bold())
                ForEach(glasses.nearby, id: \.self) { Text($0).font(.caption.monospaced()) }
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var showNearby: Bool {
        guard !glasses.nearby.isEmpty else { return false }
        switch glasses.state {
        case .scanning, .failed: return true
        default: return false
        }
    }

    /// Mirror of the glasses display
    private var display: some View {
        Group {
            if let image = engine.screenImage {
                DisplayImage(image: image)
            } else {
                Text(engine.screen.isEmpty ? " " : engine.screen)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(green)
                    .frame(maxWidth: .infinity, minHeight: engine.running ? 100 : 60, alignment: .topLeading)
                    .padding()
                    .background(Color.black, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(green.opacity(0.5)))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(settings.t("Glasses display"))
        .accessibilityValue(engine.screen)
    }

    // MARK: - Messages

    @ViewBuilder private var messages: some View {
        if engine.running {
            Label(settings.t(listener.activeSource == .glasses ? "G1 glasses" : "iPhone / AirPods"),
                  systemImage: listener.interrupted || engine.paused ? "mic.slash.fill" : "mic.fill")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if listener.interrupted {
            Text(settings.t("The microphone is used by a call or another app – listening goes on afterwards."))
                .font(.footnote).foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if !engine.status.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(settings.t(engine.status)).font(.footnote).foregroundStyle(.orange)
                if engine.status == TranslatorEngine.permissionMessage, let url = URL(string: UIApplication.openSettingsURLString) {
                    Button(settings.t("Open iOS Settings")) { openURL(url) }.font(.footnote.bold())
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Suggestions and what was said

    /// The suggestions on the glasses, readable on the phone too. A tap shows one big, ready to be read out.
    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(settings.t(engine.mode == "ask" ? "You can ask" : "You can say")).font(.headline)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(engine.replies.enumerated()), id: \.offset) { _, r in
                Button { engine.pick(r) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.meaning.isEmpty ? r.text : r.meaning).font(.subheadline).foregroundStyle(.secondary)
                        Text(r.pron.isEmpty ? r.text : r.pron).font(.title3.bold()).foregroundStyle(green)
                        if !r.pron.isEmpty { Text(r.text).font(.footnote).foregroundStyle(.secondary) }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .accessibilityHint(settings.t("Shows the sentence big on the glasses."))
            }
        }
    }

    private var transcript: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(settings.t("Conversation")).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(engine.transcript.reversed()) { line in               // the newest on top
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.translation.isEmpty ? settings.t("Not translated") : line.translation)
                        .foregroundStyle(line.translation.isEmpty ? Color.orange : line.mine ? green : .primary)
                    Text(line.text).font(.footnote).foregroundStyle(.secondary)
                }
                .padding(.leading, line.mine ? 24 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .accessibilityElement(children: .combine)
            }
        }
    }

    // what the user wants from the conversation – suggestions steer towards it
    private var goalField: some View {
        HStack {
            Image(systemName: "target").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(settings.t("Goal (optional) – e.g. a room for 2 nights, pay by card"), text: $settings.goal,
                      axis: typeSize.isAccessibilitySize ? .vertical : .horizontal)
                .focused($editingGoal)
                .submitLabel(.done)
                .onSubmit { engine.goalChanged() }
                .onChange(of: settings.goal) { _, new in
                    // the vertical field adds a line break instead of submitting
                    if new.contains("\n") {
                        settings.goal = new.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
                        editingGoal = false
                        engine.goalChanged()
                    }
                }
            if !settings.goal.isEmpty {
                Button {
                    settings.goal = ""
                    engine.goalChanged()
                } label: { Image(systemName: "xmark.circle.fill").frame(minWidth: 32, minHeight: 32) }
                .foregroundStyle(.secondary)
                .accessibilityLabel(settings.t("Clear the goal"))
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(minHeight: 44)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Buttons

    private var conversationTools: some View {
        row {
            Button { engine.restartConversation() } label: {
                Label(settings.t("New conversation"), systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity, minHeight: 32)
            }
            .disabled(engine.paused)
            Button { Task { await engine.learnMyVoice() } } label: {
                Label(settings.t("Learn my voice"), systemImage: settings.ownVoiceLevel > 0 ? "checkmark.circle" : "person.wave.2")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .disabled(engine.learningVoice || engine.paused)
        }
        .font(.footnote)
        .buttonStyle(.bordered)
        .tint(green)
    }

    /// Always within reach at the bottom, whatever the size of the display or of the text.
    private var controls: some View {
        VStack(spacing: 8) {
            if engine.running {
                Button {
                    if engine.dictating { engine.stopSay() } else { engine.startSay() }
                } label: {
                    Label(settings.t(engine.dictating ? "Stop and translate" : "Say it in my language"),
                          systemImage: engine.dictating ? "checkmark.circle.fill" : "mic.badge.plus")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(engine.dictating ? .orange : green.opacity(0.8))
                .foregroundStyle(.black)
                .disabled(engine.paused || engine.learningVoice)

                Button { Task { await engine.askToRepeat() } } label: {
                    Label(settings.t("Ask to repeat slowly"), systemImage: "tortoise").frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .tint(green)
                .disabled(engine.paused || engine.dictating)

                HStack(spacing: 8) {
                    Button { engine.togglePause() } label: {
                        Label(settings.t(engine.paused ? "Resume" : "Pause"), systemImage: engine.paused ? "play.fill" : "pause.fill")
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.bordered)
                    Button { engine.stop() } label: {
                        Label(settings.t("Stop"), systemImage: "stop.fill").frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            } else {
                Button { Task { await engine.start() } } label: {
                    Label(settings.t("Start"), systemImage: "play.fill")
                        .font(.title3.bold())
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)
                .tint(green.opacity(0.8))
                .foregroundStyle(.black)
                .disabled(engine.starting)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)        // the buttons must leave room for the conversation
        .padding(.horizontal).padding(.vertical, 10)
        .background(.bar)
    }
}

/// The picture on the glasses, in their green.
struct DisplayImage: View {
    let image: UIImage
    var body: some View {
        Image(uiImage: image)
            .interpolation(.none)
            .resizable()
            .aspectRatio(CGFloat(G1Image.width) / CGFloat(G1Image.height), contentMode: .fit)
            .colorMultiply(ContentView.green)
            .padding(8)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(ContentView.green.opacity(0.5)))
    }
}

struct BatteryLabel: View {
    @EnvironmentObject var settings: Settings
    let level: Int
    var body: some View {
        Label("\(level) %", systemImage: level > 60 ? "battery.100percent" : level > 15 ? "battery.50percent" : "battery.0percent")
            .labelStyle(.titleAndIcon)
            .font(.footnote)
            .foregroundStyle(level > 15 ? Color.secondary : .orange)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(settings.t("Glasses battery")): \(level) %")
    }
}

/// Connect / cancel / disconnect, and a way to other glasses when the remembered ones aren't around.
struct GlassesButton: View {
    @EnvironmentObject var settings: Settings
    @EnvironmentObject var glasses: G1Glasses
    var disconnects = true

    var body: some View {
        // borderless: in a list a tap on the row would press all its buttons at once
        buttons.buttonStyle(.borderless)
    }

    @ViewBuilder private var buttons: some View {
        switch glasses.state {
        case .idle:
            Button(settings.t("Connect")) { glasses.connect() }
        case .failed:
            VStack(alignment: .trailing, spacing: 8) {
                Button(settings.t("Connect")) { glasses.connect() }
                if glasses.hasKnownPair {
                    Button(settings.t("Use other glasses")) { glasses.forgetPair(); glasses.connect() }.font(.footnote)
                }
            }
        case .scanning, .connecting:
            Button(settings.t("Cancel")) { glasses.disconnect() }
        case .connected:
            if disconnects { Button(settings.t("Disconnect")) { glasses.disconnect() } }
        }
    }
}

/// Its own view, so that a new line in the log doesn't redraw the whole screen.
struct LogSection: View {
    @EnvironmentObject var settings: Settings
    @EnvironmentObject var engine: TranslatorEngine
    @ObservedObject private var log = DebugLog.shared
    @State private var open = false

    var body: some View {
        DisclosureGroup(settings.t("Log"), isExpanded: $open) {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    // conversations shouldn't stay on the clipboard
                    UIPasteboard.general.setItems([["public.utf8-plain-text": log.recentText()]],
                                                  options: [.expirationDate: Date().addingTimeInterval(600)])
                } label: { Label(settings.t("Copy log"), systemImage: "doc.on.doc") }
                Button {
                    Task { await engine.runTestConversation() }
                } label: { Label(settings.t("Test conversation"), systemImage: "play.circle") }
                .disabled(engine.testing || engine.starting)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(log.lines.enumerated()), id: \.offset) { i, line in
                                Text(line).font(.system(size: 10, design: .monospaced)).id(i)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 180)
                    .onChange(of: log.lines.count) { proxy.scrollTo(log.lines.count - 1, anchor: .bottom) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
        .font(.footnote)
    }
}
