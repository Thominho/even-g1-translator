#if DEBUG
import Foundation

/// The app with made-up speech and answers – to look at the screens and test the flow without glasses,
/// a microphone, an API key or a network. Debug builds only; start it with the launch argument `-demo`.
enum Demo {
    static let sentences: [(text: String, translation: String)] = [
        ("Buenas tardes, ¿tienen una reserva?", "Dobré odpoledne, máte rezervaci?"),
        ("Muy bien, una mesa para dos.", "Výborně, stůl pro dva."),
        ("¿Qué les gustaría tomar?", "Co byste si dali k pití?"),
    ]

    private static let replies = """
    {"replies": [{"kind": "yes", "text": "Sí, una cerveza, por favor", "pron": "sí, una serbesa, por fabor", "meaning": "Ano, jedno pivo, prosím"},
    {"kind": "no", "text": "Nada por ahora, gracias", "pron": "nada por aora, grasjas", "meaning": "Zatím nic, děkuju"},
    {"kind": "question", "text": "¿Qué nos recomienda?", "pron": "ke nos rekomjenda", "meaning": "Co nám doporučíte?"}]}
    """
    private static let questions = """
    {"followups": [[{"text": "¿Tienen comida típica?", "pron": "tjenen komida típika", "meaning": "Máte místní jídla?"}],
    [{"text": "¿Hasta qué hora abren?", "pron": "asta ke ora abren", "meaning": "Do kdy máte otevřeno?"}], []]}
    """

    /// Answers like the API would, depending on what is asked for.
    static let transport: LLMClient.Transport = { request in
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let system = body?["system"] as? String ?? ""
        let user = ((body?["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? ""
        try await Task.sleep(for: .milliseconds(150))
        let text: String
        if system.contains("subtitles") {
            let said = user.components(separatedBy: "\n").last ?? ""
            text = sentences.first { $0.text == said }?.translation ?? "-"
        } else if system.contains("\"followups\"") { text = questions }
        else if system.contains("\"user_facts\"") { text = #"{"summary": "In a restaurant.", "user_facts": []}"# }
        else if system.contains("\"replies\"") { text = replies }
        else { text = #"{"text": "¿Puede repetirlo más despacio, por favor?", "pron": "", "meaning": "Zopakujte to pomaleji, prosím"}"# }
        let json: [String: Any] = ["stop_reason": "end_turn", "content": [["type": "text", "text": text]], "data": []]
        return (try JSONSerialization.data(withJSONObject: json),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    @MainActor
    static func startIfAsked(settings: Settings, engine: TranslatorEngine) {
        guard ProcessInfo.processInfo.arguments.contains("-demo") else { return }
        settings.demo = true
        LLMClient.setTransport(transport)
        engine.glasses.pretendConnected()
        Task {
            await engine.start()
            for s in sentences {
                try? await Task.sleep(for: .seconds(1))
                engine.listener.onSentence?(s.text, nil)
            }
        }
    }
}
#endif
