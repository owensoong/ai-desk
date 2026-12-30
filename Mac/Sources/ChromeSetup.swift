import Foundation
import AppKit

@MainActor enum ChromeSetup {
    private static var launching = false

    // Only a user action in the menu or sidebar starts setup. No MCP request can do this.
    static func open() {
        guard !Settings.testing, !launching else { return }
        let app = Bundle.main.bundleURL
        let program = app.appendingPathComponent("Contents/MacOS/ai-desk-chrome")
        let task = Process()
        task.executableURL = program
        task.arguments = ["setup"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = { process in
            let success = process.terminationStatus == 0
            DispatchQueue.main.async {
                launching = false
                if !success { showFailure() }
            }
        }
        do {
            launching = true
            try task.run()
        } catch {
            launching = false
            showFailure()
        }
    }

    static func reveal() {
        guard !Settings.testing else { return }
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AI Desk/Chrome/extension", isDirectory: true)
        guard FileManager.default.fileExists(atPath:folder.appendingPathComponent("manifest.json").path) else {
            open()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    struct Status {
        let message: String
        var installed: Bool?
        var linked: Bool?
        var claimed = 0
    }

    static func query(stop: Bool, report: @escaping @MainActor (Status) -> Void) {
        guard !Settings.testing else { report(Status(message: "测试环境")); return }
        let task = Process()
        let out = Pipe()
        let failed = Status(message: "未能确认状态，请从扩展检查交接。")
        task.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ai-desk-chrome")
        task.arguments = [stop ? "stop" : "status"]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.standardOutput = out
        task.terminationHandler = { process in
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let result = try? JSONSerialization.jsonObject(with: data) as? JSON
            let count = result?["tabs"] as? Int
            let paused = result?["paused"] as? Int ?? 0
            let claimed = result?["claimed"] as? Int ?? 0
            let unreachable = result?["unreachable"] as? Int
            let success = process.terminationStatus == 0
            let installed = result?["registered"] as? Bool == true && result?["filesReady"] as? Bool == true
            let linked = (result?["profiles"] as? Int ?? 0) > 0 || !(result?["lastHandshake"] as? String ?? "").isEmpty
            DispatchQueue.main.async {
                guard success, let count, let unreachable else { report(failed); return }
                let message: String
                if unreachable > 0 { message = "部分连接未响应，请在扩展中确认交接状态。" }
                else if stop { message = "已结束 \(count) 页交接，原页保持打开。" }
                else if count > 0 { message = "已交接 \(count) 页，AI 已连接 \(claimed) 页，扩展内暂停 \(paused) 页。" }
                else if !installed { message = "请点「连接设置」安装或修复本机助手。" }
                else if !linked { message = "在 Chrome 加载扩展，再点原页的 AI Desk 图标。" }
                else { message = "暂无交接。在原页点 AI Desk 图标即可开始。" }
                report(Status(message: message, installed: installed, linked: linked, claimed: claimed))
            }
        }
        do { try task.run() } catch { report(failed) }
    }

    private static func showFailure() {
        let alert = NSAlert()
        alert.messageText = "未完成 Chrome 连接设置"
        alert.informativeText = "请检查应用是否完整、当前用户能否写入应用支持目录，以及是否已有冲突的浏览器配置。原标签页无需刷新。"
        alert.runModal()
    }
}
