import Foundation
import UIKit
import os

/// Timestamped event log – shown in the app (and in the Xcode console) to find delays.
@MainActor
final class DebugLog: ObservableObject {
    static let shared = DebugLog()
    @Published private(set) var lines: [String] = []
    private let t0 = Date()
    private let logger = Logger(subsystem: "g1translator", category: "app")
    /// Documents/g1-log.txt – kept between launches (visible in Finder → iPhone → Files).
    static let fileURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("g1-log.txt")
    private var handle: FileHandle?
    private let stamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.S"; return f }()

    init() {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: Self.fileURL.path))?[.size] as? Int, size > 2_000_000 {
            try? fm.removeItem(at: Self.fileURL)              // keep it small
        }
        if !fm.fileExists(atPath: Self.fileURL.path) { fm.createFile(atPath: Self.fileURL.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: Self.fileURL)
        _ = try? handle?.seekToEnd()
        add("—— app started ——")
    }

    func add(_ s: String) {
        let line = String(format: "%6.1f ", Date().timeIntervalSince(t0)) + s
        logger.notice("\(line, privacy: .public)")
        if let data = (stamp.string(from: Date()) + " " + s + "\n").data(using: .utf8) { try? handle?.write(contentsOf: data) }
        lines.append(line)
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
    }

    /// The last part of the saved log (for "Copy log").
    func recentText(maxBytes: Int = 60_000) -> String {
        guard let data = try? Data(contentsOf: Self.fileURL) else { return lines.joined(separator: "\n") }
        return String(decoding: data.suffix(maxBytes), as: UTF8.self)
    }
}
@MainActor func dlog(_ s: String) { DebugLog.shared.add(s) }
private func short(_ s: String, _ n: Int = 40) -> String {
    let one = s.replacingOccurrences(of: "\n", with: " / ")
    return one.count > n ? String(one.prefix(n)) + "…" : one
}

/// The whole hands-free flow:
/// they speak → live translation → they stop → all 3 replies on one screen →
/// you read one aloud → questions to ask back → they answer → …
@MainActor
final class TranslatorEngine: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var paused = false
    @Published private(set) var screen = ""
    @Published private(set) var status = ""
    @Published private(set) var dictating = false
    @Published private(set) var learningVoice = false
    /// Preview of the picture on the glasses (boxes); nil = plain text is shown.
    @Published private(set) var screenImage: UIImage?

    let glasses: G1Glasses
    let listener = SpeechListener()
    private let lc3 = Lc3Decoder()
    let settings: Settings

    private var lang: Lang { Lang(code: settings.nativeLanguage) }
    private var convLang: String { Lang.englishName(settings.conversationLanguage) }
    private var interpreter: Interpreter {
        Interpreter(llm: LLMClient(apiKey: settings.apiKey, model: settings.model),
                    native: Lang.englishName(settings.nativeLanguage))
    }

    private var turnOrig: [String] = []
    private var turnTr: [String] = []
    private var history: [String] = []
    private var replies: [Reply] = []
    private var mode = "reply"                  // "reply" or "ask"
    private var headerShown = false
    private var lastSpeech = Date.distantPast
    private var translateChain: Task<Void, Never>?
    private var pendingOrig: [String] = []
    private var turnTimer: Task<Void, Never>?
    private var prefetch: (turn: String, task: Task<ReplySet, Error>)?
    /// What the shown replies answer (short, in the user's language).
    private var gist = ""
    /// The turn the replies on screen belong to – they keep talking → the turn grows until the user answers.
    private var repliesTurn = ""
    private var repliesShownAt = Date.distantPast
    /// Translation of the turn, to switch back to it with a tap.
    private var lastTurnScreen = ""
    private var lastTurnText = ""
    private var showingTranslation = false
    private var lastTranslationAt = Date.distantPast
    private var lastTranslationWords = 0
    private var lastHeard = ""
    private var followups: Task<[[Reply]], Error>?
    /// Draft translations started at short pauses, by exact text – reused when the sentence ends.
    private var drafts: [String: Task<String?, Error>] = [:]
    /// Running summary of the conversation (who, where, what about) – context for the AI.
    private var summary = ""

    /// What the AI should know besides the last sentences.
    private var background: String {
        var parts: [String] = []
        if !settings.aboutMe.trimmingCharacters(in: .whitespaces).isEmpty { parts.append("About the user: \(settings.aboutMe)") }
        let place = settings.country.trimmingCharacters(in: .whitespaces)
        if !place.isEmpty {
            parts.append("Place: \(place) – the other person most likely speaks the local variety: expect regional words, slang, local expressions and loanwords.")
        }
        if !summary.isEmpty { parts.append("Conversation so far: \(summary)") }
        return parts.joined(separator: "\n")
    }

    init(settings: Settings, glasses: G1Glasses) {
        self.settings = settings
        self.glasses = glasses
        listener.onSentence = { [weak self] text, level in
            guard let self, !self.testing else { return }
            self.onSentence(text, level: level)
        }
        listener.onStable = { [weak self] text, level in
            guard let self, !self.testing else { return }
            self.onStable(text, level: level)
        }
        listener.onOwnVoiceSample = { [weak self] level in self?.learnVoice(level, from: "say it") }
        listener.onPartial = { [weak self] _ in                              // still talking → wait again
            guard let self, !self.testing else { return }
            self.speechActivity()
        }
        listener.onDictation = { [weak self] text in Task { await self?.sayIt(text) } }
        glasses.onEvent = { [weak self] ev, side in self?.onEvent(ev, side: side) }
        glasses.onAudio = { [weak self] lc3data in
            guard let self, self.running, !self.paused else { return }
            self.listener.ingest(self.lc3.decode(lc3data), from: .glasses)
        }
    }

    // MARK: - Start / stop

    func start() async {
        if settings.model.isEmpty, !settings.apiKey.isEmpty,
           let models = try? await LLMClient.listModels(apiKey: settings.apiKey),
           let def = LLMClient.defaultModel(in: models) {
            settings.model = def.id
        }
        guard settings.isConfigured else { status = "Add your API key and model in Settings."; return }
        let key = settings.apiKey
        Task.detached { _ = try? await LLMClient.listModels(apiKey: key) }   // opens the connection early
        Task { _ = await self.repeatPhrase() }                               // ready for the first tap
        guard await SpeechListener.requestPermissions() else {
            status = "Allow microphone and speech recognition in Settings."; return
        }
        glasses.charsPerLine = settings.charsPerLine
        if !glasses.isConnected { glasses.connect() }
        listener.start(localeID: settings.speechLocale, mode: settings.mic, online: settings.onlineRecognition)
        if let err = listener.error { status = err; return }
        glasses.setMic(settings.mic != .phone)
        running = true
        paused = false
        status = ""
        UIApplication.shared.isIdleTimerDisabled = true
        newConversation()
        show("\(lang.t("start", lang: lang.name(settings.nativeLanguage)))\n\(lang.t("listening"))")
    }

    func stop() {
        glasses.setMic(false)
        listener.stop()
        cancelTurnTimer()
        running = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func togglePause() {
        paused.toggle()
        if paused {
            glasses.setMic(false)
            listener.stop()
        } else {
            listener.start(localeID: settings.speechLocale, mode: settings.mic, online: settings.onlineRecognition)
            glasses.setMic(settings.mic != .phone)
        }
        show(paused ? lang.t("paused") : lang.t("listening"))
    }

    func newConversation() {
        turnOrig = []; turnTr = []; history = []; replies = []
        saying = nil; sayingTimer?.cancel()
        mode = "reply"; headerShown = false; summary = ""
        gist = ""; repliesTurn = ""; lastTurnScreen = ""; lastTurnText = ""
        for job in drafts.values { job.cancel() }
        drafts = [:]
        prefetch?.task.cancel(); prefetch = nil
        followups?.cancel(); followups = nil
    }

    private func applyStyle() {
        G1Image.textScale = CGFloat(settings.textScale)
        G1Image.boldText = settings.boldText
    }

    /// A sample screen so the user can tune text size / bold while wearing the glasses.
    func showSample() {
        guard glasses.isConnected else { return }
        mode = "reply"
        replies = [
            Reply(kind: "yes", text: "Sí, claro", pron: lang.code == "cs" ? "sí, kláro" : "see, KLAH-ro", meaning: "+"),
            Reply(kind: "no", text: "No, gracias", pron: lang.code == "cs" ? "no, grasjas" : "no, GRAH-syas", meaning: "-"),
        ].map { Reply(kind: $0.kind, text: $0.text, pron: $0.pron, meaning: $0.text) }
        lastTurnText = "Hola, ¿cómo estás? / Ahoj, jak se máš?"
        showReplies()
    }

    private func show(_ text: String) {
        applyStyle()
        dlog("SHOW \(short(text, 60))")
        screen = G1Protocol.tail(text, width: settings.charsPerLine)
        if settings.boxes {
            // everything as a picture: mixing text and pictures leaves text boxes over pictures
            // and text sent right after a picture is sometimes dropped by the glasses
            let (bmp, preview) = G1Image.text(text)
            saveTestScreen(text: text, image: preview)
            screenImage = preview
            glasses.showImage(bmp, fallback: text)
        } else {
            saveTestScreen(text: text, image: nil)
            screenImage = nil
            glasses.show(screen)
        }
    }

    // MARK: - Speech

    // MARK: - The user's own voice

    /// The glasses microphone sits next to the wearer's mouth: their own voice is much louder there.
    private func isOwnVoice(_ level: Float?) -> Bool {
        guard settings.ownVoiceLevel > 0, let level else { return false }
        return Double(level) >= settings.ownVoiceLevel * 0.5
    }

    private func learnVoice(_ level: Float, from source: String) {
        let old = settings.ownVoiceLevel
        settings.ownVoiceLevel = old == 0 ? Double(level) : old * 0.7 + Double(level) * 0.3
        dlog(String(format: "VOICE learned from %@: %.4f → %.4f", source, old, settings.ownVoiceLevel))
    }

    /// "Learn my voice": the user says a few words with the glasses on.
    func learnMyVoice() async {
        guard running, !paused, !learningVoice else { return }
        guard glasses.isConnected, settings.mic != .phone else {
            status = "Connect the glasses and use the glasses or automatic microphone."
            return
        }
        learningVoice = true
        cancelTurnTimer()
        show(lang.t("calib"))
        let level = await listener.measureVoice(seconds: 4)
        learningVoice = false
        if let level {
            settings.ownVoiceLevel = Double(level)
            dlog(String(format: "VOICE calibrated %.4f", level))
            show("\(lang.t("calib_ok"))\n\(lang.t("listening"))")
            status = ""
        } else {
            show(lang.t("listening"))
            status = "I couldn't hear you – try again a little louder."
        }
    }

    // MARK: - Speech

    private func onSentence(_ text: String, level: Float?) {
        guard running, !paused, !learningVoice else { return }
        let own = isOwnVoice(level)
        if !own { lastHeard = text }
        dlog("SENT \(short(text)) " + (level.map { String(format: "lvl %.4f", $0) } ?? "lvl –") + (own ? " ME" : ""))
        speechActivity()
        if Date().timeIntervalSince(lastSpeech) > 90 { newConversation() }
        let draft = drafts.removeValue(forKey: text)
        for job in drafts.values { job.cancel() }
        drafts = [:]

        // still reading the suggestion they picked (the rest of the sentence) → ignore
        if let said = saying, let m = suggestionMatch(text, in: [said]), m.score >= 0.5 {
            dlog("…rest of the suggestion")
            draft?.cancel()
            sayingActivity()
            return
        }
        // the user read one of the suggestions aloud (or its start) → don't translate it
        if let m = suggestionMatch(text), m.score >= (own ? 0.45 : 0.6) {
            dlog(String(format: "USER SAID suggestion (%.2f) ", m.score) + short(m.reply.text))
            if let level, !own { learnVoice(level, from: "suggestion") }
            draft?.cancel()
            userStartedSaying(m.reply)
            return
        }
        // the user's own voice (e.g. talking to someone next to them) → not the other person
        if own {
            dlog("ME – not translated")
            // the user answered in their own words (or replies weren't needed) → the turn is over
            if !repliesTurn.isEmpty || !turnOrig.isEmpty { startNewTurn(); cancelTurnTimer() }
            draft?.cancel()
            return
        }
        // they speak again while the user's reply was still on screen → the reply is done
        if let said = saying {
            saying = nil; sayingTimer?.cancel()
            history.append("Me: \(said.text)")
            startNewTurn()
            followups?.cancel(); followups = nil
        }
        // the request starts right away (sentences are translated in parallel, or the draft is reused),
        // the results are shown in order
        let context = contextLines + pendingOrig.map { "They: \($0)" }
        pendingOrig.append(text)
        let interp = interpreter, l = convLang, bg = background
        let started = Date()
        if draft != nil { dlog("draft reused") }
        let shown = replies.map(\.text)
        let job = draft ?? Task { try await interp.translate(text, lang: l, context: context, background: bg, suggestions: shown) }
        let previous = translateChain
        translateChain = Task {
            await previous?.value
            await self.applyTranslation(text, job: job, started: started)
        }
    }

    private var contextLines: [String] { Array(history.suffix(8)) }

    /// "#2" → 2
    static func suggestionNumber(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count <= 3, t.hasPrefix("#"), let n = Int(t.dropFirst()), (1...3).contains(n) else { return nil }
        return n
    }

    /// Is the user reading (the start or the rest of) one of the suggestions?
    private func suggestionMatch(_ text: String, in candidates: [Reply]? = nil) -> (reply: Reply, score: Double)? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 3 else { return nil }
        var best: (Reply, Double)?
        for r in candidates ?? replies {
            var score = similarity(r.text, t)
            if t.count >= 6, t.count < r.text.count {
                let pre = String(r.text.prefix(t.count + 2)), suf = String(r.text.suffix(t.count + 2))
                score = max(score, similarity(pre, t), similarity(suf, t))
            }
            if score > (best?.1 ?? 0) { best = (r, score) }
        }
        return best
    }

    /// The user answered (or it's been a while) → what they say next is a new turn.
    private func startNewTurn() {
        turnOrig = []; turnTr = []
        repliesTurn = ""
        prefetch?.task.cancel(); prefetch = nil
    }

    /// A short pause mid-speech: translate what we have so far and show it as a draft.
    private func onStable(_ text: String, level: Float?) {
        guard running, !paused, !learningVoice, !dictating, text.count >= 4,
              drafts[text] == nil, !isOwnVoice(level) else { return }
        if saying != nil { sayingActivity(); return }                                     // still saying the reply
        if let m = suggestionMatch(text), m.score >= 0.5 {                                // reading a suggestion
            if m.score >= 0.6, text.count >= 6 { userStartedSaying(m.reply) }             // show it big right away
            return
        }
        let context = contextLines + pendingOrig.map { "They: \($0)" }
        let interp = interpreter, l = convLang, bg = background
        let started = Date()
        let shown = replies.map(\.text)
        let job = Task { try await interp.translate(text, lang: l, context: context, background: bg, suggestions: shown) }
        drafts[text] = job
        Task {
            guard let tr = try? await job.value else { return }   // nil = noise
            if let n = Self.suggestionNumber(tr), n <= self.replies.count, self.saying == nil {
                dlog("DRAFT says: the user is reading #\(n)")
                self.userStartedSaying(self.replies[n - 1])
                return
            }
            if tr == "=" { return }
            // not shown (a calmer picture – whole sentences only), but ready when the sentence ends,
            // and the replies start being prepared
            guard self.drafts[text] != nil, self.pendingOrig.isEmpty else { return }
            dlog(String(format: "DRAFT %.1fs ", Date().timeIntervalSince(started)) + short(tr))
            if self.settings.replies { self.startPrefetch(adding: text, translation: tr) }
        }
    }

    /// The translated turn so far (with the language label at the start of a conversation).
    private func turnBody(adding extra: String? = nil) -> String {
        var body = (turnTr + (extra.map { [$0] } ?? [])).joined(separator: " ")
        if !headerShown {
            body = "[\(lang.name(settings.conversationLanguage).uppercased())]\n" + body
        }
        return body
    }

    private func applyTranslation(_ text: String, job: Task<String?, Error>, started: Date) async {
        defer { if let i = pendingOrig.firstIndex(of: text) { pendingOrig.remove(at: i) } }
        let translated: String?
        do {
            translated = try await job.value
        } catch {
            dlog("TRANSLATE ERROR \(error.localizedDescription)")
            status = error.localizedDescription
            return
        }
        dlog(String(format: "TR %.1fs ", Date().timeIntervalSince(started)) + short(translated ?? "– (noise)"))
        guard let tr = translated else { return }      // noise / not the conversation language
        if let n = Self.suggestionNumber(tr) {
            // the AI recognised the user reading one of the suggestions (the local match missed it)
            if saying == nil, n <= replies.count { dlog("TR says: the user read #\(n)"); userStartedSaying(replies[n - 1]) }
            else { sayingActivity() }
            return
        }
        if tr == "=" { dlog("TR says: the user's own language – ignored"); return }
        // replies were on screen for a while and nobody answered → this is a new turn
        if !repliesTurn.isEmpty, Date().timeIntervalSince(repliesShownAt) > 12 { startNewTurn() }
        lastSpeech = Date()
        replies = []; mode = "reply"
        followups?.cancel(); followups = nil
        turnOrig.append(text)
        turnTr.append(tr)
        history.append("They: \(text) (\(tr))")
        let body = turnBody()
        if turnTr.count >= 1 { headerShown = true }
        show(body)
        lastTranslationAt = Date()
        lastTranslationWords = tr.split(separator: " ").count
        status = ""
        if settings.replies { startPrefetch() }
    }

    // MARK: - Speaker finished → replies

    private func cancelTurnTimer() { turnTimer?.cancel(); turnTimer = nil }

    /// Any recognised speech restarts the countdown to "the speaker has finished".
    /// (The countdown no longer depends on a sentence being translated – a mumble that the
    /// translator drops as noise used to stop the replies from ever appearing.)
    private var lastActivityAt = Date.distantPast

    private func speechActivity() {
        lastActivityAt = Date()
        guard running, !paused, !dictating, settings.replies else { return }
        if saying != nil { sayingActivity(); return }
        scheduleTurnEnd()
    }

    // MARK: - The user says a suggestion

    /// The suggestion the user is saying right now – its screen stays until they finish.
    private var saying: Reply?
    private var sayingSince = Date.distantPast
    private var sayingTimer: Task<Void, Never>?

    private func userStartedSaying(_ reply: Reply) {
        saying = reply
        sayingSince = Date()
        cancelTurnTimer()
        // the replies stay on screen unchanged – nothing jumps while the user is reading one out
        sayingActivity()
    }

    /// Words are still coming → wait until the user has finished the sentence.
    private func sayingActivity() {
        sayingTimer?.cancel()
        sayingTimer = Task {
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled, let said = self.saying else { return }
            let shown = Date().timeIntervalSince(self.sayingSince)
            if shown < 2.5 { try? await Task.sleep(for: .seconds(2.5 - shown)) }
            guard !Task.isCancelled else { return }
            self.saying = nil
            await self.userSaid(said)
        }
    }

    private func scheduleTurnEnd() {
        cancelTurnTimer()
        // a question usually ends the turn; after a statement the speaker often goes on → wait a bit longer
        let extra = lastHeard.hasSuffix("?") ? 0 : 0.6
        turnTimer = Task {
            try? await Task.sleep(for: .seconds(settings.turnEnd + extra))
            guard !Task.isCancelled else { return }
            // a voice still in the microphone → give it a moment, but noise must not block replies forever
            var waited = 0.0
            while listener.isSpeaking, waited < 3 {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                waited += 0.25
            }
            dlog(waited > 0 ? String(format: "TURN END (waited %.1fs for silence)", waited) : "TURN END")
            await turnEnded()
        }
    }

    /// After every sentence, prepare replies in the background → shown instantly at the pause.
    private func startPrefetch(adding extra: String? = nil, translation extraTr: String? = nil) {
        let turn = (turnOrig + (extra.map { [$0] } ?? [])).joined(separator: " ")
        let translated = (turnTr + (extraTr.map { [$0] } ?? [])).joined(separator: " ")
        if prefetch?.turn == turn { return }               // already being prepared (e.g. from the draft)
        prefetch?.task.cancel()
        let ctx = Array(history.dropLast(turnOrig.count))
        let interp = interpreter, l = convLang, bg = background
        dlog("PREFETCH \(short(turn))")
        prefetch = (turn, Task {
            let t = Date()
            let r = try await interp.replies(turn: turn, lang: l, context: ctx, background: bg, translated: translated)
            dlog(String(format: "REPLIES ready %.1fs, %d ", Date().timeIntervalSince(t), r.items.count) + short(r.gist))
            return r
        })
    }

    private func turnEnded() async {
        // wait until the last sentence is translated (slow speakers: it may still be on its way)
        await translateChain?.value
        guard !Task.isCancelled, settings.replies, !turnOrig.isEmpty else {
            dlog("turn end skipped (cancelled: \(Task.isCancelled), nothing translated: \(turnOrig.isEmpty))")
            return
        }
        let turn = turnOrig.joined(separator: " ")
        guard turn != repliesTurn else { return }          // these replies are already on screen
        if prefetch?.turn != turn { startPrefetch() }
        guard let pre = prefetch else { return }

        var result = ReplySet(gist: "", items: [])
        var failure: Error?
        do { result = try await pre.task.value } catch { failure = error; dlog("REPLIES ERROR \(error.localizedDescription)") }
        // they started speaking again → the next pause will bring replies for the whole turn
        guard !Task.isCancelled, turn == turnOrig.joined(separator: " ") else {
            dlog("replies dropped – speech went on")
            return
        }

        if result.items.isEmpty {
            // the prepared request failed or returned nothing usable → ask once more
            let ctx = Array(history.dropLast(turnOrig.count))
            do {
                result = try await interpreter.replies(turn: turn, lang: convLang, context: ctx, background: background,
                                                       translated: turnTr.joined(separator: " "))
            }
            catch { failure = error }
            guard !Task.isCancelled, turn == turnOrig.joined(separator: " ") else { return }
        }
        guard !result.items.isEmpty else {
            dlog("NO REPLIES")
            if let failure, !(failure is CancellationError) { status = failure.localizedDescription }
            return
        }

        // leave the translation on screen long enough to read it
        let minRead = min(2.5, max(1.0, Double(lastTranslationWords) * 0.15))
        let seen = Date().timeIntervalSince(lastTranslationAt)
        if seen < minRead {
            try? await Task.sleep(for: .seconds(minRead - seen))
            guard !Task.isCancelled, turn == turnOrig.joined(separator: " ") else { return }
        }

        lastTurnScreen = turnBody()
        lastTurnText = turnTr.joined(separator: " ")
        replies = Array(result.items.prefix(settings.replyCount)); gist = result.gist; mode = "reply"
        repliesTurn = turn; repliesShownAt = Date(); prefetch = nil
        showingTranslation = false
        showReplies()
        if settings.followUps {
            let items = result.items
            let interp = interpreter, l = convLang, ctx = Array(history.suffix(8)), bg = background
            followups = Task { try await interp.followups(turn: turn, lang: l, context: ctx, replies: items, background: bg) }
        }
        updateSummary()
    }

    /// Keeps a 1–2 sentence summary of the conversation for later translations (in the background).
    private func updateSummary() {
        let interp = interpreter, recent = Array(history.suffix(10)), old = summary
        Task {
            guard let s = try? await interp.summarize(previous: old, recent: recent), !s.isEmpty else { return }
            self.summary = s
            dlog("SUMMARY \(short(s, 90))")
        }
    }

    /// The user said a suggestion. After an answer, offer questions to ask back.
    private func userSaid(_ said: Reply) async {
        history.append("Me: \(said.text)")
        startNewTurn()
        var questions: [Reply] = []
        // asked something themselves → the other person answers next, no questions to offer
        let askedSomething = said.text.contains("?")
        if mode == "reply", !askedSomething, let fu = followups, let idx = replies.firstIndex(of: said) {
            if let all = try? await fu.value, idx < all.count { questions = Array(all[idx].prefix(settings.replyCount)) }
        }
        followups = nil
        replies = []; mode = "reply"
        show(lang.t("listening"))
        guard !questions.isEmpty else { return }
        // usually the other person goes on talking – offer questions only if it goes quiet
        let since = Date()
        try? await Task.sleep(for: .seconds(4))
        guard running, !paused, lastActivityAt < since, turnOrig.isEmpty, replies.isEmpty, saying == nil else { return }
        dlog("quiet after the answer → questions to ask")
        replies = questions; mode = "ask"
        showReplies()
    }

    /// All suggestions on one screen: "<sign> meaning: pronunciation" per line.
    /// If it would not fit on 5 lines, drop the header, then the meanings.
    private func renderAll() -> String {
        let signs = ["yes": "+", "no": "-", "question": "?", "other": "•", "ask": "?", "say": ">"]
        let width = settings.charsPerLine
        let maxLines = G1Protocol.linesPerScreen
        var header: String? = nil
        if mode == "ask" { header = "\(lang.t("ask")):" }
        else if mode == "reply", !lastTurnText.isEmpty { header = "» " + Self.ending(lastTurnText, max: 34) }
        let rows = replies.map { r -> String in
            let sign = signs[mode == "ask" ? "ask" : r.kind] ?? "*"
            let say = r.pron.isEmpty ? r.text : r.pron
            return r.meaning.isEmpty ? "\(sign) \(say)" : "\(sign) \(r.meaning): \(say)"
        }
        // The meaning must always stay – without it the user can't pick. Only 5 lines of text fit,
        // so drop the header, then the last reply, and as a last resort shorten the pronunciation.
        for count in Array(Set([rows.count, min(rows.count, 2)])).sorted(by: >) {
            for top in [true, false] {
                var lines = Array(rows.prefix(count))
                if top, let h = header { lines.insert(h, at: 0) }
                let text = lines.joined(separator: "\n")
                if G1Protocol.fits(text, width: width) { return text }
            }
        }
        let count = min(rows.count, 2)
        guard count > 0 else { return header ?? "" }
        let room = header == nil || maxLines - 1 < count * 2 ? maxLines : maxLines - 1
        let per = max(1, room / count)
        var lines: [String] = room < maxLines ? [header!] : []
        for row in rows.prefix(count) {
            var w = G1Protocol.wrap(row, width: width)
            if w.count > per {
                w = Array(w.prefix(per))
                var last = w[per - 1]
                while !last.isEmpty, G1Protocol.wrap(last + "…", width: width).count > 1 { last.removeLast() }
                w[per - 1] = last + "…"
            }
            lines += w
        }
        return lines.joined(separator: "\n")
    }

    /// The end of a long text ("…what they asked last") – the question is usually at the end.
    static func ending(_ text: String, max: Int) -> String {
        guard text.count > max else { return text }
        var cut = String(text.suffix(max))
        if let space = cut.firstIndex(of: " ") { cut = String(cut[cut.index(after: space)...]) }
        return "…" + cut
    }

    /// Replies / questions: clear boxes in a picture (more room), or the text layout.
    private func showReplies(highlight: Reply? = nil) {
        applyStyle()
        let signs = ["yes": "+", "no": "-", "question": "?", "other": "•", "ask": "?", "say": ">"]
        if let r = highlight {
            // the reply being said, big
            let say = r.pron.isEmpty ? r.text : r.pron
            let meaning = r.meaning.isEmpty ? r.text : r.meaning
            let text = "> \(say)\n\(meaning)"
            guard settings.boxes else { show(text); return }
            let (bmp, preview) = G1Image.saying(meaning: meaning, say: say)
            dlog("SHOW saying " + short(say))
            saveTestScreen(text: text, image: preview)
            screen = text; screenImage = preview
            glasses.showImage(bmp, fallback: text)
            return
        }
        let text = renderAll()
        guard settings.boxes else { show(text); return }
        let header = mode == "ask" ? lang.t("ask") : mode == "say" ? lang.t("say") : Self.ending(lastTurnText, max: 120)
        let rows = replies.prefix(settings.replyCount).map { r -> G1Image.Row in
            let sign = signs[mode == "ask" ? "ask" : r.kind] ?? "•"
            let left = r.meaning.isEmpty ? "\(sign) \(r.text)" : "\(sign) \(r.meaning)"
            return G1Image.Row(left: left, right: r.pron.isEmpty ? r.text : r.pron)
        }
        let (bmp, preview) = G1Image.table(header: header, rows: Array(rows))
        dlog("SHOW table \(rows.count) " + short(header, 40))
        saveTestScreen(text: text, image: preview)
        screen = text
        screenImage = preview
        glasses.showImage(bmp, fallback: text)
    }

    // MARK: - Test conversation (scripted speech through the real pipeline – no microphone needed)

    @Published private(set) var testing = false
    private var testScreens = 0
    static let testDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("test-screens", isDirectory: true)

    private func saveTestScreen(text: String, image: UIImage?) {
        guard testing else { return }
        testScreens += 1
        let name = String(format: "%02d", testScreens)
        if let png = image?.pngData() {
            try? png.write(to: Self.testDir.appendingPathComponent("\(name).png"))
        } else {
            try? text.write(to: Self.testDir.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
        }
    }

    /// Words arrive one by one like the recogniser's partial results, then the sentence ends.
    private func hear(_ sentence: String, level: Float?) async {
        let words = sentence.split(separator: " ").map(String.init)
        var partial = ""
        for (i, w) in words.enumerated() {
            partial = partial.isEmpty ? w : partial + " " + w
            speechActivity()
            try? await Task.sleep(for: .milliseconds(280))
            if i == words.count / 2, words.count > 3 { onStable(partial, level: level) }
        }
        try? await Task.sleep(for: .milliseconds(350))
        onStable(sentence, level: level)
        try? await Task.sleep(for: .milliseconds(sentence.hasSuffix("?") || sentence.hasSuffix(".") ? 150 : 650))
        dlog("TEST heard: \(sentence)")
        onSentence(sentence, level: level)
    }

    private func waitFor(_ seconds: Double, _ condition: () -> Bool) async -> Double? {
        let t = Date()
        while Date().timeIntervalSince(t) < seconds {
            if condition() { return Date().timeIntervalSince(t) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    func runTestConversation() async {
        guard !testing else { return }
        if !running { await start() }
        guard running else { dlog("TEST: start failed – \(status)"); return }
        testing = true
        defer { testing = false }
        try? FileManager.default.removeItem(at: Self.testDir)
        try? FileManager.default.createDirectory(at: Self.testDir, withIntermediateDirectories: true)
        testScreens = 0
        newConversation()
        let them: Float? = nil
        let me: Float? = settings.ownVoiceLevel > 0 ? Float(settings.ownVoiceLevel * 1.6) : nil
        var fails: [String] = []
        func check(_ ok: Bool, _ what: String) {
            dlog(ok ? "TEST ✓ \(what)" : "TEST ✗ \(what)")
            if !ok { fails.append(what) }
        }
        func repliesShown(after t: Date) -> Bool { mode == "reply" && !replies.isEmpty && repliesShownAt > t }
        dlog("TEST ===== start (own voice \(me == nil ? "not learned" : "learned")) =====")

        // 1. a greeting
        var t = Date()
        await hear("Hola Tom, ¿cómo estás?", level: them)
        let end1 = Date()
        let r1 = await waitFor(12) { repliesShown(after: t) }
        check(r1 != nil, String(format: "1 replies to a greeting (%.1fs after they stopped)", Date().timeIntervalSince(end1)))
        dlog("TEST replies: " + replies.map { "\($0.kind): \($0.text) = \($0.meaning)" }.joined(separator: " | "))
        try? await Task.sleep(for: .seconds(2))

        // 2. the user reads the first reply in two parts
        if let pick = replies.first {
            let words = pick.text.split(separator: " ").map(String.init)
            let half = max(1, words.count / 2)
            t = Date()
            await hear(words.prefix(half).joined(separator: " "), level: me)
            try? await Task.sleep(for: .milliseconds(700))
            check(saying != nil || mode == "ask", "2a the chosen reply stays on screen while it is being said")
            check(turnOrig.isEmpty, "2b the user's own words are not translated")
            if words.count > half { await hear(words.suffix(from: half).joined(separator: " "), level: me) }
            let r2 = await waitFor(8) { self.saying == nil && (self.mode == "ask" || self.replies.isEmpty) }
            check(r2 != nil, "2c after the user finishes: questions to ask back (or 'you said')")
            check(Date().timeIntervalSince(t) >= 2.5, String(format: "2d the reply stayed readable (%.1fs)", Date().timeIntervalSince(t)))
        }
        try? await Task.sleep(for: .seconds(2))

        // 3. several sentences / two questions in one turn
        t = Date()
        await hear("Yo estoy bien.", level: them)
        try? await Task.sleep(for: .milliseconds(500))
        await hear("¿Quieres venir a tomar una cerveza con nosotros?", level: them)
        try? await Task.sleep(for: .milliseconds(900))
        await hear("¿Hasta qué hora trabajas hoy?", level: them)
        let end3 = Date()
        let r3 = await waitFor(12) { repliesShown(after: end3.addingTimeInterval(-0.01)) }
        check(r3 != nil, String(format: "3a replies after two questions (%.1fs after they stopped)", Date().timeIntervalSince(end3)))
        check(repliesTurn.contains("cerveza") && repliesTurn.contains("trabajas"), "3b the replies answer the whole turn (beer + work)")
        dlog("TEST replies: " + replies.map { "\($0.kind): \($0.text) = \($0.meaning)" }.joined(separator: " | "))
        try? await Task.sleep(for: .seconds(2))

        // 4. the user reads the second reply in one go
        if replies.count > 1 {
            let pick = replies[1]
            await hear(pick.text, level: me)
            let r4 = await waitFor(8) { self.saying == nil && (self.mode == "ask" || self.replies.isEmpty) }
            check(r4 != nil, "4 the second reply was recognised as said")
        }
        try? await Task.sleep(for: .seconds(2))

        // 5. a mumble – nothing should change
        let before = screen
        await hear("eh", level: them)
        try? await Task.sleep(for: .seconds(2.5))
        check(turnOrig.isEmpty && screen == before, "5 a mumble is ignored")

        // 6. the other person goes on, then says goodbye
        t = Date()
        await hear("Vale, no pasa nada. Otro día entonces.", level: them)
        try? await Task.sleep(for: .milliseconds(600))
        await hear("¡Que te vaya bien, Tom!", level: them)
        let end6 = Date()
        let r6 = await waitFor(12) { repliesShown(after: end6.addingTimeInterval(-0.01)) }
        check(r6 != nil, String(format: "6 replies to a goodbye (%.1fs after they stopped)", Date().timeIntervalSince(end6)))
        dlog("TEST replies: " + replies.map { "\($0.kind): \($0.text) = \($0.meaning)" }.joined(separator: " | "))

        dlog("TEST ===== done: \(fails.isEmpty ? "all OK" : "\(fails.count) failed: " + fails.joined(separator: "; ")) – \(testScreens) screens saved =====")
        status = fails.isEmpty ? "Test OK" : "Test: \(fails.count) problem(s) – see Log"
    }

    // MARK: - "Could you repeat that more slowly?"

    private var repeatKey: String { "repeat.\(convLang).\(settings.nativeLanguage)" }
    private var repeatTask: Task<Reply?, Never>?

    /// Prepared once per language pair (and remembered), so a tap shows it at once.
    private func repeatPhrase() async -> Reply? {
        if let d = UserDefaults.standard.dictionary(forKey: repeatKey) as? [String: String],
           let text = d["text"], !text.isEmpty {
            return Reply(kind: "say", text: text, pron: d["pron"] ?? "", meaning: d["meaning"] ?? "")
        }
        if repeatTask == nil {
            let interp = interpreter, l = convLang, key = repeatKey
            repeatTask = Task {
                guard let r = try? await interp.sayIt("Sorry, could you please repeat that more slowly?", lang: l, context: []) else { return nil }
                UserDefaults.standard.set(["text": r.text, "pron": r.pron, "meaning": r.meaning], forKey: key)
                return r
            }
        }
        let r = await repeatTask?.value
        repeatTask = nil
        return r
    }

    /// One tap: the polite "please repeat more slowly" big on the glasses, ready to be read out.
    func askToRepeat() async {
        guard running, !paused, !dictating else { return }
        guard let r = await repeatPhrase() else { return }
        dlog("REPEAT SLOWLY " + short(r.text))
        startNewTurn()                       // what they say next is the repeated turn
        cancelTurnTimer()
        followups?.cancel(); followups = nil
        replies = [r]; mode = "say"
        showReplies(highlight: r)
    }

    // MARK: - Say it in my language

    /// Hold (left TouchBar or the button in the app): the user speaks in their own language.
    func startSay() {
        guard running, !paused, !dictating else { return }
        dictating = true
        cancelTurnTimer()
        listener.beginDictation(localeID: Lang.speechLocale(settings.nativeLanguage))
        show("\(lang.t("say")):\n\(lang.t("speak"))")
    }

    func stopSay() {
        guard dictating else { return }
        dictating = false
        listener.endDictation()
    }

    private func sayIt(_ text: String) async {
        show("\(lang.t("say")): \(text)\n…")
        do {
            let r = try await interpreter.sayIt(text, lang: convLang, context: history, background: background)
            replies = [r]; mode = "say"
            followups?.cancel(); followups = nil
            gist = ""
            showReplies()
        } catch {
            status = error.localizedDescription
        }
    }

    // MARK: - Optional TouchBar

    private func onEvent(_ ev: G1Protocol.Event, side: String) {
        switch ev {
        case .tripleTap: togglePause()
        case .doubleTap:
            if !replies.isEmpty {
                replies = []
                show(lang.t("listening"))
            } else {
                newConversation()
                show("\(lang.t("new"))\n\(lang.t("listening"))")
            }
        case .longPress where side == "L":
            startSay()
        case .longPressRelease:
            stopSay()
        case .singleTap:
            Task { await askToRepeat() }
        case .headUp:
            if !replies.isEmpty { showingTranslation = false; showReplies() }
        default: break
        }
    }
}
