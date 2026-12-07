import Foundation

/// Antigravity 实时额度：POST cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels
/// 返回各模型组的 quotaInfo（remainingFraction + resetTime），聚合为：
/// - session：Gemini 模型组（取剩余比例最低的组与最早重置时间）
/// - weekly：Claude / 第三方模型组（取剩余比例最低的组与最早重置时间）
enum AntigravityService {
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    static let primaryUsageURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels")!
    static let fallbackUsageURL = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels")!

    static func load(_ account: Account, isActive: Bool) async -> UsageOutcome {
        let first = await attempt(account, isActive: isActive)
        if case .needsLogin = first, isActive { return await attempt(account, isActive: true) }
        return first
    }

    private static func attempt(_ account: Account, isActive: Bool) async -> UsageOutcome {
        let raw = isActive ? await AntigravityLive.readCredential() : await AccountStore.secret(account)
        guard let raw, var json = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else {
            return .failed(L("读不到凭证", "Credentials unreadable"))
        }
        let nested = json["tokens"] is [String: Any]
        var tokens = (json["tokens"] as? [String: Any]) ?? json
        guard var access = tokens["access_token"] as? String, !access.isEmpty else {
            if json["source"] as? String == "desktop-app" {
                return .failed(L("仅桌面端快照（登录 agy CLI 可查实时额度）", "Desktop snapshot only (log in to agy CLI for live quota)"))
            }
            return .failed(L("读不到凭证", "Credentials unreadable"))
        }

        func persist() async {
            if nested { json["tokens"] = tokens } else { json = tokens }
            guard let d = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
                  let s = String(data: d, encoding: .utf8) else { return }
            if isActive { try? await AntigravityLive.writeCredential(s, email: account.email) }
            _ = await AccountStore.setSecret(account, s)
        }

        /// 如果凭证里自带 client_id（或环境变量提供了配置），尝试用标准 Google OAuth refresh_token 刷新。
        /// 未提供 client_id 时返回 false，提示用户重新登录。
        func refresh() async -> Bool? {
            guard let rt = tokens["refresh_token"] as? String, !rt.isEmpty else { return false }
            let env = ProcessInfo.processInfo.environment
            let cid = (tokens["client_id"] as? String) ?? (json["client_id"] as? String) ?? env["ANTIGRAVITY_OAUTH_CLIENT_ID"] ?? ""
            let csec = (tokens["client_secret"] as? String) ?? (json["client_secret"] as? String) ?? env["ANTIGRAVITY_OAUTH_CLIENT_SECRET"] ?? ""
            guard !cid.isEmpty else { return false }

            var req = URLRequest(url: tokenURL, timeoutInterval: 20)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var form = URLComponents()
            var items = [
                URLQueryItem(name: "grant_type", value: "refresh_token"),
                URLQueryItem(name: "refresh_token", value: rt),
                URLQueryItem(name: "client_id", value: cid),
            ]
            if !csec.isEmpty { items.append(URLQueryItem(name: "client_secret", value: csec)) }
            form.queryItems = items
            req.httpBody = Data((form.percentEncodedQuery ?? "").utf8)

            var got: (Data, URLResponse)?
            for attempt in 0..<3 {
                do { got = try await URLSession.shared.data(for: req); break } catch let e as URLError {
                    let neverSent: Set<URLError.Code> = [.cannotConnectToHost, .notConnectedToInternet, .dnsLookupFailed, .cannotFindHost]
                    guard neverSent.contains(e.code), attempt < 2 else { return nil }
                    try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_500_000_000)
                } catch { return nil }
            }
            guard let (data, resp) = got, let http = resp as? HTTPURLResponse else { return nil }
            if http.statusCode == 200, let r = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let a = r["access_token"] as? String {
                access = a
                tokens["access_token"] = a
                if let i = r["id_token"] as? String { tokens["id_token"] = i }
                if let n = r["refresh_token"] as? String { tokens["refresh_token"] = n }
                let life = (r["expires_in"] as? NSNumber)?.doubleValue ?? 3600
                tokens["expiry_date"] = Int64((Date().timeIntervalSince1970 + life) * 1000)
                await persist()
                return true
            }
            return [400, 401, 403].contains(http.statusCode) ? false : nil
        }

        func fetch(url: URL) async -> (Int, Data)? {
            var req = URLRequest(url: url, timeoutInterval: 20)
            req.httpMethod = "POST"
            req.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
            req.setValue("antigravity", forHTTPHeaderField: "User-Agent")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["metadata": ["ideType": "ANTIGRAVITY"]])
            var last: (Int, Data)?
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000) }
                guard let (d, r) = try? await URLSession.shared.data(for: req), let h = r as? HTTPURLResponse else { continue }
                last = (h.statusCode, d)
                if h.statusCode < 500 && h.statusCode != 429 { break }
            }
            return last
        }

        func fetchWithFallback() async -> (Int, Data)? {
            guard let res = await fetch(url: primaryUsageURL) else { return await fetch(url: fallbackUsageURL) }
            if res.0 == 403 || res.0 == 404 {
                if let fb = await fetch(url: fallbackUsageURL), fb.0 == 200 { return fb }
            }
            return res
        }

        var refreshed = false
        let rawExp = (tokens["expiry_date"] as? NSNumber)?.doubleValue ?? (tokens["expires_at"] as? NSNumber)?.doubleValue ?? 0
        let expSec = rawExp > 1e12 ? rawExp / 1000 : rawExp
        if expSec > 0, expSec < Date().timeIntervalSince1970 + 90 {
            switch await refresh() {
            case .some(true): refreshed = true
            case .some(false): return .needsLogin
            case .none: return .failed(L("网络异常，无法刷新登录", "Network error; could not refresh the login"))
            }
        }

        guard var res = await fetchWithFallback() else { return .failed(L("网络异常", "Network error")) }
        if res.0 == 401, !refreshed {
            switch await refresh() {
            case .some(true):
                guard let r2 = await fetchWithFallback() else { return .failed(L("网络异常", "Network error")) }
                res = r2
            case .some(false): return .needsLogin
            case .none: return .failed(L("网络异常，无法刷新登录", "Network error; could not refresh the login"))
            }
        }
        if res.0 == 401 { return .needsLogin }
        if res.0 == 429 { return .failed(L("请求过于频繁，稍后自动重试", "Too many requests; will retry automatically")) }
        guard res.0 == 200, let j = (try? JSONSerialization.jsonObject(with: res.1)) as? [String: Any] else {
            return .failed(L("额度接口返回 \(res.0)", "Quota API returned \(res.0)"))
        }
        return .ok(parse(j))
    }

    /// 解析 fetchAvailableModels 响应：按 Gemini 与 Claude/其他 模型分组，取各组剩余最低百分比与最早重置时间
    static func parse(_ j: [String: Any]) -> UsageInfo {
        guard let models = j["models"] as? [String: Any] else {
            return UsageInfo(session: nil, weekly: nil, opus: nil, sonnet: nil, fetchedAt: Date())
        }
        var gemini: Meter?
        var other: Meter?

        func merge(_ cur: inout Meter?, remaining: Double, reset: Date?) {
            if let c = cur {
                let nextRem = min(c.remaining, remaining)
                let nextReset: Date? = switch (c.resetsAt, reset) {
                case let (a?, b?): min(a, b)
                case let (a?, nil): a
                case let (nil, b?): b
                case (nil, nil): nil
                }
                cur = Meter(remaining: nextRem, resetsAt: nextReset)
            } else {
                cur = Meter(remaining: remaining, resetsAt: reset)
            }
        }

        for (key, value) in models {
            guard let info = value as? [String: Any],
                  let qi = info["quotaInfo"] as? [String: Any] else { continue }
            let exhausted = (qi["isExhausted"] as? Bool) ?? false
            let frac: Double
            if let f = (qi["remainingFraction"] as? NSNumber)?.doubleValue {
                frac = f
            } else if exhausted {
                frac = 0
            } else {
                continue
            }
            let rem = max(0, min(100, frac * 100))
            let reset = UsageService.parseDate(qi["resetTime"] as? String)
            let family = ((info["family"] as? String) ?? key).lowercased()
            if family.contains("gemini") {
                merge(&gemini, remaining: rem, reset: reset)
            } else {
                merge(&other, remaining: rem, reset: reset)
            }
        }
        return UsageInfo(session: gemini, weekly: other, opus: nil, sonnet: nil, fetchedAt: Date())
    }
}
