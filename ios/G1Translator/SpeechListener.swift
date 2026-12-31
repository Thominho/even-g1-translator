import AVFoundation
import Foundation
import Speech

enum MicMode: String, CaseIterable { case auto, glasses, phone }
enum MicSource: String { case glasses, phone }

/// Continuous speech recognition with Apple's built-in recognizer.
///
/// Audio can come from the G1 glasses (`ingest(_, .glasses)`) and/or the iPhone microphone.
/// In `.auto` mode both are listened to and the one that hears the speaker better
/// (higher speech-to-noise ratio) is fed to the recognizer. The chosen stream gets
/// automatic gain so quiet or distant speakers are still recognised.
/// A sentence is finished when no new words arrive for `sentencePause` seconds.
@MainActor
final class SpeechListener: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var error: String?
    @Published private(set) var activeSource: MicSource = .phone
    /// A phone call or another app has taken the microphone; listening goes on when it is free again.
    @Published private(set) var interrupted = false

    var onPartial: ((String) -> Void)?
    /// A finished sentence + loudness of the glasses microphone while it was spoken (nil = no glasses audio).
    var onSentence: ((String, Float?) -> Void)?
    /// The words haven't changed for a moment (a short pause) – good time for a draft translation.
    var onStable: ((String, Float?) -> Void)?
    /// Loudness of the user's own voice, measured while dictating ("say it in my language").
    var onOwnVoiceSample: ((Float) -> Void)?
    /// Glasses-microphone loudness of speech frames in the current sentence (raw, before gain).
    private var glassesVoice: [Float] = []
    private var calibration: [Float]?
    /// What the user said in their own language while dictating.
    var onDictation: ((String) -> Void)?
    private(set) var dictating = false
    private var conversationLocale = ""

    var sentencePause: TimeInterval = 1.0
    private(set) var lastVoiceAt = Date.distantPast
    var isSpeaking: Bool { Date().timeIntervalSince(lastVoiceAt) < 0.35 }

    private let engine = AVAudioEngine()
    private var tapped = false
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var current = ""
    private var sentenceTimer: Task<Void, Never>?
    private var generation = 0
    private var mode: MicMode = .auto
    private var online = true

    /// iOS 26 SpeechAnalyzer: one session for the whole conversation (no restarts after every
    /// sentence, no one-minute limit). Sentences are still cut by our pause timer.
    private var analyzer: AnyObject?
    private var useAnalyzer = false
    private var analyzerFinals: [String] = []
    private var analyzerVolatile = ""
    /// Words of the running transcript already given out as sentences.
    private var emittedWords = 0
    private var startCount = 0

    private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                          channels: 1, interleaved: false)!
    /// Used on the audio thread only.
    nonisolated(unsafe) private var converter: AVAudioConverter?

    private var observers: [NSObjectProtocol] = []
    private var recovery: Task<Void, Never>?

    init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let began = raw.flatMap(AVAudioSession.InterruptionType.init) == .began
                MainActor.assumeIsolated { self?.interruption(began: began) }
            },
            // headphones connected or removed: the engine stops by itself and the input format changes
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.engine.isRunning else { return }
                    self.recoverAudio("audio route changed")
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.recoverAudio("audio services restarted") }
            },
        ]
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func interruption(began: Bool) {
        guard running else { return }
        if began {
            dlog("AUDIO interrupted")
            interrupted = true
        }
        // also after "began": iOS doesn't always announce the end, so keep trying until the microphone is free
        recoverAudio(began ? "interruption" : "interruption ended")
    }

    /// Starts the microphone again (after a call, a change of headphones, …), trying until it works.
    private func recoverAudio(_ why: String) {
        guard running else { return }
        recovery?.cancel()
        recovery = Task {
            for attempt in 0... {
                try? await Task.sleep(for: .seconds(attempt == 0 ? 0.3 : 2))
                guard !Task.isCancelled, running else { return }
                do {
                    try startAudio()
                    dlog("AUDIO running again (\(why))")
                    interrupted = false
                    return
                } catch {
                    if attempt == 0 { dlog("AUDIO not available (\(why)): \(error.localizedDescription)") }
                    interrupted = true
                }
            }
        }
    }

    static func requestPermissions() async -> Bool {
        let speech = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        return speech && mic
    }

    // MARK: - Start / stop

    func start(localeID: String, mode: MicMode, online: Bool, newRecognizer: Bool = false) {
        stop()
        startCount += 1
        self.mode = mode
        self.online = online
        conversationLocale = localeID
        dictating = false
        stats = [:]
        activeSource = mode == .glasses ? .glasses : .phone
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeID)), rec.isAvailable else {
            error = "Speech recognition is not available for this language."
            return
        }
        recognizer = rec
        do {
            try startAudio()
            running = true
            error = nil
            startRecognition()
            if newRecognizer { Task { await self.switchToAnalyzer(localeID: localeID, start: startCount) } }
        } catch {
            self.error = error.localizedDescription
            stop()
        }
    }

    private struct NoMicrophone: LocalizedError {
        var errorDescription: String? { "The microphone isn't available – another app may be using it." }
    }

    private func startAudio() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement,
                                options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers])
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        // The iPhone microphone always runs: it is a source in auto/phone mode
        // and keeps the app alive in the background in glasses mode.
        engine.stop()
        let input = engine.inputNode
        if tapped { input.removeTap(onBus: 0); tapped = false }
        let format = input.outputFormat(forBus: 0)
        // without a free microphone the format is empty and installing a tap would crash the app
        guard format.sampleRate > 0, format.channelCount > 0 else { throw NoMicrophone() }
        converter = AVAudioConverter(from: format, to: pcmFormat)
        input.installTap(onBus: 0, bufferSize: 2048, format: format,
                         block: Self.makeTap(self, outFormat: pcmFormat))
        tapped = true
        engine.prepare()
        try engine.start()
    }

    func stop() {
        let wasRunning = running
        generation += 1                                   // late results belong to the past
        startCount += 1
        recovery?.cancel(); recovery = nil
        endTask?.cancel(); endTask = nil
        interrupted = false
        sentenceTimer?.cancel()
        task?.cancel(); task = nil
        request?.endAudio(); request = nil
        stopAnalyzer()
        engine.stop()
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        running = false
        dictating = false
        current = ""
        // give the microphone back, so music or a call returns to normal
        if wasRunning { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    // MARK: - Dictation ("say it in my language")

    /// The previous dictation is still waiting for its last words.
    private var endTask: Task<Void, Never>?

    /// Switch recognition to the user's own language until `endDictation()`. False = it can't listen now.
    func beginDictation(localeID: String) -> Bool {
        if dictating { finishDictation(deliver: false) }          // pressed again right after releasing: start afresh
        guard running, let rec = SFSpeechRecognizer(locale: Locale(identifier: localeID)), rec.isAvailable else { return false }
        sentenceTimer?.cancel()
        let pending = current.trimmingCharacters(in: .whitespacesAndNewlines)
        task?.cancel(); request?.endAudio()
        if !pending.isEmpty { onSentence?(pending, voiceLevel()) }
        markAnalyzerEmitted()
        current = ""
        dictating = true
        glassesVoice = []
        recognizer = rec
        startRecognition()
        return true
    }

    func endDictation() {
        guard dictating else { return }
        endTask?.cancel()
        endTask = Task {
            try? await Task.sleep(for: .milliseconds(700))   // let the last words arrive
            guard !Task.isCancelled else { return }
            finishDictation(deliver: true)
        }
    }

    /// Back to the conversation without translating what was dictated.
    func cancelDictation() { finishDictation(deliver: false) }

    private func finishDictation(deliver: Bool) {
        endTask?.cancel(); endTask = nil
        guard dictating else { return }
        let text = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, let lvl = voiceLevel() { onOwnVoiceSample?(lvl) }
        dictating = false
        task?.cancel(); request?.endAudio()
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: conversationLocale))
        current = ""
        if useAnalyzer {
            request = nil; task = nil
            markAnalyzerEmitted()                 // what was heard meanwhile is not the other person
        } else if running {
            startRecognition()
        }
        if deliver, !text.isEmpty { onDictation?(text) }
    }

    // MARK: - Choosing the better microphone

    private struct Stats {
        var level: Float = 0          // short-term loudness
        var noise: Float = 0.01       // background noise floor
        var speech: Float = 0.05      // typical speech loudness (for gain)
        var gain: Float = 1
        var lastSeen = Date.distantPast
        var snr: Float { level / max(noise, 0.0005) }
    }
    private var stats: [MicSource: Stats] = [:]
    private var betterSince: Date?

    /// 16 kHz mono Int16 PCM from one of the microphones.
    func ingest(_ data: Data, from source: MicSource) {
        guard running, data.count >= 2 else { return }
        if mode == .glasses && source == .phone { return }
        if mode == .phone && source == .glasses { return }

        var samples = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let rms = Self.rms(samples)
        var s = stats[source] ?? Stats()
        s.lastSeen = Date()
        s.level = s.level * 0.6 + rms * 0.4
        s.noise = rms < s.noise ? s.noise * 0.9 + rms * 0.1 : s.noise * 0.998 + rms * 0.002
        let isSpeech = rms > s.noise * 3 && rms > 0.004
        if isSpeech { s.speech = s.speech * 0.95 + rms * 0.05 }
        stats[source] = s
        if source == .glasses, isSpeech {
            glassesVoice.append(rms)
            if glassesVoice.count > 3000 { glassesVoice.removeFirst(1000) }
            calibration?.append(rms)
        }

        if mode == .auto { chooseSource() }
        guard source == activeSource else { return }

        // automatic gain: bring speech to a comfortable level (max 6×)
        let target = min(6, max(1, 0.12 / max(s.speech, 0.001)))
        s.gain += (target - s.gain) * 0.1
        stats[source] = s
        if s.gain > 1.05 {
            for i in samples.indices {
                samples[i] = Int16(clamping: Int(Float(samples[i]) * s.gain))
            }
        }
        append(samples)
        if isSpeech { lastVoiceAt = Date() }
    }

    private func chooseSource() {
        let now = Date()
        let glassesAlive = now.timeIntervalSince(stats[.glasses]?.lastSeen ?? .distantPast) < 1
        // the user's own voice: the glasses microphone is made for it
        if dictating, glassesAlive {
            if activeSource != .glasses { activeSource = .glasses }
            return
        }
        if !glassesAlive {
            if activeSource != .phone { activeSource = .phone }
            betterSince = nil
            return
        }
        let other: MicSource = activeSource == .glasses ? .phone : .glasses
        guard let a = stats[activeSource], let b = stats[other] else {
            if stats[activeSource] == nil, stats[other] != nil { activeSource = other }
            return
        }
        // switch only when the other microphone is clearly better for a while (no flapping)
        if b.snr > a.snr * 1.5, b.level > 0.006 {
            if let since = betterSince {
                if now.timeIntervalSince(since) > 0.8 {
                    activeSource = other
                    betterSince = nil
                }
            } else {
                betterSince = now
            }
        } else {
            betterSince = nil
        }
    }

    private func append(_ samples: [Int16]) {
        let toAnalyzer = useAnalyzer && !dictating
        guard toAnalyzer || request != nil,
              let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            channel.update(from: src.baseAddress!, count: samples.count)
        }
        if toAnalyzer {
            feedAnalyzer(buffer)
        } else {
            request?.append(buffer)
        }
    }

    nonisolated private static func rms(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for v in samples { let f = Float(v) / 32768; sum += f * f }
        return (sum / Float(samples.count)).squareRoot()
    }

    // MARK: - Recognition

    private func startRecognition() {
        guard let recognizer, !useAnalyzer || dictating else { return }
        generation += 1
        let gen = generation
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        // online = Apple's servers: more accurate in noise; offline = on the iPhone
        req.requiresOnDeviceRecognition = !online && recognizer.supportsOnDeviceRecognition
        req.addsPunctuation = true
        request = req
        current = ""
        if !dictating { glassesVoice = [] }
        task = recognizer.recognitionTask(with: req, resultHandler: Self.makeResultHandler(self, gen: gen))
    }

    // Callbacks arrive on background threads: build them outside the main actor.
    nonisolated private static func makeTap(_ listener: SpeechListener, outFormat: AVAudioFormat)
        -> AVAudioNodeTapBlock {
        { [weak listener] buffer, _ in
            guard let listener, let converter = listener.converter else { return }
            let ratio = outFormat.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var fed = false
            var err: NSError?
            converter.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            guard err == nil, out.frameLength > 0, let ch = out.int16ChannelData?[0] else { return }
            let data = Data(bytes: ch, count: Int(out.frameLength) * 2)
            Task { @MainActor in listener.ingest(data, from: .phone) }
        }
    }

    nonisolated private static func makeResultHandler(_ listener: SpeechListener, gen: Int)
        -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { [weak listener] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor in
                guard let listener, gen == listener.generation else { return }
                listener.handle(text: text, isFinal: isFinal, failed: failed)
            }
        }
    }

    private func handle(text: String?, isFinal: Bool, failed: Bool) {
        if useAnalyzer && !dictating && failed { return }     // a classic request ending after the switch
        if dictating {
            if let text, !text.isEmpty { current = text }
            return
        }
        if let text, !text.isEmpty, text != current {
            current = text
            dlog("~ \(text.suffix(30)) [\(activeSource == .glasses ? "G1" : "ph")]")
            onPartial?(text)
            scheduleSentenceEnd()
        }
        if failed { dlog("STT error/end, restart") }
        if failed && current.isEmpty {
            // e.g. "no speech detected" – restart calmly instead of looping
            task?.cancel()
            generation += 1
            Task {
                try? await Task.sleep(for: .seconds(1))
                if running { startRecognition() }
            }
            return
        }
        if isFinal || failed { finishSentence() }
    }

    private func scheduleSentenceEnd() {
        sentenceTimer?.cancel()
        sentenceTimer = Task {
            // the recogniser already put a full stop / question mark there → don't wait as long
            let done = current.last.map { ".?!¿¡。".contains($0) } ?? false
            let pause = done ? 0.5 : sentencePause
            try? await Task.sleep(for: .seconds(0.35))
            guard !Task.isCancelled else { return }
            if !dictating { onStable?(current.trimmingCharacters(in: .whitespacesAndNewlines), voiceLevel()) }
            try? await Task.sleep(for: .seconds(pause - 0.35))
            if !Task.isCancelled { finishSentence() }
        }
    }

    /// Typical loudness of speech on the glasses microphone (80th percentile), nil if too little.
    private static func level(_ values: [Float]) -> Float? {
        guard values.count >= 15 else { return nil }
        let sorted = values.sorted()
        return sorted[Int(Double(sorted.count - 1) * 0.8)]
    }
    func voiceLevel() -> Float? { Self.level(glassesVoice) }

    /// Measures the user's own voice on the glasses microphone for a few seconds.
    func measureVoice(seconds: Double) async -> Float? {
        calibration = []
        try? await Task.sleep(for: .seconds(seconds))
        let lvl = Self.level(calibration ?? [])
        calibration = nil
        return lvl
    }

    /// Emit the current sentence and start a fresh recognition request.
    private func finishSentence() {
        sentenceTimer?.cancel()
        let text = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if useAnalyzer && !dictating {
            // the session keeps running – just remember what has been given out
            let lvl = voiceLevel()
            markAnalyzerEmitted()
            current = ""
            glassesVoice = []
            if !text.isEmpty { onSentence?(text, lvl) }
            return
        }
        task?.cancel()
        request?.endAudio()
        guard running else { return }
        let lvl = voiceLevel()
        startRecognition()
        if !text.isEmpty { onSentence?(text, lvl) }
    }

    // MARK: - SpeechAnalyzer (iOS 26)

    private func analyzerWords() -> [Substring] {
        (analyzerFinals + [analyzerVolatile]).joined(separator: " ").split(separator: " ")
    }

    private func markAnalyzerEmitted() {
        emittedWords = analyzerWords().count
        if analyzerVolatile.isEmpty { analyzerFinals = []; emittedWords = 0 }    // a clean cut – start afresh
    }

    /// A result from the analyzer: finished parts are kept, the volatile tail is replaced.
    fileprivate func analyzerResult(_ text: String, isFinal: Bool) {
        guard useAnalyzer else { return }
        if isFinal {
            analyzerFinals.append(text)
            analyzerVolatile = ""
        } else {
            analyzerVolatile = text
        }
        guard !dictating else { return }
        if analyzerVolatile.isEmpty, analyzerWords().count <= emittedWords {
            analyzerFinals = []; emittedWords = 0                 // everything given out – start afresh
            return
        }
        let words = analyzerWords()
        let fresh = words.dropFirst(min(emittedWords, words.count)).joined(separator: " ")
        guard !fresh.isEmpty else { return }
        handle(text: fresh, isFinal: false, failed: false)
    }

    fileprivate func analyzerFailed(_ message: String) {
        guard useAnalyzer else { return }
        dlog("STT new recognition failed (\(message)) → classic")
        stopAnalyzer()
        current = ""
        if running, !dictating { startRecognition() }
    }

    private func stopAnalyzer() {
        useAnalyzer = false
        analyzerFinals = []; analyzerVolatile = ""; emittedWords = 0
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let a = analyzer as? AnalyzerSession { a.stop() }
        #endif
        analyzer = nil
    }

    private func feedAnalyzer(_ buffer: AVAudioPCMBuffer) {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let a = analyzer as? AnalyzerSession { a.feed(buffer) }
        #endif
    }

    /// Prepares the new recognizer in the background; the classic one listens meanwhile.
    private func switchToAnalyzer(localeID: String, start: Int) async {
        #if compiler(>=6.2)
        guard #available(iOS 26.0, *) else { dlog("STT: new recognition needs iOS 26 – classic"); return }
        let t = Date()
        let session = AnalyzerSession(inputFormat: pcmFormat)
        session.onResult = { [weak self] text, final in self?.analyzerResult(text, isFinal: final) }
        session.onFailure = { [weak self] msg in self?.analyzerFailed(msg) }
        do {
            try await session.start(localeID: localeID)
        } catch {
            dlog("STT: new recognition not available (\(error.localizedDescription)) – classic")
            return
        }
        guard running, start == startCount, !dictating else { session.stop(); return }
        // hand over: what the classic recognizer has heard so far is a sentence of its own
        let pending = current.trimmingCharacters(in: .whitespacesAndNewlines)
        sentenceTimer?.cancel()
        generation += 1                                   // late results of the classic request are ignored
        task?.cancel(); task = nil
        request?.endAudio(); request = nil
        current = ""
        analyzer = session
        analyzerFinals = []; analyzerVolatile = ""; emittedWords = 0
        useAnalyzer = true
        dlog(String(format: "STT: new on-device recognition (%.1fs to start)", Date().timeIntervalSince(t)))
        if !pending.isEmpty { onSentence?(pending, voiceLevel()) }
        #else
        dlog("STT: new recognition needs Xcode 26 – classic")
        #endif
    }
}

#if compiler(>=6.2)
/// One SpeechAnalyzer + SpeechTranscriber session fed with 16 kHz mono buffers.
@available(iOS 26.0, *)
@MainActor
final class AnalyzerSession {
    var onResult: ((String, Bool) -> Void)?
    var onFailure: ((String) -> Void)?
    private let inputFormat: AVAudioFormat
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?

    init(inputFormat: AVAudioFormat) { self.inputFormat = inputFormat }

    enum Failure: LocalizedError {
        case unsupported(String)
        var errorDescription: String? {
            switch self { case .unsupported(let m): return m }
        }
    }

    func start(localeID: String) async throws {
        guard SpeechTranscriber.isAvailable else { throw Failure.unsupported("not available on this device") }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeID)) else {
            throw Failure.unsupported("language \(localeID) not supported")
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            dlog("STT: downloading the speech model for \(locale.identifier)…")
            try await install.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        if let format, format != inputFormat { converter = AVAudioConverter(from: inputFormat, to: format) }
        let (stream, builder) = AsyncStream<AnalyzerInput>.makeStream()
        input = builder
        self.analyzer = analyzer
        resultsTask = Task { [weak self] in
            do {
                for try await r in transcriber.results {
                    self?.onResult?(String(r.text.characters), r.isFinal)
                }
            } catch {
                self?.onFailure?(error.localizedDescription)
            }
        }
        try await analyzer.start(inputSequence: stream)
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let input else { return }
        guard let converter, let format else { input.yield(AnalyzerInput(buffer: buffer)); return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        if err == nil, out.frameLength > 0 { input.yield(AnalyzerInput(buffer: out)) }
    }

    func stop() {
        input?.finish(); input = nil
        resultsTask?.cancel(); resultsTask = nil
        let a = analyzer
        analyzer = nil
        Task { await a?.cancelAndFinishNow() }
    }
}
#endif
