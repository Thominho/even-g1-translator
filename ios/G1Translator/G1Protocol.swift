import Foundation
import UIKit

/// Even Realities G1 BLE protocol (Nordic UART on each temple).
/// Based on the official EvenDemoApp: send to the LEFT temple first, then the RIGHT one.
enum G1Protocol {
    static let uartService = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
    static let uartWrite   = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"   // phone -> glasses
    static let uartNotify  = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"   // glasses -> phone

    static let cmdText: UInt8 = 0x4E
    static let cmdEvent: UInt8 = 0xF5
    static let cmdHeartbeat: UInt8 = 0x25
    static let cmdMic: UInt8 = 0x0E
    static let cmdMicData: UInt8 = 0xF1
    static let cmdExit: UInt8 = 0x18
    static let cmdBattery: UInt8 = 0x2C
    /// Sent to each temple right after connecting, as the official demo does on iOS – the glasses
    /// may ignore everything else until they get it.
    static let initPacket = Data([0x4D, 0x01])
    static let batteryQuery = Data([0x2C, 0x01])
    static let rspOK: UInt8 = 0xC9
    static let rspFail: UInt8 = 0xCA

    static let screenTextNew: UInt8 = 0x71   // 0x70 = text show, 0x01 = new content
    static let maxChunk = 180
    /// Longer messages can crash older glasses firmware (seen from 402 bytes on).
    static let maxTextBytes = 400
    static let linesPerScreen = 5

    enum Event: UInt8 {
        /// A double tap – but also whenever the glasses close the screen themselves (taken off, silent mode).
        case closed = 0x00
        case singleTap = 0x01, headUp = 0x02, headDown = 0x03
        /// A triple tap switches the silent mode (display off) on and off.
        case silentOn = 0x04, silentOff = 0x05
        case putOn = 0x06, takenOff = 0x07, inCase = 0x08, inClosedCase = 0x0B
        /// The next byte is the charge in %.
        case battery = 0x0A
        case longPress = 0x17, longPressRelease = 0x18
    }

    // MARK: Settings of the glasses (community documentation, the same bytes the official app sends)

    /// Position of the picture: height 0–8 (8 = the official app's highest step), distance 1–9.
    /// `preview` shows it on the lenses without saving; without it the glasses remember the position.
    static func position(height: Int, distance: Int, preview: Bool, seq: UInt8) -> Data {
        Data([0x26, 0x08, 0x00, seq, 0x02, preview ? 1 : 0,
              UInt8(8 - min(8, max(0, height))), UInt8(min(9, max(1, distance)))])
    }
    static let positionQuery = Data([0x3B])

    static let maxBrightness = 42
    static func brightness(_ level: Int, auto: Bool) -> Data {
        Data([0x01, UInt8(min(maxBrightness, max(0, level))), auto ? 1 : 0])
    }
    static let brightnessQuery = Data([0x29])

    /// How far to raise the head (degrees) before the glasses report "head up".
    static func headUpAngle(_ degrees: Int, level: UInt8 = 1) -> Data {
        Data([0x0B, UInt8(min(60, max(0, degrees))), level])
    }
    static let headUpAngleQuery = Data([0x32])

    /// On: the glasses switch the display off when they think they aren't worn (only an estimate).
    static func wearDetection(_ on: Bool) -> Data { Data([0x27, on ? 1 : 0]) }
    static let wearDetectionQuery = Data([0x3A])

    /// Did the glasses take the command? The picture checksum and the 0x26 settings answer with the
    /// result in the sixth byte, everything else in the second one.
    static func accepted(_ answer: Data) -> Bool {
        let b = [UInt8](answer)
        guard let cmd = b.first else { return false }
        if cmd == 0x16 || cmd == 0x26 { return b.count < 6 || b[5] != rspFail }
        return b.count < 2 || b[1] != rspFail
    }

    /// Charge in % from a battery event (F5 0A nn) or the answer to the battery query (2C 66 nn …).
    static func batteryLevel(_ data: Data) -> Int? {
        let b = [UInt8](data)
        guard b.count >= 3, (b[0] == cmdEvent && b[1] == Event.battery.rawValue) || (b[0] == cmdBattery && b[1] != rspFail),
              (1...100).contains(b[2]) else { return nil }
        return Int(b[2])
    }

    /// Accepts "G1_45_L_92333", "Even G1_45_L_92333" and similar advertised names.
    /// "Even G1_45_L_92333" -> ("45", "L"). Same rule as the official demo: the side is the "_L_" / "_R_" part,
    /// the channel (pair number) is the part before it.
    static func parseName(_ name: String?) -> (channel: String, side: String)? {
        guard let name, name.uppercased().contains("G1") else { return nil }   // other devices also use _L_ / _R_
        let parts = name.split(separator: "_").map { String($0).trimmingCharacters(in: .whitespaces) }
        for i in 1..<max(parts.count, 1) where i < parts.count {
            let side = parts[i].uppercased()
            guard side == "L" || side == "R" else { continue }
            let channel = parts[i - 1].components(separatedBy: " ").last ?? parts[i - 1]
            guard !channel.isEmpty else { continue }
            return (channel, side)
        }
        return nil
    }

    static func heartbeat(seq: UInt8) -> Data {
        Data([cmdHeartbeat, 6, 0, seq, 0x04, seq])
    }

    /// 0x4E packets for one screen of text:
    /// cmd, seq, total_pkg, cur_pkg, newscreen, pos_hi, pos_lo, cur_page, max_page, data
    static func textPackets(_ text: String, seq: UInt8, page: Int = 0, totalPages: Int = 1) -> [Data] {
        let chunks = split(limited(safe(text)))
        return chunks.enumerated().map { i, chunk in
            Data([cmdText, seq, UInt8(chunks.count), UInt8(i), screenTextNew, 0, 0,
                  UInt8(page & 0xFF), UInt8(max(1, totalPages) & 0xFF)] + chunk)
        }
    }

    /// Pieces of at most `maxChunk` bytes, never cut inside a letter (č, ñ, … take 2 bytes –
    /// the glasses draw each packet on its own and would show garbage).
    static func split(_ text: String) -> [[UInt8]] {
        var chunks: [[UInt8]] = [[]]
        for scalar in text.unicodeScalars {
            let bytes = Array(String(scalar).utf8)
            if chunks[chunks.count - 1].count + bytes.count > maxChunk { chunks.append([]) }
            chunks[chunks.count - 1] += bytes
        }
        return chunks
    }

    /// The end of the text that still fits into one message (the newest words matter most).
    static func limited(_ text: String) -> String {
        guard text.utf8.count > maxTextBytes else { return text }
        var out = Substring(text)
        while out.utf8.count > maxTextBytes - 3 { out = out.dropFirst() }
        return "…" + out
    }

    /// What the other person says ends up on the glasses, and their firmware runs "#1@"…"#5@" and "#cmd@"
    /// found in a message as service commands → a space after such a # makes it ordinary text.
    static func safe(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "#(?=[1-5]@|cmd@)", with: "# ", options: [.regularExpression, .caseInsensitive])
    }

    /// The same for picture data, where such bytes can only meet by chance: one pixel is switched off.
    static func safe(pixels: inout [UInt8]) {
        guard pixels.count > 2 else { return }
        for i in 0..<(pixels.count - 2) where pixels[i] == 0x23 {
            let short = (0x31...0x35).contains(pixels[i + 1]) && pixels[i + 2] == 0x40
            let long = pixels[i...].prefix(5).elementsEqual(Array("#cmd@".utf8))
            if short || long { pixels[i] |= 0x04 }
        }
    }

    // MARK: - Text layout (display 488 px wide, ~38 average characters per line)

    static func charWidth(_ c: Character) -> Double {
        if "iIl.,:;'!|".contains(c) { return 0.5 }
        if "mwMW@".contains(c) { return 1.5 }
        return 1.0
    }

    static func width(_ s: Substring) -> Double { s.reduce(0) { $0 + charWidth($1) } }
    static func width(_ s: String) -> Double { width(Substring(s)) }

    static func wrap(_ text: String, width maxW: Double = 38) -> [String] {
        var lines: [String] = []
        for para in text.components(separatedBy: "\n") {
            var cur = ""
            for word in para.split(separator: " ", omittingEmptySubsequences: true) {
                let cand = cur.isEmpty ? String(word) : cur + " " + word
                if width(cand) <= maxW { cur = cand; continue }
                if !cur.isEmpty { lines.append(cur) }
                var w = Substring(word)
                while width(w) > maxW {
                    var cut = w.startIndex
                    var acc = 0.0
                    while cut < w.endIndex, acc + charWidth(w[cut]) <= maxW {
                        acc += charWidth(w[cut]); cut = w.index(after: cut)
                    }
                    lines.append(String(w[..<cut])); w = w[cut...]
                }
                cur = String(w)
            }
            lines.append(cur)
        }
        while let last = lines.last, last.isEmpty, lines.count > 1 { lines.removeLast() }
        return lines
    }

    /// The last screen (max 5 lines) – for live subtitles.
    static func tail(_ text: String, width: Double = 38) -> String {
        wrap(text, width: width).suffix(linesPerScreen).joined(separator: "\n")
    }

    static func fits(_ text: String, width: Double = 38) -> Bool {
        wrap(text, width: width).count <= linesPerScreen
    }
}

// MARK: - Pictures (576×136, 1 bit) – boxes and a smaller font fit much more than the 5 text lines

enum G1Image {
    static let width = 576, height = 136
    static let address: [UInt8] = [0x00, 0x1C, 0x00, 0x00]   // where the glasses store the picture

    /// User settings: text size and bold text (thin strokes can look blurry on the lenses).
    nonisolated(unsafe) static var textScale: CGFloat = 1.0
    nonisolated(unsafe) static var boldText = true

    static func glassFont(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
        var w = weight
        if boldText { w = weight == .bold ? .heavy : (weight == .medium ? .bold : weight) }
        return UIFont.systemFont(ofSize: (size * textScale).rounded(), weight: w)
    }

    struct Box {
        var title: String      // e.g. "+ Rád, končím v pět"
        var body: String       // pronunciation
    }

    /// Optional header bar + up to 3 boxes side by side. Returns the BMP for the glasses and a preview.
    static func boxes(header: String, boxes: [Box]) -> (bmp: Data, preview: UIImage) {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.setAllowsAntialiasing(false); cg.setShouldAntialias(false)
            cg.setAllowsFontSmoothing(false); cg.setShouldSmoothFonts(false)
            UIColor.black.setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            let headFont = glassFont(17, .medium)
            let titleFont = glassFont(17, .bold)
            let bodyFont = glassFont(17, .medium)
            var top: CGFloat = 0
            if !header.isEmpty {
                // what they said (up to 2 lines), then a line
                let h = draw(header, font: headFont, color: .white,
                             in: CGRect(x: 4, y: 0, width: size.width - 8, height: 44), maxLines: 2)
                let lineY = floor(h + 2) + 0.5
                let line = UIBezierPath()
                line.move(to: CGPoint(x: 0, y: lineY)); line.addLine(to: CGPoint(x: size.width, y: lineY))
                line.lineWidth = 1
                UIColor.white.setStroke()
                line.stroke()
                top = lineY + 3.5
            }
            let n = max(1, boxes.count)
            let gap: CGFloat = 6
            let w = floor((size.width - gap * CGFloat(n - 1)) / CGFloat(n))
            UIColor.white.setStroke()
            for (i, b) in boxes.enumerated() {
                let frame = CGRect(x: CGFloat(i) * (w + gap), y: top, width: w, height: size.height - top)
                let path = UIBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 6)
                path.lineWidth = 1
                path.stroke()
                let inner = frame.insetBy(dx: 6, dy: 3)
                let titleH = draw(b.title, font: titleFont, color: .white, in: inner, maxLines: 2)
                let sepY = floor(inner.minY + titleH + 2) + 0.5
                let sep = UIBezierPath()
                sep.move(to: CGPoint(x: inner.minX, y: sepY)); sep.addLine(to: CGPoint(x: inner.maxX, y: sepY))
                sep.lineWidth = 1
                sep.stroke()
                draw(b.body, font: bodyFont, color: .white,
                     in: CGRect(x: inner.minX, y: sepY + 2, width: inner.width, height: inner.maxY - sepY - 2), maxLines: 0)
            }
        }
        return (bmp(from: image), image)
    }

    struct Row {
        var left: String       // "+ meaning"
        var right: String      // pronunciation – always shown in full
    }

    private static let gutter: CGFloat = 8
    /// Widths of the "meaning" column to choose from – wider when that saves lines.
    private static func leftWidths(_ fontSize: CGFloat) -> [CGFloat] {
        let usual = min(250, (178 * fontSize * textScale / 17).rounded())
        return [usual, min(290, (usual * 1.3).rounded()), min(330, (usual * 1.6).rounded())]
    }

    private static func lines(_ s: String, _ font: UIFont, _ w: CGFloat) -> Int {
        let h = NSAttributedString(string: s, attributes: [.font: font])
            .boundingRect(with: CGSize(width: w, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin], context: nil).height
        return max(1, Int(ceil(h / font.lineHeight - 0.05)))
    }

    private struct Plan { var fontSize: CGFloat, leftW: CGFloat, header: String, headerLines: Int, rowLines: [Int], whole: Bool }

    /// Font size and header lines so that everything fits. The whole header is worth a slightly smaller
    /// font; when it still doesn't fit, its end stays – the question usually comes last.
    private static func plan(header: String, rows: [Row]) -> Plan {
        let headerW = CGFloat(width) - 8
        func fitted(_ fontSize: CGFloat, wholeHeader: Bool) -> Plan? {
            let f = glassFont(fontSize, .medium), fb = glassFont(fontSize, .bold)
            let columns = leftWidths(fontSize).map { leftW in
                (leftW, rows.map { max(min(lines($0.left, fb, leftW), 2), lines($0.right, f, CGFloat(width) - leftW - gutter - 4)) })
            }
            let (leftW, rowLines) = columns.min { $0.1.reduce(0, +) < $1.1.reduce(0, +) }!      // the first of equals
            let rowsH = rowLines.reduce(0) { $0 + CGFloat($1) * f.lineHeight + 5 }
            let needed = header.isEmpty ? 0 : lines(header, f, headerW)
            if wholeHeader, needed > 2 { return nil }
            for h in stride(from: min(2, needed), through: wholeHeader ? needed : min(1, needed), by: -1)
            where CGFloat(h) * f.lineHeight + (h > 0 ? 4 : 0) + rowsH <= CGFloat(height) {
                return Plan(fontSize: fontSize, leftW: leftW, header: h == needed ? header : end(of: header, lines: h, f, headerW),
                            headerLines: h, rowLines: rowLines, whole: h == needed)
            }
            return nil
        }
        for size in [CGFloat(23), 21, 19, 18, 17, 16, 15] { if let p = fitted(size, wholeHeader: true) { return p } }
        for size in [CGFloat(17), 16, 15, 14] { if let p = fitted(size, wholeHeader: false) { return p } }
        let f = glassFont(14, .medium)
        return Plan(fontSize: 14, leftW: leftWidths(14)[0], header: header.isEmpty ? "" : end(of: header, lines: 1, f, headerW),
                    headerLines: header.isEmpty ? 0 : 1, rowLines: rows.map { _ in 2 }, whole: header.isEmpty)
    }

    /// The last words that fit into the given number of lines.
    private static func end(of text: String, lines n: Int, _ font: UIFont, _ w: CGFloat) -> String {
        guard lines(text, font, w) > n else { return text }
        let words = text.split(separator: " ")
        for drop in 1..<max(2, words.count) {
            let rest = "…" + words.dropFirst(drop).joined(separator: " ")
            if lines(rest, font, w) <= n { return rest }
        }
        return text
    }

    /// Does the picture with the replies show the whole header?
    static func showsWholeHeader(_ header: String, rows: [Row]) -> Bool { plan(header: header, rows: rows).whole }

    /// What they said on top, then one row per reply: meaning on the left, the whole sentence to say
    /// on the right.
    static func table(header: String, rows: [Row]) -> (bmp: Data, preview: UIImage) {
        let size = CGSize(width: width, height: height)
        let p = plan(header: header, rows: rows)
        let font = glassFont(p.fontSize, .medium)
        let bold = glassFont(p.fontSize, .bold)
        let leftW = p.leftW, rightW = size.width - leftW - gutter - 4

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.setAllowsAntialiasing(false); cg.setShouldAntialias(false)
            cg.setAllowsFontSmoothing(false); cg.setShouldSmoothFonts(false)
            UIColor.black.setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            UIColor.white.setStroke()
            var y: CGFloat = 0
            if p.headerLines > 0 {
                draw(p.header, font: font, color: .white,
                     in: CGRect(x: 4, y: 0, width: size.width - 8, height: CGFloat(p.headerLines) * font.lineHeight), maxLines: p.headerLines)
                y = CGFloat(p.headerLines) * font.lineHeight + 1.5
                hline(y, 0, size.width)
                y += 2.5
            }
            for (i, row) in rows.enumerated() {
                let h = CGFloat(p.rowLines[i]) * font.lineHeight
                draw(row.left, font: bold, color: .white, in: CGRect(x: 4, y: y + 1, width: leftW, height: h), maxLines: 2)
                draw(row.right, font: font, color: .white, in: CGRect(x: 4 + leftW + gutter, y: y + 1, width: rightW, height: h), maxLines: 0)
                y += h + 5
                if i < rows.count - 1 { hline(y - 2.5, 4, size.width - 4, dashed: true) }
            }
        }
        return (bmp(from: image), image)
    }

    /// Any text as a picture – a bigger area than the 5 text lines; when it's too long, the newest
    /// words (the end) are kept. A first line in [BRACKETS] or ending with ":" is drawn as a small label.
    static func text(_ body: String) -> (bmp: Data, preview: UIImage) {
        let size = CGSize(width: width, height: height)
        var label = ""
        var main = body
        if let nl = body.firstIndex(of: "\n") {
            let first = String(body[..<nl])
            if (first.hasPrefix("[") && first.hasSuffix("]")) || (first.hasSuffix(":") && first.count < 30) {
                label = first
                main = String(body[body.index(after: nl)...])
            }
        }
        let labelFont = glassFont(15, .bold)
        let top: CGFloat = label.isEmpty ? 0 : labelFont.lineHeight + 3
        let avail = CGSize(width: size.width - 8, height: size.height - top)

        func textHeight(_ s: String, _ f: UIFont) -> CGFloat {
            NSAttributedString(string: s, attributes: [.font: f])
                .boundingRect(with: CGSize(width: avail.width, height: .greatestFiniteMagnitude),
                              options: [.usesLineFragmentOrigin], context: nil).height
        }
        // biggest font that shows it all; otherwise keep the end of the text
        var font = glassFont(18, .medium)
        var shown = main
        for s in [CGFloat(21), 19, 18] {
            let f = glassFont(s, .medium)
            if textHeight(main, f) <= avail.height { font = f; break }
        }
        if textHeight(shown, font) > avail.height {
            let words = main.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            var lo = 0, hi = words.count - 1                  // smallest number of dropped words that fits
            while lo < hi {
                let mid = (lo + hi) / 2
                if textHeight("…" + words[mid...].joined(separator: " "), font) <= avail.height { hi = mid } else { lo = mid + 1 }
            }
            shown = "…" + words[lo...].joined(separator: " ")
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.setAllowsAntialiasing(false); cg.setShouldAntialias(false)
            cg.setAllowsFontSmoothing(false); cg.setShouldSmoothFonts(false)
            UIColor.black.setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            UIColor.white.setStroke()
            if !label.isEmpty {
                draw(label, font: labelFont, color: .white, in: CGRect(x: 4, y: 0, width: avail.width, height: labelFont.lineHeight), maxLines: 1)
            }
            draw(shown, font: font, color: .white, in: CGRect(x: 4, y: top, width: avail.width, height: avail.height), maxLines: 0)
        }
        return (bmp(from: image), image)
    }

    /// The reply the user is saying, big – so the whole sentence can be read while speaking.
    static func saying(meaning: String, say: String) -> (bmp: Data, preview: UIImage) {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.setAllowsAntialiasing(false); cg.setShouldAntialias(false)
            cg.setAllowsFontSmoothing(false); cg.setShouldSmoothFonts(false)
            UIColor.black.setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            UIColor.white.setStroke()
            let small = glassFont(17, .medium)
            draw(meaning, font: small, color: .white, in: CGRect(x: 4, y: 0, width: size.width - 8, height: small.lineHeight), maxLines: 1)
            hline(small.lineHeight + 1.5, 0, size.width)
            var big = glassFont(24, .bold)
            for s in [CGFloat(24), 22, 20, 18] {
                big = glassFont(s, .bold)
                let h = NSAttributedString(string: say, attributes: [.font: big])
                    .boundingRect(with: CGSize(width: size.width - 8, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin], context: nil).height
                if h <= size.height - small.lineHeight - 6 { break }
            }
            draw(say, font: big, color: .white,
                 in: CGRect(x: 4, y: small.lineHeight + 5, width: size.width - 8, height: size.height - small.lineHeight - 5), maxLines: 0)
        }
        return (bmp(from: image), image)
    }

    private static func hline(_ y: CGFloat, _ x0: CGFloat, _ x1: CGFloat, dashed: Bool = false) {
        let line = UIBezierPath()
        line.move(to: CGPoint(x: x0, y: floor(y) + 0.5))
        line.addLine(to: CGPoint(x: x1, y: floor(y) + 0.5))
        line.lineWidth = 1
        if dashed { line.setLineDash([1, 3], count: 2, phase: 0) }
        line.stroke()
    }

    @discardableResult
    private static func draw(_ s: String, font: UIFont, color: UIColor, in rect: CGRect, maxLines: Int) -> CGFloat {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        let text = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        let fits = max(1, Int(floor(rect.height / font.lineHeight)))
        let lines = maxLines > 0 ? min(maxLines, fits) : fits
        let box = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: font.lineHeight * CGFloat(lines))
        text.draw(with: box, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        let needed = text.boundingRect(with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                                       options: [.usesLineFragmentOrigin], context: nil).height
        return min(ceil(needed), box.height)
    }

    /// 1-bit BMP exactly like the official samples: palette [white, black], bottom-up rows,
    /// lit pixels use palette index 0.
    static func bmp(from image: UIImage) -> Data {
        guard let cgImage = image.cgImage else { return Data() }
        var gray = [UInt8](repeating: 0, count: width * height)
        gray.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let rowBytes = width / 8                       // 72 – already a multiple of 4
        var pixels = [UInt8](repeating: 0, count: rowBytes * height)
        for y in 0..<height {
            let dst = (height - 1 - y) * rowBytes      // BMP rows go bottom-up
            for xb in 0..<rowBytes {
                var byte: UInt8 = 0
                for bit in 0..<8 where gray[y * width + xb * 8 + bit] < 128 {
                    byte |= 0x80 >> UInt8(bit)         // 1 = background, 0 = lit
                }
                pixels[dst + xb] = byte
            }
        }
        G1Protocol.safe(pixels: &pixels)
        var d = Data()
        func u16(_ v: Int) { d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF)) }
        func u32(_ v: Int) { for i in 0..<4 { d.append(UInt8((v >> (8 * i)) & 0xFF)) } }
        let offset = 62
        d.append(contentsOf: [0x42, 0x4D]); u32(offset + pixels.count); u16(0); u16(0); u32(offset)
        u32(40); u32(width); u32(height); u16(1); u16(1); u32(0); u32(pixels.count); u32(2834); u32(2834); u32(0); u32(0)
        d.append(contentsOf: [0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00])
        d.append(contentsOf: pixels)
        return d
    }

    /// CRC-32 (the same as CRC-32/XZ used by the glasses).
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
