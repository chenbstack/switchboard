import Foundation

/// Antigravity 账号：凭证原文存在 Vault，元数据与 Claude / Codex 账号共用 accounts.json（provider = antigravity）
extension AccountStore {
    private static func validAntigravityCred(_ s: String) -> Bool {
        guard let j = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { return false }
        let t = (j["tokens"] as? [String: Any]) ?? j
        return (t["access_token"] is String) || (t["refresh_token"] is String)
            || (j["auth_status"] is String) || (j["unified_oauth_token"] is String)
            || (j["source"] as? String == "desktop-app")
    }

    static func isDesktopAppOnly(_ s: String) -> Bool {
        guard let j = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { return false }
        let t = (j["tokens"] as? [String: Any]) ?? j
        return (j["source"] as? String == "desktop-app")
            && !(t["access_token"] is String) && !(t["refresh_token"] is String)
    }

    static func addCurrentAntigravity(name: String, existing: [Account]) async throws -> Account {
        guard let cred = await AntigravityLive.readCredential(), AntigravityLive.identity(of: cred) != nil else {
            throw AppError(L("当前没有检测到 Antigravity 登录会话，请先在 Antigravity 客户端或 agy CLI 中登录", "No Antigravity login session found. Please log in with Antigravity Desktop or agy CLI first"))
        }
        let acc = try await addAntigravity(name: name, cred: cred, existing: existing)
        // 如果是从桌面端 state.vscdb 识别到的，顺手把当前桌面端认领给该账号
        if AntigravityDesktop.installed, AntigravityDesktop.loadState().owner == nil {
            try? AntigravityDesktop.bindCurrent(to: acc.id)
        }
        return acc
    }

    static func addAntigravity(name: String, cred: String, existing: [Account]) async throws -> Account {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { throw AppError(L("请输入账号名称", "Please enter an account name")) }
        guard !existing.contains(where: { $0.name == name }) else { throw AppError(L("已存在同名账号", "An account with this name already exists")) }
        guard validAntigravityCred(cred), let id = AntigravityLive.identity(of: cred) else {
            throw AppError(L("登录信息不完整", "The login information is incomplete"))
        }
        guard !existing.contains(where: { $0.provider == .antigravity && $0.uuid == id.uuid }) else {
            throw AppError(L("该账号已经添加过了", "This account has already been added"))
        }
        let acc = Account(id: UUID().uuidString, name: name, email: id.email, uuid: id.uuid, plan: id.plan,
                          oauth: .null, addedAt: Date(), provider: .antigravity)
        guard await setSecret(acc, cred) else { throw AppError(L("写入钥匙串失败", "Failed to write to the Keychain")) }
        try save(existing + [acc])
        return acc
    }

    static func replaceAntigravityCredential(_ acc: Account, cred: String, in accounts: [Account]) async throws -> [Account] {
        guard validAntigravityCred(cred), let id = AntigravityLive.identity(of: cred) else {
            throw AppError(L("登录信息不完整", "The login information is incomplete"))
        }
        guard await setSecret(acc, cred) else { throw AppError(L("写入钥匙串失败", "Failed to write to the Keychain")) }
        var a = acc
        if !id.email.isEmpty { a.email = id.email }
        if id.plan != "Google AI" { a.plan = id.plan }
        let updated = accounts.map { $0.id == a.id ? a : $0 }
        try save(updated)
        return updated
    }

    /// 刷新 / 切换前把当前 CLI 凭证回写到对应账号快照，避免 token 刷新后丢失最新状态
    static func syncLiveAntigravity(into accounts: [Account]) async -> [Account] {
        guard let cred = await AntigravityLive.readCredential(), validAntigravityCred(cred),
              let live = AntigravityLive.identity(of: cred),
              var acc = accounts.first(where: { $0.provider == .antigravity && $0.uuid == live.uuid }) else { return accounts }
        if let old = await secret(acc), old == cred, acc.email == live.email { return accounts }
        _ = await setSecret(acc, cred)
        if !live.email.isEmpty { acc.email = live.email }
        let updated = accounts.map { $0.id == acc.id ? acc : $0 }
        try? save(updated)
        return updated
    }

    static func switchToAntigravity(_ target: Account, accounts: [Account]) async throws -> [Account] {
        let synced = await syncLiveAntigravity(into: accounts)
        guard let cred = await secret(target), validAntigravityCred(cred) else {
            throw AppError(L("该账号的已存凭证丢失，请重新登录添加", "The saved credentials for this account are missing. Please log in and add it again"))
        }
        if isDesktopAppOnly(cred) {
            try await AntigravityDesktop.switchOwner(to: target.id, forceLaunch: true)
            return synced
        }
        try await AntigravityLive.writeCredential(cred, email: target.email)
        guard await AntigravityLive.identity()?.uuid == target.uuid else {
            throw AppError(L("切换后校验失败，请重试", "Verification after switching failed. Please try again"))
        }
        return synced
    }
}
