import SwiftUI
import AppKit
import Network
import Combine
import SQLite3
import Carbon.HIToolbox

// MARK: - 色板

enum Ink {
    static let base   = Color(red: 0.039, green: 0.059, blue: 0.075)
    static let card   = Color(red: 0.078, green: 0.110, blue: 0.133)
    static let cardHi = Color(red: 0.106, green: 0.145, blue: 0.173)
    static let frost  = Color(red: 0.949, green: 0.969, blue: 0.976)   // 近白
    static let mist   = Color(red: 0.686, green: 0.745, blue: 0.776)   // 次级
    static let dim    = Color(red: 0.510, green: 0.576, blue: 0.612)   // 三级
    static let stroke = Color.white.opacity(0.10)
    static let mint   = Color(red: 0.290, green: 0.902, blue: 0.706)
    static let amber  = Color(red: 0.980, green: 0.749, blue: 0.380)
    static let ember  = Color(red: 0.976, green: 0.420, blue: 0.353)
    static let haze   = Color(red: 0.435, green: 0.769, blue: 0.918)
    static let iris   = Color(red: 0.698, green: 0.631, blue: 0.961)
    static let series: [Color] = [mint, haze, amber, iris, ember]
}

// MARK: - 指标

enum MetricKey: String, CaseIterable, Identifiable, Codable {
    case co2, pm25, pm10, eco2, tvoc, ch2o, temperature, humidity, signal
    var id: String { rawValue }

    /// 雷达图的五个轴（不含甲醛与信号）
    static let radarAxes: [MetricKey] = [.co2, .pm25, .tvoc, .temperature, .humidity]
    /// 网格里的小指标
    static let gridKeys: [MetricKey] = [.pm25, .pm10, .tvoc, .eco2, .ch2o, .temperature, .humidity, .signal]
    /// 菜单栏的排列顺序（从主到次）
    static let menuOrder: [MetricKey] = [.co2, .pm25, .pm10, .tvoc, .temperature, .humidity]
    /// 设备实际上报的传感器数量
    static let reportedCount = 8

    var title: String {
        switch self {
        case .co2: return "二氧化碳"
        case .pm25: return "PM2.5"
        case .pm10: return "PM10"
        case .eco2: return "eCO₂"
        case .tvoc: return "TVOC"
        case .ch2o: return "甲醛"
        case .temperature: return "温度"
        case .humidity: return "湿度"
        case .signal: return "WiFi 信号"
        }
    }
    var short: String {
        switch self {
        case .co2: return "CO₂"
        case .eco2: return "eCO₂"
        case .ch2o: return "甲醛"
        case .signal: return "WiFi"
        default: return title
        }
    }
    var unit: String {
        switch self {
        case .co2: return "ppm"
        case .eco2: return "ppm"
        case .pm25, .pm10, .tvoc, .ch2o: return "µg/m³"
        case .temperature: return "°C"
        case .humidity: return "%"
        case .signal: return "dBm"
        }
    }
    var sensorID: String {
        switch self {
        case .co2: return "sensor-daikin_co2_sensor"
        case .pm25: return "sensor-daikin_pm2_5_sensor"
        case .pm10: return "sensor-daikin_pm10_sensor"
        case .eco2: return "sensor-daikin_eco2_sensor"
        case .tvoc: return "sensor-daikin_tvoc_sensor"
        case .ch2o: return "sensor-daikin_ch2o_sensor"
        case .temperature: return "sensor-daikin_temperature_sensor"
        case .humidity: return "sensor-daikin_humidity_sensor"
        case .signal: return "sensor-daikin_signal"
        }
    }
    var decimals: Int { self == .temperature ? 1 : 0 }

    /// 菜单栏用的极短标签
    var menuLabel: String {
        switch self {
        case .co2: return "CO₂"
        case .pm25: return "PM2.5"
        case .pm10: return "PM10"
        case .eco2: return "eCO₂"
        case .tvoc: return "TVOC"
        case .ch2o: return "甲醛"
        case .temperature: return "温度"
        case .humidity: return "湿度"
        case .signal: return "信号"
        }
    }

    func status(_ v: Double) -> (text: String, color: Color) {
        switch self {
        case .co2:
            if v < 800 { return ("空气清新", Ink.mint) }
            if v < 1000 { return ("尚可", Ink.mint) }
            if v < 1500 { return ("该通风了", Ink.amber) }
            return ("空气差", Ink.ember)
        case .eco2:
            if v < 800 { return ("空气清新", Ink.mint) }
            if v < 1000 { return ("尚可", Ink.mint) }
            if v < 1500 { return ("该通风了", Ink.amber) }
            return ("空气差", Ink.ember)
        case .pm25, .pm10:
            if v < 35 { return ("优", Ink.mint) }
            if v < 75 { return ("良", Ink.amber) }
            if v < 115 { return ("轻度污染", Ink.amber) }
            return ("污染", Ink.ember)
        case .tvoc:
            if v < 300 { return ("优", Ink.mint) }
            if v < 600 { return ("良", Ink.amber) }
            return ("偏高", Ink.ember)
        case .ch2o:
            if v < 80 { return ("优", Ink.mint) }
            if v < 100 { return ("临界", Ink.amber) }
            return ("超标", Ink.ember)
        case .temperature:
            if v < 18 { return ("偏冷", Ink.amber) }
            if v <= 26 { return ("舒适", Ink.mint) }
            return ("偏热", Ink.amber)
        case .humidity:
            if (40...60).contains(v) { return ("舒适", Ink.mint) }
            if v >= 70 { return ("潮湿", Ink.amber) }
            if v > 60 { return ("偏湿", Ink.amber) }
            if v >= 40 { return ("舒适", Ink.mint) }
            if v >= 30 { return ("偏干", Ink.amber) }
            return ("干燥", Ink.amber)
        case .signal:
            if v >= -60 { return ("强", Ink.mint) }
            if v >= -70 { return ("良", Ink.mint) }
            if v >= -80 { return ("弱", Ink.amber) }
            return ("很差", Ink.ember)
        }
    }

    func health(_ v: Double) -> Double {
        switch self {
        case .co2: return 1 - clamp((v - 400) / 1600)
        case .pm25, .pm10: return 1 - clamp(v / 150)
        case .eco2: return 1 - clamp((v - 400) / 1600)
        case .tvoc: return 1 - clamp(v / 1000)
        case .ch2o: return 1 - clamp(v / 120)
        case .temperature: return 1 - min(abs(v - 22) / 12, 1)
        case .humidity: return 1 - min(abs(v - 50) / 35, 1)
        case .signal: return 1 - clamp((abs(v) - 40) / 50)
        }
    }
    private func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
}

struct Sample: Codable {
    var t: Double
    var v: Double
}

struct Device: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var host: String
    var auto: Bool = false
    var hasCH2O: Bool? = nil
    var alarm: Double? = nil

    var ch2oEnabled: Bool { hasCH2O ?? false }
    var alarmThreshold: Double { alarm ?? 1000 }
}

// MARK: - Store

@MainActor
final class Store: ObservableObject {
    @Published var devices: [Device] = []
    @Published var selectedID: UUID?
    @Published var latest: [UUID: [MetricKey: Double]] = [:]
    @Published var series: [UUID: [MetricKey: [Sample]]] = [:]
    @Published var offline: Set<UUID> = []
    /// 首次连上设备时回调一次
    var onFirstConnect: (() -> Void)?
    @Published var lastUpdate: [UUID: Date] = [:]
    @Published var discovered: [Device] = []
    @Published var switches: [UUID: [String: Bool]] = [:]
    @Published var numbers: [UUID: [String: Double]] = [:]

    /// 用户选择显示哪些指标
    @Published var visible: [MetricKey: Bool] = [:]

    @Published var backgroundPolling: Bool
    @Published var menuOrder: [MetricKey]
    @Published var launchAtLogin: Bool

    private var streams: [UUID: LiveStream] = [:]
    private var reconnects: [UUID: Task<Void, Never>] = [:]
    private var backoff: [UUID: UInt64] = [:]
    private var browser: NWBrowser?
    private let dir: URL
    /// 内存里保留 24 小时（曲线最大窗口），更久的从数据库按需取
    private let memoryWindow: TimeInterval = 24 * 3600
    private var db: HistoryDB = HistoryDB(path: "/dev/null")
    private var longCache: [String: (at: Date, data: [Sample])] = [:]
    private var maintainTask: Task<Void, Never>?

    @Published var retentionDays: Int

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        dir = base.appendingPathComponent("AirDeck", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let d = UserDefaults.standard
        backgroundPolling = d.object(forKey: "bgPolling") as? Bool ?? true
        if let raw = d.array(forKey: "menuOrder") as? [String] {
            let order = raw.compactMap(MetricKey.init(rawValue:))
            menuOrder = order + MetricKey.menuOrder.filter { !order.contains($0) }
        } else {
            menuOrder = MetricKey.menuOrder
        }
        launchAtLogin = LoginItem.isEnabled()

        retentionDays = d.object(forKey: "retentionDays") as? Int ?? 7

        var vis: [MetricKey: Bool] = [:]
        for k in MetricKey.allCases {
            // eCO₂ 是 SGP30 推算值，受干扰大，默认关掉
            vis[k] = d.object(forKey: "visible-\(k.rawValue)") as? Bool ?? (k != .eco2)
        }
        visible = vis

        db = HistoryDB(path: dir.appendingPathComponent("history.sqlite").path)
        load()
        // 启动时先按「未确认」处理，第一次成功轮询前不显示旧数据
        offline = Set(devices.map(\.id))
        if selectedID == nil { selectedID = devices.first?.id }
        start()
    }

    // MARK: 持久化

    private var devicesFile: URL { dir.appendingPathComponent("devices.json") }
    private func legacyHistoryFile(_ id: UUID) -> URL {
        dir.appendingPathComponent("history-\(id.uuidString).json")
    }

    private func load() {
        if let d = try? Data(contentsOf: devicesFile),
           let list = try? JSONDecoder().decode([Device].self, from: d) {
            devices = list
        }
        for dev in devices {
            migrateLegacyHistory(dev)
            var m: [MetricKey: [Sample]] = [:]
            let from = Date().timeIntervalSince1970 - memoryWindow
            let now = Date().timeIntervalSince1970
            for key in MetricKey.allCases {
                // 6 小时内的原始点 + 更早的分钟聚合，合起来铺满 24 小时窗口
                var rows = db.raw(dev.id, key, from: from, to: now)
                let older = db.aggregated(dev.id, key, from: from, to: now - 6 * 3600)
                if !older.isEmpty {
                    rows = (older + rows).sorted { $0.t < $1.t }
                }
                if !rows.isEmpty { m[key] = rows }
            }
            series[dev.id] = m
            var lat: [MetricKey: Double] = [:]
            for (k, v) in m { lat[k] = v.last?.v }
            latest[dev.id] = lat
        }
    }

    /// 老版本的 history-*.json 一次性导入数据库
    private func migrateLegacyHistory(_ dev: Device) {
        let file = legacyHistoryFile(dev.id)
        guard FileManager.default.fileExists(atPath: file.path),
              let d = try? Data(contentsOf: file),
              let h = try? JSONDecoder().decode([String: [Sample]].self, from: d) else { return }
        for (k, list) in h {
            guard let key = MetricKey(rawValue: k) else { continue }
            for s in list { db.insert(dev.id, key, s.t, s.v) }
        }
        try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("migrated"))
        DebugLog.write("已导入旧历史：\(h.count) 个指标")
    }

    private func saveDevices() {
        if let d = try? JSONEncoder().encode(devices) { try? d.write(to: devicesFile) }
    }

    func saveAll() {
        saveDevices()
        db.vacuumIfNeeded()
    }

    /// 数据维护：原始点压缩成分钟均值，清理过期数据
    private func runMaintenance() {
        longCache.removeAll()
        db.rollup(keepRaw: 6 * 3600)
        db.prune(olderThan: Double(max(retentionDays, 1)) * 86400)
    }

    // MARK: 设备

    func addDevice(name: String, host: String) {
        // 允许带路径：NAS 网关上的第二台起用 192.168.1.10:8420/d/<设备ID>
        var cleaned = host.trimmingCharacters(in: .whitespacesAndNewlines)
        for p in ["http://", "https://"] where cleaned.hasPrefix(p) {
            cleaned.removeFirst(p.count)
        }
        while cleaned.hasSuffix("/") { cleaned.removeLast() }
        guard !cleaned.isEmpty else { return }
        let dev = Device(name: name.isEmpty ? cleaned : name, host: cleaned)
        devices.append(dev)
        selectedID = dev.id
        saveDevices()
        connect(dev)
    }

    func update(_ device: Device) {
        guard let i = devices.firstIndex(where: { $0.id == device.id }) else { return }
        let old = devices[i]
        devices[i] = device
        saveDevices()
        if old.host != device.host { disconnect(device.id); connect(device) }
    }

    func rename(_ device: Device, to name: String) {
        var d = device
        d.name = name.isEmpty ? d.host : name
        update(d)
    }

    func remove(_ device: Device) {
        devices.removeAll { $0.id == device.id }
        latest[device.id] = nil
        series[device.id] = nil
        offline.remove(device.id)
        disconnect(device.id)
        removeMemory(device.id)
        if selectedID == device.id { selectedID = devices.first?.id }
        saveDevices()
    }

    var selectedDevice: Device? { devices.first { $0.id == selectedID } ?? devices.first }

    // MARK: 采集（常连接）

    private func disconnect(_ id: UUID) {
        streams[id]?.stop()
        streams[id] = nil
        reconnects[id]?.cancel()
        reconnects[id] = nil
        backoff[id] = nil
    }

    private func removeMemory(_ id: UUID) {
        latest[id] = nil
        series[id] = nil
        offline.remove(id)
        lastUpdate[id] = nil
        switches[id] = nil
        numbers[id] = nil
        db.delete(id)
    }

    func start() {
        startBrowse()
        if backgroundPolling { for d in devices { connect(d) } }
        runMaintenance()
        maintainTask?.cancel()
        maintainTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 600_000_000_000)
                guard let self else { return }
                await MainActor.run { self.runMaintenance() }
            }
        }
    }

    private func connect(_ device: Device) {
        streams[device.id]?.stop()
        let stream = LiveStream()
        streams[device.id] = stream
        stream.onLine = { [weak self] line in
            self?.ingest(line, from: device, stream: stream)
        }
        stream.onClose = { [weak self] in
            self?.streamClosed(device, stream: stream)
        }
        stream.start(host: device.host)
        startWatchdog(device, stream: stream)
        Task { await refreshOnce(device) }
    }

    /// 连上了但长时间没有数据，说明连接僵死，主动重连
    private func startWatchdog(_ device: Device, stream: LiveStream) {
        reconnects[device.id]?.cancel()
        reconnects[device.id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, self.streams[device.id] === stream else { return }
                if Date().timeIntervalSince(stream.lastEventAt) > 120 {
                    DebugLog.write("心跳超时，重连 \(device.host)")
                    self.streams[device.id] = nil
                    stream.stop()
                    self.scheduleReconnect(device)
                    return
                }
            }
        }
    }

    private func streamClosed(_ device: Device, stream: LiveStream) {
        guard streams[device.id] === stream else { return }
        streams[device.id] = nil
        offline.insert(device.id)
        scheduleReconnect(device)
    }

    private func scheduleReconnect(_ device: Device) {
        let wait = backoff[device.id] ?? 1
        backoff[device.id] = min(wait * 2, 15)
        reconnects[device.id]?.cancel()
        reconnects[device.id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            guard let self, !Task.isCancelled, self.streams[device.id] == nil else { return }
            self.offline.insert(device.id)
            self.connect(device)
        }
    }

    /// 处理一条 SSE 事件
    private func ingest(_ line: String, from device: Device, stream: LiveStream) {
        guard line.hasPrefix("data:"), line.contains("\"value\"") else { return }
        let json = line.drop(while: { $0 != "{" })
        guard let data = String(json).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["id"] as? String,
              let num = obj["value"] as? NSNumber
        else { return }

        markOnline(device)

        if id.hasPrefix("switch-") {
            var local = switches[device.id] ?? [:]
            local[String(id.dropFirst(7))] = num.boolValue
            switches[device.id] = local
            return
        }
        if id.hasPrefix("number-") {
            var local = numbers[device.id] ?? [:]
            local[String(id.dropFirst(7))] = num.doubleValue
            numbers[device.id] = local
            return
        }
        guard let key = MetricKey.allCases.first(where: { $0.sensorID == id }) else { return }
        guard !(key == .ch2o && !device.ch2oEnabled) else { return }
        var lat = latest[device.id] ?? [:]
        lat[key] = num.doubleValue
        latest[device.id] = lat
        record(device, key, num.doubleValue)
    }

    private func markOnline(_ device: Device) {
        let wasOffline = offline.contains(device.id)
        offline.remove(device.id)
        lastUpdate[device.id] = Date()
        backoff[device.id] = 1
        if wasOffline || lastUpdate[device.id] == nil {
            onFirstConnect?()
            onFirstConnect = nil
        }
        if !UserDefaults.standard.bool(forKey: "thresholdsSeeded") {
            UserDefaults.standard.set(true, forKey: "thresholdsSeeded")
            for (id, v) in Store.recommendedThresholds {
                Task { await setNumber(device, id: id, value: v) }
            }
        }
    }

    /// 记一个采样点：8 秒内的连续值只更新最后一点，避免连接建立时一次性写入一堆
    private func record(_ device: Device, _ key: MetricKey, _ v: Double) {
        let now = Date().timeIntervalSince1970
        var hist = series[device.id] ?? [:]
        var arr = hist[key] ?? []
        if let last = arr.last, now - last.t < 8 {
            arr[arr.count - 1] = Sample(t: last.t, v: v)
        } else {
            arr.append(Sample(t: now, v: v))
        }
        let cutoff = now - memoryWindow
        if arr.count > 80, let first = arr.first, first.t < cutoff {
            arr.removeAll { $0.t < cutoff }
        }
        hist[key] = arr
        series[device.id] = hist
        db.insert(device.id, key, now, v)
    }

    /// 手动触发一次拉取（控制操作后用，等推送也可以，这个更即时）
    func pollOne(_ device: Device) async {
        await refreshOnce(device)
    }

    private func refreshOnce(_ device: Device) async {
        guard let fetched = await fetchValues(host: device.host) else { return }
        if !fetched.metrics.isEmpty || !fetched.switches.isEmpty {
            markOnline(device)
        }
        if !fetched.switches.isEmpty { switches[device.id] = fetched.switches }
        if !fetched.numbers.isEmpty { numbers[device.id] = fetched.numbers }
    }

    // MARK: 取值

    func value(_ key: MetricKey, of device: Device?) -> Double? {
        guard let device else { return nil }
        if key == .ch2o && !device.ch2oEnabled { return nil }
        return latest[device.id]?[key]
    }

    func samples(_ key: MetricKey, of device: Device?, within seconds: TimeInterval) -> [Sample] {
        guard let device else { return [] }
        if key == .ch2o && !device.ch2oEnabled { return [] }
        let now = Date().timeIntervalSince1970
        let all = series[device.id]?[key] ?? []
        if seconds <= memoryWindow {
            return all.filter { $0.t >= now - seconds }
        }
        // 超过内存窗口：分钟聚合 + 最近 6 小时的原始点
        let ck = "\(device.id)-\(key.rawValue)-\(Int(seconds))"
        if let c = longCache[ck], Date().timeIntervalSince(c.at) < 60 { return c.data }
        var pts = db.aggregated(device.id, key, from: now - seconds, to: now)
        let mem = all.filter { $0.t >= now - 6 * 3600 }
        if let cut = mem.first?.t {
            pts.removeAll { $0.t >= cut }
            pts.append(contentsOf: mem)
        }
        let out = Store.downsample(pts, target: 1400)
        longCache[ck] = (Date(), out)
        return out
    }

    /// 按桶保留最小/最大值，点数降下来但尖峰不丢
    static func downsample(_ pts: [Sample], target: Int) -> [Sample] {
        guard pts.count > target * 2 else { return pts }
        let step = max(1, Int(ceil(Double(pts.count) / Double(target))))
        var out: [Sample] = []
        var i = 0
        while i < pts.count {
            let j = min(pts.count, i + step)
            var lo = pts[i], hi = pts[i]
            for k in i..<j {
                if pts[k].v < lo.v { lo = pts[k] }
                if pts[k].v > hi.v { hi = pts[k] }
            }
            if lo.t <= hi.t { out.append(lo); if hi.v != lo.v { out.append(hi) } }
            else { out.append(hi); if hi.v != lo.v { out.append(lo) } }
            i = j
        }
        return out
    }

    func trend(_ key: MetricKey, of device: Device?) -> Double? {
        guard let device, let all = series[device.id]?[key], all.count > 2 else { return nil }
        let cutoff = Date().timeIntervalSince1970 - 600
        let recent = all.filter { $0.t >= cutoff }
        guard let first = recent.first, let last = recent.last, recent.count > 1 else { return nil }
        return last.v - first.v
    }

    // MARK: 设备控制

    func switchState(_ id: String, of device: Device?) -> Bool {
        guard let device else { return false }
        return switches[device.id]?[id] ?? false
    }

    func setSwitch(_ device: Device, id: String, on: Bool) async {
        var local = switches[device.id] ?? [:]
        local[id] = on
        switches[device.id] = local
        _ = await postAction(host: device.host,
                             path: "/switch/\(id)/\(on ? "turn_on" : "turn_off")")
        try? await Task.sleep(nanoseconds: 700_000_000)
        await pollOne(device)
    }

    /// 推荐的指示灯阈值
    static let recommendedThresholds: [String: Double] = [
        "daikin_threshold_co2": 1000,
        "daikin_threshold_pm2_5": 35,
        "daikin_threshold_tvoc": 600,
    ]

    func isVisible(_ key: MetricKey) -> Bool { visible[key] ?? true }

    func setVisible(_ key: MetricKey, _ on: Bool) {
        visible[key] = on
        UserDefaults.standard.set(on, forKey: "visible-\(key.rawValue)")
    }

    var menuMetrics: [MetricKey] { menuOrder.filter { isVisible($0) } }

    func moveMenuMetric(_ key: MetricKey, by delta: Int) {
        guard let i = menuOrder.firstIndex(of: key) else { return }
        let j = i + delta
        guard menuOrder.indices.contains(j) else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            menuOrder.swapAt(i, j)
        }
        UserDefaults.standard.set(menuOrder.map(\.rawValue), forKey: "menuOrder")
    }

    func numberValue(_ id: String, of device: Device?) -> Double? {
        guard let device else { return nil }
        return numbers[device.id]?[id]
    }

    func setNumber(_ device: Device, id: String, value: Double) async {
        var local = numbers[device.id] ?? [:]
        local[id] = value
        numbers[device.id] = local
        _ = await postAction(host: device.host,
                             path: "/number/\(id)/set?value=\(Int(value))")
    }

    func pressButton(_ device: Device, id: String) async {
        _ = await postAction(host: device.host, path: "/button/\(id)/press")
        try? await Task.sleep(nanoseconds: 900_000_000)
        await pollOne(device)
    }

    // MARK: 设置

    func setBackgroundPolling(_ on: Bool) {
        backgroundPolling = on
        UserDefaults.standard.set(on, forKey: "bgPolling")
        if on { for d in devices { connect(d) } }
        else { for d in devices { disconnect(d.id); offline.insert(d.id) } }
    }
    func setRetention(days: Int) {
        retentionDays = days
        UserDefaults.standard.set(days, forKey: "retentionDays")
        longCache.removeAll()
        runMaintenance()
    }

    /// 面板开关：关掉后台采集时，面板一关就断开连接
    func setLive(_ open: Bool) {
        if open {
            for d in devices where streams[d.id] == nil { connect(d) }
        } else if !backgroundPolling {
            for d in devices { disconnect(d.id) }
        }
    }
    func setLaunchAtLogin(_ on: Bool) {
        LoginItem.setEnabled(on)
        launchAtLogin = LoginItem.isEnabled()
    }

    // MARK: mDNS

    private func startBrowse() {
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: "_esphomelib._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var found: [Device] = []
            for r in results {
                if case let .service(name, _, _, _) = r.endpoint {
                    found.append(Device(name: name, host: "\(name).local", auto: true))
                }
            }
            let list = found.sorted { $0.name < $1.name }
            guard let strongSelf = self else { return }
            Task { @MainActor in strongSelf.discovered = list }
        }
        b.start(queue: .main)
        browser = b
    }
}

// MARK: - 开机自启（LaunchAgent）

enum LoginItem {
    static var plistPath: String {
        ("~/Library/LaunchAgents/com.local.airdeck.plist" as NSString).expandingTildeInPath
    }

    static func isEnabled() -> Bool {
        FileManager.default.fileExists(atPath: plistPath)
    }

    static func setEnabled(_ on: Bool) {
        if on {
            let exe = Bundle.main.bundlePath
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key><string>com.local.airdeck</string>
                <key>ProgramArguments</key>
                <array><string>/usr/bin/open</string><string>\(exe)</string></array>
                <key>RunAtLoad</key><true/>
                <key>KeepAlive</key><false/>
            </dict>
            </plist>
            """
            let dir = ("~/Library/LaunchAgents" as NSString).expandingTildeInPath
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? plist.write(toFile: plistPath, atomically: true, encoding: .utf8)
            shell("/bin/launchctl", ["bootout", "gui/\(getuid())", plistPath])
            shell("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plistPath])
        } else {
            shell("/bin/launchctl", ["bootout", "gui/\(getuid())", plistPath])
            try? FileManager.default.removeItem(atPath: plistPath)
        }
    }

    private static func shell(_ launchPath: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }
}

// MARK: - 历史存储（SQLite）

final class HistoryDB {
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.local.airdeck.db")

    init(path: String) {
        sqlite3_open(path, &db)
        exec("PRAGMA journal_mode=WAL;")
        exec("PRAGMA synchronous=NORMAL;")
        exec("CREATE TABLE IF NOT EXISTS raw (dev TEXT, metric TEXT, ts REAL, v REAL);")
        exec("CREATE INDEX IF NOT EXISTS raw_idx ON raw(dev, metric, ts);")
        exec("CREATE TABLE IF NOT EXISTS agg (dev TEXT, metric TEXT, bucket INTEGER, v REAL, mn REAL, mx REAL, PRIMARY KEY(dev, metric, bucket));")
        exec("CREATE INDEX IF NOT EXISTS agg_idx ON agg(dev, metric, bucket);")
    }

    deinit { sqlite3_close(db) }

    private func exec(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    func insert(_ dev: UUID, _ metric: MetricKey, _ t: Double, _ v: Double) {
        let sql = "INSERT INTO raw (dev, metric, ts, v) VALUES (?,?,?,?);"
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(st, 1, (dev.uuidString as NSString).utf8String, -1, nil)
            sqlite3_bind_text(st, 2, (metric.rawValue as NSString).utf8String, -1, nil)
            sqlite3_bind_double(st, 3, t)
            sqlite3_bind_double(st, 4, v)
            sqlite3_step(st)
            sqlite3_finalize(st)
        }
    }

    func delete(_ dev: UUID) {
        queue.async { [weak self] in
            guard let self else { return }
            let id = dev.uuidString
            self.exec("DELETE FROM raw WHERE dev='\(id)';")
            self.exec("DELETE FROM agg WHERE dev='\(id)';")
        }
    }

    /// 原始数据（窗口 ≤ 内存保留期时用）
    func raw(_ dev: UUID, _ metric: MetricKey, from: Double, to: Double) -> [Sample] {
        query("SELECT ts, v FROM raw WHERE dev=? AND metric=? AND ts>=? AND ts<=? ORDER BY ts;",
              dev, metric, from, to)
    }

    /// 分钟聚合数据（长窗口用）。每分钟最多给 3 个点：均值 + 最小 + 最大，尖峰不会被抹平
    func aggregated(_ dev: UUID, _ metric: MetricKey, from: Double, to: Double) -> [Sample] {
        var out: [Sample] = []
        queue.sync { [self] in
            guard let db else { return }
            var st: OpaquePointer?
            let sql = "SELECT bucket, v, mn, mx FROM agg WHERE dev=? AND metric=? AND bucket>=? AND bucket<=? ORDER BY bucket;"
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(st, 1, (dev.uuidString as NSString).utf8String, -1, nil)
            sqlite3_bind_text(st, 2, (metric.rawValue as NSString).utf8String, -1, nil)
            sqlite3_bind_double(st, 3, from)
            sqlite3_bind_double(st, 4, to)
            while sqlite3_step(st) == SQLITE_ROW {
                let b = sqlite3_column_double(st, 0)
                let avg = sqlite3_column_double(st, 1)
                let mn = sqlite3_column_type(st, 2) == SQLITE_NULL ? avg : sqlite3_column_double(st, 2)
                let mx = sqlite3_column_type(st, 3) == SQLITE_NULL ? avg : sqlite3_column_double(st, 3)
                let prev = out.last?.v ?? avg
                // 谁离上一个点近谁先出，曲线不会每桶都来回跳
                if mx == mn {
                    out.append(Sample(t: b + 30, v: avg))
                } else if abs(prev - mx) < abs(prev - mn) {
                    out.append(Sample(t: b + 15, v: mx))
                    out.append(Sample(t: b + 45, v: mn))
                } else {
                    out.append(Sample(t: b + 15, v: mn))
                    out.append(Sample(t: b + 45, v: mx))
                }
            }
            sqlite3_finalize(st)
        }
        return out
    }

    private func query(_ sql: String, _ dev: UUID, _ metric: MetricKey, _ a: Double, _ b: Double) -> [Sample] {
        var out: [Sample] = []
        queue.sync {
            guard let db else { return }
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(st, 1, (dev.uuidString as NSString).utf8String, -1, nil)
            sqlite3_bind_text(st, 2, (metric.rawValue as NSString).utf8String, -1, nil)
            sqlite3_bind_double(st, 3, a)
            sqlite3_bind_double(st, 4, b)
            while sqlite3_step(st) == SQLITE_ROW {
                out.append(Sample(t: sqlite3_column_double(st, 0), v: sqlite3_column_double(st, 1)))
            }
            sqlite3_finalize(st)
        }
        return out
    }

    /// 把 keepRaw 之前的原始点压成分钟均值
    func rollup(keepRaw: TimeInterval) {
        let cut = Date().timeIntervalSince1970 - keepRaw
        queue.async { [weak self] in
            guard let self else { return }
            self.exec("""
            INSERT OR REPLACE INTO agg (dev, metric, bucket, v, mn, mx)
            SELECT dev, metric, CAST(ts/60 AS INTEGER)*60, AVG(v), MIN(v), MAX(v)
            FROM raw WHERE ts < \(Int(cut)) GROUP BY dev, metric, CAST(ts/60 AS INTEGER);
            """)
            self.exec("DELETE FROM raw WHERE ts < \(Int(cut));")
        }
    }

    func prune(olderThan: TimeInterval) {
        let cut = Date().timeIntervalSince1970 - olderThan
        queue.async { [weak self] in
            self?.exec("DELETE FROM raw WHERE ts < \(Int(cut));")
            self?.exec("DELETE FROM agg WHERE bucket < \(Int(cut));")
        }
    }

    func vacuumIfNeeded() {
        queue.async { [weak self] in
            guard let self else { return }
            self.exec("PRAGMA wal_checkpoint(TRUNCATE);")
        }
    }
}

// MARK: - 常连接（一条 SSE 长连接，断了自动重连）

final class LiveStream {
    private var process: Process?
    private let pipe = Pipe()
    private var buffer = Data()
    private var stopped = false
    private let lock = NSLock()

    var onLine: ((String) -> Void)?
    var onClose: (() -> Void)?
    private(set) var lastEventAt = Date()

    func start(host: String) {
        lock.lock(); defer { lock.unlock() }
        guard process == nil, !stopped else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        // -m 0：不设超时，连上就一直收
        p.arguments = ["-s", "-N", "--no-buffer", "-m", "0", "http://\(host)/events"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        process = p

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else { return }
            self.consume(data)
        }
        p.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.pipe.fileHandleForReading.readabilityHandler = nil
            self.lock.lock(); self.process = nil; self.lock.unlock()
            DispatchQueue.main.async { self.onClose?() }
        }
        do {
            try p.run()
        } catch {
            DebugLog.write("stream 启动失败：\(error)")
            process = nil
            DispatchQueue.main.async { self.onClose?() }
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        let p = process
        process = nil
        lock.unlock()
        pipe.fileHandleForReading.readabilityHandler = nil
        p?.terminate()
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let idx = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<idx]
            buffer.removeSubrange(buffer.startIndex...idx)
            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            if line.hasPrefix("data:") { lastEventAt = Date() }
            DispatchQueue.main.async { [weak self] in self?.onLine?(line) }
        }
        if buffer.count > 262_144 { buffer.removeAll(keepingCapacity: true) }
    }
}

// MARK: - 网络

struct FetchedState {
    var metrics: [MetricKey: Double] = [:]
    var switches: [String: Bool] = [:]
    var numbers: [String: Double] = [:]
}

enum DebugLog {
    static let url = URL(fileURLWithPath: "/tmp/airdeck.log")
    static func write(_ msg: String) {
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(msg)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(line.data(using: .utf8) ?? Data())
            try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// 用系统 curl 抓一次 /events。某些系统策略会拦 URLSession 的局域网访问，curl 不受影响。
/// URLSession 被系统的本地网络策略挡住过，就记住改用 curl，免得每次白等 5 秒
enum NetMode { static var preferCurl = false }

func fetchValuesViaCurl(host: String) async -> FetchedState? {
    await Task.detached(priority: .utility) { () -> FetchedState? in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = ["-s", "-N", "-m", "6", "http://\(host)/events"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            DebugLog.write("curl spawn failed: \(error)")
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
        var out = FetchedState()
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("data:") && line.contains("\"value\"") else { continue }
            let json = line.drop(while: { $0 != "{" })
            guard let d = String(json).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let id = obj["id"] as? String,
                  let num = obj["value"] as? NSNumber
            else { continue }
            if id.hasPrefix("switch-") {
                out.switches[String(id.dropFirst(7))] = num.boolValue
            } else if id.hasPrefix("number-") {
                out.numbers[String(id.dropFirst(7))] = num.doubleValue
            } else if let key = MetricKey.allCases.first(where: { $0.sensorID == id }) {
                out.metrics[key] = num.doubleValue
            }
        }

        return out.metrics.isEmpty && out.switches.isEmpty ? nil : out
    }.value
}

func fetchValues(host: String) async -> FetchedState? {
    if NetMode.preferCurl { return await fetchValuesViaCurl(host: host) }
    guard let url = URL(string: "http://\(host)/events") else { return nil }
    var req = URLRequest(url: url)
    req.timeoutInterval = 12
    req.cachePolicy = .reloadIgnoringLocalCacheData
    do {
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        let readTask = Task { () -> FetchedState in
            var out = FetchedState()
            for try await line in bytes.lines {
                if Task.isCancelled { break }
                guard line.hasPrefix("data:"), line.contains("\"value\"") else { continue }
                let json = line.drop(while: { $0 != "{" })
                guard let data = String(json).data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = obj["id"] as? String,
                      let num = obj["value"] as? NSNumber
                else { continue }
                if id.hasPrefix("switch-") {
                    out.switches[String(id.dropFirst(7))] = num.boolValue
                } else if id.hasPrefix("number-") {
                    out.numbers[String(id.dropFirst(7))] = num.doubleValue
                } else if let key = MetricKey.allCases.first(where: { $0.sensorID == id }) {
                    out.metrics[key] = num.doubleValue
                }
                if out.metrics.count >= MetricKey.reportedCount && !out.switches.isEmpty && out.numbers.count >= 3 { break }
            }
            return out
        }
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            readTask.cancel()
        }
        let values = try await readTask.value
        timeout.cancel()
        return values
    } catch {
        DebugLog.write("URLSession 被拦截，改用 curl：\(error.localizedDescription)")
        NetMode.preferCurl = true
        return await fetchValuesViaCurl(host: host)
    }
}

/// 用 curl 取一段文本（局域网里 URLSession 常被本地网络策略拦住，curl 不受影响）
func curlText(_ urlString: String) async -> String? {
    await Task.detached(priority: .utility) { () -> String? in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = ["-s", "-m", "6", urlString]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }.value
}

/// 用 curl 发一个请求，返回 HTTP 状态码（0 表示失败）
func curlStatus(_ urlString: String, method: String = "POST") async -> Int {
    await Task.detached(priority: .userInitiated) { () -> Int in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = ["-s", "-o", "/dev/null", "-w", "%{http_code}",
                       "-m", "8", "-X", method, urlString]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return 0 }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let code = Int(String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        return code
    }.value
}

func postAction(host: String, path: String) async -> Bool {
    let urlString = "http://\(host)\(path)"
    if NetMode.preferCurl {
        let code = await curlStatus(urlString)
        if code >= 200 && code < 400 { return true }
    }
    guard let url = URL(string: urlString) else { return false }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.timeoutInterval = 7
    do {
        let (_, resp) = try await URLSession.shared.data(for: req)
        if let code = (resp as? HTTPURLResponse)?.statusCode, code < 400 { return true }
    } catch {
        NetMode.preferCurl = true
    }
    let code = await curlStatus(urlString)
    return code >= 200 && code < 400
}

func fmt(_ v: Double, _ decimals: Int) -> String {
    if decimals == 0 { return String(Int(v.rounded())) }
    return String(format: "%.\(decimals)f", v)
}

// MARK: - 基础组件

struct Hairline: View {
    var body: some View {
        Rectangle().fill(Ink.stroke).frame(height: 0.5)
    }
}

struct BreatheGlow: View {
    let color: Color
    var radius: CGFloat = 300
    @State private var on = false
    var body: some View {
        RadialGradient(colors: [color.opacity(on ? 0.20 : 0.07), .clear],
                       center: .center, startRadius: 0, endRadius: radius)
        .animation(.easeInOut(duration: 7).repeatForever(autoreverses: true), value: on)
        .onAppear { on = true }
        .allowsHitTesting(false)
    }
}

struct RingGauge: View {
    let value: Double?
    let color: Color
    private let sweep: Double = 270
    private let startAngle: Double = 135

    var body: some View {
        Canvas { ctx, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 16
            let lineW: CGFloat = 12

            var track = Path()
            track.addArc(center: center, radius: radius,
                         startAngle: .degrees(startAngle),
                         endAngle: .degrees(startAngle + sweep),
                         clockwise: false)
            ctx.stroke(track, with: .color(.white.opacity(0.08)),
                       style: StrokeStyle(lineWidth: lineW, lineCap: .round))

            guard let value else { return }
            let t = min(max((value - 400) / 1600, 0), 1)
            let endA = startAngle + sweep * t
            var prog = Path()
            prog.addArc(center: center, radius: radius,
                        startAngle: .degrees(startAngle),
                        endAngle: .degrees(endA),
                        clockwise: false)
            ctx.stroke(prog, with: .color(color.opacity(0.30)),
                       style: StrokeStyle(lineWidth: lineW + 10, lineCap: .round))
            ctx.stroke(prog, with: .linearGradient(
                Gradient(colors: [Ink.mint, color]),
                startPoint: CGPoint(x: 0, y: size.height),
                endPoint: CGPoint(x: size.width, y: 0)),
                       style: StrokeStyle(lineWidth: lineW, lineCap: .round))

            let rad = endA * .pi / 180
            let p = CGPoint(x: center.x + radius * CGFloat(cos(rad)),
                            y: center.y + radius * CGFloat(sin(rad)))
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - 13, y: p.y - 13, width: 26, height: 26)),
                     with: .color(color.opacity(0.20)))
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - 5.5, y: p.y - 5.5, width: 11, height: 11)),
                     with: .color(.white))
        }
    }
}

struct Sparkline: View {
    let samples: [Sample]
    let color: Color
    /// 给了指标就把小曲线也按阈值分段上色（和网页/大图一致）
    var key: MetricKey? = nil
    var lineWidth: CGFloat = 1.9
    var filled: Bool = true
    /// 横轴时间跨度；给了就按真实时间铺开，没给就按点的顺序
    var span: TimeInterval? = nil
    /// 小图上默认做轻微平滑，避免几像素内的高频抖动糊成一片
    var smooth: Bool = true

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                guard samples.count > 1 else {
                    var p = Path()
                    p.move(to: CGPoint(x: 0, y: size.height * 0.62))
                    p.addLine(to: CGPoint(x: size.width, y: size.height * 0.62))
                    ctx.stroke(p, with: .color(color.opacity(0.25)),
                               style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
                    return
                }
                let (yLo, yHi) = Sparkline.robustRange(samples)
                let span = self.span
                let end = samples.last!.t
                let start = span.map { end - $0 } ?? samples.first!.t
                let width = Swift.max(end - start, 0.001)

                func pt(_ smp: Sample) -> CGPoint {
                    let fx = (smp.t - start) / width
                    let x = size.width * CGFloat(min(max(fx, 0), 1))
                    let fv = (min(max(smp.v, yLo), yHi) - yLo) / (yHi - yLo)
                    let y = size.height - size.height * CGFloat(fv)
                    return CGPoint(x: x, y: y)
                }

                // 按屏幕像素分桶：桶内的点取平均，点数再多也只会画出一条顺滑的线
                let raw = samples.map(pt)
                let pts = smooth ? Sparkline.reduce(raw, bucket: 4) : raw

                if let key, pts.count > 1 {
                    // 按阈值分段：用 y 反推数值，越过阈值那段当场换色
                    func val(atY y: CGFloat) -> Double {
                        let fv = 1 - Double(y / Swift.max(size.height, 1))
                        return yLo + (yHi - yLo) * min(max(fv, 0), 1)
                    }
                    func segColor(_ i: Int) -> Color {
                        key.status(val(atY: (pts[i - 1].y + pts[i].y) / 2)).color
                    }
                    var runs: [(s: Int, e: Int, color: Color)] = []
                    var start = 0
                    var cur = segColor(1)
                    for i in 2..<pts.count {
                        let c = segColor(i)
                        if c != cur {
                            runs.append((start, i - 1, cur))
                            start = i - 1
                            cur = c
                        }
                    }
                    runs.append((start, pts.count - 1, cur))
                    if runs.count > 400 { runs = [(0, pts.count - 1, color)] }

                    for r in runs {
                        let sub = Array(pts[r.s...r.e])
                        let p = smooth ? Sparkline.curve(sub) : Sparkline.polyline(sub)
                        if filled {
                            var f = p
                            f.addLine(to: CGPoint(x: pts[r.e].x, y: size.height))
                            f.addLine(to: CGPoint(x: pts[r.s].x, y: size.height))
                            f.closeSubpath()
                            ctx.fill(f, with: .linearGradient(
                                Gradient(colors: [r.color.opacity(0.28), r.color.opacity(0.0)]),
                                startPoint: .init(x: 0, y: 0),
                                endPoint: .init(x: 0, y: size.height)))
                        }
                        ctx.stroke(p, with: .color(r.color.opacity(0.28)),
                                   style: StrokeStyle(lineWidth: lineWidth + 3, lineCap: .round, lineJoin: .round))
                        ctx.stroke(p, with: .color(r.color),
                                   style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
                    }

                    let p = pts.last ?? .zero
                    let lastColor = key.status(samples.last!.v).color
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)),
                             with: .color(lastColor.opacity(0.22)))
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)),
                             with: .color(lastColor))
                } else {
                    let path = smooth ? Sparkline.curve(pts) : Sparkline.polyline(pts)

                    if filled {
                        var fill = path
                        fill.addLine(to: CGPoint(x: size.width, y: size.height))
                        fill.addLine(to: CGPoint(x: 0, y: size.height))
                        fill.closeSubpath()
                        ctx.fill(fill, with: .linearGradient(
                            Gradient(colors: [color.opacity(0.28), color.opacity(0.0)]),
                            startPoint: .init(x: 0, y: 0),
                            endPoint: .init(x: 0, y: size.height)))
                    }

                    ctx.stroke(path, with: .color(color.opacity(0.28)),
                               style: StrokeStyle(lineWidth: lineWidth + 3, lineCap: .round, lineJoin: .round))
                    ctx.stroke(path, with: .color(color),
                               style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))

                    let p = pts.last ?? .zero
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)),
                             with: .color(color.opacity(0.22)))
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)),
                             with: .color(color))
                }
            }
        }
    }

    /// 每 bucket 像素归并成一个平均点；点数远多于像素时才真正起作用
    static func reduce(_ pts: [CGPoint], bucket: CGFloat) -> [CGPoint] {
        guard pts.count > 3, bucket > 0 else { return pts }
        var out: [CGPoint] = []
        var sumX: CGFloat = 0, sumY: CGFloat = 0, n = 0
        var startX = pts[0].x
        for p in pts {
            if p.x - startX > bucket, n > 0 {
                out.append(CGPoint(x: sumX / CGFloat(n), y: sumY / CGFloat(n)))
                sumX = 0; sumY = 0; n = 0
                startX = p.x
            }
            sumX += p.x; sumY += p.y; n += 1
        }
        if n > 0 { out.append(CGPoint(x: sumX / CGFloat(n), y: sumY / CGFloat(n))) }
        return out
    }

    static func polyline(_ pts: [CGPoint]) -> Path {
        var p = Path()
        for (i, pt) in pts.enumerated() {
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }

    /// Catmull-Rom 转三次贝塞尔，让折线拐角变圆润但不过冲
    static func curve(_ pts: [CGPoint]) -> Path {
        var p = Path()
        guard pts.count > 2 else { return polyline(pts) }
        p.move(to: pts[0])
        for i in 0..<(pts.count - 1) {
            let p0 = pts[max(i - 1, 0)]
            let p1 = pts[i]
            let p2 = pts[i + 1]
            let p3 = pts[min(i + 2, pts.count - 1)]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            p.addCurve(to: p2, control1: c1, control2: c2)
        }
        return p
    }

    /// 用 5%–95% 分位裁掉异常值，避免一个坏读数把整条曲线压平
    static func robustRange(_ samples: [Sample]) -> (Double, Double) {
        let vs = samples.map(\.v).sorted()
        guard vs.count > 4 else {
            let lo = vs.first ?? 0, hi = vs.last ?? 1
            let pad = Swift.max((hi - lo) * 0.2, 0.5)
            return (lo - pad, hi + pad)
        }
        let lo = vs[Int(Double(vs.count - 1) * 0.05)]
        let hi = vs[Int(Double(vs.count - 1) * 0.95)]
        var span = hi - lo
        if span < 0.001 { span = Swift.max(abs(hi) * 0.02, 1) }
        let pad = span * 0.18
        return (lo - pad, hi + pad)
    }
}

// MARK: - 带坐标轴的大图

struct MetricChart: View {
    let samples: [Sample]
    let key: MetricKey
    let color: Color
    let unit: String
    let decimals: Int
    @Binding var span: TimeInterval
    var minSpan: TimeInterval = 600
    var maxSpan: TimeInterval = 86400

    @State private var hoverX: CGFloat?
    @State private var pinchBase: TimeInterval?
    @State private var hoverWork = DispatchWorkItem?.none

    /// 鼠标横坐标 → 最近的采样点
    private func nearest(_ x: CGFloat, _ plot: CGRect) -> Sample? {
        guard !samples.isEmpty, plot.width > 1 else { return nil }
        let now = Date().timeIntervalSince1970
        let t0 = now - span
        let f = Double((x - plot.minX) / plot.width)
        let t = t0 + span * min(max(f, 0), 1)
        var best = samples[0]
        var d = abs(best.t - t)
        for smp in samples where abs(smp.t - t) < d {
            best = smp; d = abs(smp.t - t)
        }
        return best
    }

    var body: some View {
        Canvas { ctx, size in
            let leftPad: CGFloat = 40
            let bottomPad: CGFloat = 20
            let plot = CGRect(x: leftPad, y: 6,
                              width: Swift.max(size.width - leftPad - 8, 1),
                              height: Swift.max(size.height - bottomPad - 6, 1))

            let (yLo, yHi) = Sparkline.robustRange(samples)
            let rawHi = samples.map(\.v).max() ?? yHi
            let rawLo = samples.map(\.v).min() ?? yLo
            let now = Date().timeIntervalSince1970
            let t0 = now - span

            // 横向网格 + 纵轴刻度
            let rows = 4
            for i in 0...rows {
                let frac = Double(i) / Double(rows)
                let y = plot.minY + plot.height * (1 - CGFloat(frac))
                var p = Path()
                p.move(to: CGPoint(x: plot.minX, y: y))
                p.addLine(to: CGPoint(x: plot.maxX, y: y))
                ctx.stroke(p, with: .color(Ink.stroke.opacity(0.85)), lineWidth: 0.6)
                let val = yLo + (yHi - yLo) * frac
                ctx.draw(Text(fmt(val, decimals))
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundColor(Ink.dim),
                         at: CGPoint(x: plot.minX - 6, y: y), anchor: .trailing)
            }

            // 纵向网格 + 时间刻度
            let cols = 3
            for i in 0...cols {
                let frac = Double(i) / Double(cols)
                let x = plot.minX + plot.width * CGFloat(frac)
                var p = Path()
                p.move(to: CGPoint(x: x, y: plot.minY))
                p.addLine(to: CGPoint(x: x, y: plot.maxY))
                ctx.stroke(p, with: .color(Ink.stroke.opacity(0.55)), lineWidth: 0.6)
                let t = t0 + span * frac
                let label = Date(timeIntervalSince1970: t).formatted(date: .omitted, time: .shortened)
                ctx.draw(Text(label)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Ink.dim),
                         at: CGPoint(x: x, y: plot.maxY + 10),
                         anchor: i == 0 ? .leading : (i == cols ? .trailing : .center))
            }

            guard samples.count > 1 else {
                ctx.draw(Text("还没有足够的记录").font(.system(size: 11)).foregroundColor(Ink.dim),
                         at: CGPoint(x: plot.midX, y: plot.midY), anchor: .center)
                return
            }

            func pt(_ smp: Sample) -> CGPoint {
                let fx = (smp.t - t0) / span
                let x = plot.minX + plot.width * CGFloat(min(max(fx, 0), 1))
                let fv = (min(max(smp.v, yLo), yHi) - yLo) / (yHi - yLo)
                let y = plot.maxY - plot.height * CGFloat(fv)
                return CGPoint(x: x, y: y)
            }

            // 按阈值分段上色：曲线越过阈值的那一段当场换色，
            // 正常那一段保持绿色，不再让整条线跟着“当前值”变一个颜色。
            var runs: [(s: Int, e: Int, color: Color)] = []
            func segColor(_ i: Int) -> Color {
                key.status((samples[i - 1].v + samples[i].v) / 2).color
            }
            var start = 0
            var cur = segColor(1)
            for i in 2..<samples.count {
                let c = segColor(i)
                if c != cur {
                    runs.append((start, i - 1, cur))
                    start = i - 1
                    cur = c
                }
            }
            runs.append((start, samples.count - 1, cur))
            if runs.count > 600 { runs = [(0, samples.count - 1, color)] }  // 极端抖动时退回单色

            // 折线直接连点，保留每个采样点的真实起伏；逐段画区域和线
            for r in runs {
                var seg = Path()
                for i in r.s...r.e {
                    let p = pt(samples[i])
                    if i == r.s { seg.move(to: p) } else { seg.addLine(to: p) }
                }
                var fill = seg
                fill.addLine(to: CGPoint(x: pt(samples[r.e]).x, y: plot.maxY))
                fill.addLine(to: CGPoint(x: pt(samples[r.s]).x, y: plot.maxY))
                fill.closeSubpath()
                ctx.fill(fill, with: .linearGradient(
                    Gradient(colors: [r.color.opacity(0.26), r.color.opacity(0.0)]),
                    startPoint: .init(x: 0, y: plot.minY),
                    endPoint: .init(x: 0, y: plot.maxY)))

                ctx.stroke(seg, with: .color(r.color.opacity(0.3)),
                           style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                ctx.stroke(seg, with: .color(r.color),
                           style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }

            // 采样点：点少的时候把每一点都画出来，能看清是每 15 秒一个点
            if samples.count <= 120 {
                for smp in samples {
                    let p = pt(smp)
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - 1.6, y: p.y - 1.6, width: 3.2, height: 3.2)),
                             with: .color(key.status(smp.v).color))
                }
            }

            let lastSmp = samples.last!
            let lastColor = key.status(lastSmp.v).color
            let last = pt(lastSmp)
            ctx.fill(Path(ellipseIn: CGRect(x: last.x - 5, y: last.y - 5, width: 10, height: 10)),
                     with: .color(lastColor.opacity(0.2)))
            ctx.fill(Path(ellipseIn: CGRect(x: last.x - 2.5, y: last.y - 2.5, width: 5, height: 5)),
                     with: .color(lastColor))

            // 超出坐标范围的读数不隐藏：在顶部/底部画三角标记，并标出真实峰值
            if rawHi > yHi {
                for smp in samples where smp.v > yHi {
                    let x = pt(smp).x
                    var tri = Path()
                    tri.move(to: CGPoint(x: x, y: plot.minY + 1))
                    tri.addLine(to: CGPoint(x: x - 3.2, y: plot.minY + 7))
                    tri.addLine(to: CGPoint(x: x + 3.2, y: plot.minY + 7))
                    tri.closeSubpath()
                    ctx.fill(tri, with: .color(key.status(smp.v).color))
                }
                ctx.draw(Text("峰值 \(fmt(rawHi, decimals))")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(key.status(rawHi).color),
                         at: CGPoint(x: plot.minX + 6, y: plot.minY + 11), anchor: .leading)
            }
            if rawLo < yLo {
                for smp in samples where smp.v < yLo {
                    let x = pt(smp).x
                    var tri = Path()
                    tri.move(to: CGPoint(x: x, y: plot.maxY - 1))
                    tri.addLine(to: CGPoint(x: x - 3.2, y: plot.maxY - 7))
                    tri.addLine(to: CGPoint(x: x + 3.2, y: plot.maxY - 7))
                    tri.closeSubpath()
                    ctx.fill(tri, with: .color(key.status(smp.v).color.opacity(0.75)))
                }
                ctx.draw(Text("谷值 \(fmt(rawLo, decimals))")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(key.status(rawLo).color.opacity(0.9)),
                         at: CGPoint(x: plot.minX + 6, y: plot.maxY - 11), anchor: .leading)
            }

            // 悬停：竖线 + 点 + 读数
            if let hx = hoverX, hx >= plot.minX - 1, hx <= plot.maxX + 1,
               let smp = nearest(hx, plot) {
                let p = pt(smp)
                let hs = key.status(smp.v)
                var guide = Path()
                guide.move(to: CGPoint(x: p.x, y: plot.minY))
                guide.addLine(to: CGPoint(x: p.x, y: plot.maxY))
                ctx.stroke(guide, with: .color(hs.color.opacity(0.45)),
                           style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)),
                         with: .color(hs.color.opacity(0.18)))
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)),
                         with: .color(hs.color))

                let time = Date(timeIntervalSince1970: smp.t)
                    .formatted(date: .omitted, time: .standard)
                let label = "\(time)  \(fmt(smp.v, decimals)) \(unit)  ·  \(hs.text)"
                let text = Text(label)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(Ink.frost)
                let measured = ctx.resolve(text).measure(in: CGSize(width: 480, height: 40))
                let w = measured.width + 16
                let h = measured.height + 8
                let flip = p.x + 10 + w > plot.maxX
                let originX = flip ? p.x - 10 - w : p.x + 10
                let bubble = CGRect(x: originX, y: plot.minY + 6,
                                    width: w, height: h)
                ctx.fill(Path(roundedRect: bubble, cornerRadius: 6),
                         with: .color(Ink.cardHi.opacity(0.96)))
                ctx.stroke(Path(roundedRect: bubble, cornerRadius: 6),
                           with: .color(Ink.stroke), lineWidth: 0.8)
                ctx.draw(text, at: CGPoint(x: bubble.midX, y: bubble.midY), anchor: .center)
            }
        }
        .overlay(
            ChartInput(hoverX: $hoverX,
                       onScroll: { dy in
                           let next = span * (dy > 0 ? 0.82 : 1.22)
                           withAnimation(.easeOut(duration: 0.18)) {
                               span = min(max(next, minSpan), maxSpan)
                           }
                       },
                       onMagnify: { delta, phase in
                           if phase == .began { pinchBase = span }
                           let base = pinchBase ?? span
                           span = min(max(base / Double(1 + delta), minSpan), maxSpan)
                           if phase == .ended || phase == .cancelled { pinchBase = nil }
                       })
        )
        .help("滚轮或双指缩放时间范围")
    }
}

/// 透明输入层：接收滚轮 / 捏合 / 鼠标位置（SwiftUI 没有 onScrollWheel）
struct ChartInput: NSViewRepresentable {
    @Binding var hoverX: CGFloat?
    let onScroll: (CGFloat) -> Void
    let onMagnify: (CGFloat, NSEvent.Phase) -> Void

    final class Catcher: NSView {
        var onScroll: ((CGFloat) -> Void)?
        var onMagnify: ((CGFloat, NSEvent.Phase) -> Void)?
        var onHover: ((CGFloat?) -> Void)?
        private var tracking: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let t = NSTrackingArea(rect: .zero,
                                   options: [.mouseMoved, .mouseEnteredAndExited,
                                             .activeInKeyWindow, .inVisibleRect],
                                   owner: self, userInfo: nil)
            addTrackingArea(t)
            tracking = t
        }

        override func mouseMoved(with event: NSEvent) {
            let p = convert(event.locationInWindow, from: nil)
            onHover?(p.x)
        }
        override func mouseEntered(with event: NSEvent) {
            mouseMoved(with: event)
        }
        override func mouseExited(with event: NSEvent) {
            onHover?(nil)
        }
        override func scrollWheel(with event: NSEvent) {
            let dy = event.scrollingDeltaY
            if abs(dy) > 0.1 { onScroll?(dy) } else { super.scrollWheel(with: event) }
        }
        override func magnify(with event: NSEvent) {
            onMagnify?(event.magnification, event.phase)
        }
    }

    func makeNSView(context: Context) -> Catcher {
        let v = Catcher()
        v.onScroll = onScroll
        v.onMagnify = onMagnify
        v.onHover = { x in DispatchQueue.main.async { hoverX = x } }
        return v
    }

    func updateNSView(_ v: Catcher, context: Context) {
        v.onScroll = onScroll
        v.onMagnify = onMagnify
        v.onHover = { x in DispatchQueue.main.async { hoverX = x } }
    }
}

// MARK: - 菜单栏

struct MenuBarLabel: View {
    @EnvironmentObject var store: Store

    var body: some View {
        let dev = store.selectedDevice
        let offline = dev.map { store.offline.contains($0.id) } ?? true
        let dot: Color = offline
            ? Ink.ember
            : (store.value(.co2, of: dev).map { MetricKey.co2.status($0).color } ?? Ink.mist)

        HStack(spacing: 9) {
            Circle()
                .fill(dot)
                .frame(width: 5, height: 5)
                .shadow(color: dot.opacity(offline ? 0 : 0.7), radius: 2)

            ForEach(store.menuMetrics) { key in
                let v = store.value(key, of: dev)
                VStack(spacing: -3) {
                    Text(key.menuLabel)
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                    Text(offline ? "––" : (v.map { fmt($0, key.decimals) } ?? "···"))
                        .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 1)
    }
}

// MARK: - 路由

enum Route: Hashable {
    case overview
    case detail(MetricKey)
    case manager
    case settings
    case compare
}

// MARK: - 主面板

private struct PanelTopHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct PanelBottomHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct OverviewBodyHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct MainPanel: View {
    @EnvironmentObject var store: Store
    @State private var route: Route = .overview
    /// 内容真实高度（概览页滚动区内部的自然高度）→ 面板高度自适应
    @State private var overviewH: CGFloat = 0
    @State private var topH: CGFloat = 0
    @State private var bottomH: CGFloat = 0
    var onHeightChange: ((CGFloat) -> Void)? = nil

    init(initialRoute: Route = .overview, onHeightChange: ((CGFloat) -> Void)? = nil) {
        _route = State(initialValue: initialRoute)
        self.onHeightChange = onHeightChange
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                if let alarm = alarmText {
                    alarmBanner(alarm)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .background(GeometryReader { g in
                Color.clear.preference(key: PanelTopHeightKey.self, value: g.size.height)
            })
            ZStack {
                content
                    .id(route)
                    .transition(.asymmetric(
                        insertion: .move(edge: .trailing).combined(with: .opacity),
                        removal: .move(edge: .leading).combined(with: .opacity)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
                .background(GeometryReader { g in
                    Color.clear.preference(key: PanelBottomHeightKey.self, value: g.size.height)
                })
        }
        .frame(width: 390, height: panelHeight)
        .background(background)
        .preferredColorScheme(.dark)
        .environment(\.colorScheme, .dark)
        .animation(.snappy(duration: 0.3), value: route)
        .onPreferenceChange(PanelTopHeightKey.self) { topH = $0 }
        .onPreferenceChange(PanelBottomHeightKey.self) { bottomH = $0 }
        .onPreferenceChange(OverviewBodyHeightKey.self) { h in
            // 离屏渲染 / 路由切换时可能是 0，保留上次的有效值避免面板闪一下
            if h > 0 { overviewH = h }
        }
        .onChange(of: panelHeight) { _, h in onHeightChange?(h) }
        .onAppear { onHeightChange?(panelHeight) }
    }

    /// 面板最大高度跟着屏幕走：小屏笔记本上不超出可用区域
    private var maxPanelHeight: CGFloat {
        let visible = NSScreen.main?.visibleFrame.height ?? 900
        return max(520, min(900, visible - 90))
    }

    /// 概览页按内容高度收缩；管理/设置等页面仍用最大高度
    private var panelHeight: CGFloat {
        let maxH = maxPanelHeight
        guard case .overview = route else { return maxH }
        let chrome = topH + bottomH
        guard overviewH > 0, chrome > 0 else { return maxH }
        return max(300, min(maxH, chrome + overviewH))
    }

    private func go(_ r: Route) {
        if case .detail(let m) = r {
            ChartWindow.show(metric: m, store: store)
            return
        }
        withAnimation(.snappy(duration: 0.3)) { route = r }
    }

    private var content: some View {
        Group {
            switch route {
            case .overview: OverviewView(go: go)
            case .detail: Color.clear
            case .manager: DeviceManagerView(go: go)
            case .settings: SettingsView(go: go)
            case .compare: CompareView(go: go)
            }
        }
    }

    private var background: some View {
        ZStack {
            Ink.base
            RadialGradient(colors: [Ink.haze.opacity(0.07), .clear],
                           center: .init(x: 0.5, y: -0.05),
                           startRadius: 0, endRadius: 400)
        }
    }

    private var alarmText: String? {
        guard let d = store.selectedDevice else { return nil }
        guard let v = store.value(.co2, of: d) else { return nil }
        guard v >= d.alarmThreshold else { return nil }
        return "CO₂ \(fmt(v, 0)) ppm，已超过 \(fmt(d.alarmThreshold, 0))，建议开窗通风"
    }

    private func alarmBanner(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
            Text(text)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
            Spacer()
        }
        .foregroundStyle(Ink.ember)
        .padding(.horizontal, 16)
        .frame(height: 26)
        .background(Ink.ember.opacity(0.10))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(store.devices) { d in
                    Button {
                        store.selectedID = d.id
                        go(.overview)
                    } label: {
                        if d.id == store.selectedDevice?.id {
                            Label(d.name, systemImage: "checkmark")
                        } else {
                            Text(d.name)
                        }
                    }
                }
                if !store.devices.isEmpty { Divider() }
                Button("管理设备…") { go(.manager) }
            } label: {
                HStack(spacing: 6) {
                    Text(store.selectedDevice?.name ?? "选择设备")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Ink.frost)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Ink.mist)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Spacer()

            statusPill
            iconButton("circle.grid.cross") { go(.compare) }
            iconButton("gearshape") { go(.settings) }
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
    }

    private func iconButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Ink.mist)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var statusPill: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let dev = store.selectedDevice
            let offline = dev.map { store.offline.contains($0.id) } ?? true
            let color: Color = offline ? Ink.ember : Ink.mint
            let text: String = {
                if offline { return "离线" }
                if let d = dev, let t = store.lastUpdate[d.id] {
                    let s = Int(Date().timeIntervalSince(t))
                    return s < 15 ? "实时" : "\(s) 秒前"
                }
                return "连接中"
            }()
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 6, height: 6)
                    .shadow(color: color.opacity(offline ? 0 : 0.9), radius: 3)
                Text(text)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Ink.mist)
            }
        }
    }

    @ViewBuilder private var lastUpdatedLabel: some View {
        if let d = store.selectedDevice, let t = store.lastUpdate[d.id] {
            Text(ts.string(from: t))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Ink.dim)
                .help("最后收到数据的时间")
        }
    }

    private var ts: DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss 更新"
        return f
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Text(store.selectedDevice.map { $0.host } ?? "—")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Ink.dim)
            lastUpdatedLabel
            Spacer()
            Button {
                if let d = store.selectedDevice { Task { await store.pollOne(d) } }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Ink.mist)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                store.saveAll()
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Ink.mist)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("退出 AirDeck")
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
    }
}

// MARK: - 概览

struct OverviewView: View {
    @EnvironmentObject var store: Store
    let go: (Route) -> Void

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 10) {
                if store.devices.isEmpty {
                    emptyState
                } else {
                    gauge
                    bigCurve
                    grid
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 14)
            .background(GeometryReader { g in
                // 内容自然高度，交给 MainPanel 决定面板多高
                Color.clear.preference(key: OverviewBodyHeightKey.self, value: g.size.height)
            })
        }
    }

    private var gauge: some View {
        let dev = store.selectedDevice
        let v = store.value(.co2, of: dev)
        let st = v.map { MetricKey.co2.status($0) }
        let color = st?.color ?? Ink.dim
        let trend = store.trend(.co2, of: dev)

        return ZStack {
            BreatheGlow(color: color, radius: 230)
            // 圆环保持正中，颜色区间平铺在圆环下面
            VStack(spacing: 8) {
            ZStack {
                RingGauge(value: v, color: color)
                    .frame(width: 168, height: 168)
                VStack(spacing: 1) {
                    Text(v.map { fmt($0, 0) } ?? "––")
                        .font(.system(size: 50, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Ink.frost)
                        .contentTransition(.numericText())
                        .animation(.snappy(duration: 0.4), value: v)
                    Text("ppm")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Ink.mist)
                    if let st {
                        Text(st.text)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(st.color)
                            .padding(.top, 5)
                    }
                    if let trend, abs(trend) >= 0.5 {
                        Text("\(trend > 0 ? "↑" : "↓") \(fmt(abs(trend), 0)) / 10 分钟")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(trend > 0 ? Ink.amber : Ink.mint)
                            .padding(.top, 2)
                    }
                }
            }
                LegendRow(metric: .co2)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { go(.detail(.co2)) }
    }

    private var bigCurve: some View {
        let dev = store.selectedDevice
        let v = store.value(.co2, of: dev)
        let color = v.map { MetricKey.co2.status($0).color } ?? Ink.dim
        let samples = store.samples(.co2, of: dev, within: 2 * 3600)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("过去两小时")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Ink.frost)
                Spacer()
                if let lo = samples.map(\.v).min(), let hi = samples.map(\.v).max() {
                    Text("\(fmt(lo, 0)) – \(fmt(hi, 0)) ppm")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Ink.mist)
                }
            }
            Sparkline(samples: samples, color: color, key: .co2, span: 2 * 3600)
                .frame(height: 70)
                .animation(.easeOut(duration: 0.4), value: samples.count)
            HStack {
                ForEach(["-2 小时", "-1 小时", "现在"], id: \.self) { label in
                    Text(label)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Ink.dim)
                    if label != "现在" { Spacer() }
                }
            }
        }
        .padding(13)
        .background(card)
        .contentShape(Rectangle())
        .onTapGesture { go(.detail(.co2)) }
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(MetricKey.gridKeys.filter { store.isVisible($0) }) { key in
                CellView(
                    metric: key,
                    value: store.value(key, of: store.selectedDevice),
                    status: store.value(key, of: store.selectedDevice).map { key.status($0) },
                    color: store.value(key, of: store.selectedDevice).map { key.status($0).color } ?? Ink.dim,
                    samples: store.samples(key, of: store.selectedDevice, within: 2 * 3600),
                    span: 2 * 3600
                ) { go(.detail(key)) }
            }
        }
    }

    private var card: some View {
        RoundedRectangle(cornerRadius: 15)
            .fill(Ink.card)
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(Ink.stroke, lineWidth: 0.9))
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "wind")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Ink.mist)
            Text("还没有设备")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Ink.frost)
            Text("点右上角齿轮，自动发现或手动填 IP")
                .font(.system(size: 12))
                .foregroundStyle(Ink.mist)
                .multilineTextAlignment(.center)
            Button("添加设备") { go(.manager) }
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Ink.base)
                .padding(.horizontal, 18).padding(.vertical, 9)
                .background(Capsule().fill(Ink.frost))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 100)
    }
}

// MARK: - WiFi 信号图标

/// dBm → 点亮的弧数（0…3）。卡片/详情里用标准 WiFi 图标当主显示，dBm 放旁边做参考。
func wifiLevel(_ v: Double?) -> Int {
    guard let v, v.isFinite else { return 0 }
    if v >= -60 { return 3 }
    if v >= -70 { return 2 }
    if v >= -80 { return 1 }
    return 0
}

struct WifiIcon: View {
    let level: Int
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let cx = w / 2
            let cy = h - Swift.max(h * 0.10, 1.4)
            let lw = Swift.max(h * 0.075, 1.5)
            // 底部的点 + 三道上弧，弧度随信号强弱依次点亮
            for (i, r) in [h * 0.22, h * 0.38, h * 0.54].enumerated() {
                let lit = level >= i + 1
                var p = Path()
                p.addArc(center: CGPoint(x: cx, y: cy), radius: r,
                         startAngle: .degrees(-142), endAngle: .degrees(-38),
                         clockwise: false)
                ctx.stroke(p, with: .color(lit ? color : Color.white.opacity(0.13)),
                           style: StrokeStyle(lineWidth: lw, lineCap: .round))
            }
            let dr = Swift.max(h * 0.06, 1.4)
            ctx.fill(Path(ellipseIn: CGRect(x: cx - dr, y: cy - dr, width: dr * 2, height: dr * 2)),
                     with: .color(level >= 1 ? color : Color.white.opacity(0.25)))
        }
    }
}

// MARK: - 颜色区间图例

struct MetricRangeItem {
    let text: String
    let span: String
    let color: Color
}

/// 和 status() 的阈值一一对应；CO₂ 印在主页卡片上，其余放详情里
func metricRanges(_ k: MetricKey) -> [MetricRangeItem] {
    func it(_ t: String, _ s: String, _ c: Color) -> MetricRangeItem {
        .init(text: t, span: s, color: c)
    }
    switch k {
    case .co2, .eco2:
        return [it("优", "<800", Ink.mint), it("良", "800–1000", Ink.mint),
                it("偏高", "1000–1500", Ink.amber), it("差", ">1500", Ink.ember)]
    case .pm25, .pm10:
        return [it("优", "<35", Ink.mint), it("良", "35–75", Ink.amber),
                it("轻度", "75–115", Ink.amber), it("污染", ">115", Ink.ember)]
    case .tvoc:
        return [it("优", "<300", Ink.mint), it("良", "300–600", Ink.amber),
                it("偏高", ">600", Ink.ember)]
    case .ch2o:
        return [it("优", "<80", Ink.mint), it("临界", "80–100", Ink.amber),
                it("超标", ">100", Ink.ember)]
    case .temperature:
        return [it("偏冷", "<18", Ink.amber), it("舒适", "18–26", Ink.mint),
                it("偏热", ">26", Ink.amber)]
    case .humidity:
        return [it("干燥", "<30", Ink.amber), it("偏干", "30–40", Ink.amber),
                it("舒适", "40–60", Ink.mint), it("偏湿", "60–70", Ink.amber),
                it("潮湿", ">70", Ink.amber)]
    case .signal:
        return [it("强", "≥−60", Ink.mint), it("良", "−70～−60", Ink.mint),
                it("弱", "−80～−70", Ink.amber), it("很差", "<−80", Ink.ember)]
    }
}

struct MetricLegend: View {
    let metric: MetricKey
    var wide = false
    /// 详情弹窗/大圆环旁边用大一号的字
    var big = false

    var body: some View {
        let items = metricRanges(metric)
        let cols = wide
            ? [GridItem(.adaptive(minimum: big ? 124 : 104), spacing: 12, alignment: .leading)]
            : [GridItem(.flexible(), alignment: .leading)]
        LazyVGrid(columns: cols, alignment: .leading, spacing: big ? 6 : 3) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, r in
                HStack(spacing: big ? 6 : 4) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(r.color)
                        .frame(width: big ? 9 : 7, height: big ? 9 : 7)
                    Text(r.text)
                        .font(.system(size: big ? 12 : 9.5, weight: .semibold))
                        .foregroundStyle(Ink.mist)
                    Text(r.span)
                        .font(.system(size: big ? 11 : 9, design: .monospaced))
                        .foregroundStyle(Ink.dim)
                }
                .lineLimit(1)
            }
        }
    }
}

/// 圆环下方平铺的区间说明；窗口太窄时自动折成两列，不会把圆环挤歪
struct LegendRow: View {
    let metric: MetricKey

    var body: some View {
        let items = metricRanges(metric)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 11) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, r in item(r) }
            }
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                GridItem(.flexible(), alignment: .leading)], spacing: 3) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, r in item(r) }
            }
        }
        .padding(.horizontal, 10)
    }

    private func item(_ r: MetricRangeItem) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(r.color).frame(width: 7, height: 7)
            Text(r.text)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Ink.mist)
            Text(r.span)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(Ink.dim)
        }
        .lineLimit(1)
    }
}

// MARK: - 指标卡片

struct CellView: View {
    let metric: MetricKey
    let value: Double?
    let status: (text: String, color: Color)?
    let color: Color
    let samples: [Sample]
    var span: TimeInterval = 2 * 3600
    let onTap: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 6, height: 6)
                    .shadow(color: color.opacity(0.8), radius: 2.5)
                Text(metric.short)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Ink.mist)
                Spacer()
            }
            if metric == .signal {
                HStack(spacing: 8) {
                    WifiIcon(level: wifiLevel(value), color: value == nil ? Ink.dim : color)
                        .frame(width: 32, height: 26)
                    Text(value.map { "\(fmt($0, 0)) dBm" } ?? "–– dBm")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Ink.dim)
                        .lineLimit(1)
                }
                .frame(height: 29, alignment: .leading)
                .padding(.top, 4)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(value.map { fmt($0, metric.decimals) } ?? "––")
                        .font(.system(size: 27, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(value == nil ? Ink.dim : Ink.frost)
                        .contentTransition(.numericText())
                        .animation(.snappy(duration: 0.3), value: value)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(metric.unit)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Ink.dim)
                        .lineLimit(1)
                }
                .padding(.top, 4)
            }

            HStack {
                if let status {
                    Text(status.text)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(color)
                }
                Spacer()
            }
            .padding(.top, 1)

            // 信号只判断强弱，设备固定不动，卡片上不画波动曲线
            if metric != .signal {
                Sparkline(samples: samples, color: color, key: metric, lineWidth: 1.7, filled: false, span: span)
                    .frame(height: 26)
                    .padding(.top, 6)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 15)
                .fill(hovering ? Ink.cardHi : Ink.card)
                .overlay(RoundedRectangle(cornerRadius: 15).stroke(Ink.stroke, lineWidth: 0.9))
        )
        .scaleEffect(hovering ? 1.012 : 1)
        .animation(.easeOut(duration: 0.16), value: hovering)
        .contentShape(Rectangle())
        .onHover { hovering = metric != .signal ? $0 : false }
        .onTapGesture { if metric != .signal { onTap() } }
    }
}

// MARK: - 详情

struct DetailView: View {
    @EnvironmentObject var store: Store
    let metric: MetricKey
    var onClose: () -> Void = {}
    /// 在独立窗口里时：不滚动、图表撑满可用高度
    var inWindow: Bool = false
    @State private var window: TimeInterval = 3600

    private var windows: [(String, TimeInterval)] {
        var list: [(String, TimeInterval)] = [("1 小时", 3600), ("6 小时", 21600), ("24 小时", 86400)]
        if store.retentionDays > 1 {
            list.append(("\(store.retentionDays) 天", Double(store.retentionDays) * 86400))
        }
        return list
    }

    var body: some View {
        let v = store.value(metric, of: store.selectedDevice)
        let st = v.map { metric.status($0) }
        let color = st?.color ?? Ink.dim
        let samples = store.samples(metric, of: store.selectedDevice, within: window)

        if inWindow {
            column(v, st, color, samples)
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Ink.base)
        } else {
            ScrollView(showsIndicators: false) {
                column(v, st, color, samples)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 20)
            }
        }
    }

    private func column(_ v: Double?, _ st: (text: String, color: Color)?,
                        _ color: Color, _ samples: [Sample]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    backButton { onClose() }
                    Text(metric.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Ink.frost)
                    Spacer()
                    if let st {
                        Text(st.text)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(st.color)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(Capsule().fill(st.color.opacity(0.14)))
                    }
                }

                HStack(alignment: .center, spacing: 6) {
                    if metric == .signal {
                        WifiIcon(level: wifiLevel(v), color: v == nil ? Ink.dim : color)
                            .frame(width: 54, height: 44)
                        Text(v.map { "\(fmt($0, 0)) dBm" } ?? "––")
                            .font(.system(size: 20, weight: .medium, design: .monospaced))
                            .foregroundStyle(Ink.mist)
                    } else {
                        Text(v.map { fmt($0, metric.decimals) } ?? "––")
                            .font(.system(size: 54, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Ink.frost)
                            .contentTransition(.numericText())
                        Text(metric.unit)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Ink.mist)
                    }
                    Spacer()
                    Text(store.selectedDevice?.name ?? "")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Ink.mist)
                }

                MetricLegend(metric: metric, wide: true, big: true)

                segment

                MetricChart(samples: samples, key: metric, color: color,
                            unit: metric.unit, decimals: metric.decimals,
                            span: $window, minSpan: 300,
                            maxSpan: Double(store.retentionDays) * 86400)
                    .frame(height: inWindow ? nil : 210)
                    .frame(minHeight: inWindow ? 180 : nil, maxHeight: inWindow ? .infinity : nil)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 15)
                            .fill(Ink.card)
                            .overlay(RoundedRectangle(cornerRadius: 15).stroke(Ink.stroke, lineWidth: 0.9))
                    )
                    .animation(.easeOut(duration: 0.35), value: samples.count)

                stats(samples: samples)

                if samples.count < 3 {
                    Text("曲线随运行时间积累：当前 \(samples.count) 个采样点")
                        .font(.system(size: 11))
                        .foregroundStyle(Ink.dim)
                }
                if inWindow { Spacer(minLength: 0) }
        }
    }

    private func backButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Ink.mist)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var segment: some View {
        HStack(spacing: 0) {
            ForEach(windows, id: \.1) { item in
                let active = window == item.1
                Text(item.0)
                    .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? Ink.frost : Ink.mist)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(active ? Color.white.opacity(0.10) : .clear)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeOut(duration: 0.18)) { window = item.1 }
                    }
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10).fill(Ink.card))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Ink.stroke, lineWidth: 0.9))
    }

    private func stats(samples: [Sample]) -> some View {
        let vals = samples.map(\.v)
        let lo = vals.min()
        let hi = vals.max()
        let avg = vals.isEmpty ? nil : vals.reduce(0, +) / Double(vals.count)
        return HStack(spacing: 0) {
            statBox("最低", lo, first: true)
            statBox("平均", avg, first: false)
            statBox("最高", hi, first: false)
        }
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 15)
                .fill(Ink.card)
                .overlay(RoundedRectangle(cornerRadius: 15).stroke(Ink.stroke, lineWidth: 0.9))
        )
    }

    private func statBox(_ title: String, _ v: Double?, first: Bool) -> some View {
        HStack(spacing: 0) {
            if !first {
                Rectangle().fill(Ink.stroke).frame(width: 0.9, height: 28)
            }
            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Ink.dim)
                Text(v.map { fmt($0, metric.decimals) } ?? "––")
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Ink.frost)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - 多设备雷达

struct CompareView: View {
    @EnvironmentObject var store: Store
    let go: (Route) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button { go(.overview) } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Ink.mist)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Text("多房间对比")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Ink.frost)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            if store.devices.count < 2 {
                VStack(spacing: 10) {
                    Image(systemName: "circle.grid.cross")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(Ink.dim)
                    Text("至少需要两个设备")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Ink.frost)
                    Text("在设备管理里再添加一个房间，雷达图就能叠加对比")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Ink.mist)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 130)
            } else {
                RadarChart(
                    devices: store.devices,
                    values: store.latest,
                    colors: store.devices.enumerated().map { Ink.series[$0.offset % Ink.series.count] }
                )
                .frame(height: 290)
                .padding(.horizontal, 16)

                HStack(spacing: 14) {
                    ForEach(Array(store.devices.enumerated()), id: \.element.id) { idx, d in
                        HStack(spacing: 5) {
                            Circle().fill(Ink.series[idx % Ink.series.count]).frame(width: 6, height: 6)
                            Text(d.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Ink.mist)
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 8) {
                        ForEach(Array(store.devices.enumerated()), id: \.element.id) { idx, d in
                            deviceRow(d, color: Ink.series[idx % Ink.series.count])
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func deviceRow(_ d: Device, color: Color) -> some View {
        let vals = store.latest[d.id] ?? [:]
        let co2 = vals[.co2]
        let st = co2.map { MetricKey.co2.status($0) }
        return HStack(spacing: 10) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(d.name)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Ink.frost)
            Spacer()
            Text(co2.map { fmt($0, 0) } ?? "––")
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                .foregroundStyle(Ink.frost)
            Text("ppm")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(Ink.dim)
            if let st {
                Text(st.text)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(st.color)
                    .frame(width: 60, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 13)
                .fill(Ink.card)
                .overlay(RoundedRectangle(cornerRadius: 13).stroke(Ink.stroke, lineWidth: 0.9))
        )
    }
}

struct RadarSeries: View {
    let pts: [CGPoint]
    let color: Color

    private var shape: Path {
        var path = Path()
        guard let first = pts.first else { return path }
        path.move(to: first)
        for p in pts.dropFirst() { path.addLine(to: p) }
        path.closeSubpath()
        return path
    }

    var body: some View {
        ZStack {
            shape.fill(color.opacity(0.14))
            shape.stroke(color, lineWidth: 1.7)
            ForEach(Array(pts.enumerated()), id: \.offset) { _, p in
                Circle()
                    .fill(color)
                    .frame(width: 4.5, height: 4.5)
                    .position(p)
            }
        }
    }
}

struct RadarChart: View {
    let devices: [Device]
    let values: [UUID: [MetricKey: Double]]
    let colors: [Color]

    private let axes = MetricKey.radarAxes

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 40

            ZStack {
                ForEach(1...4, id: \.self) { ring in
                    let r = radius * CGFloat(ring) / 4
                    polygonPath(center: center, radius: r, count: axes.count)
                        .stroke(Color.white.opacity(ring == 4 ? 0.12 : 0.06), lineWidth: 0.7)
                }
                ForEach(Array(axes.enumerated()), id: \.offset) { idx, _ in
                    let a = angle(idx)
                    Path { p in
                        p.move(to: center)
                        p.addLine(to: CGPoint(x: center.x + radius * CGFloat(cos(a)),
                                              y: center.y + radius * CGFloat(sin(a))))
                    }
                    .stroke(Color.white.opacity(0.06), lineWidth: 0.6)
                }
                ForEach(Array(axes.enumerated()), id: \.offset) { idx, key in
                    let a = angle(idx)
                    let r = radius + 20
                    Text(key.short)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Ink.mist)
                        .position(x: center.x + r * CGFloat(cos(a)),
                                  y: center.y + r * CGFloat(sin(a)))
                }
                ForEach(Array(devices.enumerated()), id: \.element.id) { idx, d in
                    RadarSeries(
                        pts: axes.enumerated().map { i, key -> CGPoint in
                            let h = key.health(values[d.id]?[key] ?? 0)
                            let a = angle(i)
                            let r = radius * CGFloat(max(h, 0.06))
                            return CGPoint(x: center.x + r * CGFloat(cos(a)),
                                           y: center.y + r * CGFloat(sin(a)))
                        },
                        color: colors[idx % max(colors.count, 1)]
                    )
                }
            }
        }
    }

    private func angle(_ i: Int) -> Double {
        -Double.pi / 2 + Double(i) * 2 * Double.pi / Double(axes.count)
    }

    private func polygonPath(center: CGPoint, radius: CGFloat, count: Int) -> Path {
        var p = Path()
        for i in 0..<count {
            let a = -Double.pi / 2 + Double(i) * 2 * Double.pi / Double(count)
            let pt = CGPoint(x: center.x + radius * CGFloat(cos(a)),
                             y: center.y + radius * CGFloat(sin(a)))
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

// MARK: - 设置

struct SettingsView: View {
    @EnvironmentObject var store: Store
    let go: (Route) -> Void

    @State private var editName = ""
    @State private var editAlarm: Double = 1000
    @State private var editCH2O = false

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("通用")

            row("开机自启") {
                Toggle("", isOn: Binding(
                    get: { store.launchAtLogin },
                    set: { store.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.mini)
            }

            row("后台持续采集") {
                Toggle("", isOn: Binding(
                    get: { store.backgroundPolling },
                    set: { store.setBackgroundPolling($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.mini)
            }

            Text("常连接实时推送；关掉后只在面板打开时连接，省电。")
                .font(.system(size: 10.5))
                .foregroundStyle(Ink.dim)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

            Text("历史保留")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Ink.frost)
                .padding(.horizontal, 16)
                .padding(.top, 4)

            HStack(spacing: 8) {
                ForEach([3, 7, 30, 90], id: \.self) { days in
                    chip("\(days) 天", active: store.retentionDays == days) {
                        store.setRetention(days: days)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            Text("更早的数据按分钟压缩保存，曲线上仍能看到最高值和最低值。")
                .font(.system(size: 10.5))
                .foregroundStyle(Ink.dim)
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func orderRow(_ i: Int, _ key: MetricKey) -> some View {
        HStack(spacing: 8) {
            Text(key.title)
                .font(.system(size: 12))
                .foregroundStyle(store.isVisible(key) ? Ink.frost : Ink.dim)
            if !store.isVisible(key) {
                Text("已隐藏")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Ink.dim)
            }
            Spacer()
            Button { store.moveMenuMetric(key, by: -1) } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(i == 0 ? Ink.dim : Ink.mist)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(i == 0)
            Button { store.moveMenuMetric(key, by: 1) } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(i == store.menuOrder.count - 1 ? Ink.dim : Ink.mist)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(i == store.menuOrder.count - 1)
        }
        .frame(height: 30)
    }

    private func chip(_ text: String, active: Bool, action: @escaping () -> Void) -> some View {
        Text(text)
            .font(.system(size: 11, weight: active ? .semibold : .regular))
            .foregroundStyle(active ? Ink.base : Ink.mist)
            .padding(.horizontal, 11).padding(.vertical, 5)
            .background(Capsule().fill(active ? Ink.frost : Color.white.opacity(0.05)))
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { action() } }
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Button { go(.overview) } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Ink.mist)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Text("设置")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Ink.frost)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 6)

                generalSection

                // 当前设备
                if let d = store.selectedDevice {
                    sectionTitle("\(d.name) 的设置").padding(.top, 10)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("设备名称")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Ink.frost)
                        TextField("名称", text: $editName)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .padding(.horizontal, 10).frame(height: 32)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.stroke, lineWidth: 0.9))
                    }
                    .padding(.horizontal, 16)

                    row("装有甲醛模块", topPad: 14) {
                        Toggle("", isOn: $editCH2O)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .controlSize(.mini)
                    }
                    Text("关掉后甲醛显示 --（TVOC 是另一个传感器，不受影响）")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Ink.dim)
                        .padding(.horizontal, 16)

                    Divider()
                        .overlay(Ink.stroke)
                        .padding(.horizontal, 16)
                        .padding(.top, 14)

                    Text("显示哪些指标")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Ink.mist)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12)], spacing: 9) {
                        ForEach(MetricKey.allCases) { key in
                            HStack(spacing: 6) {
                                Text(key.title)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Ink.frost)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Toggle("", isOn: Binding(
                                    get: { store.isVisible(key) },
                                    set: { store.setVisible(key, $0) }
                                ))
                                .toggleStyle(.switch)
                                .labelsHidden()
                                .controlSize(.mini)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                    Text("关掉的指标不再出现在面板和菜单栏，历史记录照常保留。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Ink.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)

                    Text("菜单栏顺序")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Ink.mist)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 14)

                    VStack(spacing: 0) {
                        ForEach(Array(store.menuOrder.enumerated()), id: \.element) { i, key in
                            orderRow(i, key)
                            if i < store.menuOrder.count - 1 {
                                Rectangle().fill(Ink.stroke).frame(height: 0.7)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                    Text("顺序决定菜单栏从左到右的排列，关掉的指标自动跳过。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Ink.dim)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)

                    row("LED 指示灯", topPad: 14) {
                        Toggle("", isOn: Binding(
                            get: { store.switchState("daikin_led_indicator", of: store.selectedDevice) },
                            set: { on in
                                guard let dev = store.selectedDevice else { return }
                                Task { await store.setSwitch(dev, id: "daikin_led_indicator", on: on) }
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.mini)
                    }
                    Text("这个开关只是“允许亮”。灯真正亮起，要等 CO₂ / PM2.5 / TVOC 超过下面的阈值。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Ink.dim)
                        .padding(.horizontal, 16)
                        .fixedSize(horizontal: false, vertical: true)

                    thresholdSlider("CO₂ 点亮阈值", id: "daikin_threshold_co2",
                                    range: 400...2000, step: 100, unit: "ppm")
                    thresholdSlider("PM2.5 点亮阈值", id: "daikin_threshold_pm2_5",
                                    range: 10...200, step: 5, unit: "µg/m³")
                    thresholdSlider("TVOC 点亮阈值", id: "daikin_threshold_tvoc",
                                    range: 100...3000, step: 50, unit: "µg/m³")

                    Divider()
                        .overlay(Ink.stroke)
                        .padding(.horizontal, 16)
                        .padding(.top, 16)

                    Text("灯光测试")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Ink.mist)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)

                    ledRow("CO₂ 灯", "daikin_led_co2")
                    ledRow("PM2.5 灯", "daikin_led_pm25")
                    ledRow("TVOC 灯", "daikin_led_tvoc")
                    ledRow("状态灯", "daikin_led_status")

                    Text("逐个打开，看机身哪个灯亮。都不亮说明这个灯的引脚是低电平点亮，我再把固件里的极性翻过来。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Ink.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 10) {
                        Button {
                            guard let dev = store.selectedDevice else { return }
                            Task { await store.pressButton(dev, id: "daikin_co2_calibration") }
                        } label: {
                            Text("CO₂ 校准")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Ink.frost)
                                .frame(maxWidth: .infinity).frame(height: 34)
                                .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.07)))
                        }
                        .buttonStyle(.plain)

                        Button {
                            guard let dev = store.selectedDevice else { return }
                            Task { await store.pressButton(dev, id: "daikin_restart") }
                        } label: {
                            Text("重启设备")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Ink.amber)
                                .frame(maxWidth: .infinity).frame(height: 34)
                                .background(RoundedRectangle(cornerRadius: 9).fill(Ink.amber.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)

                    Text("校准会把当前 CO₂ 读数定为 400 ppm，请在室外或通风处操作")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Ink.dim)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("CO₂ 告警阈值")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Ink.frost)
                            Spacer()
                            Text("\(Int(editAlarm)) ppm")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Ink.amber)
                        }
                        Slider(value: $editAlarm, in: 800...2000, step: 100)
                            .tint(Ink.amber)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)

                    HStack(spacing: 10) {
                        Button {
                            var nd = d
                            nd.name = editName.isEmpty ? d.host : editName
                            nd.hasCH2O = editCH2O
                            nd.alarm = editAlarm
                            store.update(nd)
                        } label: {
                            Text("保存修改")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Ink.base)
                                .frame(maxWidth: .infinity).frame(height: 34)
                                .background(RoundedRectangle(cornerRadius: 9).fill(Ink.frost))
                        }
                        .buttonStyle(.plain)

                        Button {
                            store.remove(d)
                            go(.overview)
                        } label: {
                            Text("删除设备")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Ink.ember)
                                .frame(width: 96).frame(height: 34)
                                .background(RoundedRectangle(cornerRadius: 9).fill(Ink.ember.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 18)
                    .padding(.bottom, 24)
                }
            }
        }
        .onAppear(perform: syncFields)
        .onChange(of: store.selectedID) { _, _ in syncFields() }
    }

    private func syncFields() {
        guard let d = store.selectedDevice else { return }
        editName = d.name
        editAlarm = d.alarmThreshold
        editCH2O = d.ch2oEnabled
    }

    private func ledRow(_ title: String, _ id: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(Ink.frost)
            Spacer()
            Toggle("", isOn: Binding(
                get: { store.switchState(id, of: store.selectedDevice) },
                set: { on in
                    guard let dev = store.selectedDevice else { return }
                    Task { await store.setSwitch(dev, id: id, on: on) }
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(.mini)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func thresholdSlider(_ title: String, id: String,
                                 range: ClosedRange<Double>, step: Double,
                                 unit: String) -> some View {
        let dev = store.selectedDevice
        let current = store.numberValue(id, of: dev) ?? Store.recommendedThresholds[id] ?? range.lowerBound
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Ink.frost)
                Spacer()
                Text("\(fmt(current, 0)) \(unit)")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Ink.amber)
            }
            Slider(value: Binding(
                get: { store.numberValue(id, of: dev) ?? Store.recommendedThresholds[id] ?? range.lowerBound },
                set: { v in
                    guard let dev else { return }
                    Task { await store.setNumber(dev, id: id, value: v) }
                }
            ), in: range, step: step)
            .tint(Ink.amber)
            .controlSize(.mini)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Ink.mist)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
    }

    private func row<Content: View>(_ title: String, topPad: CGFloat = 8, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Ink.frost)
            Spacer()
            content()
        }
        .padding(.horizontal, 16)
        .padding(.top, topPad)
        .padding(.bottom, 8)
    }
}

// MARK: - 设备管理

private struct NasDevice: Decodable, Identifiable {
    let dev: String
    let name: String
    let status: String?
    var id: String { dev }
}

private struct NasSnapshot: Decodable {
    let devices: [NasDevice]
}

struct DeviceManagerView: View {
    @EnvironmentObject var store: Store
    let go: (Route) -> Void
    @State private var newName = ""
    @State private var newHost = ""
    @State private var nasHost = ""
    @State private var nasList: [NasDevice] = []
    @State private var nasLoading = false
    @State private var nasError: String?

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Button { go(.overview) } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Ink.mist)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Text("设备")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Ink.frost)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 6)

                sectionTitle("我的设备")
                if store.devices.isEmpty {
                    Text("还没有设备")
                        .font(.system(size: 11.5)).foregroundStyle(Ink.dim)
                        .padding(.horizontal, 16).padding(.bottom, 10)
                }
                ForEach(store.devices) { d in
                    Button {
                        store.selectedID = d.id
                        go(.settings)
                    } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(store.offline.contains(d.id) ? Ink.ember : Ink.mint)
                                .frame(width: 6, height: 6)
                                .shadow(color: (store.offline.contains(d.id) ? Ink.ember : Ink.mint).opacity(0.8), radius: 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.frost)
                                Text(d.host).font(.system(size: 10, design: .monospaced)).foregroundStyle(Ink.dim)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Ink.dim)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Hairline().padding(.horizontal, 16)
                }

                sectionTitle("自动发现").padding(.top, 18)
                let already = Set(store.devices.map(\.host))
                let avail = store.discovered.filter { !already.contains($0.host) }
                if avail.isEmpty {
                    Text("搜索中… 设备在别的网段时搜不到，请手动填 IP")
                        .font(.system(size: 11)).foregroundStyle(Ink.dim)
                        .padding(.horizontal, 16).padding(.bottom, 8)
                }
                ForEach(avail) { d in
                    HStack {
                        Image(systemName: "sparkle").font(.system(size: 10)).foregroundStyle(Ink.haze)
                        Text(d.name).font(.system(size: 11.5)).foregroundStyle(Ink.frost)
                        Spacer()
                        Button("添加") {
                            store.addDevice(name: d.name.replacingOccurrences(of: "daikin-air-sensor-", with: "房间 "), host: d.host)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Ink.base)
                        .padding(.horizontal, 11).padding(.vertical, 4)
                        .background(Capsule().fill(Ink.frost.opacity(0.9)))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                }

                sectionTitle("从 NAS 网关添加").padding(.top, 18)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        field("NAS 地址，例如 192.168.1.10:8420", text: $nasHost, mono: true)
                        Button { loadNas() } label: {
                            Group {
                                if nasLoading {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("读取")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(Ink.base)
                                }
                            }
                            .frame(width: 46, height: 32)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Ink.frost))
                        }
                        .buttonStyle(.plain)
                        .disabled(nasBase().isEmpty || nasLoading)
                    }
                    if let nasError {
                        Text(nasError)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Ink.ember)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(nasList) { d in
                        HStack(spacing: 8) {
                            Circle()
                                .fill((d.status ?? "") == "online" ? Ink.mint : Ink.dim)
                                .frame(width: 5, height: 5)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(d.name)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Ink.frost)
                                Text(d.dev)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(Ink.dim)
                            }
                            Spacer()
                            if nasAdded(d) {
                                Text("已添加")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Ink.dim)
                            } else {
                                Button("添加") {
                                    store.addDevice(name: d.name, host: nasEntryHost(d))
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Ink.base)
                                .padding(.horizontal, 11).padding(.vertical, 4)
                                .background(Capsule().fill(Ink.frost.opacity(0.9)))
                            }
                        }
                        .padding(.vertical, 3)
                    }
                    if !nasList.isEmpty {
                        Text("NAS 上的每台传感器都会列在这里，添加后可在主面板和状态栏切换；显示名称在网页设置里改。")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Ink.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 16)

                sectionTitle("手动添加").padding(.top, 18)
                VStack(spacing: 8) {
                    field("名称，例如 卧室", text: $newName, mono: false)
                    field("IP，例如 192.168.1.50", text: $newHost, mono: true)
                    Button {
                        guard !newHost.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                        store.addDevice(name: newName, host: newHost)
                        newName = ""; newHost = ""
                    } label: {
                        Text("添加设备")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Ink.base)
                            .frame(maxWidth: .infinity).frame(height: 34)
                            .background(RoundedRectangle(cornerRadius: 9).fill(Ink.frost))
                    }
                    .buttonStyle(.plain)
                    .disabled(newHost.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .onAppear {
            // 调试：--nas=192.168.1.10:8420 启动时自动读一次网关设备列表
            if nasHost.isEmpty,
               let arg = CommandLine.arguments.first(where: { $0.hasPrefix("--nas=") }) {
                nasHost = String(arg.dropFirst("--nas=".count))
                loadNas()
            }
        }
    }

    /// 归一化 NAS 地址：去掉协议头和结尾斜杠
    private func nasBase() -> String {
        var s = nasHost.trimmingCharacters(in: .whitespacesAndNewlines)
        for p in ["http://", "https://"] where s.hasPrefix(p) { s.removeFirst(p.count) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// NAS 上某台设备在 Mac 里的地址：网关支持 /d/<设备ID>/events 这种按设备取值
    private func nasEntryHost(_ d: NasDevice) -> String {
        "\(nasBase())/d/\(d.dev)"
    }

    private func nasAdded(_ d: NasDevice) -> Bool {
        let base = nasBase()
        if store.devices.contains(where: { $0.host == "\(base)/d/\(d.dev)" }) { return true }
        // 旧版只填了 NAS 地址的那条，连的是网关默认设备（在线列表第一台）
        if store.devices.contains(where: { $0.host == base }) {
            let def = nasList.first(where: { ($0.status ?? "") == "online" }) ?? nasList.first
            if def?.dev == d.dev { return true }
        }
        return false
    }

    private func loadNas() {
        let base = nasBase()
        guard !base.isEmpty, !nasLoading else { return }
        nasLoading = true
        nasError = nil
        Task { @MainActor in
            let text = await curlText("http://\(base)/api/state")
            nasLoading = false
            guard let text, let data = text.data(using: .utf8),
                  let snap = try? JSONDecoder().decode(NasSnapshot.self, from: data) else {
                nasList = []
                nasError = "读不到 http://\(base)/api/state，确认 NAS 网页能打开"
                return
            }
            nasList = snap.devices
            if nasList.isEmpty { nasError = "NAS 上还没有传感器上报" }
        }
    }

    private func field(_ placeholder: String, text: Binding<String>, mono: Bool) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: mono ? .monospaced : .default))
            .padding(.horizontal, 10).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.stroke, lineWidth: 0.9))
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Ink.mist)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
    }
}

// MARK: - App

/// 曲线弹窗：独立可拖拽缩放的窗口，尺寸自动记住
@MainActor
final class ChartWindow {
    private static var window: NSWindow?
    private static var host: NSHostingView<AnyView>?
    private static let autosave = "AirDeckChartWindow"

    static func show(metric: MetricKey, store: Store) {
        AppDelegate.current?.dismissPopover()
        let w = window ?? make()
        host?.rootView = AnyView(
            DetailView(metric: metric, inWindow: true).environmentObject(store))
        w.title = metric.title
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        installMonitors()
    }

    private static var outsideMonitor: Any?
    private static var localMonitor: Any?

    static func hide() {
        removeMonitors()
        window?.orderOut(nil)
    }

    private static func installMonitors() {
        removeMonitors()
        // 点其他 App 的任意位置 → 关（全局监听，鼠标事件不需要辅助功能权限）
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]) { _ in
            Task { @MainActor in
                guard let w = window, w.isVisible else { return }
                if !w.frame.contains(NSEvent.mouseLocation) { hide() }
            }
        }
        // 点本 App 的其他窗口（状态栏、弹窗）→ 关
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { event in
            Task { @MainActor in
                guard let w = window, w.isVisible, event.window !== w else { return }
                hide()
            }
            return event
        }
    }

    private static func removeMonitors() {
        if let m = outsideMonitor { NSEvent.removeMonitor(m); outsideMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
    }

    /// 退出前把当前尺寸写盘（用户拉完直接退出也不会丢）
    static func saveFrame() {
        window?.saveFrame(usingName: autosave)
    }

    private static func make() -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.backgroundColor = NSColor(red: 0.039, green: 0.059, blue: 0.075, alpha: 1)
        w.appearance = NSAppearance(named: .darkAqua)
        w.minSize = NSSize(width: 420, height: 330)
        w.isReleasedWhenClosed = false
        w.title = "曲线"

        let hv = NSHostingView(rootView: AnyView(EmptyView()))
        w.contentView = hv

        // 拉多大下次就多大
        w.setFrameAutosaveName(autosave)
        if !w.setFrameUsingName(autosave) { w.center() }

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: w, queue: .main
        ) { _ in
            Task { @MainActor in removeMonitors() }
        }

        window = w
        host = hv
        return w
    }
}

/// 状态栏里的 SwiftUI 视图不该吃掉点击，要让事件回到 NSStatusBarButton
final class PassthroughHosting<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@main
enum AirDeckMain {
    static var delegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let d = AppDelegate()
        delegate = d
        app.delegate = d
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    static weak var current: AppDelegate?
    private let store = Store()
    private var statusItem: NSStatusItem?
    private var hosting: PassthroughHosting<AnyView>?
    private let popover = NSPopover()
    private var sink: AnyCancellable?
    private var hotKey: EventHotKeyRef?

    func dismissPopover() {
        removePopoverMonitors()
        if popover.isShown { popover.performClose(nil) }
        store.setLive(false)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.current = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item

        let hv = PassthroughHosting(rootView: AnyView(MenuBarLabel().environmentObject(store)))
        hosting = hv

        if let button = item.button {
            button.addSubview(hv)
            button.target = self
            button.action = #selector(togglePopover)
        }

        // 调试：--devices 直接打开设备管理页（顺便验证 NAS 设备列表）
        let startRoute: Route = CommandLine.arguments.contains("--devices") ? .manager : .overview
        let panel = MainPanel(initialRoute: startRoute, onHeightChange: { [weak popover] h in
            guard let popover else { return }
            let size = NSSize(width: 390, height: h)
            if popover.contentSize != size { popover.contentSize = size }
        })
        popover.contentViewController = NSHostingController(
            rootView: AnyView(panel.environmentObject(store)))
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        // 连不上时保持普通 App 身份，macOS 才肯弹「本地网络」授权框
        store.onFirstConnect = {
            NSApp.setActivationPolicy(.accessory)
        }
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            NSApp.activate(ignoringOtherApps: true)
        }

        sink = store.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.layout() }
        }
        installHotKey()
        layout()
        // 首帧宽度可能还没算准，下一轮 runloop 再量一次
        DispatchQueue.main.async { [weak self] in self?.layout() }

        // 调试：--panel 直接展开面板
        if CommandLine.arguments.contains("--panel") || CommandLine.arguments.contains("--devices") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.togglePopover()
            }
        }
        // 调试：--chart 直接开曲线窗口
        if CommandLine.arguments.contains("--chart") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                ChartWindow.show(metric: .co2, store: self.store)
            }
        }
    }

    /// ⌥⌘A 随时唤起 / 收起面板（Carbon 热键不需要辅助功能权限）
    private func installHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let app = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { app.togglePopover() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)

        let id = EventHotKeyID(signature: OSType(0x4144524B), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_A),
                            UInt32(cmdKey | optionKey),
                            id, GetApplicationEventTarget(), 0, &hotKey)
    }

    private func layout() {
        guard let item = statusItem, let hv = hosting, let button = item.button else { return }
        hv.layoutSubtreeIfNeeded()
        let size = hv.fittingSize
        guard size.width > 0 else { return }
        let y = max(0, (button.bounds.height - size.height) / 2)
        hv.frame = NSRect(x: 3, y: y, width: size.width, height: size.height)
        item.length = size.width + 8
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func popoverDidClose(_ notification: Notification) {
        removePopoverMonitors()
        store.setLive(false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        ChartWindow.saveFrame()
        store.saveAll()
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            ChartWindow.hide()
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            store.setLive(true)
            installPopoverMonitors()
        }
    }

    // MARK: 点外面关闭

    private var popoverOutsideMonitor: Any?
    private var popoverLocalMonitor: Any?

    private func installPopoverMonitors() {
        removePopoverMonitors()
        popoverOutsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.dismissPopover() }
        }
        popoverLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            Task { @MainActor in
                guard let self, self.popover.isShown else { return }
                let popoverWindow = self.popover.contentViewController?.view.window
                let statusWindow = self.statusItem?.button?.window
                // 点状态栏按钮本身交给 togglePopover 处理，其余本 App 窗口一律关掉
                if event.window !== popoverWindow && event.window !== statusWindow {
                    self.dismissPopover()
                }
            }
            return event
        }
    }

    private func removePopoverMonitors() {
        if let m = popoverOutsideMonitor { NSEvent.removeMonitor(m); popoverOutsideMonitor = nil }
        if let m = popoverLocalMonitor { NSEvent.removeMonitor(m); popoverLocalMonitor = nil }
    }
}
