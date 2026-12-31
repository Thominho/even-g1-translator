import XCTest
@testable import G1Translator

/// The whole flow on made-up speech and answers (Demo.transport).
@MainActor
final class ConversationTests: XCTestCase {
    private var settings: Settings!
    private var glasses: G1Glasses!
    private var engine: TranslatorEngine!
    private let first = Demo.sentences[0]

    override func setUp() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Simulator only – it changes the settings and deletes saved conversations.")
        #endif
        settings = Settings()
        settings.demo = true
        settings.nativeLanguage = "cs"; settings.speechLocale = "es-ES"
        settings.goal = ""; settings.boxes = true; settings.replies = true; settings.replyCount = 3
        settings.ownVoiceLevel = 0; settings.turnEnd = 0.8
        LLMClient.setTransport(Demo.transport)
        glasses = G1Glasses()
        engine = TranslatorEngine(settings: settings, glasses: glasses)
        engine.deleteSavedConversations()
        await engine.start()
        XCTAssertTrue(engine.running)
    }

    override func tearDown() async throws {
        engine?.stop()
        LLMClient.setTransport(nil)
        settings?.goal = ""
    }

    private func hear(_ text: String) { engine.listener.onSentence?(text, nil) }

    private func wait(_ what: String, _ seconds: Double = 5, _ ok: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if ok() { return }; try? await Task.sleep(for: .milliseconds(30)) }
        XCTFail("not in time: \(what)")
    }

    func testTranslatesAndSuggestsReplies() async {
        hear(first.text)
        await wait("translation") { self.engine.transcript.last?.translation == self.first.translation }
        await wait("replies") { self.engine.replies.count == 3 }
        XCTAssertEqual(engine.replies[0].meaning, "Ano, jedno pivo, prosím")
        XCTAssertNotNil(engine.screenImage)
    }

    func testReadingAReplyAloudIsNotTranslated() async {
        hear(first.text)
        await wait("replies") { !self.engine.replies.isEmpty }
        hear(engine.replies[0].text)
        await wait("said") { self.engine.transcript.last?.mine == true }
        XCTAssertEqual(engine.transcript.count, 2)
    }

    func testSuggestionTappedOnThePhoneIsShownBig() async {
        hear(first.text)
        await wait("replies") { !self.engine.replies.isEmpty }
        let r = engine.replies[2]
        engine.pick(r)
        XCTAssertTrue(engine.screen.hasPrefix("> "))
        hear(r.text)
        await wait("said") { self.engine.transcript.last?.mine == true && self.engine.transcript.last?.text == r.text }
    }

    /// With a goal, "what you can say" is on the glasses before anybody speaks – reading it out must be recognised.
    func testFirstSentenceCanBeASuggestion() async {
        settings.goal = "stůl pro dva"
        engine.goalChanged()
        await wait("openers") { self.engine.mode == "next" && !self.engine.replies.isEmpty }
        let r = engine.replies[0]
        hear(r.text)
        await wait("said") { self.engine.transcript.last?.mine == true }
        XCTAssertEqual(engine.transcript.count, 1)
    }

    func testScreenClosedByTheGlassesKeepsTheConversation() async {
        hear(first.text)
        await wait("replies") { !self.engine.replies.isEmpty }
        glasses.onEvent?(.takenOff, "R")
        for _ in 0..<3 { glasses.onEvent?(.closed, "R"); try? await Task.sleep(for: .milliseconds(600)) }
        try? await Task.sleep(for: .seconds(1.3))
        XCTAssertFalse(engine.replies.isEmpty)
        XCTAssertEqual(engine.transcript.count, 1)
        // on again → a real double tap hides the suggestions, but not what was said
        glasses.onEvent?(.putOn, "R")
        try? await Task.sleep(for: .seconds(1.6))
        glasses.onEvent?(.closed, "R")
        await wait("hidden") { self.engine.replies.isEmpty }
        XCTAssertEqual(engine.transcript.count, 1)
    }

    func testFailedTranslationIsNotSilent() async {
        LLMClient.setTransport { _ in throw URLError(.notConnectedToInternet) }
        hear("¿Dónde está la estación de tren?")
        await wait("message") { !self.engine.status.isEmpty }
        XCTAssertTrue(engine.screen.contains("NEPŘELOŽENO"))
        XCTAssertTrue(engine.screen.contains("estación"))
        XCTAssertEqual(engine.transcript.last?.translation, "")
        // the connection is back → everything goes on
        LLMClient.setTransport(Demo.transport)
        hear(first.text)
        await wait("replies") { !self.engine.replies.isEmpty }
        XCTAssertEqual(engine.status, "")
    }

    func testNothingArrivesAfterStopOrPause() async {
        hear(first.text)
        engine.togglePause()
        try? await Task.sleep(for: .seconds(1.8))
        XCTAssertTrue(engine.paused)
        XCTAssertTrue(engine.replies.isEmpty)
        XCTAssertEqual(engine.screen, "Pauza")
        engine.togglePause()
        hear(first.text)
        engine.stop()
        try? await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(engine.screen, "")
        XCTAssertTrue(engine.replies.isEmpty)
        XCTAssertFalse(engine.dictating)
    }

    func testOldAnswersDontReachANewConversation() async {
        hear(first.text)
        engine.restartConversation()
        try? await Task.sleep(for: .seconds(1.8))
        XCTAssertTrue(engine.transcript.isEmpty)
        XCTAssertTrue(engine.replies.isEmpty)
    }

    func testDictationEndsWithStopAndPause() async {
        engine.startSay()
        XCTAssertTrue(engine.dictating)
        engine.togglePause()
        XCTAssertFalse(engine.dictating)
        engine.togglePause()
        engine.startSay(); engine.stopSay(); engine.startSay()          // quickly pressed again
        XCTAssertTrue(engine.dictating)
        engine.stop()
        XCTAssertFalse(engine.dictating)
    }

    func testTripleTapPausesAndGoesOn() {
        glasses.onEvent?(.silentOn, "L"); glasses.onEvent?(.silentOn, "R")     // both temples report it
        XCTAssertTrue(engine.paused)
        glasses.onEvent?(.silentOff, "L"); glasses.onEvent?(.silentOff, "R")
        XCTAssertFalse(engine.paused)
    }

    func testLogIsNotSavedUnlessAsked() {
        settings.keepLog = false
        DebugLog.shared.deleteAll()
        dlog("secret")
        XCTAssertFalse(FileManager.default.fileExists(atPath: DebugLog.fileURL.path))
        settings.keepLog = true
        dlog("kept")
        XCTAssertTrue(DebugLog.shared.recentText().contains("kept"))
        settings.keepLog = false
        DebugLog.shared.deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: DebugLog.fileURL.path))
    }
}
