// 股票哨兵 — Mac 小 app（畫面）。
// 真正做事的是 watch.py；這個 app 只負責：叫它跑、把結果顯示出來、改設定、開關背景自動盯。
// 執行用的東西都放在 ~/Library/Application Support/StockWatch/（不放桌面或文件夾，
// 因為背景程式讀桌面／文件夾會被 macOS 擋）。

import SwiftUI
import AppKit
import Combine
import Charts

// MARK: - 位置

/// 測試用：設了環境變數 STOCKWATCH_HOME，就把東西放那裡，不碰真的那一份。
let supportDir: URL = {
    if let p = ProcessInfo.processInfo.environment["STOCKWATCH_HOME"], !p.isEmpty {
        return URL(fileURLWithPath: p, isDirectory: true)
    }
    return FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("StockWatch", isDirectory: true)
}()
let pythonPath = supportDir.appendingPathComponent(".venv/bin/python").path
let scriptPath = supportDir.appendingPathComponent("watch.py").path
let configURL = supportDir.appendingPathComponent("config.json")
let secretsURL = supportDir.appendingPathComponent("secrets.env")
let agentLabel = "com.lonny.stock-watch"
let agentURL = URL(fileURLWithPath: NSHomeDirectory())
    .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
/// 登入 Mac 時自動開（只待在選單列）用的排程
let loginLabel = "com.lonny.stock-watch.menubar"
let loginURL = URL(fileURLWithPath: NSHomeDirectory())
    .appendingPathComponent("Library/LaunchAgents/\(loginLabel).plist")
let startHidden = CommandLine.arguments.contains("--start-hidden")
let toolPath = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

// MARK: - 資料（對應 watch.py --status 印出來的 JSON）

struct NewsItem: Codable, Identifiable {
    let impact: Int
    let importance: Int
    let reason: String?
    let title: String
    let link: String
    let source: String
    let at: String
    var id: String { link + title }
}

let dayFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    return f
}()

/// 圖表橫軸的日期：月/日
let axisDay: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "M/d"
    return f
}()

/// "2026-12-09" → "12/9"
func monthDay(_ ymd: String) -> String {
    guard let d = dayFormatter.date(from: ymd) else { return ymd }
    return axisDay.string(from: d)
}

/// 一天的收盤價
struct Bar: Codable, Identifiable {
    let d: String
    let c: Double
    var id: String { d }
    var date: Date { dayFormatter.date(from: d) ?? .distantPast }
}

/// 一天的消息分數（好壞 × 重要度 加總）
struct DayScore: Codable, Identifiable {
    let d: String
    let s: Int
    var id: String { d }
    var date: Date { dayFormatter.date(from: d) ?? .distantPast }
}

struct Stock: Codable, Identifiable {
    let code: String
    let name: String
    let price: Double?
    let change_pct: Double?
    let price_date: String?
    let history: [Bar]?
    let day_scores: [DayScore]?
    var bars: [Bar] { history ?? [] }
    var scores: [DayScore] { day_scores ?? [] }
    let score: Int
    let n: Int
    let n_big: Int
    let items: [NewsItem]
    let signals: [Signal]?
    var id: String { code }
    var sigs: [Signal] { signals ?? [] }
    /// 有亮燈的訊號（卡片和選單列上顯示成小標籤）
    var flags: [Signal] { sigs.filter { $0.level == "good" || $0.level == "warn" } }
    let ticker: String?
    let market: String?
    /// 畫面上顯示的短代號（馬股的代碼是數字，用設定裡的短名）
    var symbol: String { ticker ?? (code.split(separator: ".").last.map(String.init) ?? code) }
    /// 代碼裡點後面那一段（馬股是四位數字）
    var number: String { code.split(separator: ".").last.map(String.init) ?? code }
    /// 有消息：有消息分數或有重要消息
    var hasNews: Bool { score != 0 || n_big > 0 }
    /// 有動靜：有消息，或有訊號亮燈
    var isActive: Bool { hasNews || !flags.isEmpty }
    /// 排順序用：消息分數離 0 越遠越前面，再看重要消息幾則、亮幾個燈
    var activity: Int { abs(score) * 1000 + n_big * 10 + flags.count }
}

/// 照動靜大小排（一樣的維持原本順序）
func byActivity(_ list: [Stock]) -> [Stock] {
    list.enumerated().sorted {
        $0.element.activity != $1.element.activity
            ? $0.element.activity > $1.element.activity : $0.offset < $1.offset
    }.map(\.element)
}

/// 完整視窗上面那排分類
enum StockFilter: String, CaseIterable, Identifiable {
    case active = "有動靜", us = "美股", my = "馬股", all = "全部"
    var id: String { rawValue }
    func has(_ s: Stock) -> Bool {
        switch self {
        case .active: return s.isActive
        case .us: return s.market == "US"
        case .my: return s.market == "MY"
        case .all: return true
        }
    }
}

/// 新聞以外的訊號（內部人買進、動能、放空餘額）
struct Signal: Codable, Identifiable {
    let key: String
    let title: String
    let level: String      // good 亮綠 / warn 亮橘 / neutral 沒事 / none 沒資料
    let text: String?
    let detail: String?
    let as_of: String?
    let source: String?
    var id: String { key }
    var color: Color { level == "good" ? .green : (level == "warn" ? .orange : .secondary) }
    var icon: String {
        switch level {
        case "good": return "arrow.up.right.circle.fill"
        case "warn": return "exclamationmark.triangle.fill"
        case "neutral": return "minus.circle"
        default: return "questionmark.circle"
        }
    }
    /// 卡片上的短標籤
    var tag: String {
        switch (key, level) {
        case ("insider", "good"): return "內部人買進"
        case ("momentum", "good"): return "動能強"
        case ("momentum", "warn"): return "動能弱"
        case ("short", "warn"): return "放空警示"
        default: return title
        }
    }
}

/// "2026-12-10T15:42:14" → "5 分鐘前"
func relativeTime(_ iso: String) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    guard let d = f.date(from: iso) else { return iso }
    if -d.timeIntervalSinceNow < 60 { return "剛剛" }
    let rf = RelativeDateTimeFormatter()
    rf.locale = Locale(identifier: "zh_TW")
    rf.unitsStyle = .short
    return rf.localizedString(for: d, relativeTo: Date())
}

struct AlertRow: Codable, Identifiable {
    let at: String
    let text: String
    var id: String { at + text }
}

struct LastRun: Codable {
    let at: String
    let status: [String: String]
    let n_items: Int
    let n_new: Int
    let n_scores: Int
    let n_alerts: Int
    let error: String?
}

struct Status: Codable {
    let last_run: LastRun?
    let stocks: [Stock]
    let alerts: [AlertRow]
    let opend_open: Bool
    let telegram: Bool
    let engine: String
}

// MARK: - 跑外部程式

@discardableResult
func runProcess(_ exe: String, _ args: [String], mergeErr: Bool = false,
                onChunk: ((String) -> Void)? = nil) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = toolPath
    env["PYTHONUNBUFFERED"] = "1"
    p.environment = env
    if FileManager.default.fileExists(atPath: supportDir.path) {
        p.currentDirectoryURL = supportDir
    }
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = mergeErr ? pipe : FileHandle.nullDevice
    do { try p.run() } catch { return (-1, error.localizedDescription) }
    var data = Data()
    let h = pipe.fileHandleForReading
    while true {
        let d = h.availableData
        if d.isEmpty { break }
        data.append(d)
        if let onChunk, let s = String(data: d, encoding: .utf8) { onChunk(s) }
    }
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

// MARK: - 狀態

final class Store: ObservableObject {
    @Published var status: Status?
    @Published var running = false
    @Published var runLine = ""
    @Published var background = false
    @Published var loginStart = false
    @Published var banner: String?
    @Published var installed = true
    /// 第一次開：正在把執行用的東西裝好
    @Published var settingUp = false
    /// 安裝時卡在哪，或哪一部分沒裝起來
    @Published var setupNote: String?
    /// 選單列點了某一支 → 主視窗打開時把它展開
    @Published var expandRequest: String?
    private var timer: Timer?

    init() {
        // 每分鐘重讀一次狀態，背景排程跑完的結果才會出現在選單列和視窗
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self, !self.running else { return }
            self.refresh()
        }
        loginStart = Store.loginOn()
        if loginStart { Store.writeLoginAgent() }   // app 被搬過位置的話，把路徑改成現在的
        ensureRuntime {
            self.refresh()
            self.updatePrices()
        }
    }

    // 第一次開（或 app 換了新版）：把 app 裡帶的程式放到 Application Support，建好 Python 環境。

    struct SetupError: Error { let text: String }

    /// 找一個能用的 Python 3。/usr/bin/python3 要裝了 Apple 的命令列工具才是真的。
    static func findPython() -> String? {
        let fm = FileManager.default
        for p in ["/opt/homebrew/bin/python3", "/usr/local/bin/python3",
                  "/Library/Frameworks/Python.framework/Versions/Current/bin/python3"]
        where fm.isExecutableFile(atPath: p) { return p }
        if fm.isExecutableFile(atPath: "/usr/bin/python3"),
           runProcess("/usr/bin/xcode-select", ["-p"]).code == 0 { return "/usr/bin/python3" }
        return nil
    }

    func ensureRuntime(then done: @escaping () -> Void) {
        let fm = FileManager.default
        let res = Bundle.main.resourceURL
        let needPython = !fm.fileExists(atPath: pythonPath)
        if needPython { settingUp = true }
        DispatchQueue.global(qos: .userInitiated).async {
            var note: String?
            do {
                try fm.createDirectory(at: supportDir.appendingPathComponent("data"),
                                       withIntermediateDirectories: true)
                // 1. 程式檔：app 裡帶的那份跟上次放的不一樣才換（對 runtime-stamp）
                if let res, let stamp = try? String(contentsOf: res.appendingPathComponent("runtime-stamp"),
                                                    encoding: .utf8) {
                    let mark = supportDir.appendingPathComponent(".bundle-stamp")
                    let have = try? String(contentsOf: mark, encoding: .utf8)
                    if !fm.fileExists(atPath: scriptPath) || have != stamp {
                        for f in ["watch.py", "signals.py"] {
                            let src = res.appendingPathComponent(f)
                            let dst = supportDir.appendingPathComponent(f)
                            guard fm.fileExists(atPath: src.path) else { continue }
                            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                            try fm.copyItem(at: src, to: dst)
                        }
                        try stamp.write(to: mark, atomically: true, encoding: .utf8)
                    }
                    let template = res.appendingPathComponent("config.json")
                    if !fm.fileExists(atPath: configURL.path), fm.fileExists(atPath: template.path) {
                        try fm.copyItem(at: template, to: configURL)
                    }
                }
                // 2. Python 環境
                if needPython {
                    guard let py = Store.findPython() else {
                        throw SetupError(text: "找不到 Python 3。先裝 Python（python.org 下載，或在終端機跑 xcode-select --install），再重開哨兵。")
                    }
                    let venv = runProcess(py, ["-m", "venv", supportDir.appendingPathComponent(".venv").path],
                                          mergeErr: true)
                    guard venv.code == 0, fm.fileExists(atPath: pythonPath) else {
                        throw SetupError(text: "Python 環境建不起來：" + String(venv.out.suffix(200)))
                    }
                    // moomoo 的讀取套件：裝不起來也能用，只是不能從 moomoo 讀持股
                    let pip = runProcess(pythonPath, ["-m", "pip", "install", "-q", "moomoo-api"], mergeErr: true)
                    if pip.code != 0 {
                        note = "moomoo 的套件沒裝起來（可能沒網路）。新聞和打分照常，只是先讀不到 moomoo 持股；有網路後重開哨兵會再試。"
                        try? "".write(to: supportDir.appendingPathComponent(".moomoo-missing"),
                                      atomically: true, encoding: .utf8)
                    }
                } else if fm.fileExists(atPath: supportDir.appendingPathComponent(".moomoo-missing").path) {
                    let pip = runProcess(pythonPath, ["-m", "pip", "install", "-q", "moomoo-api"], mergeErr: true)
                    if pip.code == 0 { try? fm.removeItem(at: supportDir.appendingPathComponent(".moomoo-missing")) }
                }
            } catch let e as SetupError {
                note = e.text
            } catch {
                note = "安裝沒完成：" + error.localizedDescription
            }
            DispatchQueue.main.async {
                self.settingUp = false
                self.setupNote = note
                done()
            }
        }
    }

    /// 選單列圖示旁邊的短字：消息分數離 0 最遠的那一支
    var menuSummary: String {
        guard let s = status?.stocks.max(by: { abs($0.score) < abs($1.score) }),
              s.score != 0 else { return "" }
        return "\(s.symbol) \(s.score > 0 ? "+" : "")\(s.score)"
    }

    var lastRunShort: String {
        guard let r = status?.last_run else { return "還沒看過" }
        return "上次看：\(relativeTime(r.at))"
    }

    func refresh() {
        installed = FileManager.default.fileExists(atPath: scriptPath)
            && FileManager.default.fileExists(atPath: pythonPath)
        guard installed else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let r = runProcess(pythonPath, [scriptPath, "--status"])
            let st = try? JSONDecoder().decode(Status.self, from: Data(r.out.utf8))
            let bg = Store.agentLoaded()
            DispatchQueue.main.async {
                if let st {
                    self.status = st
                } else {
                    self.banner = "讀不到狀態：" + String(r.out.suffix(160))
                }
                self.background = bg
            }
        }
    }

    /// 只更新股價日線（畫走勢圖用），不抓新聞、不叫 AI。
    func updatePrices() {
        guard installed else { return }
        DispatchQueue.global(qos: .utility).async {
            runProcess(pythonPath, [scriptPath, "--prices"])
            DispatchQueue.main.async { self.refresh() }
        }
    }

    func runNow() {
        guard !running, installed else { return }
        running = true
        runLine = "開始看…"
        banner = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let r = runProcess(pythonPath, [scriptPath], mergeErr: true) { chunk in
                if let last = chunk.split(separator: "\n").last {
                    let line = Store.stripTime(String(last))
                    DispatchQueue.main.async { self.runLine = line }
                }
            }
            DispatchQueue.main.async {
                self.running = false
                if r.code != 0 {
                    let last = r.out.split(separator: "\n").last.map(String.init) ?? "不明原因"
                    self.banner = "這次沒跑完：" + Store.stripTime(last)
                }
                self.refresh()
            }
        }
    }

    /// 記錄檔每行開頭是「2026-12-10 15:42:14 」，顯示時拿掉。
    static func stripTime(_ s: String) -> String {
        if s.count > 20, s.prefix(4).allSatisfy(\.isNumber) { return String(s.dropFirst(20)) }
        return s
    }

    // 背景自動盯：macOS 的排程（LaunchAgent），每 30 分鐘叫 watch.py 跑一次。

    // 登入 Mac 時自動開：登入後 macOS 的排程叫 `open` 把這個 app 開起來，帶 --start-hidden（只待在選單列）。

    static func loginOn() -> Bool { FileManager.default.fileExists(atPath: loginURL.path) }

    @discardableResult
    static func writeLoginAgent() -> String? {
        let plist: [String: Any] = [
            "Label": loginLabel,
            "ProgramArguments": ["/usr/bin/open", "-g", "-a", Bundle.main.bundlePath,
                                 "--args", "--start-hidden"],
            "RunAtLoad": true,
        ]
        do {
            try FileManager.default.createDirectory(
                at: loginURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let d = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            if (try? Data(contentsOf: loginURL)) != d { try d.write(to: loginURL) }
            return nil
        } catch {
            return "設不起來：" + error.localizedDescription
        }
    }

    func setLoginStart(_ on: Bool) {
        var err: String?
        if on {
            err = Store.writeLoginAgent()
        } else {
            runProcess("/bin/launchctl", ["bootout", "gui/\(getuid())/\(loginLabel)"])
            try? FileManager.default.removeItem(at: loginURL)
        }
        loginStart = Store.loginOn()
        if let err { banner = err }
    }

    static func agentLoaded() -> Bool {
        runProcess("/bin/launchctl", ["print", "gui/\(getuid())/\(agentLabel)"]).code == 0
    }

    func setBackground(_ on: Bool) {
        DispatchQueue.global(qos: .userInitiated).async {
            var err: String?
            if on {
                let plist: [String: Any] = [
                    "Label": agentLabel,
                    "ProgramArguments": [pythonPath, scriptPath],
                    "EnvironmentVariables": ["PATH": toolPath],
                    "StartInterval": 1800,
                    "RunAtLoad": true,
                    "WorkingDirectory": supportDir.path,
                    "StandardOutPath": supportDir.appendingPathComponent("data/launchd.log").path,
                    "StandardErrorPath": supportDir.appendingPathComponent("data/launchd.log").path,
                ]
                do {
                    try FileManager.default.createDirectory(
                        at: agentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let d = try PropertyListSerialization.data(
                        fromPropertyList: plist, format: .xml, options: 0)
                    try d.write(to: agentURL)
                    runProcess("/bin/launchctl", ["bootout", "gui/\(getuid())/\(agentLabel)"])
                    let r = runProcess("/bin/launchctl",
                                       ["bootstrap", "gui/\(getuid())", agentURL.path], mergeErr: true)
                    if r.code != 0 { err = "開不起來：" + r.out }
                } catch {
                    err = "開不起來：" + error.localizedDescription
                }
            } else {
                runProcess("/bin/launchctl", ["bootout", "gui/\(getuid())/\(agentLabel)"])
                try? FileManager.default.removeItem(at: agentURL)
            }
            let bg = Store.agentLoaded()
            DispatchQueue.main.async {
                self.background = bg
                if let err { self.banner = err }
            }
        }
    }
}

// MARK: - 小元件

struct ScoreBadge: View {
    let value: Int
    var big = false
    var color: Color { value > 0 ? .green : (value < 0 ? .red : .secondary) }
    var body: some View {
        Text(value > 0 ? "+\(value)" : "\(value)")
            .font(.system(size: big ? 17 : 12, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(color)
            .frame(minWidth: big ? 34 : 22)
            .padding(.horizontal, big ? 8 : 5)
            .padding(.vertical, big ? 5 : 2)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: big ? 8 : 5))
    }
}

struct Dot: View {
    let ok: Bool
    var body: some View {
        Circle().fill(ok ? Color.green : Color.orange).frame(width: 7, height: 7)
    }
}

/// 卡片上的小走勢線：近 30 個交易日
struct Sparkline: View {
    let bars: [Bar]
    var body: some View {
        let pts = Array(bars.suffix(30))
        let lo = pts.map(\.c).min() ?? 0
        let hi = pts.map(\.c).max() ?? 1
        let up = (pts.last?.c ?? 0) >= (pts.first?.c ?? 0)
        Chart(Array(pts.enumerated()), id: \.offset) { i, b in
            LineMark(x: .value("第幾天", i), y: .value("收盤", b.c))
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: lo...max(hi, lo + 0.01))
        .foregroundStyle(up ? Color.green : Color.red)
        .frame(width: 60, height: 26)
        .help("近 30 個交易日的收盤價")
    }
}

/// 點開後的大圖：上面股價，下面每天的消息分數，左右對齊同一條時間軸。
struct PriceChart: View {
    let stock: Stock
    @State private var range = 66
    @State private var picked: Date?
    private let axisWidth: CGFloat = 46

    var body: some View {
        let bs = Array(stock.bars.suffix(range))
        if bs.count < 2 {
            Text(stock.code.hasPrefix("US.")
                 ? "還沒有走勢資料，按一次「現在看一次」就會抓。"
                 : "這支沒有股價資料。馬股要 moomoo 帳戶有馬股報價權限才有走勢圖。")
                .font(.caption).foregroundStyle(.secondary)
                .padding(12)
        } else {
            chart(bs)
        }
    }

    @ViewBuilder
    func chart(_ bs: [Bar]) -> some View {
        let lo = bs.map(\.c).min() ?? 0
        let hi = bs.map(\.c).max() ?? 1
        let pad = max((hi - lo) * 0.08, 0.01)
        let first = bs.first!.c
        let last = bs.last!.c
        let color: Color = last >= first ? .green : .red
        let x0 = bs.first!.date
        let x1 = max(bs.last!.date, Calendar.current.startOfDay(for: Date())).addingTimeInterval(86400)
        let pickedBar = picked.flatMap { p in
            bs.min { abs($0.date.timeIntervalSince(p)) < abs($1.date.timeIntervalSince(p)) }
        }
        let scores = stock.scores.filter { $0.date >= x0 && $0.date <= x1 }
        let maxAbs = max(scores.map { abs($0.s) }.max() ?? 1, 1)
        let barW: CGFloat = range <= 22 ? 9 : (range <= 66 ? 5 : 2)

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let b = pickedBar {
                    Text("\(b.d)　收盤 \(String(format: "%.2f", b.c))")
                        .monospacedDigit()
                } else {
                    Text("這段期間 \(String(format: "%+.1f%%", (last - first) / first * 100))")
                        .foregroundStyle(color).monospacedDigit()
                    if let d = stock.price_date {
                        Text("· \(monthDay(d)) 收盤價").foregroundStyle(.secondary).lineLimit(1)
                            .help("這是 \(d) 的收盤價，不是即時價。連上 moomoo 才有即時價。")
                    }
                }
                Spacer()
                Picker("", selection: $range) {
                    Text("1 月").tag(22)
                    Text("3 月").tag(66)
                    Text("1 年").tag(260)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).frame(width: 140)
            }
            .font(.caption)

            Chart {
                ForEach(bs) { b in
                    AreaMark(x: .value("日期", b.date),
                             yStart: .value("底", lo - pad), yEnd: .value("收盤", b.c))
                        .foregroundStyle(LinearGradient(
                            colors: [color.opacity(0.22), color.opacity(0.0)],
                            startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("日期", b.date), y: .value("收盤", b.c))
                        .foregroundStyle(color)
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1.8))
                }
                if let b = pickedBar {
                    RuleMark(x: .value("日期", b.date))
                        .foregroundStyle(Color.secondary.opacity(0.5))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                    PointMark(x: .value("日期", b.date), y: .value("收盤", b.c))
                        .foregroundStyle(color).symbolSize(40)
                }
            }
            .chartXScale(domain: x0...x1)
            .chartYScale(domain: (lo - pad)...(hi + pad))
            .chartXSelection(value: $picked)
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { v in
                    AxisGridLine()
                    AxisValueLabel {
                        if let d = v.as(Double.self) {
                            Text(String(format: d >= 1000 ? "%.0f" : "%.1f", d))
                                .monospacedDigit()
                                .frame(width: axisWidth, alignment: .leading)
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { v in
                    AxisGridLine()
                    AxisValueLabel {
                        // 固定寫成「月/日」，不跟系統地區換成「日/月」
                        if let d = v.as(Date.self) { Text(axisDay.string(from: d)) }
                    }
                }
            }
            .frame(height: 150)

            Chart {
                RuleMark(y: .value("零", 0)).foregroundStyle(Color.secondary.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                ForEach(scores) { sc in
                    BarMark(x: .value("日期", sc.date), y: .value("分數", sc.s), width: .fixed(barW))
                        .foregroundStyle(sc.s >= 0 ? Color.green : Color.red)
                        .cornerRadius(1.5)
                }
            }
            .chartXScale(domain: x0...x1)
            .chartYScale(domain: -maxAbs...maxAbs)
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .trailing, values: [0]) { _ in
                    AxisValueLabel {
                        Text("消息分數").font(.caption2)
                            .frame(width: axisWidth, alignment: .leading)
                    }
                }
            }
            .frame(height: 40)

            Text("下面那排是每天的消息分數，從今天開始累積。累積久了，就能對照「分數出現之後股價怎麼走」。")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 8)
    }
}

/// 點開股票後的「其他訊號」：內部人買進、動能、放空餘額
struct SignalsSection: View {
    let signals: [Signal]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("其他訊號").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(signals) { s in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: s.icon).foregroundStyle(s.color)
                        .font(.callout).frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title).font(.callout.weight(.medium))
                        Text(s.text ?? "").font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        Text([s.as_of.map { "資料到 \(monthDay($0))" }, s.source]
                                .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption2).foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .help(s.detail ?? "")
            }
            Text("這三項是研究裡「幾百檔平均起來機率稍微偏一邊」的訊號，不是這一支會漲會跌的預告。滑鼠停在上面看說明。")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }
}

/// 訊號的小標籤
struct FlagTag: View {
    let signal: Signal
    var body: some View {
        Text(signal.tag).font(.caption2.weight(.medium))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(signal.color.opacity(0.16), in: Capsule())
            .foregroundStyle(signal.color)
            .lineLimit(1).fixedSize()
    }
}

struct NewsRow: View {
    let item: NewsItem
    @State private var hover = false
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ScoreBadge(value: item.impact)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.reason ?? "").font(.callout)
                    if item.importance >= 2 {
                        Text(item.importance >= 3 ? "很重要" : "重要")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Text(item.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
            Image(systemName: "arrow.up.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .opacity(hover ? 1 : 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(hover ? Color.primary.opacity(0.05) : Color.clear)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture {
            if let u = URL(string: item.link) { NSWorkspace.shared.open(u) }
        }
        .help("點一下看原文")
    }
}

struct StockCard: View {
    let stock: Stock
    let expanded: Bool
    let toggle: () -> Void

    var symbol: String { stock.symbol }
    var nameLine: String {
        stock.symbol == stock.number ? stock.name : "\(stock.name) · \(stock.number)"
    }
    var subtitle: String {
        if stock.n == 0 { return "近 24 小時沒有相關消息" }
        return "近 24 小時 \(stock.n) 則" + (stock.n_big > 0 ? " · 重要 \(stock.n_big) 則" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(symbol).font(.headline)
                            if stock.name != symbol {
                                Text(nameLine).font(.subheadline)
                                    .foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                        if !stock.flags.isEmpty {
                            HStack(spacing: 4) { ForEach(stock.flags) { FlagTag(signal: $0) } }
                        }
                    }
                    Spacer(minLength: 4)
                    if stock.bars.count >= 2 { Sparkline(bars: stock.bars) }
                    if let p = stock.price, let c = stock.change_pct {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(String(format: "%.2f", p)).font(.callout).monospacedDigit()
                            Text(String(format: "%+.1f%%", c)).font(.caption).monospacedDigit()
                                .foregroundStyle(c >= 0 ? .green : .red)
                        }
                        .frame(minWidth: 52, alignment: .trailing)
                        .help(stock.price_date.map { "\($0) 收盤價，不是即時價。連上 moomoo 才有即時價。" }
                              ?? "moomoo 即時價")
                    }
                    ScoreBadge(value: stock.score, big: true)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Divider()
                PriceChart(stock: stock)
                if !stock.sigs.isEmpty {
                    Divider()
                    SignalsSection(signals: stock.sigs).id("signals-" + stock.code)
                }
                if !stock.items.isEmpty {
                    Divider()
                    VStack(spacing: 0) {
                        ForEach(stock.items) { NewsRow(item: $0) }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
}

// MARK: - 主畫面

struct ContentView: View {
    @EnvironmentObject private var store: Store
    @State private var showSettings = false
    @State private var expanded: Set<String> = []
    @State private var showAlerts = false
    @State private var previewMenu = false
    @State private var scrollTarget: String?
    @State private var filter: StockFilter = .active

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !store.installed {
                notInstalled
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if let n = store.setupNote { bannerView(n) }
                            if let b = store.banner ?? lastError { bannerView(b) }
                            statusBox
                            stocksSection
                            alertsSection
                        }
                        .padding(16)
                    }
                    // 要捲到哪（選單列點了某一支，或啟動參數 --scroll-to）
                    .onChange(of: scrollTarget) { _, target in
                        guard let target else { return }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            withAnimation { proxy.scrollTo(target, anchor: .top) }
                            scrollTarget = nil
                        }
                    }
                }
            }
            Divider()
            footer
        }
        .frame(minWidth: 400, idealWidth: 440, minHeight: 520, idealHeight: 700)
        .onAppear {
            NSApp.setActivationPolicy(.regular)     // 視窗開著：Dock 有圖示
            store.refresh()
            takeExpandRequest()
            if CommandLine.arguments.contains("--preview-menu") { previewMenu = true }
            // 啟動參數：--scroll-to 代碼 或 signals-代碼 → 捲到那裡（測試用）
            if let i = CommandLine.arguments.firstIndex(of: "--scroll-to"),
               i + 1 < CommandLine.arguments.count {
                scrollTarget = CommandLine.arguments[i + 1]
            }
            // 啟動參數：--expand 代碼 → 開著就把那支展開
            if let i = CommandLine.arguments.firstIndex(of: "--expand"),
               i + 1 < CommandLine.arguments.count {
                expanded.insert(CommandLine.arguments[i + 1])
                filter = .all
            }
            // 啟動參數（測試用）：--filter 全部／美股／馬股／有動靜；--settings 直接開設定
            if let i = CommandLine.arguments.firstIndex(of: "--filter"),
               i + 1 < CommandLine.arguments.count,
               let f = StockFilter(rawValue: CommandLine.arguments[i + 1]) { filter = f }
            if CommandLine.arguments.contains("--settings") { showSettings = true }
            // 啟動參數（測試和自動化用）：--run-now 開了就看一次；--background-on/off 開關背景自動盯
            if CommandLine.arguments.contains("--run-now") { store.runNow() }
            if CommandLine.arguments.contains("--background-on") { store.setBackground(true) }
            if CommandLine.arguments.contains("--background-off") { store.setBackground(false) }
            if CommandLine.arguments.contains("--login-on") { store.setLoginStart(true) }
            if CommandLine.arguments.contains("--login-off") { store.setLoginStart(false) }
        }
        .onDisappear { NSApp.setActivationPolicy(.accessory) }   // 視窗關掉：只留選單列
        .onChange(of: store.expandRequest) { _, _ in takeExpandRequest() }
        .sheet(isPresented: $previewMenu) { MenuPanel().environmentObject(store) }
        .sheet(isPresented: $showSettings, onDismiss: { store.updatePrices() }) {
            SettingsView(store: store)
        }
    }

    func takeExpandRequest() {
        // 不在這裡清掉請求：視窗關掉後舊畫面還活著，會搶先把請求吃掉（MenuPanel.openMain 兩秒後自己清）
        if let c = store.expandRequest {
            // 那一支不在現在這個分類裡：切到「全部」才看得到
            if let s = store.status?.stocks.first(where: { $0.code == c }), !filter.has(s) { filter = .all }
            expanded = [c]
            scrollTarget = c
        }
    }

    var lastError: String? {
        guard let e = store.status?.last_run?.error, !e.isEmpty else { return nil }
        return "上次沒跑完：" + e
    }

    var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("股票哨兵").font(.title3.weight(.semibold))
                Text(store.running ? store.runLine : lastRunText)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if store.running { ProgressView().controlSize(.small) }
            Button(store.running ? "正在看…" : "現在看一次") { store.runNow() }
                .buttonStyle(.borderedProminent)
                .disabled(store.running || !store.installed)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    var lastRunText: String {
        guard let r = store.status?.last_run else { return "還沒看過，按右邊開始" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        var when = r.at
        if let d = f.date(from: r.at) {
            let rf = RelativeDateTimeFormatter()
            rf.locale = Locale(identifier: "zh_TW")
            rf.unitsStyle = .short
            when = -d.timeIntervalSinceNow < 60 ? "剛剛" : rf.localizedString(for: d, relativeTo: Date())
        }
        return "上次看：\(when) · 新消息 \(r.n_new) 則 · 通知 \(r.n_alerts) 則"
    }

    func bannerView(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.callout).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    var statusBox: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Dot(ok: store.status?.opend_open ?? false)
                if store.status?.opend_open ?? false {
                    Text("moomoo 已連上，會讀你的持股").font(.callout)
                } else {
                    Text("moomoo OpenD 沒開，先盯自訂清單").font(.callout)
                    Spacer()
                    Button("打開 OpenD") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/moomoo_OpenD.app"))
                    }
                    .controlSize(.small)
                }
            }
            HStack(spacing: 8) {
                Dot(ok: store.status?.telegram ?? false)
                Text(store.status?.telegram ?? false
                     ? "通知送到 Telegram" : "通知先送 Mac 右上角（Telegram 還沒設）")
                    .font(.callout)
            }
            Toggle(isOn: Binding(get: { store.background },
                                 set: { store.setBackground($0) })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("背景自動盯").font(.callout)
                    Text("每 30 分鐘看一次，app 關掉也會跑；Mac 睡著時不會跑")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            Toggle(isOn: Binding(get: { store.loginStart },
                                 set: { store.setLoginStart($0) })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("登入 Mac 時自動開").font(.callout)
                    Text("開機登入後自己待在選單列，不跳視窗")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    /// 股票多（超過 8 支）才出現分類；只有一個市場就不分美股／馬股
    func tabs(_ all: [Stock]) -> [StockFilter] {
        guard all.count > 8 else { return [] }
        let both = all.contains { $0.market == "US" } && all.contains { $0.market == "MY" }
        return both ? StockFilter.allCases : [.active, .all]
    }

    var stocksSection: some View {
        let all = store.status?.stocks ?? []
        let tabs = tabs(all)
        let shown = byActivity(tabs.isEmpty ? all : all.filter { filter.has($0) })
        return VStack(alignment: .leading, spacing: 8) {
            Text(all.isEmpty ? "正在盯" : "正在盯 \(all.count) 支")
                .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            if !tabs.isEmpty {
                Picker("", selection: $filter) {
                    ForEach(tabs) { f in
                        Text("\(f.rawValue) \(all.filter { f.has($0) }.count)").tag(f)
                    }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if all.isEmpty {
                Text("清單是空的。到右下角「設定」加股票，或打開 moomoo OpenD。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if shown.isEmpty {
                Text(filter == .active ? "現在沒有哪一支有動靜。點「全部」看整份清單。" : "這一類沒有股票。")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                ForEach(shown) { s in
                    StockCard(stock: s, expanded: expanded.contains(s.code)) {
                        withAnimation(.easeOut(duration: 0.15)) {
                            if expanded.contains(s.code) { expanded.remove(s.code) }
                            else { expanded.insert(s.code) }
                        }
                    }
                    .id(s.code)
                }
            }
        }
    }

    var alertsSection: some View {
        let alerts = store.status?.alerts ?? []
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { showAlerts.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(showAlerts ? 90 : 0))
                    Text("通知紀錄（\(alerts.count)）").font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showAlerts {
                if alerts.isEmpty {
                    Text("還沒送過通知。").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(alerts) { a in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(a.at.replacingOccurrences(of: "T", with: " "))
                            .font(.caption2).foregroundStyle(.tertiary)
                        Text(a.text.split(separator: "\n").prefix(2).joined(separator: "\n"))
                            .font(.callout).textSelection(.enabled)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor),
                                in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    var notInstalled: some View {
        VStack(spacing: 8) {
            Spacer()
            if store.settingUp {
                ProgressView()
                Text("第一次開，正在準備").font(.headline)
                Text("在裝執行用的東西（Python 環境和 moomoo 的讀取套件），要連網路，大約一兩分鐘。")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else {
                Image(systemName: "shippingbox").font(.largeTitle).foregroundStyle(.secondary)
                Text("哨兵的程式還沒裝好").font(.headline)
                Text(store.setupNote ?? "應該在：\(supportDir.path)\n把 app 關掉再開一次；還是不行，就重新下載 app。")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).textSelection(.enabled)
            }
            Spacer()
        }
        .padding(24)
    }

    var footer: some View {
        HStack(spacing: 8) {
            Text("分數 = 每則消息的好壞 × 重要度，加起來。只是提醒你去看，不是買賣建議。")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { showSettings = true } label: { Label("設定", systemImage: "gearshape") }
                .controlSize(.small)
                .disabled(!store.installed)
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
    }
}

// MARK: - 設定

struct WatchRow: Identifiable {
    let id = UUID()
    var code: String
    var name: String
}

struct PersonRow: Identifiable {
    let id = UUID()
    var name: String
}

final class SettingsModel: ObservableObject {
    @Published var watch: [WatchRow] = []
    @Published var people: [PersonRow] = []
    @Published var impact = 4
    @Published var pricePct = 4
    @Published var engine = "claude"
    @Published var token = ""
    @Published var chatID = ""
    private var raw: [String: Any] = [:]

    func load() {
        if let d = try? Data(contentsOf: configURL),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            raw = j
        }
        let wl = (raw["watchlist"] as? [String: Any]) ?? [:]
        watch = wl.filter { !$0.key.hasPrefix("_") }
            .sorted { $0.key < $1.key }
            .map { WatchRow(code: $0.key, name: ($0.value as? String) ?? "") }
        let pl = ((raw["people"] as? [String: Any])?["list"] as? [String]) ?? []
        people = pl.map { PersonRow(name: $0) }
        let al = (raw["alert"] as? [String: Any]) ?? [:]
        impact = (al["news_impact_at_least"] as? Int) ?? 4
        pricePct = Int(((al["price_move_pct_at_least"] as? NSNumber)?.doubleValue) ?? 4)
        engine = ((raw["ai"] as? [String: Any])?["engine"] as? String) ?? "claude"
        if let s = try? String(contentsOf: secretsURL, encoding: .utf8) {
            for line in s.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                if parts[0] == "TELEGRAM_BOT_TOKEN" { token = parts[1] }
                if parts[0] == "TELEGRAM_CHAT_ID" { chatID = parts[1] }
            }
        }
    }

    /// 存檔。成功回 nil，失敗回原因。
    func save() -> String? {
        var wl: [String: Any] = [:]
        if let note = (raw["watchlist"] as? [String: Any])?["_說明"] { wl["_說明"] = note }
        for r in watch {
            var code = r.code.trimmingCharacters(in: .whitespaces).uppercased()
            if code.isEmpty { continue }
            if !code.contains(".") { code = "US." + code }
            let name = r.name.trimmingCharacters(in: .whitespaces)
            wl[code] = name.isEmpty ? String(code.split(separator: ".").last ?? "") : name
        }
        raw["watchlist"] = wl
        var pp = (raw["people"] as? [String: Any]) ?? [:]
        pp["list"] = people.map { $0.name.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        raw["people"] = pp
        var al = (raw["alert"] as? [String: Any]) ?? [:]
        al["news_impact_at_least"] = impact
        al["price_move_pct_at_least"] = pricePct
        raw["alert"] = al
        var ai = (raw["ai"] as? [String: Any]) ?? [:]
        ai["engine"] = engine
        raw["ai"] = ai
        do {
            let d = try JSONSerialization.data(
                withJSONObject: raw, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try d.write(to: configURL, options: .atomic)
            let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let c = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty || !c.isEmpty || FileManager.default.fileExists(atPath: secretsURL.path) {
                let s = "# Telegram 機器人資料。只留在這台 Mac。\nTELEGRAM_BOT_TOKEN=\(t)\nTELEGRAM_CHAT_ID=\(c)\n"
                try s.write(to: secretsURL, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: secretsURL.path)
            }
        } catch {
            return error.localizedDescription
        }
        return nil
    }
}

struct SettingsView: View {
    @ObservedObject var store: Store
    @StateObject private var m = SettingsModel()
    @Environment(\.dismiss) private var dismiss
    @State private var note: String?
    @State private var testing = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ForEach($m.watch) { $r in
                        HStack {
                            TextField("代碼", text: $r.code, prompt: Text("US.KO"))
                                .frame(width: 110)
                            TextField("名字", text: $r.name, prompt: Text("公司名（搜新聞用）"))
                            Button { m.watch.removeAll { $0.id == r.id } } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                        .labelsHidden()
                    }
                    Button("＋ 加一支") { m.watch.append(WatchRow(code: "", name: "")) }
                        .buttonStyle(.borderless)
                } header: {
                    Text("盯哪些股票")
                } footer: {
                    Text("moomoo OpenD 開著時直接讀你的持股，沒開才用這張清單。美股寫 US.代碼，馬股寫 MY.代碼。")
                }

                Section {
                    ForEach($m.people) { $p in
                        HStack {
                            TextField("名字", text: $p.name, prompt: Text("英文全名，例如 Jerome Powell"))
                            Button { m.people.removeAll { $0.id == p.id } } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                        .labelsHidden()
                    }
                    Button("＋ 加一位") { m.people.append(PersonRow(name: "")) }
                        .buttonStyle(.borderless)
                } header: {
                    Text("關鍵人物")
                } footer: {
                    Text("他們講的話上了新聞、又跟你的股票有關，才會算分。")
                }

                Section("什麼時候通知我") {
                    Stepper("單則消息的分數到 ±\(m.impact) 以上（最大 5）", value: $m.impact, in: 1...5)
                    Stepper("股價一天動超過 \(m.pricePct)%（要連上 moomoo 才有）", value: $m.pricePct, in: 1...20)
                }

                Section {
                    Picker("用哪個 AI 讀新聞", selection: $m.engine) {
                        Text("Claude（雲端）").tag("claude")
                        Text("Splash（本機）").tag("splash")
                    }
                } footer: {
                    Text("Claude 用這台 Mac 登入的 Claude Code，算在你的 Claude 方案額度裡。Splash 免費，但 Splash App 要先開著、載好模型。")
                }

                Section {
                    SecureField("Bot Token", text: $m.token)
                    TextField("Chat ID", text: $m.chatID)
                    HStack {
                        Button(testing ? "送出中…" : "存檔並送一則測試") { test() }
                            .disabled(testing)
                        if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
                    }
                } header: {
                    Text("Telegram 通知（可以先不填）")
                } footer: {
                    Text("在 Telegram 找 @BotFather 開一個機器人會拿到 Token。貼上 Token，對你的機器人說一句話，Chat ID 留空按測試，會自動找到。兩格都空著就用 Mac 通知。")
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("儲存") {
                    if let e = m.save() { note = "存不進去：" + e } else { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 480, height: 640)
        .onAppear { m.load() }
    }

    func test() {
        if let e = m.save() { note = "存不進去：" + e; return }
        testing = true
        note = nil
        DispatchQueue.global().async {
            let r = runProcess(pythonPath, [scriptPath, "--test-notify"], mergeErr: true)
            let last = r.out.split(separator: "\n").last.map(String.init) ?? ""
            DispatchQueue.main.async {
                testing = false
                note = r.code == 0 ? Store.stripTime(last) : "沒送成功：" + Store.stripTime(last)
            }
        }
    }
}

// MARK: - App

// MARK: - 選單列

/// 選單列上的圖示和短字
struct MenuLabel: View {
    @ObservedObject var store: Store
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: store.running ? "arrow.triangle.2.circlepath"
                                            : "chart.line.uptrend.xyaxis")
            if !store.menuSummary.isEmpty { Text(store.menuSummary) }
        }
        .onAppear {
            AppBridge.openMain = {
                NSApp.setActivationPolicy(.regular)
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}

/// 給 AppDelegate 用：把主視窗叫出來（做法由 MenuLabel 交出來）
enum AppBridge {
    static var openMain: (() -> Void)?
}

/// 點選單列圖示跳出來的小面板
struct MenuPanel: View {
    @EnvironmentObject private var store: Store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("股票哨兵").font(.headline)
                    Text(store.running ? store.runLine : store.lastRunShort)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if store.running { ProgressView().controlSize(.small) }
                Button(store.running ? "正在看…" : "看一次") { store.runNow() }
                    .controlSize(.small)
                    .disabled(store.running || !store.installed)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)

            Divider()

            if all.isEmpty {
                Text("清單是空的，打開完整視窗到「設定」加股票。")
                    .font(.caption).foregroundStyle(.secondary).padding(12)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(top) { s in MenuStockRow(stock: s) { openMain(s.code) } }
                    if top.isEmpty {
                        Text("\(all.count) 支都沒有動靜")
                            .font(.callout).foregroundStyle(.secondary)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                    }
                    if all.count > top.count {
                        Button { openMain(nil) } label: {
                            HStack {
                                Text(top.isEmpty ? "打開完整視窗看清單"
                                                 : "其他 \(all.count - top.count) 支在完整視窗")
                                Spacer()
                                Image(systemName: "chevron.right")
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }

            Divider()

            Toggle(isOn: Binding(get: { store.background },
                                 set: { store.setBackground($0) })) {
                Text("背景自動盯（每 30 分鐘）").font(.callout)
            }
            .toggleStyle(.switch).controlSize(.mini)
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)

            Toggle(isOn: Binding(get: { store.loginStart },
                                 set: { store.setLoginStart($0) })) {
                Text("登入 Mac 時自動開").font(.callout)
            }
            .toggleStyle(.switch).controlSize(.mini)
            .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 8)

            Divider()

            HStack {
                Button("打開完整視窗") { openMain(nil) }
                Spacer()
                Button("結束哨兵") { NSApp.terminate(nil) }
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .frame(width: 320)
    }

    /// 小面板最多列幾支
    static let maxRows = 6
    var all: [Stock] { store.status?.stocks ?? [] }
    /// 先放有消息的（分數離 0 越遠越前面）；不夠再補有訊號亮燈的
    var top: [Stock] {
        let news = byActivity(all.filter { $0.hasNews })
        let lit = byActivity(all.filter { !$0.hasNews && !$0.flags.isEmpty })
        return Array((news + lit).prefix(MenuPanel.maxRows))
    }

    func openMain(_ code: String?) {
        if let code {
            store.expandRequest = code
            let st = store
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { st.expandRequest = nil }
        }
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct MenuStockRow: View {
    let stock: Stock
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(stock.symbol).font(.callout.weight(.semibold))
                    if stock.flags.isEmpty {
                        Text(stock.n_big > 0 ? "重要消息 \(stock.n_big) 則" : "沒有重要消息")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 3) { ForEach(stock.flags) { FlagTag(signal: $0) } }
                    }
                }
                Spacer(minLength: 4)
                if stock.bars.count >= 2 { Sparkline(bars: stock.bars) }
                if let c = stock.change_pct {
                    Text(String(format: "%+.1f%%", c)).font(.caption).monospacedDigit()
                        .foregroundStyle(c >= 0 ? .green : .red)
                        .frame(width: 46, alignment: .trailing)
                }
                ScoreBadge(value: stock.score)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(hover ? Color.primary.opacity(0.07) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("點一下在完整視窗打開這一支")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // 視窗關掉不結束：留在選單列。要結束從選單列的「結束哨兵」或 ⌘Q。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // 哨兵躲在選單列時，再點一次桌面的圖示：把完整視窗叫出來
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let shown = NSApp.windows.contains {
            $0.isVisible && $0.identifier?.rawValue.contains("main") == true
        }
        if !shown { AppBridge.openMain?() }
        return true
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if startHidden { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 啟動參數 --start-hidden：不跳視窗，只待在選單列。視窗本來就不會開（見下面 defaultLaunchBehavior），
        // 這裡是保險：萬一系統把上次的視窗還原回來，關掉它。
        if startHidden {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                for w in NSApp.windows where w.identifier?.rawValue.contains("main") == true {
                    w.close()
                }
            }
        }
    }
}

@main
struct StockWatchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var store = Store()
    var body: some Scene {
        Window("股票哨兵", id: "main") {
            ContentView().environmentObject(store)
        }
        .defaultSize(width: 440, height: 700)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(startHidden ? .suppressed : .automatic)
        .commands { CommandGroup(replacing: .newItem) {} }

        MenuBarExtra {
            MenuPanel().environmentObject(store)
        } label: {
            MenuLabel(store: store)
        }
        .menuBarExtraStyle(.window)
    }
}
