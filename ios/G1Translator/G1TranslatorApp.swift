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
        _engine = StateObject(wrappedValue: TranslatorEngine(settings: s, glasses: g))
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
    @State private var showSettings = false

    @ObservedObject private var log = DebugLog.shared
    private let green = Color(red: 0.24, green: 1.0, blue: 0.56)

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                glassesStatus

                // Mirror of the glasses display
                if let image = engine.screenImage {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .aspectRatio(CGFloat(G1Image.width) / CGFloat(G1Image.height), contentMode: .fit)
                        .colorMultiply(green)
                        .padding(8)
                        .background(Color.black, in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(green.opacity(0.5)))
                } else {
                Text(engine.screen.isEmpty ? " " : engine.screen)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(green)
                    .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
                    .padding()
                    .background(Color.black, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(green.opacity(0.5)))
                }

                // what the user wants from the conversation – suggestions steer towards it
                HStack {
                    Image(systemName: "target").foregroundStyle(.secondary)
                    TextField(settings.t("Goal (optional) – e.g. a room for 2 nights, pay by card"), text: $settings.goal)
                        .submitLabel(.done)
                        .onSubmit { engine.goalChanged() }
                    if !settings.goal.isEmpty {
                        Button {
                            settings.goal = ""
                            engine.goalChanged()
                        } label: { Image(systemName: "xmark.circle.fill") }
                        .foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)
                .padding(10)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))

                if engine.running {
                    Label(settings.t(listener.activeSource == .glasses ? "G1 glasses" : "iPhone / AirPods"),
                          systemImage: "mic.fill")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                if !engine.status.isEmpty {
                    Text(settings.t(engine.status)).font(.footnote).foregroundStyle(.orange)
                }

                DisclosureGroup("Log") {
                    HStack {
                        Button {
                            UIPasteboard.general.string = log.recentText()
                        } label: {
                            Label("Copy log", systemImage: "doc.on.doc")
                        }
                        Spacer()
                        Button {
                            Task { await engine.runTestConversation() }
                        } label: {
                            Label("Test conversation", systemImage: "play.circle")
                        }
                        .disabled(engine.testing)
                    }
                    .font(.footnote)
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 1) {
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
                .font(.footnote)

                Text("\(settings.localeName(settings.speechLocale)) → \(settings.languageName(settings.nativeLanguage))")
                    .font(.subheadline).foregroundStyle(.secondary)

                Spacer()

                Button {
                    if engine.running { engine.stop() } else { Task { await engine.start() } }
                } label: {
                    Label(settings.t(engine.running ? "Stop" : "Start"), systemImage: engine.running ? "stop.fill" : "play.fill")
                        .font(.title3.bold())
                        .frame(maxWidth: .infinity, minHeight: 54)
                }
                .buttonStyle(.borderedProminent)
                .tint(engine.running ? .red : green.opacity(0.8))

                if engine.running {
                    Button {
                        if engine.dictating { engine.stopSay() } else { engine.startSay() }
                    } label: {
                        Label(settings.t(engine.dictating ? "Stop and translate" : "Say it in my language"),
                              systemImage: engine.dictating ? "checkmark.circle.fill" : "mic.badge.plus")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(engine.dictating ? .orange : green)

                    Button {
                        Task { await engine.askToRepeat() }
                    } label: {
                        Label(settings.t("Ask to repeat slowly"), systemImage: "tortoise")
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.bordered)
                    .tint(green)

                    HStack {
                        Button(settings.t(engine.paused ? "Resume" : "Pause")) { engine.togglePause() }
                        Spacer()
                        Button {
                            Task { await engine.learnMyVoice() }
                        } label: {
                            Label(settings.t("Learn my voice"),
                                  systemImage: settings.ownVoiceLevel > 0 ? "checkmark.circle" : "person.wave.2")
                        }
                        .disabled(engine.learningVoice)
                        Spacer()
                        Button(settings.t("New conversation")) { engine.restartConversation() }
                    }
                    .font(.subheadline)
                }
            }
            .padding()
            .navigationTitle("G1 Translator")
            .toolbar {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
            .sheet(isPresented: $showSettings) { SettingsView().environmentObject(settings).environmentObject(engine) }
            .onAppear { if !settings.isConfigured { showSettings = true } }
        }
    }

    @ViewBuilder private var glassesStatus: some View {
        HStack {
            Image(systemName: "eyeglasses")
            switch glasses.state {
            case .idle: Text(settings.t("Glasses not connected"))
            case .scanning: Text(settings.t("Searching for G1…"))
            case .connecting: Text(settings.t("Connecting…"))
            case .connected: Text(settings.t("G1 connected")).foregroundStyle(green)
            case .failed(let msg): Text(settings.t(msg)).foregroundStyle(.orange)
            }
            Spacer()
            if glasses.state != .connected {
                Button(settings.t("Connect")) { glasses.connect() }.font(.subheadline)
            }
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
}
