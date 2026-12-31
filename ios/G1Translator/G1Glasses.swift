import CoreBluetooth
import Foundation

/// Settings stored in the glasses themselves.
struct GlassesSettings: Equatable {
    var height = 4, distance = 2              // position of the picture: 0–8, 1–9
    var brightness = 20, autoBrightness = true
    var headUpAngle = 20
    var headUpLevel: UInt8 = 1
    var wearDetection = true
}

/// Connects to both temples of the G1 and shows text on the display.
@MainActor
final class G1Glasses: NSObject, ObservableObject {
    enum State: Equatable { case idle, scanning, connecting, connected, failed(String) }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastScreen = ""
    /// Charge of the glasses in % (the weaker temple), once they report it.
    @Published private(set) var battery: Int?
    private var batteries: [String: Int] = [:]
    var onEvent: ((G1Protocol.Event, String) -> Void)?
    /// LC3 audio from the glasses microphone (payload without the 2-byte header).
    var onAudio: ((Data) -> Void)?
    /// Keep the glasses microphone on (re-enabled after reconnects).
    var wantMic = false
    private(set) var lastAudioAt = Date.distantPast
    private var micWatchdog: Task<Void, Never>?
    var charsPerLine: Double = 38

    private var central: CBCentralManager!
    private var found: [String: [String: CBPeripheral]] = [:]     // channel -> side -> peripheral
    /// Nearby Bluetooth devices (name + signal), strongest first – shown while searching, for diagnostics.
    @Published private(set) var nearby: [String] = []
    private var nearbyRSSI: [String: Int] = [:]
    /// The pair used last time (side -> peripheral id) – reconnects even when the glasses don't advertise.
    private let knownKey = "g1.knownPair"
    private var triedKnown = false
    private var knownPair: [String: String]? { UserDefaults.standard.dictionary(forKey: knownKey) as? [String: String] }
    /// Glasses used before – only these are connected automatically, never somebody else's nearby.
    var hasKnownPair: Bool { knownPair != nil }
    private var attempt = 0
    private var peripherals: [String: CBPeripheral] = [:]         // side -> peripheral
    private var writeChars: [String: CBCharacteristic] = [:]
    private var names: [UUID: String] = [:]                       // advertised names (to recognise the pair again)
    private var listening: Set<String> = []                       // sides with notifications switched on
    private var greeting: Task<Void, Never>?
    private var waiters: [String: Waiter] = [:]                   // side + command -> who waits for the answer
    private var seq: UInt8 = 0
    private var hbSeq: UInt8 = 0
    private var heartbeatTask: Task<Void, Never>?
    private var sendQueue: Task<Void, Never>?
    private enum Content { case text(String), image(Data, fallback: String) }
    private var pending: Content?
    private var wantConnect = false

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "g1translator"])
    }

    var isConnected: Bool { state == .connected }

    func connect() {
        wantConnect = true
        guard central.state == .poweredOn else { return }   // continues in centralManagerDidUpdateState
        attempt += 1
        found = [:]
        nearbyRSSI = [:]; nearby = []
        state = .scanning

        // 1. The pair we used last time – works even when iOS keeps the glasses connected (they stop advertising).
        if !triedKnown, let saved = knownPair, let l = saved["L"].flatMap(UUID.init), let r = saved["R"].flatMap(UUID.init) {
            triedKnown = true
            let ps = central.retrievePeripherals(withIdentifiers: [l, r])
            if let pl = ps.first(where: { $0.identifier == l }), let pr = ps.first(where: { $0.identifier == r }) {
                use(left: pl, right: pr)
                return
            }
        }

        // 2. Glasses connected to this iPhone at system level (bonded, e.g. kept after the Even app).
        let services = [G1Protocol.uartService, "180A", "180F"].map { CBUUID(string: $0) }
        for p in central.retrieveConnectedPeripherals(withServices: services) {
            note(p.name ?? "?", rssi: nil, connected: true)
            consider(p, name: p.name)
        }
        guard state == .scanning else { return }

        // 3. Scan for advertising glasses.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        let thisAttempt = attempt
        Task {
            try? await Task.sleep(for: .seconds(25))
            if self.state == .scanning, self.attempt == thisAttempt {
                self.central.stopScan()
                self.state = .failed(self.hasKnownPair
                    ? "Your G1 weren't found – close the Even Realities app and take them out of the case."
                    : "G1 not found – close the Even Realities app and take the glasses out of the case.")
            }
        }
    }

    /// Remembers a nearby device for the diagnostics list.
    fileprivate func note(_ name: String, rssi: Int?, connected: Bool) {
        let key = connected ? name + " · iOS" : name
        nearbyRSSI[key] = rssi ?? 0
        nearby = nearbyRSSI.sorted { $0.value > $1.value }.prefix(8).map { k, v in v == 0 ? k : "\(k)  \(v) dBm" }
    }

    /// Lets the glasses go (another app or phone can use them – they take one connection at a time).
    func disconnect() {
        wantConnect = false
        wantMic = false
        attempt += 1                                   // timeouts of the running search don't apply any more
        central.stopScan()
        heartbeatTask?.cancel()
        micWatchdog?.cancel()
        greeting?.cancel(); greeting = nil
        lastContent = nil; pending = nil; lastScreen = ""
        let wasConnected = isConnected, old = peripherals
        state = .idle
        Task {
            if wasConnected {                          // leave the glasses clean: microphone off, empty display
                await write(Data([G1Protocol.cmdMic, 0]), side: "R", waitAck: true, timeoutMs: 300)
                for side in ["L", "R"] { await write(Data([G1Protocol.cmdExit]), side: side, waitAck: true, timeoutMs: 300) }
            }
            guard !wantConnect else { return }         // "Connect" was pressed meanwhile
            for p in old.values { central.cancelPeripheralConnection(p) }
            forgetLink()
        }
    }

    private func forgetLink() {
        peripherals = [:]; writeChars = [:]; listening = []
        batteries = [:]; battery = nil
        device = nil; positionSave?.cancel(); positionSave = nil
        imageOnScreen = false; needsTextBase = true
        triedKnown = false
    }

    /// Forget the remembered pair, so that other glasses can be connected.
    func forgetPair() {
        UserDefaults.standard.removeObject(forKey: knownKey)
        disconnect()
    }

    /// Empties the display (the conversation is over).
    func clear() {
        lastContent = nil; pending = nil; lastScreen = ""
        guard isConnected else { return }
        let sending = sendQueue
        Task {
            await sending?.value                       // a picture on its way would come back on
            guard lastContent == nil else { return }   // something new is shown already
            leftImageAt = Date()
            for side in ["L", "R"] { await write(Data([G1Protocol.cmdExit]), side: side, waitAck: true) }
            leftImageAt = Date()
            imageOnScreen = false
            needsTextBase = true
        }
    }

    /// Draws the last screen again (the glasses closed it themselves, e.g. while they were taken off).
    func redraw() {
        guard let last = lastContent else { return }
        needsTextBase = true
        enqueue(last)
    }

    /// Shows text. Only the newest text is sent if the display is still busy.
    func show(_ text: String) {
        let screen = G1Protocol.tail(text, width: charsPerLine)
        lastScreen = screen
        enqueue(.text(screen))
    }

    /// A 576×136 1-bit BMP (boxes, more content); the text is shown if the picture can't be sent.
    func showImage(_ bmp: Data, fallback: String) {
        lastScreen = G1Protocol.tail(fallback, width: charsPerLine)
        enqueue(.image(bmp, fallback: lastScreen))
    }

    private var lastContent: Content?

    private func enqueue(_ content: Content) {
        lastContent = content
        guard isConnected else { return }
        pending = content          // only the newest screen matters
        if sendQueue == nil {
            sendQueue = Task {
                while let next = self.pending {
                    self.pending = nil
                    switch next {
                    case .text(let t):
                        if self.imageOnScreen { await self.leaveImage() }
                        await self.send(t)
                        self.needsTextBase = false
                    case .image(let bmp, let fallback):
                        // the glasses' own "recording" screen (after the microphone is switched on or the
                        // TouchBar is held) stays under pictures – a text screen replaces it, then the picture
                        if self.needsTextBase {
                            await self.send(fallback)
                            self.needsTextBase = false
                            dlog("BLE text base before the picture")
                        }
                        if await self.sendImage(bmp) {
                            self.imageOnScreen = true
                        } else {
                            if self.imageOnScreen { await self.leaveImage() }
                            await self.send(fallback)
                        }
                    }
                }
                self.sendQueue = nil
            }
        }
    }

    /// Back from the picture to the text screen: exit (0x18) clears it; the microphone is switched on again
    /// right away in case leaving the screen turned it off.
    private func leaveImage() async {
        let t = Date()
        _ = await write(Data([0x18]), side: "L", waitAck: true, timeoutMs: 800)
        _ = await write(Data([0x18]), side: "R", waitAck: true, timeoutMs: 800)
        imageOnScreen = false
        leftImageAt = Date()
        if wantMic {
            lastAudioAt = Date()
            sendMic(true)
            needsTextBase = true
        }
        dlog(String(format: "BLE left picture %.2fs", Date().timeIntervalSince(t)))
    }

    /// Picture upload as in the official demo: 0x15 packets (address in the first one), 0x20 end, 0x16 CRC.
    /// A picture stays under later text (text is drawn in a black box over it) → leave the picture first.
    private var imageOnScreen = false
    /// The glasses may show their own "Release to finish recording" screen → text first, then pictures.
    private var needsTextBase = true
    private var leftImageAt = Date.distantPast

    /// Pause between picture packets – as short as the glasses take (learnt: slower after a failed upload).
    private var imagePacing = 3

    private func sendImage(_ bmp: Data) async -> Bool {
        for attempt in 0..<2 {
            let t = Date()
            async let left = sendImage(bmp, side: "L")
            async let right = sendImage(bmp, side: "R")
            let (l, r) = await (left, right)
            dlog(String(format: "BLE image %.2fs, L %@ R %@, pacing %d ms", Date().timeIntervalSince(t),
                        l ? "ok" : "fail", r ? "ok" : "fail", imagePacing))
            if l && r { return true }
            if attempt == 0 { imagePacing = 8 }      // too fast for the glasses → official demo speed
            if pending != nil { return false }       // a newer screen is waiting anyway
        }
        return false
    }

    private func sendImage(_ bmp: Data, side: String) async -> Bool {
        guard let p = peripherals[side] else { return false }
        let maxLen = p.maximumWriteValueLength(for: .withoutResponse)
        let pack = min(194, maxLen - 6)
        guard pack > 20 else { return false }
        var index = 0
        var offset = 0
        while offset < bmp.count {
            let end = min(offset + pack, bmp.count)
            var packet = Data([0x15, UInt8(index & 0xFF)])
            if index == 0 { packet.append(contentsOf: G1Image.address) }
            packet.append(bmp.subdata(in: offset..<end))
            var spins = 0
            while !p.canSendWriteWithoutResponse, spins < 50 {   // don't overflow the BLE buffer
                try? await Task.sleep(for: .milliseconds(4)); spins += 1
            }
            await write(packet, side: side, waitAck: false)
            try? await Task.sleep(for: .milliseconds(imagePacing))
            index += 1
            offset = end
        }
        var finished = false
        for _ in 0..<3 where !finished {
            finished = await write(Data([0x20, 0x0D, 0x0E]), side: side, waitAck: true, timeoutMs: 3000)
        }
        guard finished else { return false }
        let crc = G1Image.crc32(Data(G1Image.address) + bmp)
        let crcPacket = Data([0x16, UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)])
        return await write(crcPacket, side: side, waitAck: true, timeoutMs: 2000)
    }

    private func send(_ screen: String) async {
        seq &+= 1
        let t = Date()
        var acks = 0, total = 0
        for packet in G1Protocol.textPackets(screen, seq: seq) {
            if await write(packet, side: "L", waitAck: true) { acks += 1 }   // left first…
            if await write(packet, side: "R", waitAck: true) { acks += 1 }   // …then right
            total += 2
        }
        dlog(String(format: "BLE sent %.2fs, acks %d/%d", Date().timeIntervalSince(t), acks, total))
    }

    // MARK: - Writing with acknowledgement

    private static func waiterKey(_ side: String, _ cmd: UInt8) -> String { "\(side)\(cmd)" }

    private final class Waiter {
        var continuation: CheckedContinuation<Data?, Never>?
        func finish(_ answer: Data?) { continuation?.resume(returning: answer); continuation = nil }
    }

    @discardableResult
    private func write(_ data: Data, side: String, waitAck: Bool, timeoutMs: Int = 600) async -> Bool {
        guard waitAck else {
            guard let p = peripherals[side], let ch = writeChars[side] else { return false }
            p.writeValue(data, for: ch, type: .withoutResponse)
            return true
        }
        guard let answer = await request(data, side: side, timeoutMs: timeoutMs) else { return false }
        return G1Protocol.accepted(answer)
    }

    /// Sends a command and waits for the answer with the same command byte (nil = none in time).
    private func request(_ data: Data, side: String, timeoutMs: Int = 600) async -> Data? {
        guard let p = peripherals[side], let ch = writeChars[side] else { return nil }
        // one waiter per command: a microphone or battery answer must not end the wait for a picture
        let waiter = Waiter(), key = Self.waiterKey(side, data[0])
        waiters[key]?.finish(nil)
        waiters[key] = waiter
        return await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            waiter.continuation = cont
            p.writeValue(data, for: ch, type: .withoutResponse)
            Task {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                waiter.finish(nil)     // no answer in time – carry on
            }
        }
    }

    // MARK: - Settings of the glasses

    /// What the glasses have set now; nil until it is read (Settings → Glasses).
    @Published private(set) var device: GlassesSettings?
    private var settingSeq: UInt8 = 0
    private var positionSave: Task<Void, Never>?

    func readSettings() async {
        guard isConnected else { return }
        var s = device ?? GlassesSettings()
        func ask(_ query: Data) async -> [UInt8]? {
            for _ in 0..<2 {
                if let a = await request(query, side: "R", timeoutMs: 800), a.count >= 3 { return [UInt8](a) }
            }
            return nil
        }
        var answered = false
        if let a = await ask(G1Protocol.positionQuery), a.count >= 4 {
            s.height = 8 - min(8, Int(a[2])); s.distance = min(9, max(1, Int(a[3]))); answered = true
        }
        if let a = await ask(G1Protocol.brightnessQuery), a.count >= 4 {
            s.brightness = min(G1Protocol.maxBrightness, Int(a[2])); s.autoBrightness = a[3] == 1; answered = true
        }
        if let a = await ask(G1Protocol.headUpAngleQuery), a.count >= 4 {
            s.headUpAngle = min(60, Int(a[2])); s.headUpLevel = a[3]; answered = true
        }
        if let a = await ask(G1Protocol.wearDetectionQuery) {
            s.wearDetection = a[2] == 0x01 || a[2] == 0xFF; answered = true
        }
        // no answer at all (other firmware) → the controls still work, they just start from the defaults
        dlog("BLE glasses settings \(answered ? "read" : "not answered – defaults")")
        if isConnected { device = s }
    }

    /// Moves the picture: shown on the lenses at once, saved after a moment without changes.
    func setPosition(height: Int, distance: Int) {
        guard isConnected, var s = device else { return }
        guard s.height != height || s.distance != distance else { return }
        s.height = height; s.distance = distance
        device = s
        positionSave?.cancel()
        positionSave = Task {
            try? await Task.sleep(for: .milliseconds(120))              // only the newest value of a moving slider
            guard !Task.isCancelled else { return }
            await sendPosition(s, preview: true)
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            await savePosition()
        }
    }

    /// Saves a position that is only being previewed (also when Settings is closed).
    func savePosition() async {
        guard positionSave != nil, let s = device else { return }
        positionSave?.cancel(); positionSave = nil
        await sendPosition(s, preview: false)
        redraw()                                                        // the preview replaced what was shown
    }

    private func sendPosition(_ s: GlassesSettings, preview: Bool) async {
        settingSeq &+= 1
        await write(G1Protocol.position(height: s.height, distance: s.distance, preview: preview, seq: settingSeq),
                    side: "R", waitAck: true, timeoutMs: 1000)
    }

    func setBrightness(_ level: Int, auto: Bool) {
        guard isConnected, var s = device, s.brightness != level || s.autoBrightness != auto else { return }
        s.brightness = level; s.autoBrightness = auto
        device = s
        Task { await write(G1Protocol.brightness(level, auto: auto), side: "R", waitAck: true) }
    }

    func setHeadUpAngle(_ degrees: Int) {
        guard isConnected, var s = device, s.headUpAngle != degrees else { return }
        s.headUpAngle = degrees
        device = s
        Task { await write(G1Protocol.headUpAngle(degrees, level: s.headUpLevel), side: "R", waitAck: true) }
    }

    func setWearDetection(_ on: Bool) {
        guard isConnected, var s = device, s.wearDetection != on else { return }
        s.wearDetection = on
        device = s
        Task { for side in ["R", "L"] { await write(G1Protocol.wearDetection(on), side: side, waitAck: true) } }
    }

    #if DEBUG
    /// Demo: looks connected, so that the glasses controls can be seen without glasses (nothing is sent anywhere).
    func pretendConnected() {
        state = .connected; battery = 82; device = GlassesSettings(autoBrightness: false)
    }
    #endif

    // MARK: - Microphone

    /// Turns the glasses microphone on/off (command 0x0E, right temple – as in the official demo).
    func setMic(_ on: Bool) {
        wantMic = on
        guard isConnected else { return }
        sendMic(on)
        if on { needsTextBase = true }
        micWatchdog?.cancel()
        guard on else { return }
        lastAudioAt = Date()
        // if the audio stops (glasses switched the mic off), switch it on again
        micWatchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if self.wantMic, self.isConnected, Date().timeIntervalSince(self.lastAudioAt) > 3 {
                    self.lastAudioAt = Date()
                    dlog("BLE microphone stopped – switching it on again")
                    self.sendMic(true)
                    self.needsTextBase = true
                }
            }
        }
    }

    private var micQueue: Task<Void, Never>?
    private var micOffAt = Date.distantPast

    /// Microphone commands one after another: "on" right after "off" leaves the microphone off,
    /// so it waits a moment (pause → resume).
    private func sendMic(_ on: Bool) {
        let previous = micQueue
        micQueue = Task {
            await previous?.value
            guard on == wantMic else { return }        // changed again meanwhile
            let gap = 0.2 - Date().timeIntervalSince(micOffAt)
            if on, gap > 0 { try? await Task.sleep(for: .seconds(gap)) }
            await write(Data([G1Protocol.cmdMic, on ? 1 : 0]), side: "R", waitAck: true)
            if !on { micOffAt = Date() }
        }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                hbSeq &+= 1
                await write(G1Protocol.heartbeat(seq: hbSeq), side: "L", waitAck: false)
                await write(G1Protocol.heartbeat(seq: hbSeq), side: "R", waitAck: false)
            }
        }
    }

    fileprivate func side(of p: CBPeripheral) -> String? {
        peripherals.first { $0.value.identifier == p.identifier }?.key
    }

    fileprivate func handle(_ data: Data, from side: String) {
        guard let first = data.first else { return }
        if first == G1Protocol.cmdMicData, data.count > 2 {
            lastAudioAt = Date()
            onAudio?(data.subdata(in: 2..<data.count))
            return
        }
        if first == G1Protocol.cmdEvent, data.count >= 2 {
            if let ev = G1Protocol.Event(rawValue: data[1]) {
                if ev == .battery { noteBattery(data, side: side); return }
                // "exit to dashboard" (same code as a double tap) caused by our own exit command
                if ev == .closed, Date().timeIntervalSince(leftImageAt) < 1.5 { return }
                // holding the TouchBar opens the glasses' own recording screen
                if ev == .longPress || ev == .longPressRelease { needsTextBase = true }
                onEvent?(ev, side)
            }
            return
        }
        if first == G1Protocol.cmdBattery { noteBattery(data, side: side) }
        waiters.removeValue(forKey: Self.waiterKey(side, first))?.finish(data)
    }

    private func noteBattery(_ data: Data, side: String) {
        guard let level = G1Protocol.batteryLevel(data) else { return }
        batteries[side] = level
        battery = batteries.values.min()
    }

    /// Both temples can be written to and answer → say hello, then the connection is ready.
    fileprivate func checkReady() {
        guard writeChars["L"] != nil, writeChars["R"] != nil, listening == ["L", "R"],
              state == .connecting, greeting == nil else { return }
        greeting = Task {
            for side in ["L", "R"] { await write(G1Protocol.initPacket, side: side, waitAck: true) }
            greeting = nil
            guard !Task.isCancelled, writeChars["L"] != nil, writeChars["R"] != nil, state == .connecting else { return }
            state = .connected
            triedKnown = false
            if let l = peripherals["L"], let r = peripherals["R"] {
                var pair = ["L": l.identifier.uuidString, "R": r.identifier.uuidString]
                pair["nameL"] = names[l.identifier] ?? l.name ?? knownPair?["nameL"]
                pair["nameR"] = names[r.identifier] ?? r.name ?? knownPair?["nameR"]
                UserDefaults.standard.set(pair, forKey: knownKey)
            }
            for side in ["L", "R"] { await write(G1Protocol.batteryQuery, side: side, waitAck: false) }
            startHeartbeat()
            if wantMic { setMic(true) }
            // The glasses keep the last picture across app restarts and reconnects, and text is drawn
            // over it – so assume one may be there and clear it before the first text.
            imageOnScreen = true
            needsTextBase = true
            if let last = lastContent { enqueue(last) } else if !lastScreen.isEmpty { show(lastScreen) }
        }
    }
}

// MARK: - CoreBluetooth delegates

extension G1Glasses: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            if central.state == .poweredOn, wantConnect, state != .connected { connect() }
            if central.state == .poweredOff {
                // everything known about the link is void; it is built again when Bluetooth is back
                greeting?.cancel(); greeting = nil
                heartbeatTask?.cancel()
                forgetLink()
                state = .failed("Bluetooth is off – turn it on.")
            }
            if central.state == .unauthorized { state = .failed("Bluetooth permission denied – allow it in Settings.") }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {}

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let rssi = RSSI.intValue
        MainActor.assumeIsolated {
            if let name, rssi > -95, rssi != 127, state == .scanning { note(name, rssi: rssi, connected: false) }
            consider(peripheral, name: name)
        }
    }

    /// Collects left/right temples of one pair and connects once both are found.
    func consider(_ peripheral: CBPeripheral, name: String?) {
        guard state == .scanning, let parsed = G1Protocol.parseName(name) else { return }
        names[peripheral.identifier] = name
        guard isKnownOrFirst(peripheral, name: name) else { return }
        found[parsed.channel, default: [:]][parsed.side] = peripheral
        if let pair = found[parsed.channel], let l = pair["L"], let r = pair["R"] {
            use(left: l, right: r)
        }
    }

    /// With a remembered pair nothing else is connected: another pair nearby would show a private conversation.
    private func isKnownOrFirst(_ p: CBPeripheral, name: String?) -> Bool {
        guard let pair = knownPair else { return true }
        let id = p.identifier.uuidString
        if id == pair["L"] || id == pair["R"] { return true }
        return name != nil && (name == pair["nameL"] || name == pair["nameR"])
    }

    private func use(left l: CBPeripheral, right r: CBPeripheral) {
        central.stopScan()
        state = .connecting
        peripherals = ["L": l, "R": r]
        writeChars = [:]; listening = []
        greeting?.cancel(); greeting = nil
        for p in [l, r] {
            p.delegate = self
            if p.state == .connected { p.discoverServices([CBUUID(string: G1Protocol.uartService)]) }
            else { central.connect(p, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true]) }
        }
        // CoreBluetooth never gives up on its own: if the pair doesn't answer, search again.
        let thisAttempt = attempt
        Task {
            try? await Task.sleep(for: .seconds(15))
            guard self.state == .connecting, self.attempt == thisAttempt else { return }
            for p in [l, r] { self.central.cancelPeripheralConnection(p) }
            self.peripherals = [:]
            self.connect()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([CBUUID(string: G1Protocol.uartService)])
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            guard wantConnect, side(of: peripheral) != nil else { return }
            state = .failed(error?.localizedDescription ?? "Connection failed")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            guard let side = side(of: peripheral) else { return }
            writeChars[side] = nil
            listening.remove(side)
            greeting?.cancel(); greeting = nil
            imageOnScreen = false
            if wantConnect {
                state = .connecting
                central.connect(peripheral, options: nil)   // reconnect automatically
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: G1Protocol.uartService) })
        else { return }
        peripheral.discoverCharacteristics([CBUUID(string: G1Protocol.uartWrite),
                                            CBUUID(string: G1Protocol.uartNotify)], for: service)
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        MainActor.assumeIsolated {
            guard let side = side(of: peripheral) else { return }
            for ch in service.characteristics ?? [] {
                if ch.uuid == CBUUID(string: G1Protocol.uartWrite) { writeChars[side] = ch }
                if ch.uuid == CBUUID(string: G1Protocol.uartNotify) { peripheral.setNotifyValue(true, for: ch) }
            }
            checkReady()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        MainActor.assumeIsolated {
            guard let side = side(of: peripheral), characteristic.uuid == CBUUID(string: G1Protocol.uartNotify) else { return }
            if characteristic.isNotifying { listening.insert(side) } else { listening.remove(side) }
            if let error { dlog("BLE \(side) notifications: \(error.localizedDescription)") }
            checkReady()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard let data = characteristic.value else { return }
        MainActor.assumeIsolated {
            if let side = side(of: peripheral) { handle(data, from: side) }
        }
    }
}
