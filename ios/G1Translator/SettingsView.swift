import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var settings: Settings
    @EnvironmentObject var engine: TranslatorEngine
    @EnvironmentObject var glasses: G1Glasses
    @Environment(\.dismiss) private var dismiss
    private let locales = Settings.speechLocales

    /// Typed key – saved and used only when the typing stops, so half a key is never sent anywhere.
    @State private var key = ""
    @State private var keyLoaded = false
    @State private var keyTask: Task<Void, Never>?
    @State private var models: [LLMClient.Model] = []
    @State private var loadingModels = false
    @State private var modelError: String?
    @State private var confirmDelete = false

    var body: some View {
        NavigationStack {
            Form {
                languages
                api
                audio
                glassesSection
                display
                conversation
                place
                aboutMe
                learned
                myVoice
                privacy
            }
            .navigationTitle(settings.t("Settings"))
            .toolbar { Button(settings.t("Done")) { dismiss() } }
            .onAppear {
                if !keyLoaded { key = settings.apiKey; keyLoaded = true }
            }
            .task { await loadModels() }
            .task(id: glasses.state) {
                if glasses.isConnected, glasses.device == nil { await glasses.readSettings() }
            }
            .onChange(of: key) {
                keyTask?.cancel()
                keyTask = Task {
                    try? await Task.sleep(for: .seconds(0.8))
                    if !Task.isCancelled { await useKey() }
                }
            }
            .onDisappear {
                keyTask?.cancel()
                storeKey()
                Task { await glasses.savePosition() }
            }
        }
    }

    // MARK: - Sections

    private var languages: some View {
        Section {
            Picker(settings.t("They speak"), selection: $settings.speechLocale) {
                ForEach(locales.sorted { settings.localeName($0) < settings.localeName($1) }, id: \.self) {
                    Text(settings.localeName($0)).tag($0)
                }
            }
            Picker(settings.t("Your language"), selection: $settings.nativeLanguage) {
                ForEach(Lang.supportedNative, id: \.self) { Text(settings.languageName($0)).tag($0) }
            }
            Picker(settings.t("App language"), selection: $settings.appLanguage) {
                ForEach(Lang.supportedNative, id: \.self) {
                    Text(Lang.displayName($0, in: $0)).tag($0)
                }
            }
        } header: {
            Text(settings.t("Languages"))
        } footer: {
            Text(settings.t("Translations, pronunciation and the glasses display use your language."))
        }
    }

    private var api: some View {
        Section {
            SecureField(settings.t("API key"), text: $key)
                .accessibilityLabel(settings.t("API key"))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit { keyTask?.cancel(); Task { await useKey() } }
            modelPicker
        } header: {
            Text("Anthropic API")
        } footer: {
            Text(settings.t("Create a key in the Anthropic Console. The fastest low-cost model is selected by default. The key is stored in the iOS Keychain."))
        }
    }

    private var audio: some View {
        Section {
            Picker(settings.t("Microphone"), selection: $settings.micMode) {
                Text(settings.t("Automatic (best)")).tag("auto")
                Text(settings.t("G1 glasses")).tag("glasses")
                Text(settings.t("iPhone / AirPods")).tag("phone")
            }
            Toggle(settings.t("New on-device recognition (iOS 26)"), isOn: $settings.newRecognizer)
            Toggle(settings.t("Better recognition (online)"), isOn: $settings.onlineRecognition)
        } header: {
            Text(settings.t("Audio"))
        } footer: {
            Text(settings.t("Automatic listens with both microphones and uses the one that hears the speaker better. Online recognition is more accurate in noise but needs internet.")
                 + " " + settings.t("The new recognition (iOS 26 and later) runs on the iPhone without restarts; if it isn't available, the classic one is used.")
                 + " " + settings.t("Online recognition sends the sound to Apple. It is also used at the start of a conversation and for “Say it in my language”."))
        }
    }

    private var glassesSection: some View {
        Section {
            HStack {
                switch glasses.state {
                case .connected: Text(settings.t("G1 connected"))
                case .scanning: Text(settings.t("Searching for G1…"))
                case .connecting: Text(settings.t("Connecting…"))
                case .failed(let msg): Text(settings.t(msg)).foregroundStyle(.orange)
                case .idle: Text(settings.t("Glasses not connected"))
                }
                Spacer()
                if let level = glasses.battery { BatteryLabel(level: level) }
            }
            GlassesButton()
            if let d = glasses.device {
                steps("Picture height", d.height, 0...8) { glasses.setPosition(height: $0, distance: d.distance) }
                steps("Picture distance", d.distance, 1...9) { glasses.setPosition(height: d.height, distance: $0) }
                Toggle(settings.t("Automatic brightness"), isOn: Binding(
                    get: { d.autoBrightness }, set: { glasses.setBrightness(d.brightness, auto: $0) }))
                if !d.autoBrightness {
                    steps("Brightness", d.brightness, 0...G1Protocol.maxBrightness) { glasses.setBrightness($0, auto: false) }
                }
                steps("Head-up angle", d.headUpAngle, 0...60, unit: "°") { glasses.setHeadUpAngle($0) }
                Toggle(settings.t("Switch off when not worn"), isOn: Binding(
                    get: { d.wearDetection }, set: { glasses.setWearDetection($0) }))
            }
        } header: {
            Text(settings.t("Glasses"))
        } footer: {
            Text(settings.t(glasses.device == nil
                ? "Connect the glasses to set the position of the picture, brightness and head-up angle."
                : "The picture moves on the glasses while you change it and stays that way. Raising your head by the angle shows the suggestions again. If the display goes dark while you wear the glasses, turn off “Switch off when not worn”."))
        }
    }

    private var display: some View {
        Section {
            Toggle(settings.t("Replies in boxes (more room)"), isOn: $settings.boxes)
            if settings.boxes {
                DisplayImage(image: engine.samplePreview)
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                    .accessibilityLabel(settings.t("Glasses display"))
                Picker(settings.t("Replies"), selection: $settings.replyCount) {
                    Text("2").tag(2)
                    Text("3").tag(3)
                }
                .pickerStyle(.segmented)
                slider(settings.t("Text size"), "\(Int((settings.textScale * 100).rounded())) %", $settings.textScale, 0.8...1.5, step: 0.05)
                Toggle(settings.t("Bold text"), isOn: $settings.boldText)
            } else {
                slider(settings.t("Characters per line"), "\(Int(settings.charsPerLine))", $settings.charsPerLine, 28...46, step: 1)
            }
            Button(settings.t("Show a sample on the glasses")) { engine.showSample() }
                .disabled(!glasses.isConnected)
        } header: {
            Text(settings.t("Display"))
        } footer: {
            if settings.boxes { Text(settings.t("Blurry? Try also another picture distance in the Glasses section.")) }
        }
    }

    private var conversation: some View {
        Section(settings.t("Conversation")) {
            Toggle(settings.t("Suggest replies"), isOn: $settings.replies)
            Toggle(settings.t("Suggest questions to ask back"), isOn: $settings.followUps)
            slider(settings.t("Pause before replies"), String(format: "%.1f s", settings.turnEnd), $settings.turnEnd, 0.8...3, step: 0.1)
        }
    }

    private var place: some View {
        Section {
            TextField(settings.t("e.g. Paraguay"), text: $settings.country)
        } header: {
            Text(settings.t("Country / place"))
        } footer: {
            Text(settings.t("The translation counts with local words and slang. For speech recognition choose the closest variant in “They speak”, e.g. Spanish (Latin America)."))
        }
    }

    private var aboutMe: some View {
        Section {
            TextField(settings.t("e.g. Czech couple on holiday in Paraguay"), text: $settings.aboutMe, axis: .vertical)
                .lineLimit(2...4)
        } header: {
            Text(settings.t("About me"))
        } footer: {
            Text(settings.t("Who you are and where you are. Translations and replies take it into account."))
        }
    }

    private var learned: some View {
        Section {
            TextField("–", text: $settings.learnedAboutMe, axis: .vertical)
                .lineLimit(1...8)
                .accessibilityLabel(settings.t("Learned about me"))
            if !settings.learnedAboutMe.isEmpty {
                Button(settings.t("Forget"), role: .destructive) { settings.learnedAboutMe = "" }
            }
        } header: {
            Text(settings.t("Learned about me"))
        } footer: {
            Text(settings.t("Lasting facts you said about yourself in conversations. Replies use them – edit or delete anything."))
        }
    }

    private var myVoice: some View {
        Section {
            if settings.ownVoiceLevel > 0 {
                Label(settings.t("Your voice is learned – your own words are not translated."), systemImage: "checkmark.circle")
                Button(settings.t("Forget my voice"), role: .destructive) { settings.ownVoiceLevel = 0 }
            } else {
                Text(settings.t("Tap “Learn my voice” on the main screen and say a few words with the glasses on – then your own words are not translated."))
                    .font(.footnote)
            }
        } header: {
            Text(settings.t("My voice"))
        }
    }

    private var privacy: some View {
        Section {
            Toggle(settings.t("Save the log to a file"), isOn: $settings.keepLog)
            Button(settings.t("Delete saved conversations"), role: .destructive) { confirmDelete = true }
                .confirmationDialog(settings.t("Deletes the log, the remembered phrases and the conversation on the main screen. Settings stay."),
                                    isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button(settings.t("Delete saved conversations"), role: .destructive) { engine.deleteSavedConversations() }
                    Button(settings.t("Cancel"), role: .cancel) {}
                }
        } header: {
            Text(settings.t("Privacy"))
        } footer: {
            Text(settings.t("The log contains what was said. It is gone when the app is closed unless you save it; the file stays on this iPhone. Translations of short phrases are remembered to be faster next time."))
        }
    }

    // MARK: - Controls

    private func slider(_ title: String, _ value: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>, step: Double) -> some View {
        VStack(alignment: .leading) {
            Text("\(title): \(value)")
            Slider(value: binding, in: range, step: step)
                .accessibilityLabel(title)
                .accessibilityValue(value)
        }
    }

    /// A slider in whole steps for a value kept in the glasses.
    private func steps(_ title: String, _ value: Int, _ range: ClosedRange<Int>, unit: String = "", set: @escaping (Int) -> Void) -> some View {
        slider(settings.t(title), "\(value)\(unit)",
               Binding(get: { Double(value) }, set: { set(Int($0.rounded())) }),
               Double(range.lowerBound)...Double(range.upperBound), step: 1)
    }

    @ViewBuilder private var modelPicker: some View {
        if loadingModels {
            HStack { Text(settings.t("Model")); Spacer(); ProgressView() }
        } else if !models.isEmpty {
            Picker(settings.t("Model"), selection: $settings.model) {
                ForEach(models) { Text($0.name).tag($0.id) }
                if !settings.model.isEmpty, !models.contains(where: { $0.id == settings.model }) {
                    Text(settings.model).tag(settings.model)
                }
            }
        } else {
            TextField(settings.t("Model ID"), text: $settings.model)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if let modelError {
                Text(settings.t(modelError)).font(.footnote).foregroundStyle(.orange)
            }
            if !settings.apiKey.isEmpty {
                Button(settings.t("Load models")) { Task { await loadModels() } }
            }
        }
    }

    // MARK: - Key and models

    /// True if the key has changed. Copied keys often come with spaces or a line break.
    @discardableResult
    private func storeKey() -> Bool {
        let clean = key.filter { !$0.isWhitespace }
        guard keyLoaded, clean != settings.apiKey else { return false }
        settings.apiKey = clean
        return true
    }

    private func useKey() async {
        guard storeKey() else { return }
        models = []; modelError = nil
        await loadModels()
    }

    private func loadModels() async {
        let used = settings.apiKey
        guard !used.isEmpty else { loadingModels = false; return }
        loadingModels = true
        let result: Result<[LLMClient.Model], Error>
        do { result = .success(try await LLMClient.listModels(apiKey: used)) } catch { result = .failure(error) }
        guard used == settings.apiKey else { return }          // the key has changed – its own request follows
        loadingModels = false
        switch result {
        case .success(let list):
            models = list
            modelError = nil
            if settings.model.isEmpty || !list.contains(where: { $0.id == settings.model }),
               let def = LLMClient.defaultModel(in: list) {
                settings.model = def.id
            }
        case .failure(let error):
            if !(error is CancellationError) { modelError = error.localizedDescription }
        }
    }
}
