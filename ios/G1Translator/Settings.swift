import Foundation
import Security
import Speech

/// User settings. The API key is stored in the Keychain, everything else in UserDefaults.
@MainActor
final class Settings: ObservableObject {
    private let d = UserDefaults.standard

    @Published var nativeLanguage: String { didSet { d.set(nativeLanguage, forKey: "native") } }
    @Published var speechLocale: String { didSet { d.set(speechLocale, forKey: "speechLocale") } }
    @Published var model: String { didSet { d.set(model, forKey: "model") } }
    @Published var replies: Bool { didSet { d.set(replies, forKey: "replies") } }
    @Published var followUps: Bool { didSet { d.set(followUps, forKey: "followUps") } }
    @Published var turnEnd: Double { didSet { d.set(turnEnd, forKey: "turnEnd") } }
    @Published var charsPerLine: Double { didSet { d.set(charsPerLine, forKey: "charsPerLine") } }
    @Published var appLanguage: String { didSet { d.set(appLanguage, forKey: "appLanguage") } }
    @Published var micMode: String { didSet { d.set(micMode, forKey: "micMode") } }   // auto | glasses | phone
    @Published var onlineRecognition: Bool { didSet { d.set(onlineRecognition, forKey: "onlineRecognition") } }
    @Published var apiKey: String { didSet { Keychain.save(apiKey, for: "apiKey") } }
    /// Where the conversation happens (e.g. "Paraguay") – local words and slang.
    @Published var country: String { didSet { d.set(country, forKey: "country") } }
    /// How many reply suggestions to show (2 = bigger text).
    @Published var replyCount: Int { didSet { d.set(replyCount, forKey: "replyCount") } }
    /// Picture text size (1 = normal) and bold text – for sharpness on the lenses.
    @Published var textScale: Double { didSet { d.set(textScale, forKey: "textScale") } }
    @Published var boldText: Bool { didSet { d.set(boldText, forKey: "boldText") } }
    /// Replies as boxes in a picture (more room) instead of plain text lines.
    @Published var boxes: Bool { didSet { d.set(boxes, forKey: "boxes") } }
    /// Who the user is / where – context for translations and replies.
    @Published var aboutMe: String { didSet { d.set(aboutMe, forKey: "aboutMe") } }
    /// The user's own voice on the glasses microphone (0 = not learned yet).
    @Published var ownVoiceLevel: Double { didSet { d.set(ownVoiceLevel, forKey: "ownVoiceLevel") } }
    /// What the user wants from this conversation – suggestions steer towards it.
    @Published var goal: String { didSet { d.set(goal, forKey: "goal") } }
    /// Lasting facts the user said about themselves in conversations (one per line, editable).
    @Published var learnedAboutMe: String { didSet { d.set(learnedAboutMe, forKey: "learnedAboutMe") } }
    /// iOS 26 on-device recognition (SpeechAnalyzer) when available, else the classic recognizer.
    @Published var newRecognizer: Bool { didSet { d.set(newRecognizer, forKey: "newRecognizer") } }
    /// Save the log (it contains what was said) to a file – off by default.
    @Published var keepLog: Bool { didSet { d.set(keepLog, forKey: DebugLog.keepKey); DebugLog.shared.keep(keepLog) } }
    /// Runs on made-up answers without a key or network (set by the demo in debug builds only).
    var demo = false
    var effectiveKey: String { demo ? "demo" : apiKey }
    var effectiveModel: String { demo ? "demo" : model }
    /// Which reply kinds the user picks and how long they are – suggestions adapt to it.
    private(set) var pickCounts: [String: Int] { didSet { d.set(pickCounts, forKey: "pickCounts") } }
    private(set) var pickWords: Double { didSet { d.set(pickWords, forKey: "pickWords") } }

    init() {
        let d = UserDefaults.standard
        let preferred = Locale.preferredLanguages.first.map { String($0.prefix(2)) } ?? "en"
        nativeLanguage = d.string(forKey: "native") ?? (Lang.supportedNative.contains(preferred) ? preferred : "en")
        speechLocale = d.string(forKey: "speechLocale") ?? "es-ES"
        model = d.string(forKey: "model") ?? ""
        replies = d.object(forKey: "replies") as? Bool ?? true
        followUps = d.object(forKey: "followUps") as? Bool ?? true
        turnEnd = d.object(forKey: "turnEnd") as? Double ?? 1.2
        charsPerLine = d.object(forKey: "charsPerLine") as? Double ?? 38
        micMode = d.string(forKey: "micMode") ?? "auto"
        onlineRecognition = d.object(forKey: "onlineRecognition") as? Bool ?? true
        appLanguage = d.string(forKey: "appLanguage") ?? "en"
        apiKey = Keychain.load("apiKey") ?? ""
        aboutMe = d.string(forKey: "aboutMe") ?? ""
        boxes = d.object(forKey: "boxes") as? Bool ?? true
        textScale = d.object(forKey: "textScale") as? Double ?? 1.0
        country = d.string(forKey: "country") ?? ""
        replyCount = d.object(forKey: "replyCount") as? Int ?? 3
        boldText = d.object(forKey: "boldText") as? Bool ?? true
        ownVoiceLevel = d.object(forKey: "ownVoiceLevel") as? Double ?? 0
        goal = d.string(forKey: "goal") ?? ""
        learnedAboutMe = d.string(forKey: "learnedAboutMe") ?? ""
        newRecognizer = d.object(forKey: "newRecognizer") as? Bool ?? true
        keepLog = d.bool(forKey: DebugLog.keepKey)
        pickCounts = d.dictionary(forKey: "pickCounts") as? [String: Int] ?? [:]
        pickWords = d.object(forKey: "pickWords") as? Double ?? 0
        if !apiKey.isEmpty { Keychain.save(apiKey, for: "apiKey") }     // keys from earlier versions: this device only
    }

    var totalPicks: Int { pickCounts.values.reduce(0, +) }

    func recordPick(kind: String, words: Int) {
        let n = totalPicks
        if ["yes", "no", "question", "other"].contains(kind) { pickCounts[kind, default: 0] += 1 }
        pickWords = n == 0 ? Double(words) : pickWords * 0.85 + Double(words) * 0.15
    }

    /// The kind the user clearly prefers (at least half of 10+ picks), if any.
    var favouriteKind: String? {
        let n = totalPicks
        guard n >= 10, let top = pickCounts.max(by: { $0.value < $1.value }), Double(top.value) >= Double(n) * 0.5 else { return nil }
        return top.key
    }

    /// Adds facts learned in a conversation (no duplicates, the newest 12 kept).
    func learn(_ facts: [String]) {
        var lines = learnedAboutMe.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let known = Set(lines.map { $0.lowercased() })
        let new = facts.filter { !known.contains($0.lowercased()) }
        guard !new.isEmpty else { return }
        lines += new
        learnedAboutMe = lines.suffix(12).joined(separator: "\n")
    }

    /// App interface text in the chosen app language (English by default).
    func t(_ key: String) -> String { UIStrings.t(key, appLanguage) }

    /// Name of a language / locale in the app language.
    func languageName(_ code: String) -> String {
        Locale(identifier: appLanguage).localizedString(forLanguageCode: code)?.capitalized(with: Locale(identifier: appLanguage)) ?? code
    }

    func localeName(_ id: String) -> String {
        Locale(identifier: appLanguage).localizedString(forIdentifier: id) ?? id
    }

    var mic: MicMode { MicMode(rawValue: micMode) ?? .auto }

    /// The conversation language as an ISO code, e.g. "es" from "es-ES".
    var conversationLanguage: String { String(speechLocale.prefix(2)) }

    var isConfigured: Bool { !effectiveKey.isEmpty && !effectiveModel.isEmpty }

    /// Locales the built-in speech recognizer supports, sorted by name.
    static var speechLocales: [String] {
        SFSpeechRecognizer.supportedLocales().map { $0.identifier.replacingOccurrences(of: "_", with: "-") }
            .sorted()
    }

    static func localeName(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }
}

enum Keychain {
    private static let service = "g1translator"

    /// Stays on this device: not in backups, not in iCloud. (Readable while locked – the app works in a pocket.)
    @discardableResult
    static func save(_ value: String, for key: String) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service, kSecAttrAccount as String: key]
        if value.isEmpty {
            let status = SecItemDelete(base as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let item: [String: Any] = [kSecValueData as String: Data(value.utf8),
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(base as CFDictionary, item as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(base.merging(item) { $1 } as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    static func load(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service, kSecAttrAccount as String: key,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
