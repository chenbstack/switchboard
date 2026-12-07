import Foundation
import AppKit

/// Antigravity 2.0 桌面端（Electron，/Applications/Antigravity.app）的账号切换。
/// 与 ClaudeDesktop 相同：按账号各存一份 ~/Library/Application Support/Antigravity 目录快照，
/// 切换 = 退出桌面端 → 把当前目录收进「当前持有者」的槽 → 把目标槽换到原位 → 重新打开。
enum AntigravityDesktop {
    static let bundleID = "com.google.antigravity"

    static var dataDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Antigravity")
    static var slotsDir = AccountStore.dir.appendingPathComponent("antigravity-desktop")
    static var stateFile = AccountStore.dir.appendingPathComponent("antigravity-desktop.json")

    struct State: Codable { var owner: String? }

    static func loadState() -> State {
        guard let d = try? Data(contentsOf: stateFile), let s = try? JSONDecoder().decode(State.self, from: d) else { return State() }
        return s
    }

    static func saveState(_ s: State) throws {
        try FileManager.default.createDirectory(at: AccountStore.dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(s).write(to: stateFile, options: .atomic)
    }

    static func slot(_ id: String) -> URL { slotsDir.appendingPathComponent(id) }

    static func savedIDs() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: slotsDir.path)) ?? []
        return Set(names.filter { !$0.hasPrefix("_") && !$0.hasPrefix(".") })
    }

    static var appURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }
    static var installed: Bool { appURL != nil }

    // MARK: 文件层

    static func swapFiles(to target: String?) throws {
        var state = loadState()
        guard state.owner != target else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: slotsDir, withIntermediateDirectories: true)

        var parked: URL?
        if fm.fileExists(atPath: dataDir.path) {
            let name = state.owner ?? "_unassigned-\(Int(Date().timeIntervalSince1970))"
            let dest = slot(name)
            guard !fm.fileExists(atPath: dest.path) else {
                throw AppError(L("Antigravity 桌面端快照位置已被占用：\(dest.lastPathComponent)", "Antigravity Desktop snapshot location is already in use: \(dest.lastPathComponent)"))
            }
            try fm.moveItem(at: dataDir, to: dest)
            parked = dest
        }
        if let target, fm.fileExists(atPath: slot(target).path) {
            do { try fm.moveItem(at: slot(target), to: dataDir) }
            catch {
                if let parked { try? fm.moveItem(at: parked, to: dataDir) }
                throw error
            }
        }
        state.owner = target
        try saveState(state)
    }

    static func bindCurrent(to id: String) throws {
        try? FileManager.default.trashItem(at: slot(id), resultingItemURL: nil)
        try saveState(State(owner: id))
    }

    static func forget(_ id: String) {
        try? FileManager.default.trashItem(at: slot(id), resultingItemURL: nil)
        var s = loadState()
        if s.owner == id { s.owner = nil; try? saveState(s) }
    }

    // MARK: 进程层

    @MainActor
    static func quit() async throws -> Bool {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard !apps.isEmpty else { return false }
        apps.forEach { $0.terminate() }
        if await !waitExit(apps, seconds: 8) {
            apps.forEach { $0.forceTerminate() }
            if await !waitExit(apps, seconds: 4) {
                throw AppError(L("Antigravity 桌面端没有退出，请手动退出后重试", "Antigravity Desktop did not quit. Please quit it manually and try again"))
            }
        }
        return true
    }

    @MainActor
    private static func waitExit(_ apps: [NSRunningApplication], seconds: Double) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if apps.allSatisfy(\.isTerminated) { return true }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return apps.allSatisfy(\.isTerminated)
    }

    @MainActor
    static func launch() {
        guard let url = appURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    @MainActor
    static func switchOwner(to id: String, forceLaunch: Bool = false) async throws {
        guard installed else { throw AppError(L("没有找到 Antigravity 桌面端（Antigravity.app）", "Antigravity Desktop (Antigravity.app) was not found")) }
        let wasRunning = try await quit()
        try swapFiles(to: id)
        if wasRunning || forceLaunch { launch() }
    }
}
