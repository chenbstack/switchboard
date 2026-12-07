import Foundation

/// 一个小时内某 provider / 模型 的 token 累计
struct TokenBucket: Codable, Equatable {
    var input = 0, output = 0, cacheRead = 0, cacheWrite = 0, reasoning = 0, messages = 0
    var cost = 0.0
    var speedTokens = 0, speedSecs = 0.0

    mutating func add(_ o: TokenBucket) {
        input += o.input; output += o.output; cacheRead += o.cacheRead; cacheWrite += o.cacheWrite
        reasoning += o.reasoning; messages += o.messages; cost += o.cost
        speedTokens += o.speedTokens; speedSecs += o.speedSecs
    }
    var total: Int { input + output + cacheRead + cacheWrite + reasoning }
    /// 输入侧的缓存命中率
    var hitRate: Double? {
        let d = input + cacheRead + cacheWrite
        return d > 0 ? Double(cacheRead) / Double(d) : nil
    }
    /// 输出速度下限（tok/s）
    var tokPerSec: Double? { speedSecs > 0 ? Double(speedTokens) / speedSecs : nil }
}

/// 每个模型每百万 token 的价格（美元）。只收录确认过的；没收录的模型不算费用
enum TokenPrice {
    static func rates(_ model: String) -> (input: Double, output: Double)? {
        let m = model.lowercased()
        guard m.hasPrefix("claude") else { return nil }
        if m.contains("fable") || m.contains("mythos") { return (10, 50) }
        if m.contains("opus-5-5") { return (4, 20) }
        if m.contains("opus") { return (5, 25) }
        if m.contains("sonnet-5") { return (2, 10) }
        if m.contains("sonnet") { return (3, 15) }
        if m.contains("haiku-5") { return (0.1, 0.5) }
        if m.contains("haiku") { return (1, 5) }
        return nil
    }

    /// 缓存读 0.1×，5 分钟缓存写 1.25×，1 小时缓存写 2×
    static func cost(_ model: String, input: Int, output: Int, cacheRead: Int, write5m: Int, write1h: Int) -> Double {
        guard var r = rates(model) else { return 0 }
        // Haiku 5.5：提示（输入+缓存）超过 100K token 时整条按 5 倍价（0.5 / 2.5）
        if model.lowercased().contains("haiku-5"), input + cacheRead + write5m + write1h > 100_000 { r = (r.input * 5, r.output * 5) }
        let p = r.input / 1e6
        return Double(input) * p + Double(output) * r.output / 1e6 + Double(cacheRead) * p * 0.1
            + Double(write5m) * p * 1.25 + Double(write1h) * p * 2
    }
}

/// 持久化：每个日志文件已读到的位置 + 小时桶
struct TokenStats: Codable {
    struct FileState: Codable {
        var offset = 0
        var account: String?
        var model: String?
        var lastID: String?
        var lastTotal = 0
        /// 当前这条 Claude 消息：上一行时间、可计入速度的 token（只有首块是 thinking 时才能扣掉首块）、模型
        var msgTS: Double = 0
        var msgTok = 0
        var msgModel: String?
        var msgPaid = false
    }
    var files: [String: FileState] = [:]
    /// key = "provider|model|hourEpoch"
    var buckets: [String: TokenBucket] = [:]
    static let current = 3   // 3：桶按账号拆分（用于标定额度容量）
    var version = TokenStats.current
    /// 统计起点：首次安装只回溯几天，之后一直增量累积
    var since: Double = 0
}

enum TokenStatsStore {
    static let file = AccountStore.dir.appendingPathComponent("tokens.json")
    static func load() -> TokenStats {
        guard let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(TokenStats.self, from: d), s.version == TokenStats.current else { return TokenStats() }
        return s
    }
    static func save(_ s: TokenStats) {
        try? FileManager.default.createDirectory(at: AccountStore.dir, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: file, options: .atomic) }
    }
}

/// 「某时刻哪个账号是当前账号」：只能从开始记录起往后记。用来给日志里没有账号标记的会话归属账号
struct AccountTimeline: Codable {
    struct Entry: Codable { var t: Double; var uuid: String }   // uuid 为空 = 当时没有可识别的登录
    var entries: [String: [Entry]] = [:]   // provider.rawValue → 按时间升序

    mutating func record(_ p: Provider, uuid: String?, at: Date = Date()) {
        let u = uuid ?? ""
        var list = entries[p.rawValue] ?? []
        if list.last?.uuid == u { return }
        list.append(Entry(t: at.timeIntervalSince1970, uuid: u))
        entries[p.rawValue] = list.suffix(500).map { $0 }
    }
    /// 某时刻的账号；早于第一条记录返回 nil
    func account(_ p: Provider, at t: Double) -> String? {
        guard let list = entries[p.rawValue], let first = list.first, t >= first.t else { return nil }
        var lo = 0, hi = list.count - 1
        while lo < hi { let m = (lo + hi + 1) / 2; if list[m].t <= t { lo = m } else { hi = m - 1 } }
        return list[lo].uuid.isEmpty ? nil : list[lo].uuid
    }
    func start(_ p: Provider) -> Double? { entries[p.rawValue]?.first?.t }

    static let file = AccountStore.dir.appendingPathComponent("timeline.json")
    static func load() -> AccountTimeline { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(AccountTimeline.self, from: $0) } ?? AccountTimeline() }
    func save() {
        try? FileManager.default.createDirectory(at: AccountStore.dir, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(self) { try? d.write(to: Self.file, options: .atomic) }
    }
}

/// 增量扫描 Claude / Codex 的本地会话日志。只读，不上传
enum TokenScanner {
    static let keepDays = 8.0
    /// 本次扫描用的账号时间线（扫描在单个后台任务里串行进行）
    nonisolated(unsafe) private static var timeline = AccountTimeline()
    /// 首次扫描只回溯这么多天；之后靠增量累积，7 天视图会随使用时间自然填满
    static let initialDays = 7.0

    static func scan(_ stats: inout TokenStats, timeline: AccountTimeline = AccountTimeline(), now: Date = Date()) {
        Self.timeline = timeline
        if scanOnce(&stats, now: now) {
            // 发现统计起点之前、7 天内还有没统计过的日志：从头按 7 天重扫一次
            stats = TokenStats()
            _ = scanOnce(&stats, now: now)
        }
    }

    /// 返回 true 表示需要回填重扫
    private static func scanOnce(_ stats: inout TokenStats, now: Date) -> Bool {
        var needsBackfill = false
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let cutoff = now.addingTimeInterval(-keepDays * 86400)
        var live = Set<String>()
        if stats.since == 0 { stats.since = now.addingTimeInterval(-initialDays * 86400).timeIntervalSince1970 }
        let firstCutoff = Date(timeIntervalSince1970: stats.since)
        func processFile(_ url: URL, provider: Provider) {
            let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            guard let mt = v?.contentModificationDate, mt >= cutoff, let size = v?.fileSize else { return }
            var st = stats.files[url.path] ?? TokenStats.FileState()
            // 没扫过的文件：只处理起点之后还有改动的（旧文件直接忽略，不读）
            if stats.files[url.path] == nil && mt < firstCutoff {
                if mt >= now.addingTimeInterval(-initialDays * 86400) { needsBackfill = true }
                return
            }
            live.insert(url.path)
            if size < st.offset { st = TokenStats.FileState() }   // 文件被截断/重写
            guard size > st.offset else { return }
            autoreleasepool { scanFile(url, provider: provider, state: &st, stats: &stats) }
            stats.files[url.path] = st
        }
        for (root, provider) in [(home.appendingPathComponent(".claude/projects"), Provider.claude),
                                 (home.appendingPathComponent(".codex/sessions"), Provider.codex)] {
            guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in en where url.pathExtension == "jsonl" {
                processFile(url, provider: provider)
            }
        }
        // Antigravity 会话日志位于 ~/.gemini/antigravity/brain/<id>/.system_generated/logs/transcript.jsonl
        let agyBrain = home.appendingPathComponent(".gemini/antigravity/brain")
        if let convs = try? fm.contentsOfDirectory(at: agyBrain, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for conv in convs {
                let logURL = conv.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                if fm.fileExists(atPath: logURL.path) {
                    processFile(logURL, provider: .antigravity)
                }
            }
        }
        // 清理：不再存在/过期文件的状态，过期的小时桶
        stats.files = stats.files.filter { live.contains($0.key) }
        let minHour = cutoff.timeIntervalSince1970 - 3600
        stats.buckets = stats.buckets.filter { (Double($0.key.split(separator: "|").last ?? "0") ?? 0) >= minHour }
        return needsBackfill
    }

    // MARK: 单文件

    private static func scanFile(_ url: URL, provider: Provider, state st: inout TokenStats.FileState, stats: inout TokenStats) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
        let nl = UInt8(ascii: "\n")
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let buf = raw.bindMemory(to: UInt8.self)
            var pos = st.offset
            while pos < buf.count {
                var end = pos
                while end < buf.count && buf[end] != nl { end += 1 }
                if end >= buf.count { break }   // 最后一行还没写完，下次再读
                let line = UnsafeBufferPointer(rebasing: buf[pos..<end])
                pos = end + 1
                if line.isEmpty { continue }
                switch provider {
                case .claude: claudeLine(line, &st, &stats)
                case .codex: codexLine(line, &st, &stats)
                case .antigravity: antigravityLine(line, &st, &stats)
                }
            }
            st.offset = pos
        }
    }

    private static func contains(_ line: UnsafeBufferPointer<UInt8>, _ needle: StaticString) -> Bool {
        let n = needle.utf8CodeUnitCount
        guard line.count >= n else { return false }
        let p = needle.utf8Start
        let first = p[0]
        var i = 0
        let last = line.count - n
        while i <= last {
            if line[i] == first && memcmp(line.baseAddress! + i, p, n) == 0 { return true }
            i += 1
        }
        return false
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func ts(_ s: String?) -> Double? {
        guard let s else { return nil }
        return (iso.date(from: s) ?? isoPlain.date(from: s))?.timeIntervalSince1970
    }

    private static func add(_ stats: inout TokenStats, _ provider: Provider, _ account: String, _ model: String, _ t: Double, _ b: TokenBucket) {
        if t < stats.since { return }
        let hour = Int(t / 3600) * 3600
        stats.buckets["\(provider.rawValue)|\(account)|\(model)|\(hour)", default: TokenBucket()].add(b)
    }

    // MARK: Claude

    private static func claudeLine(_ line: UnsafeBufferPointer<UInt8>, _ st: inout TokenStats.FileState, _ stats: inout TokenStats) {
        if contains(line, "\"session-owner\"") {
            if let o = obj(line), let a = o["accountUuid"] as? String { st.account = a }
            return
        }
        guard contains(line, "\"usage\""), contains(line, "\"type\":\"assistant\"") || contains(line, "\"type\": \"assistant\"") else { return }
        guard let o = obj(line), o["type"] as? String == "assistant",
              let msg = o["message"] as? [String: Any], let u = msg["usage"] as? [String: Any],
              let model = msg["model"] as? String, !model.hasPrefix("<"),
              let t = ts(o["timestamp"] as? String) else { return }
        // 同一条消息会按内容块拆成多行，用量相同（已用真实日志验证首行与末行一致），只记一次（取第一行）
        let id = msg["id"] as? String
        if let id, id == st.lastID {
            // 同一条消息的后续内容块：从首块完成到这一块完成，是纯生成时间（不含首 token 延迟）
            if st.msgTok > 0, t - st.msgTS > 0 {
                var b = TokenBucket()
                b.speedSecs = t - st.msgTS
                if !st.msgPaid { b.speedTokens = st.msgTok; st.msgPaid = true }   // token 只记一次，时间逐块累加
                add(&stats, .claude, st.account ?? timeline.account(.claude, at: t) ?? "-", st.msgModel ?? model, t, b)
            }
            st.msgTS = t
            return
        }
        st.lastID = id
        let inp = u["input_tokens"] as? Int ?? 0, out = u["output_tokens"] as? Int ?? 0
        let cr = u["cache_read_input_tokens"] as? Int ?? 0, cw = u["cache_creation_input_tokens"] as? Int ?? 0
        guard inp + out + cr + cw > 0 else { return }
        let cc = u["cache_creation"] as? [String: Any]
        let w1h = min(cw, cc?["ephemeral_1h_input_tokens"] as? Int ?? 0)
        var b = TokenBucket(input: inp, output: out, cacheRead: cr, cacheWrite: cw, messages: 1)
        b.cost = TokenPrice.cost(model, input: inp, output: out, cacheRead: cr, write5m: cw - w1h, write1h: w1h)
        // 首块是 thinking 时，扣掉它的 token，剩下的是首块完成之后生成的
        let first = ((msg["content"] as? [[String: Any]])?.first?["type"] as? String)
        let think = (u["output_tokens_details"] as? [String: Any])?["thinking_tokens"] as? Int ?? 0
        st.msgTS = t; st.msgModel = model; st.msgPaid = false
        st.msgTok = first == "thinking" && out - think >= 30 ? out - think : 0
        add(&stats, .claude, st.account ?? timeline.account(.claude, at: t) ?? "-", model, t, b)
    }

    // MARK: Codex

    private static func codexLine(_ line: UnsafeBufferPointer<UInt8>, _ st: inout TokenStats.FileState, _ stats: inout TokenStats) {
        if contains(line, "\"turn_context\"") {
            if let o = obj(line), let p = o["payload"] as? [String: Any], let m = p["model"] as? String { st.model = m }
            return
        }
        guard contains(line, "\"token_count\"") else { return }
        guard let o = obj(line), let p = o["payload"] as? [String: Any], p["type"] as? String == "token_count",
              let info = p["info"] as? [String: Any], let last = info["last_token_usage"] as? [String: Any],
              let t = ts(o["timestamp"] as? String) else { return }
        let total = (info["total_token_usage"] as? [String: Any])?["total_tokens"] as? Int ?? 0
        if total > 0 && total == st.lastTotal { return }   // 重复上报
        st.lastTotal = total
        let inp = last["input_tokens"] as? Int ?? 0, cached = last["cached_input_tokens"] as? Int ?? 0
        let out = last["output_tokens"] as? Int ?? 0, rea = last["reasoning_output_tokens"] as? Int ?? 0
        let cw = last["cache_write_input_tokens"] as? Int ?? 0
        var b = TokenBucket(input: max(0, inp - cached), output: max(0, out - rea), cacheRead: cached, cacheWrite: cw, reasoning: rea, messages: 1)
        guard b.total > 0 else { return }
        add(&stats, .codex, timeline.account(.codex, at: t) ?? "-", st.model ?? "codex", t, b)
    }

    // MARK: Antigravity

    private static func antigravityLine(_ line: UnsafeBufferPointer<UInt8>, _ st: inout TokenStats.FileState, _ stats: inout TokenStats) {
        guard contains(line, "\"PLANNER_RESPONSE\""), contains(line, "\"input_tokens\"") else { return }
        guard let o = obj(line), o["type"] as? String == "PLANNER_RESPONSE",
              let t = ts(o["created_at"] as? String) else { return }
        let inp = o["input_tokens"] as? Int ?? 0
        let out = o["output_tokens"] as? Int ?? 0
        let cr = o["cache_read_tokens"] as? Int ?? 0
        guard inp + out + cr > 0 else { return }
        let model = (o["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "gemini"
        let b = TokenBucket(input: inp, output: out, cacheRead: cr, cacheWrite: 0, reasoning: 0, messages: 1)
        add(&stats, .antigravity, timeline.account(.antigravity, at: t) ?? "-", model, t, b)
    }

    private static func obj(_ line: UnsafeBufferPointer<UInt8>) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(buffer: line)) as? [String: Any]
    }
}

// MARK: 汇总

struct UsageSummary {
    var total = TokenBucket()
    var byModel: [(model: String, b: TokenBucket)] = []
    var hasData: Bool { total.messages > 0 }
}

extension TokenStats {
    /// days = 1 → 今天（本地零点起），其余 → 最近 N×24 小时
    func summary(provider: Provider, days: Int, now: Date = Date()) -> UsageSummary {
        let start = days <= 1 ? Calendar.current.startOfDay(for: now) : now.addingTimeInterval(-Double(days) * 86400)
        let from = Int(start.timeIntervalSince1970 / 3600) * 3600
        var per: [String: TokenBucket] = [:]
        for (k, b) in buckets {
            let parts = k.split(separator: "|")
            guard parts.count == 4, parts[0] == provider.rawValue, let h = Int(parts[3]), h >= from else { continue }
            per[String(parts[2]), default: TokenBucket()].add(b)
        }
        var s = UsageSummary()
        for (_, b) in per { s.total.add(b) }
        s.byModel = per.map { ($0.key, $0.value) }.sorted { $0.1.total > $1.1.total }
        return s
    }
}


// MARK: 用量 → 额度单位（标定）

extension TokenStats {
    /// 某个账号从 from 起累计的 API 等价费用（美元）
    func cost(provider: Provider, account: String, from: Date) -> Double {
        let h0 = Int(from.timeIntervalSince1970 / 3600) * 3600 + 3600   // 首个不完整的小时不算
        var c = 0.0
        for (k, b) in buckets {
            let p = k.split(separator: "|")
            guard p.count == 4, p[0] == provider.rawValue, p[1] == account, let h = Int(p[3]), h >= h0 else { continue }
            c += b.cost
        }
        return c
    }

    /// 一个服务所有账号（含未归属的日志）从 from 起累计的 API 等价费用（美元）；from 需对齐到整点
    func cost(provider: Provider, from: Date) -> Double {
        let h0 = Int(from.timeIntervalSince1970 / 3600) * 3600
        var c = 0.0
        for (k, b) in buckets {
            let p = k.split(separator: "|")
            guard p.count == 4, p[0] == provider.rawValue, let h = Int(p[3]), h >= h0 else { continue }
            c += b.cost
        }
        return c
    }

    /// 一个服务整体的费用速度（美元/小时）。窗口按小时桶对齐；统计范围不够长时返回 nil
    func costRate(provider: Provider, window: TimeInterval, now: Date = Date()) -> Double? {
        let covered = now.timeIntervalSince1970 - since
        guard covered >= max(1800, window * 0.25) else { return nil }
        let from = now.timeIntervalSince1970 - min(window, covered)
        let h0 = Int(from / 3600) * 3600
        var c = 0.0
        for (k, b) in buckets {
            let p = k.split(separator: "|")
            guard p.count == 4, p[0] == provider.rawValue, let h = Int(p[3]), h >= h0 else { continue }
            c += b.cost
        }
        return c / ((now.timeIntervalSince1970 - Double(h0)) / 3600)
    }
}
