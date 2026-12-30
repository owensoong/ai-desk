import Foundation
import Darwin

// Keep the existing Mac MCP entry. One helper per stdio session preserves
// ownership while the client switches between Chrome and the built-in workspace.
final class ChromeClient {
    enum ProtocolError: Error { case invalidArguments }
    private var task: Process?
    private let input = Pipe()
    private let output = Pipe()
    private var serial = 0
    private var stopped = false
    private var inventory: [JSON]?

    private func start() throws {
        if task != nil { return }
        guard !stopped else { throw DeskError("Chrome 连接已中断。") }
        let process = Process()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ai-desk-chrome")
        process.arguments = ["mcp"]
        if Settings.testing, let root = Settings.after("--test-root") {
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = root
            process.environment = env
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        task = process
        _ = try send("initialize", ["protocolVersion":"2025-11-25", "capabilities":JSON(),
                                    "clientInfo":["name":"ai-desk-mac","version":"0.4.0"]])
        try input.fileHandleForWriting.write(contentsOf:Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n".utf8))
    }

    private func send(_ method: String, _ params: JSON) throws -> JSON {
        serial += 1
        let request: JSON = ["jsonrpc":"2.0","id":serial,"method":method,"params":params]
        var data = try JSONSerialization.data(withJSONObject:request)
        guard data.count < 900 * 1024 else { throw DeskError("请求过大。") }
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf:data)
        let fd = output.fileHandleForReading.fileDescriptor
        var line = Data(), bytes = [UInt8](repeating:0,count:16_384)
        let end = ProcessInfo.processInfo.systemUptime + 15
        while line.count < 2_097_152 {
            var pollfdValue = pollfd(fd:fd,events:Int16(POLLIN),revents:0)
            let left = end - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { break }
            let ready = poll(&pollfdValue,1,Int32(left * 1000))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { break }
            let count = read(fd,&bytes,bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            line.append(contentsOf:bytes.prefix(count))
            if line.last == 10 {
                if let rpc = try JSONSerialization.jsonObject(with:line) as? JSON,
                   rpc["id"] as? Int == serial {
                    if let result = rpc["result"] as? JSON { return result }
                    if (rpc["error"] as? JSON)?["code"] as? Int == -32602 {
                        throw ProtocolError.invalidArguments
                    }
                }
                break
            }
        }
        throw DeskError("Chrome 未确认结果。")
    }

    func tools() -> [JSON] {
        if let inventory { return inventory }
        do {
            try start()
            let tools = try send("tools/list",[:])["tools"] as? [JSON] ?? []
            let names = Set(tools.map { $0.str("name") })
            let required = ["chrome_tabs", "chrome_read", "chrome_review", "chrome_fill",
                            "chrome_click", "chrome_scroll", "chrome_undo", "chrome_release"]
            guard tools.count >= 8, names.count == tools.count,
                  names.allSatisfy({ $0.hasPrefix("chrome_") }), names.isSuperset(of: required) else {
                throw DeskError("工具版本不符。")
            }
            inventory = tools
            return tools
        } catch { close(); return [] }
    }

    func call(_ params: JSON) throws -> JSON {
        guard !stopped else { throw DeskError("请重新连接 AI Desk。") }
        do {
            try start()
            return try send("tools/call",params)
        } catch let issue as ProtocolError { throw issue }
        catch { close(); throw error }
    }

    func close() {
        if stopped { return }
        stopped = true
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        if let process = task, process.isRunning { process.terminate() }
    }
}
