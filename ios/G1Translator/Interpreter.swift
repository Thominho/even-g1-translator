import Foundation
import os

/// Reply suggestions + a few words on what they answer.
struct ReplySet: Codable {
    var gist: String
    var items: [Reply]
}

struct Reply: Equatable, Codable {
    var kind: String      // "yes" | "no" | "question" | "ask"
    var text: String      // in the speaker's language
    var pron: String      // pronunciation spelled for the native language
    var meaning: String   // meaning in the native language
}

/// Calls the Anthropic Messages API.
struct LLMClient {
    var apiKey: String
    var model: String

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// Conversations are never cached on disk (ephemeral session).
    private static let session = URLSession(configuration: .ephemeral)
    private static let liveTransport: Transport = { try await session.data(for: $0) }
    private static let transport = OSAllocatedUnfairLock<Transport>(initialState: liveTransport)

    /// Replaces the network in tests (nil = the real API).
    static func setTransport(_ t: Transport?) { transport.withLock { $0 = t ?? liveTransport } }

    /// Models that refuse `thinking: disabled` (they always think) – learnt at runtime and remembered,
    /// so the first sentence of the next conversation doesn't pay for finding out again.
    private static let thinkingKey = "alwaysThinkingModels"
    private static func alwaysThinks(_ model: String) -> Bool {
        UserDefaults.standard.stringArray(forKey: thinkingKey)?.contains(model) ?? false
    }
    private static func rememberThinks(_ model: String) {
        let known = UserDefaults.standard.stringArray(forKey: thinkingKey) ?? []
        if !known.contains(model) { UserDefaults.standard.set(Array((known + [model]).suffix(20)), forKey: thinkingKey) }
    }

    func chat(system: String, user: String, maxTokens: Int = 400) async throws -> String {
        guard !apiKey.isEmpty, !model.isEmpty else { throw LLMError.notConfigured }
        // Newer models think by default; thinking tokens count against max_tokens and add seconds.
        // Short live replies don't need it → switch it off, or keep it short where the model always thinks.
        let thinkingOff = !Self.alwaysThinks(model)
        var body: [String: Any] = [
            "model": model, "system": system,
            "max_tokens": thinkingOff ? maxTokens : max(maxTokens * 4, 4000),
            "messages": [["role": "user", "content": user]],
        ]
        if thinkingOff { body["thinking"] = ["type": "disabled"] } else { body["output_config"] = ["effort": "low"] }

        var req = Self.request("messages", apiKey: apiKey, timeout: thinkingOff ? 15 : 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let json: [String: Any]
        do {
            json = try await Self.send(req)
        } catch LLMError.api(let status, let msg) where thinkingOff && status == 400 && msg.lowercased().contains("thinking") {
            Self.rememberThinks(model)                      // this model can't switch thinking off
            return try await chat(system: system, user: user, maxTokens: maxTokens)
        }
        // a declined request is a normal answer without usable text – it must not look like silence
        if json["stop_reason"] as? String == "refusal" { throw LLMError.refused }
        // read text blocks by type (thinking blocks may come first)
        let blocks = json["content"] as? [[String: Any]] ?? []
        let text = blocks.filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            await dlog("API: no text, stop_reason \(json["stop_reason"] as? String ?? "?")")
        }
        return text
    }

    private static func request(_ path: String, apiKey: String, timeout: TimeInterval) -> URLRequest {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/\(path)")!)
        req.timeoutInterval = timeout
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        return req
    }

    /// Waits before the 2nd and 3rd try – a live conversation can't wait any longer.
    private static let retryDelays: [Double] = [0.4, 1.2]
    private static let longestRetryAfter = 3.0

    /// Sends the request; a busy service or a dropped connection gets another try.
    private static func send(_ req: URLRequest) async throws -> [String: Any] {
        let go = transport.withLock { $0 }
        for attempt in 0... {
            var delay = attempt < retryDelays.count ? retryDelays[attempt] : nil
            let failure: LLMError
            do {
                let (data, resp) = try await go(req)
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let http = resp as? HTTPURLResponse
                let status = http?.statusCode ?? 0
                if status == 200, let json { return json }
                failure = LLMError(status: status, message: (json?["error"] as? [String: Any])?["message"] as? String)
                if failure != .busy { delay = nil }
                if let wait = http?.value(forHTTPHeaderField: "retry-after").flatMap(Double.init), let d = delay {
                    delay = wait > longestRetryAfter ? nil : max(d, wait)
                }
            } catch let e as URLError {
                if e.code == .cancelled { throw CancellationError() }
                failure = .offline
                // a connection lost mid-way usually works at once the next time; no signal at all doesn't
                if ![.networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed].contains(e.code) { delay = nil }
            }
            guard let delay else { throw failure }
            await dlog("API \(failure) – trying again")
            try await Task.sleep(for: .seconds(delay))
        }
        throw LLMError.busy          // not reached
    }

    struct Model: Identifiable, Hashable {
        let id: String
        let name: String
    }

    /// Models available for this API key, newest first (GET /v1/models).
    static func listModels(apiKey: String) async throws -> [Model] {
        guard !apiKey.isEmpty else { throw LLMError.notConfigured }
        let json = try await send(request("models?limit=100", apiKey: apiKey, timeout: 15))
        let items = json["data"] as? [[String: Any]] ?? []
        return items.compactMap { d in
            guard let id = d["id"] as? String else { return nil }
            return Model(id: id, name: (d["display_name"] as? String) ?? id)
        }
    }

    /// Default: the newest fast, low-cost model (Haiku family), otherwise the newest model.
    static func defaultModel(in models: [Model]) -> Model? {
        models.first { $0.id.lowercased().contains("haiku") } ?? models.first
    }

    /// What went wrong, in words the user can act on (the texts are keys in UIStrings).
    enum LLMError: LocalizedError, Equatable {
        case notConfigured, invalidKey, noCredit, busy, offline, refused, unknownModel, unreadable
        case api(Int, String)

        init(status: Int, message: String?) {
            let msg = message ?? "HTTP \(status)"
            switch status {
            case 401: self = .invalidKey
            case 402: self = .noCredit
            case 400, 403: self = msg.lowercased().contains("credit balance") ? .noCredit : .api(status, msg)
            case 404: self = .unknownModel
            case 408, 409, 429, 500...599: self = .busy
            default: self = .api(status, msg)
            }
        }

        var errorDescription: String? {
            switch self {
            case .notConfigured: return "Add your API key and model in Settings."
            case .invalidKey: return "The API key isn't valid – check it in Settings."
            case .noCredit: return "Your API credit has run out – top it up with your API provider."
            case .busy: return "The translation service is busy – try again in a moment."
            case .offline: return "No connection to the translation service – check the internet."
            case .refused: return "The model declined to translate this sentence."
            case .unknownModel: return "This model isn't available – choose another one in Settings."
            case .unreadable: return "Could not translate – try it again."
            case .api(_, let m): return m
            }
        }
    }
}

/// Prompts for translation, reply suggestions and follow-up questions.
struct Interpreter {
    var llm: LLMClient
    var native: String          // English name, e.g. "Czech"

    /// Returns the translation, nil for noise, "#1"…"#3" when it's the user reading a suggestion,
    /// "=" when it's the user speaking their own language (misheard as the conversation language).
    func translate(_ text: String, lang: String, context: [String], background: String = "",
                   suggestions: [String] = []) async throws -> String? {
        let system = """
        You translate live speech into \(native) for subtitles in smart glasses. Return ONLY the \
        \(native) translation – natural, concise, no quotes, no comments.
        The text comes from automatic speech recognition: words can be misheard, split or missing \
        punctuation, and a sentence may continue the previous one. Use the background and the \
        earlier sentences to work out what the person really means (topic, names, places, numbers, \
        regional words and slang) and translate that meaning. If it is clearly not \(lang) speech \
        or is meaningless noise, return exactly: -
        """
        var user = background.isEmpty ? "" : "Background:\n\(background)\n\n"
        if !context.isEmpty {
            user += "Earlier sentences (context only, do not translate):\n" + context.suffix(8).joined(separator: "\n") + "\n\n"
        }
        if !suggestions.isEmpty {
            user += """
            The user (who doesn't speak \(lang)) has these suggested sentences on their screen and may \
            be reading one aloud with a strong accent:
            \(suggestions.prefix(3).enumerated().map { "#\($0.offset + 1) \($0.element)" }.joined(separator: "\n"))
            Only if the text below is clearly one of them (the same sentence or its start – most of the \
            words match, just misheard), return exactly #1, #2 or #3 instead of a translation. \
            When in doubt, translate it.


            """
        }
        user += "Language: \(lang)\nTranslate into \(native):\n\(text)"
        let out = try await llm.chat(system: system, user: user, maxTokens: 300)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"„“ \n"))
        return out == "-" || out.isEmpty ? nil : out
    }

    func replies(turn: String, lang: String, context: [String], background: String = "",
                 translated: String = "", style: String = "") async throws -> ReplySet {
        let system = """
        You help a native \(native) speaker who does not speak \(lang) hold a real, natural \
        conversation in \(lang) through smart glasses. You get what the other person just said \
        (from speech recognition – it may contain misheard words – plus a \(native) translation) \
        and the conversation so far. Suggest the 3 things the user would most likely really want to \
        say next – exactly what a normal person in this conversation would answer: direct, relevant, \
        friendly, everyday spoken \(lang).
        Rules:
        - Respond to what was actually said: answer their question(s), react to what they told you, \
          return a greeting with a greeting, thank for an offer, etc. Never an option that doesn't fit.
        - The 3 options must be clearly different – usually one positive / agreeing, one negative / \
          declining or a different answer, and one that asks something back to keep the conversation \
          going. Label each with "kind": "yes", "no", "question" or "other".
        - If they asked several things, each option answers all of them (e.g. "Gladly! I finish at five.").
        - If what they said makes no sense, one option politely asks them to repeat slowly.
        - Use what is known about the user (background and the user's earlier "Me:" lines). Never \
          invent personal facts (names, times, numbers, plans): prefer replies that don't need them, and \
          if one does, put a short placeholder in square brackets in \(native) the user fills in, e.g. \
          "Termino a las [čas]" (keep it in text, pron and meaning).
        - If the background gives the user's goal, steer towards it when it fits – one option should \
          move the conversation a step closer to it.
        - Think of the typical course of this kind of conversation (e.g. hotel check-in: greeting → \
          booking → name → passport → payment → wifi, breakfast; restaurant: table → order → bill), \
          know which stage you are at and fit the replies to it.
        - Max 8 words each, simple words, natural word order – how people really talk.
        - Sound like a friendly person, not a textbook or a phrasebook: casual everyday words, warm \
          and relaxed; match the other person's tone, and address them the way they address the user \
          (e.g. tú/usted). No stiff formulas.
        For each add a pronunciation guide written with \(native) spelling conventions, so a \(native) \
        speaker reading it naturally sounds right, and its meaning in \(native). \
        The pronunciation guide respells exactly the words of "text", one by one – it never translates a word or swaps it for a \(native) word.
        The "meaning" must sound like a native \(native) speaker would naturally say the same thing in \
        this situation – idiomatic and correct, never a word-for-word calque (e.g. Spanish \
        "¿Qué tal el día?" is "How's your day going?", not "How is the day?"). Up to 6 words, no full stop.
        Return ONLY JSON: {"replies": [{"kind": "yes", "text": "...", "pron": "...", "meaning": "..."}, ...]}
        """
        var user = background.isEmpty ? "" : "Background:\n\(background)\n\n"
        if !context.isEmpty { user += "Conversation so far:\n" + context.suffix(8).joined(separator: "\n") + "\n\n" }
        user += "They just said:\n\(turn)"
        if !translated.isEmpty { user += "\n\nIn \(native):\n\(translated)" }
        if !style.isEmpty { user += "\n\n\(style)" }
        let raw = try await llm.chat(system: system, user: user, maxTokens: 900)
        let parsed = Self.parse(raw)
        let items = Self.items(parsed, key: "replies")
        let kinds = ["yes", "no", "question", "other"]
        let out: [Reply] = items.prefix(3).enumerated().compactMap { i, d in
            guard let r = Self.reply(d, kind: nil) else { return nil }
            let fixed = respell(r, lang: lang)
            return kinds.contains(r.kind) ? fixed : Reply(kind: kinds[min(i, 2)], text: fixed.text, pron: fixed.pron, meaning: fixed.meaning)
        }
        if out.isEmpty {
            let flat = raw.replacingOccurrences(of: "\n", with: "⏎")
            await dlog("REPLIES RAW len \(raw.count) START: " + String(flat.prefix(160)))
            await dlog("REPLIES RAW END: " + String(flat.suffix(160)))
        }
        let gist = ((parsed as? [String: Any])?["gist"] as? String ?? "")
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        return ReplySet(gist: gist, items: out)
    }

    func followups(turn: String, lang: String, context: [String], replies: [Reply], background: String = "") async throws -> [[Reply]] {
        let system = """
        The user is a native \(native) speaker talking with someone in \(lang), which the user does \
        not speak. The other person just said something and the user will answer with ONE of the \
        replies listed below. For EACH reply, suggest 3 short follow-up questions IN \(lang) the \
        user can ask right after answering, to keep the conversation going:
        1. if the other person asked the user a question, ask the same question back (e.g. 'And \
        you?'); otherwise a natural reaction question,
        2.–3. other sensible, friendly questions on the topic.
        Each max 5 words, simple vocabulary, with a pronunciation guide in \(native) spelling \
        conventions and the meaning in \(native) (they must fit on a tiny display). \
        The pronunciation guide respells exactly the words of "text", one by one – it never translates a word or swaps it for a \(native) word.
        Questions must be natural and make sense in this conversation – what a friendly person \
        would really ask next.
        Perspective: these are questions the USER asks the OTHER person – about the other person, \
        their plans, opinions or the topic. Never a question the other person would ask the user, \
        never about what the user just said about themselves (if the user says "I'm tired", do NOT \
        suggest "Why are you tired?"; suggest e.g. "And you?" or "What are you doing later?"). \
        Don't repeat a question the user has just asked.
        If the background gives the user's goal, at least one question moves towards it. Fit the \
        typical course of this kind of conversation (where you are now, what naturally comes next).
        The "meaning" must sound like a native \(native) speaker would naturally say the same thing in this situation – idiomatic and correct, never a word-for-word calque (e.g. Spanish "¿Qué tal el día?" is "How's your day going?", not "How is the day?"). Short (up to 5 words), no full stop at the end.
        Return ONLY JSON: {"followups": [[{"text": "...", "pron": "...", "meaning": "..."}, ...3 items], ...one list per reply, in the same order]}
        """
        var user = background.isEmpty ? "" : "Background:\n\(background)\n\n"
        if !context.isEmpty { user += "Conversation so far:\n" + context.suffix(8).joined(separator: "\n") + "\n\n" }
        user += "They just said:\n\(turn)\n\nThe user's possible replies:\n"
        user += replies.enumerated().map { "\($0.offset + 1). \($0.element.text)" }.joined(separator: "\n")
        let raw = try await llm.chat(system: system, user: user, maxTokens: 1200)
        let parsed = Self.parse(raw)
        var groups: [[[String: Any]]] = []
        if let d = parsed as? [String: Any], let g = d["followups"] as? [[[String: Any]]] { groups = g }
        else if let g = parsed as? [[[String: Any]]] { groups = g }
        else if let d = parsed as? [String: Any], let g = d["followups"] as? [[String: Any]] {
            groups = g.map { Self.items($0, key: "questions") }       // [{"questions": [...]}, ...]
        }
        if groups.isEmpty { await dlog("FOLLOWUPS RAW: " + String(raw.prefix(200)).replacingOccurrences(of: "\n", with: " ")) }
        var out = groups.prefix(replies.count).map { $0.prefix(3).compactMap { Self.reply($0, kind: "ask").map { respell($0, lang: lang) } } }
        while out.count < replies.count { out.append([]) }
        return out
    }

    /// A short running summary of the conversation – gives every translation the bigger picture –
    /// plus lasting facts the user said about themselves (remembered for next time).
    func summarize(previous: String, recent: [String]) async throws -> (summary: String, facts: [String]) {
        let system = """
        You keep a running summary of a live conversation for a translator. In at most 2 short \
        sentences in English, state the setting, who the other person is (role, name if said), the \
        topic, the stage of the conversation and what naturally comes next, and facts that matter \
        later (names, places, numbers, prices, what was agreed).
        Also list lasting facts the user ("Me:" lines only) stated about themselves – name, where they \
        are from, job, family, languages. Not plans for today, not what the other person said, no \
        guesses, nothing in [brackets]. Short English phrases, [] if none.
        Return ONLY JSON: {"summary": "...", "user_facts": ["..."]}
        """
        var user = previous.isEmpty ? "" : "Previous summary:\n\(previous)\n\n"
        user += "Latest lines (They = the other person, Me = the user):\n" + recent.joined(separator: "\n")
        let raw = try await llm.chat(system: system, user: user, maxTokens: 260)
        guard let d = Self.parse(raw) as? [String: Any] else { return (raw, []) }      // plain text: just the summary
        let facts = (d["user_facts"] as? [Any] ?? []).compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.contains("[") }
        return ((d["summary"] as? String) ?? "", facts)
    }

    /// The user has a goal and the conversation hasn't started (or stalled): what they can say now.
    func nextSteps(lang: String, context: [String], background: String) async throws -> [Reply] {
        let system = """
        The user is a native \(native) speaker talking with someone in \(lang), which the user does \
        not speak. The background gives the user's goal. Suggest the 3 short things the user could say \
        NOW to start or move the conversation towards that goal – natural, friendly everyday spoken \
        \(lang), max 8 words each, clearly different (e.g. greeting + the request, a direct request, a \
        question). Fit the typical course of this kind of conversation and what has been said so far. \
        Never invent personal facts – use a placeholder in square brackets in \(native) instead.
        Add a pronunciation guide written with \(native) spelling conventions and the meaning in \
        \(native) (natural, idiomatic, up to 6 words, no full stop). The pronunciation guide respells \
        exactly the words of "text" – it never translates a word.
        Return ONLY JSON: {"replies": [{"text": "...", "pron": "...", "meaning": "..."}, ...]}
        """
        var user = "Background:\n\(background)\n\n"
        user += context.isEmpty ? "Nothing has been said yet." : "Conversation so far:\n" + context.suffix(8).joined(separator: "\n")
        let raw = try await llm.chat(system: system, user: user, maxTokens: 700)
        return Self.items(Self.parse(raw), key: "replies").prefix(3)
            .compactMap { Self.reply($0, kind: "next").map { respell($0, lang: lang) } }
    }

    /// The user said something in their own language → how to say it in the conversation language.
    func sayIt(_ text: String, lang: String, context: [String], background: String = "") async throws -> Reply {
        let system = """
        The user is a native \(native) speaker talking with someone in \(lang), which the user does \
        not speak. Translate what the user wants to say into natural, simple, polite spoken \(lang) \
        (short sentences, fitting the conversation). Add a pronunciation guide written with \(native) \
        spelling conventions so a \(native) speaker reading it naturally sounds right, and a very short \
        \(native) summary of the meaning (max 6 words, natural \(native), no full stop). \
        The pronunciation guide respells exactly the words of "text", one by one – it never translates a word or swaps it for a \(native) word.
        Return ONLY JSON: {"text": "...", "pron": "...", "meaning": "..."}
        """
        var user = background.isEmpty ? "" : "Background:\n\(background)\n\n"
        if !context.isEmpty { user += "Conversation so far:\n" + context.suffix(6).joined(separator: "\n") + "\n\n" }
        user += "The user wants to say:\n\(text)"
        let raw = try await llm.chat(system: system, user: user, maxTokens: 600)
        if let d = (Self.parse(raw) as? [String: Any]) ?? Self.items(Self.parse(raw), key: "").first,
           let r = Self.reply(d, kind: "say") { return respell(r, lang: lang) }
        await dlog("SAY RAW: " + String(raw.prefix(200)).replacingOccurrences(of: "\n", with: " "))
        throw LLMClient.LLMError.unreadable
    }

    /// Spanish is spelled regularly, so for Czech speakers the pronunciation is made by rules –
    /// the model sometimes slips a Czech word into it ("tu taky eres guapa").
    private func respell(_ r: Reply, lang: String) -> Reply {
        guard native == "Czech", lang.hasPrefix("Spanish"), !r.text.contains(where: \.isNumber) else { return r }
        return Reply(kind: r.kind, text: r.text, pron: Pronounce.spanishInCzech(r.text), meaning: r.meaning)
    }

    /// Lenient JSON: code fences, text around the JSON, trailing commas, a top-level array.
    static func parse(_ raw: String) -> Any? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: "```json", with: "").replacingOccurrences(of: "```", with: "")
        var candidates = [t]
        candidates += balancedBlocks(t)                     // each complete {...} / [...] on its own
        if let a = t.firstIndex(of: "{"), let b = t.lastIndex(of: "}"), a < b { candidates.append(String(t[a...b])) }
        if let a = t.firstIndex(of: "["), let b = t.lastIndex(of: "]"), a < b { candidates.append(String(t[a...b])) }
        for c in candidates {
            for text in [c, c.replacingOccurrences(of: #",\s*([}\]])"#, with: "$1", options: .regularExpression)] {
                if let data = text.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                   obj is [String: Any] || obj is [Any] {
                    return obj
                }
            }
        }
        return nil
    }

    /// Top-level balanced JSON blocks in the text (strings and escapes respected), largest first.
    static func balancedBlocks(_ t: String) -> [String] {
        var out: [String] = []
        let chars = Array(t)
        var i = 0
        while i < chars.count {
            guard chars[i] == "{" || chars[i] == "[" else { i += 1; continue }
            var depth = 0, inString = false, escaped = false, j = i
            var end: Int?
            while j < chars.count {
                let c = chars[j]
                if inString {
                    if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                } else if c == "\"" { inString = true }
                else if c == "{" || c == "[" { depth += 1 }
                else if c == "}" || c == "]" { depth -= 1; if depth == 0 { end = j; break } }
                j += 1
            }
            if let end { out.append(String(chars[i...end])); i = end + 1 } else { i += 1 }
        }
        return out.sorted { $0.count > $1.count }
    }

    /// The list of reply objects, whatever shape the model chose.
    static func items(_ any: Any?, key: String) -> [[String: Any]] {
        if let arr = any as? [[String: Any]] { return arr }
        guard let d = any as? [String: Any] else { return [] }
        if let arr = d[key] as? [[String: Any]] { return arr }
        for v in d.values { if let arr = v as? [[String: Any]], !arr.isEmpty { return arr } }
        // {"yes": {...}, "no": {...}, "question": {...}}
        let byKind: [[String: Any]] = ["yes", "no", "question"].compactMap { k in
            guard var x = d[k] as? [String: Any] else { return nil }
            if x["kind"] == nil { x["kind"] = k }
            return x
        }
        if !byKind.isEmpty { return byKind }
        return d["text"] != nil ? [d] : []
    }

    private static func reply(_ d: [String: Any], kind: String?) -> Reply? {
        let keys = ["text", "reply", "phrase", "answer", "question", "target", "translation"]
        guard let text = keys.lazy.compactMap({ d[$0] as? String }).first(where: { !$0.isEmpty }) else { return nil }
        let k = kind ?? ((d["kind"] as? String)?.lowercased() ?? "")
        return Reply(kind: k, text: text.trimmingCharacters(in: .whitespaces),
                     pron: ((d["pron"] ?? d["pronunciation"]) as? String ?? "").trimmingCharacters(in: .whitespaces),
                     meaning: ((d["meaning"] ?? d["translation_native"]) as? String ?? "")
                        .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".!。"))))
    }
}

/// 0…1 similarity of two sentences (normalized edit distance) – detects a suggestion read aloud.
func similarity(_ a: String, _ b: String) -> Double {
    func norm(_ s: String) -> [Character] {
        Array(s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber || $0 == " " }
            .trimmingCharacters(in: .whitespaces))
    }
    let x = norm(a), y = norm(b)
    if x.isEmpty || y.isEmpty { return 0 }
    var prev = Array(0...y.count)
    for i in 1...x.count {
        var cur = [i] + Array(repeating: 0, count: y.count)
        for j in 1...y.count {
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
        }
        prev = cur
    }
    return 1 - Double(prev[y.count]) / Double(max(x.count, y.count))
}

/// Spanish read with Czech spelling: "¿Quieres una cerveza?" → "kjeres una serbesa?"
enum Pronounce {
    static func spanishInCzech(_ text: String) -> String {
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "á", "é", "í", "ó", "ú", "ü"]
        let front: Set<Character> = ["e", "i", "é", "í"]
        let s = Array(text.lowercased().filter { $0 != "¿" && $0 != "¡" })
        func at(_ k: Int) -> Character? { k >= 0 && k < s.count ? s[k] : nil }
        func isFront(_ c: Character?) -> Bool { c.map { front.contains($0) } ?? false }
        var out = ""
        var i = 0
        while i < s.count {
            let c = s[i], n = at(i + 1), p = at(i - 1)
            var step = 1
            if c == "[" {                                    // a placeholder ("[čas]") stays as written
                let close = s[i...].firstIndex(of: "]") ?? s.count - 1
                out += String(s[i...close]); i = close + 1; continue
            }
            switch c {
            case "c":
                if n == "h" { out += "č"; step = 2 } else { out += isFront(n) ? "s" : "k" }
            case "q":
                out += "k"; if n == "u" { step = 2 }
            case "g":
                if n == "u", isFront(at(i + 2)) { out += "g"; step = 2 }        // guerra, guitarra
                else if n == "ü" { out += "gu"; step = 2 }                       // pingüino
                else { out += isFront(n) ? "ch" : "g" }                          // gente / gato
            case "j": out += "ch"
            case "h": break                                                      // silent
            case "l": if n == "l" { out += "j"; step = 2 } else { out += "l" }
            case "r": out += "r"; if n == "r" { step = 2 }
            case "z": out += "s"
            case "v": out += "b"
            case "ñ": out += "ň"
            case "x": out += "ks"
            case "w": out += "u"
            case "ü": out += "u"
            case "y": out += (p?.isLetter ?? false) || (n?.isLetter ?? false) ? "j" : "i"   // "y" alone = and
            case "i":
                // an unstressed i before another vowel glides: bien → bjen, gracias → grasjas
                if let n = n, vowels.contains(n), n != "i" { out += "j" } else { out += "i" }
            default: out.append(c)
            }
            i += step
        }
        out = out.trimmingCharacters(in: .whitespaces)
        while out.hasSuffix(".") { out.removeLast() }
        return out
    }
}
