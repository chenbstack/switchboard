import Foundation
import SQLite3

/// Antigravity 当前登录态：
/// 自动识别以下来源（按优先级）：
/// 1. Antigravity 客户端（~/Library/Application Support/Antigravity/User/globalStorage/state.vscdb）
///    读取 `antigravityAuthStatus`（JSON）与 `antigravityUnifiedStateSync.oauthToken`（Base64/Protobuf）
/// 2. Antigravity CLI（macOS 钥匙串 `gemini` / `antigravity` 或 `~/.gemini/oauth_creds.json`）
enum AntigravityLive {
    static let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
    static let oauthCredsFile = home.appendingPathComponent("oauth_creds.json")
    static let googleAccountsFile = home.appendingPathComponent("google_accounts.json")
    static let keychainService = "gemini"
    static let keychainAccount = "antigravity"

    static var stateDBPaths: [URL] {
        let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return [
            appSup.appendingPathComponent("Antigravity/User/globalStorage/state.vscdb"),
            appSup.appendingPathComponent("Google/Antigravity/User/globalStorage/state.vscdb"),
        ]
    }

    static var existingStateDB: URL? {
        stateDBPaths.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: - SQLite（state.vscdb）读写

    private static func readStateDBValue(dbURL: URL, key: String) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1500)

        var stmt: OpaquePointer?
        let sql = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, key, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: cStr)
    }

    private static func writeStateDBValue(dbURL: URL, key: String, value: String) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return false
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 3000)

        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO ItemTable (key, value) VALUES (?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, key, -1, transient)
        sqlite3_bind_text(stmt, 2, value, -1, transient)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    /// 从 Base64/Protobuf 编码的 unified oauthToken 中提取 OAuth access_token (ya29...) / refresh_token (1//...)
    private static func extractTokensFromUnified(_ b64: String) -> (access: String?, refresh: String?) {
        func scan(_ data: Data) -> (String?, String?) {
            let text = String(decoding: data, as: UTF8.self)
            func match(_ pattern: String) -> String? {
                guard let re = try? NSRegularExpression(pattern: pattern),
                      let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                      let r = Range(m.range, in: text) else { return nil }
                return String(text[r])
            }
            return (match(#"ya29\.[A-Za-z0-9_\-\.]+"#), match(#"1//[A-Za-z0-9_\-\.]+"#))
        }

        guard let outer = Data(base64Encoded: b64) else { return (nil, nil) }
        var (acc, ref) = scan(outer)
        if acc != nil && ref != nil { return (acc, ref) }

        // 内层可能还套了一层 Base64
        let outerStr = String(decoding: outer, as: UTF8.self)
        if let re = try? NSRegularExpression(pattern: #"[A-Za-z0-9+/=]{24,}"#) {
            let matches = re.matches(in: outerStr, range: NSRange(outerStr.startIndex..., in: outerStr))
            for m in matches {
                guard let r = Range(m.range, in: outerStr),
                      let inner = Data(base64Encoded: String(outerStr[r])) else { continue }
                let (a2, r2) = scan(inner)
                if acc == nil { acc = a2 }
                if ref == nil { ref = r2 }
                if acc != nil && ref != nil { break }
            }
        }
        return (acc, ref)
    }

    /// 从客户端 state.vscdb 同步读取当前登录凭证（规范化为 JSON 字符串）
    static func readDesktopCredential() -> String? {
        guard let dbURL = existingStateDB else { return nil }
        let authRaw = readStateDBValue(dbURL: dbURL, key: "antigravityAuthStatus")
        let unifiedRaw = readStateDBValue(dbURL: dbURL, key: "antigravityUnifiedStateSync.oauthToken")
        guard authRaw != nil || unifiedRaw != nil else { return nil }

        var payload: [String: Any] = ["source": "desktop"]
        if let authRaw {
            payload["auth_status"] = authRaw
            if let obj = (try? JSONSerialization.jsonObject(with: Data(authRaw.utf8))) as? [String: Any] {
                if let email = obj["email"] as? String, !email.isEmpty { payload["email"] = email }
                if let name = obj["name"] as? String, !name.isEmpty { payload["name"] = name }
                if let tok = (obj["apiKey"] as? String) ?? (obj["accessToken"] as? String) ?? (obj["access_token"] as? String), !tok.isEmpty {
                    payload["access_token"] = tok
                }
                if let rt = (obj["refreshToken"] as? String) ?? (obj["refresh_token"] as? String), !rt.isEmpty {
                    payload["refresh_token"] = rt
                }
                if let exp = obj["tokenExpiry"] as? String, let d = UsageService.parseDate(exp) {
                    payload["expiry_date"] = Int64(d.timeIntervalSince1970 * 1000)
                } else if let exp = (obj["expiry_date"] as? NSNumber)?.doubleValue {
                    payload["expiry_date"] = exp
                }
                if let tier = (obj["tier"] as? String) ?? (obj["plan"] as? String) {
                    payload["plan"] = tier
                }
            }
        }
        if let unifiedRaw {
            payload["unified_oauth_token"] = unifiedRaw
            let extracted = extractTokensFromUnified(unifiedRaw)
            if payload["access_token"] == nil, let a = extracted.access { payload["access_token"] = a }
            if payload["refresh_token"] == nil, let r = extracted.refresh { payload["refresh_token"] = r }
        }

        // 至少要有邮箱或 token 才认为存在登录态
        guard payload["email"] != nil || payload["access_token"] != nil || payload["refresh_token"] != nil else { return nil }
        guard let d = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return nil }
        return s
    }

    static var appStorageFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Antigravity/app_storage.json")
    }

    static var credentialScopeFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Antigravity/credential-user-scope")
    }

    /// 从 Antigravity 2.0 桌面端（Electron）的 app_storage.json 读取当前登录用户名
    static func readDesktopAppStorageCredential() -> String? {
        guard let j = FileJSON.read(appStorageFile),
              let rawUser = j["agy.onboarding.lastLoginUsername"] as? String else { return nil }
        let user = rawUser.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty else { return nil }
        let scope = (try? String(contentsOf: credentialScopeFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var payload: [String: Any] = [
            "source": "desktop-app",
            "email": user,
            "sub": scope.isEmpty ? "desktop:\(user)" : scope,
        ]
        if let tos = j["agy.onboarding.lastLoginIsGcpTos"] as? Bool, tos {
            payload["plan"] = "Enterprise"
        }
        guard let d = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return nil }
        return s
    }

    // MARK: - 统一读取 / 写入

    /// 同步读取本地文件侧的凭证（state.vscdb → ~/.gemini/oauth_creds.json → Antigravity 2.0 app_storage.json）
    /// 只返回能解析出有效身份的来源，避免无效/非 JSON 内容覆盖已识别的账号。
    static func readFileCredential() -> String? {
        if let desktop = readDesktopCredential(), identity(of: desktop) != nil { return desktop }
        if let d = try? Data(contentsOf: oauthCredsFile), let s = String(data: d, encoding: .utf8), !s.isEmpty, identity(of: s) != nil {
            return s
        }
        if let app = readDesktopAppStorageCredential(), identity(of: app) != nil { return app }
        return nil
    }

    /// 读取当前生效的凭证原文（JSON 字符串）：state.vscdb → CLI 钥匙串 → CLI oauth_creds.json → Antigravity 2.0 app_storage.json
    /// 每个来源都会先验证能否解析出有效身份，避免钥匙串里存在其他格式数据时把 app_storage.json 覆盖成 nil。
    static func readCredential() async -> String? {
        if let desktop = readDesktopCredential(), identity(of: desktop) != nil {
            return desktop
        }
        if let kc = await Keychain.read(service: keychainService, account: keychainAccount), !kc.isEmpty {
            if identity(of: kc) != nil { return kc }
            // 如果钥匙串里是有效 OAuth JSON 但缺 email，尝试用 app_storage.json 的用户名补全
            if var j = (try? JSONSerialization.jsonObject(with: Data(kc.utf8))) as? [String: Any],
               let appRaw = readDesktopAppStorageCredential(),
               let appJ = (try? JSONSerialization.jsonObject(with: Data(appRaw.utf8))) as? [String: Any],
               let email = appJ["email"] as? String, !email.isEmpty {
                j["email"] = email
                if let d = try? JSONSerialization.data(withJSONObject: j, options: [.sortedKeys, .withoutEscapingSlashes]),
                   let merged = String(data: d, encoding: .utf8), identity(of: merged) != nil {
                    return merged
                }
            }
        }
        if let d = try? Data(contentsOf: oauthCredsFile), let s = String(data: d, encoding: .utf8), !s.isEmpty, identity(of: s) != nil {
            return s
        }
        if let app = readDesktopAppStorageCredential(), identity(of: app) != nil {
            return app
        }
        return nil
    }

    /// 写回当前生效的凭证：同步写入客户端 state.vscdb（如存在）以及 CLI Keychain / oauth_creds.json
    static func writeCredential(_ raw: String, email: String? = nil) async throws {
        var wrote = false
        let parsed = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]

        // 1. 写回客户端 state.vscdb（如果存在）
        if let dbURL = existingStateDB, let parsed {
            if let authRaw = parsed["auth_status"] as? String {
                if writeStateDBValue(dbURL: dbURL, key: "antigravityAuthStatus", value: authRaw) { wrote = true }
            }
            if let unifiedRaw = parsed["unified_oauth_token"] as? String {
                if writeStateDBValue(dbURL: dbURL, key: "antigravityUnifiedStateSync.oauthToken", value: unifiedRaw) { wrote = true }
            }
        }

        // 2. 写回 CLI 存储（如果原本存在 Keychain 或 oauth_creds.json，或者上面未写入桌面端）
        let hasKeychain = await Keychain.exists(service: keychainService)
        let hasFile = FileManager.default.fileExists(atPath: oauthCredsFile.path)

        if hasKeychain {
            if await Keychain.write(service: keychainService, account: keychainAccount, value: raw) {
                wrote = true
            }
        }
        if hasFile || !wrote {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data(raw.utf8).write(to: oauthCredsFile, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: oauthCredsFile.path)
            wrote = true
        }
        if let email, !email.isEmpty, FileManager.default.fileExists(atPath: googleAccountsFile.path),
           var accs = FileJSON.read(googleAccountsFile) {
            accs["active"] = email
            try? FileJSON.write(accs, to: googleAccountsFile)
        }
        guard wrote else {
            throw AppError(L("写入 Antigravity 登录凭证失败", "Failed to write Antigravity login credentials"))
        }
    }

    /// 从 google_accounts.json 读取当前激活的邮箱
    static func activeEmailFromFile() -> String? {
        guard let j = FileJSON.read(googleAccountsFile) else { return nil }
        return (j["active"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 解析当前登录身份（async，含客户端与 CLI）
    static func identity() async -> LiveIdentity? {
        guard let raw = await readCredential() else { return nil }
        return identity(of: raw)
    }

    /// 从凭证 JSON 文本中提取账号身份
    static func identity(of raw: String) -> LiveIdentity? {
        guard let j = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else { return nil }
        let tokenObj = (j["tokens"] as? [String: Any]) ?? j
        let hasToken = (tokenObj["access_token"] is String) || (tokenObj["refresh_token"] is String)
            || (j["auth_status"] is String) || (j["unified_oauth_token"] is String)
            || (j["source"] as? String == "desktop-app")
        guard hasToken else { return nil }

        var email = (j["email"] as? String) ?? (tokenObj["email"] as? String) ?? ""
        var sub = (j["sub"] as? String) ?? (tokenObj["sub"] as? String) ?? ""
        if let idt = (tokenObj["id_token"] as? String) ?? (j["id_token"] as? String), let c = JWT.claims(idt) {
            if email.isEmpty, let e = c["email"] as? String { email = e }
            if sub.isEmpty, let s = c["sub"] as? String { sub = s }
        }
        if email.isEmpty, let active = activeEmailFromFile() { email = active }

        let key = !sub.isEmpty ? sub : email
        guard !key.isEmpty else { return nil }
        let rawPlan = (j["plan"] as? String) ?? (j["tier"] as? String)
        return LiveIdentity(uuid: key, email: email, plan: planName(rawPlan))
    }

    static func planName(_ raw: String?) -> String {
        let s = (raw ?? "").lowercased()
        if s.isEmpty { return "Google AI" }
        if s.contains("ultra") { return "Ultra" }
        if s.contains("enterprise") { return "Enterprise" }
        if s.contains("team") || s.contains("standard") { return "Team" }
        if s.contains("pro") { return "Pro" }
        if s.contains("free") { return "Free" }
        return raw ?? "Google AI"
    }
}
