import XCTest
@testable import G1Translator

/// The API client against made-up answers – no network, no key.
final class LLMClientTests: XCTestCase {
    private struct Answer { var status = 200; var json: [String: Any] = [:]; var headers: [String: String] = [:] }
    private actor Server {
        private var plan: [Result<(Data, URLResponse), Error>]
        private(set) var bodies: [Data] = []
        init(_ plan: [Result<(Data, URLResponse), Error>]) { self.plan = plan }
        func next(_ r: URLRequest) throws -> (Data, URLResponse) {
            bodies.append(r.httpBody ?? Data())
            return try (plan.count > 1 ? plan.removeFirst() : plan[0]).get()
        }
    }

    private let client = LLMClient(apiKey: "test", model: "test-model")
    override func setUp() { UserDefaults.standard.removeObject(forKey: "alwaysThinkingModels") }
    override func tearDown() { LLMClient.setTransport(nil); setUp() }

    private func ok(_ text: String, stop: String = "end_turn") -> Answer {
        Answer(json: ["stop_reason": stop, "content": [["type": "thinking", "thinking": ""], ["type": "text", "text": text]]])
    }
    private func fail(_ status: Int, _ message: String = "x", headers: [String: String] = [:]) -> Answer {
        Answer(status: status, json: ["error": ["message": message]], headers: headers)
    }
    private func serve(_ answers: [Answer], first: URLError? = nil) -> Server {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        var plan: [Result<(Data, URLResponse), Error>] = first.map { [.failure($0)] } ?? []
        plan += answers.map { a in
            .success((try! JSONSerialization.data(withJSONObject: a.json),
                      HTTPURLResponse(url: url, statusCode: a.status, httpVersion: nil, headerFields: a.headers)!))
        }
        let server = Server(plan)
        LLMClient.setTransport { try await server.next($0) }
        return server
    }
    private func error(_ answers: [Answer], first: URLError? = nil) async -> (LLMClient.LLMError?, Int) {
        let server = serve(answers, first: first)
        do { _ = try await client.chat(system: "s", user: "u"); return (nil, await server.bodies.count) }
        catch { return (error as? LLMClient.LLMError, await server.bodies.count) }
    }

    func testReadsTextAfterThinking() async throws {
        _ = serve([ok(" Ahoj ")])
        let text = try await client.chat(system: "s", user: "u")
        XCTAssertEqual(text, "Ahoj")
    }

    func testBusyServiceGetsAnotherTry() async throws {
        let server = serve([fail(529), ok("Ahoj")])
        let text = try await client.chat(system: "s", user: "u")
        XCTAssertEqual(text, "Ahoj")
        let n = await server.bodies.count
        XCTAssertEqual(n, 2)
    }

    func testDroppedConnectionGetsAnotherTry() async throws {
        _ = serve([ok("Ahoj")], first: URLError(.networkConnectionLost))
        let text = try await client.chat(system: "s", user: "u")
        XCTAssertEqual(text, "Ahoj")
    }

    func testGivesUpAfterThreeTries() async {
        let (e, n) = await error([fail(529)])
        XCTAssertEqual(e, .busy); XCTAssertEqual(n, 3)
    }

    func testLongRateLimitIsReportedAtOnce() async {
        let (e, n) = await error([fail(429, headers: ["retry-after": "40"])])
        XCTAssertEqual(e, .busy); XCTAssertEqual(n, 1)
    }

    func testErrorsTheUserCanFixAreNotRepeated() async {
        for (answer, expected) in [(fail(401), LLMClient.LLMError.invalidKey), (fail(404), .unknownModel), (fail(402), .noCredit),
                                   (fail(400, "Your credit balance is too low"), .noCredit), (ok("", stop: "refusal"), .refused)] {
            let (e, n) = await error([answer])
            XCTAssertEqual(e, expected); XCTAssertEqual(n, 1)
        }
        let (e, n) = await error([], first: URLError(.notConnectedToInternet))
        XCTAssertEqual(e, .offline); XCTAssertEqual(n, 1)
    }

    func testEveryErrorTextIsTranslated() {
        for e in [LLMClient.LLMError.notConfigured, .invalidKey, .noCredit, .busy, .offline, .refused, .unknownModel, .unreadable] {
            XCTAssertNotNil(UIStrings.table[e.localizedDescription], e.localizedDescription)
        }
    }

    /// A model that can't switch thinking off: asked again without it, and remembered.
    func testModelThatAlwaysThinks() async throws {
        let server = serve([fail(400, "thinking.type: disabled is not supported"), ok("Ahoj"), ok("Čau")])
        _ = try await client.chat(system: "s", user: "u", maxTokens: 300)
        _ = try await client.chat(system: "s", user: "u", maxTokens: 300)
        let bodies = await server.bodies.map { try! JSONSerialization.jsonObject(with: $0) as! [String: Any] }
        XCTAssertEqual(bodies.count, 3)
        XCTAssertNotNil(bodies[0]["thinking"])
        for b in bodies.dropFirst() {
            XCTAssertNil(b["thinking"])
            XCTAssertEqual((b["output_config"] as? [String: String])?["effort"], "low")
            XCTAssertEqual(b["max_tokens"] as? Int, 4000)
        }
    }
}
