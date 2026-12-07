import Foundation

enum AntigravityCLI {
    static func executable() async -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "\(home)/.gemini/antigravity/bin/agy",
            "\(home)/.npm-global/bin/agy",
        ]
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return hit }
        let r = await Shell.run("/bin/zsh", ["-lc", "command -v agy"], timeout: 6)
        let path = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.code == 0 && !path.isEmpty ? path : nil
    }
}

extension AppModel {
    /// Antigravity 登录：先检查 agy 是否已安装，再在终端打开 `agy` 完成 OAuth 登录，完成后轮询检测新凭证并自动保存。
    func beginAntigravityLogin(expect: Account?) {
        route = .waitingLogin
        loginURL = nil
        loginNote = nil
        loginSame = false
        loginExpect = expect
        codexLogin?.cancel()
        loginTask?.cancel()

        let previousUUID = liveAntigravity?.uuid

        loginTask = Task {
            guard let exe = await AntigravityCLI.executable() else {
                loginNote = L("没有找到 agy 命令行，请先安装 Antigravity CLI", "The agy command was not found. Please install Antigravity CLI first")
                return
            }
            let initialCred = await AntigravityLive.readCredential()
            let escaped = exe.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            Shell.openInTerminal("'\(escaped)'")
            loginNote = L("已在终端启动 agy。请在终端/浏览器中完成 Google 登录，完成后 SwitchBoard 会自动识别并保存。",
                          "Launched agy in Terminal. Complete the Google login there; SwitchBoard will detect and save it automatically.")
            for _ in 0..<150 {   // 最长 5 分钟，每 2 秒检查一次
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                guard let cred = await AntigravityLive.readCredential(), cred != initialCred,
                      let id = AntigravityLive.identity(of: cred) else { continue }
                if expect == nil, id.uuid == previousUUID { continue }
                await finishAntigravityLogin(cred: cred, id: id, expect: expect)
                return
            }
            if !Task.isCancelled {
                loginNote = L("等待登录超时。完成 agy 登录后可返回列表点击「添加」。", "Login timed out. Once agy login finishes, return to the list and click Add.")
            }
        }
    }

    private func finishAntigravityLogin(cred: String, id: LiveIdentity, expect: Account?) async {
        let known = accounts.first { $0.provider == .antigravity && $0.uuid == id.uuid }
        do {
            if let known {
                if expect != nil && expect?.id != known.id {
                    loginNote = L("登录的是 \(id.email)，不是要重新登录的账号，请重试", "You logged in as \(id.email), which is not the account to re-login. Please try again")
                } else if expect != nil {
                    accounts = try await AccountStore.replaceAntigravityCredential(known, cred: cred, in: accounts)
                    status[known.id] = nil
                    route = .list
                    say(L("\(known.name) 已重新登录", "\(known.name) has been logged in again"))
                    await refreshAllNow()
                } else {
                    loginSame = true
                    loginNote = L("登录的是「\(known.name)」（\(id.email)），已经在列表里了，没有新账号。", "You logged in as \"\(known.name)\" (\(id.email)), which is already in the list.")
                }
                return
            }
            if let exp = expect {
                loginNote = L("登录的是 \(id.email)，不是「\(exp.name)」（\(exp.email)），请重试", "You logged in as \(id.email), not \"\(exp.name)\" (\(exp.email)). Please try again")
                return
            }
            let name = AccountStore.suggestName(email: id.email, existing: accounts)
            let acc = try await AccountStore.addAntigravity(name: name, cred: cred, existing: accounts)
            accounts.append(acc)
            liveAntigravity = id
            route = .list
            say(L("已添加 \(acc.name)", "Added \(acc.name)"))
            await refreshAllNow()
        } catch {
            loginNote = error.localizedDescription
        }
    }
}
