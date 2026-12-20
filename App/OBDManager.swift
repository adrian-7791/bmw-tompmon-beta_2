import Foundation
import CoreBluetooth
import ActivityKit
import UserNotifications

enum ConnState { case disconnected, connecting, connected }

final class OBDManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var conn: ConnState = .disconnected {
        didSet { if conn != oldValue { pushActivity(force: true) } }
    }
    @Published var detail = "Deconectat · apasă Conectare"
    @Published var ecuOK = false
    @Published var coolant = -1
    @Published var oil = -1
    @Published var trans = -1
    @Published var voltage: Double? = nil
    @Published var boost: Double? = nil
    @Published var boostNA = false
    @Published var warm = false
    @Published var paused = false
    @Published var terminalLog = ""
    @Published var oilTarget: Int { didSet { UserDefaults.standard.set(oilTarget, forKey: "oilTarget") } }
    @Published var coolantTarget: Int { didSet { UserDefaults.standard.set(coolantTarget, forKey: "coolantTarget") } }
    @Published var transTarget: Int { didSet { UserDefaults.standard.set(transTarget, forKey: "transTarget") } }

    var statusLine: String {
        if conn == .connected {
            return ecuOK ? "vLinker BM+ OK · mașina răspunde" : "vLinker BM+ OK · mașina nu răspunde (contact oprit?)"
        }
        return detail
    }

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var buffer = ""
    private var current = ""
    private var rawPending: String?
    private var initQueue: [String] = []
    private var queue: [String] = []
    private var lastSent = Date()
    private var lastResponse = Date()
    private var lastUpdate = Date.distantPast
    private var initStarted = false
    private var keepAlive = false
    private var manualDisconnect = true
    private var watchdog: Timer?
    private var activity: Activity<OBDAttributes>?
    private var baro = 101
    private var lastMap = -1

    private let roundInterval = 0.6
    private var roundStart = Date.distantPast
    private var roundCount = 0
    private var waiting = false
    private var egsAwake = false
    private var egsFails = 0
    private var debugRoundsLeft = 3

    private let cmdWakeEGS = "STPX H:6F1, D:18 02 10 03, R:1"
    private let cmdReadEGS = "STPX H:6F1, D:18 05 22 DA 12 DA 25, R:1"

    private func log(_ text: String) {
        DispatchQueue.main.async {
            self.terminalLog += text + "\n"
            if self.terminalLog.count > 8000 {
                self.terminalLog = String(self.terminalLog.suffix(6000))
            }
        }
    }

    private func buildRound() -> [String] {
        roundCount += 1
        var r: [String] = []

        if !egsAwake {
            r.append(cmdWakeEGS)
        }
        r.append(cmdReadEGS)
        r.append("0105")

        if roundCount % 5 == 1 {
            r += ["ATRV", "010B", "0133"]
        }
        return r
    }

    override init() {
        let d = UserDefaults.standard
        oilTarget = d.object(forKey: "oilTarget") as? Int ?? 100
        coolantTarget = d.object(forKey: "coolantTarget") as? Int ?? 91
        transTarget = d.object(forKey: "transTarget") as? Int ?? 40
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        activity = Activity<OBDAttributes>.activities.first
        startWatchdog()
    }

    // MARK: - Comenzi manuale Conectare / Deconectare / Pauză
    func connect() {
        manualDisconnect = false
        debugRoundsLeft = 3
        startScan()
    }

    func disconnect() {
        manualDisconnect = true
        central.stopScan()
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        resetSessionState()
        conn = .disconnected
        detail = "Deconectat"
        log("[BLE] Deconectat manual")
    }

    func toggleConnection() {
        if conn == .disconnected { connect() } else { disconnect() }
    }

    func setPaused(_ value: Bool) {
        paused = value
        if !paused && conn == .connected {
            sendNext()
        }
    }

    private func resetSessionState() {
        writeChar = nil
        current = ""
        initQueue = []
        queue = []
        rawPending = nil
        keepAlive = false
        initStarted = false
        waiting = false
        egsAwake = false
        egsFails = 0
        buffer = ""
        ecuOK = false
        coolant = -1
        oil = -1
        trans = -1
        voltage = nil
        boost = nil
    }

    // MARK: - Conectare BLE (vLinker BM-IOS)
    func startScan() {
        guard central.state == .poweredOn else {
            conn = .disconnected
            detail = "Bluetooth oprit"
            return
        }
        manualDisconnect = false
        conn = .connecting
        if let idStr = UserDefaults.standard.string(forKey: "adapterID"),
           let uuid = UUID(uuidString: idStr),
           let known = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            peripheral = known
            known.delegate = self
            detail = "Conectare la vLinker BM+..."
            log("[BLE] Conectare la UUID salvat...")
            central.connect(known, options: nil)
        } else {
            detail = "Caut vLinker BM+..."
            log("[BLE] Scanez după vLinker...")
        }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func reconnect() {
        UserDefaults.standard.removeObject(forKey: "adapterID")
        manualDisconnect = true
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil
        resetSessionState()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.connect() }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn {
            if !manualDisconnect { startScan() }
            else { conn = .disconnected; detail = "Bluetooth pregătit · apasă Conectare" }
        } else {
            conn = .disconnected
            detail = "Bluetooth oprit"
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard !manualDisconnect else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        let lower = name.lowercased()
        guard lower.contains("vlinker") || lower.contains("vgate") else { return }
        if let cur = peripheral, cur.state == .connected || cur.state == .connecting { return }
        c.stopScan()
        peripheral = p
        p.delegate = self
        conn = .connecting
        detail = "Conectare la \(name)..."
        log("[BLE] Găsit: \(name)")
        c.connect(p, options: nil)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        UserDefaults.standard.set(p.identifier.uuidString, forKey: "adapterID")
        c.stopScan()
        conn = .connecting
        detail = "vLinker BM+ conectat, caut servicii..."
        log("[BLE] Conectat la \(p.name ?? "vLinker")")
        p.discoverServices(nil)
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        resetSessionState()
        conn = .disconnected
        if manualDisconnect {
            detail = "Deconectat"
            return
        }
        let why = error?.localizedDescription ?? "fără eroare"
        log("[BLE] Deconectat: \(why)")
        detail = "Deconectat (\(why)), reconectez..."
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard !self.manualDisconnect else { return }
            self.conn = .connecting
            c.connect(p, options: nil)
        }
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard !manualDisconnect else { return }
        conn = .connecting
        detail = "Conectare eșuată, reîncerc..."
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            guard !self.manualDisconnect else { return }
            c.connect(p, options: nil)
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] {
            let uuid = s.uuid.uuidString.uppercased()
            if uuid.count == 4 && uuid.hasPrefix("18") { continue }
            log("[BLE] Serviciu descoperit: \(uuid)")
            p.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        let sUUID = s.uuid.uuidString.uppercased()
        for ch in s.characteristics ?? [] {
            let cUUID = ch.uuid.uuidString.uppercased()
            log("[BLE] Char \(cUUID) (serv \(sUUID)) props: \(ch.properties.rawValue)")

            if ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
                p.setNotifyValue(true, for: ch)
            }
            let isPreferredService = sUUID.contains("FFF0") || sUUID.contains("FFE0") || sUUID.contains("BEEF")
            if ch.properties.contains(.write) || ch.properties.contains(.writeWithoutResponse) {
                if writeChar == nil || isPreferredService {
                    writeChar = ch
                }
            }
        }
        if writeChar != nil && !initStarted {
            initStarted = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.beginInit() }
        }
    }

    // MARK: - Inițializare vLinker BM+ (STN) & Coadă comenzi
    private func beginInit() {
        detail = "Inițializare vLinker BM+..."
        log("[INIT] Pornesc secvența STN...")
        initQueue = ["ATZ", "ATE0", "ATL0", "ATS0", "ATH0", "ATSP6", "ATCAF1", "STCSEGR1"]
        waiting = false
        sendNext()
    }

    func sendRaw(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        rawPending = trimmed
        if !waiting { sendNext() }
    }

    private func sendNext() {
        guard !paused, !waiting, let p = peripheral, let ch = writeChar, p.state == .connected else { return }
        var nextCmd: String?
        if let raw = rawPending {
            nextCmd = raw
            rawPending = nil
        } else if !initQueue.isEmpty {
            nextCmd = initQueue.removeFirst()
        } else if !queue.isEmpty {
            nextCmd = queue.removeFirst()
        } else if conn == .connected {
            let now = Date()
            if now.timeIntervalSince(roundStart) >= roundInterval {
                roundStart = now
                if debugRoundsLeft > 0 { debugRoundsLeft -= 1 }
                queue = buildRound()
                if !queue.isEmpty { nextCmd = queue.removeFirst() }
            }
        }
        guard let cmd = nextCmd else { return }
        current = cmd
        waiting = true
        lastSent = Date()
        if debugRoundsLeft > 0 || !initQueue.isEmpty { log("> \(cmd)") }
        let payload = (cmd + "\r").data(using: .utf8)!
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.writeValue(payload, for: ch, type: writeType)
    }

    // MARK: - Recepție date BLE
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let data = ch.value, let str = String(data: data, encoding: .utf8) else { return }
        buffer += str
        while let promptRange = buffer.range(of: ">") {
            let rawChunk = String(buffer[..<promptRange.lowerBound])
            buffer = String(buffer[promptRange.upperBound...])
            let cleaned = rawChunk
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if debugRoundsLeft > 0 || !initQueue.isEmpty { log("< \(cleaned)") }
            handleResponse(cleaned, for: current)
            waiting = false
            lastResponse = Date()
            sendNext()
        }
    }

    // MARK: - Parsare răspunsuri OBD2 & BMW EGS
    private func handleResponse(_ resp: String, for cmd: String) {
        let compact = resp.replacingOccurrences(of: " ", with: "").uppercased()
        if initQueue.isEmpty && conn != .connected && cmd != "" {
            conn = .connected
            detail = "vLinker BM+ conectat"
            log("[INIT] Gata · încep citirea")
        }
        guard !compact.isEmpty,
              !compact.contains("NODATA"),
              !compact.contains("ERROR"),
              !compact.contains("STOPPED"),
              !compact.contains("UNABLETOCONNECT") else {
            if cmd == cmdReadEGS || cmd == cmdWakeEGS {
                egsFails += 1
                if egsFails >= 3 { egsAwake = false }
            }
            return
        }
        if cmd == cmdWakeEGS {
            if compact.contains("5003") { egsAwake = true; egsFails = 0 }
            return
        }
        if cmd == cmdReadEGS {
            var parsedAny = false
            if let transVal = extractByte(after: "62DA12", in: compact) { trans = transVal - 40; parsedAny = true }
            if let oilVal = extractByte(after: "DA25", in: compact) { oil = oilVal - 40; parsedAny = true }
            if parsedAny { egsAwake = true; egsFails = 0; ecuOK = true }
            checkWarmup()
            pushActivity(force: false)
            return
        }
        if cmd == "0105" {
            if let val = extractByte(after: "4105", in: compact) { coolant = val - 40; ecuOK = true }
            checkWarmup()
            pushActivity(force: false)
            return
        }
        if cmd == "ATRV" {
            let numStr = compact.replacingOccurrences(of: "V", with: "")
            if let v = Double(numStr) { voltage = v }
            return
        }
        if cmd == "010B" {
            if let val = extractByte(after: "410B", in: compact) { lastMap = val; updateBoost() }
            return
        }
        if cmd == "0133" {
            if let val = extractByte(after: "4133", in: compact) { baro = val; updateBoost() }
            return
        }
    }

    private func extractByte(after marker: String, in hex: String) -> Int? {
        guard let range = hex.range(of: marker) else { return nil }
        let start = range.upperBound
        guard hex.distance(from: start, to: hex.endIndex) >= 2 else { return nil }
        let end = hex.index(start, offsetBy: 2)
        return Int(hex[start..<end], radix: 16)
    }

    private func updateBoost() {
        guard lastMap >= 0 else { return }
        boost = max(0, Double(lastMap - baro) / 100.0)
    }

    private func checkWarmup() {
        guard oil > 0, coolant > 0, trans > 0 else { return }
        let reached = oil >= oilTarget && coolant >= coolantTarget && trans >= transTarget
        if reached && !warm {
            warm = true
            sendWarmupNotification()
        } else if !reached {
            warm = false
        }
    }

    private func sendWarmupNotification() {
        let content = UNMutableNotificationContent()
        content.title = "Motor și cutie în temperatură"
        content.body = "Ulei: \(oil)°C · Apă: \(coolant)°C · Cutie: \(trans)°C"
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "warmupDone", content: content, trigger: nil))
    }

    // MARK: - Watchdog & Live Activity
    private func startWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let now = Date()
            if self.waiting {
                let timeout = self.current == "ATZ" ? 3.5 : 2.0
                if now.timeIntervalSince(self.lastSent) > timeout { self.waiting = false; self.sendNext() }
            } else if self.conn == .connected && !self.paused {
                self.sendNext()
            }
            if self.ecuOK && now.timeIntervalSince(self.lastResponse) > 5.0 { self.ecuOK = false }
        }
    }

    func startActivity() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if activity != nil { pushActivity(force: true); return }
        let state = OBDAttributes.ContentState(
            coolant: coolant, oil: oil, trans: trans,
            coolantTarget: coolantTarget, oilTarget: oilTarget, transTarget: transTarget,
            connected: conn == .connected
        )
        do {
            activity = try Activity.request(
                attributes: OBDAttributes(name: "BMW TempMon"),
                content: .init(state: state, staleDate: nil),
                pushType: nil
            )
        } catch {
            log("[LiveActivity] Eroare pornire: \(error.localizedDescription)")
        }
    }

    func pushActivity(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastUpdate) >= 1.0 else { return }
        lastUpdate = now
        guard let act = activity else { return }
        let state = OBDAttributes.ContentState(
            coolant: coolant, oil: oil, trans: trans,
            coolantTarget: coolantTarget, oilTarget: oilTarget, transTarget: transTarget,
            connected: conn == .connected
        )
        Task { await act.update(ActivityContent(state: state, staleDate: nil)) }
    }
}
