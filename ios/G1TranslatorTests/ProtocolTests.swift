import XCTest
@testable import G1Translator

final class ProtocolTests: XCTestCase {
    private func text(_ packet: Data) -> String? { String(data: packet.dropFirst(9), encoding: .utf8) }

    func testPacketsNeverCutALetter() {
        // 2-byte letters at odd offsets: cutting after a fixed number of bytes would split one of them
        let line = "a" + String(repeating: "řčžš", count: 40)
        let packets = G1Protocol.textPackets(line, seq: 7)
        XCTAssertGreaterThan(packets.count, 1)
        XCTAssertEqual(packets.compactMap(text).joined(), line)
        for (i, p) in packets.enumerated() {
            XCTAssertLessThanOrEqual(p.count, 9 + G1Protocol.maxChunk)
            XCTAssertEqual([UInt8](p.prefix(4)), [0x4E, 7, UInt8(packets.count), UInt8(i)])
        }
    }

    func testLongTextIsShortenedFromTheStart() {
        let long = (1...200).map { "slovo\($0)" }.joined(separator: " ")
        let sent = G1Protocol.textPackets(long, seq: 1).compactMap(text).joined()
        XCTAssertLessThanOrEqual(sent.utf8.count, G1Protocol.maxTextBytes)
        XCTAssertTrue(sent.hasPrefix("…"))
        XCTAssertTrue(sent.hasSuffix("slovo200"))
    }

    func testEmptyTextIsStillOnePacket() {
        XCTAssertEqual(G1Protocol.textPackets("", seq: 1).count, 1)
    }

    func testServiceCommandsInSpeechAreHarmless() {
        XCTAssertEqual(G1Protocol.safe("a #1@ b #cmd@23 #CMD@"), "a # 1@ b # cmd@23 # CMD@")
        XCTAssertEqual(G1Protocol.safe("pokoj #12, #hashtag"), "pokoj #12, #hashtag")
        var pixels: [UInt8] = [0xFF, 0x23, 0x31, 0x40, 0xFF] + Array("#cmd@".utf8) + [0x23]
        G1Protocol.safe(pixels: &pixels)
        XCTAssertEqual(pixels[1], 0x27)
        XCTAssertEqual(pixels[5], 0x27)
    }

    func testOnlyG1NamesAreAccepted() {
        XCTAssertEqual(G1Protocol.parseName("Even G1_45_L_92333")?.channel, "45")
        XCTAssertEqual(G1Protocol.parseName("G1_45_R_92333")?.side, "R")
        XCTAssertNil(G1Protocol.parseName("Speaker_12_L_01"))
        XCTAssertNil(G1Protocol.parseName(nil))
    }

    func testSettingsOfTheGlasses() {
        XCTAssertEqual([UInt8](G1Protocol.position(height: 8, distance: 2, preview: true, seq: 5)), [0x26, 8, 0, 5, 2, 1, 0, 2])
        XCTAssertEqual([UInt8](G1Protocol.position(height: -3, distance: 99, preview: false, seq: 5)), [0x26, 8, 0, 5, 2, 0, 8, 9])
        XCTAssertEqual([UInt8](G1Protocol.brightness(100, auto: false)), [0x01, 42, 0])
        XCTAssertEqual([UInt8](G1Protocol.headUpAngle(90)), [0x0B, 60, 1])
        XCTAssertEqual([UInt8](G1Protocol.wearDetection(false)), [0x27, 0])
    }

    func testAnswers() {
        XCTAssertTrue(G1Protocol.accepted(Data([0x4E, 0xC9])))
        XCTAssertFalse(G1Protocol.accepted(Data([0x4E, 0xCA])))
        // the checksum is echoed before the result – its first byte may look like a failure
        XCTAssertTrue(G1Protocol.accepted(Data([0x16, 0xCA, 1, 2, 3, 0xC9])))
        XCTAssertFalse(G1Protocol.accepted(Data([0x16, 1, 2, 3, 4, 0xCA])))
        XCTAssertFalse(G1Protocol.accepted(Data([0x26, 6, 0, 1, 2, 0xCA])))
    }

    func testBattery() {
        XCTAssertEqual(G1Protocol.batteryLevel(Data([0xF5, 0x0A, 57])), 57)
        XCTAssertEqual(G1Protocol.batteryLevel(Data([0x2C, 0x66, 0x64, 0xEF])), 100)
        XCTAssertNil(G1Protocol.batteryLevel(Data([0xF5, 0x06])))
        XCTAssertNil(G1Protocol.batteryLevel(Data([0x2C, 0xCA, 0])))
    }

    func testPictureHasTheSizeTheGlassesExpect() {
        let (bmp, _) = G1Image.table(header: "¿Qué tal?", rows: [.init(left: "+ Dobře", right: "bjen")])
        XCTAssertEqual(bmp.count, 62 + 576 / 8 * 136)
        XCTAssertEqual([UInt8](bmp.prefix(2)), [0x42, 0x4D])
        XCTAssertTrue(bmp.dropFirst(62).contains { $0 != 0xFF }, "the picture is empty")
        XCTAssertEqual(G1Image.crc32(Data("123456789".utf8)), 0xCBF43926)
    }

    /// The question usually comes last – it must not be the part that is cut off.
    func testHeaderIsShownWholeOrKeepsItsEnd() {
        G1Image.textScale = 1; G1Image.boldText = true
        let rows = [G1Image.Row(left: "+ Ano, jedno pivo, prosím", right: "sí, una serbesa, por fabor"),
                    G1Image.Row(left: "- Zatím nic, děkuju", right: "nada por aora, grasjas"),
                    G1Image.Row(left: "? Co nám doporučíte?", right: "ké nos rekomjenda?")]
        XCTAssertTrue(G1Image.showsWholeHeader("Dobré odpoledne, máte rezervaci? Výborně, stůl pro dva. Co byste si dali k pití?", rows: rows))
        let long = String(repeating: "Tohle je dlouhé vyprávění. ", count: 12)
        XCTAssertFalse(G1Image.showsWholeHeader(long + "A co vy?", rows: rows))
        // two long headers that differ only at the end give different pictures → the end is visible
        XCTAssertNotEqual(G1Image.table(header: long + "A co vy?", rows: rows).bmp, G1Image.table(header: long + "Kam jdete?", rows: rows).bmp)
        XCTAssertEqual(G1Image.table(header: "Jeden. " + long + "A co vy?", rows: rows).bmp, G1Image.table(header: "Dva. " + long + "A co vy?", rows: rows).bmp)
    }

    func testEveryTextIsTranslatedIntoAllLanguages() {
        for (key, row) in UIStrings.table {
            for lang in UIStrings.order { XCTAssertFalse((row[lang] ?? "").isEmpty, "\(lang): \(key)") }
        }
    }
}
